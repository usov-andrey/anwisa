#!/usr/bin/env python3
"""Create/recover a queued prerequisite or remainder with native dependencies."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import subprocess
import sys
from issue_milestone import resolve

REPO = '@REPO@'
ACTIVE = '@ACTIVE_LABEL@'
ACTIVE_ALT = '@ACTIVE_LABEL_ALT@'
STUCK = '@STUCK_LABEL@'
CLONE = Path('@DIR@/repo')
# The controller-pinned anwisa clone; its factory manifest names the supplier repository.
SUPPLIER_CLONE = Path('@DIR@/anwisa')


class Refused(Exception):
    """The body cannot be filed as written; nothing was sent to GitHub."""


def checkout():
    # The calling session works in a checkout of the task repository; elsewhere use the install clone.
    found = subprocess.run(['git', 'rev-parse', '--show-toplevel'], text=True, capture_output=True, timeout=10)
    return Path(found.stdout.strip()) if found.returncode == 0 and found.stdout.strip() else CLONE


def supplier_repo(root):
    """The supplier repository named by the pinned anwisa clone or the task checkout, '' when none is."""
    for base in (SUPPLIER_CLONE, root):
        try:
            name = json.loads((base / '.anwisa/factory.json').read_text()).get('anwisaRepo')
        except (OSError, ValueError, AttributeError):
            continue
        if isinstance(name, str) and name.strip():
            return name.strip()
    return ''


def repo_key(name):
    """owner/name in lower case: github.com/owner/name, an https or ssh URL and a trailing .git match."""
    key = name.strip().lower()
    key = re.sub(r'^[a-z][a-z0-9+.-]*://', '', key)
    key = re.sub(r'^[^@/:]+@', '', key)
    key = re.sub(r'^(www\.)?github\.com[:/]', '', key)
    key = re.sub(r'\.git$', '', key.rstrip('/'))
    return key.rstrip('/')


def check_supplier(root):
    """The supplier accepts no automatically filed issues (ADR-014); a consumer's own repository does."""
    supplier = supplier_repo(root)
    if supplier and repo_key(supplier) == repo_key(REPO):
        raise Refused(f'{REPO} accepts no automatically filed issues (ADR-014): list the unmet criteria '
                      'in the PR body under "Unmet criteria for the owner" instead')


def check_acceptance(text, root):
    """Run the repository's own acceptance parser (handoff.md contract) on the text to be filed."""
    config_path = root / '.anwisa/handoff.json'
    if not config_path.is_file():
        return  # No parser declared: file as before.
    try:
        config = json.loads(config_path.read_text())
    except (OSError, ValueError):
        raise Refused(f'{config_path} is not valid JSON; the acceptance parser cannot run')
    command = config.get('acceptance_command') if isinstance(config, dict) else None
    if command is None and isinstance(config, dict):
        return
    if not isinstance(command, list) or not command or not all(isinstance(s, str) and s for s in command):
        raise Refused('acceptance_command in .anwisa/handoff.json must be a non-empty argv list')
    try:
        parsed = subprocess.run(command, input=text, cwd=root, text=True, capture_output=True, timeout=60)
    except (OSError, subprocess.TimeoutExpired) as error:
        raise Refused(f'acceptance parser did not run ({type(error).__name__}); the body was not filed')
    if parsed.returncode:
        # The parser is the repository's own code; its errors are what the author must fix.
        output = '\n'.join(part.strip() for part in (parsed.stdout, parsed.stderr) if part.strip())
        raise Refused('the repository acceptance parser rejected the body:\n'
                      + (output or f'(exit {parsed.returncode}, no output)')
                      + '\nFix the ## Acceptance section in the body file and run the same command again')


def marker_for(parent_number, kind, title):
    # Stable identity permits recovery after a failed dependency write without
    # creating a duplicate issue. The marker carries no agent instructions.
    key = hashlib.sha256(f'{parent_number}:{kind}:{title}'.encode()).hexdigest()[:24]
    return f'<!-- sortie:queue-child:{key} -->'


def api(path, method='GET', payload=None):
    args = ['gh', 'api', 'repos/' + REPO + '/' + path, '--method', method]
    if payload is not None:
        args += ['--input', '-']
    result = subprocess.run(args, input=json.dumps(payload) if payload is not None else None,
                            text=True, capture_output=True, timeout=60)
    if result.returncode:
        # Never relay subprocess diagnostics: a gh wrapper may contain credentials.
        raise RuntimeError(f'GitHub {method} {path.split("?")[0]} failed')
    return json.loads(result.stdout) if result.stdout.strip() else None


