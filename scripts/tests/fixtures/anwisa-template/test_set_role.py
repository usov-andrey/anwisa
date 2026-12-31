"""Acceptance for set-role.py on a made-up install with a running stub Sortie and session."""
import contextlib
import fcntl
import json
import os
from pathlib import Path
import re
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import time
import unittest

ROOT = Path(sys.argv.pop(1)).resolve() / 'scripts/anwisa/mac'
REPO = ROOT.parents[2]
NO_DRIFT = 'installation - template: no differences'
STUB_SORTIE = r'''#!/usr/bin/env python3
import json, os, signal, subprocess, sys, time
from pathlib import Path
root = Path(sys.argv[0]).resolve().parents[1]
if sys.argv[1:2] == ['--version']:
    print('sortie @BUILD@'); sys.exit(0)
if sys.argv[1:2] == ['validate']:
    with (root / 'validated.log').open('a', encoding='utf-8') as log:
        log.write(sys.argv[-1] + '\n')
    if os.environ.get('FIXTURE_VALIDATE_FAIL'):
        print(json.dumps({'valid': False, 'errors': [{'check': 'fixture', 'message': 'fixture validation refused'}]}))
        sys.exit(1)
    if real := os.environ.get('SORTIE_VALIDATE_BIN'):
        proc = subprocess.run([real, *sys.argv[1:]], capture_output=True, text=True, timeout=60)
        sys.stdout.write(proc.stdout); sys.stderr.write(proc.stderr); sys.exit(proc.returncode)
    print(json.dumps({'valid': True, 'errors': [], 'warnings': []})); sys.exit(0)
agent = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(600)'])
(root / 'agent.pid').write_text(str(agent.pid), encoding='utf-8')
with (root / 'sortie-events.log').open('a', encoding='utf-8') as log:
    log.write(f'started {os.getpid()}\n')
def stop(*_):
    with (root / 'sortie-events.log').open('a', encoding='utf-8') as log:
        log.write('stopped\n')
    agent.terminate(); agent.wait(timeout=5); sys.exit(0)
signal.signal(signal.SIGTERM, stop)
owner = int(os.environ.get('FIXTURE_OWNER_PID') or 0)
while True:
    if owner:
        try: os.kill(owner, 0)
        except ProcessLookupError: agent.terminate(); agent.wait(timeout=5); sys.exit(0)
        except PermissionError: pass
    time.sleep(0.2)
'''


