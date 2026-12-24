"""Check executable Actions YAML for unbounded Git history downloads."""
import argparse
from collections import deque
import os
from pathlib import Path, PurePosixPath
import posixpath
import re
import shlex
import subprocess
import sys

# Isolated Python does not search the script directory. Add the trusted parser
# explicitly so callers can use -I even when the working directory is a PR tree.
sys.path.insert(0, str(Path(__file__).resolve().parent / 'lib'))
from workflow_yaml import MappingNode, ScalarNode, SequenceNode, YAMLError, compose

MAX_DEPTH = 2_147_483_646  # Git reserves the next integer for infinite depth.
YAML_EXTENSIONS = {'.yml', '.yaml'}
ACTION_NAMES = {'action.yml', 'action.yaml'}
GIT = re.compile(r'(?:.*[/\\])?git(?:\.exe)?', re.I)
SHELL = re.compile(r'(?:.*[/\\])?(?:sh|bash|zsh|pwsh|powershell)(?:\.exe)?', re.I)
GIT_OPTION_VALUE = {'-C', '-c', '--git-dir', '--work-tree', '--namespace', '--config-env', '--super-prefix'}
GLOBAL_REFSPEC = re.compile(r'\+?(?:refs/\*|refs/(?:heads|tags)/\*|\*)(?::.*)?')
SHELL_WORD = r"""(?:"(?:\\.|[^"])*"|'[^']*'|\\.|[^\s"'\\;&|()])+"""
SEPARATOR = r'\r?\n|[;&|()]+'
TOKEN = re.compile(fr'(?P<comment>\#.*$)|(?P<word>{SHELL_WORD})|(?P<separator>{SEPARATOR})', re.M)


def scalar(node):
    return node.value if isinstance(node, ScalarNode) else ''


def mapping(node):
    fields = {}
    if isinstance(node, MappingNode):
        for key, value in node.value:
            name = scalar(key).casefold()
            if not isinstance(key, ScalarNode) or name in fields or name == '<<':
                raise ValueError(f'ambiguous YAML key {name!r} at line {key.start_mark.line + 1}')
            fields[name] = value
    return fields


def depth_value(text):
    match = re.fullmatch(r'\+?0*([0-9]{1,10})', text)
    return int(match[1]) if match else 0


def commands(script):
    words = []
    for token in TOKEN.finditer(re.sub(r'[\\`]\r?\n', '', script)):
        if token.lastgroup == 'word':
            words.extend(shlex.split(token[0]))
        elif words:
            yield words
            words = []
    if words:
        yield words


def shell_findings(script):
    for words in commands(script):
        start = 0
        for word in words:
            if not (re.match(r'[A-Za-z_][A-Za-z_0-9]*=', word) or
                    word in {'command', 'exec', 'env', 'sudo', 'if', 'then', 'do', 'else', '!'}):
                break
            start += 1
        if start == len(words):
            continue
        executable, *args = words[start:]
        if SHELL.fullmatch(executable):
            for i, arg in enumerate(args[:-1]):
                if re.fullmatch(r'-[il]*c|-command', arg, re.I):
                    yield from shell_findings(args[i + 1])
                    break
        if not GIT.fullmatch(executable):
            continue
        i = 0
        while i < len(args) and args[i].startswith('-'):
            i += 2 if args[i] in GIT_OPTION_VALUE else 1
        if i >= len(args) or args[i] not in {'fetch', 'pull', 'clone'}:
            continue
        operation, *options = args[i:]
        depths = []
        for i, arg in enumerate(options):
            if arg == '--depth':
                depths.append(depth_value(options[i + 1] if i + 1 < len(options) else ''))
            elif arg.startswith('--depth='):
                depths.append(depth_value(arg.partition('=')[2]))
        if '--unshallow' in options:
            yield f'git {operation} --unshallow downloads full history'
        elif MAX_DEPTH + 1 in depths:
            yield f"git {operation} uses Git's infinite depth"
        elif operation == 'clone' or any(
                GLOBAL_REFSPEC.fullmatch(arg) or arg in {'--all', '--tags', '-t'} for arg in options):
            if not depths or not all(0 < depth <= MAX_DEPTH for depth in depths):
                yield f'git {operation} downloads unbounded history'


