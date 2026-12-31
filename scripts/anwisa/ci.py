"""Build the pinned Sortie and check its template without touching live installs."""
import argparse
import fnmatch
import importlib.util
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import sys
import tarfile
import tempfile

ROOT = Path(__file__).resolve().parents[2]
TEMPLATE = ROOT / 'scripts/anwisa/mac'
EXAMPLE = ROOT / 'examples/consumer'
COMMIT = 'cf6171c9178417b6498659da7970091e1a19a2a1'
TAG = 'v1.33.0'
VERSION = '1.33.0-mac27'
PATCHES = ('latest-check-run', 'codex-maxline', 'priority-labels', 'setup-defer',
           'review-ci-hold', 'session-budget', 'trusted-authors', 'token-file',
           'handoff-aliases', 'retry-priority', 'admission', 'merge-terminal', 'blocker-resume', 'credential-probe', 'setup-slots',
           'dispatch-reserve', 'merge-handoff', 'antigravity-usage', 'role-reload')
# Only these paths change Sortie's Go code or how it is tested: the patches, Go test fixtures,
# this builder (pinned tag, commit and test list) and the workflow (Go version, upstream clone).
GO_PATHS = ('scripts/anwisa/mac/sortie-*.patch', '*.go', 'scripts/anwisa/ci.py',
            '.github/workflows/anwisa-template.yml')
# Sortie's Go tests run without the caller's SORTIE_* settings and any variable named like a
# credential (GH_TOKEN, GITHUB_TOKEN, an agent API key, a private key and so on). The patched tests read SORTIE_*
# variables: with SORTIE_GH_TOKEN_FILE set, for example, the client under test sends that file's
# token instead of the test's own, and a failure prints it. Go's own settings (PATH, HOME, GOPATH,
# GOCACHE, GOFLAGS, TMPDIR) match neither and still apply.
CREDENTIAL_NAME = re.compile(r'(?i)(TOKEN|SECRET|PASSWORD|PASSWD|PASSPHRASE|API_KEY|APIKEY|PRIVATE_KEY|AUTH_JSON|_PAT$|CREDENTIAL)')


def run(label, args, **kwargs):
    print(f'::group::{label}', flush=True)
    try:
        subprocess.run(list(map(str, args)), check=True, timeout=600, **kwargs)
    except (subprocess.CalledProcessError, subprocess.TimeoutExpired, OSError):
        print(f'::error::{label} failed', flush=True)
        raise
    finally:
        print('::endgroup::', flush=True)


def go_test_env(**own):
    """The caller's environment for `go test`, without SORTIE_* settings or credentials.

    `own` holds the variables a test sets on purpose, such as SORTIE_TEMPLATE_WORKFLOW; they apply as given.
    """
    return {**{key: value for key, value in os.environ.items()
               if not key.startswith('SORTIE_') and not CREDENTIAL_NAME.search(key)}, **own}


def go_test(label, source, *args):
    run(label, ['go', 'test', *args], cwd=source, env=go_test_env())


def go_tests_needed(paths):
    return any(fnmatch.fnmatchcase(path, rule) for path in paths for rule in GO_PATHS)


def scope(base, head, guard, *, known_merge_base=False):
    """Print go-tests=true|false for this PR; without Go changes, refuse `go test` from then on."""
    try:
        if not base:
            raise ValueError('no proven comparison base')
        endpoints = [base, head] if known_merge_base else [f'{base}...{head}']
        changed = subprocess.run(['git', 'diff', '--name-only', '--no-renames', *endpoints, '--'],
                                 capture_output=True, text=True, check=True, timeout=60).stdout.split()
    except (subprocess.CalledProcessError, subprocess.TimeoutExpired, OSError, ValueError) as error:
        # An unknown diff keeps the full path, never a silently reduced one.
        print(f'::warning::changed paths unknown, running Sortie Go tests: {error}', file=sys.stderr, flush=True)
        changed = list(GO_PATHS)
    needed = go_tests_needed(changed)
    print(f'go-tests={str(needed).lower()}', flush=True)
    if needed or guard is None:
        return
    go = shutil.which('go')
    if go is None:
        raise RuntimeError('go is not on PATH')
    guard.mkdir(parents=True, exist_ok=True)
    (guard / 'go').write_text('#!/bin/sh\n'
                              'if [ "$1" = test ]; then\n'
                              '  echo "::error::go test on a PR without Sortie Go changes: $*" >&2\n'
                              '  exit 1\n'
                              'fi\n'
                              f'exec {shlex.quote(go)} "$@"\n')
    (guard / 'go').chmod(0o755)
    if path_file := os.environ.get('GITHUB_PATH'):
        with open(path_file, 'a', encoding='utf-8') as stream:
            stream.write(f'{guard}\n')


