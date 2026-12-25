"""On-demand delivery with real git, channel rendering, gh boundary and installed drain."""
import contextlib
import importlib.machinery
import importlib.util
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import time
import unittest
from unittest.mock import patch

REPO = Path(sys.argv.pop(1)).resolve()
TEMPLATE = REPO / 'scripts/anwisa/mac'
LEGACY_SUPPLIER = 'usov-andrey/anwisa'
ALTERNATE_SUPPLIER = 'fixture/new-supplier'
# Made-up accounts; the template has no built-in owner or reviewer.
OWNER_ARGS = ['--trusted-author', 'owner-login', '--trusted-author', 'reviewer-login', '--reviewer-login', 'reviewer-login']


def load(name, path, fixture=False):
    loader = importlib.machinery.SourceFileLoader(name, str(path))
    module = importlib.util.module_from_spec(importlib.util.spec_from_loader(name, loader))
    with patch.object(sys, 'argv', [str(path), str(REPO)] if fixture else sys.argv):
        loader.exec_module(module)
    return module


update = load('anwisa_update', TEMPLATE / 'anwisa-update')
pins = load('pin_fixture', Path(__file__).with_name('test_pin_channel.py'), True)
installs = load('install_fixture', Path(__file__).with_name('test_install_update.py'), True)

GH = '''#!/usr/bin/env python3
import json, os, subprocess, sys
from pathlib import Path
args = sys.argv[1:]
path = Path(os.environ['UPDATE_API'])
data = json.loads(path.read_text())
def value(flag):
    return args[args.index(flag) + 1]
if args[0] == 'api':
    endpoint = args[-1]
    if endpoint == 'user':
        print(json.dumps({'login': 'installation'}))
    elif endpoint in ['repos/' + repo for repo in data['remotes']]:
        print(json.dumps({'allow_auto_merge': data.get('auto_merge', {}).get(endpoint[6:], True)}))
    elif '/statuses?' in endpoint:
        assert endpoint.startswith('repos/' + data.get('supplier', 'usov-andrey/anwisa') + '/commits/')
        sha = endpoint.split('/commits/')[1].split('/')[0]
        print(json.dumps([[{'id': 1, 'context': 'verify-main-hourly',
                            'state': 'success' if sha in data['green'] else 'failure'}]]))
    elif '/check-runs?' in endpoint:
        assert endpoint.startswith('repos/' + data.get('supplier', 'usov-andrey/anwisa') + '/commits/')
        sha = endpoint.split('/commits/')[1].split('/')[0]
        print(json.dumps([{'check_runs': [{'id': 1, 'name': 'verify-main', 'app': {'id': 15368},
                          'head_sha': sha, 'status': 'completed',
                          'conclusion': 'success' if sha in data['green'] else 'failure'}]}]))
    else:
        sys.exit(2)
elif args[:2] == ['pr', 'list']:
    print(json.dumps([pr for pr in data['prs'] if pr['repo'] == value('--repo') and pr['state'] == 'OPEN']))
elif args[:2] == ['pr', 'create']:
    repo, branch = value('--repo'), value('--head')
    sha = subprocess.check_output(['git', '--git-dir', data['remotes'][repo], 'rev-parse', branch], text=True).strip()
    pr = dict(repo=repo, number=len(data['prs']) + 1, headRefName=branch, headRefOid=sha,
              author={'login': 'installation'}, baseRefName='main', isCrossRepository=False,
              url='https://github.com/' + repo + '/pull/' + str(len(data['prs']) + 1),
              state='OPEN', reviewDecision='REVIEW_REQUIRED', mergeStateStatus='BLOCKED', autoMergeRequest=None)
    data['prs'].append(pr)
    data['creates'] += 1
    print(pr['url'])
elif args[:2] == ['pr', 'view']:
    print(json.dumps(next(pr for pr in data['prs'] if str(pr['number']) == args[2] or pr['url'] == args[2])))
elif args[:2] == ['pr', 'merge']:
    assert '--auto' in args and '--squash' in args and '--match-head-commit' in args
    pr = next(pr for pr in data['prs'] if str(pr['number']) == args[2])
    assert pr['headRefOid'] == value('--match-head-commit')
    pr['autoMergeRequest'] = {'mergeMethod': 'SQUASH'}
    data['autos'] += 1
elif args[:2] == ['pr', 'close']:
    pr = next(pr for pr in data['prs'] if str(pr['number']) == args[2])
    pr['state'] = 'CLOSED'
    if '--delete-branch' in args:
        subprocess.run(['git', '--git-dir', data['remotes'][pr['repo']],
                        'update-ref', '-d', 'refs/heads/' + pr['headRefName']], check=True)
else:
    sys.exit(2)
path.write_text(json.dumps(data))
'''


