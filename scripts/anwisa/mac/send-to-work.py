#!/usr/bin/env python3
"""Check an issue hand-over and submit it to factory ordering."""
import argparse
from datetime import datetime, timezone
import json
from pathlib import Path
import re
import shlex
import subprocess
import sys

INSTALL = Path(__file__).resolve().parent


def gh(path, payload=None):
    args = ['gh', 'api', 'repos/@REPO@' + ('/' + path if path else '')]
    if payload is not None:
        args += ['--method', 'POST', '--input', '-']
    result = subprocess.run(args, input=json.dumps(payload) if payload else None,
                            text=True, capture_output=True, timeout=60)
    if result.returncode:
        raise RuntimeError('GitHub request failed')
    return json.loads(result.stdout or 'null')


def pages(path):
    rows = []
    for page in range(1, 101):
        batch = gh(f'{path}{"&" if "?" in path else "?"}per_page=100&page={page}')
        if not isinstance(batch, list):
            raise RuntimeError('Invalid GitHub list response')
        rows.extend(batch)
        if len(batch) < 100:
            return rows
    raise RuntimeError('Incomplete GitHub pagination')


def send(number, checkout):
    errors = []
    issue = gh(f'issues/{number}')
    if issue.get('state') != 'open' or issue.get('pull_request'):
        errors.append('Use an open issue, not a pull request.')
    body = issue.get('body') or ''
    headings = list(re.finditer(r'^## Acceptance[ \t]*$', body, re.M))
    section = re.split(r'^## ', body[headings[0].end():], maxsplit=1, flags=re.M)[0] if headings else ''
    blocks = re.findall(r'^```yaml[ \t]*\n(.*?)^```[ \t]*$', section, re.M | re.S)
    if len(headings) != 1 or len(blocks) != 1:
        errors.append('Acceptance: provide exactly one ## Acceptance section with one yaml block.')
    # The consumer owns its grammar. Its adapter receives the complete body on stdin.
    milestone_required = True
    try:
        config = json.loads((checkout / '.anwisa/handoff.json').read_text())
        if not isinstance(config, dict):
            raise ValueError('invalid config')
        # A project without milestones turns the requirement off; a set milestone is still checked.
        milestone_required = config.get('milestone_required', True)
        if not isinstance(milestone_required, bool):
            errors.append('milestone_required in .anwisa/handoff.json must be true or false.')
            milestone_required = True
        command = config['acceptance_command']
        if not isinstance(command, list) or not command or not all(isinstance(s, str) and s for s in command):
            raise ValueError('invalid command')
        parsed = subprocess.run(command, input=body, cwd=checkout, text=True,
                                capture_output=True, timeout=60)
        if parsed.returncode:
            errors.append('Acceptance parser rejected the issue: fix acceptance using the consumer parser.')
    except (OSError, ValueError, KeyError, subprocess.TimeoutExpired):
        errors.append('Acceptance parser unavailable: configure .anwisa/handoff.json acceptance_command (argv, body on stdin).')
    labels = {row['name'] for row in issue.get('labels', [])}
    for kind in ('type:', 'area:'):
        if not any(label.startswith(kind) and label != kind for label in labels):
            errors.append('Add a ' + kind + '* label.')
    if 'type:defect' in labels and sum(label.startswith('found-by:') for label in labels) != 1:
        errors.append('Add one found-by:* label: found-by:owner when the owner saw the defect first, '
                      'found-by:agent or found-by:audit otherwise.')
    milestone = issue.get('milestone')
    if 'no-roadmap' in labels or (milestone_required and not milestone) or (milestone and (
            milestone.get('state') != 'open' or milestone.get('title', '').lower() == 'no-roadmap')):
        errors.append('Choose an open milestone; no-roadmap is not allowed.')
    inputs = json.loads((INSTALL / 'render-inputs.json').read_text())
    owner = inputs['admission']['owner_login']
    if any(row['login'].lower() == owner.lower() for row in issue.get('assignees', [])):
        errors.append('Unassign the owner before hand-over.')
    title = shlex.quote(issue['title'])
    expected = f'feature/issue-{number}'
    remote = pages('branches')
    prs = pages('pulls?state=open')
    related = [pr for pr in prs if re.search(rf'(?i)\b(?:close[sd]?|fix(?:e[sd])?|resolve[sd]?)\s+#{number}(?!\d)', pr.get('body') or '')
               or re.search(rf'(?<!\d)issue[-/]{number}(?!\d)', pr['head']['ref'])]
    local = subprocess.run(['git', '-C', str(checkout), 'for-each-ref', '--format=%(refname:short)', 'refs/heads', 'refs/remotes/origin'],
                           text=True, capture_output=True, timeout=10)
    if local.returncode:
        errors.append('Open the consumer checkout with --repo-root so local code can be checked.')
    branches = {ref.removeprefix('origin/') for ref in local.stdout.splitlines()
                if re.search(rf'(?<!\d)issue[-/]{number}(?!\d)', ref)}
    default_branch = gh('')['default_branch']
    current = subprocess.run(['git', '-C', str(checkout), 'branch', '--show-current'], text=True, capture_output=True, timeout=10).stdout.strip()
    other_issue = any(int(n) != number for n in re.findall(r'issue[-/](\d+)', current))
    current_is_code = bool(current and current != default_branch and not other_issue)
    dirty = subprocess.run(['git', '-C', str(checkout), 'status', '--porcelain', '--untracked-files=normal'], text=True, capture_output=True, timeout=10)
    if current_is_code and (dirty.returncode or dirty.stdout.strip()):
        errors.append('Commit and push all session code before hand-over (checkout has uncommitted files).')
    if current_is_code:
        tip = subprocess.run(['git', '-C', str(checkout), 'rev-parse', 'HEAD'],
                             text=True, capture_output=True, timeout=10)
        remote_tip = next((row.get('commit', {}).get('sha') for row in remote
                           if row['name'] == current), None)
        if tip.returncode or not remote_tip or tip.stdout.strip() != remote_tip:
            errors.append('Push the code: git push -u origin ' + shlex.quote(current))
        branches.add(current)
    branches.update(row['name'] for row in remote if re.search(rf'(?<!\d)issue[-/]{number}(?!\d)', row['name']))
    branches.update(pr['head']['ref'] for pr in related)
    local_names = {ref for ref in local.stdout.splitlines() if not ref.startswith('origin/')}
    remote_names = {row['name'] for row in remote}
    destination_pr = any(pr['head']['ref'] == expected for pr in related)
    for branch in sorted(branches - {expected}):
        commands = []
        if branch not in local_names:
            commands.append('git fetch origin ' + shlex.quote(branch + ':refs/heads/' + branch))
        if expected in branches:
            if expected not in local_names:
                commands.append('git fetch origin ' + shlex.quote(expected + ':refs/heads/' + expected))
            commands += ['git switch ' + expected, 'git merge --no-edit ' + shlex.quote(branch)]
        else:
            commands.append(f'git branch -m {shlex.quote(branch)} {expected}')
        commands.append('git push -u origin ' + expected)
        if not destination_pr:
            commands.append(f'gh pr create --repo @REPO@ --head {expected} --title {title} --body ' + shlex.quote('Closes #' + str(number)))
        for pr in related:
            if pr['head']['ref'] == branch:
                commands.append(f'gh pr close {pr["number"]} --repo @REPO@ --comment ' + shlex.quote('Superseded by the PR from ' + expected + '.'))
        if branch in remote_names:
            commands.append('git push origin --delete ' + shlex.quote(branch))
        if expected in branches:
            commands.append('git branch -d ' + shlex.quote(branch))
        errors.append(f'Code branch {branch} must move: ' + ' && '.join(commands))
    if branches or related:
        matching = [pr for pr in related if pr['head']['ref'] == expected and (pr['head'].get('repo') or {}).get('full_name') == '@REPO@']
        if not matching:
            errors.append(f'Create an open PR: gh pr create --repo @REPO@ --head {expected} --title {title} --body {shlex.quote("Closes #" + str(number))}')
        for pr in related:
            if pr.get('draft'):
                errors.append(f'PR #{pr["number"]} is draft: finish its checks and run gh pr ready {pr["number"]} --repo @REPO@.')
            if not re.match(rf'^Closes #{number}(?!\d)(?:\s|$)', pr.get('body') or ''):
                errors.append(f'PR #{pr["number"]}: start its body with Closes #{number}.')
    ready = json.loads((INSTALL / 'label-names.json').read_text())['ready_label']
    if not isinstance(ready, str) or not ready.strip() or ready.startswith(('anwisa:', 'probe:')):
        errors.append('Install label settings must name a non-Sortie ready label.')
    if errors:
        for error in errors:
            print('send-to-work: ' + error, file=sys.stderr)
        return 1
    gh(f'issues/{number}/labels', {'labels': [ready]})
    sent_at = datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')
    print(f'Issue #{number} sent to the factory.')
    print(follow_up(number, expected, default_branch, sent_at))
    return 0


