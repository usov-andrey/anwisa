"""Rendered report entry points; substitute only the external GitHub process."""
import copy
import json
import os
from pathlib import Path
import re
import sqlite3
import subprocess
import sys
import tempfile
import unittest
from datetime import datetime, timedelta, timezone

ROOT = Path(sys.argv.pop(1))
TEMPLATE = ROOT / 'scripts/anwisa/mac'
PROJECT = 'owner/example'
SOURCE = 'owner/anwisa'
SESSIONS = json.loads(Path(__file__).with_name('process-sessions.json').read_text())
BODY = ('| repo | PR | review (UTC) | kind |\n|---|---|---|---|\n'
        f'| {PROJECT} | 974 | 2026-10-22T17:00:28Z | body-only |\n'
        f'| {PROJECT} | 987 | 2026-10-22T18:42:18Z | body-only |\n'
        f'| {PROJECT} | 992 | 2026-10-23T00:36:18Z | mixed |\n')
# Made-up accounts; the template has no built-in owner or reviewer.
OWNER_ARGS = ['--trusted-author', 'owner-login', '--trusted-author', 'reviewer-login', '--reviewer-login', 'reviewer-login']


class ProcessCosts(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.base = Path(tmp.name)
        self.install = self.base / 'install'
        self.env = dict(os.environ, PATH=str(self.base) + os.pathsep + os.environ['PATH'])
        self.command(sys.executable, TEMPLATE / 'render.py', '--repo', PROJECT, '--dir', self.install,
                     '--name', 'game', '--slots', '3', '--output', self.install, *OWNER_ARGS,
                     '--process-cost-repo', SOURCE)
        self.sessions = copy.deepcopy(SESSIONS)
        mixed = dict(self.sessions[0], id=900, identifier='971', rule_name='review',
                     started_at='2026-10-23T00:35:00Z', completed_at='2026-10-23T00:40:00Z', total_tokens=100)
        self.sessions.append(mixed)
        self.issues = [{'number': 3603, 'state': 'closed', 'body': BODY}]
        self.parent = {'number': 3547, 'repository_url': 'https://api.github.com/repos/' + SOURCE}
        self.data = {}
        for pr, task, timestamp in [(974, 961, '2026-10-22T17:00:28Z'),
                                    (987, 984, '2026-10-22T18:42:18Z'),
                                    (992, 971, '2026-10-23T00:36:18Z')]:
            self.data[f'pr view {pr} --repo {PROJECT} --json closingIssuesReferences,headRefName'] = {
                'closingIssuesReferences': [{'number': task, 'repository': {'owner': {'login': PROJECT.split('/')[0]}, 'name': PROJECT.split('/')[1]}}],
                'headRefName': f'feature/issue-{task}'}
            self.data[f'api --paginate --slurp repos/{PROJECT}/pulls/{pr}/reviews?per_page=100'] = [[{
                'state': 'CHANGES_REQUESTED', 'submitted_at': timestamp, 'commit_id': 'head'}]]
        self.ci = [
            {'id': 1, 'head_branch': 'feature/issue-961', 'pull_requests': [], 'created_at': '2026-10-22T17:27:00Z'},
            {'id': 2, 'head_branch': 'feature/issue-984', 'pull_requests': [], 'created_at': '2026-10-22T18:48:00Z'},
            {'id': 3, 'head_branch': 'other', 'pull_requests': [], 'created_at': '2026-10-22T17:27:00Z'},
            {'id': 4, 'head_branch': 'feature/issue-961', 'pull_requests': [], 'created_at': '2026-10-22T17:20:00Z'},
        ]
        gh = self.base / 'gh'
        gh.write_text('#!' + sys.executable + '\n' + '''import json,sys
from pathlib import Path
base=Path(__file__).parent
args=sys.argv[1:]
with (base/'calls').open('a') as f: f.write(' '.join(args)+'\\n')
if args[:2] == ['issue','edit']:
    (base/'published').write_text(Path(args[args.index('--body-file')+1]).read_text())
    sys.exit(0)
data=json.loads((base/'github.json').read_text())
value=data.get(' '.join(args), [])
if value is None: sys.exit(1)
print(json.dumps(value))
''')
        gh.chmod(0o755)

    def command(self, *args):
        result = subprocess.run([str(a) for a in args], capture_output=True, text=True,
                                env=self.env, timeout=30)
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout

    def report(self, since='2026-10-22T00:00:00Z', until='2026-10-24T00:00:00Z', install=None):
        install = install or self.install
        self.data[f'api --paginate --slurp repos/{SOURCE}/issues?state=all&labels=process-cost&per_page=100'] = [self.issues]
        self.data[f'api repos/{SOURCE}/issues/3603/parent'] = self.parent
        self.data[f'api --paginate --slurp repos/{PROJECT}/actions/runs?per_page=100&created=2026-10-22..2026-10-22'] = (
            [{'workflow_runs': self.ci}] if self.ci is not None else None)
        (self.base / 'github.json').write_text(json.dumps(self.data))
        db = install / 'sortie.db'
        db.unlink(missing_ok=True)
        con = sqlite3.connect(db)
        columns = list(self.sessions[0]) + ['error']
        con.execute('create table run_history(' + ','.join(columns) + ')')
        for row in self.sessions:
            con.execute('insert into run_history values(' + ','.join('?' for _ in columns) + ')',
                        [row.get(k, '') for k in columns])
        con.commit()
        con.close()
        window = (['--since', since] if since else []) + (['--until', until] if until else [])
        return self.command(sys.executable, '-B', install / 'runs-report.py',
                            'game=' + str(install) + '=' + PROJECT, *window)

    def task_rows(self, report):
        section = report.split('## By issue')[1].split('## Pauses')[0]
        return [[c.strip() for c in row.strip('|').split('|')] for row in section.splitlines() if row.startswith('| game |')]

    def test_historical_sessions_move_once_and_mixed_stays(self):
        text = self.report()
        self.assertIn('Window: 2026-10-22T00:00:00Z — 2026-10-24T00:00:00Z;', text)
        self.assertIn(f'{SOURCE}#3547: 2 returns | 2 | 4 | 1826 | 11372062 | 2 |', text)
        self.assertIn('PR 992', text)
        self.assertIn('(mixed; not subtracted)', text)
        self.assertIn('sessions 96, 102; CI: 1.', text)
        self.assertIn('sessions 111, 113; CI: 2.', text)
        rows = self.task_rows(text)
        for task, ids in [('961', {96, 102}), ('984', {111, 113})]:
            row = next(r for r in rows if r[1] == PROJECT + '#' + task)
            expected = [r for r in self.sessions if r['identifier'] == task and r['id'] not in ids]
            self.assertEqual(int(row[2]), len(expected))
            self.assertEqual(row[9], f"{sum(r['total_tokens'] for r in expected) / 1e6:.1f}")
        self.assertEqual(sum(int(r[2]) for r in rows), len(self.sessions))
        self.assertEqual(next(r for r in rows if r[1] == PROJECT + '#971')[2], '1')
        self.issues.append(dict(self.issues[0], number=3604))
        self.data[f'api repos/{SOURCE}/issues/3604/parent'] = self.parent
        self.assertIn('| 2 | 4 | 1826 | 11372062 | 2 |', self.report())

    def test_default_report_is_stable_and_sync_skips_unchanged_data(self):
        now = datetime.now(timezone.utc)
        self.sessions = [dict(self.sessions[0],
                              started_at=(now - timedelta(hours=2)).strftime('%Y-%m-%dT%H:%M:%SZ'),
                              completed_at=(now - timedelta(hours=1)).strftime('%Y-%m-%dT%H:%M:%SZ'))]
        self.issues = []
        first = self.report(None, None)
        # Assert the stable header too: this catches churn even within the same clock second.
        self.assertIn('Window: 24 h;', first)
        self.assertEqual(first, self.report(None, None))
        (self.install / 'runs-issue').write_text('20')
        self.command('bash', self.install / 'runs-sync.sh')
        self.assertEqual((self.base / 'published').read_text(), first)
        self.command('bash', self.install / 'runs-sync.sh')
        edits = [line for line in (self.base / 'calls').read_text().splitlines()
                 if line.startswith('issue edit ')]
        self.assertEqual(len(edits), 1)

    def test_runs_issue_payload_with_and_without_profile_producer(self):
        # The body runs-sync.sh publishes into the runs issue, with and without an external report producer.
        now = datetime.now(timezone.utc)
        def ts(hours):
            return (now - timedelta(hours=hours)).strftime('%Y-%m-%dT%H:%M:%SZ')
        self.sessions = [dict(self.sessions[0], id=1, status='succeeded', started_at=ts(3), completed_at=ts(2.5),
                              tokens_measured=0),
                         dict(self.sessions[0], id=2, status='failed', started_at=ts(2), completed_at=ts(1))]
        self.issues = []
        profiled = self.base / 'profiled'
        profile = self.base / 'profile'
        profile.mkdir()
        (profile / 'anwisa-profile.json').write_text(json.dumps({'hooks': {'report_producers': ['report.sh']}}))
        (profile / 'report.sh').write_text("""printf '\n## Profile summary\n' >> "$body.new"
""")
        self.command(sys.executable, TEMPLATE / 'render.py', '--repo', PROJECT, '--dir', profiled,
                     '--name', 'game', '--slots', '3', '--output', profiled, *OWNER_ARGS, '--profile-dir', profile)
        self.env['HOME'] = str(self.base / 'home')
        for install in (self.install, profiled):
            with self.subTest(profile=install == profiled):
                self.report(None, None, install)
                (install / 'runs-issue').write_text('20')
                (self.base / 'published').unlink(missing_ok=True)
                self.command('bash', install / 'runs-sync.sh')
                body = (self.base / 'published').read_text()
                for heading in ('## Summary by process and model', '## By issue', '## Pauses between runs of an issue',
                                '## Runs (newest first)', '## Process rules'):
                    self.assertIn('\n' + heading + '\n', body)
                self.assertEqual('\n## Profile summary\n' in body, install == profiled)
                self.assertIn('| no reason found [inferred] |', body)
                self.assertIn('| partial |', body)
                self.assertIsNone(re.search('[\u0400-\u04ff]', body), body)

    def test_bad_receipts_warn_without_subtracting_or_crashing(self):
        self.parent = None
        self.assertIn(f'{SOURCE}#3603: missing parent', self.report())
        self.parent = {'number': 3547, 'repository_url': 'https://api.github.com/repos/' + SOURCE}
        self.issues[0]['body'] = 'no table'
        self.assertIn(f'{SOURCE}#3603: missing process-cost table', self.report())
        self.issues[0]['body'] = BODY.replace('974', '99999').splitlines()[:3]
        self.issues[0]['body'] = '\n'.join(self.issues[0]['body'])
        self.data[f'pr view 99999 --repo {PROJECT} --json closingIssuesReferences,headRefName'] = None
        text = self.report()
        self.assertIn('PR 99999', text)
        self.assertIn('unknown PR', text)
        self.assertNotIn('process rules →', text)

    def test_boundary_missing_session_and_ci_unavailable(self):
        text = self.report('2026-10-22T17:10:00Z', '2026-10-22T17:40:00Z')
        self.assertIn('| 1 | 1 | 118 | 1023548 | 1 |', text)
        self.ci = None
        self.assertIn('| 2 | 4 | 1826 | 11372062 | unknown |', self.report())
        self.sessions = [r for r in self.sessions if r['id'] != 102]
        self.assertIn('next implementer session missing', self.report())
        self.sessions.append(dict(next(r for r in self.sessions if r['id'] == 111), id=901))
        self.assertIn('review session missing or ambiguous', self.report())


if __name__ == '__main__':
    unittest.main()
