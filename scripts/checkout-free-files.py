#!/usr/bin/env python3
"""Fail, naming the file, when a checkout-free gate script reads a file its list omits.

A consumer whose PR gates run without a checkout downloads the pinned anwisa files one by one
(scripts/onboard.md, "Checkout-free PR gates"). scripts/onboard/checkout-free-files.json lists
them per gate id, as paths under scripts/. This check follows what every listed file reads, and
each such file must be in the same gate's list:

- PowerShell: "$PSScriptRoot/x" and "${PSScriptRoot}/x" paths, and Join-Path with $PSScriptRoot
  as its base (positional or -Path/-ChildPath, quoted or bare segments);
- Python, read from its syntax tree: paths built from __file__ (Path(__file__), .resolve(),
  .parent, .parents[N], os.path.dirname/join, joinpath, with_name and `/ 'literal'` segments,
  through names assigned from them), and modules imported relatively or from a directory such a
  path adds to sys.path.

The generated job templates call files too (publish-ci-status.ps1); each gate's list holds what
its template calls and the script scripts/onboard.ps1 wires for it. Every gate the generator
supports has a list or a notCheckoutFree reason. The generated pr-body.yml checks out exactly
the pr-body list. Paths computed at run time are not followed.

Usage: python3 -IB scripts/checkout-free-files.py [<anwisa root>]
Exit codes: 0 every read is listed, 1 a finding (printed), 2 the list is unreadable.
"""
import ast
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
# The job template the generator renders for each kind of gate.
TEMPLATES = {'PrGateScriptMap': 'scripts/onboard/pr-gate-job.yml',
             'TreeGateScriptMap': 'scripts/onboard/tree-gate-job.yml',
             ENVIRONMENT_GATE: 'scripts/onboard/gates-header.yml'}
TEMPLATE_CALL = re.compile(r'anwisa-canon/scripts/([\w./-]+)')

PS_ROOT = r'\$(?:PSScriptRoot\b|\{PSScriptRoot\})'
PS_ANCHORED = re.compile(PS_ROOT + r'[\\/]+([^"\'\s)`;|]+)')
PS_JOIN = re.compile(r'Join-Path\b([^\n|;)]*)')
PS_TOKEN = re.compile(r'"([^"]*)"|\'([^\']*)\'|(\S+)')
PS_JOIN_NAMES = ('path', 'childpath', 'additionalchildpath')


def inside(root, path):
    """The repository file a path names, or None when it names no file of the repository."""
    path = path.resolve()
    try:
        path.relative_to(root)
    except ValueError:
        return None
    return path if path.is_file() else None


def join_path_child(arguments):
    """The child path of a Join-Path whose base is $PSScriptRoot, or None."""
    base, children, named = None, [], None
    for match in PS_TOKEN.finditer(arguments):
        token = next(group for group in match.groups() if group is not None)
        if match.group(3) and token.startswith('-') and token[1:].casefold() in PS_JOIN_NAMES:
            named = token[1:].casefold()
            continue
        if base is None and named in (None, 'path'):
            base = token
        else:
            children.append(token)
        named = None
    if base is None or not re.fullmatch(PS_ROOT, base) or not children:
        return None
    if any('$' in child or '(' in child for child in children):
        return None
    return '/'.join(children)


def powershell_reads(root, path, text):
    text = re.sub(r'<#.*?#>', '', text, flags=re.S)
    found = set()
    for line in text.splitlines():
        if line.lstrip().startswith('#'):
            continue
        references = PS_ANCHORED.findall(line)
        for match in PS_JOIN.finditer(line):
            child = join_path_child(match.group(1))
            if child:
                references.append(child)
        for reference in references:
            target = inside(root, path.parent / reference.replace('\\', '/'))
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


def literal(node):
    return node.value if isinstance(node, ast.Constant) and isinstance(node.value, str) and node.value else None


class PythonPaths:
    """Paths a Python file builds from its own location, evaluated on its syntax tree."""

    def __init__(self, path):
        self.file = path
        self.names = {}

    def value(self, node):
        if isinstance(node, ast.Name):
            return self.file if node.id == '__file__' else self.names.get(node.id)
        if isinstance(node, ast.Attribute) and node.attr == 'parent':
            base = self.value(node.value)
            return base.parent if base else None
        if (isinstance(node, ast.Subscript) and isinstance(node.value, ast.Attribute)
                and node.value.attr == 'parents' and isinstance(node.slice, ast.Constant)
                and isinstance(node.slice.value, int)):
            base, index = self.value(node.value.value), node.slice.value
            return base.parents[index] if base and 0 <= index < len(base.parents) else None
        if isinstance(node, ast.BinOp) and isinstance(node.op, ast.Div):
            base, part = self.value(node.left), literal(node.right)
            return base / part if base and part else None
        if isinstance(node, ast.Call):
            return self.call(node.func, node.args)
        return None

    def call(self, func, args):
        name = func.id if isinstance(func, ast.Name) else func.attr if isinstance(func, ast.Attribute) else None
        if name in ('Path', 'PurePath', 'str', 'abspath', 'realpath', 'normpath', 'fspath') and len(args) == 1:
            return self.value(args[0])
        if not isinstance(func, ast.Attribute):
            return None
        if name in ('resolve', 'absolute'):
            return self.value(func.value)
        if name == 'dirname' and len(args) == 1:
            base = self.value(args[0])
            return base.parent if base else None
        if name == 'joinpath' or (name == 'join' and isinstance(func.value, ast.Attribute) and func.value.attr == 'path'):
            base, rest = (self.value(func.value), args) if name == 'joinpath' else (self.value(args[0]) if args else None, args[1:])
            parts = [literal(arg) for arg in rest]
            return base.joinpath(*parts) if base and parts and all(parts) else None
        if name == 'with_name' and len(args) == 1:
            base, part = self.value(func.value), literal(args[0])
            return base.with_name(part) if base and part and '/' not in part else None
        return None


