"""Exercise shared pin generation with real git trees and PowerShell.

Only GitHub responses are substituted; no network, live install or runner is used.
"""
import base64
import importlib.util
import io
import json
import os
import re
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import tarfile
import unittest
from unittest.mock import patch

REPO = Path(sys.argv.pop(1)).resolve()
TEMPLATE = REPO / 'scripts/anwisa/mac'
LEGACY_LIVE_GATE = '\u0073tudio-live-check'
# scripts/onboard.ps1 of the last pre-channel release (52afcb7ce271), baked as the one file
# this fixture runs. Its owner login and supplier slug defaults are made-up values here.
LEGACY_ONBOARD = Path(__file__).with_name('pre-channel-onboard.tar')
FLAKY = 'Non-code check red (does not redden main): flaky:'
spec = importlib.util.spec_from_file_location('pin_channel', TEMPLATE / 'pin-channel.py')
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


def git(root, *args):
    return module.run('git', '-C', str(root), *args)


def init(root):
    root.mkdir(parents=True)
    git(root, 'init', '-b', 'main')
    git(root, 'config', 'user.name', 'fixture')
    git(root, 'config', 'user.email', 'fixture@example.invalid')


def commit(root, message):
    git(root, 'add', '--all')
    git(root, 'commit', '-m', message)
    return git(root, 'rev-parse', 'HEAD')


def unpack_fixture(root):
    # Fixture files carry a `.txt` suffix and store legacy Russian lines as \uXXXX escapes (the
    # tree holds no Cyrillic); drop the suffix and decode the escapes, byte for byte otherwise.
    for source in list(root.rglob('*.txt')):
        text = source.read_bytes().decode('utf-8')
        decoded = re.sub(r'\\u([0-9a-fA-F]{4})', lambda m: chr(int(m.group(1), 16)), text)
        target = source.with_name(source.stem.replace('legacy-live-check', LEGACY_LIVE_GATE))
        if decoded == text:
            source.rename(target)
        else:
            target.write_bytes(decoded.encode('utf-8'))
            source.unlink()


FAKE_GH = '''import json, os, sys
args = sys.argv[1:]
api = json.load(open(os.environ['FAKE_GH_API'], encoding='utf-8'))
if args[:2] == ['pr', 'view']:
    pr = api['repos/' + os.environ['GITHUB_REPOSITORY'] + '/pulls/' + args[2]]
    print(json.dumps({'body': pr['body'], 'labels': pr['labels']}))
elif '--method' in args:
    if api.get('reject_status'):
        sys.stderr.write('gh: status publication failed (HTTP 403)\\n')
        sys.exit(1)
    fields = dict(a.split('=', 1) for a in args[args.index('-f') + 1::2])
    with open(os.environ['FAKE_GH_LOG'], 'a', encoding='utf-8') as log:
        log.write(json.dumps({'endpoint': args[1], **fields}) + '\\n')
    print('{}')
elif args[1] in api:
    data = api[args[1]]
    if args[1].endswith('/comments') and 'next_comments' in api:
        marker = os.environ['FAKE_GH_API'] + '.read'
        if os.path.exists(marker):
            data = api['next_comments']
        else:
            open(marker, 'w').close()
    print(json.dumps([data] if '--slurp' in args else data))
else:
    sys.stderr.write('gh: Not Found (HTTP 404)\\n')
    sys.exit(1)
'''


def retired_references(root):
    """Inspect every generated file, including game kit and vendored kit snapshots."""
    stale = []
    for path in root.rglob('*'):
        if '.git' in path.relative_to(root).parts or not path.is_file():
            continue
        for match in re.finditer(rf'golden-run-line-check|{LEGACY_LIVE_GATE}(?!-issue-)(\.ps1)?',
                                 path.read_text(errors='replace')):
            stale.append(f'{path.relative_to(root).as_posix()}: {match.group(0)}')
    return stale


def run_generated_body_job(workflow, consumer, tmp, body, files, issue, *, comments=(), next_comments=None,
                           publish_status=True, reject_status=False, expected_exit=0):
    """Run the rendered PowerShell job with the supplier and a synthetic GitHub API."""
    work = Path(tmp) / 'job'
    shutil.rmtree(work, ignore_errors=True)
    (work / 'bin').mkdir(parents=True)
    checkout = re.search(r'^          path: (\S+)$', workflow, re.M)[1]
    sparse = re.search(r'^          sparse-checkout: \|\n((?: {12}/[^\n]+\n)+)', workflow, re.M)[1]
    for pattern in sparse.splitlines():
        path = pattern.strip().lstrip('/')
        target = work / checkout / path
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(REPO / path, target)
    gh = work / 'bin/gh'
    gh.write_text(f'#!{sys.executable}\n{FAKE_GH}')
    gh.chmod(0o755)
    manifest = json.loads((consumer / module.MANIFEST).read_text())
    repo, head, base = manifest['targetRepo'], 'a' * 40, 'b' * 40
    api = {f'repos/{repo}/pulls/42': {'body': body, 'labels': [], 'state': 'open', 'changed_files': len(files),
                                    'head': {'sha': head}, 'base': {'sha': base, 'repo': {'full_name': repo}}},
           f'repos/{repo}/pulls/42/files': [{'filename': f, 'status': 'modified'} for f in files],
           f'repos/{repo}/issues/42/comments': list(comments),
           f'repos/{repo}/issues/1': issue, 'reject_status': reject_status}
    if next_comments is not None:
        api['next_comments'] = next_comments
    policy = manifest['gateSets'].get('prBody') or {}
    for path in {module.MANIFEST, '.github/workflows/verify.yml', 'review-policy.json',
                 'kit/tools/readability-check.ps1', 'scripts/verify-fast-skip-check.ps1',
                 policy.get('bypassScript'), policy.get('liveCheck', {}).get('readabilityScript')}:
        if path and (consumer / path).is_file():
            content = base64.b64encode((consumer / path).read_bytes()).decode()
            api[f'repos/{repo}/contents/{path}?ref={base}'] = {'type': 'file', 'encoding': 'base64', 'content': content}
    (work / 'api.json').write_text(json.dumps(api), encoding='utf-8')
    log = work / 'statuses.jsonl'
    env = dict(os.environ, PATH=f"{work / 'bin'}{os.pathsep}{os.environ['PATH']}",
               GITHUB_WORKSPACE=str(work), GITHUB_REPOSITORY=repo, GITHUB_SERVER_URL='https://example.invalid',
               GITHUB_RUN_ID='314', PR_NUMBER='42', PUBLISH_STATUS=str(publish_status).lower(),
               FAKE_GH_API=str(work / 'api.json'), FAKE_GH_LOG=str(log))
    env.pop('ANWISA_GH_PREFETCH', None)
    run_block = workflow.split('        shell: pwsh\n        run: |\n', 1)[1]
    script = '\n'.join(line[10:] for line in run_block.splitlines() if line.startswith(' ' * 10))
    result = subprocess.run(['pwsh', '-NoProfile', '-Command', script], cwd=work, env=env,
                            capture_output=True, text=True, timeout=60)
    output = result.stdout + result.stderr
    assert result.returncode == expected_exit, f'expected exit {expected_exit}, got {result.returncode}\n{output}'
    statuses = {}
    for line in (log.read_text(encoding='utf-8') if log.exists() else '').splitlines():
        status = json.loads(line)
        assert status['endpoint'] == f'repos/{repo}/statuses/{head}', status
        statuses[status['context']] = status['state']
    return statuses, output


