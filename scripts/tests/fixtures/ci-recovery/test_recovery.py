"""Actual rendered watchdog recovery command; only GitHub transport is substituted."""
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import unittest

REPO = Path(sys.argv.pop(1)).resolve()
ROOT = REPO / 'scripts/anwisa/mac'
SHA = 'c891178' + '0' * 33

FAKE_GH = '''import json, os, sys
from pathlib import Path
args = sys.argv[1:]
path = Path(os.environ['RECOVERY_API'])
api = json.loads(path.read_text())
with Path(os.environ['RECOVERY_CALLS']).open('a') as log:
    log.write(json.dumps(args) + '\\n')
if args[:2] == ['pr', 'view']:
    print(json.dumps(api['pr']))
else:
    endpoint = args[-1]
    if '--method' in args:
        if api.get('rerun_error'):
            sys.exit(1)
        api['reruns'] += 1
        path.write_text(json.dumps(api))
    else:
        answer = api[endpoint]
        if endpoint.endswith('/jobs?per_page=100') and 'pr_after_jobs' in api:
            api['pr'] = api.pop('pr_after_jobs')
            path.write_text(json.dumps(api))
        print(json.dumps([answer] if '--slurp' in args else answer))
'''


class Recovery(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.base = Path(self.tmp.name)
        spec = importlib.util.spec_from_file_location('render', ROOT / 'render.py')
        render = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(render)
        self.install = self.base / 'install'
        render.render(self.install, 'owner/game', str(self.install), 'game', 1, False,
                      trusted_authors=['owner-login', 'reviewer-login'], reviewer_login='reviewer-login')
        self.state = self.install / '.watchdog/ci-recovery'
        self.api_path = self.base / 'api.json'
        self.calls_path = self.base / 'calls.jsonl'
        bin_dir = self.base / 'bin'
        bin_dir.mkdir()
        gh = bin_dir / 'gh'
        gh.write_text(f'#!{sys.executable}\n{FAKE_GH}')
        gh.chmod(0o755)
        # The fixture's own variables; the real Sortie test gets them without the caller's credentials.
        self.fixture = dict(PATH=str(bin_dir) + os.pathsep + os.environ['PATH'],
                            RECOVERY_API=str(self.api_path), RECOVERY_CALLS=str(self.calls_path))
        self.env = dict(os.environ, **self.fixture)
        self.pr = dict(state='OPEN', isDraft=False, headRefOid=SHA, baseRefName='main',
                       mergeStateStatus='BLOCKED', reviewDecision='APPROVED')
        def check(id, suite, conclusion, completed):
            return dict(id=id, check_suite={'id': suite}, name='pr-body', app={'id': 15368},
                        head_sha=SHA, status='completed', conclusion=conclusion, completed_at=completed)
        # Older success FINISHES later; suite order still makes cancellation authoritative.
        self.api = {'pr': self.pr, 'reruns': 0,
                    'repos/owner/game/pulls?state=open&per_page=100': [{'number': 1215}],
                    'repos/owner/game/branches/main/protection/required_status_checks':
                        {'checks': [{'context': 'pr-body', 'app_id': 15368}]},
                    'repos/owner/game/rules/branches/main': [],
                    f'repos/owner/game/commits/{SHA}/check-runs?filter=all&per_page=100':
                        {'check_runs': [check(999, 10, 'success', '14:43:57Z'),
                                        check(102, 11, 'cancelled', '14:42:39Z')]},
                    f'repos/owner/game/actions/runs?head_sha={SHA}&per_page=100':
                        {'workflow_runs': [dict(id=40708020672, check_suite_id=10, head_sha=SHA,
                                               status='completed', conclusion='success'),
                                           dict(id=40708500866, check_suite_id=11, head_sha=SHA,
                                               status='completed', conclusion='cancelled')]},
                    'repos/owner/game/actions/runs/40708500866/jobs?per_page=100':
                        {'jobs': [{'labels': ['self-hosted', 'Linux', 'X64', 'gates']}]}}
        self.write_api()
        # Run the command actually wired into the rendered watchdog; deleting its call
        # fails the test before it can use a parallel test-only entry point.
        watchdog = (self.install / 'watchdog.sh').read_text()
        self.command = next((line for line in watchdog.splitlines()
                             if line.startswith('python3 -B "$DIR/ci-recovery.py"')), '')
        self.assertTrue(self.command, 'watchdog recovery call is missing')
        self.assertIn('cat "$STATE/ci-recovery/status"', watchdog)
        self.assertIn('ci-recovery/status', (self.install / 'check.sh').read_text())

    def write_api(self):
        self.api_path.write_text(json.dumps(self.api))

    def tick(self):
        self.env.update(DIR=str(self.install), REPO='owner/game', STATE=str(self.install / '.watchdog'))
        self.state.parent.mkdir(exist_ok=True)
        result = subprocess.run(['bash', '-e', '-c', self.command], env=self.env,
                                capture_output=True, text=True, timeout=30)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.api = json.loads(self.api_path.read_text())
        return (self.state / 'status').read_text()

    def checks(self):
        return self.api[f'repos/owner/game/commits/{SHA}/check-runs?filter=all&per_page=100']['check_runs']

    def set_failed_verify_verdict(self):
        protection = self.api['repos/owner/game/branches/main/protection/required_status_checks']
        protection['checks'][0]['context'] = 'verify'
        for check in self.checks():
            check['name'] = 'verify'
        self.checks()[1]['conclusion'] = 'failure'
        self.api['repos/owner/game/actions/runs/40708500866/jobs?per_page=100']['jobs'] = [
            {'name': 'verify (main)', 'labels': ['self-hosted']},
            {'name': 'verify-template', 'labels': ['self-hosted']},
            {'name': 'verify', 'labels': ['self-hosted']},
        ]

    def rerun_requests(self):
        calls = [json.loads(line) for line in self.calls_path.read_text().splitlines()]
        return [call for call in calls if '--method' in call]

    def test_idle_ticks_log_once_and_new_rerun_is_logged(self):
        self.api['pr']['mergeStateStatus'] = 'CLEAN'
        self.write_api()
        idle = self.tick()
        self.assertIn('no approved blocked PR', idle)
        self.assertEqual(self.tick(), idle)
        log = self.state.parent / 'restarts.log'
        self.assertEqual(log.read_text(), idle)
        self.api['pr']['mergeStateStatus'] = 'BLOCKED'
        self.write_api()
        rerun = self.tick()
        self.assertIn('reran cancelled required run 40708500866 once (self-hosted)', rerun)
        self.assertEqual(log.read_text(), idle + rerun)
        self.assertEqual(self.api['reruns'], 1)

    def test_newest_required_check_running_waits_and_completed_failure_reports(self):
        for status in ('queued', 'in_progress'):
            with self.subTest(status=status):
                self.checks()[1].update(status=status, conclusion=None)
                self.write_api()
                message = self.tick()
                self.assertIn('required checks still running; waiting', message)
                self.assertNotIn('operator check needed', message)
                self.assertEqual(self.api['reruns'], 0)
        self.checks()[1].update(status='completed', conclusion='failure')
        self.write_api()
        self.assertIn('operator check needed', self.tick())
        self.assertEqual(self.api['reruns'], 0)

    def test_newest_cancellation_rerun_once_across_restart_then_unblocked(self):
        self.assertIn('reran cancelled required run 40708500866 once (self-hosted)', self.tick())
        self.assertIn('already attempted', self.tick())
        self.assertEqual(self.api['reruns'], 1)
        self.assertNotIn('40708020672/rerun', self.calls_path.read_text())
        self.checks()[1]['conclusion'] = 'success'
        self.pr = self.api['pr']
        self.pr['mergeStateStatus'] = 'CLEAN'
        self.write_api()
        self.assertIn('no approved blocked PR', self.tick())
        self.assertEqual(self.api['reruns'], 1)

    def test_failed_verify_verdict_reruns_cancelled_workflow_once(self):
        self.set_failed_verify_verdict()
        self.write_api()
        self.assertIn('reran cancelled required run 40708500866 once (self-hosted)', self.tick())
        self.assertIn('already attempted', self.tick())
        self.assertEqual(self.rerun_requests(), [
            ['api', '--method', 'POST', 'repos/owner/game/actions/runs/40708500866/rerun'],
        ])
        self.assertEqual(self.api['reruns'], 1)

    def test_failed_verify_requires_a_matching_completed_cancellation(self):
        self.set_failed_verify_verdict()
        endpoint = f'repos/owner/game/actions/runs?head_sha={SHA}&per_page=100'
        run = self.api[endpoint]['workflow_runs'][1]
        for runs, message in (
                ([dict(run, status='in_progress', conclusion=None)], 'waiting for GitHub'),
                ([], 'no unique Actions run'),
                ([dict(run, head_sha='f' * 40)], 'no unique Actions run'),
                ([dict(run, check_suite_id=10)], 'no unique Actions run'),
                ([run, dict(run, id=42)], 'no unique Actions run'),
                ([dict(run, conclusion='failure')], 'operator check needed')):
            with self.subTest(runs=runs):
                self.api[endpoint]['workflow_runs'] = runs
                self.write_api()
                status = self.tick()
                self.assertEqual(self.rerun_requests(), [], status)
                self.assertIn(message, status)
        self.assertFalse((self.state / 'attempts.json').exists())

    def test_failed_verify_does_not_rerun_if_head_or_approval_changes(self):
        self.set_failed_verify_verdict()
        approved_pr = dict(self.api['pr'])
        for changed_pr in (dict(approved_pr, headRefOid='f' * 40),
                           dict(approved_pr, reviewDecision='CHANGES_REQUESTED')):
            with self.subTest(pr=changed_pr):
                self.api.update(pr=approved_pr, pr_after_jobs=changed_pr)
                self.write_api()
                self.assertIn('state changed; retry inspection next tick', self.tick())
                self.assertEqual(self.rerun_requests(), [])
        self.assertFalse((self.state / 'attempts.json').exists())

    def test_failed_verify_does_not_rerun_when_a_job_is_unconfirmed(self):
        self.set_failed_verify_verdict()
        jobs = 'repos/owner/game/actions/runs/40708500866/jobs?per_page=100'
        self.api[jobs]['jobs'][1]['labels'] = []
        self.write_api()
        self.assertIn('self-hosted execution unproven', self.tick())
        self.assertEqual(self.rerun_requests(), [])
        self.assertFalse((self.state / 'attempts.json').exists())

    def test_still_blocked_has_bounded_status_even_after_checks_succeed(self):
        self.tick()
        journal = self.state / 'attempts.json'
        attempts = json.loads(journal.read_text())
        for value in attempts.values():
            value['at'] -= 1201
        journal.write_text(json.dumps(attempts))
        self.checks()[1]['conclusion'] = 'success'
        self.write_api()
        self.assertIn('STILL BLOCKED after one recovery; operator check needed', self.tick())
        log = self.state.parent / 'restarts.log'
        previous = log.read_text()
        self.tick()
        self.assertEqual(log.read_text(), previous)
        self.assertEqual(self.api['reruns'], 1)

    def test_nonrequired_other_app_stale_head_and_older_cancellation_do_not_rerun(self):
        for variation in ('nonrequired', 'other-app', 'stale-head', 'older'):
            with self.subTest(variation=variation):
                checks = self.checks()
                saved = json.loads(json.dumps(checks))
                if variation == 'nonrequired':
                    checks[1]['name'] = 'optional'
                elif variation == 'other-app':
                    checks[1]['app']['id'] = 42
                elif variation == 'stale-head':
                    checks[1]['head_sha'] = 'f' * 40
                else:
                    checks[0]['conclusion'], checks[1]['conclusion'] = 'cancelled', 'success'
                self.write_api()
                self.tick()
                self.assertEqual(self.api['reruns'], 0)
                self.api[f'repos/owner/game/commits/{SHA}/check-runs?filter=all&per_page=100']['check_runs'] = saved

    def test_no_hosted_or_unknown_jobs_and_no_unapproved_draft_or_clean_pr(self):
        jobs = 'repos/owner/game/actions/runs/40708500866/jobs?per_page=100'
        for labels in ([], ['ubuntu-latest'], ['gates']):
            self.api[jobs] = {'jobs': [{'labels': labels}]}
            self.write_api()
            self.assertIn('self-hosted execution unproven', self.tick())
            self.assertEqual(self.api['reruns'], 0)
        self.api[jobs] = {'jobs': [{'labels': ['self-hosted']}, {'labels': ['ubuntu-latest']}]}
        self.write_api()
        self.assertIn('self-hosted execution unproven', self.tick())
        for field, value in (('reviewDecision', 'REVIEW_REQUIRED'), ('isDraft', True),
                             ('mergeStateStatus', 'CLEAN'), ('state', 'CLOSED')):
            saved = dict(self.api['pr'])
            self.api['pr'][field] = value
            self.write_api()
            self.tick()
            self.assertEqual(self.api['reruns'], 0)
            self.api['pr'] = saved

    def test_empty_review_decision_uses_latest_trusted_head_review(self):
        # Repos without required reviews report reviewDecision "" even after approval.
        self.api['pr']['reviewDecision'] = ''
        reviews = 'repos/owner/game/pulls/1215/reviews?per_page=100'
        def review(id, login, state, commit=SHA):
            return dict(id=id, user={'login': login}, state=state, commit_id=commit)
        for variation in (
                [review(1, 'stranger', 'APPROVED')],
                [review(1, 'reviewer-login', 'APPROVED', 'f' * 40)],
                [review(1, 'reviewer-login', 'APPROVED'), review(2, 'owner-login', 'CHANGES_REQUESTED')],
                [review(1, 'reviewer-login', 'DISMISSED')]):
            with self.subTest(reviews=variation):
                self.api[reviews] = variation
                self.write_api()
                self.assertIn('no approved blocked PR', self.tick())
                self.assertEqual(self.api['reruns'], 0)
        self.api[reviews] = [review(1, 'owner-login', 'CHANGES_REQUESTED'),
                             review(2, 'reviewer-login', 'APPROVED'), review(3, 'stranger', 'CHANGES_REQUESTED'),
                             review(4, 'owner-login', 'COMMENTED')]
        self.write_api()
        self.assertIn('reran cancelled required run 40708500866 once (self-hosted)', self.tick())
        self.assertEqual(self.api['reruns'], 1)

    def test_failed_rerun_request_is_not_retried(self):
        self.api['rerun_error'] = True
        self.write_api()
        self.assertIn('rerun request failed; attempt consumed', self.tick())
        self.tick()
        self.assertEqual(len(self.rerun_requests()), 1)

    def test_ruleset_context_recovery_and_corrupt_journal_refusal(self):
        self.api['repos/owner/game/branches/main/protection/required_status_checks'] = {}
        self.api['repos/owner/game/rules/branches/main'] = [
            {'type': 'required_status_checks', 'parameters': {'required_status_checks': [
                {'context': 'pr-body', 'integration_id': 15368}]}}]
        self.write_api()
        self.assertIn('reran cancelled required run', self.tick())
        journal = self.state / 'attempts.json'
        journal.write_text('{corrupt')
        self.assertIn('state unreadable; operator check needed', self.tick())
        self.assertEqual(self.api['reruns'], 1)

    def test_real_sortie_auto_merge_after_recovery(self):
        source = os.environ.get('SORTIE_SOURCE_DIR')
        if not source:
            self.skipTest('real Sortie source supplied by anwisa-template CI')
        # Same pinned archive and patch order as ci.py. Never modify the supplied source.
        spec = importlib.util.spec_from_file_location('ci', REPO / 'scripts/anwisa/ci.py')
        ci = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(ci)
        build = self.base / 'sortie'
        build.mkdir()
        with tempfile.TemporaryFile() as archive:
            subprocess.run(['git', '-C', source, 'archive', ci.COMMIT], stdout=archive, check=True)
            archive.seek(0)
            with tarfile.open(fileobj=archive) as bundle:
                bundle.extractall(build, filter='data')
        for name in ci.PATCHES:
            subprocess.run(['git', 'apply', str(ROOT / f'sortie-{name}.patch')], cwd=build, check=True)
        target = build / 'internal/orchestrator/ci_recovery_test.go'
        shutil.copyfile(Path(__file__).with_name(target.name), target)
        env = ci.go_test_env(**self.fixture, RECOVERY_COMMAND=self.command, DIR=str(self.install), REPO='owner/game',
                             STATE=str(self.install / '.watchdog'))
        self.state.parent.mkdir(exist_ok=True)
        result = subprocess.run(['go', 'test', './internal/orchestrator', '-run', '^TestWatchdogCancelledRequiredRunThenMerge$',
                                 '-count=1', '-v'], cwd=build, env=env, capture_output=True, text=True, timeout=240)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn('PASS: TestWatchdogCancelledRequiredRunThenMerge', result.stdout)


if __name__ == '__main__':
    unittest.main()