class SetRole(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.base = Path(self.temp.name)
        self.source = self.base / 'source'
        shutil.copytree(ROOT, self.source / 'scripts/anwisa/mac', ignore=shutil.ignore_patterns('__pycache__'))
        (self.source / '.gitignore').write_text('.state/\n', encoding='utf-8')
        self.git(self.source, 'init', '--quiet', '--initial-branch=main')
        self.git(self.source, 'add', '.')
        self.git(self.source, '-c', 'gc.auto=0', '-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.invalid',
                 'commit', '--quiet', '-m', 'Pinned template')
        self.pin = self.git(self.source, 'rev-parse', 'HEAD').strip()
        self.build = re.search(r'^## Sortie build: (\S+)$', (ROOT / 'README.md').read_text(encoding='utf-8'), re.M)[1]
        self.env = {k: v for k, v in os.environ.items() if k not in ('SORTIE_ISSUE_ID', 'SORTIE_WORKSPACE')}
        self.env['FIXTURE_OWNER_PID'] = str(os.getpid())

    @staticmethod
    def git(clone, *args):
        return subprocess.check_output(['git', '-C', str(clone), *args], text=True, stderr=subprocess.PIPE)

    def make_install(self, name, agents=None):
        output = self.base / name
        args = [sys.executable, '-B', str(self.source / 'scripts/anwisa/mac/render.py'),
                '--repo', 'owner/' + name, '--dir', str(output), '--name', name, '--slots', '2', '--output', str(output),
                '--trusted-author', 'owner-login', '--trusted-author', 'reviewer-login', '--reviewer-login', 'reviewer-login',
                '--repository-inputs', str(REPO / 'examples/consumer/repository-inputs')]
        if agents is not None:
            agents_file = self.base / f'{name}-agents.json'
            agents_file.write_text(json.dumps(agents), encoding='utf-8')
            args += ['--agents-file', str(agents_file)]
        subprocess.run(args, capture_output=True, text=True, check=True)
        subprocess.run(['git', 'clone', '--quiet', '--no-hardlinks', str(self.source), str(output / 'anwisa')],
                       capture_output=True, check=True)
        self.git(output / 'anwisa', 'checkout', '--quiet', '--detach', self.pin)
        (output / 'bin').mkdir()
        (output / 'repo/.claude/worktrees').mkdir(parents=True)
        binary = output / 'bin/sortie'
        binary.write_text(STUB_SORTIE.replace('@BUILD@', self.build), encoding='utf-8')
        binary.chmod(0o755)
        return output

    def run_set_role(self, install, *args, extra_env=None):
        return subprocess.run([sys.executable, '-B', str(install / 'set-role.py'), *args],
                              env=dict(self.env, **(extra_env or {})), capture_output=True, text=True, timeout=60)

    def drift(self, install):
        return subprocess.run([sys.executable, '-B', str(install / 'install-drift.py')],
                              env=self.env, capture_output=True, text=True, check=True, timeout=60).stdout.strip()

    @staticmethod
    def snapshot(install):
        return {p.relative_to(install).as_posix(): (p.read_bytes(), p.stat().st_mode & 0o777)
                for p in sorted(install.rglob('*')) if p.is_file() and 'anwisa/.git/' not in p.relative_to(install).as_posix()}

    def test_set_role_updates_live_install_without_stopping_or_draining(self):
        agents = json.loads((ROOT / 'agents.json').read_text(encoding='utf-8'))
        agents['rules'] = {rule: {'agent': 'claude-code'} for rule in agents['rules']}
        install = self.make_install('live', agents=agents)
        self.assertEqual(self.drift(install), NO_DRIFT)
        self.assertFalse((install / '.watchdog/install-update/lock').exists())

        daemon = subprocess.Popen([str(install / 'bin/sortie'), '--log-format', 'json', '--log-level', 'info',
                                   str(install / 'WORKFLOW.md')], env=self.env)
        self.addCleanup(lambda: (daemon.terminate(), daemon.wait(timeout=10)) if daemon.poll() is None else None)
        agent_pid = None
        for _ in range(100):
            if (install / 'agent.pid').exists() and (install / 'agent.pid').read_text().strip().isdigit():
                agent_pid = int((install / 'agent.pid').read_text().strip())
                break
            time.sleep(0.05)
        self.assertIsNotNone(agent_pid)
        with contextlib.closing(sqlite3.connect(install / 'sortie.db')) as con, con:
            con.execute('create table session_metadata (issue_id text primary key, session_id text not null, agent_pid text, updated_at text not null)')
            con.execute("insert into session_metadata values ('42', 'sess-1', ?, 'now')", (str(agent_pid),))

        old_workflow, old_receipt = (install / 'WORKFLOW.md').read_bytes(), (install / 'render-inputs.json').read_bytes()
        result = self.run_set_role(install, 'implement', 'antigravity', 'gemini-4-neon', 'xhigh')
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

        receipt = json.loads((install / 'render-inputs.json').read_text(encoding='utf-8'))
        self.assertEqual(receipt['agents']['rules']['implement'], {'agent': 'antigravity', 'model': 'gemini-4-neon', 'effort': 'xhigh'})
        workflow = (install / 'WORKFLOW.md').read_text(encoding='utf-8')
        for expected in ('kind: agent-client-protocol\n', 'agent: agent-client-protocol\n', '"model": "gemini-4-neon"', '"effort": "xhigh"'):
            self.assertIn(expected, workflow)
        self.assertEqual(self.drift(install), NO_DRIFT)
        self.assertTrue((install / '.watchdog/install-update/lock').is_file())

        backups = sorted(install.glob('backup-role-*-implement'))
        self.assertEqual(len(backups), 1)
        self.assertEqual((backups[0] / 'WORKFLOW.md').read_bytes(), old_workflow)
        self.assertEqual((backups[0] / 'render-inputs.json').read_bytes(), old_receipt)
        validated = (install / 'validated.log').read_text(encoding='utf-8').splitlines()
        self.assertEqual(len(validated), 1)
        self.assertNotEqual(Path(validated[0]).resolve(), (install / 'WORKFLOW.md').resolve())
        self.assertGreaterEqual((install / 'WORKFLOW.md').stat().st_mtime_ns, (install / 'render-inputs.json').stat().st_mtime_ns)

        # Sortie and its recorded session stayed running; nothing stopped, started or drained them.
        self.assertIsNone(daemon.poll())
        os.kill(agent_pid, 0)
        self.assertEqual((install / 'sortie-events.log').read_text(encoding='utf-8').splitlines(),
                         [f'started {daemon.pid}'])
        self.assertFalse((install / '.watchdog/install-update/draining').exists())
        admit = subprocess.run([sys.executable, '-B', str(install / 'install-update.py'),
                                '--state', str(install / '.watchdog/install-update'), '--admit'],
                               env=dict(self.env, SORTIE_ISSUE_IDENTIFIER='99'), capture_output=True, text=True, timeout=30)
        self.assertEqual(admit.returncode, 0, admit.stderr)

        # Returning without model/effort restores defaults; inside an agent session the command refuses.
        self.assertEqual(self.run_set_role(install, 'implement', 'claude-code').returncode, 0)
        self.assertEqual(json.loads((install / 'render-inputs.json').read_text())['agents']['rules']['implement'], {'agent': 'claude-code'})
        self.assertEqual(self.drift(install), NO_DRIFT)
        before_refusal = self.snapshot(install)
        inside = self.run_set_role(install, 'implement', 'antigravity', extra_env={'SORTIE_ISSUE_ID': '42'})
        self.assertEqual(inside.returncode, 3)
        self.assertEqual(self.snapshot(install), before_refusal)

    def test_unrenderable_role_validation_failure_and_drift_leave_files_unchanged(self):
        install = self.make_install('refused')
        before = self.snapshot(install)
        for label, args, extra_env, reason in (
            ('codex with antigravity', ('implement', 'antigravity', 'gemini-4-neon', 'xhigh'), None, 'antigravity and codex'),
            ('unknown role', ('missing-role', 'claude-code'), None, 'unknown role'),
            ('unknown agent', ('implement', 'unknown-agent'), None, 'unsupported agent'),
            ('validation refused', ('implement', 'claude-code', 'claude-sonnet-5-5', 'medium'),
             {'FIXTURE_VALIDATE_FAIL': '1'}, 'fixture validation refused'),
        ):
            with self.subTest(case=label):
                proc = self.run_set_role(install, *args, extra_env=extra_env)
                self.assertNotEqual(proc.returncode, 0, proc.stdout)
                self.assertIn(reason, proc.stderr)
                self.assertFalse(list(install.glob('backup-role-*')))
                self.assertEqual({k: v for k, v in self.snapshot(install).items()
                                  if k not in ('validated.log', '.watchdog/install-update/lock')}, before)

        workflow = install / 'WORKFLOW.md'
        workflow.write_text(workflow.read_text(encoding='utf-8') + '\n# local drift\n', encoding='utf-8')
        drifted = self.snapshot(install)
        proc = self.run_set_role(install, 'implement', 'claude-code', 'claude-sonnet-5-5', 'medium')
        self.assertNotEqual(proc.returncode, 0, proc.stdout)
        self.assertIn('install differs from its template', proc.stderr)
        self.assertFalse(list(install.glob('backup-role-*')))
        self.assertEqual(self.snapshot(install), drifted)

    def test_updater_lock_blocks_and_serializes_role_changes(self):
        install = self.make_install('locked')
        lock_path = install / '.watchdog/install-update/lock'
        lock_path.parent.mkdir(parents=True, exist_ok=True)
        with lock_path.open('w', encoding='utf-8') as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            before = self.snapshot(install)
            proc = self.run_set_role(install, 'implement', 'claude-code', 'claude-sonnet-5-5', 'medium')
            self.assertNotEqual(proc.returncode, 0, proc.stdout)
            self.assertIn('.watchdog/install-update/lock', proc.stderr)
            self.assertFalse(list(install.glob('backup-role-*')))
            self.assertEqual(self.snapshot(install), before)

        # Two concurrent set-role.py runs serialize on the same lock and keep both edits.
        first = subprocess.Popen([sys.executable, '-B', str(install / 'set-role.py'),
                                  'implement', 'claude-code', 'claude-sonnet-5-5', 'medium'],
                                 env=self.env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        second = subprocess.Popen([sys.executable, '-B', str(install / 'set-role.py'),
                                   'review', 'claude-code', 'claude-opus-5-5', 'high'],
                                  env=self.env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        out1, err1 = first.communicate(timeout=60)
        out2, err2 = second.communicate(timeout=60)
        self.assertEqual(first.returncode, 0, out1 + err1)
        self.assertEqual(second.returncode, 0, out2 + err2)
        rules = json.loads((install / 'render-inputs.json').read_text(encoding='utf-8'))['agents']['rules']
        self.assertEqual(rules['implement'], {'agent': 'claude-code', 'model': 'claude-sonnet-5-5', 'effort': 'medium'})
        self.assertEqual(rules['review'], {'agent': 'claude-code', 'model': 'claude-opus-5-5', 'effort': 'high'})
        self.assertEqual(self.drift(install), NO_DRIFT)


class SetRoleReadme(unittest.TestCase):
    def test_readme_describes_one_command_role_change_without_drain_or_replacement(self):
        section = (ROOT / 'README.md').read_text(encoding='utf-8').split('\n## Common rules and reports\n', 1)[1].split('\n## ', 1)[0]
        self.assertIn('set-role.py <role> <agent> [<model>] [<effort>]', section)
        self.assertIn('set-role.py implement codex', section)
        self.assertIn('set-role.py implement antigravity', section)
        self.assertIn('.watchdog/install-update/lock', section)
        self.assertIn('one command', section)
        self.assertNotIn('drains and replaces', section)
        self.assertNotIn('render all installs again', section)
        self.assertNotIn('Rollback is one line in `agents.json`', section)


if __name__ == '__main__':
    unittest.main()