def check_upstream_notice(source):
    git = ['git', '-C', str(source)]
    entry = subprocess.check_output([*git, 'ls-tree', COMMIT, '--', 'NOTICE'], text=True)
    if not entry or entry.split()[1] != 'blob':
        return
    upstream = subprocess.check_output([*git, 'show', f'{COMMIT}:NOTICE'], encoding='utf-8')
    notice = (ROOT / 'NOTICE').read_text(encoding='utf-8')
    _, heading, carried = notice.partition('\n## Sortie upstream NOTICE\n')
    if not heading or carried.strip('\n') != upstream.strip('\n'):
        raise ValueError('Copy the pinned upstream NOTICE under "## Sortie upstream NOTICE" in Anwisa NOTICE')


def build(source, output, go_tests=True):
    if source is None:
        with tempfile.TemporaryDirectory(prefix='anwisa-sortie-source-') as scratch:
            source = Path(scratch) / 'sortie'
            run(f'fetch pinned Sortie {TAG}', ['git', 'clone', '--branch', TAG, '--depth', '1',
                                            'https://github.com/sortie-ai/sortie.git', source])
            actual = subprocess.check_output(['git', '-C', str(source), 'rev-parse', 'HEAD'], text=True).strip()
            if actual != COMMIT:
                raise ValueError(f'Sortie {TAG} does not resolve to pinned commit {COMMIT}')
            return build(source, output, go_tests)
    check_upstream_notice(source)
    # Archive the pinned commit; never patch a caller's checkout or installed binary.
    output.mkdir(parents=True)
    with tempfile.TemporaryFile() as archive:
        subprocess.run(['git', '-C', str(source), 'archive', COMMIT], stdout=archive, check=True)
        archive.seek(0)
        with tarfile.open(fileobj=archive) as bundle:
            bundle.extractall(output, filter='data')
    # Archives may be built under another checkout (for example its ignored build/).
    # Otherwise git apply discovers that ancestor and silently skips paths outside its prefix.
    patch_env = {key: value for key, value in os.environ.items()
                 if key not in ('GIT_DIR', 'GIT_WORK_TREE', 'GIT_INDEX_FILE', 'GIT_COMMON_DIR')}
    patch_env['GIT_CEILING_DIRECTORIES'] = str(output.parent)
    for name in PATCHES:
        patch = TEMPLATE / f'sortie-{name}.patch'
        run(f'patch {patch.name}', ['git', 'apply', patch], cwd=output, env=patch_env)
    if go_tests:
        go_test('GitHub adapter', output, './internal/scm/github')
        go_test('worker, exit handler and retry', output, './internal/orchestrator', '-run',
                'TestSetupDeferral|TestWorkspacePreparationBudget|TestCredentialStartBudget|TestReviewDeferr|TestHandleWorkerExit|TestHandleRetryTimer|'
                'TestUntrustedAuthors|TestTrustedAuthors|TestRetryPriority|TestAdmission|TestMergeCompletionClosed|TestNativeBlockerResume|TestCredentialProbe_|TestSetupSlots|TestTickLogging|TestDispatchReserve|TestAutoMergeHandoff|TestRetryRoleReload')
        go_test('WIP command', output, './cmd/sortie', '-run', 'TestAdmission|TestLiveReloadAdapter')
        go_test('workspace hooks', output, './internal/workspace', '-run', 'TestPrepare|TestHookEnv')
        go_test('agent accounting', output, './internal/agent/claude', './internal/agent/agentcore',
                './internal/agent/clientprotocol/usagesource')
        go_test('label states and tracker config', output, './internal/issuekit', './internal/config')
    run(f'build {VERSION}', ['make', 'build', f'VERSION={VERSION}', 'BIN=bin/sortie'], cwd=output)

    run('sign Sortie', [sys.executable, '-I', '-B', TEMPLATE / 'sign-sortie.py', output / 'bin/sortie'])