class Delivery(pins.PinChannel):
    def setUp(self):
        super().setUp()
        self.home = self.channel.state.parent / 'home'
        self.home.mkdir()
        self.games = ('consumer-a', 'consumer-b')
        self.installs = ('supplier-install', *self.games)
        supplier = self.home / 'supplier-install/anwisa'
        supplier.parent.mkdir()
        pins.module.run('git', 'clone', '--quiet', str(self.supplier), str(supplier))
        pins.git(supplier, 'config', 'user.name', 'fixture')
        pins.git(supplier, 'config', 'user.email', 'fixture@example.invalid')
        (supplier / 'red.txt').write_text('red main tip')
        self.red = pins.commit(supplier, 'red main tip')
        pins.git(supplier, 'checkout', '-b', 'feature/off-main')
        (supplier / 'side.txt').write_text('green but off main')
        self.off_main = pins.commit(supplier, 'off main')
        pins.git(supplier, 'checkout', 'main')
        remote = self.home / 'supplier.git'
        pins.module.run('git', 'clone', '--bare', str(supplier), str(remote))
        mappings = [('https://github.com/usov-andrey/anwisa.git', remote)]
        remotes = {}
        for name in self.games:
            repo = 'example-' + name
            root = self.home / name / 'repo'
            pins.module.run('git', 'clone', '--quiet', str(self.channel.checkout), str(root))
            manifest = json.loads((root / pins.module.MANIFEST).read_text())
            manifest.update(anwisaRepo=LEGACY_SUPPLIER, targetRepo='owner/' + repo)
            manifest['ciHosts']['runners'][0]['repo'] = 'owner/' + repo
            (root / pins.module.MANIFEST).write_text(json.dumps(manifest))
            pins.git(root, 'config', 'user.name', 'fixture')
            pins.git(root, 'config', 'user.email', 'fixture@example.invalid')
            pins.commit(root, 'consumer identity')
            bare = self.home / (repo + '.git')
            pins.module.run('git', 'clone', '--bare', str(root), str(bare))
            remotes['owner/' + repo] = str(bare)
            mappings.append(('https://github.com/owner/' + repo + '.git', bare))
        for name in self.installs:
            repo = LEGACY_SUPPLIER if name == 'supplier-install' else 'owner/example-' + name
            receipt = {'anwisa_pin': self.old, 'repo': repo}
            if name == self.games[1]:
                receipt['games'] = True  # An installed receipt from before the cutover.
            (self.home / name / 'render-inputs.json').write_text(json.dumps(receipt))
        tools = self.home / 'tools'
        tools.mkdir()
        gh = tools / 'gh'
        gh.write_text(GH)
        gh.chmod(0o755)
        self.api = self.home / 'api.json'
        self.api.write_text(json.dumps(dict(green=[self.target, self.old, self.off_main], prs=[], remotes=remotes, creates=0, autos=0)))
        env = dict(PATH=str(tools) + os.pathsep + os.environ['PATH'], UPDATE_API=str(self.api),
                   GIT_CONFIG_COUNT=str(len(mappings)), GIT_ALLOW_PROTOCOL='file', HOME=str(self.home))
        for i, (url, local) in enumerate(mappings):
            env['GIT_CONFIG_KEY_' + str(i)] = 'url.' + str(local) + '.insteadOf'
            env['GIT_CONFIG_VALUE_' + str(i)] = url
        self.environ = patch.dict(os.environ, env)
        self.environ.start()
        self.addCleanup(self.environ.stop)

    def execute(self, version='latest', dry=False):
        def completed(directory, target, updater, supplier=None):
            self.assertEqual(updater.read_bytes(), (TEMPLATE / 'install-update.py').read_bytes())
            self.assertTrue(updater.with_name('sign-sortie.py').is_file())
            return directory.name + ': installed ' + target, True
        with contextlib.redirect_stdout(io.StringIO()) as output, patch.object(update, 'release') as released, patch.object(update, 'install',
                side_effect=completed) as install:
            code = update.execute([self.home / name for name in self.installs],
                                  self.home / 'supplier-install/anwisa', version, dry)
        if code == 0 and not dry:
            requests = [pr for pr in json.loads(self.api.read_text())['prs'] if pr['state'] == 'OPEN']
            self.assertEqual(released.call_count, len(requests))
            self.assertCountEqual([call.args[1:4] for call in released.call_args_list],
                                  [(pr['repo'], pr['number'], pr['headRefOid']) for pr in requests])
        return code, output.getvalue(), install

    def test_only_explicit_receipts_select_targets_and_duplicates_update_once(self):
        # A supplier install needs no consumer PR, even if consumers exist nearby.
        directory = self.home / 'operator-selected'
        directory.mkdir()
        (directory / 'render-inputs.json').write_text(json.dumps(
            {'anwisa_pin': self.old, 'repo': 'owner/example'}))
        with contextlib.redirect_stdout(io.StringIO()) as output, patch.object(update, 'install',
                return_value=('operator-selected: installed', True)) as installed:
            code = update.execute([directory, directory], self.home / 'supplier-install/anwisa',
                                  self.target, False)
        self.assertEqual(code, 0, output.getvalue())
        self.assertEqual(installed.call_count, 1)
        self.assertEqual(installed.call_args.args[:2], (directory.resolve(), self.target))
        self.assertEqual(json.loads(self.api.read_text())['creates'], 0)

    def test_latest_skips_red_main_and_reuses_exact_pin_pr(self):
        code, output, installed = self.execute()
        self.assertEqual(code, 0, output)
        self.assertEqual(len(output.splitlines()), 5)
        self.assertEqual(installed.call_count, 3)
        self.assertTrue(all(call.args[1] == self.target for call in installed.call_args_list))
        first = json.loads(self.api.read_text())
        self.assertEqual(first['creates'], 2)
        self.assertEqual(first['autos'], 2)
        for pr in first['prs']:
            self.assertEqual(pr['author']['login'], 'installation')
            self.assertIn(self.target, pr['headRefName'])
            self.assertIn('waiting for existing review', output)
            remote = Path(first['remotes'][pr['repo']])
            changed = set(pins.git(remote, 'diff', '--name-only', 'main', pr['headRefOid']).splitlines())
            with self.channel.tree(self.supplier, self.target) as source:
                self.assertTrue(changed <= self.channel.generated_paths(source))
            self.assertNotIn('game.txt', changed)
        code, output, _ = self.execute(self.target)
        self.assertEqual(code, 0, output)
        self.assertEqual(json.loads(self.api.read_text())['creates'], 2)
        self.assertEqual(json.loads(self.api.read_text())['autos'], 4)

    def test_refuses_non_main_and_red_sha_without_pr_or_install(self):
        for version in ('f' * 40, self.red, self.off_main):
            with self.subTest(version=version), self.assertRaises(RuntimeError):
                self.execute(version)
        data = json.loads(self.api.read_text())
        self.assertEqual(data['creates'], 0)

    def test_new_request_supersedes_and_tampered_pr_is_held(self):
        self.assertEqual(self.execute()[0], 0)
        # Explicit rollback is also a replacement request; use the target itself as a
        # different green commit to avoid the legacy pre-channel fixture's old renderer.
        source = self.home / 'supplier-install/anwisa'
        (source / 'green.txt').write_text('next green main')
        newer = pins.commit(source, 'green main')
        pins.git(source, 'push', str(self.home / 'supplier.git'), 'HEAD:main')
        data = json.loads(self.api.read_text())
        data['green'].append(newer)
        self.api.write_text(json.dumps(data))
        self.assertEqual(self.execute(newer)[0], 0)
        data = json.loads(self.api.read_text())
        self.assertEqual(data['creates'], 4)
        self.assertEqual([pr['state'] for pr in data['prs']], ['CLOSED', 'CLOSED', 'OPEN', 'OPEN'])
        pr = data['prs'][2]
        remote = Path(data['remotes'][pr['repo']])
        with self.channel.tree(remote, pr['headRefOid']) as game:
            pins.git(game, 'config', 'user.name', 'fixture')
            pins.git(game, 'config', 'user.email', 'fixture@example.invalid')
            (game / 'game.txt').write_text('tampered')
            pr['headRefOid'] = pins.commit(game, 'tamper')
            pins.git(game, 'push', '--force', str(remote), 'HEAD:refs/heads/' + pr['headRefName'])
        self.api.write_text(json.dumps(data))
        code, _, installed = self.execute(newer)
        self.assertEqual(code, 1)
        installed.assert_not_called()
        self.assertEqual(json.loads(self.api.read_text())['autos'], data['autos'] + 1)

    def test_generator_cannot_change_game_files(self):
        source = self.home / 'supplier-install/anwisa'
        onboard = source / 'scripts/onboard.ps1'
        onboard.write_text(onboard.read_text().replace("if ($MyInvocation.InvocationName -ne '.') {",
                          "Set-Content -LiteralPath (Join-Path $TargetPath 'game.txt') -Value 'Generated by anwisa''s scripts/onboard.ps1'\n"
                          "if ($MyInvocation.InvocationName -ne '.') {"))
        target = pins.commit(source, 'bad generator')
        pins.git(source, 'push', str(self.home / 'supplier.git'), 'HEAD:main')
        data = json.loads(self.api.read_text())
        data['green'].append(target)
        self.api.write_text(json.dumps(data))
        code, _, installed = self.execute(target)
        self.assertEqual(code, 1)
        installed.assert_not_called()
        self.assertEqual(json.loads(self.api.read_text())['creates'], 0)

    def test_rollback_recreates_old_branch_on_current_game_main(self):
        code, output, _ = self.execute()
        self.assertEqual(code, 0, output)
        original = json.loads(self.api.read_text())['prs']
        source = self.home / 'supplier-install/anwisa'
        (source / 'green.txt').write_text('next green main')
        newer = pins.commit(source, 'green main')
        pins.git(source, 'push', str(self.home / 'supplier.git'), 'HEAD:main')
        data = json.loads(self.api.read_text())
        data['green'].append(newer)
        self.api.write_text(json.dumps(data))
        code, output, _ = self.execute(newer)
        self.assertEqual(code, 0, output)
        data = json.loads(self.api.read_text())
        for pr in original:
            remote = Path(data['remotes'][pr['repo']])
            self.assertEqual(pins.git(remote, 'ls-remote', '--heads', str(remote), pr['headRefName']), '')
            # Recreate a retained branch, as on repositories that keep merged branches
            # (or older command versions that closed PRs without deleting branches).
            pins.git(remote, 'update-ref', 'refs/heads/' + pr['headRefName'], pr['headRefOid'])
            with self.channel.tree(remote, 'main') as game:
                pins.git(game, 'config', 'user.name', 'fixture')
                pins.git(game, 'config', 'user.email', 'fixture@example.invalid')
                (game / 'game.txt').write_text('later unrelated game change')
                pins.commit(game, 'game main advances')
                pins.git(game, 'push', str(remote), 'HEAD:main')
        code, output, installed = self.execute(self.target)
        self.assertEqual(code, 0, output)
        self.assertEqual(installed.call_count, 3)
        data = json.loads(self.api.read_text())
        self.assertEqual(data['creates'], 6)
        self.assertEqual([pr['state'] for pr in data['prs']], ['CLOSED'] * 4 + ['OPEN'] * 2)
        for pr in data['prs'][-2:]:
            remote = Path(data['remotes'][pr['repo']])
            self.assertEqual(pins.git(remote, 'merge-base', 'main', pr['headRefOid']),
                             pins.git(remote, 'rev-parse', 'main'))
            self.assertEqual(pins.git(remote, 'show', pr['headRefOid'] + ':game.txt'), 'later unrelated game change')
            self.assertEqual(pins.git(remote, 'rev-parse', pr['headRefName']), pr['headRefOid'])
            changed = set(pins.git(remote, 'diff', '--name-only', 'main', pr['headRefOid']).splitlines())
            with self.channel.tree(self.supplier, self.target) as supplier:
                self.assertTrue(changed <= self.channel.generated_paths(supplier))
        code, output, _ = self.execute(self.target)
        self.assertEqual(code, 0, output)
        self.assertEqual(json.loads(self.api.read_text())['creates'], 6)

    def test_disabled_auto_merge_reports_setting_and_holds_installs(self):
        data = json.loads(self.api.read_text())
        disabled = next(iter(data['remotes']))
        data['auto_merge'] = {disabled: False}
        self.api.write_text(json.dumps(data))
        message = disabled + ': auto-merge disabled in repository settings; enable it, then rerun'
        before = self.api.read_bytes()
        code, output, installed = self.execute(dry=True)
        self.assertEqual(code, 1, output)
        self.assertIn(message, output)
        self.assertEqual(output.count('held; game PR setup failed'), 3)
        self.assertEqual(len(output.splitlines()), 5)
        self.assertEqual(self.api.read_bytes(), before)
        installed.assert_not_called()
        code, output, installed = self.execute()
        self.assertEqual(code, 1, output)
        self.assertIn(message, output)
        self.assertEqual(output.count('held; game PR setup failed'), 3)
        self.assertEqual(len(output.splitlines()), 5)
        installed.assert_not_called()
        data = json.loads(self.api.read_text())
        self.assertEqual(data['creates'], 1)
        self.assertNotEqual(data['prs'][0]['repo'], disabled)
        # Enabling the setting recovers without duplicating the other game's PR.
        data['auto_merge'][disabled] = True
        self.api.write_text(json.dumps(data))
        code, output, installed = self.execute()
        self.assertEqual(code, 0, output)
        self.assertEqual(installed.call_count, 3)
        data = json.loads(self.api.read_text())
        self.assertEqual(data['creates'], 2)
        disabled_pr = next(pr for pr in data['prs'] if pr['repo'] == disabled)
        disabled_pr['autoMergeRequest'] = None
        data['auto_merge'][disabled] = False
        self.api.write_text(json.dumps(data))
        code, output, installed = self.execute()
        self.assertEqual(code, 1, output)
        self.assertIn(message, output)
        installed.assert_not_called()
        data = json.loads(self.api.read_text())
        self.assertEqual(data['creates'], 2)
        self.assertIsNone(next(pr for pr in data['prs'] if pr['repo'] == disabled)['autoMergeRequest'])

    def test_receipt_selects_one_supplier_for_fetch_checks_and_consumer_generation(self):
        source = self.home / 'supplier-install/anwisa'
        (source / 'alternate-main.txt').write_text('only on alternate main')
        target = pins.commit(source, 'alternate supplier main')
        alternate = self.home / 'alternate.git'
        pins.module.run('git', 'clone', '--bare', str(source), str(alternate))
        # The seed clone must fetch this target from the alternate remote.
        pins.git(source, 'reset', '--hard', self.red)
        data = json.loads(self.api.read_text())
        data.update(supplier=ALTERNATE_SUPPLIER, green=[target])
        self.api.write_text(json.dumps(data))
        for name in self.installs:
            path = self.home / name / 'render-inputs.json'
            path.write_text(json.dumps(dict(json.loads(path.read_text()), anwisa_repo=ALTERNATE_SUPPLIER)))
        for remote in data['remotes'].values():
            with self.channel.tree(Path(remote), 'main') as consumer:
                manifest = consumer / pins.module.MANIFEST
                manifest.write_text(json.dumps(dict(json.loads(manifest.read_text()), anwisaRepo=ALTERNATE_SUPPLIER)))
                pins.git(consumer, 'config', 'user.name', 'fixture')
                pins.git(consumer, 'config', 'user.email', 'fixture@example.invalid')
                pins.commit(consumer, 'switch recorded supplier')
                pins.git(consumer, 'push', remote, 'HEAD:main')
        index = int(os.environ['GIT_CONFIG_COUNT'])
        with patch.dict(os.environ, {
                'GIT_CONFIG_COUNT': str(index + 1),
                f'GIT_CONFIG_KEY_{index}': f'url.{alternate}.insteadOf',
                f'GIT_CONFIG_VALUE_{index}': f'https://github.com/{ALTERNATE_SUPPLIER}.git'}):
            code, output, installed = self.execute()
        self.assertEqual(code, 0, output)
        self.assertEqual(installed.call_count, len(self.installs))
        for pr in json.loads(self.api.read_text())['prs']:
            remote = data['remotes'][pr['repo']]
            expected = f'{pr["headRefOid"]}:.github/workflows/anwisa-gates.yml'
            workflow = pins.git(remote, 'show', expected)
            self.assertIn('repository: ' + ALTERNATE_SUPPLIER, workflow)
            self.assertIn('ref: ' + target, workflow)

    def test_cli_dry_run_is_read_only_and_rendered_entry_is_executable(self):
        before = self.api.read_bytes()
        command = [sys.executable, '-B', str(TEMPLATE / 'anwisa-update'),
                   '--supplier-checkout', str(self.home / 'supplier-install/anwisa'), '--version', 'latest', '--dry-run']
        for name in self.installs:
            command += ['--directory', str(self.home / name)]
        proc = subprocess.run(command,
                              capture_output=True, text=True, timeout=120)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertEqual(len(proc.stdout.splitlines()), 5)
        self.assertIn(self.target, proc.stdout)
        self.assertEqual(self.api.read_bytes(), before)
        rendered = self.home / 'rendered'
        subprocess.run([sys.executable, '-B', str(TEMPLATE / 'render.py'), '--repo', LEGACY_SUPPLIER,
                        '--dir', str(rendered), '--name', 'anwisa', '--slots', '2',
                        '--output', str(rendered), *OWNER_ARGS], check=True, capture_output=True)
        self.assertTrue(os.access(rendered / 'anwisa-update', os.X_OK))
        help_result = subprocess.run([str(rendered / 'anwisa-update'), '--help'], capture_output=True, text=True)
        self.assertEqual(help_result.returncode, 0, help_result.stderr)
        self.assertIn('--version', help_result.stdout)
        refused = subprocess.run([str(rendered / 'anwisa-update'), '--directory', str(self.home / self.installs[0]), '--version', self.target],
                                 env=dict(os.environ, SORTIE_WORKSPACE='fixture'), capture_output=True, text=True)
        self.assertEqual(refused.returncode, 3)
        self.assertEqual(self.api.read_bytes(), before)


