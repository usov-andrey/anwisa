#!/usr/bin/env python3
"""Fail, naming the file, when a checkout-free gate script reads a file its list omits.

A consumer whose PR gates run without a checkout downloads the pinned anwisa files one by one
(scripts/onboard.md, "Checkout-free PR gates"). scripts/onboard/checkout-free-files.json lists
them per gate id, as paths under scripts/. This check follows what every listed file reads:
PowerShell files dot-sourced, called or opened through $PSScriptRoot, files a Python script
opens next to __file__, and the Python modules it imports from a directory it adds to sys.path.
Each such file must be in the same gate's list. The generated pr-body.yml checks out exactly the
pr-body list, and each gate's list names the script scripts/onboard.ps1 wires for it.

Usage: python3 -IB scripts/checkout-free-files.py [<anwisa root>]
Exit codes: 0 every read is listed, 1 a finding (printed), 2 the list is unreadable.
"""
from collections import deque
import json
from pathlib import Path
import re
import sys

LIST = 'scripts/onboard/checkout-free-files.json'
PR_BODY_WORKFLOW = 'scripts/onboard/pr-body.yml'
ONBOARD = 'scripts/onboard.ps1'
# The one gate the generator wires without a gate script: it only publishes its verdict.
ENVIRONMENT_GATE = 'environment-contract'

PS_ANCHORED = re.compile(r'\$PSScriptRoot[\\/]+([^"\'\s)]+)')
PS_JOIN = re.compile(r'Join-Path\s+\$PSScriptRoot((?:\s+(["\'])[^"\']+\2)+)')
LITERAL = re.compile(r'(["\'])([^"\'\n]+)\1')
PY_ANCHOR = re.compile(r'^\s*([A-Za-z_]\w*)\s*=.*\b__file__\b')
PY_FROM = re.compile(r'^\s*from\s+(\.*)([\w.]*)\s+import\s+\(?([\w\s,*]+)')
PY_IMPORT = re.compile(r'^\s*import\s+([\w.]+(?:\s*,\s*[\w.]+)*)')


def resolve(root, base, relative):
    """The repository file a reference names, or None when it names no file."""
    path = (base / relative.replace('\\', '/')).resolve()
    try:
        path.relative_to(root)
    except ValueError:
        return None
    return path if path.is_file() else None


def powershell_reads(root, path, text):
    text = re.sub(r'<#.*?#>', '', text, flags=re.S)
    found = set()
    for line in text.splitlines():
        if line.lstrip().startswith('#'):
            continue
        references = PS_ANCHORED.findall(line)
        for match in PS_JOIN.finditer(line):
            references.append('/'.join(value for _, value in LITERAL.findall(match.group(1))))
        for reference in references:
            target = resolve(root, path.parent, reference)
            if target:
                found.add(target)
    return found


def module_files(base, dotted, names):
    """Files of `dotted` under base: its package __init__ files, the module, imported submodules."""
    parts = [part for part in dotted.split('.') if part]
    found = set()
    for depth in range(1, len(parts) + 1):
        init = base.joinpath(*parts[:depth], '__init__.py')
        if init.is_file():
            found.add(init)
    module = base.joinpath(*parts)
    if parts and module.with_suffix('.py').is_file():
        found.add(module.with_suffix('.py'))
    for name in names:
        candidate = module / (name + '.py')
        if module.is_dir() and candidate.is_file():
            found.add(candidate)
    return found


def python_reads(root, path, text):
    lines = [line for line in text.splitlines() if not line.lstrip().startswith('#')]
    anchors = {'__file__'} | {m.group(1) for line in lines for m in [PY_ANCHOR.match(line)] if m}
    anchored = re.compile(r'\b(?:' + '|'.join(sorted(map(re.escape, anchors))) + r')\b')
    found, roots = set(), []
    for line in lines:
        if not anchored.search(line):
            continue
        for _, value in LITERAL.findall(line):
            target = (path.parent / value).resolve()
            if 'sys.path' in line and target.is_dir():
                roots.append(target)
            elif resolve(root, path.parent, value):
                found.add(target)
    for line in lines:
        imported = PY_FROM.match(line)
        if imported:
            dots, dotted, names = imported.groups()
            names = [name.strip() for name in names.split(',') if name.strip() and name.strip() != '*']
            if dots:
                base = path.parent
                for _ in range(len(dots) - 1):
                    base = base.parent
                found |= module_files(base, dotted, names)
            else:
                for base in roots:
                    found |= module_files(base, dotted, names)
            continue
        imported = PY_IMPORT.match(line)
        if imported:
            for dotted in imported.group(1).split(','):
                for base in roots:
                    found |= module_files(base, dotted.strip(), [])
    return {target for target in found if resolve(root, target.parent, target.name)}


