"""Real intake CLI and git; only GitHub and the separate verification runner are fixtures."""
import json
import os
import shutil
import signal
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest

ROOT = Path(sys.argv.pop(1))
SCRIPT = ROOT / 'scripts/interactive-submit.ps1'
SUPPLIER = 'fixture/project'
PWSH = shutil.which('pwsh') or 'pwsh'
# One pwsh call is bounded per case, so a call that never returns fails its own case and does not
# wait for run-tests.ps1's per-file ceiling (1800 s parallel, 3600 s sequential). The old fixed
# 45 s timed out on a loaded CI host (load1 17.2 on 4 CPUs) while green runs already took
# 27-34 s per case. The limit is 3x a 90 s call, which test_call_slower_than_the_old_limit_passes
# proves green.
SLOW_HOST_CALL_SECONDS = 90
CALL_LIMIT_SECONDS = 3 * SLOW_HOST_CALL_SECONDS


def run_bounded(case, args, limit=CALL_LIMIT_SECONDS, **kwargs):
    """Run one call in its own process group; past the limit stop the group and fail the case."""
    started = time.monotonic()
    proc = subprocess.Popen(args, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                            start_new_session=True, **kwargs)
    try:
        out, err = proc.communicate(timeout=limit)
        return subprocess.CompletedProcess(args, proc.returncode, out, err)
    except subprocess.TimeoutExpired:
        pass
    try:
        os.killpg(proc.pid, signal.SIGKILL)
    except ProcessLookupError:
        pass
    try:
        out, err = proc.communicate(timeout=10)
    except subprocess.TimeoutExpired:  # A descendant left the group and holds the pipes.
        out, err = '', ''
    load1 = os.getloadavg()[0]
    cpus = os.cpu_count() or 1
    host = ('host saturated, so this may be starvation rather than a hang' if load1 >= cpus
            else 'host not saturated, so the call hung')
    case.fail(f'{case.id()}: {Path(args[0]).name} call did not return within {limit} s '
              f'(stopped after {time.monotonic() - started:.1f} s; load1 {load1:.1f} on {cpus} CPUs: '
              f'{host})\nargs: {args}\nstdout: {out}\nstderr: {err}')