# Made-up consumer shapes: a library that runs no anwisa PR gate, and gates that check out no
# repository but stage the files they judge.
LIBRARY_FILES = {
    '.github/workflows/verify.yml': 'name: verify\non: pull_request\njobs:\n  verify:\n    runs-on: ubuntu-latest\n'
                                    '    steps:\n      - uses: actions/checkout@v5\n'
                                    '      - run: pwsh -NoProfile -File scripts/verify.ps1\n',
    '.github/workflows/verify-main.yml': 'name: verify-main\non:\n  push:\n    branches: [main]\njobs:\n  verify:\n'
                                         '    runs-on: ubuntu-latest\n    steps:\n      - uses: actions/checkout@v5\n'
                                         '      - run: pwsh -NoProfile -File scripts/verify.ps1\n',
    'kit/tools/readability-check.ps1': 'param([string]$Path)\n',
    'scripts/tests/run-tests.ps1': 'exit 0\n',
    'AGENTS.md': '# Library rules\n',
}
STAGED_GATES = """name: anwisa-gates
# A trusted script stages the PR files and the pinned anwisa files; no job checks out a repository.
on:
  pull_request:
    types: [opened, edited, reopened, synchronize]
permissions:
  contents: read
  statuses: write
# anwisa pin: __PIN__
jobs:
  environment-contract:
    if: ${{ !(github.event.action == 'edited' && !github.event.changes.base) }}
    runs-on: [gates]
    steps:
      - &gate
        name: staged gate
        shell: bash
        run: python3 -I trusted-gate.py "$GITHUB_JOB"
  linked-issue:
    needs: environment-contract
    runs-on: [gates]
    steps:
      - *gate
  new-tests-check:
    needs: environment-contract
    runs-on: [gates]
    steps:
      - *gate
  hosted-runner-check:
    needs: environment-contract
    if: ${{ !(github.event.action == 'edited' && !github.event.changes.base) }}
    runs-on: [gates]
    steps:
      - *gate
"""
STAGED_BODY = """name: pr-body
on:
  pull_request:
    types: [opened, edited, reopened, synchronize]
jobs:
  pr-body:
    runs-on: [gates]
    steps:
      # anwisa pin: __PIN__
      - run: python3 -I trusted-gate.py pr-body
"""


