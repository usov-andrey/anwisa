"""Rendered reviewer launcher -> scoped mint -> real PowerShell -> gh API boundary.

Only GitHub and gh are replaced; RSA signing, rendering, launcher and reviewer code run.
No test-only seam is added to the production reviewer.
"""
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import unittest
from datetime import datetime, timedelta, timezone
import test_app_token as tokens
from reviewer_profiles import INPUTS, PREVIEW, REPOS as GAME_REPOS, SUPPLIER

ROOT = tokens.ROOT
APP = dict(tokens.APP, slug='anwisa-reviewer', app_id=4343)
HEAD = 'a' * 40
PAT = 'ghp_legacy_reviewer_fixture_value'
PERMISSIONS = {'contents': 'read', 'pull_requests': 'write', 'checks': 'write', 'metadata': 'read'}


class Handler(tokens.Handler):
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        self.server.requests.append(dict(path=self.path, body=body, authorization=self.headers['Authorization']))
        if self.server.mode == 'unauthorized':
            return self.answer(401, {'message': 'refused'})
        token = 'ghs_reviewer_fixture_value'
        self.server.tokens.append(token)
        minutes = {'long': 120, 'expired': -1}.get(self.server.mode, 60)
        expires = (datetime.now(timezone.utc) + timedelta(minutes=minutes)).strftime('%Y-%m-%dT%H:%M:%SZ')
        repos = [{'full_name': getattr(self.server, 'repository', 'owner/rehearsal')}]
        if self.server.mode == 'broad':
            repos.append({'full_name': 'owner/other'})
        permissions = dict(PERMISSIONS)
        if self.server.mode == 'permissions':
            permissions['contents'] = 'write'
        self.answer(201, dict(token=token, expires_at=expires, permissions=permissions, repositories=repos))


def setup_reviewer_fixture(case):
    tokens.AppToken.setUp(case)
    scripts = case.base / 'fixture-supplier' / 'scripts'
    shutil.copytree(ROOT.parents[1], scripts, ignore=shutil.ignore_patterns('tests', '__pycache__'))
    supplier = scripts.parent
    subprocess.run(['git', 'init', '--quiet', str(supplier)], check=True, env=case.env)
    subprocess.run(['git', '-C', str(supplier), '-c', 'user.name=Fixture',
                    '-c', 'user.email=fixture@example.com', 'commit', '--quiet',
                    '--allow-empty', '-m', 'Fixture pin'], check=True, env=case.env)
    case.template = scripts / 'anwisa/mac'
    case.inputs = case.base / 'repository-inputs'
    shutil.copytree(INPUTS, case.inputs)
    case.env['ANWISA_REPOSITORY_INPUTS'] = str(case.inputs)


