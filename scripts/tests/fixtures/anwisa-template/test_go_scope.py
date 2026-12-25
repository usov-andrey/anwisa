"""anwisa-template runs Sortie's Go tests only when a PR can change Sortie's Go code, and without
the caller's SORTIE_* settings and credentials."""
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

ROOT = Path(sys.argv.pop(1)).resolve()
CI = ROOT / 'scripts/anwisa/ci.py'
WORKFLOW = ROOT / '.github/workflows/anwisa-template.yml'
# A PR that changes only install settings and agent prompts, and the tests of its template.
TEMPLATE_ONLY = ['scripts/anwisa/mac/WORKFLOW.md', 'scripts/anwisa/mac/prompts/decide.md',
                 'scripts/anwisa/mac/render.py', '.github/ISSUE_TEMPLATE/sortie-task.md',
                 'scripts/test-selection-links.json', 'scripts/tests/fixtures/anwisa-template/test_template.py',
                 'scripts/tests/issue-body-requirements.tests.ps1']
GO_CHANGES = ['scripts/anwisa/mac/sortie-merge-terminal.patch', 'scripts/anwisa/ci.py',
              '.github/workflows/anwisa-template.yml', 'scripts/tests/fixtures/ci-recovery/ci_recovery_test.go']
# Contracts kept on the toolchain workflow. Go cases skip on the reduced path.
CONTRACTS_STEP = 'template contracts and toolchain integration'
SUITES = ['sortie-merge-terminal', 'sortie-admission', 'sortie-autonomy', 'sortie-setup-slots', 'credential-probe',
          'sortie-template', 'anwisa-update-switch',
          'ci-recovery', 'repository-paths', 'repository-cutover', 'anwisa-go-scope']
GO_TESTS = [['test', './internal/scm/github'], ['test', './internal/orchestrator'], ['test', './cmd/sortie'],
            ['test', './internal/workspace'], ['test', './internal/agent/claude', './internal/agent/agentcore'],
            ['test', './internal/issuekit', './internal/config']]


def git(cwd, *args):
    return subprocess.run(['git', '-C', str(cwd), '-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.invalid',
                           *args], check=True, capture_output=True, text=True).stdout.strip()


def load_ci():
    spec = importlib.util.spec_from_file_location('anwisa_ci', CI)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def step(name):
    """One step of the anwisa-template job: its run line and env, as GitHub reads them."""
    text = WORKFLOW.read_text()
    block = text.split(f'      - name: {name}\n', 1)[1].split('\n      - ', 1)[0]
    run = re.search(r'^        run: \|\n((?:          .*\n?)+)', block, re.M) or \
        re.search(r'^        run: (.+)$', block, re.M)
    env = dict(re.findall(r'^          (\w+): (.+)$', block.split('\n        env:\n', 1)[1], re.M)) \
        if '\n        env:\n' in block else {}
    return run.group(1), env


def evaluate(text, outputs, runner_temp):
    """The two expression forms the workflow uses on the scope output."""
    def value(term):
        if literal := re.fullmatch(r"'([^']*)'", term):
            return literal.group(1)
        joined = re.fullmatch(r"format\('\{0\}(/[^']*)', runner\.temp\)", term)
        if joined is None:
            raise AssertionError('unexpected workflow expression term: ' + term)
        return runner_temp + joined.group(1)

    def one(match):
        operator, expected, then, otherwise = match.groups()
        actual = outputs.get('go-tests', '')
        chosen = value(then) if (actual == expected) == (operator == '==') else ''
        return chosen or value(otherwise)
    pattern = r"\$\{\{ steps\.scope\.outputs\.go-tests (==|!=) '(\w+)' && (.+?) \|\| (.+?) \}\}"
    result = re.sub(pattern, one, text)
    if '${{' in result:
        raise AssertionError('unevaluated expression: ' + result)
    return result