def reads(root, path):
    if path.suffix not in ('.ps1', '.psm1', '.py'):
        return set()
    text = path.read_text(encoding='utf-8-sig')
    return (python_reads if path.suffix == '.py' else powershell_reads)(root, path, text)


def generator_gates(root):
    """Gate id -> the script scripts/onboard.ps1 wires for it, relative to scripts/."""
    source = (root / ONBOARD).read_text(encoding='utf-8-sig')
    gates = {ENVIRONMENT_GATE: None}
    for block in re.findall(r'\$script:(?:PrGateScriptMap|TreeGateScriptMap) = \[ordered\]@\{(.*?)\n\}', source, re.S):
        for gate, script in re.findall(r'^\s*"([\w-]+)"\s*=\s*"scripts/([^"]+)"', block, re.M):
            gates[gate] = script
    return gates


def sparse_checkout(root):
    text = (root / PR_BODY_WORKFLOW).read_text(encoding='utf-8')
    block = re.search(r'^( +)sparse-checkout: \|\n((?:\1  /[^\n]+\n)+)', text, re.M)
    return {line.strip().removeprefix('/scripts/') for line in block.group(2).splitlines()} if block else set()


def findings(root):
    root = root.resolve()
    scripts = root / 'scripts'
    gates = json.loads((root / LIST).read_text(encoding='utf-8'))['gates']
    known = generator_gates(root)
    problems = []
    for gate, files in gates.items():
        listed = set(files)
        if gate not in known:
            problems.append(f'{gate}: not a gate scripts/onboard.ps1 generates ({", ".join(sorted(known))})')
        elif known[gate] and known[gate] not in listed:
            problems.append(f'{gate}: the list does not name scripts/{known[gate]}, which scripts/onboard.ps1 runs for it')
        queue, seen = deque(), set()
        for name in sorted(listed):
            if (scripts / name).is_file():
                queue.append(scripts / name)
            else:
                problems.append(f'{gate}: listed scripts/{name} does not exist')
        while queue:
            path = queue.popleft()
            if path in seen:
                continue
            seen.add(path)
            for target in sorted(reads(root, path)):
                relative = target.relative_to(root).as_posix()
                if not relative.startswith('scripts/') or relative.removeprefix('scripts/') not in listed:
                    problems.append(f'{gate}: {path.relative_to(root).as_posix()} reads {relative}, '
                                    f'which {LIST} does not list for this gate')
                queue.append(target)
    sparse = sparse_checkout(root)
    for name in sorted(set(gates.get('pr-body', [])) ^ sparse):
        where = 'its sparse-checkout' if name in sparse else f'the pr-body list of {LIST}'
        problems.append(f'pr-body: {PR_BODY_WORKFLOW} and {LIST} differ: scripts/{name} is only in {where}')
    return sorted(set(problems)), gates


def main():
    root = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(__file__).resolve().parent.parent
    try:
        problems, gates = findings(root)
    except (OSError, ValueError, KeyError, TypeError, AttributeError) as exc:
        print(f'checkout-free-files: cannot read {LIST}: {exc}', file=sys.stderr)
        return 2
    for problem in problems:
        print(f'checkout-free-files: {problem}')
    if problems:
        print(f'FAIL: checkout-free-files: {len(problems)} finding(s); add each named file to its gate in {LIST}')
        return 1
    count = len({name for files in gates.values() for name in files})
    print(f'ok: checkout-free-files: {len(gates)} gate(s), {count} file(s), every read is listed')
    return 0


if __name__ == '__main__':
    sys.exit(main())