class HistoryPolicy:
    def __init__(self, root, templates=False, revision=None, base_revision=None):
        self.root = Path(root).resolve(strict=True)
        self.templates = templates
        self.revision = revision
        self.tree = {}
        self.paths = deque()
        self.seen = set()
        self.errors = []
        if base_revision is not None:
            if not all(re.fullmatch(r'[0-9a-f]{40}', sha or '') for sha in (base_revision, revision)):
                raise ValueError('expected full Git base and head revision SHAs')
            # Read the same merged inputs that CI would scan. The reviewer already
            # has both commits locally. Merge-tree leaves the index and worktree alone.
            self.revision = self.git('merge-tree', '--write-tree', base_revision, revision).decode('ascii').strip()
        if revision:
            if not re.fullmatch(r'[0-9a-f]{40}', self.revision):
                raise ValueError('expected a full Git revision SHA')
            for item in self.git('ls-tree', '-rz', '--full-tree', self.revision).split(b'\0'):
                if item:
                    metadata, path = item.split(b'\t', 1)
                    self.tree[os.fsdecode(path)] = metadata.split()[0]
            self.paths.extend(path for path in self.tree if self.in_scope(path))
        else:
            directories = ['.github/workflows', '.github/actions']
            if templates:
                directories.append('scripts/onboard')
            for directory in directories:
                for source in sorted((self.root / directory).rglob('*')):
                    path = source.relative_to(self.root).as_posix()
                    if self.in_scope(path) and (source.is_file() or source.is_symlink()):
                        self.paths.append(path)

    def in_scope(self, path):
        if PurePosixPath(path).suffix not in YAML_EXTENSIONS:
            return False
        return (path.startswith('.github/workflows/') or
                (path.startswith('.github/actions/') and PurePosixPath(path).name in ACTION_NAMES) or
                (self.templates and path.startswith('scripts/onboard/')))

    def git(self, *args):
        result = subprocess.run(
            ['git', '--no-replace-objects', '-C', str(self.root), *args],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            env=dict(os.environ, GIT_NO_LAZY_FETCH='1', GIT_OPTIONAL_LOCKS='0'),
        )
        if result.returncode:
            detail = os.fsdecode(result.stderr).strip() or f'exit {result.returncode}'
            raise ValueError(f'could not read CI tree ({args[0]}): {detail}')
        return result.stdout

    def read(self, path):
        if self.revision:
            if self.tree[path] not in {b'100644', b'100755'}:
                raise ValueError('CI YAML must be a regular Git blob')
            return self.git('show', f'{self.revision}:{path}').decode('utf-8-sig')
        source = self.root / path
        if not source.is_file() or source.resolve() != source:
            raise ValueError('CI YAML must be a regular file inside the repository')
        return source.read_text(encoding='utf-8-sig')

    def local_action(self, uses, where):
        directory = PurePosixPath(posixpath.normpath(uses))
        if directory.is_absolute() or '..' in directory.parts:
            return
        for ancestor in (directory, *directory.parents):
            if self.revision:
                indirect = self.tree.get(ancestor.as_posix()) in {b'120000', b'160000'}
            else:
                indirect = (self.root / ancestor).is_symlink()
            if indirect:
                self.errors.append(f'{where}: local action {uses!r} must be inside the repository tree')
                return
        for filename in sorted(ACTION_NAMES):
            path = (directory / filename).as_posix()
            exists = path in self.tree if self.revision else os.path.lexists(self.root / path)
            if exists:
                self.paths.append(path)

    def scan_steps(self, path, job, steps):
        if not isinstance(steps, SequenceNode):
            return
        for index, node in enumerate(steps.value, 1):
            step = mapping(node)
            uses = scalar(step.get('uses')).strip().replace('\\', '/')
            name = scalar(step.get('name') or step.get('id') or step.get('uses'))
            where = f'{path!r}:{node.start_mark.line + 1} {job!r} step {index}'
            if name:
                where += f' ({name!r})'
            if uses.lower().startswith('actions/checkout@'):
                self.scan_checkout(where, step.get('with'))
            if uses.startswith('./'):
                self.local_action(uses, where)
            self.errors.extend(f'{where}: {error}' for error in shell_findings(scalar(step.get('run'))))

    def scan_checkout(self, where, node):
        inputs = mapping(node)
        if '${{' in scalar(node) or any('${{' in key for key in inputs):
            self.errors.append(f'{where}: checkout input expressions must not determine fetch-depth')
        elif 'fetch-depth' in inputs and not 0 < depth_value(scalar(inputs['fetch-depth']).strip()) <= MAX_DEPTH:
            self.errors.append(f'{where}: checkout fetch-depth must be a positive, bounded integer literal')

    def scan(self, path, text):
        if path.startswith('scripts/onboard/'):
            text = re.sub(r'@@[A-Z_]+@@', 'TEMPLATE_VALUE', text)
        document = compose(text)
        if isinstance(document, SequenceNode):  # Onboarding also ships steps fragments.
            self.scan_steps(path, 'template steps', document)
            return
        fields = mapping(document)
        for job, node in mapping(fields.get('jobs')).items():
            self.scan_steps(path, job, mapping(node).get('steps'))
        runs = mapping(fields.get('runs'))
        if scalar(runs.get('using')).lower() == 'composite':
            self.scan_steps(path, 'composite', runs.get('steps'))

    def run(self):
        while self.paths:
            path = self.paths.popleft()
            if path in self.seen:
                continue
            self.seen.add(path)
            try:
                self.scan(path, self.read(path))
            except (ValueError, YAMLError, OSError, RecursionError) as error:
                self.errors.append(f'{path!r}: {error}')
        for error in self.errors:
            print(f'error: {error}', file=sys.stderr)
        print(f'ci-history-check: {len(self.seen)} CI YAML files, {len(self.errors)} violation(s)')
        return not self.errors


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--templates', action='store_true')
    parser.add_argument('--revision', metavar='SHA')
    parser.add_argument('--base-revision', metavar='SHA', help='scan the local merge of this base and --revision')
    parser.add_argument('root')
    args = parser.parse_args()
    try:
        return 0 if HistoryPolicy(args.root, args.templates, args.revision, args.base_revision).run() else 1
    except (ValueError, OSError) as error:
        print(f'ci-history-check: {error}', file=sys.stderr)
        return 1


if __name__ == '__main__':
    sys.exit(main())