def python_reads(root, path, text):
    try:
        tree = ast.parse(text, filename=str(path))
    except SyntaxError as exc:
        raise ValueError(f'cannot parse {path}: {exc}') from exc
    paths = PythonPaths(path)
    for node in sorted((n for n in ast.walk(tree) if isinstance(n, (ast.Assign, ast.AnnAssign))),
                       key=lambda n: (n.lineno, n.col_offset)):
        targets = node.targets if isinstance(node, ast.Assign) else [node.target]
        value = paths.value(node.value) if node.value is not None else None
        for target in targets:
            if isinstance(target, ast.Name) and value is not None:
                paths.names[target.id] = value
    found, roots = set(), []
    for node in ast.walk(tree):
        if (isinstance(node, ast.Call) and isinstance(node.func, ast.Attribute)
                and node.func.attr in ('insert', 'append') and isinstance(node.func.value, ast.Attribute)
                and node.func.value.attr == 'path' and isinstance(node.func.value.value, ast.Name)
                and node.func.value.value.id == 'sys' and node.args):
            directory = paths.value(node.args[-1])
            if directory and directory.is_dir():
                roots.append(directory)
        if isinstance(node, ast.expr):
            target = paths.value(node)
            if target and inside(root, target) and target.resolve() != path.resolve():
                found.add(target.resolve())
    for node in ast.walk(tree):
        if isinstance(node, ast.ImportFrom):
            names = [alias.name for alias in node.names if alias.name != '*']
            if node.level:
                base = path.parent
                for _ in range(node.level - 1):
                    base = base.parent
                found |= module_files(base, node.module or '', names)
            else:
                for base in roots:
                    found |= module_files(base, node.module or '', names)
        elif isinstance(node, ast.Import):
            for alias in node.names:
                for base in roots:
                    found |= module_files(base, alias.name, [])
    return {target for target in (inside(root, target) for target in found) if target}


def reads(root, path):
    if path.suffix not in ('.ps1', '.psm1', '.py'):
        return set()
    text = path.read_text(encoding='utf-8-sig')
    return (python_reads if path.suffix == '.py' else powershell_reads)(root, path, text)


def generator_gates(root):
    """Gate id -> (the script scripts/onboard.ps1 wires for it under scripts/, its job template)."""
    source = (root / ONBOARD).read_text(encoding='utf-8-sig')
    gates = {ENVIRONMENT_GATE: (None, TEMPLATES[ENVIRONMENT_GATE])}
    for table, block in re.findall(r'\$script:(PrGateScriptMap|TreeGateScriptMap) = \[ordered\]@\{(.*?)\n\}', source, re.S):
        for gate, script in re.findall(r'^\s*"([\w-]+)"\s*=\s*"scripts/([^"]+)"', block, re.M):
            gates[gate] = (script, TEMPLATES[table])
    return gates


def sparse_checkout(root):
    text = (root / PR_BODY_WORKFLOW).read_text(encoding='utf-8')
    block = re.search(r'^( +)sparse-checkout: \|\n((?:\1  /[^\n]+\n)+)', text, re.M)
    return {line.strip().removeprefix('/scripts/') for line in block.group(2).splitlines()} if block else set()


def findings(root):
    root = root.resolve()
    scripts = root / 'scripts'
    data = json.loads((root / LIST).read_text(encoding='utf-8'))
    gates, excluded = data['gates'], data.get('notCheckoutFree', {})
    known = generator_gates(root)
    problems = []
    for gate in sorted(set(known) - set(gates) - set(excluded)):
        problems.append(f'{gate}: scripts/onboard.ps1 generates this gate, but {LIST} has neither a list '
                        'nor a notCheckoutFree reason for it')
    for gate, reason in excluded.items():
        if gate not in known:
            problems.append(f'{gate}: notCheckoutFree names a gate scripts/onboard.ps1 does not generate')
        elif gate in gates:
            problems.append(f'{gate}: has both a list and a notCheckoutFree reason')
        elif not isinstance(reason, str) or not reason.strip():
            problems.append(f'{gate}: notCheckoutFree needs a reason')
    for gate, files in gates.items():
        listed = set(files)
        if gate not in known:
            problems.append(f'{gate}: not a gate scripts/onboard.ps1 generates ({", ".join(sorted(known))})')
        else:
            script, template = known[gate]
            if script and script not in listed:
                problems.append(f'{gate}: the list does not name scripts/{script}, which scripts/onboard.ps1 runs for it')
            for called in sorted(set(TEMPLATE_CALL.findall((root / template).read_text(encoding='utf-8'))) - listed):
                problems.append(f'{gate}: {template} runs scripts/{called}, which {LIST} does not list for this gate')
        queue, seen = deque(), set()
        for name in sorted(listed):
            if (scripts / name).is_file():
                queue.append((scripts / name).resolve())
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
