"""Rendered before-review entry -> immutable policy/CI reads -> reviewer App check.

Only gh/GitHub are substituted. The renderer, RSA mint, launcher environment,
policy reader and readiness script execute unchanged.
"""
import base64
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import unittest
import test_reviewer_app as reviews
import test_app_token as tokens
from reviewer_profiles import REPOS as GAME_REPOS, SUPPLIER

ROOT = tokens.ROOT
HEAD, BASE = 'a' * 40, 'b' * 40
REPO = SUPPLIER
POLICY = {'schemaVersion': 1, 'default': 'reviewer', 'rules': [
    {'glob': '/proposals/**', 'mode': 'auto'}, {'glob': '/docs/metrics/**', 'mode': 'auto'},
    {'glob': '/GOALS.md', 'mode': 'auto'}, {'glob': '/owner/**', 'mode': 'owner'}]}
spec = importlib.util.spec_from_file_location('policy', ROOT / 'review-policy.py')
policy = importlib.util.module_from_spec(spec)
spec.loader.exec_module(policy)


class Classification(unittest.TestCase):
    def test_modes_mixed_defaults_and_anchored_paths(self):
        for paths, expected in [(['proposals/a.md'], 'auto'), (['GOALS.md', 'docs/metrics/a/b'], 'auto'),
                (['scripts/a.ps1', 'proposals/a'], 'reviewer'), (['owner/a', 'scripts/a'], 'owner'),
                (['other/proposals/a'], 'reviewer'), (['goals.md'], 'reviewer'), ([], 'reviewer')]:
            self.assertEqual(policy.classify(POLICY, paths), expected)
        self.assertEqual(policy.classify(None, ['proposals/a']), 'reviewer')
        shipped = json.loads((ROOT.parents[2] / 'review-policy.json').read_text())
        self.assertEqual(policy.classify(shipped, ['GOALS.md', 'proposals/a', 'docs/metrics/a/b']), 'auto')
        self.assertEqual(policy.classify(shipped, ['scripts/a', 'proposals/b']), 'reviewer')

    def test_overlapping_rules_and_policy_edits_cannot_relax_review(self):
        broad = {'schemaVersion': 1, 'default': 'auto', 'rules': [
            {'glob': '**', 'mode': 'auto'}, {'glob': 'scripts/**', 'mode': 'reviewer'},
            {'glob': 'scripts/owner', 'mode': 'owner'}]}
        self.assertEqual(policy.classify(broad, ['scripts/x']), 'reviewer')
        self.assertEqual(policy.classify(broad, ['scripts/owner']), 'owner')
        self.assertEqual(policy.classify(broad, ['review-policy.json']), 'reviewer')
        one = {'schemaVersion': 1, 'rules': [{'glob': 'proposals/*.md', 'mode': 'auto'}]}
        self.assertEqual(policy.classify(one, ['proposals/sub/x.md']), 'reviewer')

    def test_explicit_pin_exclusions_preserve_other_area_modes(self):
        rules = {'schemaVersion': 1, 'default': 'reviewer', 'rules': [
            {'glob': '.anwisa/**', 'mode': 'owner', 'exclude': ['.anwisa/factory.json']},
            {'glob': '.anwisa/factory.json', 'mode': 'auto'}]}
        for paths, mode in [(['.anwisa/factory.json'], 'auto'),
                (['.anwisa/local.json'], 'owner'), (['.anwisa/sub/factory.json'], 'owner'),
                (['.anwisa/factory.json', '.anwisa/local.json'], 'owner'),
                (['.anwisa/factory.json', 'src/code'], 'reviewer'), (['review-policy.json'], 'reviewer')]:
            self.assertEqual(policy.classify(rules, paths), mode)
        for excluded in (None, 'file', [None], ['../file']):
            rules['rules'][0]['exclude'] = excluded
            with self.assertRaises((ValueError, TypeError)):
                policy.classify(rules, ['.anwisa/factory.json'])

    def test_malformed_policy_and_unsupported_conditions_fail_closed(self):
        for value in [{}, {'schemaVersion': 2, 'rules': []}, {'schemaVersion': True, 'rules': []},
                      dict(POLICY, default='typo'), dict(POLICY, rules=[{'glob': '**', 'mode': 'typo'}]),
                      dict(POLICY, rules=[{'glob': '**', 'mode': 'auto', 'requiresGate': 'unknown'}])]:
            with self.assertRaises((ValueError, TypeError)):
                policy.classify(value, ['proposals/a'])