class ConsumerKinds(Delivery):
    """The supplier's own install, a library without gate sets, and checkout-free gates."""

    def add_consumer(self, name, files, manifest):
        """An install at the old pin of a new consumer repository owner/example-<name>."""
        repo = 'owner/example-' + name
        root = self.home / name / 'repo'
        pins.init(root)
        for path, text in files.items():
            (root / path).parent.mkdir(parents=True, exist_ok=True)
            (root / path).write_text(text.replace('__PIN__', self.old))
        (root / '.anwisa').mkdir(exist_ok=True)
        manifest = dict(manifest, schemaVersion=2, targetRepo=repo, anwisaRepo=LEGACY_SUPPLIER, pin=self.old,
                        projectId=name, maxPinAgeDays=14,
                        ciHosts={'runners': [{'repo': repo, 'name': 'runner', 'labels': ['self-hosted', 'gates']}]})
        (root / pins.module.MANIFEST).write_text(json.dumps(manifest, indent=1) + '\n')
        pins.commit(root, 'consumer at the old pin')
        bare = self.home / (name + '.git')
        pins.module.run('git', 'clone', '--bare', '--quiet', str(root), str(bare))
        data = json.loads(self.api.read_text())
        data['remotes'][repo] = str(bare)
        self.api.write_text(json.dumps(data))
        index = int(os.environ['GIT_CONFIG_COUNT'])
        os.environ.update({'GIT_CONFIG_COUNT': str(index + 1),
                           f'GIT_CONFIG_KEY_{index}': f'url.{bare}.insteadOf',
                           f'GIT_CONFIG_VALUE_{index}': f'https://github.com/{repo}.git'})
        (self.home / name / 'render-inputs.json').write_text(json.dumps({'anwisa_pin': self.old, 'repo': repo}))
        return repo, bare

    def green_supplier_commit(self, message, change):
        source = self.home / 'supplier-install/anwisa'
        change(source)
        sha = pins.commit(source, message)
        pins.git(source, 'push', '--quiet', str(self.home / 'supplier.git'), 'HEAD:main')
        data = json.loads(self.api.read_text())
        data['green'].append(sha)
        self.api.write_text(json.dumps(data))
        return sha

    def opened(self, repo, bare):
        prs = [pr for pr in json.loads(self.api.read_text())['prs'] if pr['repo'] == repo and pr['state'] == 'OPEN']
        self.assertEqual(len(prs), 1, prs)
        head = prs[0]['headRefOid']
        return head, set(pins.git(bare, 'diff', '--name-only', 'main', head).splitlines())

    def test_supplier_install_takes_its_install_update_and_no_pin_pr(self):
        # The supplier's own install: its checkout is the supplier, whose manifest names itself
        # as its supplier and describes its own gates.
        def own_manifest(source):
            (source / '.anwisa').mkdir(exist_ok=True)
            (source / pins.module.MANIFEST).write_text(json.dumps(
                {'schemaVersion': 2, 'targetRepo': LEGACY_SUPPLIER, 'anwisaRepo': LEGACY_SUPPLIER,
                 'pin': self.target, 'gateSets': {'prGates': ['linked-issue'], 'treeGates': ['hosted-runner-check']}}))
        target = self.green_supplier_commit('supplier manifest', own_manifest)
        pins.module.run('git', 'clone', '--quiet', str(self.home / 'supplier.git'), str(self.home / 'supplier-install/repo'))
        # The supplier repository answers like any other, so only the receipt decides.
        data = json.loads(self.api.read_text())
        data['remotes'][LEGACY_SUPPLIER] = str(self.home / 'supplier.git')
        self.api.write_text(json.dumps(data))
        self.installs = ('supplier-install', 'consumer-a')
        before = self.api.read_bytes()
        code, output, installed = self.execute(dry=True)
        self.assertEqual(code, 0, output)
        lines = output.splitlines()
        self.assertEqual(len(lines), 3, output)
        self.assertTrue(lines[0].startswith('owner/example-consumer-a: plan ' + target + ' open no-issue PR;'), output)
        self.assertEqual(lines[1:], [
            'supplier-install: plan ' + self.old + ' -> ' + target + '; wait for session drain',
            'consumer-a: plan ' + self.old + ' -> ' + target + '; wait for session drain'])
        self.assertEqual(self.api.read_bytes(), before)
        installed.assert_not_called()
        code, output, installed = self.execute()
        self.assertEqual(code, 0, output)
        self.assertEqual(sorted(call.args[:2] for call in installed.call_args_list),
                         sorted(((self.home / name).resolve(), target) for name in self.installs))
        data = json.loads(self.api.read_text())
        self.assertEqual([pr['repo'] for pr in data['prs']], ['owner/example-consumer-a'])
        self.assertIn('supplier-install: installed ' + target, output)
        # After a supplier switch the receipt keeps the old name; the manifest still names itself.
        self.assertTrue(update.supplies_itself(self.home / 'supplier-install', {'repo': LEGACY_SUPPLIER}, ALTERNATE_SUPPLIER))
        self.assertFalse(update.supplies_itself(self.home / 'consumer-a', {'repo': 'owner/example-consumer-a'}, LEGACY_SUPPLIER))
        # A fork whose checkout carries a copy of the supplier's manifest is still a consumer.
        self.assertFalse(update.supplies_itself(self.home / 'supplier-install', {'repo': 'owner/example-fork'}, ALTERNATE_SUPPLIER))

    def test_library_without_gate_sets_takes_a_pin_pr_of_manifest_and_rule(self):
        repo, bare = self.add_consumer('library', LIBRARY_FILES, {})
        with self.channel.tree(self.supplier, self.target) as supplier:
            # Each declared migration applies or names why it skips; none throws on a library.
            # Every migration gets a fresh tree, so one's changes do not count for the next.
            for entry in self.channel.migrations(supplier):
                name = Path(entry['script']).stem
                with self.subTest(migration=name), self.channel.tree(bare, 'main') as root:
                    output = pins.module.run('pwsh', '-NoProfile', '-File', str(supplier / entry['script']),
                                             '-TargetPath', str(root))
                    pins.git(root, 'add', '--all')
                    changed = pins.git(root, 'diff', '--cached', '--name-only')
                    self.assertTrue(changed or output.startswith(name + ': skipped: '), (output, changed))
                    if name in ('3594-pr-body', '3613-game-main-red'):
                        self.assertRegex(output, '^' + name + ': skipped: .*gateSets')
            # The same workflows under a manifest with gateSets are a game's that drifted: both
            # migrations still refuse them instead of skipping.
            for name in ('3594-pr-body', '3613-game-main-red'):
                with self.subTest(game_migration=name), self.channel.tree(bare, 'main') as root:
                    path = root / pins.module.MANIFEST
                    manifest = json.loads(path.read_text())
                    manifest['gateSets'] = {'prGates': ['linked-issue'], 'treeGates': ['hosted-runner-check']}
                    path.write_text(json.dumps(manifest, indent=1) + '\n')
                    with self.assertRaises(RuntimeError):
                        pins.module.run('pwsh', '-NoProfile', '-File', str(supplier / 'scripts/migrations' / (name + '.ps1')),
                                        '-TargetPath', str(root))
        self.installs = ('library',)
        code, output, installed = self.execute(dry=True)
        self.assertEqual(code, 0, output)
        self.assertEqual(output.splitlines()[0], repo + ': plan ' + self.target + ' open no-issue PR; auto-merge squash; pin files=2')
        installed.assert_not_called()
        code, output, installed = self.execute()
        self.assertEqual(code, 0, output)
        head, changed = self.opened(repo, bare)
        self.assertEqual(changed, {pins.module.MANIFEST, 'AGENTS.md'})
        # Only the pin value moves; the library keeps its own manifest formatting.
        before = pins.git(bare, 'show', 'main:' + pins.module.MANIFEST)
        self.assertEqual(pins.git(bare, 'show', head + ':' + pins.module.MANIFEST), before.replace(self.old, self.target))
        self.assertNotIn('gateSets', json.loads(before))
        self.assertIn('anwisa:language', pins.git(bare, 'show', head + ':AGENTS.md'))
        self.assertEqual(installed.call_count, 1)

    def test_checkout_free_gates_take_a_pin_pr_that_moves_only_their_pin(self):
        # The target pin checks the owned gate with its bundled YAML reader, and the PR body
        # with the pr-body gate's files, the ones a checkout-free consumer downloads for it.
        listed = json.loads((REPO / 'scripts/onboard/checkout-free-files.json').read_text())['gates']['pr-body']

        def pinned_files(source):
            shutil.copytree(REPO / 'scripts/lib/workflow_yaml', source / 'scripts/lib/workflow_yaml',
                            ignore=shutil.ignore_patterns('__pycache__'))
            for name in listed:
                (source / 'scripts' / name).parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(REPO / 'scripts' / name, source / 'scripts' / name)
        target = self.green_supplier_commit('bundled workflow reader and PR body gate', pinned_files)
        gates, body = '.github/workflows/anwisa-gates.yml', '.github/workflows/pr-body.yml'
        repo, bare = self.add_consumer('staged', {gates: STAGED_GATES, body: STAGED_BODY, 'AGENTS.md': '# Rules\n'}, {
            'secretName': 'READ_PAT', 'ownedWorkflows': [body, gates],
            'gateSets': {'prGates': ['linked-issue', 'pr-body', 'new-tests-check'], 'treeGates': ['hosted-runner-check'],
                         'prBody': {'roadmap': False, 'verifyLine': False, 'goldenRun': {'full': [], 'room': []},
                                    'liveCheck': {'enabled': False, 'evidenceLine': 'Live-Check:', 'carryOver': []}}}})
        self.installs = ('staged',)
        code, output, installed = self.execute(dry=True)
        self.assertEqual(code, 0, output)
        self.assertEqual(output.splitlines()[0], repo + ': plan ' + target + ' open no-issue PR; auto-merge squash; pin files=5')
        installed.assert_not_called()
        code, output, installed = self.execute()
        self.assertEqual(code, 0, output)
        head, changed = self.opened(repo, bare)
        self.assertEqual(changed, {pins.module.MANIFEST, gates, body, 'AGENTS.md', '.anwisa/baselines/comment-language.json'})
        self.assertEqual(pins.git(bare, 'show', head + ':' + gates), STAGED_GATES.replace('__PIN__', target).rstrip('\n'))
        self.assertEqual(pins.git(bare, 'show', head + ':' + body), STAGED_BODY.replace('__PIN__', target).rstrip('\n'))
        self.assertEqual(json.loads(pins.git(bare, 'show', head + ':' + pins.module.MANIFEST))['pin'], target)
        self.assertEqual(installed.call_count, 1)