class SupplierGreen(unittest.TestCase):
    """Both supplier callers pass MAIN_CHECKS to the production green() boundary."""
    def setUp(self):
        self.sha = 'a' * 40
        self.channel = module.Channel('owner/supplier', '.', '.', '.')
        self.endpoint = f'repos/owner/supplier/commits/{self.sha}'
        self.push = {'name': 'verify-main', 'id': 1, 'app': {'id': 15368},
                     'head_sha': self.sha, 'status': 'completed', 'conclusion': 'success'}

    def green(self, statuses, later, *, supplier=True, push=True):
        # Substitute only paginated GitHub responses, retaining the real supplier rule.
        pages = {self.endpoint + '/statuses?per_page=100': statuses,
                 self.endpoint + '/check-runs?per_page=100':
                     [{'check_runs': [self.push] if push else []}, {'check_runs': [later]}]}
        with patch.object(self.channel, 'pages', side_effect=pages.__getitem__):
            return self.channel.green('owner/supplier', self.sha, module.MAIN_CHECKS, supplier=supplier)

    def test_success_status_survives_later_guard_cancelled_schedule(self):
        cancelled = dict(self.push, id=2, conclusion='cancelled')
        self.assertTrue(self.green([[{'context': 'verify-main-hourly', 'id': 1,
                                     'state': 'success'}]], cancelled))

    def test_early_success_waits_for_full_verify(self):
        for state in ('queued', 'in_progress', 'waiting', 'pending'):
            for push in (True, False):
                with self.subTest(state=state, prior_success=push):
                    self.assertFalse(self.green([[{'context': 'verify-main-hourly', 'id': 1,
                                                   'state': 'success'}]],
                                                dict(self.push, id=2, status=state, conclusion=None),
                                                push=push))

    def test_success_status_still_requires_successful_verify(self):
        for conclusion in ('cancelled', 'failure', 'timed_out', 'skipped', 'neutral'):
            with self.subTest(conclusion=conclusion):
                self.assertFalse(self.green([[{'context': 'verify-main-hourly', 'id': 1,
                                               'state': 'success'}]],
                                            dict(self.push, id=2, conclusion=conclusion), push=False))

    def test_consumer_cancelled_check_is_not_ignored(self):
        self.assertFalse(self.green([[{'context': 'verify-main-hourly', 'id': 1,
                                       'state': 'success'}]],
                                    dict(self.push, id=2, conclusion='cancelled'), supplier=False))

    def test_non_success_or_missing_status_holds_supplier_delivery(self):
        # Even a successful push cannot supply the missing workflow verdict. A genuine
        # cancellation, failed verify or running verify without success must also hold.
        for state in ('failure', 'error', 'pending', None):
            for status, conclusion in (('completed', 'success'), ('completed', 'cancelled'),
                                       ('completed', 'failure'), ('in_progress', None)):
                with self.subTest(state=state, run_status=status, conclusion=conclusion):
                    statuses = [[{'context': 'unrelated', 'id': 3, 'state': 'success'}]]
                    if state:
                        # A later non-success must override an older green, across pages.
                        statuses = [[{'context': 'verify-main-hourly', 'id': 2, 'state': state}],
                                    [{'context': 'verify-main-hourly', 'id': 1, 'state': 'success'}]]
                    self.assertFalse(self.green(statuses, dict(self.push, id=2, status=status,
                                                               conclusion=conclusion)))

