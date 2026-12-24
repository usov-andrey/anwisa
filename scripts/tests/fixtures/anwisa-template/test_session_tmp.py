"""Session temp roots: rendered start-sortie.sh, session-bin shim, session-tmp.py and watchdog.

Only Sortie and the agent are substituted: a fake Sortie starts `claude` from its PATH the way
the adapter does (own process group, workspace cwd) and kills one session's group with SIGKILL.
"""
import json
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest

ROOT = Path(sys.argv.pop(1))
TEMPLATE = ROOT / 'scripts/anwisa/mac'
DAY = 24 * 3600


def executable(path, text):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text)
    path.chmod(0o755)


def wait_for(condition, timeout=60):
    deadline = time.time() + timeout
    while time.time() < deadline:
        if condition():
            return True
        time.sleep(0.2)
    return condition()


def inside(path, root):
    path, root = os.path.realpath(path), os.path.realpath(root)
    return path.startswith(root + os.sep)


class SessionTmpTest(unittest.TestCase):
    def setUp(self):
        self.base = Path(tempfile.mkdtemp(prefix='session-tmp-')).resolve()
        self.addCleanup(shutil.rmtree, self.base, True)
        self.install = self.base / 'install'
        result = subprocess.run([sys.executable, '-B', str(TEMPLATE / 'render.py'), '--repo', 'owner/made-up',
                                 '--dir', str(self.install), '--name', 'madeup', '--slots', '1',
                                 '--output', str(self.install), '--trusted-author', 'owner-login', '--trusted-author', 'reviewer-login', '--reviewer-login', 'reviewer-login'], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.tools = self.base / 'tools'
        self.env = dict(os.environ, PATH=str(self.tools) + os.pathsep + os.environ['PATH'])
        for key in ('SORTIE_ISSUE_ID', 'SORTIE_WORKSPACE', 'GH_TOKEN', 'GITHUB_TOKEN'):
            self.env.pop(key, None)

    def test_agent_session_gets_its_own_tmpdir_removed_on_normal_exit_and_on_kill(self):
        records = self.base / 'records'
        records.mkdir()
        workspace = self.install / 'repo/.claude/worktrees/42'
        workspace.mkdir(parents=True)
        # The fake agent creates a file and a directory through mktemp, like a scratch clone.
        executable(self.tools / 'claude', f'''#!{sys.executable}
import json, os, subprocess, sys, time
made = subprocess.run(['mktemp'], capture_output=True, text=True, check=True).stdout.strip()
scratch = subprocess.run(['mktemp', '-d'], capture_output=True, text=True, check=True).stdout.strip()
os.makedirs(os.path.join(scratch, 'clone/.git/objects'))
os.chmod(os.path.join(scratch, 'clone/.git/objects'), 0o500)
record = dict(tmpdir=os.environ.get('TMPDIR', ''), file=made, dir=scratch, argv=sys.argv[1:], cwd=os.getcwd(),
              path=os.environ['PATH'], gocache=os.environ.get('GOCACHE'), gomodcache=os.environ.get('GOMODCACHE'),
              exists=os.path.isfile(made) and os.path.isdir(scratch))
target = os.environ['FAKE_RECORD']
json.dump(record, open(target + '.tmp', 'w'))
os.rename(target + '.tmp', target)
if os.environ['FAKE_MODE'] == 'killed':
    time.sleep(120)
''')
        executable(self.install / 'bin/sortie', f'''#!{sys.executable}
import json, os, shutil, signal, subprocess, time
records = {str(records)!r}
claude = shutil.which('claude')
result = dict(claude=claude)
for mode in ('normal', 'killed'):
    record = os.path.join(records, mode + '.json')
    agent = subprocess.Popen([claude, '-p', mode], cwd={str(workspace)!r}, start_new_session=True,
                             env=dict(os.environ, FAKE_MODE=mode, FAKE_RECORD=record))
    if mode == 'killed':
        while not os.path.exists(record) and agent.poll() is None:
            time.sleep(0.1)
        try:
            os.killpg(agent.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
    result[mode] = agent.wait()
json.dump(result, open(os.path.join(records, 'sortie.json'), 'w'))
time.sleep(4)
''')
        executable(self.install / 'pgrep', '#!/bin/sh\nexit 1\n')
        executable(self.install / 'gh', '#!/bin/sh\n[ "$*" = "auth token" ] && echo made-up-token\n')
        env = dict(self.env, PATH=str(self.install) + os.pathsep + self.env['PATH'])
        started = subprocess.run(['bash', str(self.install / 'start-sortie.sh'), 'start'], env=env,
                                 capture_output=True, text=True, timeout=60)
        self.assertEqual(started.returncode, 0, started.stdout + started.stderr)
        self.assertTrue(wait_for((records / 'sortie.json').exists), (self.install / 'sortie.log').read_text())
        result = json.loads((records / 'sortie.json').read_text())
        self.assertEqual(result['claude'], str(self.install / 'session-bin/claude'))
        self.assertEqual((result['normal'], result['killed']), (0, -signal.SIGKILL))
        roots = self.install / '.watchdog/tmp'
        seen = set()
        for mode in ('normal', 'killed'):
            with self.subTest(mode=mode):
                record = json.loads((records / (mode + '.json')).read_text())
                root = Path(record['tmpdir'].rstrip('/'))
                self.assertEqual(root.parent, roots)
                self.assertTrue(root.name.startswith('42-'), root.name)
                self.assertTrue(record['exists'])
                self.assertTrue(inside(record['file'], root), record)
                self.assertTrue(inside(record['dir'], root), record)
                self.assertEqual((record['argv'], record['cwd']), (['-p', mode], str(workspace)))
                # The agent finds the mktemp shim first and never the session-bin shims again.
                self.assertEqual(record['path'].split(os.pathsep)[0], str(self.install / 'agent-bin'))
                self.assertNotIn(str(self.install / 'session-bin'), record['path'].split(os.pathsep))
                self.assertEqual((record['gocache'], record['gomodcache']),
                                 (str(self.install / '.watchdog/go/build'), str(self.install / '.watchdog/go/mod')))
                self.assertTrue(wait_for(lambda: not root.exists(), 30), f'{root} still exists after {mode}')
                seen.add(root)
        self.assertEqual(len(seen), 2)
        self.assertEqual(list(roots.iterdir()), [])

    def test_watchdog_sweep_removes_only_old_unheld_session_roots(self):
        for name in ('check.sh', 'install-update.py', 'ci-recovery.py'):
            executable(self.install / name, '#!/bin/sh\necho "madeup: pid=1 last_tick=1 min errors_total=0"\n'
                       if name == 'check.sh' else '#!/bin/sh\n')
        roots = self.install / '.watchdog/tmp'
        old, fresh, held = roots / '7-old', roots / '8-fresh', roots / '9-held'
        outside = [self.install / '.watchdog/other-old', self.base / 'system-temp/review-7-clone',
                   self.install / 'repo/.claude/worktrees/7/scratch']
        for directory in [old, fresh, held] + outside:
            (directory / 'clone/.git/objects').mkdir(parents=True)
            (directory / 'clone/.git/objects/pack').write_text('pack')
        os.chmod(old / 'clone/.git/objects', 0o500)
        (roots / 'stray-file').write_text('not a session root')
        os.symlink(outside[1], roots / '10-link')
        (self.install / '.watchdog/go/mod').mkdir(parents=True)
        with open(self.install / '.watchdog/go/mod/huge.zip', 'wb') as sparse:
            sparse.truncate((2 << 30) + 1)
        # A process holds the old root open with its cwd and an open file.
        holder = subprocess.Popen([sys.executable, '-c', 'import sys, time; f = open("held.lock", "w"); '
                                   'print("ready", flush=True); time.sleep(120)'],
                                  cwd=held, stdout=subprocess.PIPE, text=True)
        self.addCleanup(holder.stdout.close)
        self.addCleanup(holder.wait)
        self.addCleanup(holder.kill)
        self.assertEqual(holder.stdout.readline().strip(), 'ready')
        past = time.time() - DAY - 3600
        for path in [old, held, roots / 'stray-file'] + outside:
            os.utime(path, (past, past))
        os.utime(roots / '10-link', (past, past), follow_symlinks=False)
        tick = subprocess.run(['bash', str(self.install / 'watchdog.sh')], env=self.env,
                              capture_output=True, text=True, timeout=300)
        self.assertEqual(tick.returncode, 0, tick.stderr)
        log = (self.install / '.watchdog/restarts.log').read_text()
        self.assertFalse(old.exists(), log)
        self.assertTrue((fresh / 'clone/.git/objects/pack').exists(), log)
        self.assertTrue((held / 'clone/.git/objects/pack').exists(), log)
        self.assertIn('session-tmp: removed 7-old', log)
        self.assertIn(f'session-tmp: kept 9-held, held open by pid {holder.pid}', log)
        self.assertIn('session-tmp: removed the shared Go cache over its limit', log)
        self.assertFalse((self.install / '.watchdog/go').exists())
        for directory in outside:
            self.assertTrue((directory / 'clone/.git/objects/pack').exists(), directory)
        self.assertTrue((roots / 'stray-file').exists())
        self.assertTrue((roots / '10-link').is_symlink())
        self.assertNotIn('8-fresh', log)

    def test_prompts_and_roles_name_the_session_tmpdir(self):
        expected = f'`{self.install}/.watchdog/tmp/`'
        for name in ('WORKFLOW.md', 'prompts/review.md', 'prompts/decide.md', 'prompts/audit.md'):
            with self.subTest(prompt=name):
                text = (self.install / name).read_text()
                self.assertIn("This session's `$TMPDIR` is its own directory under " + expected, text)
                self.assertNotIn('TMPDIR=/tmp', text)
        for role in ('worker', 'reviewer'):
            with self.subTest(role=role):
                self.assertIn('Clones and scratch copies go under `$TMPDIR` only',
                              (ROOT / 'docs/roles' / (role + '.md')).read_text())


if __name__ == '__main__':
    unittest.main(verbosity=1)