class Drain(installs.InstallUpdate):
    def test_version_wait_finishes_session_naturally_and_allows_rollback(self):
        target = self.target('notes.txt', 'clone-only target\n')
        agent = self.agent()
        self.session('42', agent)
        # Reach the actual coordinator adapter, including its subprocess arguments,
        # rather than duplicating the install-update invocation in this test.
        adapter = ('import json, pathlib, runpy, sys; '
                   'entry = runpy.run_path(sys.argv[1]); '
                   'print(json.dumps(entry["install"](pathlib.Path(sys.argv[2]), sys.argv[3])))')
        command = [sys.executable, '-B', '-c', adapter, str(TEMPLATE / 'anwisa-update'), str(self.install), target]
        worker = subprocess.Popen(command, env=self.env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        try:
            deadline = time.monotonic() + 60
            marker = self.install / '.watchdog/install-update/draining'
            while not marker.exists() and worker.poll() is None and time.monotonic() < deadline:
                time.sleep(0.1)
            self.assertTrue(marker.exists())
            self.assertIsNone(worker.poll())
            self.assertTrue(self.alive(agent))
            self.assertEqual(self.head(), self.pin)
            self.assertEqual(self.admit('43'), 75)
            self.end(agent)
            out, err = worker.communicate(timeout=60)
            self.assertEqual(worker.returncode, 0, out + err)
            self.assertTrue(json.loads(out)[1], out + err)
            self.assertEqual(self.head(), target)
            self.assertFalse((self.install / 'agent-stopped').exists())
            self.assertFalse(marker.exists())
            # Move back to the original green main SHA, through the same CLI/drain.
            self.green.write_text(self.pin + '\n')
            command[-1] = self.pin
            result = subprocess.run(command, env=self.env, capture_output=True, text=True, timeout=60)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertTrue(json.loads(result.stdout)[1], result.stdout + result.stderr)
            self.assertEqual(self.head(), self.pin)
        finally:
            if worker.poll() is None:
                worker.terminate()
                worker.communicate(timeout=10)


class PreviousReceipt(installs.InstallUpdateFixture):
    """The installed release is this tree's template, committed in the fixture's own supplier.

    A fresh render names no supplier in its receipt; only a supplier switch records one.
    """

    def test_previous_pin_receipt_upgrades_then_switches_supplier_through_cli(self):
        clone = self.install / 'anwisa'
        self.assertNotIn('anwisa_repo', self.receipt())
        self.assert_candidate_installs()
        self.assertNotIn('anwisa_repo', self.receipt())
        gh = self.base / 'tools/gh'
        gh.write_text(gh.read_text().replace("'owner/anwisa' and sha in green",
                                            "os.environ['FIXTURE_SUPPLIER'] and sha in green"))
        legacy_url = f'https://github.com/{LEGACY_SUPPLIER}.git'
        self.git(clone, 'remote', 'set-url', 'origin', legacy_url)
        self.git(clone, 'config', f'url.{self.source}.insteadOf', legacy_url)
        command = [str(self.install / 'anwisa-update'), '--directory', str(self.install), '--version', 'latest']
        env = dict(self.env, FIXTURE_SUPPLIER=LEGACY_SUPPLIER, GIT_ALLOW_PROTOCOL='file',
                   GIT_CONFIG_COUNT='1', GIT_CONFIG_KEY_0=f'url.{self.source}.insteadOf',
                   GIT_CONFIG_VALUE_0=legacy_url)
        target = self.target('legacy.txt', 'next main commit')
        result = subprocess.run(command, env=env, capture_output=True, text=True, timeout=60)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.head(), target)
        self.assertNotIn('anwisa_repo', self.receipt())

        # Subsequent requests can switch even while the install clone still names the old origin.
        alternate = self.base / 'alternate.git'
        self.git(self.source, 'clone', '--bare', str(self.source), str(alternate))
        switched = self.target('scripts/sortie/mac/check-extra.sh', '# alternate main only\n')
        self.git(self.source, 'push', str(alternate), 'HEAD:main')
        self.git(self.source, 'reset', '--hard', target)
        alternate_url = f'https://github.com/{ALTERNATE_SUPPLIER}.git'
        env.update(FIXTURE_SUPPLIER=ALTERNATE_SUPPLIER, GIT_CONFIG_COUNT='2',
                   GIT_CONFIG_KEY_1=f'url.{alternate}.insteadOf', GIT_CONFIG_VALUE_1=alternate_url)
        for invalid in ('https://github.com/fixture/new-supplier', 'fixture/..'):
            result = subprocess.run(command + ['--supplier', invalid], env=env,
                                    capture_output=True, text=True, timeout=60)
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(self.head(), target)
            self.assertNotIn('anwisa_repo', self.receipt())

        result = subprocess.run(command + ['--supplier', ALTERNATE_SUPPLIER, '--dry-run'], env=env,
                                capture_output=True, text=True, timeout=60)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn(switched, result.stdout)
        self.assertNotIn('anwisa_repo', self.receipt())
        result = subprocess.run(command + ['--supplier', ALTERNATE_SUPPLIER], env=env,
                                capture_output=True, text=True, timeout=60)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.head(), switched)
        self.assertEqual(self.receipt()['anwisa_repo'], ALTERNATE_SUPPLIER)
        self.assertEqual(self.drift(), installs.NO_DRIFT)

        self.git(self.source, 'reset', '--hard', switched)
        newer = self.target('another.txt', 'subsequent alternate update')
        self.git(self.source, 'push', str(alternate), 'HEAD:main')
        result = subprocess.run(command, env=env, capture_output=True, text=True, timeout=60)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.head(), newer)
        self.assertEqual(self.receipt()['anwisa_repo'], ALTERNATE_SUPPLIER)
        self.assertEqual(self.drift(), installs.NO_DRIFT)


def load_tests(loader, tests, pattern):
    # Reuse existing git/process fixture setup, without rerunning their inherited cases.
    return unittest.TestSuite(cls(name) for cls in (Delivery, ConsumerKinds, Drain, PreviousReceipt) for name in cls.__dict__ if name.startswith('test_'))


if __name__ == '__main__':
    unittest.main()