class InstalledPolicy(unittest.TestCase):
    setUp = reviews.setup_reviewer_fixture
    install = reviews.ReviewerApp.install
    assert_no_token = tokens.AppToken.assert_no_token
    calls = reviews.ReviewerApp.calls

    def ready(self, mode='auto', *, paths=None, policy_value=POLICY, count=None, repo=REPO, update_command=False):
        output = self.base / repo.split('/')[-1]
        if not output.exists():
            self.install(repo, name=output.name)
        files = paths if paths is not None else [{'filename': 'proposals/a.md', 'status': 'added'}]
        state = self.base / 'state.json'
        state.write_text(json.dumps(dict(mode=mode, files=files, policy=policy_value,
                                        changed_files=len(files) if count is None else count)))
        if self.gh_log.exists():
            self.gh_log.unlink()
        tokens.executable(self.tools / 'gh', f'''#!{sys.executable}
import base64, json, os, sys
from pathlib import Path
state = Path({str(state)!r})
s = json.loads(state.read_text())
a = sys.argv[1:]
b = json.loads(sys.stdin.read()) if '--input' in a else {{}}
with open({str(self.gh_log)!r}, 'a') as log:
    log.write(json.dumps(dict(argv=a, body=b)) + '\\n')
mode = s['mode']
head, base = {HEAD!r}, {BASE!r}
if a[:2] == ['issue', 'view']:
    result = {{'labels': [{{'name': 'anwisa:stage-review'}}]}}
elif a[:2] == ['pr', 'list']:
    result = [{{'number': 1, 'headRefOid': head, 'mergeable': 'MERGEABLE'}}]
elif a[:2] == ['pr', 'checks']:
    result = [{{'name': 'verify', 'bucket': 'pass'}}, {{'name': 'anwisa/review-required', 'bucket': 'pending'}}]
elif a[:3] == ['api', '-X', 'GET']:
    p = a[3]
    if mode == 'api-failed':
        sys.exit(1)
    if ((mode == 'ci-read-failed' or
            (mode == 'ci-read-failed-after-publication' and s.get('pr_reads', 0) >= 3)) and
            '/check-runs?' in p):
        sys.exit(1)
    if p.endswith('/pulls/1'):
        s['pr_reads'] = s.get('pr_reads', 0) + 1
        state.write_text(json.dumps(s))
        if ((mode == 'head-moved' and s['pr_reads'] >= 3) or
                (mode == 'head-moved-before-publication' and s['pr_reads'] >= 2)):
            head = 'c' * 40
        if ((mode == 'base-moved' and s['pr_reads'] >= 3) or
                (mode == 'base-moved-before-publication' and s['pr_reads'] >= 2)):
            base = 'c' * 40
        result = {{'head': {{'sha': head}}, 'base': {{'sha': base, 'repo': {{'full_name': {repo!r}}}}},
                  'state': 'open', 'draft': mode == 'draft', 'changed_files': s['changed_files']}}
    elif '/files?' in p:
        result = s['files']
    elif '/contents?' in p:
        assert p.endswith('ref=' + base), 'policy must come from base'
        if mode == 'contents-failed':
            sys.exit(1)
        result = [] if s['policy'] is None else [{{'name': 'review-policy.json', 'type': 'file', 'sha': 'policy'}}]
    elif '/branches/main/protection/required_status_checks' in p:
        names = ['verify', 'environment-contract', 'linked-issue', 'hosted-runner-check', 'pr-body']
        result = {{'contexts': names + ['anwisa/review-required'],
                   'checks': [{{'context': n, 'app_id': 15368 if n == 'pr-body' else None}} for n in names]}}
    elif '/git/trees/' in p:
        result = {{'tree': [{{'path': 'scripts/required-checks-manifest.json', 'sha': 'manifest'}}, {{'path': 'scripts/architecture-check.ps1', 'sha': 'architecture'}}], 'truncated': mode == 'tree-truncated'}}
    elif p.endswith('/git/blobs/architecture'):
        text = '# removed' if mode == 'missing-gate' else '# rule: arch-content-pure\\n'
        result = {{'content': base64.b64encode(text.encode()).decode()}}
    elif p.endswith('/git/blobs/policy'):
        raw = b'{{' if mode == 'invalid-json' else json.dumps(s['policy']).encode()
        result = {{'encoding': 'base64', 'content': base64.b64encode(raw).decode()}}
    elif p.endswith('/git/blobs/manifest'):
        result = {{'encoding': 'base64', 'content': base64.b64encode(json.dumps({{'verify': {{'required': True}}, 'light-gates': {{'required': True}}}}).encode()).decode()}}
    elif '/check-runs?' in p:
        assert '/commits/' + {HEAD!r} in p
        if {repo!r} == {GAME_REPOS['game-a']!r}:
            # Actual protection names: pr-body exists ONLY as a commit status.
            names = ['verify', 'environment-contract', 'linked-issue', 'hosted-runner-check']
            if mode != 'missing-fast':
                names.append('verify-fast')
            if mode == 'missing-ci':
                names.remove('linked-issue')
        else:
            names = ['verify'] if mode == 'missing-ci' else ['verify', 'light-gates']
        result = {{'total_count': len(names), 'check_runs': [{{'id': 10, 'name': n, 'head_sha': head,
            'app': {{'id': 9 if mode == 'spoof-ci' else 15368}},
            'status': 'in_progress' if mode == 'pending-ci' or (mode == 'red-and-pending-ci' and n == 'verify') else 'completed',
            'conclusion': 'failure' if mode in ('red-ci', 'red-and-pending-ci') or (mode == 'red-fast' and n == 'verify-fast') else ('skipped' if mode == 'skipped-ci' else 'success')}} for n in names]}}
        if mode == 'rerun-ci':
            result['check_runs'].append(dict(result['check_runs'][0], id=11, status='in_progress', conclusion=None))
            result['total_count'] += 1
        if {repo!r} == {GAME_REPOS['game-a']!r}:
            for n in ['environment-contract', 'hosted-runner-check']:
                for i in [11, 12]:
                    result['check_runs'].append(dict(result['check_runs'][names.index(n)], id=i,
                        status='completed', conclusion='skipped'))
            if mode == 'failed-check-green-status':
                result['check_runs'][-1]['conclusion'] = 'failure'
            if mode == 'cancelled-check-green-status':
                result['check_runs'][-1]['conclusion'] = 'cancelled'
            if mode == 'skipped-only':
                result['check_runs'].append(dict(result['check_runs'][0], name='pr-body', conclusion='skipped'))
            result['total_count'] = len(result['check_runs'])
    elif '/statuses?' in p:
        assert {repo!r} == {GAME_REPOS['game-a']!r}, 'manifest route must not read statuses'
        assert '/commits/' + {HEAD!r} + '/statuses?per_page=100&page=' in p
        if mode == 'status-read-failed' or (mode == 'status-read-failed-after-publication' and s.get('pr_reads', 0) >= 3):
            sys.exit(1)
        names = ['pr-body', 'environment-contract', 'hosted-runner-check']
        result = [{{'id': 30, 'context': n, 'state': 'success', 'creator': {{'login': 'github-actions[bot]'}}}} for n in names]
        # Older pending records must not cover the newest trusted success.
        result += [dict(r, id=29, state='pending') for r in result]
        if mode in ('missing-status', 'skipped-only'):
            result = [r for r in result if r['context'] != 'pr-body']
        if mode == 'spoof-status':
            for r in result:
                if r['context'] == 'pr-body':
                    r['creator'] = {{'login': 'other-bot'}}
        if mode in ('status-pending', 'status-failed', 'status-error', 'status-spoof-over-pending', 'paginated-pending'):
            state_value = {{'status-failed': 'failure', 'status-error': 'error'}}.get(mode, 'pending')
            result.append(dict(result[0], id=31, state=state_value))
            if mode == 'status-spoof-over-pending':
                result.append(dict(result[0], id=32, creator={{'login': 'other-bot'}}))
        if mode in ('paginated-success', 'paginated-pending') and p.endswith('page=1'):
            result = [dict(result[0], context='unrelated-' + str(i), id=100+i) for i in range(100)]
    else:
        sys.exit(9)
elif a[:3] == ['api', '-X', 'POST']:
    assert os.environ['GH_TOKEN'] == 'ghs_reviewer_fixture_value'
    assert a[3] == 'repos/{repo}/check-runs', 'only App check publication'
    if mode == 'post-failed':
        sys.exit(1)
    result = {{'id': 13, 'head_sha': head, 'app': {{'id': 9 if mode == 'wrong-app' else 4343, 'slug': 'anwisa-reviewer'}}}}
elif a[:3] == ['api', '-X', 'PUT']:
    assert a[3] == 'repos/{repo}/pulls/1/merge'
    assert b == {{'sha': {HEAD!r}, 'merge_method': 'squash'}}
    result = {{'merged': mode != 'merge-refused'}}
elif a[:3] == ['api', '-X', 'PATCH']:
    assert os.environ['GH_TOKEN'] == 'ghs_reviewer_fixture_value'
    if mode == 'patch-failed':
        sys.exit(1)
    result = dict(b, id=13, app={{'id': 4343}})
else:
    sys.exit(9)
print(json.dumps(result))
''')
        command = [sys.executable, '-B', str(output / 'review-ready.py')]
        if update_command:
            driver = ('import pathlib, runpy, sys; m = runpy.run_path(sys.argv[1]); '
                      'm["release"](pathlib.Path(sys.argv[2]), sys.argv[3], 1, sys.argv[4], 0)')
            command = [sys.executable, '-B', '-c', driver, str(ROOT / 'anwisa-update'), str(output), repo, HEAD]
        result = subprocess.run(command,
            env=dict(self.env, SORTIE_ISSUE_IDENTIFIER='3951'), capture_output=True, text=True, timeout=60)
        self.assert_no_token(result.stdout, result.stderr)
        return result

    def test_missing_profile_list_stops_automatic_policy(self):
        self.install(REPO, name=REPO.split('/')[-1])
        (self.inputs / 'reviewer-repositories.json').unlink()
        result = self.ready()
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn('reviewer-repositories.json', result.stderr)
        self.assertFalse(any(call['argv'][2:3] in (['POST'], ['PATCH'], ['PUT']) for call in self.calls()))
        self.assertEqual(self.server.requests, [])

    def test_operator_update_publishes_app_check_and_leaves_merge_to_github(self):
        pin = {'schemaVersion': 1, 'default': 'reviewer', 'rules': [
            {'glob': '.anwisa/**', 'mode': 'owner', 'exclude': ['.anwisa/factory.json']},
            {'glob': '.anwisa/factory.json', 'mode': 'auto'}]}
        paths = [{'filename': '.anwisa/factory.json', 'status': 'modified'}]
        result = self.ready(paths=paths, policy_value=pin, update_command=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        writes = [call for call in self.calls() if call['argv'][2:3] in (['POST'], ['PATCH'], ['PUT'])]
        self.assertEqual([call['argv'][2] for call in writes], ['POST', 'PATCH'])
        self.assertEqual(writes[-1]['body']['conclusion'], 'success')
        self.assertFalse(any(call['argv'][0] in ('issue', 'pr') for call in self.calls()))
        for mode in ('pending-ci', 'red-ci', 'head-moved', 'wrong-app'):
            result = self.ready(mode, paths=paths, policy_value=pin, update_command=True)
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(any(call['argv'][2:3] == ['PUT'] for call in self.calls()))

    def test_auto_publishes_app_success_and_controller_merges_without_a_review_session(self):
        result = self.ready()
        self.assertEqual(result.returncode, 75, result.stdout + result.stderr)
        mutations = [c for c in self.calls() if c['argv'][2:3] in (['POST'], ['PATCH'])]
        self.assertEqual(len(mutations), 2)
        self.assertEqual(mutations[0]['body']['head_sha'], HEAD)
        self.assertEqual(mutations[1]['body']['conclusion'], 'success')
        self.assertIn(BASE, mutations[1]['body']['output']['summary'])
        self.assertEqual(len(self.server.requests), 1)
        merge = [c for c in self.calls() if c['argv'][2:3] == ['PUT']]
        self.assertEqual(merge[0]['body'], {'sha': HEAD, 'merge_method': 'squash'})
        self.assertTrue((self.base / REPO.split('/')[-1] / '.reviewer-token/issuance.jsonl').exists())

    def test_game_a_content_gate_and_core_review_on_rendered_entry(self):
        game = {'schemaVersion': 1, 'default': 'reviewer', 'rules': [
            {'glob': 'src/content/**', 'mode': 'auto', 'requiresGate': 'arch-content-pure'},
            {'glob': 'src/core/**', 'mode': 'reviewer'}, {'glob': '.anwisa/**', 'mode': 'owner'}]}
        content = [{'filename': 'src/content/monster/a/unit.lua', 'status': 'modified'}]
        result = self.ready(paths=content, policy_value=game, repo=GAME_REPOS['game-a'])
        self.assertEqual(result.returncode, 75, result.stdout + result.stderr)
        self.assertTrue(any(c['argv'][2:3] == ['PUT'] for c in self.calls()))
        self.assertTrue(any('/statuses?' in c['argv'][3] for c in self.calls() if c['argv'][0] == 'api'))
        for mode in ['missing-gate', 'missing-fast', 'red-fast', 'missing-ci', 'red-ci',
                     'skipped-ci', 'pending-ci', 'rerun-ci', 'spoof-ci', 'missing-status',
                     'spoof-status', 'skipped-only', 'status-pending', 'status-failed',
                     'status-error', 'failed-check-green-status', 'cancelled-check-green-status',
                     'status-spoof-over-pending', 'status-read-failed', 'paginated-pending']:
            result = self.ready(mode, paths=content, policy_value=game, repo=GAME_REPOS['game-a'])
            pending = mode in ('pending-ci', 'rerun-ci', 'status-pending', 'status-spoof-over-pending', 'paginated-pending')
            self.assertEqual(result.returncode, 75 if pending else 0, mode + ': ' + result.stdout + result.stderr)
            self.assertFalse(any(c['argv'][2:3] in (['POST'], ['PATCH'], ['PUT']) for c in self.calls()))
        result = self.ready('paginated-success', paths=content, policy_value=game, repo=GAME_REPOS['game-a'])
        self.assertEqual(result.returncode, 75, result.stdout + result.stderr)
        self.assertTrue(any(c['argv'][2:3] == ['PUT'] for c in self.calls()))
        self.assertTrue(any('/statuses?per_page=100&page=2' in c['argv'][3]
                            for c in self.calls() if c['argv'][0] == 'api'))
        result = self.ready('status-read-failed-after-publication', paths=content, policy_value=game,
                            repo=GAME_REPOS['game-a'])
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertTrue(any(c['body'].get('conclusion') == 'failure' for c in self.calls()))
        self.assertFalse(any(c['argv'][2:3] == ['PUT'] for c in self.calls()))
        for paths in [[{'filename': 'src/core/a.lua', 'status': 'modified'}],
                      content + [{'filename': '.anwisa/factory.json', 'status': 'modified'}]]:
            result = self.ready(paths=paths, policy_value=game, repo=GAME_REPOS['game-a'])
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(any(c['argv'][2:3] in (['POST'], ['PATCH'], ['PUT']) for c in self.calls()))

    def test_game_b_default_requires_independent_review(self):
        result = self.ready(paths=[{'filename': 'src/game.lua', 'status': 'modified'}],
                            policy_value={'schemaVersion': 1, 'default': 'reviewer', 'rules': []},
                            repo=GAME_REPOS['game-b'])
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertFalse(any(c['argv'][2:3] in (['POST'], ['PATCH'], ['PUT']) for c in self.calls()))

    def test_ci_definitions_cannot_auto_publish_even_under_an_auto_rule(self):
        automatic = {'schemaVersion': 1, 'default': 'auto', 'rules': []}
        changes = [
            {'filename': '.github/workflows/new.yml', 'status': 'added'},
            {'filename': 'docs/new.md', 'previous_filename': '.github/workflows/old.yml', 'status': 'renamed'},
            {'filename': 'docs/actions/fixture/action.yaml', 'status': 'modified'},
            {'filename': 'scripts/onboard/new.steps.yml', 'status': 'added'},
            {'filename': 'scripts/onboard.ps1', 'status': 'modified'},
            {'filename': 'scripts/ci-history-check.py', 'status': 'modified'},
            {'filename': 'scripts/verify.ps1', 'status': 'modified'},
        ]
        for change in changes:
            with self.subTest(change=change):
                result = self.ready(paths=[change], policy_value=automatic)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertFalse(any(c['argv'][2] == 'POST' for c in self.calls() if '-X' in c['argv']))

    def test_scripts_mixed_owner_missing_policy_and_rename_need_review(self):
        cases = [([{'filename': 'scripts/a.ps1', 'status': 'added'}, {'filename': 'proposals/a', 'status': 'added'}], POLICY),
                 ([{'filename': 'owner/a', 'status': 'added'}], POLICY),
                 ([{'filename': 'proposals/a', 'status': 'added'}], None),
                 ([{'filename': 'proposals/a', 'status': 'renamed', 'previous_filename': 'scripts/a'}], POLICY)]
        for paths, value in cases:
            result = self.ready(paths=paths, policy_value=value)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(any(c['argv'][2:3] in (['POST'], ['PATCH']) for c in self.calls()))
        self.assertEqual(len(self.server.requests), 0)

    def test_completed_non_green_ci_starts_review_instead_of_holding_setup(self):
        self.assert_ci_route(['missing-ci', 'red-ci', 'skipped-ci', 'spoof-ci'], expected=0)

    def test_pending_required_ci_and_reruns_hold_setup(self):
        self.assert_ci_route(['pending-ci', 'rerun-ci', 'red-and-pending-ci'], expected=75)

    def assert_ci_route(self, modes, *, expected):
        for mode in modes:
            with self.subTest(mode=mode):
                result = self.ready(mode)
                self.assertEqual(result.returncode, expected, result.stdout + result.stderr)
                self.assertFalse(any(c['argv'][2:3] in (['POST'], ['PATCH'], ['PUT']) for c in self.calls()))
        self.assertEqual(len(self.server.requests), 0)

    def test_merge_refusal_is_not_reported_as_completion(self):
        result = self.ready('merge-refused')
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertNotIn('independent review required', result.stderr)
        self.assertTrue(any(c['argv'][2:3] == ['PUT'] for c in self.calls()))

    def test_invalid_base_policy_starts_review_for_code_and_auto_paths(self):
        invalid = [{}, dict(POLICY, schemaVersion=2), dict(POLICY, default='unknown'),
                   dict(POLICY, rules=[{'glob': '**', 'mode': 'unknown'}]),
                   dict(POLICY, rules=[{'glob': '**', 'mode': 'auto', 'reason': 'unsupported'}])]
        for filename in ['scripts/repair.ps1', 'proposals/a.md']:
            for value in invalid:
                with self.subTest(filename=filename, policy=value):
                    result = self.ready(paths=[{'filename': filename, 'status': 'added'}], policy_value=value)
                    self.assert_review_fallback(result)
            with self.subTest(filename=filename, mode='invalid-json'):
                result = self.ready('invalid-json', paths=[{'filename': filename, 'status': 'added'}])
                self.assert_review_fallback(result)
        self.assertEqual(len(self.server.requests), 0)

    def test_prepublication_read_and_snapshot_failures_start_review_without_writes(self):
        for mode in ['api-failed', 'contents-failed', 'ci-read-failed', 'draft', 'tree-truncated',
                     'head-moved-before-publication', 'base-moved-before-publication']:
            with self.subTest(mode=mode):
                self.assert_review_fallback(self.ready(mode))
        self.assert_review_fallback(self.ready(count=2))

    def assert_review_fallback(self, result):
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn('independent review required', result.stderr)
        self.assertFalse(any(c['argv'][2:3] in (['POST'], ['PATCH'], ['PUT']) for c in self.calls()))

    def test_publication_and_completion_failures_remain_hard_errors(self):
        for mode in ['post-failed', 'head-moved', 'base-moved', 'wrong-app', 'patch-failed',
                     'ci-read-failed-after-publication']:
            with self.subTest(mode=mode):
                result = self.ready(mode)
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertNotIn('independent review required', result.stderr)
                self.assertFalse(any(c['body'].get('conclusion') == 'success' for c in self.calls()
                                     if mode != 'patch-failed'))
                self.assertFalse(any(c['argv'][2:3] == ['PUT'] for c in self.calls()))


if __name__ == '__main__':
    unittest.main()
