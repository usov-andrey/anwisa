"""Run the first-run CLI on a made-up repository; only Claude Code and GitHub are simulated."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(sys.argv.pop(1)).resolve()
CLI = ROOT / 'scripts/anwisa/first-run.py'
CLAUDE = '''#!/usr/bin/env python3
import json, os, subprocess, sys
from pathlib import Path
Path(os.environ['FIXTURE'], 'session.json').write_text(json.dumps({
    'env': sorted(os.environ), 'remotes': subprocess.check_output(['git', 'remote'], text=True)}))
Path(os.environ['FIXTURE'], 'prompt.txt').write_text(sys.stdin.read())
Path('app.js').write_text('changed by the scan')
print(json.dumps({'structured_output': json.loads(Path(os.environ['FIXTURE'], 'answer.json').read_text()),
                  'modelUsage': {}}))
'''
# Keeps issues in a file, so a repeated command sees what the first one filed.
GH = '''#!/usr/bin/env python3
import json, os, sys
from pathlib import Path
store = Path(os.environ['FIXTURE'], 'issues.json')
issues = json.loads(store.read_text()) if store.exists() else []
path = next(arg for arg in sys.argv if arg.startswith('repos/')).split('example-org/example-app/')[1]
payload = json.loads(sys.stdin.read()) if '--input' in sys.argv else None
if path.startswith('compare/'):
    answer = {'behind_by': int(os.environ.get('BEHIND', '0')), 'ahead_by': int(os.environ.get('AHEAD', '0'))}
elif path.startswith('issues?'):
    answer = [issues]
elif path == 'issues':
    number = len(issues) + 1
    answer = {'id': 100 + number, 'number': number, 'state': 'open', 'labels': [], 'blocked_by': [],
              'html_url': f'https://example.invalid/issues/{number}', **payload}
    issues.append(answer)
else:
    issue = issues[int(path.split('/')[1]) - 1]
    if path.endswith('/labels'):
        if os.environ.get('LABELS_FAIL'): sys.exit(1)
        issue['labels'] += [{'name': name} for name in payload['labels']]
    elif payload:
        issue['blocked_by'].append({'id': payload['issue_id']})
    answer = issue['blocked_by']
store.write_text(json.dumps(issues))
print(json.dumps(answer))
'''


def recommendation(title, **changes):
    return {'title': title, 'kind': 'improvement', 'visible': False, 'benefit': 'Helps.',
            'evidence': [{'path': 'app.js', 'line': 2, 'shows': 'the cause'}], 'reproduction': 'node app.js',
            'acceptance': ['It works.'], 'do_not_change': '', 'size': 'S', 'depends_on': [], **changes}


class FirstRun(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix='anwisa-first-run-test-')
        self.addCleanup(temporary.cleanup)
        self.work = Path(temporary.name).resolve()
        tools = self.work / 'tools'
        tools.mkdir()
        for name, text in (('claude', CLAUDE), ('gh', GH)):
            (tools / name).write_text(text)
            (tools / name).chmod(0o755)
        self.env = {**os.environ, 'FIXTURE': str(self.work), 'PATH': str(tools) + os.pathsep + os.environ['PATH']}
        self.checkout = self.work / 'checkout'
        (self.checkout / 'old').mkdir(parents=True)
        (self.checkout / 'app.js').write_text('one\ntwo\nthree\n')
        (self.checkout / 'old/app.js').write_text('line\n' * 50)
        (self.checkout / 'notes.txt').write_text('not code\n' * 500)
        for args in (['init', '-q', '-b', 'main'], ['add', '.'],
                     ['-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.invalid', 'commit', '-qm', 'x']):
            subprocess.run(['git', '-C', str(self.checkout), *args], check=True)
        self.install = self.work / 'install'
        (self.install / 'anwisa/.anwisa').mkdir(parents=True)
        (self.install / 'render-inputs.json').write_text(json.dumps({'repo': 'example-org/example-app'}))
        (self.install / 'label-names.json').write_text((ROOT / 'scripts/anwisa/mac/label-names.json').read_text())
        (self.install / 'anwisa/.anwisa/factory.json').write_text(json.dumps({'anwisaRepo': 'example-org/supplier'}))
        self.items = [recommendation('Show the score', visible=True, depends_on=[3]),
                      recommendation('Fix the timer', kind='defect'),
                      recommendation('Test the score', kind='check')]

    def run_cli(self, *args, **env):
        return subprocess.run([sys.executable, '-B', str(CLI), *map(str, args)], capture_output=True, text=True,
                              stdin=subprocess.DEVNULL, env={**self.env, **env}, timeout=60)

    def plan(self, *args):
        (self.work / 'answer.json').write_text(json.dumps(
            {'project': 'A game.', 'run': 'node app.js', 'checks': [], 'recommendations': self.items}))
        return self.run_cli('plan', '--checkout', self.checkout, '--output', self.work / 'plan', *args,
                            **dict.fromkeys(('GH_TOKEN', 'ANTHROPIC_API_KEY'), 'made-up'))

    def queue(self, *args, **env):
        return self.run_cli('queue', '--plan', self.work / 'plan/plan.json', '--install', self.install, *args, **env)

    def issues(self):
        store = self.work / 'issues.json'
        return json.loads(store.read_text()) if store.exists() else []

    def test_scan_counts_code_in_scope_and_leaves_the_checkout_alone(self):
        refused = self.plan('--max-lines', '10')
        self.assertEqual(refused.returncode, 1)
        self.assertIn('53 source lines in scope, the limit is 10', refused.stderr)
        self.assertIn('old 50', refused.stderr)
        self.assertFalse((self.work / 'prompt.txt').exists(), 'no agent starts over the limit')
        result = self.plan('--max-lines', '10', '--exclude', 'old/')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.checkout / 'app.js').read_text(), 'one\ntwo\nthree\n')
        session = json.loads((self.work / 'session.json').read_text())
        self.assertEqual(session['remotes'], '', 'a push has nowhere to go')
        self.assertNotIn('GH_TOKEN', session['env'])
        self.assertIn('ANTHROPIC_API_KEY', session['env'], 'Claude Code keeps its own login')
        scan = json.loads((self.work / 'plan/plan.json').read_text())['scan']
        self.assertEqual((scan['lines'], scan['files']), (3, 1))
        self.assertIn('Leave out: old.', (self.work / 'prompt.txt').read_text())
        self.assertIn('Work order: 3, 1, 2.', (self.work / 'plan/plan.md').read_text())

    def test_plan_without_real_evidence_or_order_is_refused(self):
        proof = {'path': 'app.js', 'line': 1, 'shows': 'x'}
        for change, error in [({'evidence': [{**proof, 'path': 'gone.js'}]}, 'missing file gone.js'),
                              ({'evidence': [{**proof, 'path': '../outside'}]}, 'missing file ../outside'),
                              ({'evidence': [{**proof, 'line': 4}]}, 'past its end'),
                              ({'evidence': [{**proof, 'path': 'notes.txt'}]}, 'no evidence in the scanned files'),
                              ({'visible': False}, 'visible result'),
                              ({'depends_on': [1]}, 'circle')]:
            with self.subTest(error=error):
                original = self.items[0]
                self.items[0] = {**original, **change}
                result = self.plan()
                self.items[0] = original
                self.assertEqual(result.returncode, 1, result.stdout)
                self.assertIn(error, result.stderr)
                self.assertFalse((self.work / 'plan').exists())

    def test_nothing_is_queued_without_consent_or_for_an_unknown_commit(self):
        self.assertEqual(self.plan().returncode, 0)
        result = self.queue()
        self.assertEqual(result.returncode, 1)
        self.assertIn('consent needed', result.stderr)
        self.assertIn('Show the score', result.stdout)
        self.assertIn('implement, review and merge them without further questions', result.stdout)
        (self.install / 'render-inputs.json').write_text(json.dumps({'repo': 'example-org/example-app', 'merge': 'owner'}))
        self.assertIn('approved pull requests wait for you to merge', self.queue().stdout)
        self.assertIn('scan the current main again', self.queue('--yes', BEHIND='1').stderr)
        self.assertIn('main has 2 newer commits', self.queue(AHEAD='2').stdout)
        self.assertIn('invalid positions value', self.queue('--yes', '--only', '1,x').stderr)
        self.assertIn('lacks needed recommendations: [3]', self.queue('--yes', '--only', '1').stderr)
        (self.install / 'render-inputs.json').write_text(json.dumps({'repo': 'example-org/supplier'}))
        self.assertIn('ADR-014', self.queue('--yes').stderr)
        self.assertEqual(self.issues(), [])

    def test_queue_files_each_task_once_and_labels_it_after_its_dependencies(self):
        self.assertEqual(self.plan().returncode, 0)
        interrupted = self.queue('--yes', LABELS_FAIL='1')
        self.assertEqual(interrupted.returncode, 1)
        filed = self.issues()
        self.assertEqual([issue['labels'] for issue in filed], [[]])
        # A label from someone else does not mean that the issue is queued.
        filed[0]['labels'] = [{'name': 'triage'}]
        (self.work / 'issues.json').write_text(json.dumps(filed))
        for _ in range(2):
            result = self.queue('--yes')
            self.assertEqual(result.returncode, 0, result.stderr)
        issues = self.issues()
        self.assertEqual([issue['title'] for issue in issues], ['Test the score', 'Show the score', 'Fix the timer'])
        self.assertEqual([[label['name'] for label in issue['labels']] for issue in issues],
                         [['triage', 'anwisa:sortie'], ['anwisa:sortie'], ['anwisa:sortie']])
        self.assertEqual([issue['blocked_by'] for issue in issues], [[], [{'id': 101}], []])
        self.assertIn('- **AC-1:** It works.', issues[0]['body'])
        self.assertIn('`app.js:2`: the cause', issues[0]['body'])


if __name__ == '__main__':
    unittest.main()