class Scope(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.work = Path(self.temp.name).resolve()
        # A recorder stands in for the real go that setup-go puts on PATH.
        self.tools = self.work / 'tools'
        self.tools.mkdir()
        self.calls = self.work / 'go-calls'
        recorder = self.tools / 'go'
        recorder.write_text(f'#!/bin/sh\nprintf "%s\\n" "$*" >> "{self.calls}"\n')
        recorder.chmod(0o755)
        for tool in ('make',):
            (self.tools / tool).write_text(f'#!/bin/sh\nprintf "make %s\\n" "$*" >> "{self.calls}"\n')
            (self.tools / tool).chmod(0o755)

    def checkout(self, changed):
        """A PR checkout whose head changes `changed` over a base carrying the real ci.py."""
        repo = self.work / 'checkout'
        shutil.rmtree(repo, ignore_errors=True)
        (repo / 'scripts/anwisa').mkdir(parents=True)
        git(self.work, 'init', '-q', str(repo))
        shutil.copyfile(CI, repo / 'scripts/anwisa/ci.py')
        for path in TEMPLATE_ONLY + GO_CHANGES:
            target = repo / path
            target.parent.mkdir(parents=True, exist_ok=True)
            if not target.exists():
                target.write_text('base\n')
        git(repo, 'add', '.')
        git(repo, 'commit', '-qm', 'base')
        base = git(repo, 'rev-parse', 'HEAD')
        for path in changed:
            with (repo / path).open('a') as stream:
                stream.write('# changed\n')
        git(repo, 'commit', '-qam', 'head')
        return repo, base, git(repo, 'rev-parse', 'HEAD')

    def run_scope(self, changed, base=None):
        """The workflow's own scope step, through bash, with GitHub's step files."""
        source, real_base, head = self.checkout(changed)
        repo = self.work / 'shallow'
        shutil.rmtree(repo, ignore_errors=True)
        git(self.work, 'clone', '-q', '--no-local', '--no-tags', '--depth=1', str(source), str(repo))
        gh = self.tools / 'gh'
        gh.write_text(r"""#!/bin/sh
[ "$1" = api ] && [ "$2" = "repos/owner/supplier/compare/$BASE_SHA...$HEAD_SHA?per_page=1" ] || exit 2
[ "$BASE_SHA" = "$FIXTURE_BASE" ] || exit 1
printf '%s\n' "$FIXTURE_BASE"
""")
        gh.chmod(0o755)
        command, env = step("choose whether Sortie's Go tests run")
        # A fresh RUNNER_TEMP per job, as on GitHub.
        runner_temp = self.work / 'runner'
        shutil.rmtree(runner_temp, ignore_errors=True)
        runner_temp.mkdir()
        files = {name: self.work / name for name in ('output', 'path')}
        for path in files.values():
            path.write_text('')
        self.assertEqual(env, {'GH_TOKEN': '${{ github.token }}',
                               'BASE_SHA': '${{ github.event.pull_request.base.sha }}',
                               'HEAD_SHA': '${{ github.event.pull_request.head.sha }}'})
        result = subprocess.run(['bash', '--noprofile', '--norc', '-eo', 'pipefail', '-c', command], cwd=repo,
                                env=dict(os.environ, PATH=str(self.tools) + os.pathsep + os.environ['PATH'],
                                         GITHUB_REPOSITORY='owner/supplier', FIXTURE_BASE=real_base,
                                         BASE_SHA=base or real_base, HEAD_SHA=head, RUNNER_TEMP=str(runner_temp),
                                         GITHUB_OUTPUT=str(files['output']), GITHUB_PATH=str(files['path'])),
                                capture_output=True, text=True, timeout=60)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        outputs = dict(line.split('=', 1) for line in files['output'].read_text().splitlines())
        build, _ = step('apply pinned patches in order, test and build')
        _, contracts = step(CONTRACTS_STEP)
        return {'outputs': outputs, 'path': files['path'].read_text().splitlines(), 'runner': str(runner_temp),
                'build': evaluate(build, outputs, str(runner_temp)),
                'source': evaluate(contracts['SORTIE_SOURCE_DIR'], outputs, str(runner_temp)),
                'stderr': result.stderr}

    def test_template_only_pr_builds_without_go_tests_and_refuses_any(self):
        # A template-only PR once waited on a Go test timeout in code it never touched.
        scope = self.run_scope(TEMPLATE_ONLY)
        self.assertEqual(scope['outputs'], {'go-tests': 'false'})
        self.assertTrue(scope['build'].endswith(' --no-go-tests'), scope['build'])
        # Every contract that runs go test is skipped when this is empty.
        self.assertEqual(scope['source'], '')
        guard = Path(scope['runner']) / 'go-guard'
        self.assertEqual(scope['path'], [str(guard)])
        env = dict(os.environ, PATH=os.pathsep.join([str(guard), str(self.tools), os.environ['PATH']]))
        refused = subprocess.run(['go', 'test', './internal/orchestrator'], env=env, capture_output=True, text=True)
        self.assertEqual(refused.returncode, 1)
        self.assertIn('go test on a PR without Sortie Go changes', refused.stderr)
        # make build still reaches the real toolchain.
        subprocess.run(['go', 'build', '-o', 'bin/sortie'], env=env, check=True)
        self.assertEqual(self.calls.read_text().splitlines(), ['build -o bin/sortie'])

    def test_go_changes_keep_every_go_test(self):
        for changed in [[path] for path in GO_CHANGES] + [TEMPLATE_ONLY + GO_CHANGES[:1]]:
            with self.subTest(changed=changed):
                scope = self.run_scope(changed)
                self.assertEqual(scope['outputs'], {'go-tests': 'true'})
                self.assertNotIn('--no-go-tests', scope['build'])
                self.assertEqual(scope['source'], scope['runner'] + '/sortie-upstream')
                self.assertEqual(scope['path'], [])
                self.assertFalse((Path(scope['runner']) / 'go-guard').exists())

    def test_unknown_changes_keep_every_go_test(self):
        scope = self.run_scope(TEMPLATE_ONLY, base='0' * 40)
        self.assertEqual(scope['outputs'], {'go-tests': 'true'})
        self.assertIn('changed paths unknown', scope['stderr'])

    def test_toolchain_contracts_exclude_required_template_lane(self):
        workflow = WORKFLOW.read_text()
        lanes = json.loads((ROOT / 'scripts/test-lanes.json').read_text())
        required = {entry['file'] for entry in lanes['lanes']['template']}
        invoked = set(re.findall(r'\b[\w-]+\.tests\.ps1\b', '\n'.join(
            line for line in workflow.splitlines() if 'run-tests.ps1' in line)))
        self.assertFalse(invoked & required, sorted(invoked & required))

        script, _ = step(CONTRACTS_STEP)
        (self.tools / 'pwsh').write_text(f'#!/bin/sh\nprintf "%s\\n" "$*" >> "{self.calls}"\n')
        (self.tools / 'pwsh').chmod(0o755)
        subprocess.run(['bash', '--noprofile', '--norc', '-eo', 'pipefail', '-c', script], cwd=self.work,
                       env=dict(os.environ, PATH=str(self.tools) + os.pathsep + os.environ['PATH']),
                       check=True, capture_output=True, text=True, timeout=60)
        ran = [line.split(' -OnlyFiles ', 1)[1].removesuffix('.tests.ps1')
               for line in self.calls.read_text().splitlines()]
        self.assertCountEqual(ran, SUITES)

        rehearsal, _ = step('follow every README command in a scratch repository')
        self.assertEqual(rehearsal, 'python3 -B scripts/tests/fixtures/anwisa-onboard/rehearse.py .')

    def builder(self):
        """ci.py whose pinned commit is a tiny local source, with no patches."""
        source = self.work / 'source'
        template = self.work / 'template'
        if not source.exists():
            source.mkdir()
            git(self.work, 'init', '-q', str(source))
            (source / 'file').write_text('source')
            git(source, 'add', '.')
            git(source, 'commit', '-qm', 'source')
            template.mkdir()
            # Signing has its own suite; build() and every Git and tool command here are production.
            (template / 'sign-sortie.py').write_text('')
        ci = load_ci()
        ci.COMMIT, ci.TEMPLATE, ci.PATCHES = git(source, 'rev-parse', 'HEAD'), template, ()
        return ci, source

    def test_build_runs_go_tests_only_without_the_flag(self):
        env = {'PATH': str(self.tools) + os.pathsep + os.environ['PATH']}
        for flag, expected in [([], GO_TESTS), (['--no-go-tests'], [])]:
            with self.subTest(flag=flag):
                ci, source = self.builder()
                self.calls.write_text('')
                output = self.work / ('output' + '-'.join(flag))
                with mock.patch.dict(os.environ, env):
                    ci.main(['build', '--source', str(source), '--output', str(output), *flag])
                calls = [line.split() for line in self.calls.read_text().splitlines()]
                self.assertEqual([call[:len(want)] for call, want in zip(
                    [c for c in calls if c[0] == 'test'], expected)], expected)
                self.assertEqual(len([c for c in calls if c[0] == 'test']), len(expected))
                self.assertEqual(calls[-1], ['make', 'build', 'VERSION=1.27.0-mac25', 'BIN=bin/sortie'])

    def test_build_go_tests_get_no_caller_credentials(self):
        # With sortie-token-file.patch the GitHub client under test sends the token from
        # SORTIE_GH_TOKEN_FILE, and a failing test prints its Authorization header.
        token_file = self.work / 'token.json'
        token_file.write_text('{"token": "made-up-file-token"}')
        caller = {'SORTIE_GH_TOKEN_FILE': str(token_file), 'SORTIE_GH_TOKEN': 'made-up-sortie-token',
                  'SORTIE_TEMPLATE_WORKFLOW': str(self.work / 'WORKFLOW.md'),
                  'GH_TOKEN': 'made-up-gh-token', 'GITHUB_TOKEN': 'made-up-github-token',
                  'GH_ENTERPRISE_TOKEN': 'made-up-enterprise-token',
                  'GITHUB_ENTERPRISE_TOKEN': 'made-up-enterprise-token',
                  # An agent's API key or login token is just as readable by a test, and printable.
                  'ANTHROPIC_API_KEY': 'made-up-agent-key', 'CLAUDE_CODE_OAUTH_TOKEN': 'made-up-agent-token',
                  'EXAMPLE_APIKEY': 'made-up-key', 'example_api_key': 'made-up-key',
                  'EXAMPLE_CLIENT_SECRET': 'made-up-secret', 'EXAMPLE_PASSWORD': 'made-up-password',
                  'EXAMPLE_PASSWD': 'made-up-password', 'EXAMPLE_PAT': 'made-up-pat',
                  'EXAMPLE_CREDENTIALS_FILE': str(self.work / 'credentials.json'),
                  # The shapes this repository itself uses for an App key and an agent login.
                  'EXAMPLE_APP_PRIVATE_KEY': 'made-up-private-key', 'EXAMPLE_AUTH_JSON': '{}',
                  'EXAMPLE_KEY_PASSPHRASE': 'made-up-passphrase'}
        # Go's own settings stay, and so do a path list whose name only resembles `_PAT` and git's author.
        kept = {'GOFLAGS': '-count=1', 'GOPATH': str(self.work / 'go-path'), 'GOCACHE': str(self.work / 'go-cache'),
                'TMPDIR': tempfile.gettempdir(), 'HOME': str(Path.home()),
                'PKG_CONFIG_PATH': str(self.work / 'pkg-config'), 'GIT_AUTHOR_NAME': 'example'}
        # The stand-in go records each command and the names in its environment, never values.
        seen = self.work / 'go-environments'
        (self.tools / 'go').write_text(f'#!{sys.executable}\nimport json, os, sys\n'
                                       f'with open({str(seen)!r}, "a") as stream:\n'
                                       '    stream.write(json.dumps([sys.argv[1:], sorted(os.environ)]) + "\\n")\n')
        ci, source = self.builder()
        with mock.patch.dict(os.environ, {'PATH': str(self.tools) + os.pathsep + os.environ['PATH'],
                                          **kept, **caller}):
            ci.main(['build', '--source', str(source), '--output', str(self.work / 'output')])
        tests = [(args, names) for args, names in map(json.loads, seen.read_text().splitlines())
                 if args[:1] == ['test']]
        self.assertEqual([args[:len(want)] for (args, _), want in zip(tests, GO_TESTS)], GO_TESTS)
        self.assertEqual(len(tests), len(GO_TESTS))
        for args, names in tests:
            with self.subTest(args=args):
                self.assertEqual(sorted(set(names) & set(caller)), [])
                # The rest of the caller's environment, Go settings included, still applies.
                self.assertEqual(sorted(set(kept) - set(names)), [])
                self.assertIn('PATH', names)


if __name__ == '__main__':
    unittest.main(verbosity=2)