class PinChannel(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.temp = tempfile.TemporaryDirectory()
        cls.base = Path(cls.temp.name)
        supplier = cls.base / 'supplier'
        init(supplier)
        (supplier / 'scripts').mkdir()
        with tarfile.open(LEGACY_ONBOARD) as archive:
            old = archive.extractfile('scripts/onboard.ps1').read().decode('utf-8').rstrip('\n')
        if '[switch]$GenerateOnly' in old:
            raise AssertionError('legacy fixture must take the pre-channel rendering path')
        (supplier / 'scripts/onboard.ps1').write_text(old + '\n')
        cls.old = commit(supplier, 'pre-channel supplier')
        shutil.copyfile(REPO / 'scripts/onboard.ps1', supplier / 'scripts/onboard.ps1')
        shutil.copyfile(REPO / 'scripts/consumer-language.py', supplier / 'scripts/consumer-language.py')
        shutil.copytree(REPO / 'scripts/onboard', supplier / 'scripts/onboard')
        shutil.copytree(REPO / 'scripts/migrations', supplier / 'scripts/migrations')
        cls.target = commit(supplier, 'channel supplier')
        # A local bare origin keeps fetch semantics identical to the installed clone.
        remote = cls.base / 'supplier.git'
        module.run('git', 'clone', '--bare', str(supplier), str(remote))
        git(supplier, 'remote', 'add', 'origin', str(remote))
        cls.supplier = supplier

    @classmethod
    def tearDownClass(cls):
        cls.temp.cleanup()

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        base = Path(self.temp.name)
        game = base / 'game'
        init(game)
        (game / '.anwisa').mkdir()
        manifest = {'schemaVersion': 1, 'pin': self.old, 'anwisaRepo': 'owner/supplier',
                    'targetRepo': 'owner/game', 'projectId': 'game', 'maxPinAgeDays': 14,
                    'secretName': 'READ_PAT', 'custom': {'retain': True},
                    'gateSets': {'prGates': ['linked-issue'],
                                 'treeGates': ['hosted-runner-check']},
                    'ciHosts': {'runners': [{'repo': 'owner/game', 'name': 'runner',
                                            'labels': ['self-hosted', 'Linux', 'X64', 'gates']}]}}
        (game / module.MANIFEST).write_text(json.dumps(manifest))
        (game / '.github/workflows').mkdir(parents=True)
        (game / module.LEGACY).write_text("# Generated by anwisa's scripts/onboard.ps1\nname: legacy\n")
        (game / 'game.txt').write_text('unchanged game')
        self.initial = commit(game, 'consumer at old pin')
        self.remote = base / 'game.git'
        module.run('git', 'clone', '--bare', str(game), str(self.remote))
        git(game, 'remote', 'add', 'origin', str(self.remote))
        state = base / 'state'
        state.mkdir()
        self.channel = module.Channel('owner/game', game, self.supplier, state)

    def test_generation_keeps_deployed_toolchain_floor_and_timeout(self):
        self.channel.upstream = 'owner/supplier'
        with self.channel.tree(self.channel.checkout, self.initial) as game:
            action = game / '.github/actions/runner-toolchain/action.yml'
            action.parent.mkdir(parents=True)
            action.write_text('name: runner toolchain\nruns:\n  using: composite\n  steps: []\n')
            git(game, 'config', 'user.name', 'fixture')
            git(game, 'config', 'user.email', 'fixture@example.invalid')
            commit(game, 'consumer already owns a runner toolchain action')
            self.channel.generate(game, self.supplier, self.target)
            content = (game / '.github/workflows/anwisa-gates.yml').read_text()
            environment = content.split('  environment-contract:', 1)[1].split('  linked-issue:', 1)[0]
            self.assertIn('timeout-minutes: 10', environment)
            self.assertNotIn('timeout-minutes: 5', environment)
            self.assertIn('ref: ${{ github.event.repository.default_branch }}', environment)
            self.assertIn('sparse-checkout: .github/actions', environment)
            self.assertLess(environment.index('uses: ./.github/actions/runner-toolchain'),
                            environment.index('name: checkout anwisa@pin'))
            for marker in ('git floor (2.55.0)', 'git 2.55.0+ required',
                           "if [ \"$low\" != \"2.55.0\" ]", 'git 2.55.0+ / gh'):
                self.assertIn(marker, environment)
            self.assertNotIn('2.43.0', environment)

    def test_golden_pin_generation_has_stable_key_order_and_tree_across_processes(self):
        fixture = REPO / 'tests/fixtures/pr-body-consumers/golden'
        trees = []
        for attempt in range(8):
            with self.subTest(attempt=attempt), tempfile.TemporaryDirectory() as tmp:
                # Start from the unmigrated snapshot each time. An already-applied
                # migration returns early and would conceal process-random key order.
                root = Path(tmp) / 'game'
                shutil.copytree(fixture, root)
                unpack_fixture(root)
                git(root, 'init', '-b', 'main')
                git(root, 'config', 'user.name', 'fixture')
                git(root, 'config', 'user.email', 'fixture@example.invalid')
                commit(root, 'unmigrated golden consumer')
                manifest = json.loads((root / module.MANIFEST).read_text())
                channel = module.Channel(manifest['targetRepo'], root, self.supplier, Path(tmp) / 'state')
                channel.upstream = manifest['anwisaRepo']
                # The production entry point launches each migration and onboard
                # -GenerateOnly in fresh pwsh processes, just as trusted() does.
                trees.append(channel.generate(root, REPO, self.target))
                policy = json.loads((root / module.MANIFEST).read_text())['gateSets']['prBody']
                self.assertEqual(list(policy['goldenRun']), ['full', 'room'])
                classes = json.loads((root / 'review-policy.json').read_text())['goldenRun']
                self.assertEqual(policy['goldenRun'], {key: classes[key] for key in ('full', 'room')})
        self.assertEqual(len(set(trees)), 1, f'fresh pwsh processes generated different trees: {trees}')

    def test_pr_body_migration_through_real_pin_generation(self):
        # Authored synthetic workflow and policy profiles, never consumer snapshots.
        fixtures = REPO / 'tests/fixtures/pr-body-consumers'
        for name in ('golden', 'readability'):
            with self.subTest(consumer=name), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp) / 'game'
                shutil.copytree(fixtures / name, root)
                unpack_fixture(root)
                git(root, 'init', '-b', 'main')
                git(root, 'config', 'user.name', 'fixture')
                git(root, 'config', 'user.email', 'fixture@example.invalid')
                before = commit(root, 'synthetic consumer profile')
                manifest = json.loads((root / module.MANIFEST).read_text())
                original = Path(tmp) / 'original'
                shutil.copytree(root, original, ignore=shutil.ignore_patterns('.git'))
                channel = module.Channel(manifest['targetRepo'], root, self.supplier, Path(tmp) / 'state')
                channel.upstream = manifest['anwisaRepo']
                tree = channel.generate(root, REPO, self.target)
                self.assertEqual(tree, channel.generate(root, REPO, self.target), 'migration must be idempotent')
                changed = set(git(root, 'diff', '--cached', '--name-only', before).splitlines())
                self.assertLessEqual(changed, channel.generated_paths(REPO))
                self.assertIn('Russian only in owner chat and in research documents',
                              (root / 'AGENTS.md').read_text())
                self.assertTrue((root / '.anwisa/baselines/comment-language.json').is_file())
                manifest = json.loads((root / module.MANIFEST).read_text())
                self.assertEqual(manifest['gateSets']['prGates'], ['linked-issue', 'pr-body'])
                self.assertFalse(manifest['gateSets']['prBody']['verifyLine'])
                live = manifest['gateSets']['prBody']['liveCheck']
                self.assertEqual(live['evidenceLine'], '\u0053tudio-Live-Check:')
                self.assertIn('**/*.spec.\u006cuau', live['carryOver'])
                self.assertEqual('alternateEvidenceLine' in live, name == 'readability')
                self.assertNotIn('\u0073tudio', manifest['gateSets']['prBody'])
                # Migration 3636 skips a line it cannot find: the decoded legacy Russian lines
                # must be rewritten, or an undecoded fixture would pass silently.
                plan = json.loads((REPO / 'scripts/migrations/3636-pr-body-copies.json').read_text())
                russian = [edit for edit in plan['edits'] if re.search('[\u0400-\u04ff]', edit['old'])]
                applied = [edit for edit in russian if (root / edit['file']).exists()]
                self.assertEqual(len(applied), 5 if name == 'golden' else 1)
                for edit in applied:
                    text = (root / edit['file']).read_text(encoding='utf-8')
                    self.assertNotIn(edit['old'], text, edit['file'])
                    self.assertIn(edit['new'], text, edit['file'])
                body_workflow = (root / '.github/workflows/pr-body.yml').read_text()
                self.assertIn('types: [opened, edited, reopened, synchronize]', body_workflow)
                self.assertIn('runs-on: [gates]', body_workflow)
                self.assertIn('pr-body-check.ps1 -PRNumber', body_workflow)
                self.assertIn('-ConsumerCI', body_workflow)
                self.assertIn('types: [created, edited, deleted]', body_workflow)
                self.assertEqual(body_workflow.count('uses: actions/checkout@'), 1)
                self.assertNotIn('-RepoRoot', body_workflow)
                self.assertNotIn('event.pull_request.body', body_workflow)
                self.assertNotIn('for context in linked-issue', body_workflow)
                self.assertNotIn('-Context "linked-issue"', body_workflow)
                issue = {'labels': [], 'state': 'open'}
                body = 'Closes #1\ngolden-run: 2026-10-24 green'
                paths = ['src/features/fixture.\u006cuau']
                if name == 'golden':
                    paths.append('src/content/golden/room.\u006cuau')
                frame = f"{live['evidenceLine']} Visible HUD checked\n![view](https://example.invalid/view.png)"
                with self.subTest(policy='original base'):
                    statuses, output = run_generated_body_job(
                        body_workflow, original, tmp, body + '\n' + frame, paths, issue)
                    self.assertEqual(statuses, {'pr-body': 'success'}, output)
                    statuses, output = run_generated_body_job(body_workflow, original, tmp, body, paths, issue)
                    self.assertEqual(statuses, {'pr-body': 'failure'}, output)
                    self.assertIn('pr-body [live-check]', output)
                    if name == 'golden':
                        incomplete, violation = 'Closes #1\n' + frame, 'pr-body [golden-run-line]'
                    else:
                        incomplete = body + '\n' + frame + f"\n{live['alternateEvidenceLine']} {{}}"
                        violation = 'pr-body [readability]'
                    statuses, output = run_generated_body_job(
                        body_workflow, original, tmp, incomplete, paths, issue)
                    self.assertEqual(statuses, {'pr-body': 'failure'}, output)
                    self.assertIn(violation, output)
                if name == 'golden':
                    unrelated = Path(tmp) / 'unrelated'
                    for path in (module.MANIFEST, '.github/workflows/verify.yml'):
                        (unrelated / path).parent.mkdir(parents=True, exist_ok=True)
                        shutil.copyfile(original / path, unrelated / path)
                    statuses, output = run_generated_body_job(
                        body_workflow, unrelated, tmp, body, paths, issue, expected_exit=2)
                    self.assertEqual(statuses, {'pr-body': 'failure'}, output)
                    self.assertIn('The trusted base has no enabled PR-body policy', output)
                    invalid = json.loads((original / module.MANIFEST).read_text())
                    invalid['gateSets']['prGates'].append('pr-body')
                    invalid['gateSets']['prBody'] = {'verifyLine': 'false'}
                    (original / module.MANIFEST).write_text(json.dumps(invalid))
                    statuses, output = run_generated_body_job(
                        body_workflow, original, tmp, body, paths, issue, expected_exit=2)
                    self.assertEqual(statuses, {'pr-body': 'failure'}, output)
                    self.assertIn('requires verifyLine and liveCheck.enabled booleans', output)
                if name == 'golden':
                    evidence = {'id': 10, 'body': frame}
                    statuses, output = run_generated_body_job(body_workflow, root, tmp, body, paths, issue,
                                                              comments=[evidence])
                    self.assertEqual(statuses, {'pr-body': 'success'}, output)
                    for changed in ([], [{'id': 10, 'body': 'Evidence withdrawn'}]):
                        with self.subTest(comment_recheck=changed):
                            statuses, output = run_generated_body_job(body_workflow, root, tmp, body, paths, issue,
                                                                      comments=[evidence], next_comments=changed)
                            self.assertEqual(statuses, {}, output)
                            self.assertIn('PR comments changed during the check', output)
                            statuses, output = run_generated_body_job(body_workflow, root, tmp, body, paths, issue,
                                                                      comments=changed)
                            self.assertEqual(statuses, {'pr-body': 'failure'}, output)
                            statuses, output = run_generated_body_job(body_workflow, root, tmp, body, paths, issue,
                                                                      comments=[evidence])
                            self.assertEqual(statuses, {'pr-body': 'success'}, output)
                    statuses, output = run_generated_body_job(
                        body_workflow, root, tmp, body, paths, issue, publish_status=False, expected_exit=1)
                    self.assertEqual(statuses, {}, output)
                    self.assertIn('pr-body [live-check]', output)
                    statuses, output = run_generated_body_job(
                        body_workflow, root, tmp, body, paths, issue, comments=[evidence],
                        reject_status=True, expected_exit=2)
                    self.assertEqual(statuses, {}, output)
                    self.assertIn('status publication failed', output)
                # The generated job publishes only the advisory pr-body verdict: no
                # roadmap-link status exists, with or without a milestone.
                # A consumer body in the game's own language: "zelyonyi" = "green".
                untested = ('Closes #1\ngolden-run: 2026-10-24 \u0437\u0435\u043b\u0451\u043d\u044b\u0439', ['tests/game/Quest.spec.js'])
                statuses, output = run_generated_body_job(
                    body_workflow, root, tmp, *untested, {'milestone': {'title': 'M1'}, 'labels': [], 'state': 'open'})
                self.assertEqual(statuses, {'pr-body': 'failure'}, output)
                self.assertIn('pr-body [new-tests]', output)
                statuses, output = run_generated_body_job(
                    body_workflow, root, tmp, *untested, {'milestone': None, 'labels': [], 'state': 'open'})
                self.assertEqual(statuses, {'pr-body': 'failure'}, output)
                self.assertNotIn('roadmap', body_workflow)
                self.assertNotIn('milestone', output)
                gates = (root / '.github/workflows/anwisa-gates.yml').read_text()
                self.assertNotIn('roadmap-link-check.ps1', gates)
                self.assertIn('linked-issue-check.ps1', gates)
                verify = (root / '.github/workflows/verify.yml').read_text()
                events = __import__('re').search(r'types: \[([^]]+)\]', verify).group(1).split(', ')
                self.assertNotIn('edited', events)
                self.assertIn('synchronize', events)
                self.assertNotIn('golden-run-line-check', verify)
                self.assertNotIn('readability-check', verify)
                self.assertNotIn('event.action', verify)
                self.assertNotIn('actions/runs', verify)
                self.assertFalse((root / f'.github/workflows/{LEGACY_LIVE_GATE}.yml').exists())
                self.assertFalse((root / '.github/workflows/verify-line-sha.yml').exists())
                self.assertFalse((root / 'scripts/tests/verify-edited-wait.tests.ps1').exists())
                self.assertFalse((root / 'scripts/tests/readability-integration.tests.ps1').exists())
                self.assertNotIn('close/reopen', (root / 'AGENTS.md').read_text())
                # No game copy of the body rule remains.
                for path in ('scripts/golden-run-line-check.ps1', 'scripts/tests/golden-run-line-check.tests.ps1',
                             f'scripts/{LEGACY_LIVE_GATE}.ps1',
                             f'scripts/tests/{LEGACY_LIVE_GATE}.tests.ps1',
                             f'scripts/tests/{LEGACY_LIVE_GATE}-frames.tests.ps1'):
                    self.assertFalse((root / path).exists(), path)
                kept = {'golden': ['scripts/verify-line-sha-check.ps1', 'scripts/verify-fast-skip-check.ps1'],
                        'readability': ['kit/tools/readability-check.ps1']}[name]
                for path in kept:
                    self.assertTrue((root / path).is_file(), path)
                kit_root = 'kit' if name == 'readability' else 'vendor/kit'
                for test in ('readability-check', 'pr-frames'):
                    kit = subprocess.run(['pwsh', '-NoProfile', '-File', f'{kit_root}/tools/tests/{test}.tests.ps1'],
                                         cwd=root, capture_output=True, text=True)
                    self.assertEqual(kit.returncode, 0, kit.stdout + kit.stderr)
                self.assertEqual(retired_references(root), [])
                self.assertIn('scripts/pr-body-check.ps1 -RepoRoot . -BodyFile', (root / 'AGENTS.md').read_text())
                statuses, output = run_generated_body_job(
                    body_workflow, root, tmp, 'Closes #1\ngolden-run: 2026-10-24 \u0437\u0435\u043b\u0451\u043d\u044b\u0439', ['docs/note.md'],
                    {'milestone': None, 'labels': [], 'state': 'open'})
                self.assertEqual(statuses, {'pr-body': 'success'}, output)
                if name == 'golden':
                    # Execute the exact generated aggregator shell, including skipped/null/
                    # timed-out/cancelled slow outcomes. No API lookup of older runs exists.
                    shell = verify.split('      - name: both tiers must be green\n', 1)[1].split('        run: |\n', 1)[1]
                    shell = '\n'.join(line[10:] for line in shell.splitlines())
                    for fast, slow in [('success', 'success'), ('failure', 'success'),
                                       *[('success', x) for x in ('failure', 'cancelled', 'timed_out', 'skipped', '')]]:
                        result = subprocess.run(['bash', '-c', shell], capture_output=True, text=True,
                                                env=dict(os.environ, FAST=fast, SLOW=slow))
                        self.assertEqual(result.returncode == 0, fast == slow == 'success', (fast, slow))
                    self.assertIn('uses: ./.github/workflows/verify-comment.yml', verify)
                    self.assertIn('read CI comments and check head', verify)

                # Future game edits belong to the game, even if their shapes would not
                # match the old migration's assumptions. Exercise the real channel again.
                commit(root, 'apply pr-body migration')
                verify_path = root / '.github/workflows/verify.yml'
                later_verify = verify + '''      - name: later game-owned step
        run: echo "event.action actions/runs"
      # edited documentation belongs to the game
'''
                later_verify = later_verify.replace('types: [opened, synchronize, reopened]',
                                                    'types: [reopened, synchronize, opened]')
                later_verify = later_verify.replace('scripts/verify.ps1', 'scripts/game-verify.ps1')
                verify_path.write_text(later_verify)
                # The applied marker must also precede capability detection.
                if name == 'golden':
                    policy_path = root / 'review-policy.json'
                    policy = json.loads(policy_path.read_text())
                    policy['goldenRun']['full'].append('^src/future/')
                    policy_path.write_text(json.dumps(policy))
                commit(root, 'evolve game verification after migration')
                before_bump = git(root, 'rev-parse', 'HEAD^{tree}')
                self.assertEqual(channel.generate(root, REPO, self.target), before_bump)
                self.assertEqual(verify_path.read_text(), later_verify)

                # Upgrade an already-migrated pin that still has the old adapter. A stale
                # kit reference must never resurrect it or disappear behind a kit whitelist.
                adapter = root / f'scripts/{LEGACY_LIVE_GATE}.ps1'
                adapter.write_text('# legacy class adapter\n')
                kit_test = root / f'{kit_root}/tools/tests/readability-check.tests.ps1'
                original = kit_test.read_bytes()
                removed = (f'scripts/{LEGACY_LIVE_GATE}.ps1', f'scripts/tests/{LEGACY_LIVE_GATE}.tests.ps1')
                kit_test.write_bytes(original + ('\n# ' + ' '.join(removed) + '\n').encode())
                commit(root, 'older pin with leftover adapter and stale kit reference')
                channel.generate(root, REPO, self.target)
                self.assertFalse(adapter.exists(), 'a previously applied pin must remove the adapter')
                self.assertEqual(retired_references(root), [
                    f'{kit_test.relative_to(root).as_posix()}: {LEGACY_LIVE_GATE}.ps1',
                    f'{kit_test.relative_to(root).as_posix()}: {LEGACY_LIVE_GATE}'])
                kit_test.write_bytes(original)
                self.assertEqual(retired_references(root), [])

    def own_pr_body(self):
        """The consumer extends pr-body.yml with its own gate and declares it owned.

        A pin is the manifest pin's exact text; the inline comment, the script data of a `run: |`
        block and a step's `env` mapping hold other SHAs, which stay as they are.
        """
        game = self.channel.checkout
        manifest = json.loads((game / module.MANIFEST).read_text())
        manifest['gateSets']['prGates'].append('pr-body')
        manifest['ownedWorkflows'] = ['.github/workflows/pr-body.yml']
        (game / module.MANIFEST).write_text(json.dumps(manifest))
        owned = ('# Consumer PR-body gates.\nname: pr-body\non:\n  pull_request:\n  issue_comment:\n'
                 'jobs:\n  pr-body:\n    runs-on: [gates]\n    steps:\n'
                 '      - name: checkout anwisa@pin\n        uses: actions/checkout@v5\n        with:\n'
                 '          repository: owner/supplier\n'
                 '          ref: ' + self.old + ' # previous reviewed commit ' + 'e' * 40 + '\n'
                 '      - uses: owner/supplier/.github/actions/setup@' + self.old + '\n'
                 '      - name: area share\n        run: pwsh -File scripts/area-share-check.ps1\n'
                 '      - name: own env data\n        run: echo "$ref"\n        env:\n'
                 '          repository: owner/supplier\n          ref: ' + 'c' * 40 + '\n'
                 '      - name: own script data\n        run: |\n'
                 "          cat <<'EOF'\n          repository: owner/supplier\n"
                 '          ref: ' + 'd' * 40 + '\n          EOF\n')
        (game / '.github/workflows/pr-body.yml').write_text(owned)
        self.initial = commit(game, 'consumer owns its pr-body workflow')
        git(game, 'push', 'origin', 'HEAD:refs/heads/main')
        return owned

    def test_owned_workflow_change_beyond_its_pin_is_refused(self):
        owned = self.own_pr_body()
        path = '.github/workflows/pr-body.yml'
        with self.channel.tree(self.channel.checkout, self.initial) as root:
            (root / path).write_text(owned.replace(self.old, self.target))
            self.assertTrue(self.channel.pin_only(root, path, self.old, self.target))
            (root / path).write_text(owned.replace(self.old, self.target).replace('  issue_comment:\n', ''))
            self.assertFalse(self.channel.pin_only(root, path, self.old, self.target))
            (root / path).write_text(owned.replace(self.old, '0' * 40))
            self.assertFalse(self.channel.pin_only(root, path, self.old, self.target))
            # A different SHA may not move: the inline comment, the script data, the env.
            moved = owned.replace(self.old, self.target)
            for other in ('e' * 40, 'd' * 40, 'c' * 40):
                (root / path).write_text(moved.replace(other, self.target))
                self.assertFalse(self.channel.pin_only(root, path, self.old, self.target))
            # Every occurrence of the pin must move: the action reference too.
            setup = 'owner/supplier/.github/actions/setup@'
            (root / path).write_text(moved.replace(setup + self.target, setup + self.old))
            self.assertFalse(self.channel.pin_only(root, path, self.old, self.target))
            # A declared file without the manifest pin has nothing to move and is refused.
            self.assertFalse(self.channel.pin_only(root, path, '0' * 40, self.target))

    def test_app_workflows_are_drift_free_and_pin_delivery_preserves_owned_steps(self):
        self.channel.upstream = 'owner/supplier'
        game = self.channel.checkout
        path = game / module.MANIFEST
        manifest = json.loads(path.read_text())
        manifest['gateSets']['prGates'].append('pr-body')
        manifest['anwisaAccess'] = {'mode': 'app', 'appIdVariable': 'FIXTURE_APP_ID',
                                    'privateKeySecret': 'FIXTURE_APP_KEY',
                                    'readRepositories': ['owner/supplier', 'owner/private-kit']}
        path.write_text(json.dumps(manifest))
        self.channel.generate(game, self.supplier, self.old)
        body = '.github/workflows/pr-body.yml'
        with (game / body).open('a') as handle:
            handle.write('      - run: echo consumer-owned gate\n')
        manifest = json.loads(path.read_text())
        manifest['ownedWorkflows'] = [body]
        path.write_text(json.dumps(manifest))
        # Canonicalize the manifest after the consumer declares ownership before
        # comparing the channel's regenerated tree with committed bytes.
        module.run('pwsh', '-NoProfile', '-File', str(self.supplier / 'scripts/onboard.ps1'),
                   '-TargetRepo', 'owner/game', '-AnwisaRepo', 'owner/supplier',
                   '-TargetPath', str(game), '-Pin', self.old, '-GenerateOnly')
        initial = commit(game, 'consumer uses App access and owns its PR body workflow')
        workflows = {name: (game / name).read_bytes()
                     for name in (body, '.github/workflows/anwisa-gates.yml')}
        for name, content in workflows.items():
            self.assertIn(b"repositories: 'supplier,private-kit'", content, name)
            self.assertIn(b'steps.anwisa-read-token.outputs.token', content, name)
            self.assertNotIn(b'secrets.READ_PAT', content, name)

        self.assertEqual(self.channel.generate(game, self.supplier, self.old),
                         git(game, 'rev-parse', initial + '^{tree}'))
        moved = self.channel.generate(game, self.supplier, self.target)
        self.assertTrue(self.channel.pin_only(game, body, self.old, self.target))
        for name, content in workflows.items():
            self.assertEqual((game / name).read_bytes(),
                             content.replace(self.old.encode(), self.target.encode()), name)
        updated = json.loads(path.read_text())
        self.assertEqual(updated['anwisaAccess'], manifest['anwisaAccess'])
        self.assertEqual(updated['ownedWorkflows'], [body])
        accepted = commit(game, 'consumer updates App workflow pins')
        self.assertEqual(git(game, 'rev-parse', accepted + '^{tree}'), moved)
        self.assertEqual(self.channel.generate(game, self.supplier, self.target), moved)
        with self.channel.tree(self.supplier, self.old) as legacy:
            with self.assertRaisesRegex(RuntimeError, 'target pin cannot render anwisaAccess app'):
                self.channel.generate(game, legacy, self.old)
        self.assertEqual(git(game, 'write-tree'), moved)

    def test_migration_idempotent_and_rollback_uses_old_generator(self):
        self.channel.upstream = 'owner/supplier'
        with self.channel.tree(self.channel.checkout, self.initial) as root:
            first = self.channel.generate(root, self.supplier, self.target)
            self.assertEqual(first, self.channel.generate(root, self.supplier, self.target))
            git(root, 'config', 'user.name', 'fixture')
            git(root, 'config', 'user.email', 'fixture@example.invalid')
            commit(root, 'accept pin migration before rollback')
            with self.channel.tree(self.supplier, self.old) as old:
                self.assertNotIn('[switch]$GenerateOnly', (old / 'scripts/onboard.ps1').read_text())
                self.channel.generate(root, old, self.old)
                self.assertEqual(json.loads((root / module.MANIFEST).read_text())['pin'], self.old)
                self.assertIn(self.old, (root / '.github/workflows/anwisa-gates.yml').read_text())

    def test_game_main_red_through_generated_workflow(self):
        fixtures = REPO / 'scripts/tests/fixtures/game-main-red'
        # Exercise pre-migration shapes and the same shapes after the supplier's v1
        # migration. No deployed workflow snapshot is used as an oracle.
        for profile in ('golden', 'readability', 'golden-migrated', 'readability-migrated'):
            with self.subTest(profile=profile), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp) / 'game'
                module.run('git', 'clone', '--quiet', str(self.remote), str(root))
                git(root, 'config', 'user.name', 'fixture')
                git(root, 'config', 'user.email', 'fixture@example.invalid')
                workflow_path = root / '.github/workflows/verify-main.yml'
                workflow_path.write_text((fixtures / (profile.removesuffix('-migrated') + '.yml')).read_text())
                tests = root / 'scripts/tests'
                tests.mkdir(parents=True)
                # The real game runner boundary consumes this exact environment contract. The
                # games' own runners still read the pre-3.1 names, which only the transition
                # library names (#3687), so the retry must set both.
                # The deployed first rendering sets only the pre-3.1 names the games still read.
                names = "(Get-AnwisaLegacyEnvName -Name 'ANWISA_VERIFY_ONLY_FILES')"
                if not profile.endswith('-migrated'):
                    names = "'ANWISA_VERIFY_ONLY_FILES', " + names
                (tests / 'run-tests.ps1').write_text('''
. (Join-Path $PSScriptRoot '../../.anwisa/checkout/scripts/lib/legacy-env.ps1')
foreach ($name in @(''' + names + ''')) {
    if ([Environment]::GetEnvironmentVariable($name) -ne ($env:FAILED_FILES -split ',' -join "`n")) { exit 92 }
}
if ([Environment]::GetEnvironmentVariable((Get-AnwisaLegacyEnvName -Name 'ANWISA_TESTS_MAX_PARALLEL')) -ne '2') { exit 93 }
Add-Content $env:RETRY_RECEIPT ([Environment]::GetEnvironmentVariable((Get-AnwisaLegacyEnvName -Name 'ANWISA_VERIFY_ONLY_FILES')))
exit ([int]$env:RETRY_EXIT)
''')
                progress = '' if profile.startswith('golden') else '''
foreach ($file in $env:FAILED_FILES -split ',') { Write-Host "[verify-progress] finish $file exit=1 seconds=2 timedOut=False" }'''
                (root / 'scripts/verify.ps1').write_text('''
if ($env:VERIFY_EXIT -eq '0') { exit 0 }
if ($env:VERIFY_GATE) { Write-Host 'CHECKS FAILED:'; Write-Host "  - $env:VERIFY_GATE"; exit 1 }''' + progress + '''
Write-Host 'PRODUCT TOOL TESTS FAILED:'
foreach ($file in $env:FAILED_FILES -split ',') { Write-Host "  - $file" }
exit 1
''')
                action = root / '.github/actions/runner-toolchain/action.yml'
                action.parent.mkdir(parents=True)
                action.write_text('name: toolchain\nruns:\n  using: composite\n  steps: []\n')
                if profile.endswith('-migrated'):
                    module.run('pwsh', '-NoProfile', '-File', str(REPO / 'scripts/migrations/3613-game-main-red.ps1'),
                               '-TargetPath', str(root))
                commit(root, 'synthetic verify-main and runner boundary')
                remote = Path(tmp) / 'game.git'
                module.run('git', 'clone', '--bare', str(root), str(remote))
                git(root, 'remote', 'set-url', 'origin', str(remote))
                (Path(tmp) / 'state').mkdir()
                channel = module.Channel('owner/game', root, self.supplier, Path(tmp) / 'state')
                channel.upstream = 'owner/supplier'
                channel.generate(root, self.supplier, self.target)
                generated = root
                workflow = (generated / '.github/workflows/verify-main.yml').read_text()
                self.assertIn('issues: write', workflow)
                self.assertIn('-QueueLabel anwisa:sortie', workflow)
                self.assertEqual(workflow.count('# anwisa game main-red v1'), 1)
                self.assertEqual(workflow.count('# anwisa game flaky-test v1'), 1)
                self.assertLess(workflow.index('name: file flaky game tests'),
                                workflow.index('name: game main verdict after retry'))
                environment = (generated / '.github/workflows/anwisa-gates.yml').read_text().split('  environment-contract:', 1)[1].split('  linked-issue:', 1)[0]
                self.assertIn('timeout-minutes: 10', environment)
                self.assertIn('uses: ./.github/actions/runner-toolchain', environment)
                self.assertIn('git 2.55.0+ required', environment)
                # Game commands and pre-existing job limits survive the migration.
                self.assertIn('timeout-minutes: ' + ('30' if profile.startswith('golden') else '45'), workflow)
                if profile.startswith('golden'):
                    self.assertIn('-Tier all -Full -SkipKitLock', workflow)
                    self.assertIn('uses: ./.github/actions/rokit-tools', workflow)
                else:
                    self.assertIn('run: rokit install --no-trust-check', workflow)
                self.exercise_game_workflow(generated, workflow, Path(tmp))

    def exercise_game_workflow(self, root, workflow, tmp):
        # Execute generated shell/PowerShell verbatim; substitute only GitHub expressions,
        # checkout and the external gh process. No duplicate filer/retry implementation.
        binary = tmp / 'bin'
        binary.mkdir()
        gh = binary / 'gh'
        gh.write_text('''#!/usr/bin/env python3
import json, os, pathlib, sys
p=pathlib.Path(os.environ['GH_RECEIPT']); d=json.loads(p.read_text()); a=sys.argv[1:]
if a[0]=='api' and a[1]=='repos/owner/game/labels?per_page=100': print('\\n'.join(d.get('labels', ['anwisa:sortie'])))
elif a[:2]==['api','repos/owner/game/labels/found-by%3Aaudit']: print(json.dumps({'name':'found-by:audit'}))
elif a[0]=='api' and '/contents/scripts/gates.json' in a[1]: sys.exit(1)
elif a[0]=='api': print(os.environ['MAIN_SHA'])
elif a[:2]==['issue','list']: print(json.dumps(d['issues']))
elif a[:2]==['issue','view']: print(json.dumps(d['issues'][0]))
elif a[:2]==['issue','create'] and os.environ.get('GH_FAIL'): sys.exit('gh: HTTP 502')
elif a[:2]==['issue','create']:
    labels=[{'name':a[i+1]} for i,x in enumerate(a) if x=='--label']
    n=77+len(d['issues'])
    d['issues'].append({'number':n,'title':a[a.index('--title')+1], 'labels':labels, 'repo':a[a.index('--repo')+1],
        'body':pathlib.Path(a[a.index('--body-file')+1]).read_text(), 'url':'https://example.invalid/issues/%d' % n})
    print(d['issues'][-1]['url'])
elif a[:2]==['issue','comment']: d['comments'].append({'number':a[2], 'body':a[a.index('--body')+1]})
elif a[:2]==['issue','edit']: pass
else: raise SystemExit('unexpected gh '+str(a))
p.write_text(json.dumps(d))
''')
        gh.chmod(0o755)
        receipt = tmp / 'github.json'
        receipt.write_text('{"issues":[],"comments":[]}')
        output = tmp / 'outputs'
        retry = tmp / 'retry.txt'
        env = dict(os.environ, PATH=str(binary) + os.pathsep + os.environ['PATH'],
                   RUNNER_TEMP=str(tmp), GH_RECEIPT=str(receipt), MAIN_SHA='a' * 40,
                   GITHUB_OUTPUT=str(output), RETRY_RECEIPT=str(retry), RETRY_EXIT='1',
                   FAILED_FILES='game-check.tests.ps1')
        supplier = root / '.anwisa/checkout'
        supplier.symlink_to(REPO, target_is_directory=True)
        steps = re.split(r'(?m)^      - ', workflow)[1:]
        warnings = []
        selected = ('verify main', 'verify game and toolchain', 'read supplier pin',
                    'checkout main-red supplier at pin', 'plan same-SHA retry',
                    'retry failed game tests on the same SHA', 'file red main in Sortie',
                    'file flaky game tests', 'game main verdict after retry')
        def run(guard='true'):
            context = {'steps.guard.outputs.run': guard, 'github.repository': 'owner/game',
                       'github.sha': 'a' * 40, 'github.server_url': 'https://example.invalid',
                       'github.run_id': '123', 'github.token': 'fixture',
                       'steps.main-red-retry.outcome': 'skipped', 'steps.main-red-plan.outputs.files': ''}
            def expand(text):
                return re.sub(r'\$\{\{\s*(.*?)\s*\}\}', lambda m: context.get(m[1], ''), text)
            verdict = None
            for step in steps:
                name = step.splitlines()[0].removeprefix('name: ')
                if name not in selected:
                    continue
                condition = re.search(r'(?m)^        if: (.*)$', step)
                if condition:
                    expr = condition[1].removeprefix('${{').removesuffix('}}').strip()
                    expr = expr.replace('!cancelled()', 'True').replace('always()', 'True')
                    expr = re.sub(r'steps\.[\w-]+\.(?:outcome|outputs\.\w+)', lambda m: repr(context.get(m[0], '')), expr)
                    expr = expr.replace('&&', ' and ').replace('||', ' or ')
                    if not eval(expr, {'__builtins__': {}}, {'true': True}):
                        continue
                identity = re.search(r'(?m)^        id: (.*)$', step)
                if name == 'checkout main-red supplier at pin':
                    self.assertIn('ref: ${{ steps.main-red-pin.outputs.sha }}', step)
                    self.assertEqual(context['steps.main-red-pin.outputs.sha'], self.target)
                    continue
                local = dict(env)
                for key, value in re.findall(r'(?m)^          ([A-Z_]+): (.*)$', step):
                    local[key] = expand(value).strip("'\"")
                command = step.split('        run: ', 1)[1].rstrip()
                if command.startswith(('|\n', '>-\n')):
                    mode, body = command.split('\n', 1)
                    command = '\n'.join(line[10:] for line in body.splitlines())
                    if mode == '>-':
                        command = command.replace('\n', ' ')
                command = expand(command)
                shell = ['pwsh', '-NoProfile', '-Command'] if '        shell: pwsh\n' in step else ['bash', '-eo', 'pipefail', '-c']
                output.write_text('')
                # A step can start pwsh twice (the retry step runs run-tests.ps1 from pwsh). On a
                # loaded runner that took over 30 s (run 41056579133: this file in 1975 s), so the
                # bound only catches a hang.
                result = subprocess.run(shell + [command], cwd=root, env=local,
                                        capture_output=True, text=True, timeout=120)
                if identity:
                    context['steps.' + identity[1] + '.outcome'] = 'success' if result.returncode == 0 else 'failure'
                    for line in output.read_text().splitlines():
                        key, value = line.split('=', 1)
                        context['steps.' + identity[1] + '.outputs.' + key] = value
                if name == 'file flaky game tests':
                    warnings.append(result.stdout)
                if name == 'game main verdict after retry':
                    self.assertIn(result.returncode, (0, 1), result.stdout + result.stderr + command)
                    verdict = result.returncode
                elif name not in ('verify main', 'verify game and toolchain', 'retry failed game tests on the same SHA'):
                    self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            return verdict
        self.assertNotEqual(run(), 0)
        first = json.loads(receipt.read_text())
        self.assertEqual(len(first['issues']), 1)
        issue = first['issues'][0]
        self.assertLessEqual({'main-red', 'type:defect', 'wave:0', 'anwisa:sortie'},
                             {label['name'] for label in issue['labels']})
        self.assertIn('anwisa-intake-fingerprint: test:game-check.tests.ps1', issue['body'])
        self.assertNotEqual(run(), 0)
        repeat = json.loads(receipt.read_text())
        self.assertEqual(len(repeat['issues']), 1)
        self.assertEqual(len(repeat['comments']), 1)
        self.assertEqual(retry.read_text().splitlines(), ['game-check.tests.ps1'] * 2)
        env['RETRY_EXIT'] = '0'
        self.assertEqual(run(), 0, 'a green same-SHA retry clears the transient red')
        green = json.loads(receipt.read_text())
        # Not silent (#3896): the red-main task is untouched, the file becomes a flaky task.
        self.assertEqual((green['issues'][:1], green['comments']), (repeat['issues'], repeat['comments']))
        self.assertEqual([i['title'] for i in green['issues'][1:]], [FLAKY + 'game-check.tests.ps1'])
        env['RETRY_EXIT'] = '1'
        env['VERIFY_EXIT'] = '0'
        self.assertEqual(run(), 0)
        self.assertEqual(json.loads(receipt.read_text()), green, 'a green first verify files nothing')
        del env['VERIFY_EXIT']
        env['MAIN_SHA'] = 'b' * 40
        self.assertNotEqual(run(), 0)
        self.assertEqual(json.loads(receipt.read_text()), green, 'a stale main run must not file or comment')
        if 'id: guard' in workflow:
            self.assertIsNone(run(guard='false'))
            self.assertEqual(json.loads(receipt.read_text()), green, 'a skipped schedule must not file')
        # 3.1 rename release A: after the live rename this unchanged generated workflow
        # still passes the legacy name and files with the renamed queue label instead of failing.
        self.assertIn('-QueueLabel anwisa:sortie', workflow)
        env['MAIN_SHA'] = 'a' * 40
        receipt.write_text(json.dumps({'issues': [], 'comments': [], 'labels': ['anwisa:active', 'main-red']}))
        self.assertNotEqual(run(), 0)
        renamed = {label['name'] for label in json.loads(receipt.read_text())['issues'][0]['labels']}
        self.assertLessEqual({'main-red', 'wave:0', 'anwisa:active'}, renamed)
        self.assertNotIn('anwisa:sortie', renamed)
        # A gate failure has no retry: red main as before, no flaky task.
        receipt.write_text('{"issues":[],"comments":[]}')
        env['VERIFY_GATE'] = 'lint-check'
        self.assertNotEqual(run(), 0)
        self.assertEqual([i['title'].rsplit(': ', 1)[1] for i in json.loads(receipt.read_text())['issues']], ['lint-check'])
        del env['VERIFY_GATE']
        # Two files green only on the retry: one task each in the game, born without queue labels.
        receipt.write_text('{"issues":[],"comments":[]}')
        env['RETRY_EXIT'] = '0'
        env['FAILED_FILES'] = 'a-check.tests.ps1,b-check.tests.ps1'
        self.assertEqual(run(), 0)
        flaky = json.loads(receipt.read_text())
        self.assertEqual([i['title'] for i in flaky['issues']], [FLAKY + 'a-check.tests.ps1', FLAKY + 'b-check.tests.ps1'])
        for issue in flaky['issues']:
            self.assertEqual(issue['repo'], 'owner/game')
            self.assertEqual({label['name'] for label in issue['labels']}, {'type:defect', 'area:ci', 'found-by:audit'})
            self.assertIn('- Run: https://example.invalid/owner/game/actions/runs/123', issue['body'])
        self.assertEqual(run(), 0)
        again = json.loads(receipt.read_text())
        self.assertEqual(again['issues'], flaky['issues'])
        self.assertEqual([c['number'] for c in again['comments']], ['77', '78'])
        # A failed filing is a warning; the verdict stays green.
        receipt.write_text('{"issues":[],"comments":[]}')
        env['GH_FAIL'] = '1'
        self.assertEqual(run(), 0)
        self.assertEqual(json.loads(receipt.read_text())['issues'], [])
        self.assertIn('::warning::flaky-test task not filed', warnings[-1])

def load_tests(loader, tests, pattern):
    return unittest.TestSuite(case(name) for case in (SupplierGreen, PinChannel)
        for name in loader.getTestCaseNames(case)
        if name != 'test_game_main_red_through_generated_workflow')

if __name__ == '__main__':
    unittest.main()