def follow_up(number, branch, base, sent_at):
    """Next steps for the sending session: the factory's PR for the issue lives only on branch.

    A reopened issue reuses its branch, so only a merge after this send counts.
    """
    prs = (f'gh pr list -R @REPO@ --head {branch} --base {shlex.quote(base)} '
           '--state all --json number,state,mergedAt')
    return '\n'.join([
        f'Next: check issue #{number} every 6 hours until its change is merged into {base}. '
        'If you can schedule wake-ups, schedule a check in 6 hours now and again after each check.',
        f'Check (read-only), issue first: gh issue view {number} -R @REPO@ --json state,stateReason && {prs}',
        f'Stop when that PR list shows a PR with state MERGED and mergedAt later than {sent_at} '
        f'(this send): the change has reached {base}. A PR merged before the send does not count.',
        f'Also stop if the issue shows state CLOSED and no PR was merged after {sent_at}: report to the '
        f'user that issue #{number} was closed without a merge.'])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('issue', type=int)
    parser.add_argument('--repo-root', type=Path, default=Path('@DIR@/repo'))
    args = parser.parse_args()
    try:
        if args.issue < 1:
            raise ValueError('issue must be positive')
        return send(args.issue, args.repo_root.resolve())
    except (OSError, ValueError, KeyError, RuntimeError, subprocess.TimeoutExpired):
        print('send-to-work: validation could not complete; check GitHub access, checkout and install settings.', file=sys.stderr)
        return 1


if __name__ == '__main__':
    sys.exit(main())