def pages(path):
    rows = []
    for page in range(1, 101):
        batch = api(f'{path}{"&" if "?" in path else "?"}per_page=100&page={page}')
        if not isinstance(batch, list):
            raise RuntimeError('Invalid GitHub list response')
        rows.extend(batch)
        if len(batch) < 100:
            return rows
    raise RuntimeError('GitHub pagination incomplete')


def create(parent_number, kind, title, body, blocked_by=(), ready=False):
    parent = api(f'issues/{parent_number}')
    if parent.get('state') != 'open' or not {ACTIVE, ACTIVE_ALT}.intersection(
            label['name'] for label in parent.get('labels', [])):
        raise RuntimeError('Source issue must be open and carry the active label')
    marker = marker_for(parent_number, kind, title)
    matches = [row for row in pages('issues?state=all')
               if not row.get('pull_request') and marker in (row.get('body') or '')]
    if len(matches) > 1:
        raise RuntimeError('Duplicate child identity; resolve the duplicate issues')
    child = matches[0] if matches else None
    if child and child['state'] != 'open':
        raise RuntimeError(f'Child #{child["number"]} already closed; use a distinct title for new work')
    dependencies = list(blocked_by)
    if kind == 'remainder' and not ready and not dependencies:
        dependencies = [parent_number]
    if kind == 'prerequisite' and parent_number in dependencies:
        raise RuntimeError('A prerequisite cannot wait for its own source')
    refs = [api(f'issues/{number}') for number in dependencies]
    if child is None:
        milestone = resolve(REPO, source=parent)
        payload = {'title': title, 'body': body + '\n\n' + marker,
                   'labels': [ACTIVE, STUCK], 'assignees': []}
        if milestone:
            payload['milestone'] = milestone['number']
        child = api('issues', 'POST', payload)
    number = child['number']
    if number in dependencies or number == parent_number:
        raise RuntimeError('A child cannot depend on itself or be its own source')
    # A recovered child is held again until every dependency is confirmed.
    if matches:
        api(f'issues/{number}/labels', 'POST', {'labels': [ACTIVE, STUCK]})
    edges = [(child, ref) for ref in refs]
    if kind == 'prerequisite':
        edges.append((parent, child))
    for following, blocker in edges:
        path = f'issues/{following["number"]}/dependencies/blocked_by'
        existing = pages(path)
        if not any(ref['id'] == blocker['id'] for ref in existing):
            api(path, 'POST', {'issue_id': blocker['id']})
    # The active label was present in the creation request. Admission, rather
    # than a controller, now holds and orders this issue by its native blockers.
    from urllib.parse import quote
    api(f'issues/{number}/labels/{quote(STUCK, safe="")}', 'DELETE')
    return child


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--parent', type=int, required=True)
    parser.add_argument('--kind', choices=('prerequisite', 'remainder'), required=True)
    parser.add_argument('--title', required=True)
    parser.add_argument('--body-file', type=Path, required=True)
    wait = parser.add_mutually_exclusive_group()
    wait.add_argument('--blocked-by', type=int, action='append', default=[])
    wait.add_argument('--ready', action='store_true', help='Remainder can start independently')
    args = parser.parse_args()
    try:
        body = args.body_file.read_text()
        root = checkout()
        # Refuse before any GitHub call: intake would reject the issue after it is queued.
        check_supplier(root)
        check_acceptance(body + '\n\n' + marker_for(args.parent, args.kind, args.title), root)
    except Refused as error:
        print(f'queue-child: refused, nothing filed: {error}.', file=sys.stderr)
        return 1
    except (OSError, subprocess.TimeoutExpired) as error:
        print(f'queue-child: cannot read the body or checkout: {error}.', file=sys.stderr)
        return 1
    try:
        child = create(args.parent, args.kind, args.title, body, args.blocked_by, args.ready)
        print(child.get('html_url') or f'https://github.com/{REPO}/issues/{child["number"]}')
        return 0
    except (OSError, ValueError, RuntimeError, subprocess.TimeoutExpired) as error:
        print(f'queue-child: {error}. If creation succeeded, rerun the same command to recover the held child.', file=sys.stderr)
        return 1


if __name__ == '__main__':
    sys.exit(main())