class Intake(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.base = Path(self.tmp.name)
        self.repo = self.base / 'checkout'
        self.repo.mkdir()
        self.remote = self.base / 'origin.git'
        self.git('init', '--bare', str(self.remote))
        self.git('init', '--initial-branch=main')
        self.git('config', 'user.name', 'Fixture')
        self.git('config', 'user.email', 'fixture@example.invalid')
        self.git('remote', 'add', 'origin', str(self.remote))
        # Like the real repository, the scratch checkout does not ignore .sortie/.
        (self.repo / 'scripts').mkdir()
        (self.repo / '.anwisa').mkdir()
        (self.repo / '.anwisa/factory.json').write_text(json.dumps({'anwisaRepo': SUPPLIER}))
        (self.repo / 'scripts/test-changed.ps1').write_text('''
$sha = git rev-parse HEAD
if ($env:FIXTURE_MODE -eq 'red-tests') { Write-Host "tests-head $sha passed 0 failed 1"; exit 1 }
Write-Host "tests-head $sha passed 1 failed 0"
exit 0
''')
        self.git('add', '.')
        self.git('commit', '-m', 'base')
        self.git('push', 'origin', 'main')
        self.git('switch', '-c', 'interactive/document')
        (self.repo / 'docs').mkdir()
        (self.repo / 'docs/scratch.md').write_text('# Scratch\n\nA document ready for independent review.\n')
        self.git('add', '.')
        self.git('commit', '-m', 'document')
        self.sha = self.git('rev-parse', 'HEAD').strip()
        (self.base / 'issue.md').write_text('Goal: deliver the finished scratch document through independent review.\n')
        (self.base / 'pr.md').write_text('## Summary\n\nReady scratch document. No tests added.\n')
        self.bin = self.base / 'bin'
        self.bin.mkdir()
        gh = self.bin / 'gh'
        gh.write_text('''#!/usr/bin/env python3
import json, os, pathlib, sys
b = pathlib.Path(os.environ['FIXTURE_ROOT'])
a = sys.argv[1:]
entry = {'args': a}
if '--body-file' in a:
    entry['body'] = pathlib.Path(a[a.index('--body-file') + 1]).read_text()
with (b / 'calls.jsonl').open('a') as f:
    f.write(json.dumps(entry) + '\\n')
op = a[:2]
if op == ['repo', 'view']:
    print(os.environ.get('FIXTURE_REPO') or ('other/repo' if os.environ.get('FIXTURE_MODE') == 'foreign' else 'fixture/project'))
elif op == ['issue', 'create']:
    print('https://github.com/fixture/project/issues/7')
elif op == ['pr', 'list']:
    p = b / 'pr.json'
    print(p.read_text() if p.exists() else '[]')
elif op == ['pr', 'create']:
    (b / 'pr.json').write_text(json.dumps([{'number': 8, 'state': 'OPEN', 'headRefOid': os.environ['FIXTURE_SHA']}]))
    if os.environ.get('FIXTURE_MODE') == 'interrupted-create':
        sys.exit(1)
    print('https://github.com/fixture/project/pull/8')
elif op == ['api', 'repos/fixture/project/labels?per_page=100']:
    print(os.environ.get('FIXTURE_LABELS', 'anwisa:sortie,no-roadmap').replace(',', '\\n'))
elif op == ['issue', 'edit']:
    assert '--add-label' in a and a[a.index('--add-label') + 1] == os.environ.get('FIXTURE_QUEUE', 'anwisa:sortie')
else:
    sys.exit('unexpected GitHub operation: ' + repr(a))
''')
        gh.chmod(0o755)

    def git(self, *args):
        return subprocess.check_output(['git', *args], cwd=self.repo, text=True, stderr=subprocess.DEVNULL)

    def invoke(self, mode='', pwsh=PWSH, limit=CALL_LIMIT_SECONDS, **fixture):
        env = dict(os.environ, PATH=str(self.bin) + os.pathsep + os.environ['PATH'],
                   FIXTURE_ROOT=str(self.base), FIXTURE_SHA=self.sha, FIXTURE_MODE=mode, **fixture)
        return run_bounded(self, [str(pwsh), '-NoProfile', '-File', str(SCRIPT),
                                  '-Title', 'Document delivery', '-PRTitle', 'docs: scratch',
                                  '-IssueBodyFile', str(self.base / 'issue.md'),
                                  '-PRBodyFile', str(self.base / 'pr.md')],
                           limit=limit, cwd=self.repo, env=env)

    def wrapped_pwsh(self, name, body):
        """A pwsh stand-in outside PATH, so only the fixture's own call goes through it."""
        path = self.base / 'wrappers' / name
        path.parent.mkdir(exist_ok=True)
        path.write_text('#!/bin/sh\n' + body)
        path.chmod(0o755)
        return path

    def calls(self):
        p = self.base / 'calls.jsonl'
        return [json.loads(line) for line in p.read_text().splitlines()] if p.exists() else []

    def rename_from_main(self, source, target):
        self.git('switch', 'main')
        path = self.repo / source
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text('print("existing production file")\n')
        self.git('add', source)
        self.git('commit', '-m', 'existing file on main')
        self.git('push', 'origin', 'main')
        self.git('switch', 'interactive/document')
        self.git('merge', 'main', '--no-edit')
        self.git('mv', source, target)
        self.git('commit', '-m', 'rename existing file')
        self.sha = self.git('rev-parse', 'HEAD').strip()
        self.assertIn(f'R100\t{source}\t{target}',
                      self.git('-c', 'core.quotePath=false', 'diff', '--name-status', '-M', 'origin/main...HEAD'))

    def test_supplier_defaults_reach_checkout_and_both_report_entry_points(self):
        root = self.base / 'report-source'
        (root / '.anwisa').mkdir(parents=True)
        (root / 'scripts/lib').mkdir(parents=True)
        (root / '.anwisa/factory.json').write_text(json.dumps(
            {'anwisaRepo': SUPPLIER, 'pin': self.sha}))
        for file in ('anwisa-checkout.ps1', 'ci-load-report.ps1', 'gate-catch-report.ps1',
                     'gates.json', 'lib/supplier-repo.ps1'):
            shutil.copyfile(ROOT / 'scripts' / file, root / 'scripts' / file)
        fake_gh = self.bin / 'report-gh'
        fake_gh.write_text('''#!/usr/bin/env python3
import json, os, sys
from pathlib import Path
endpoint = sys.argv[-1]
with Path(os.environ['FIXTURE_CALLS']).open('a') as calls:
    calls.write(endpoint + '\\n')
if '/pulls?' in endpoint:
    print('[]')
else:
    data = {'runners': [], 'workflow_runs': []}
    print(json.dumps([data] if '--slurp' in sys.argv else data))
''')
        fake_gh.chmod(0o755)
        calls = self.base / 'report-calls'
        env = dict(os.environ, FIXTURE_CALLS=str(calls), GIT_ALLOW_PROTOCOL='file',
                   GIT_CONFIG_COUNT='1', GIT_CONFIG_KEY_0=f'url.{self.repo.as_uri()}.insteadOf',
                   GIT_CONFIG_VALUE_0=f'https://github.com/{SUPPLIER}.git')
        cases = [
            ('anwisa-checkout.ps1', ['-RepoRoot', str(root)]),
            ('ci-load-report.ps1', ['-GhPath', str(fake_gh), '-Days', '1']),
            ('gate-catch-report.ps1', ['-GhPath', str(fake_gh), '-Days', '1',
                                      '-StateRoot', str(self.base / 'report-state')]),
        ]
        for filename, args in cases:
            with self.subTest(entry=filename):
                result = run_bounded(self, [PWSH, '-NoProfile', '-File', str(root / 'scripts' / filename), *args],
                                     env=env)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                if filename == 'anwisa-checkout.ps1':
                    clone = Path(result.stdout.strip())
                    self.assertEqual(subprocess.check_output(
                        ['git', '-C', str(clone), 'rev-parse', 'HEAD'], text=True).strip(), self.sha)
                else:
                    endpoints = calls.read_text().splitlines()
                    self.assertTrue(endpoints)
                    self.assertTrue(all(e.startswith(f'repos/{SUPPLIER}/') for e in endpoints), endpoints)
                    calls.unlink()

    def test_call_slower_than_the_old_limit_passes(self):
        # A loaded host: the real intake call starts 90 s late, twice the old fixed 45 s limit.
        slow = self.wrapped_pwsh('slow-pwsh', f'sleep {SLOW_HOST_CALL_SECONDS}\nexec "{PWSH}" "$@"\n')
        started = time.monotonic()
        result = self.invoke(pwsh=slow)
        self.assertGreaterEqual(time.monotonic() - started, SLOW_HOST_CALL_SECONDS)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.calls()[-1]['args'][:2], ['issue', 'edit'])

    def test_call_that_never_returns_fails_its_own_case(self):
        child = self.base / 'child.pid'
        hung = self.wrapped_pwsh('hung-pwsh', f'sleep 600 &\necho $! > "{child}"\nwait\n')
        started = time.monotonic()
        with self.assertRaises(self.failureException) as raised:
            self.invoke(pwsh=hung, limit=2)
        self.assertLess(time.monotonic() - started, 30)
        message = str(raised.exception)
        self.assertIn(self.id() + ': hung-pwsh call did not return within 2 s', message)
        self.assertRegex(message, r'load1 [0-9.]+ on [0-9]+ CPUs: host (saturated|not saturated)')
        pid = int(child.read_text())
        for _ in range(50):  # The stopped group's orphan is reaped by init shortly after the kill.
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                break
            time.sleep(0.1)
        else:
            self.fail(f'the hung call left its child {pid} running')
        self.assertEqual(self.calls(), [])

    def test_code_to_document_rename_is_refused_before_publication(self):
        self.rename_from_main('app.py', 'docs/retired.md')
        result = self.invoke()
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn('Only document changes', result.stderr)
        self.assertEqual([c['args'][:2] for c in self.calls()], [['repo', 'view']])
        self.assertFalse((self.repo / '.sortie/interactive-submit.json').exists())
        self.assertEqual(self.git('ls-remote', 'origin', 'refs/heads/feature/issue-7'), '')

    def test_document_to_document_rename_is_published_and_queued(self):
        self.rename_from_main('docs/original.md', 'docs/renamed.md')
        result = self.invoke()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.calls()[-1]['args'][:2], ['issue', 'edit'])
        self.assertEqual(self.git('rev-parse', 'refs/remotes/origin/feature/issue-7').strip(), self.sha)

    def test_non_ascii_document_with_git_path_quoting_is_published_and_queued(self):
        self.git('config', 'core.quotePath', 'true')
        # Cyrillic "plan" built from code points so git quotes the path.
        self.rename_from_main('docs/original.md', 'docs/\u043f\u043b\u0430\u043d.md')
        self.assertIn('"', self.git('diff', '--name-status', '-M', 'origin/main...HEAD'))
        result = self.invoke()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.calls()[-1]['args'][:2], ['issue', 'edit'])
        self.assertEqual(self.git('rev-parse', 'refs/remotes/origin/feature/issue-7').strip(), self.sha)
        self.assertEqual(self.git('config', 'core.quotePath').strip(), 'true')

    def test_scratch_publishes_exact_verified_head_before_queue_and_retry_is_noop(self):
        result = self.invoke()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        calls = self.calls()
        operations = [c['args'][:2] for c in calls]
        self.assertEqual(operations, [['repo', 'view'], ['api', 'repos/fixture/project/contents/scripts/gates.json'],
                                      ['issue', 'create'], ['pr', 'list'],
                                      ['pr', 'create'], ['api', 'repos/fixture/project/labels?per_page=100'],
                                      ['issue', 'edit']])
        issue, pr, queue = calls[2], calls[4], calls[6]
        self.assertNotIn('anwisa:sortie', issue['args'])
        self.assertIn('type:process', issue['args'])
        self.assertNotIn('no-roadmap', issue['args'])
        self.assertTrue(pr['body'].startswith('Closes #7\n'))
        self.assertIn('tests-head ' + self.sha + ' passed 1 failed 0', pr['body'])
        self.assertNotIn('no-issue', pr['args'])
        self.assertIn('feature/issue-7', pr['args'])
        self.assertIn('anwisa:sortie', queue['args'])
        self.assertEqual(self.git('rev-parse', 'refs/remotes/origin/feature/issue-7').strip(), self.sha)
        self.assertEqual(self.git('branch', '--show-current').strip(), 'interactive/document')
        self.assertFalse((self.repo / '.sortie/scm.json').exists())
        again = self.invoke()
        self.assertEqual(again.returncode, 0, again.stdout + again.stderr)
        self.assertEqual(len(self.calls()), len(calls) + 1)  # Read-only repository check.

    def test_renamed_queue_label_is_used_once_the_repository_has_only_it(self):
        # 3.1 rename release A: never fail on, or recreate, the legacy queue label.
        result = self.invoke(FIXTURE_LABELS='anwisa:active,no-roadmap', FIXTURE_QUEUE='anwisa:active')
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn('anwisa:active', self.calls()[-1]['args'])

    def test_interrupted_pr_creation_reuses_issue_branch_and_existing_pr(self):
        first = self.invoke('interrupted-create')
        self.assertNotEqual(first.returncode, 0)
        self.assertFalse(any(c['args'][:2] == ['issue', 'edit'] for c in self.calls()))
        second = self.invoke()
        self.assertEqual(second.returncode, 0, second.stdout + second.stderr)
        ops = [c['args'][:2] for c in self.calls()]
        self.assertEqual(ops.count(['issue', 'create']), 1)
        self.assertEqual(ops.count(['pr', 'create']), 1)
        self.assertEqual(ops[-1], ['issue', 'edit'])

    def test_rerun_with_only_the_state_file_untracked_resumes(self):
        first = self.invoke('interrupted-create')
        self.assertNotEqual(first.returncode, 0)
        self.assertEqual(self.git('status', '--porcelain').strip(), '?? .sortie/')
        second = self.invoke()
        self.assertEqual(second.returncode, 0, second.stdout + second.stderr)
        self.assertEqual(self.calls()[-1]['args'][:2], ['issue', 'edit'])
        third = self.invoke()
        self.assertEqual(third.returncode, 0, third.stdout + third.stderr)
        self.assertIn('Already handed to Sortie: https://github.com/fixture/project/pull/8', third.stdout)

    def test_state_file_does_not_hide_other_changes(self):
        self.assertNotEqual(self.invoke('interrupted-create').returncode, 0)
        before = len(self.calls())
        for dirt in ('.sortie/progress.md', 'notes.txt', 'docs/scratch.md'):
            path = self.repo / dirt
            original = path.read_text() if path.exists() else None
            path.write_text('local edit\n')
            result = self.invoke()
            self.assertNotEqual(result.returncode, 0, dirt)
            self.assertIn('Commit the document first', result.stderr)
            path.write_text(original) if original is not None else path.unlink()
        self.assertEqual(len(self.calls()), before)  # Refused before any GitHub call.

    def test_red_verification_never_creates_or_queues_issue(self):
        result = self.invoke('red-tests')
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual([c['args'][:2] for c in self.calls()], [['repo', 'view']])
        self.assertFalse((self.repo / '.sortie/interactive-submit.json').exists())

    def test_supplier_repository_is_refused_before_verification_and_any_write(self):
        # ADR-014: nothing automated opens an issue in the supplier that this source's manifest
        # names. The checkout's own manifest names it too, so only that refusal stops the call,
        # and it comes before test-changed (red here) and before any GitHub write.
        supplier = json.loads((ROOT / '.anwisa/factory.json').read_text())['anwisaRepo']
        (self.repo / '.anwisa/factory.json').write_text(json.dumps({'anwisaRepo': supplier}))
        self.git('commit', '-am', 'supplier manifest')
        self.sha = self.git('rev-parse', 'HEAD').strip()
        result = self.invoke('red-tests', FIXTURE_REPO=supplier)
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn('interactive-submit: refused', result.stderr)
        self.assertIn('ADR-014', result.stderr)
        self.assertNotIn('test-changed failed', result.stderr)
        self.assertEqual([c['args'][:2] for c in self.calls()], [['repo', 'view']])
        self.assertFalse((self.repo / '.sortie/interactive-submit.json').exists())

    def test_code_dirty_main_and_foreign_repo_are_refused(self):
        result = self.invoke('foreign')
        self.assertNotEqual(result.returncode, 0)
        (self.repo / 'code.py').write_text('print(1)\n')
        self.assertNotEqual(self.invoke().returncode, 0)  # Uncommitted work.
        self.git('add', '.')
        self.git('commit', '-m', 'code')
        self.assertNotEqual(self.invoke().returncode, 0)  # Committed code.
        self.git('switch', 'main')
        self.assertNotEqual(self.invoke().returncode, 0)
        self.assertFalse(any(c['args'][0] == 'issue' for c in self.calls()))


if __name__ == '__main__':
    unittest.main()
