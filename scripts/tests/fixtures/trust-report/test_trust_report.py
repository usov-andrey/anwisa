"""Installed trust-report.py on authored gh answers; substitute only the external GitHub process."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(sys.argv.pop(1))
TEMPLATE = ROOT / 'scripts/anwisa/mac'
FIXTURES = Path(__file__).parent
WINDOW = ['--since', '2026-10-22T00:00:00Z', '--until', '2026-10-30T00:00:00Z']
FIXTURE_TEXT = 'Fixture text that must not reach the report'
DEFECTS = 'api --paginate --slurp repos/owner/game/issues?state=all&labels=type:defect&since=2026-10-22T00:00:00Z&per_page=100'
SEARCH = 'graphql search repo:owner/game is:pr updated:>=2026-10-22T00:00:00Z created:<2026-10-30T00:00:00Z'
# gh answers are keyed by the REST command line; GraphQL calls by search text and cursor, or by
# the commit SHAs of one batch, so the fixture does not repeat the query text.
FAKE_GH = '''import json, re, sys
from pathlib import Path
base = Path(__file__).parent
args = sys.argv[1:]
with (base / 'calls').open('a') as f:
    f.write(' '.join(a.split(chr(10))[0] for a in args) + chr(10))
if args[:2] == ['api', 'graphql']:
    fields = dict(a.split('=', 1) for a in args[2:] if a != '-f')
    if 'q' in fields:
        key = ' '.join(['graphql search', fields['q']] + ([fields['cursor']] if 'cursor' in fields else []))
    else:
        key = 'graphql commits ' + ' '.join(re.findall(r'oid: "([0-9a-f]+)"', fields['query']))
else:
    key = ' '.join(args)
data = json.loads((base / 'github.json').read_text())
if key not in data:
    sys.exit('unexpected gh call: ' + key)
print(json.dumps(data[key]))
'''


class TrustReport(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.base = Path(tmp.name)
        self.install = self.base / 'install'
        self.env = dict(os.environ, PATH=str(self.base) + os.pathsep + os.environ['PATH'])
        profile = self.base / 'profile'
        profile.mkdir()
        (profile / 'anwisa-profile.json').write_text(json.dumps({'hooks': {'trust_counts': ['counts.json']}}))
        (profile / 'counts.json').write_text(json.dumps({
            'label': 'Fixture events', 'unit': 'event', 'events': '.watchdog/fixture-events.jsonl', 'limit': 12}))
        self.render(self.install, '--profile-dir', profile)
        (self.base / 'github.json').write_text((FIXTURES / 'github.json').read_text())
        (self.install / '.watchdog').mkdir(exist_ok=True)
        self.launches = self.install / '.watchdog/fixture-events.jsonl'
        self.launches.write_text((FIXTURES / 'fixture-events.jsonl').read_text())
        gh = self.base / 'gh'
        gh.write_text('#!' + sys.executable + '\n' + FAKE_GH)
        gh.chmod(0o755)

    def render(self, install, *args):
        self.run_ok(sys.executable, TEMPLATE / 'render.py', '--repo', 'owner/game', '--dir', install,
                    '--name', 'game', '--slots', '2', *args, '--output', install,
                    '--trusted-author', 'owner-login', '--trusted-author', 'reviewer-login',
                    '--reviewer-login', 'reviewer-login')

    def run_ok(self, *args):
        result = subprocess.run([str(a) for a in args], capture_output=True, text=True, env=self.env, timeout=60)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return result.stdout

    def report(self, install=None):
        install = install or self.install
        return self.run_ok(sys.executable, '-B', install / 'trust-report.py', '--repo', 'owner/game',
                           '--install', install, *WINDOW)

    def calls(self):
        path = self.base / 'calls'
        return path.read_text().splitlines() if path.exists() else []

    def row(self, text, number):
        return next(line for line in text.splitlines() if line.startswith(f'| {number}. '))

    def test_no_reviewers_stops_before_github(self):
        # No built-in reviewer accounts: a receipt without trusted_authors needs --reviewer.
        receipt = self.install / 'render-inputs.json'
        receipt.write_text(json.dumps({k: v for k, v in json.loads(receipt.read_text()).items()
                                       if k != 'trusted_authors'}))
        result = subprocess.run([sys.executable, '-B', str(self.install / 'trust-report.py'), '--repo', 'owner/game',
                                 '--install', str(self.install), *WINDOW],
                                capture_output=True, text=True, env=self.env, timeout=60)
        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
        self.assertIn('--reviewer is required', result.stderr)
        self.assertEqual(self.calls(), [])

    def test_blank_reviewer_stops_before_github(self):
        # A blank login, from --reviewer or an authored receipt, must not stand for "no reviewers".
        receipt = self.install / 'render-inputs.json'
        valid = receipt.read_text()
        for name, extra, authors in (('cli', ['--reviewer', ''], None),
                                     ('cli-space', ['--reviewer', 'owner-login', '--reviewer', '  '], None),
                                     ('receipt', [], ['owner-login', ' '])):
            with self.subTest(name=name):
                inputs = json.loads(valid)
                if authors is not None:
                    inputs['trusted_authors'] = authors
                receipt.write_text(json.dumps(inputs))
                result = subprocess.run([sys.executable, '-B', str(self.install / 'trust-report.py'), '--repo',
                                         'owner/game', '--install', str(self.install), *WINDOW, *extra],
                                        capture_output=True, text=True, env=self.env, timeout=60)
                self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
                self.assertIn('reviewer logins must be nonempty', result.stderr)
                self.assertEqual(self.calls(), [])
                self.assertFalse((self.install / '.state/trust-report').exists())

    def test_numbers_from_one_cached_pass(self):
        self.assertTrue((self.install / 'runs-report.py').exists())
        cache = self.install / '.state/trust-report/2026-10-30.json'
        cache.parent.mkdir(parents=True)
        legacy = {'owner/game 2026-10-22T00:00:00Z 2026-10-30T00:00:00Z owner-login,reviewer-login': {
            'version': 2, 'repo': 'owner/game', 'since': WINDOW[1], 'until': WINDOW[3], 'incomplete': [],
            'defects': [], 'merged': [{'number': 11, 'issue': '901'}],
            'reviews': [], 'checks': {}, 'statuses': {}}}
        cache.write_text(json.dumps(legacy))
        text = self.report()
        self.assertIn('Window: 2026-10-22T00:00:00Z — 2026-10-30T00:00:00Z; gh calls: 7.', text)
        self.assertEqual(len(self.calls()), 7)
        self.assertIn('| 3; `class:regression` 1, analysed without regression 1, not analysed 1 |', self.row(text, 1))
        self.assertEqual(self.row(text, 2), '| 2. defects found by the owner | 3 of 4 (75%) |')
        self.assertIn('\n- owner defects not analysed: https://github.com/owner/game/issues/1002\n', text)
        self.assertIn('\n- defects with source not recorded: none\n', text)
        defects = next(iter(json.loads(cache.read_text()).values()))['defects']
        self.assertEqual(defects, [
            {'number': 1001, 'owner': True, 'regression': True},
            {'number': 1002, 'owner': True, 'regression': None},
            {'number': 1003, 'owner': False, 'regression': False},
            {'number': 1006, 'owner': True, 'regression': False},
        ])
        # Red at review time: a failed pr-body run before the review. The retired roadmap-link
        # status is ignored. Not red: a re-run green before the review, a
        # failure that completed after it, a pending status over an older failure. An untrusted
        # reviewer and a review after the window are not counted.
        self.assertIn('| 1 of 5 (20%) |', self.row(text, 3))
        self.assertIn('/pull/11#pullrequestreview-2310 (pr-body)', text)
        self.assertNotIn('/pull/12#pullrequestreview-2410 (roadmap-link)', text)
        # Issues 901 (two merged PRs, counted once) and 902 (closing reference of this repository);
        # the other-install row and the PR merged after the window are left out.
        self.assertIn('| median 4.5, mean 4.5, total 9; above 12: 0 of 2 (0%) |', self.row(text, 4))
        self.assertEqual(self.row(text, 5),
                         '| 5. Change requests per merged PR | median 0.5, mean 1.0, largest 3; '
                         '0: 2 of 4 (50%), 1: 1 of 4 (25%), 2 or more: 1 of 4 (25%) |')
        self.assertEqual(self.row(text, 6), '| 6. Change requests on a red code check | '
                         '3 of 5 (60%); contexts: fixture-compile (3), fixture-package (1) |')
        self.assertEqual(self.row(text, 7), '| 7. Repeat change requests on the same head | 1 of 5 (20%) |')
        self.assertIn('\n- PRs with 3 or more change requests: https://github.com/owner/game/pull/11 (3)\n', text)
        self.assertTrue(text.endswith('- PRs with repeat change requests: https://github.com/owner/game/pull/11 (1)\n'))
        self.assertIn('Merged PRs without an issue (not in 4): 1.', text)
        self.assertIn('https://github.com/owner/game/issues/1001', text.split('- regressions:')[1].splitlines()[0])
        self.assertNotIn(FIXTURE_TEXT, text)
        self.assertNotIn(FIXTURE_TEXT, cache.read_text())

        with self.launches.open('a') as f:
            for i in range(7):
                f.write(json.dumps(dict(install='game', issue='901', session='more', role='implement', agent='codex',
                                        ts=f'2026-10-27T0{i}:00:00Z', kind='play', cmd='start_stop_play')) + '\n')
        again = self.report()
        self.assertIn('gh calls: 0 (cached data).', again)
        self.assertEqual(len(self.calls()), 7)
        self.assertEqual(self.row(again, 3), self.row(text, 3))
        for number in (1, 2, 5, 6, 7):
            self.assertEqual(self.row(again, number), self.row(text, number))
        self.assertIn('| median 8, mean 8.0, total 16; above 12: 1 of 2 (50%) |', self.row(again, 4))
        self.assertIn('https://github.com/owner/game/issues/901 (13)', again)

    def test_missing_defect_source_is_excluded_from_the_share(self):
        path = self.base / 'github.json'
        fixture = json.loads(path.read_text())
        fixture[DEFECTS][0].append({'number': 1007, 'created_at': '2026-10-28T08:00:00Z',
                                    'labels': [{'name': 'type:defect'}]})
        path.write_text(json.dumps(fixture))
        for _ in range(2):
            text = self.report()
            self.assertEqual(self.row(text, 2), '| 2. defects found by the owner | 3 of 4 (75%); source not recorded 1 |')
            self.assertIn('\n- defects with source not recorded: https://github.com/owner/game/issues/1007\n', text)
        self.assertIn('gh calls: 0 (cached data).', text)

    def test_generic_install_has_no_profile_row(self):
        generic = self.base / 'generic'
        self.render(generic)
        (generic / '.watchdog').mkdir(exist_ok=True)
        (generic / '.watchdog/fixture-events.jsonl').write_text(self.launches.read_text())
        text = self.report(generic)
        self.assertIn('| 3 of 4 (75%) |', self.row(text, 2))
        self.assertIn('| 1 of 5 (20%) |', self.row(text, 3))
        self.assertIn('| 4. Change requests per merged PR | median 0.5, mean 1.0, largest 3', self.row(text, 4))
        self.assertTrue(self.row(text, 6).startswith('| 6. Repeat change requests on the same head |'))
        self.assertFalse(any(line.startswith('| 7. ') for line in text.splitlines()), text)
        self.assertNotIn('Fixture events', text)
        self.assertNotIn('launches', text)
        self.assertNotIn('not in 4', text)

    def test_partial_review_and_check_histories(self):
        fixture_path = self.base / 'github.json'
        fixture = json.loads(fixture_path.read_text())
        pr11, pr12, _ = fixture[SEARCH]['data']['search']['nodes']
        pr11['reviews']['totalCount'] += 2
        pr12['reviews']['totalCount'] += 2
        # The pre-window review is proof of a repeat even when the history is truncated.
        pr11['reviews']['nodes'][2]['commit'] = pr11['reviews']['nodes'][0]['commit']
        commits = next(response for key, response in fixture.items() if key.startswith('graphql commits '))
        commits['data']['repository']['c2']['checkSuites']['nodes'][0]['checkRuns']['totalCount'] += 1
        fixture_path.write_text(json.dumps(fixture))

        text = self.report()
        self.assertIn('Incomplete: PR 11: 5 change requests, reads 3.', text)
        self.assertIn('Incomplete: ' + 'c' * 40 + ': more check runs than one page.', text)
        self.assertIn('0: 2 of 2 (100%), 1: 0 of 2 (0%), 2 or more: 0 of 2 (0%); '
                      'merged PRs with unknown totals 2', self.row(text, 5))
        self.assertIn('1 of 3 (33%); contexts: fixture-compile (1); head or check history unknown 2; '
                      'unread review records 4', self.row(text, 6))
        self.assertIn('2 of 4 (50%); head or earlier reviews unknown 1; unread review records 4', self.row(text, 7))
        self.assertIn('/pull/11 (at least 3)', text)
        self.assertIn('- PRs with repeat change requests: https://github.com/owner/game/pull/11 (2)', text)

    def test_budget_stops_search_and_statuses(self):
        script = self.install / 'trust-report.py'
        original = script.read_text()
        script.write_text(original.replace('GH_LIMIT = 200', 'GH_LIMIT = 2'))
        text = self.report()
        self.assertEqual(len(self.calls()), 2)
        self.assertIn('Incomplete: pull request search stopped at the gh call limit.', text)
        self.assertIn('Incomplete: unread PR candidates 3 across the review-round numbers.', text)
        self.assertIn('median 1, mean 1.3, largest 3', self.row(text, 5))
        self.assertIn('0 of 0; contexts: none; head or check history unknown 3', self.row(text, 6))
        self.assertIn('1 of 3 (33%)', self.row(text, 7))

        (self.install / '.state/trust-report/2026-10-30.json').unlink()
        (self.base / 'calls').unlink()
        script.write_text(original.replace('GH_LIMIT = 200', 'GH_LIMIT = 5'))
        text = self.report()
        self.assertEqual(len(self.calls()), 5)
        self.assertIn('Incomplete: statuses stopped at the gh call limit.', text)
        self.assertIn('1 of 2 (50%); contexts: fixture-compile (1); head or check history unknown 3', self.row(text, 6))
        self.assertIn('1 of 5 (20%)', self.row(text, 7))


if __name__ == '__main__':
    unittest.main(verbosity=2)