def validate(binary):
    env = {**os.environ, 'SORTIE_GH_TOKEN': 'validation-only'}
    repository_inputs = str(EXAMPLE / 'repository-inputs')
    with tempfile.TemporaryDirectory(prefix='sortie-renders-') as scratch:
        profile = Path(scratch) / 'profile'
        profile.mkdir()
        (profile / 'anwisa-profile.json').write_text(json.dumps({'hooks': {'prompt_workflow': ['workflow.md']}}))
        (profile / 'workflow.md').write_text('Follow the project verification contract for @REPO@.\n')
        for name, extra in (('generic', []), ('profiled', ['--profile-dir', profile])):
            output = Path(scratch) / name
            run(f'render {name}', [sys.executable, '-B', TEMPLATE / 'render.py', '--repo', 'owner/example',
                                   '--dir', output, '--name', 'example', '--slots', '1', '--output', output,
                                   '--trusted-author', 'example-owner', '--trusted-author', 'example-reviewer',
                                   '--reviewer-login', 'example-reviewer', '--repository-inputs', repository_inputs, *extra])
            run(f'validate {name}', [binary, 'validate', '--format', 'json', output / 'WORKFLOW.md'], env=env)
        # Replay the example receipt the same way install drift does.
        spec = importlib.util.spec_from_file_location('install_drift', TEMPLATE / 'install-drift.py')
        drift = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(drift)
        work = Path(scratch) / 'example'
        work.mkdir()
        inputs = json.loads((EXAMPLE / 'render-inputs.json').read_text(encoding='utf-8'))
        # validate checks that the workspace root is writable.
        inputs.update(directory=str(work / 'render'), repository_inputs=repository_inputs)
        output = drift.render_receipt(TEMPLATE, inputs, work)
        run('validate example', [binary, 'validate', '--format', 'json', output / 'WORKFLOW.md'], env=env)


def lint():
    scripts = sorted(TEMPLATE.rglob('*.sh'))
    if not scripts:
        raise RuntimeError('No template shell scripts found')
    run(f'shellcheck: all {len(scripts)} template scripts', ['shellcheck', *scripts])


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest='command', required=True)
    build_args = commands.add_parser('build')
    build_args.add_argument('--source', type=Path, help='Existing pinned upstream checkout; otherwise fetch the pinned tag')
    build_args.add_argument('--output', type=Path, required=True)
    build_args.add_argument('--no-go-tests', action='store_true',
                            help="Build without Sortie's Go tests (a change that cannot touch Sortie's Go code)")
    validate_args = commands.add_parser('validate')
    validate_args.add_argument('--binary', type=Path, required=True)
    commands.add_parser('shellcheck')
    scope_args = commands.add_parser('scope', help="Whether a PR's changes need Sortie's Go tests")
    scope_args.add_argument('--base', required=True)
    scope_args.add_argument('--head', required=True)
    scope_args.add_argument('--known-merge-base', action='store_true', help='Base already resolved for this exact head')
    scope_args.add_argument('--guard', type=Path, help='Directory for a go wrapper that refuses go test when none are needed')
    args = parser.parse_args(argv)
    try:
        if args.command == 'build':
            build(args.source.resolve() if args.source else None, args.output.resolve(), not args.no_go_tests)
        elif args.command == 'validate':
            validate(args.binary.resolve())
        elif args.command == 'scope':
            scope(args.base, args.head, args.guard.resolve() if args.guard else None,
                  known_merge_base=args.known_merge_base)
        else:
            lint()
    except (subprocess.CalledProcessError, subprocess.TimeoutExpired, OSError, RuntimeError, ValueError) as error:
        print(error, file=sys.stderr)
        sys.exit(1)


if __name__ == '__main__':
    main()
