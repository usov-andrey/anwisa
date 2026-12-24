#!/usr/bin/env python3
"""Install and enforce the consumer tracked-file language baseline."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile


BASELINE = '.anwisa/baselines/comment-language.json'
RULE_START = '<!-- anwisa:language -->'
RULE_END = '<!-- /anwisa:language -->'
RULE = f"""{RULE_START}
## Repository language

Write tracked files in English, including plans, specs, process docs and code comments.
Use Russian only in owner chat and in research documents. Research documents are
`.md` files under the root `docs/research/` folder, including its subfolders.
Keep owner quotes verbatim in issues and PR comments.
{RULE_END}"""

# The same Cyrillic ranges as scripts/lib/cyrillic.ps1, with Unicode scalar values.
CYRILLIC = re.compile(
    r'[\u0400-\u052f\u1c80-\u1c8f\u1d2b\u1d78\u2de0-\u2dff\ua640-\ua69f\ufe2e-\ufe2f'
    r'\U0001e030-\U0001e08f]'
)


def git(root, *args):
    return subprocess.check_output(
        ['git', '-c', 'protocol.allow=never', '-C', root, *args], timeout=60,
        env={**os.environ, 'GIT_NO_LAZY_FETCH': '1'},
    )


def records(data):
    return data.rstrip(b'\0').split(b'\0') if data else []


def research_document(path):
    return path.startswith('docs/research/') and path.lower().endswith('.md')


def fingerprint(data):
    if data.startswith((b'\xff\xfe', b'\xfe\xff')):
        content = data.decode('utf-16', errors='replace')
    elif b'\0' in data:
        return None
    else:
        content = data.decode('utf-8-sig', errors='replace')
    if not CYRILLIC.search(content):
        return None
    # An exemption covers the existing file, including the placement of its text.
    return hashlib.sha256(content.replace('\r\n', '\n').encode('utf-8')).hexdigest()


def scan(root, *, allow_deleted=False):
    violations = {}
    index = git(root, 'ls-files', '--stage', '-z')
    for record in records(index):
        entry, name = record.split(b'\t', 1)
        mode, _, stage = entry.split()
        if stage != b'0':
            raise ValueError(f'unmerged tracked path {os.fsdecode(name)!r}')
        path = os.fsdecode(name)
        if not mode.startswith(b'100') or research_document(path):
            continue
        file = root / path
        if file.is_symlink():
            continue
        try:
            digest = fingerprint(file.read_bytes())
        except FileNotFoundError:
            # Onboarding can follow another migration that removed a file from the worktree.
            if allow_deleted:
                continue
            raise
        if digest:
            violations[path] = digest
    return violations


def write_baseline(root, entries):
    path = root / BASELINE
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(mode='w', encoding='ascii', dir=path.parent, delete=False) as temp:
        temp_path = Path(temp.name)
        try:
            temp.write(json.dumps(entries, indent=2, sort_keys=True) + '\n')
            temp.close()
            temp_path.replace(path)
        finally:
            temp_path.unlink(missing_ok=True)


def with_rule(content):
    start, end, block = RULE_START.encode(), RULE_END.encode(), RULE.encode()
    if start in content or end in content:
        if content.count(start) != 1 or content.count(end) != 1:
            raise ValueError('AGENTS.md has malformed Anwisa language markers')
        first, last = content.index(start), content.index(end)
        if first > last:
            raise ValueError('AGENTS.md has reversed Anwisa language markers')
        return content[:first] + block + content[last + len(end):]
    separator = (b'\n' if content.endswith(b'\n') else b'\n\n') if content else b''
    return content + separator + block + b'\n'


def install_rule(root):
    path = root / 'AGENTS.md'
    if path.is_symlink():
        raise ValueError('AGENTS.md must be a regular file')
    content = path.read_bytes() if path.exists() else b''
    updated = with_rule(content)
    if updated != content:
        path.write_bytes(updated)


def verify_owned_gate(root, supplier, pin):
    # Reuse the bundled Actions YAML parser. The runtime check needs no YAML reader.
    scripts = Path(__file__).resolve().parent
    sys.path.insert(0, str(scripts / 'lib'))
    from workflow_yaml import MappingNode, SequenceNode, YAMLError, compose

    def read_node(node):
        if isinstance(node, MappingNode):
            result = {}
            for key, value in node.value:
                if not isinstance(key.value, str) or key.value in result or key.value == '<<':
                    raise ValueError('ambiguous workflow mapping')
                result[key.value] = read_node(value)
            return result
        if isinstance(node, SequenceNode):
            return [read_node(child) for child in node.value]
        return node.value

    def read_workflow(path):
        return read_node(compose(path.read_text(encoding='utf-8-sig')))

    try:
        workflow = read_workflow(root / '.github/workflows/anwisa-gates.yml')
        header = read_workflow(scripts / 'onboard/gates-header.yml')
        template = read_workflow(scripts / 'onboard/tree-gate-job.yml')['jobs']['__GATE_ID__']
        job = workflow['jobs']['hosted-runner-check']
        if workflow['on']['pull_request'] != header['on']['pull_request']:
            raise ValueError('pull_request trigger does not match the generated trigger')
        if job.get('if') != template['if'] or 'continue-on-error' in job:
            raise ValueError('hosted-runner-check must run for tree changes and fail on violations')

        expected = {step['name']: step for step in template['steps']}
        names = ('checkout this repository', 'checkout anwisa@pin', 'hosted-runner-check', 'publish verdict')
        steps = [step for step in job['steps'] if step.get('name') in names]
        if tuple(step['name'] for step in steps) != names:
            raise ValueError('hosted-runner-check is missing or reorders checkout, gate or verdict steps')
        consumer, upstream, gate, verdict = steps
        if consumer != expected[names[0]]:
            raise ValueError('use the generated depth-two consumer checkout')
        inputs = upstream['with']
        if (upstream.get('uses') != expected[names[1]]['uses'] or inputs.get('path') != 'anwisa-canon'
                or inputs.get('ref') != pin or inputs.get('repository') != supplier
                or 'if' in upstream or 'continue-on-error' in upstream):
            raise ValueError('the supplier checkout must load anwisa@pin at anwisa-canon')
        for step, name in ((gate, '__GATE_ID__'), (verdict, 'publish verdict')):
            fields = {key: value.replace('__GATE_ID__', 'hosted-runner-check')
                      .replace('__GATE_SCRIPT__', 'scripts/hosted-runner-check.ps1')
                      if isinstance(value, str) else value for key, value in expected[name].items()}
            if step != fields:
                raise ValueError('use the generated tree gate invocation and verdict steps')
    except (AttributeError, KeyError, TypeError, ValueError, YAMLError) as exc:
        raise ValueError(
            'ownedWorkflows: .github/workflows/anwisa-gates.yml is missing the language gate contract. '
            'Use the generated pull_request trigger and hosted-runner-check job with fetch-depth: 2 '
            f'in the consumer checkout before updating the pin. Preserve supplier authentication. ({exc})'
        ) from exc


def parse_baseline(data):
    entries = json.loads(data)
    if not isinstance(entries, dict) or any(
        not isinstance(digest, str) or not re.fullmatch('[0-9a-f]{64}', digest)
        for digest in entries.values()
    ):
        raise ValueError(f'invalid {BASELINE}')
    return entries


def base_entries(root, base, candidates):
    tree = {}
    for row in records(git(root, 'ls-tree', '-r', '-z', base)):
        entry, name = row.split(b'\t', 1)
        mode, _, blob = entry.split()
        if mode.startswith(b'100'):
            tree[os.fsdecode(name)] = blob.decode('ascii')
    if BASELINE in tree:
        return parse_baseline(git(root, 'cat-file', 'blob', tree[BASELINE]))

    # On the first rollout, prove every exemption already existed on the base tree.
    changed = set(map(os.fsdecode, records(git(root, 'diff', '--no-renames', '--name-only', '-z', base, '--'))))
    previous = {}
    for path, digest in candidates.items():
        if path not in tree:
            continue
        if path in changed:
            original = git(root, 'cat-file', 'blob', tree[path])
            if path == 'AGENTS.md' and fingerprint(original) != digest:
                original = with_rule(original)
            digest = fingerprint(original)
        previous[path] = digest
    return previous


def check(root, prune, base):
    baseline_path = root / BASELINE
    if baseline_path.is_symlink():
        raise ValueError(f'{BASELINE} must be a regular file')
    allowed = parse_baseline(baseline_path.read_bytes())
    found = scan(root, allow_deleted=prune)
    previous = base_entries(root, base, allowed) if base else allowed
    failures = [
        f'{path!r} adds or changes a baseline exemption'
        for path, digest in sorted(allowed.items()) if previous.get(path) != digest
    ]
    failures.extend(
        f'{path!r} has new, changed or moved Cyrillic text'
        for path, digest in sorted(found.items()) if allowed.get(path) != digest
    )
    stale = sorted(allowed.keys() - found.keys())
    if stale and not prune:
        failures.extend(f'{path!r} has a stale baseline entry; run prune' for path in stale)
    if failures:
        for failure in failures:
            print(f'comment-language: {failure}', file=sys.stderr)
        return 1
    if prune and stale:
        write_baseline(root, found)
    print(f'comment-language: {len(found)} legacy file(s)')
    return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('mode', choices=('rule', 'init', 'check', 'prune', 'verify-owned-gate'))
    parser.add_argument('root', type=Path)
    parser.add_argument('--base', help='local PR base commit for the CI check')
    parser.add_argument('--supplier', help='repository of the current Anwisa pin')
    parser.add_argument('--pin', help='current Anwisa pin in the owned workflow')
    args = parser.parse_args()
    try:
        if args.mode == 'verify-owned-gate':
            verify_owned_gate(args.root, args.supplier, args.pin)
            return 0
        if args.mode in ('rule', 'init'):
            install_rule(args.root)
            if args.mode == 'init' and not (args.root / BASELINE).exists():
                tracked = scan(args.root, allow_deleted=True) if (args.root / '.git').exists() else {}
                write_baseline(args.root, tracked)
            return 0
        if args.base and not re.fullmatch('[0-9a-f]{40}|[0-9a-f]{64}', args.base):
            raise ValueError('the PR base must be a commit SHA')
        return check(args.root, args.mode == 'prune', args.base)
    except (OSError, ValueError, subprocess.SubprocessError) as exc:
        print(f'comment-language: {exc}', file=sys.stderr)
        return 1


if __name__ == '__main__':
    sys.exit(main())