class ReviewerApp(unittest.TestCase):
    setUp = setup_reviewer_fixture
    assert_no_token = tokens.AppToken.assert_no_token

    def install(self, repo='owner/rehearsal', app=True, name='rehearsal', extra=()):
        self.server.RequestHandlerClass = Handler
        self.server.repository = repo
        output = self.base / name
        args = [sys.executable, '-B', str(self.template / 'render.py'), '--repo', repo,
                '--dir', str(output), '--name', name, '--slots', '1', '--output', str(output),
                '--repository-inputs', str(self.inputs), *extra]
        # Made-up accounts; the template has no built-in owner or reviewer.
        args += ['--trusted-author', 'owner-login'] + ([] if app else ['--trusted-author', 'reviewer-login'])
        if not app and '--reviewer-login' not in extra:
            args += ['--reviewer-login', 'reviewer-login']
        if app:
            app_file = self.base / 'reviewer-input.json'
            app_file.write_text(json.dumps(dict(APP, key_path=str(self.key))))
            args += ['--reviewer-app-file', str(app_file)]
        result = subprocess.run(args, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        (output / 'anwisa').mkdir()
        (output / 'anwisa/scripts').symlink_to(self.template.parents[1], target_is_directory=True)
        tokens.executable(self.tools / 'gh', f'''#!{sys.executable}
import json, os, sys
from pathlib import Path
assert os.environ.get('GH_TOKEN') == {(PAT if not app else 'ghs_reviewer_fixture_value')!r}
assert 'GITHUB_TOKEN' not in os.environ
a = sys.argv[1:]
b = json.loads(Path(a[a.index('--input')+1]).read_text()) if '--input' in a else {{}}
review = next((Path(v.split('@',1)[1]).read_text() for v in a if v.startswith('body=@')), None)
with open({str(self.gh_log)!r}, 'a') as log:
    log.write(json.dumps({{'argv': a, 'body': b, 'review': review}}) + '\\n')
mode = os.environ.get('REVIEW_FIXTURE', '')
head = os.environ.get('REVIEW_FIXTURE_HEAD', '{HEAD}')
base = os.environ.get('REVIEW_FIXTURE_BASE', head)
prior = Path({str(self.gh_log)!r}).read_text().count('repos/{repo}/pulls/1\"')
if mode == 'head-moved' and prior > 1:
    head = 'b' * 40
if mode == 'base-moved' and prior > 1:
    base = 'b' * 40
pr_body = 'rfg-implementer-session:\\nworker' if mode == 'empty-stamp' else 'rfg-implementer-session: worker'
if a == ['api', 'repos/{repo}']:
    result = {{}}
elif a == ['api', 'repos/{repo}/pulls/1']:
    result = {{'head': {{'sha': head}}, 'base': {{'sha': base}},
              'user': {{'login': 'anwisa-reviewer[bot]' if mode == 'self-author' else 'anwisa-implementer[bot]'}},
              'title': 'Closes #1', 'body': pr_body}}
elif a[:4] == ['api', '-X', 'POST', 'repos/{repo}/check-runs']:
    result = {{'id': 13, 'app': {{'id': 9 if mode == 'wrong-app' else 4343,
                'slug': 'anwisa-reviewer'}}, 'head_sha': b['head_sha']}}
elif a[:4] == ['api', '-X', 'POST', 'repos/{repo}/pulls/1/reviews']:
    if mode == 'review-failed':
        print('review refused', file=sys.stderr)
        sys.exit(1)
    event = next(v.split('=',1)[1] for v in a if v.startswith('event='))
    commit = next(v.split('=',1)[1] for v in a if v.startswith('commit_id='))
    body = Path(next(v.split('@',1)[1] for v in a if v.startswith('body=@'))).read_text()
    result = {{'id': 17, 'state': {{'APPROVE':'APPROVED','REQUEST_CHANGES':'CHANGES_REQUESTED','COMMENT':'COMMENTED'}}[event],
              'commit_id': commit, 'body': body, 'user': {{'login': 'wrong[bot]' if mode == 'wrong-reviewer' else 'anwisa-reviewer[bot]'}}}}
elif a[:2] == ['api', 'user']:
    # The legacy reviewer reads its account from /user; App tokens never call it.
    assert {not app!r}
    result = {{'login': 'reviewer-login'}}
    print('HTTP/2.0 200 OK\\nContent-Type: application/json\\n')
elif a[:3] == ['pr', 'view', '1']:
    result = {{'headRefOid': head, 'author': {{'login': 'anwisa-implementer[bot]'}}, 'closingIssuesReferences': []}}
elif a[:4] == ['api', '-X', 'PATCH', 'repos/{repo}/check-runs/13']:
    if mode == 'patch-failed':
        sys.exit(1)
    result = dict(b, id=13)
else:
    print('unexpected API boundary: ' + repr(a), file=sys.stderr)
    sys.exit(2)
print(json.dumps(result))
''')
        return output

    def launch(self, output, action='approve', agent='independent-reviewer', head=HEAD, repo='owner/rehearsal',
               prefix=(), extra=(), cwd=None, **env):
        body = 'verdict: APPROVED' if action == 'approve' else ('verdict: CHANGES_REQUESTED\nrfg-remediation: FIX_CODE' if action == 'request-changes' else 'verdict pending')
        result = subprocess.run([sys.executable, '-B', str(output / 'pwsh-startup.py'), '--reviewer', *prefix,
            '-Action', action, '-Repo', repo, '-PR', '1', '-ReviewedSha', head,
            '-Body', body, '-ReviewerAgent', agent, *extra], env=dict(self.env, **env),
            capture_output=True, text=True, timeout=60, cwd=cwd)
        self.assert_no_token(result.stdout, result.stderr)
        if self.gh_log.exists():
            self.assert_no_token(self.gh_log.read_text())
        return result

    def calls(self):
        return [json.loads(line) for line in self.gh_log.read_text().splitlines()] if self.gh_log.exists() else []

    def test_approval_posts_review_then_green_check_bound_to_sha(self):
        output = self.install()
        result = self.launch(output, **{'GH_TOKEN': 'inherited-owner-token'})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        calls = self.calls()
        mutations = [c for c in calls if '-X' in c['argv']]
        self.assertEqual([c['argv'][2] for c in mutations], ['POST', 'POST', 'PATCH'])
        self.assertEqual(mutations[0]['body'], dict(name='anwisa/review-required', head_sha=HEAD, status='in_progress'))
        self.assertIn('commit_id=' + HEAD, mutations[1]['argv'])
        self.assertEqual(mutations[2]['body']['conclusion'], 'success')
        self.assertEqual(self.server.requests[0]['body'], dict(repositories=['rehearsal'], permissions=PERMISSIONS))
        receipts = [json.loads(line) for line in (output / '.reviewer-token/issuance.jsonl').read_text().splitlines()]
        self.assertEqual(len(receipts), 1)
        self.assertEqual(receipts[0]['permissions'], PERMISSIONS)
        self.assertLessEqual(receipts[0]['expires_at'] - datetime.fromisoformat(receipts[0]['issued_at']).timestamp(), 3600)
        self.assert_no_token(json.dumps(receipts))
        inputs = json.loads((output / 'render-inputs.json').read_text())
        self.assertEqual(inputs['reviewer_login'], 'anwisa-reviewer[bot]')
        self.assertEqual(inputs['trusted_authors'], ['owner-login', 'anwisa-reviewer[bot]'])
        replay = self.base / 'replay'
        r = subprocess.run([sys.executable, '-B', str(self.template / 'render.py'), '--inputs', str(output / 'render-inputs.json'),
                            '--output', str(replay)], capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual((replay / 'reviewer-app.json').read_bytes(), (output / 'reviewer-app.json').read_bytes())

    def test_pinned_approval_scans_workflow_and_policy_changes(self):
        candidate = self.base / 'candidate'
        subprocess.run(['git', 'init', '--quiet', str(candidate)], check=True)

        def commit(message):
            subprocess.run(['git', 'add', '.'], cwd=candidate, check=True)
            subprocess.run(['git', '-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.invalid',
                            'commit', '-qm', message], cwd=candidate, check=True)
            return subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=candidate, text=True).strip()

        workflow = candidate / '.github/workflows/pr-gates.yml'
        workflow.parent.mkdir(parents=True)
        checker = candidate / 'scripts/ci-history-check.py'
        trusted_scripts = self.template.parents[1]
        shutil.copytree(trusted_scripts / 'lib/workflow_yaml', checker.parent / 'lib/workflow_yaml')
        original_policy = (trusted_scripts / checker.name).read_text()
        checker.write_text(original_policy)
        gate = '''on: pull_request
jobs:
  light-gates:
    runs-on: [self-hosted]
    steps:
      - name: CI history policy
        run: python3 scripts/ci-history-check.py .
'''
        workflow.write_text(gate)
        base = commit('Working enforcement')
        clean = gate + '      - uses: actions/checkout@v5\n        with: {fetch-depth: 2}\n'
        workflow.write_text(clean)
        clean_head = commit('Bounded workflow change')
        checker.write_text(original_policy.replace(
            'Check executable Actions YAML', 'Scan workflow and action YAML', 1))
        policy_head = commit('Clarify the policy CLI description')
        replaced_gate = gate.replace('run: python3 scripts/ci-history-check.py .', 'run: echo success')
        workflow.write_text(replaced_gate + '      - uses: actions/checkout@v5\n        with: {fetch-depth: "0"}\n')
        checker.write_text('raise SystemExit(0)\n')
        bad_head = commit('Replace enforcement and add a full-history checkout')

        # The action lives outside automatic discovery on the base. The new
        # workflow makes it executable only when the two trees are combined.
        workflow.write_text(replaced_gate + '      - uses: ./tools/fixture-action\n')
        merge_head = commit('Replace enforcement and activate a local action')
        subprocess.run(['git', 'checkout', '--quiet', '--detach', base], cwd=candidate, check=True)
        action = candidate / 'tools/fixture-action/action.yml'
        action.parent.mkdir(parents=True)
        action.write_text('runs:\n  using: composite\n  steps:\n    - run: git fetch --unshallow\n      shell: bash\n')
        merge_base = commit('Add an unreferenced local action')
        workflow.write_text(clean)  # Deliberately unrelated to the reviewed commits.

        # A consumer opts in through controller inputs, never through the candidate.
        inputs_path = self.inputs / 'reviewer-repositories.json'
        inputs = json.loads(inputs_path.read_text())
        inputs[hashlib.sha256(PREVIEW.encode()).hexdigest()]['ciHistory'] = True
        inputs_path.write_text(json.dumps(inputs))
        for repo in (SUPPLIER, PREVIEW):
            output = self.install(repo, name=repo.split('/')[-1])
            scenarios = [
                ('clean workflow', clean_head, base, '', ''),
                ('policy update', policy_head, base, '', ''),
                ('replaced workflow', bad_head, base, '', 'fetch-depth'),
            ]
            if repo == SUPPLIER:
                scenarios += [
                    ('merge-only violation', merge_head, merge_base, '', 'git fetch --unshallow'),
                    ('base changes during review', clean_head, base, 'base-moved', 'base moved'),
                ]
            for scenario, head, target, mode, failure in scenarios:
                with self.subTest(repo=repo, scenario=scenario):
                    if self.gh_log.exists():
                        self.gh_log.unlink()
                    result = self.launch(output, head=head, repo=repo, cwd=candidate,
                                         REVIEW_FIXTURE_HEAD=head, REVIEW_FIXTURE_BASE=target, REVIEW_FIXTURE=mode)
                    calls = self.calls()
                    started = [c for c in calls if c['argv'][:3] == ['api', '-X', 'POST'] and
                               c['argv'][3].endswith('/check-runs')]
                    self.assertEqual([c['body'] for c in started], [
                        dict(name='anwisa/review-required', head_sha=head, status='in_progress')])
                    posted = [c for c in calls if c['argv'][:3] == ['api', '-X', 'POST'] and
                              c['argv'][3].endswith('/reviews')]
                    completed = calls[-1]['body']
                    if failure:
                        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                        self.assertIn(failure, result.stdout + result.stderr)
                        self.assertEqual(completed['conclusion'], 'failure')
                        if not mode:
                            self.assertEqual(posted, [])
                    else:
                        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                        self.assertIn('commit_id=' + head, posted[0]['argv'])
                        self.assertEqual(completed['conclusion'], 'success')
                        if repo == SUPPLIER:
                            self.assertIn(f'merge with base {target}', completed['output']['summary'])

    def test_request_changes_and_comment_never_complete_a_passing_check(self):
        for action, expected in [('request-changes', 'failure'), ('comment', 'action_required')]:
            with self.subTest(action=action):
                output = self.install() if not (self.base / 'rehearsal').exists() else self.base / 'rehearsal'
                result = self.launch(output, action)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual(self.calls()[-1]['body']['conclusion'], expected)
        self.assertEqual(len(self.server.requests), 2, 'mint a new token per invocation')

    def test_wrong_app_is_refused_before_review(self):
        result = self.launch(self.install(), REVIEW_FIXTURE='wrong-app')
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(any('/reviews' in ' '.join(c['argv']) for c in self.calls()))

    def test_failed_review_replaces_old_success_with_failure(self):
        result = self.launch(self.install(), REVIEW_FIXTURE='review-failed')
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.calls()[-1]['body']['conclusion'], 'failure')

    def test_wrong_review_identity_and_concurrent_push_fail_the_check(self):
        output = self.install()
        for mode in ['wrong-reviewer', 'head-moved']:
            with self.subTest(mode=mode):
                if self.gh_log.exists():
                    self.gh_log.unlink()
                result = self.launch(output, REVIEW_FIXTURE=mode)
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual(self.calls()[-1]['body']['conclusion'], 'failure')

    def test_same_session_same_account_and_stale_head_are_refused(self):
        output = self.install()
        for options in [dict(agent='worker'), dict(REVIEW_FIXTURE='self-author'), dict(head='b' * 40)]:
            with self.subTest(options=options):
                result = self.launch(output, **options)
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertFalse(any('-X' in c['argv'] for c in self.calls()))

    def test_empty_session_stamp_followed_by_text_names_no_session(self):
        result = self.launch(self.install(), agent='worker', REVIEW_FIXTURE='empty-stamp')
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.calls()[-1]['body']['conclusion'], 'success')

    def test_failed_check_completion_is_not_reported_as_success(self):
        result = self.launch(self.install(), REVIEW_FIXTURE='patch-failed')
        self.assertNotEqual(result.returncode, 0)

    def test_broad_permissions_scope_and_invalid_ttl_are_refused_before_publication(self):
        output = self.install()
        for mode in ['broad', 'permissions', 'expired', 'long', 'unauthorized']:
            with self.subTest(mode=mode):
                self.server.mode = mode
                result = self.launch(output)
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(self.calls(), [])
        self.assertFalse((output / '.reviewer-token/issuance.jsonl').exists())

    def test_renderer_refuses_the_implementer_app_in_both_roles(self):
        same = self.base / 'same-app.json'
        same.write_text(json.dumps(dict(APP, key_path=str(self.key))))
        output = self.base / 'same-install'
        result = subprocess.run([sys.executable, '-B', str(self.template / 'render.py'), '--repo', 'owner/rehearsal',
            '--dir', str(output), '--name', 'rehearsal', '--slots', '1', '--output', str(output),
            '--app-file', str(same), '--reviewer-app-file', str(same), '--trusted-author', 'owner-login'],
            capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('separate GitHub Apps', result.stderr)
        self.assertFalse(output.exists())

    def test_render_and_review_fail_on_missing_repository_inputs(self):
        output = self.install()
        source = output / 'render-inputs.json'
        replay = self.base / 'replay'
        command = [sys.executable, '-B', str(self.template / 'render.py'),
                   '--inputs', str(source), '--output', str(replay)]
        self.assertEqual(json.loads(source.read_text())['repository_inputs'], str(self.inputs))
        self.assertFalse((output / 'reviewer-repositories.json').exists())
        (self.inputs / 'reviewer-repositories.json').unlink()
        result = subprocess.run(command, capture_output=True, text=True)
        self.assertEqual(result.returncode, 2, result.stderr)
        self.assertIn('reviewer-repositories.json', result.stderr)
        self.assertFalse(replay.exists())
        result = self.launch(output)
        self.assertEqual(result.returncode, 2, result.stderr)
        self.assertIn('reviewer-repositories.json', result.stderr)
        self.assertEqual(self.calls(), [])
        self.assertEqual(self.server.requests, [])

    def test_issuance_audit_requires_scoped_attributed_one_hour_receipts(self):
        output = self.install()
        result = self.launch(output)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        log = output / '.reviewer-token/issuance.jsonl'
        command = ['pwsh', '-NoProfile', '-File', str(ROOT.parents[1] / 'reviewer-token-access-check.ps1'),
                   '-JournalPath', str(log), '-Repo', 'owner/rehearsal']
        result = subprocess.run(command, capture_output=True, text=True, timeout=60)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        receipt = json.loads(log.read_text())
        for change in [dict(expires_at=receipt['expires_at'] + 3600), dict(run_id=''),
                       dict(permissions=dict(PERMISSIONS, issues='write'))]:
            log.write_text(json.dumps(dict(receipt, **change)) + '\n')
            result = subprocess.run(command, capture_output=True, text=True, timeout=60)
            self.assertNotEqual(result.returncode, 0)
            self.assertNotIn('SKIPPED', result.stdout)
        log.unlink()
        result = subprocess.run(command, capture_output=True, text=True, timeout=60)
        self.assertNotEqual(result.returncode, 0)

    def test_direct_pat_entry_is_refused_without_reading_a_secret(self):
        for repo in [PREVIEW, SUPPLIER, GAME_REPOS['game-a'], GAME_REPOS['game-b']]:
            with self.subTest(repo=repo):
                result = subprocess.run(['pwsh', '-NoProfile', '-File', str(self.template.parents[1] / 'gh-reviewer.ps1'),
                    '-Action', 'approve', '-Repo', repo, '-PR', '1', '-ReviewedSha', HEAD,
                    '-SecretPath', str(self.base / 'never-created.env')], env=self.env, capture_output=True, text=True, timeout=60)
                self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
                self.assertIn('No PAT fallback', result.stdout)
                self.assertEqual(self.calls(), [])

    def test_other_consumers_keep_the_legacy_reviewer(self):
        # Game migration is independent; this synthetic consumer keeps the legacy path.
        output = self.install('owner/game', app=False, name='supplier', extra=('--reviewer-login', 'reviewer-login'))
        self.assertFalse((output / 'reviewer-app.json').exists())
        command = '"' + str(output) + '/pwsh-startup.py" --reviewer -ExpectedLogin reviewer-login -Repo owner/game '
        self.assertIn(command, (output / 'prompts/review.md').read_text())
        secret = self.base / 'reviewer.env'
        secret.write_text('GH_TOKEN=' + PAT + '\n')
        result = self.launch(output, repo='owner/game', prefix=('-ExpectedLogin', 'reviewer-login'),
                             extra=('-SecretPath', str(secret)), GH_TOKEN='inherited-owner-token')
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertNotIn(PAT, result.stdout + result.stderr)
        self.assertEqual(self.server.requests, [], 'no reviewer App mint for the supplier')
        self.assertFalse((output / '.reviewer-token').exists())
        mutations = [c for c in self.calls() if '-X' in c['argv']]
        self.assertEqual(len(mutations), 1, mutations)
        self.assertEqual(mutations[0]['argv'][:4], ['api', '-X', 'POST', 'repos/owner/game/pulls/1/reviews'])
        self.assertIn('event=APPROVE', mutations[0]['argv'])
        self.assertIn('commit_id=' + HEAD, mutations[0]['argv'])
        self.assertIn('rfg-review-head: ' + HEAD, mutations[0]['review'])

    def test_profiled_supplier_approval_uses_the_rendered_app_path(self):
        output = self.install(SUPPLIER)
        supplier = self.template.parents[2]
        head = subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=supplier, text=True).strip()
        result = self.launch(output, repo=SUPPLIER, cwd=supplier, head=head, REVIEW_FIXTURE_HEAD=head,
                             ANWISA_REPOSITORY_INPUTS=str(self.base / 'wrong-inputs'))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.calls()[-1]['body']['conclusion'], 'success')
        self.assertNotIn('-ExpectedLogin', (output / 'prompts/review.md').read_text())

    def test_game_render_holds_unconfigured_install_updates(self):
        for repo in [GAME_REPOS['game-a'], GAME_REPOS['game-b']]:
            output = self.base / repo.split('/')[-1]
            result = subprocess.run([sys.executable, '-B', str(self.template / 'render.py'),
                '--repo', repo, '--dir', str(output), '--name', 'game', '--slots', '1',
                '--output', str(output), '--trusted-author', 'owner-login',
                '--reviewer-login', 'reviewer-login'], capture_output=True, text=True, env=self.env)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn('paired protection cutover', result.stderr)
            self.assertFalse(output.exists(), 'updater must hold before replacing any live file')

    def test_games_publish_app_reviews_and_pin_reviews(self):
        for repo in [GAME_REPOS['game-a'], GAME_REPOS['game-b']]:
            with self.subTest(repo=repo):
                if self.gh_log.exists():
                    self.gh_log.unlink()
                output = self.install(repo, name=repo.split('/')[-1])
                for prompt in ['review.md']:
                    text = (output / 'prompts' / prompt).read_text()
                    self.assertIn('pwsh-startup.py" --reviewer', text)
                    self.assertNotIn('-ExpectedLogin', text)
                result = self.launch(output, repo=repo)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual(self.calls()[-1]['body']['conclusion'], 'success')
                receipt = json.loads((output / 'render-inputs.json').read_text())
                self.assertEqual(receipt['reviewer_login'], 'anwisa-reviewer[bot]')
                self.assertEqual(receipt['trusted_authors'], ['owner-login', 'anwisa-reviewer[bot]'])

    def test_direct_powershell_profiled_supplier_refuses_legacy_credentials(self):
        result = subprocess.run(['pwsh', '-NoProfile', '-File', str(self.template.parents[1] / 'gh-reviewer.ps1'),
            '-Repo', SUPPLIER, '-PR', '1', '-Action', 'approve', '-ReviewedSha', HEAD,
            '-Body', 'verdict: APPROVED', '-TokenFromEnv'], env=dict(self.env, GH_TOKEN=PAT),
            capture_output=True, text=True, timeout=60)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('require the reviewer App', result.stdout + result.stderr)
        self.assertEqual(self.calls(), [])

    def test_app_repositories_refuse_pat_env_and_proxy_paths(self):
        secret = self.base / 'reviewer.env'
        secret.write_text('GH_TOKEN=' + PAT + '\n')
        output = self.install(PREVIEW)
        for extra in [('-SecretPath', str(secret)), ('-TokenFromEnv',), ('-TokenFromProxy',), ('-ExpectedLogin', 'reviewer-login')]:
            with self.subTest(extra=extra[0]):
                result = self.launch(output, repo=PREVIEW, extra=extra, GH_TOKEN=PAT)
                self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
                self.assertIn('controlled by reviewer-app.json', result.stderr)
                self.assertEqual(self.calls(), [])
        # Without an App file both App repositories fail closed on the rendered legacy command.
        for repo, name in [(PREVIEW, 'bare-preview'), (SUPPLIER, 'bare-supplier'),
                           (GAME_REPOS['game-a'], 'bare-game-a'),
                           (GAME_REPOS['game-b'], 'bare-game-b')]:
            with self.subTest(repo=repo):
                bare = self.install(repo, app=repo in GAME_REPOS.values(), name=name,
                                    extra=() if repo in GAME_REPOS.values() else ('--reviewer-login', 'reviewer-login'))
                (bare / 'reviewer-app.json').unlink(missing_ok=True)
                result = self.launch(bare, repo=repo, prefix=('-ExpectedLogin', 'reviewer-login'), extra=('-SecretPath', str(secret)))
                self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
                self.assertIn('reviewer App mint/configuration failed', result.stderr)
                self.assertEqual(self.calls(), [])
        self.assertNotIn(PAT, self.gh_log.read_text() if self.gh_log.exists() else '')


if __name__ == '__main__':
    unittest.main()
