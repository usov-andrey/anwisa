"""Install update through the operator's explicit command and the watchdog's check on a rendered install.

Real git clones, renderer, start-sortie.sh, install-drift.py, check.sh and the rendered
before_run admission line run. Only GitHub (a gh stub with supplier check results) and the
Sortie binary (a process that ticks, admits through the hook line and starts an agent child
on request) are substituted.
"""
import ctypes
from datetime import date
import json
import os
from pathlib import Path
import re
import resource
import shutil
import shlex
import signal
import sqlite3
import subprocess
import sys
import tempfile
import time
import unittest

ROOT = Path(sys.argv.pop(1)) / 'scripts/anwisa/mac'
URL = 'https://github.com/owner/anwisa.git'
NO_DRIFT = 'installation - template: no differences'
REFUSED = 'FIXTURE-REFUSED-WORKFLOW'
# The watchdog's only updater line: a read-only check.
CHECK = 'python3 -B "$DIR/install-update.py" --state "$STATE/install-update" --check >> "$STATE/restarts.log" 2>&1\n'
# Older releases had the same line without --check, and it installed; their installs still have it.
OLD_TICK = CHECK.replace(' --check', '')
AVAILABLE = ' available; not installed until the operator runs install-update.py --install'
SORTIE = '''#!/usr/bin/env python3
import os, subprocess, sys, time
from pathlib import Path
if sys.argv[1:2] == ['--version']:
    print('sortie @BUILD@')
    sys.exit(0)
if sys.argv[1:2] == ['wip']:
    print('wip: fixture')
    sys.exit(0)
if sys.argv[1:2] == ['--port']:
    # permissions.py's short run. Each run takes the next line of the test's `granted` file as the
    # answer macOS gives, the last line stays; an empty line is no answer. The real question to
    # macOS (--read) has its own test: its answer depends on the host.
    import json, re, shlex
    answers = Path(sys.argv[0]).resolve().parents[2] / 'granted'
    lines = answers.read_text().split('\\n') if answers.exists() else ['[]']
    if len(lines) > 1:
        answers.write_text('\\n'.join(lines[1:]))
    hook = json.loads(re.search('before_run: (.*)}', Path(sys.argv[-1]).read_text())[1])
    command = shlex.split(hook.removesuffix('; exit 75'))
    assert command[-2] == '--read' and Path(command[-3]).is_file(), hook
    if lines[0]:
        Path(command[-1] + '.part').write_text(lines[0])
        os.replace(command[-1] + '.part', command[-1])
    sys.exit(0)
workflow = Path(sys.argv[-1])
if '@REFUSED@' in workflow.read_text():
    sys.exit(1)
root = workflow.parent
# An agent stopped by a Sortie stop (start-sortie.sh sends TERM) leaves a record; a session
# that finishes by itself (USR1 here) does not.
AGENT = ('import signal, sys, time',
         'def stopped(*_):',
         '    with open(sys.argv[1], "a") as record:',
         '        record.write("stopped by Sortie")',
         '    sys.exit(0)',
         'signal.signal(signal.SIGTERM, stopped)',
         'signal.signal(signal.SIGUSR1, lambda *_: sys.exit(0))',
         'time.sleep(900)')
owner = int(os.environ.get('FIXTURE_OWNER_PID') or 0)
def gone(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return True
    except PermissionError:
        pass
    return False
if (root / 'admit-on-start').exists():
    # Admit one session the way Sortie runs hooks/before_run.sh: its exact admission line.
    line = next(l for l in (root / 'hooks/before_run.sh').read_text().splitlines() if '--admit' in l)
    code = subprocess.run(['/bin/sh', '-c', line], env=dict(os.environ, SORTIE_ISSUE_IDENTIFIER='99'),
                          capture_output=True).returncode
    with (root / 'admit.rc').open('a') as receipt:
        receipt.write(str(code) + '\\n')
agent = None
while True:
    # A fixture Sortie never outlives its test: a runner timeout kills the test before its
    # cleanup, and a stop that misses the process leaves it to launchd. It ends with the test
    # process or its install directory; its caffeinate watches its pid and ends with it.
    if (owner and gone(owner)) or not root.is_dir():
        if agent is not None:
            agent.terminate()
        sys.exit(0)
    if agent is None and (root / 'spawn-agent').exists():
        agent = subprocess.Popen([sys.executable, '-c', chr(10).join(AGENT), str(root / 'agent-stopped')])
        (root / 'agent.pid').write_text(str(agent.pid))
    if agent is not None:
        agent.poll()  # Reap an ended agent: no zombie stays below Sortie.
    print('{"level":"INFO","msg":"tick completed"}', flush=True)
    time.sleep(0.5)
'''
GH = '''#!/usr/bin/env python3
import json, os, sys
from pathlib import Path
from urllib.parse import urlparse, parse_qs
args = sys.argv[1:]
if args[:2] == ['auth', 'token']:
    print('fixture-token')
    sys.exit(0)
# Hook readiness: the issue's labels; its PR's head CI is still pending.
if args[:2] == ['issue', 'view']:
    print(json.dumps({'labels': [{'name': name} for name in open(@LABELS@).read().split()], 'body': ''}))
    sys.exit(0)
if args[:2] == ['issue', 'edit']:
    path = os.environ.get('FIXTURE_PARKED_ISSUES')
    if path:
        issues = json.loads(Path(path).read_text())
        remove = args[args.index('--remove-label') + 1].split(',')
        for issue in issues:
            if str(issue['number']) == args[2]:
                issue['labels'] = [item for item in issue['labels'] if item['name'] not in remove]
        Path(path).write_text(json.dumps(issues))
    sys.exit(0)
if args[:2] == ['pr', 'list']:
    print(json.dumps([{'number': 5, 'headRefOid': 'fixture-head', 'mergeable': 'MERGEABLE'}]))
    sys.exit(0)
if args[:2] == ['pr', 'checks']:
    print(json.dumps([{'name': 'verify', 'bucket': 'pending'}]))
    sys.exit(8)
if not args or args[0] != 'api':
    sys.exit(1)
endpoint = args[-1]
with open(@CALLS@, 'a') as calls:
    calls.write(endpoint + '\\n')
if '/issues?' in endpoint:
    path = os.environ.get('FIXTURE_PARKED_ISSUES')
    issues = json.loads(Path(path).read_text()) if path else []
    label = parse_qs(urlparse(endpoint).query)['labels'][0]
    issues = [issue for issue in issues if issue['state'] == 'open' and
              any(item['name'] == label for item in issue['labels'])]
    if os.environ.get('FIXTURE_PARKING_READ_FAIL'):
        sys.exit(1)
    print(json.dumps([issues]))
    sys.exit(0)
green = open(@GREEN@).read().split()
repo, sha = endpoint.split('/commits/')[0].removeprefix('repos/'), endpoint.split('/commits/')[1].split('/')[0]
ok = repo == 'owner/anwisa' and sha in green
if '/statuses' in endpoint:
    print(json.dumps([[{'context': 'verify-main-hourly', 'id': 1, 'state': 'success' if ok else 'pending'}]]))
elif '/check-runs' in endpoint:
    print(json.dumps([{'check_runs': [{'name': 'verify-main', 'id': 1, 'app': {'id': 15368}, 'head_sha': sha,
                                       'status': 'completed', 'conclusion': 'success' if ok else 'failure'},
                                      {'name': 'verify-main', 'id': 2, 'app': {'id': 15368}, 'head_sha': sha,
                                       'status': 'completed', 'conclusion': 'cancelled'}]}]))
else:
    sys.exit(1)
'''
# Appended to the target's render.py: runs while the updater renders the target.
DURING_RENDER = '''
import os as _fixture_os, subprocess as _fixture_subprocess
if _fixture_os.environ.get('FIXTURE_DURING_RENDER'):
    _fixture_subprocess.run(['/bin/sh', '-c', _fixture_os.environ['FIXTURE_DURING_RENDER']], check=True)
'''


class InstallUpdateFixture(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.base = Path(self.temp.name)
        self.source = self.base / 'source'
        self.seed()
        self.git(self.source, 'init', '--quiet', '--initial-branch=main')
        self.pin = self.commit('Pinned template')
        tools = self.base / 'tools'
        tools.mkdir()
        # The target's fake ci.py never compiles. Ordinary verify needs no host Go/make.
        for name in ('go', 'make'):
            tool = tools / name
            tool.write_text('#!/bin/sh\nexit 0\n')
            tool.chmod(0o755)
        python = shutil.which('python3.12')
        if python is None and sys.version_info >= (3, 12):
            python = sys.executable
        self.assertIsNotNone(python, 'fixture requires Python 3.12')
        (tools / 'python3.12').symlink_to(python)
        self.green, self.calls, self.labels = self.base / 'green', self.base / 'calls', self.base / 'labels'
        self.green.write_text('')
        self.labels.write_text('')
        gh = tools / 'gh'
        gh.write_text(GH.replace('@CALLS@', repr(str(self.calls))).replace('@GREEN@', repr(str(self.green)))
                      .replace('@LABELS@', repr(str(self.labels))))
        gh.chmod(0o755)
        self.env = {k: v for k, v in os.environ.items() if k not in ('SORTIE_ISSUE_ID', 'SORTIE_WORKSPACE')}
        self.env.update(PATH=str(tools) + os.pathsep + os.environ['PATH'], HOME=str(self.base),
                        FIXTURE_OWNER_PID=str(os.getpid()))
        self.install = self.render()
        # A host that cannot list processes (an agent sandbox) could start Sortie but never stop it.
        self.assertEqual(self.pids(), set())
        self.addCleanup(self.sortie, 'stop')
        self.sortie('start')
        self.started = self.pids()
        self.assertEqual(len(self.started), 1)

    def seed(self):
        """The pinned template: this tree's."""
        self.candidate()

    def candidate(self):
        """Puts this tree's template into the supplier, replacing whatever it held."""
        shutil.rmtree(self.source / 'scripts/sortie/mac', ignore_errors=True)
        shutil.copytree(ROOT, self.source / 'scripts/sortie/mac', ignore=shutil.ignore_patterns('__pycache__'))
        # These process fixtures use a script as Sortie, not a Mach-O executable.
        # Substitute only the signing boundary; test_sortie_signing.py guards that contract.
        (self.source / 'scripts/sortie/mac/sign-sortie.py').write_text('')
        shutil.copyfile(ROOT.parents[2] / '.gitignore', self.source / '.gitignore')

    def git(self, root, *args):
        return subprocess.check_output(['git', '-C', str(root), *args], text=True, stderr=subprocess.PIPE).strip()

    def commit(self, message):
        self.git(self.source, 'add', '--all')
        self.git(self.source, '-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.com',
                 'commit', '--quiet', '-m', message)
        return self.git(self.source, 'rev-parse', 'HEAD')

    def target(self, path, append, green=True, remove=()):
        file = self.source / path
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text((file.read_text() if file.exists() else '') + append)
        for retired in remove:
            (self.source / retired).unlink()
        sha = self.commit('Supplier main change')
        if green:
            self.green.write_text(sha + '\n')
        return sha

    def render(self, name='sortie-example', repo='owner/example', reviewer_app_file=None):
        output = self.base / name
        reviewer_args = ['--reviewer-app-file', str(reviewer_app_file)] if reviewer_app_file else []
        # Made-up accounts; the template has no built-in owner or reviewer.
        reviewer_args += ['--trusted-author', 'owner-login'] + ([] if reviewer_app_file else
                                                                ['--trusted-author', 'reviewer-login',
                                                                 '--reviewer-login', 'reviewer-login'])
        template = self.source / 'scripts/sortie/mac/render.py'
        help_text = subprocess.check_output([sys.executable, '-B', str(template), '--help'], text=True)
        historical_args = ['--games', 'off'] if '--games' in help_text else []
        subprocess.run([sys.executable, '-B', str(template),
                        '--repo', repo, '--dir', str(output), '--name', 'example',
                        '--slots', '2', '--output', str(output), *historical_args, *reviewer_args],
                       capture_output=True, check=True, text=True)
        clone = output / 'anwisa'
        subprocess.run(['git', 'clone', '--quiet', '--no-hardlinks', str(self.source), str(clone)],
                       capture_output=True, check=True)
        # A GitHub origin like the live clones; fetches resolve to the local supplier.
        self.git(clone, 'remote', 'set-url', 'origin', URL)
        self.git(clone, 'config', 'url.' + str(self.source) + '.insteadOf', URL)
        self.git(clone, 'checkout', '--quiet', '--detach', self.pin)
        build = re.search(r'^## Sortie build: (\S+)$', (self.source / 'scripts/sortie/mac/README.md').read_text(),
                          re.M)[1]
        (output / 'bin').mkdir()
        binary = output / 'bin/sortie'
        binary.write_text(SORTIE.replace('@BUILD@', build).replace('@REFUSED@', REFUSED))
        binary.chmod(0o755)
        with sqlite3.connect(output / 'sortie.db') as con:
            con.execute('create table session_metadata (issue_id text primary key, session_id text not null, '
                        'agent_pid text, updated_at text not null)')
        return output

    def sortie(self, action):
        subprocess.run([str(self.install / 'start-sortie.sh'), action], env=self.env,
                       capture_output=True, text=True, timeout=60)

    def pids(self):
        pattern = str(self.install / 'bin/sortie') + ' --log-format json .*' + str(self.install / 'WORKFLOW.md')
        found = subprocess.run(['pgrep', '-f', pattern], capture_output=True, text=True)
        self.assertIn(found.returncode, (0, 1), 'pgrep cannot list processes: ' + found.stderr)
        return set(found.stdout.split())

    def session(self, issue, pid):
        with sqlite3.connect(self.install / 'sortie.db') as con:
            con.execute("insert or replace into session_metadata values (?, 's', ?, 'now')", (issue, str(pid)))

    def agent(self):
        """An agent child started by the running Sortie, as for a live session."""
        (self.install / 'spawn-agent').touch()
        for _ in range(100):
            # The fixture Sortie may have created the file but not yet written the pid.
            written = (self.install / 'agent.pid').read_text() if (self.install / 'agent.pid').exists() else ''
            if written.isdigit():
                return int(written)
            time.sleep(0.1)
        self.fail('fixture Sortie started no agent')

    @staticmethod
    def alive(pid):
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return False
        return True

    def admit_line(self):
        hook = (self.install / 'hooks/before_run.sh').read_text().splitlines()
        # Admission precedes every other check of the hook, the pin check included.
        first = next(line for line in hook if line and not line.startswith(('#', 'set ', '. ')))
        self.assertIn('install-update.py --state ' + str(self.install / '.watchdog/install-update') +
                      ' --admit', first)
        return first

    def admit(self, issue):
        return subprocess.run(['/bin/sh', '-c', self.admit_line()], capture_output=True, text=True,
                              env=dict(self.env, SORTIE_ISSUE_IDENTIFIER=issue)).returncode

    def update(self, largest_file=None, **extra):
        """The operator's explicit install run (README, Install update).

        An install of an older release has no such command: its watchdog line installs.
        """
        watchdog = (self.install / 'watchdog.sh').read_text()
        if OLD_TICK in watchdog:
            command = ['--state', str(self.install / '.watchdog/install-update')]
        else:
            self.assertIn(CHECK, watchdog)
            command = ['--install']
        limit = largest_file and (lambda: resource.setrlimit(resource.RLIMIT_FSIZE, (largest_file, largest_file)))
        proc = subprocess.run(['python3', '-B', str(self.install / 'install-update.py'), *command],
                              env=dict(self.env, **extra), capture_output=True, text=True, timeout=300, preexec_fn=limit)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertEqual(proc.stderr, '', 'updater must not relay captured build output')
        status = (self.install / '.watchdog/install-update/status').read_text()
        self.assertEqual(status, proc.stdout)
        self.assert_no_drain()
        return status.strip()

    def assert_no_drain(self):
        # Nothing holds intake once a run has ended: no pid marker, durable drain or wait clock.
        for name in ('draining', 'drain', 'waiting'):
            self.assertFalse((self.install / '.watchdog/install-update' / name).exists(), name)

    def watchdog(self):
        """The watchdog's updater step: its one install-update.py line, run as written."""
        lines = [line for line in (self.install / 'watchdog.sh').read_text().splitlines()
                 if 'install-update.py' in line and not line.lstrip().startswith('#')]
        self.assertEqual(len(lines), 1, lines)
        subprocess.run(['bash', '-c', 'DIR=' + shlex.quote(str(self.install)) +
                        '; STATE="$DIR/.watchdog"; mkdir -p "$STATE"; ' + lines[0]],
                       env=self.env, check=True, capture_output=True, timeout=300)
        self.assert_no_drain()
        return (self.install / '.watchdog/install-update/status').read_text().strip()

    def check_lines(self):
        proc = subprocess.run(['bash', str(self.install / 'check.sh')], env=self.env,
                              capture_output=True, text=True, timeout=60)
        return proc.stdout.splitlines()

    def snapshot(self):
        # Bytecode that check.sh's Python helpers write is runtime state, not an install file.
        return {p.relative_to(self.install).as_posix(): p.read_bytes()
                for p in self.install.rglob('*') if p.is_file() and
                p.relative_to(self.install).parts[0] not in ('anwisa', '.watchdog', '__pycache__') and
                not p.relative_to(self.install).parts[0].startswith('backup-') and
                p.name not in ('sortie.log', 'agent.pid', 'sortie.db', 'spawn-agent', 'admit-on-start')}

    def receipt(self):
        return json.loads((self.install / 'render-inputs.json').read_text())

    def head(self):
        return self.git(self.install / 'anwisa', 'rev-parse', 'HEAD')

    def drift(self):
        return subprocess.run(['python3', '-B', str(self.install / 'install-drift.py')],
                              capture_output=True, text=True, timeout=60).stdout.strip()

    def assert_candidate_installs(self):
        """This tree's template, with one control change, is installed by the installed updater."""
        self.candidate()
        target = self.target('scripts/sortie/mac/check-extra.sh', '# candidate control change\n')
        self.assert_installs(target)

    def assert_installs(self, target):
        backup = 'backup-' + date.today().isoformat() + '-' + target[:7]
        self.assertEqual(self.update(), 'install update: ' + target[:7] + ' installed; backup ' + backup)
        self.assertEqual(self.head(), target)
        self.assertEqual(self.receipt()['anwisa_pin'], target)
        self.assertFalse((self.install / '.watchdog/install-update/failed-target').exists())
        self.assertEqual(self.drift(), NO_DRIFT)
        (pid,) = map(int, self.pids())
        if sys.platform == 'darwin':
            # macOS checks privacy permissions against this process, not the updater's app.
            self.assertEqual(ctypes.CDLL(None).responsibility_get_pid_responsible_for_pid(pid), pid)


class InstallUpdate(InstallUpdateFixture):
    def test_fixture_sortie_ends_with_its_test(self):
        # 254 of these outlived their tests on the Mac. A killed test runs no cleanup, so
        # Sortie, its agent and its caffeinate end by themselves.
        self.sortie('stop')
        owner = subprocess.Popen(['sleep', '120'])
        self.addCleanup(owner.wait)
        self.addCleanup(owner.kill)
        subprocess.run([str(self.install / 'start-sortie.sh'), 'start'],
                       env=dict(self.env, FIXTURE_OWNER_PID=str(owner.pid)),
                       capture_output=True, text=True, timeout=60)
        (pid,) = self.pids()
        agent = self.agent()
        watchers = self.watchers(pid)
        if shutil.which('caffeinate'):
            self.assertEqual(len(watchers), 1)
        owner.kill()
        owner.wait()
        self.assert_ends(int(pid), agent, *watchers)
        # A stop that missed Sortie: its install directory is deleted while the test runs on.
        (self.install / 'spawn-agent').unlink()
        self.sortie('start')
        (pid,) = self.pids()
        watchers = self.watchers(pid)
        moved = self.base / 'moved-away'
        self.install.rename(moved)
        self.addCleanup(moved.rename, self.install)
        self.assert_ends(int(pid), *watchers)

    @staticmethod
    def watchers(pid):
        return [int(p) for p in subprocess.run(['pgrep', '-f', '^caffeinate -dimsu -w ' + str(pid) + '$'],
                                               capture_output=True, text=True).stdout.split()]

    def assert_ends(self, *pids):
        for _ in range(100):
            if not any(self.alive(p) for p in pids):
                return
            time.sleep(0.1)
        self.fail('still running: ' + ' '.join(str(p) for p in pids if self.alive(p)))

    def test_same_version_candidate_installs(self):
        # An install's own updater, not the candidate's, installs the candidate.
        self.assert_candidate_installs()

    def test_idle_install_gets_green_target_with_backup_and_status(self):
        finished = subprocess.Popen(['true'])
        finished.wait()
        self.session('7', finished.pid)  # An ended session's row does not hold the update.
        (self.install / 'admit-on-start').touch()
        before = self.snapshot()
        self.assertIn('watchdog-extra.sh', before)
        # B changes one managed script and retires another.
        target = self.target('scripts/sortie/mac/check-extra.sh', '# fixture template change\n',
                             remove=['scripts/sortie/mac/watchdog-extra.sh'])
        backup = 'backup-' + date.today().isoformat() + '-' + target[:7]
        self.assertEqual(self.update(), 'install update: ' + target[:7] + ' installed; backup ' + backup)
        self.assertIn('repos/owner/anwisa/commits/' + target + '/statuses?per_page=100', self.calls.read_text())
        self.assertTrue((self.install / 'check-extra.sh').read_text().endswith('# fixture template change\n'))
        self.assertFalse((self.install / 'watchdog-extra.sh').exists(), 'a retired script keeps running')
        self.assertEqual(self.receipt()['anwisa_pin'], target)
        self.assertEqual(self.head(), target)
        self.assertEqual(self.drift(), NO_DRIFT)
        saved = self.install / backup
        self.assertEqual((saved / 'check-extra.sh').read_bytes(), before['check-extra.sh'])
        self.assertEqual((saved / 'watchdog-extra.sh').read_bytes(), before['watchdog-extra.sh'])
        self.assertEqual((saved / 'retired-files.txt').read_text(), 'watchdog-extra.sh\n')
        self.assertEqual((saved / 'render-inputs.json').read_bytes(), before['render-inputs.json'])
        self.assertEqual((saved / 'anwisa-pin.prev').read_text().strip(), self.pin)
        self.assertFalse((saved / 'WORKFLOW.md').exists(), 'unchanged files are not backed up')
        now = self.pids()
        self.assertEqual(len(now), 1)
        self.assertNotEqual(now, self.started)
        self.assertIn('install update: ' + target[:7] + ' installed; backup ' + backup, self.check_lines())
        # The restarted Sortie could not admit a session until the update had verified it.
        self.assertEqual((self.install / 'admit.rc').read_text(), '75\n')
        self.assertEqual(self.admit('100'), 0)
        # A marker left by a killed updater never blocks intake.
        dead = subprocess.Popen(['true'])
        dead.wait()
        (self.install / '.watchdog/install-update/draining').write_text(str(dead.pid) + '\n')
        self.assertEqual(self.admit('101'), 0)

    def test_update_and_check_name_a_permission_sortie_lost(self):
        granted, both = self.base / 'granted', '["AudioCapture", "ScreenCapture"]'
        permissions = [sys.executable, '-B', str(self.install / 'permissions.py')]
        lost = ('macOS permissions: bin/sortie lost System Audio Recording; the owner grants it again, '
                'see "macOS permissions" in the Mac README')

        def update(*answers):
            granted.write_text('\n'.join(answers))
            self.target('scripts/sortie/mac/check-extra.sh', '# fixture template change\n')
            result = subprocess.run(['python3', '-B', str(self.install / 'install-update.py'), '--install'],
                                    env=self.env, capture_output=True, text=True, timeout=300)
            self.assertIn(' installed; backup ', result.stdout, result.stderr)
            return result.stdout.splitlines()[1:]

        def reported():
            return [line for line in self.check_lines() if line.startswith('macOS permissions')]

        self.assertEqual(update(both, both), [])
        self.assertEqual(reported(), [])
        self.assertEqual((update(both, '["ScreenCapture"]'), reported()), ([lost], [lost]))
        # Still unrepaired at the next update: it had the permission before the first one.
        self.assertEqual(update('["ScreenCapture"]'), [lost])
        granted.write_text(both)
        self.assertEqual(reported(), [], 'the owner granted it again')
        # No answer from macOS is not an answer that all is well.
        self.assertEqual(update(both, ''), [
            'macOS permissions: not checked after the update, bin/sortie had System Audio Recording, Screen Recording'])
        self.assertEqual(len(reported()), 1)
        granted.write_text('["ScreenCapture"]')
        self.assertEqual(subprocess.check_output(permissions + ['--show'], env=self.env, text=True),
                         'macOS permissions of bin/sortie: Screen Recording\n')
        # The operator's coordinator relays the same line.
        granted.write_text(both + '\n["ScreenCapture"]')
        target = self.target('scripts/sortie/mac/check-extra.sh', '# fixture template change\n')
        adapter = ('import pathlib, runpy, sys; print(runpy.run_path(sys.argv[1])["install"]('
                   'pathlib.Path(sys.argv[2]), sys.argv[3])[0])')
        result = subprocess.run([sys.executable, '-B', '-c', adapter, str(ROOT / 'anwisa-update'),
                                 str(self.install), target], env=self.env, capture_output=True, text=True, timeout=300)
        self.assertEqual(result.stdout.splitlines(), [
            self.install.name + ': installed ' + target, self.install.name + ': ' + lost], result.stderr)

    @unittest.skipUnless(sys.platform == 'darwin', 'asks macOS')
    def test_permission_question_gets_an_answer_from_macos(self):
        answer = self.base / 'answer.json'
        subprocess.run([sys.executable, '-B', str(self.install / 'permissions.py'), '--read', str(answer)],
                       check=True, capture_output=True, timeout=60)
        self.assertIsInstance(json.loads(answer.read_text()), list)

    def test_watchdog_tick_starts_no_update_with_green_target(self):
        before = self.snapshot()
        target = self.target('scripts/sortie/mac/check-extra.sh', '# fixture template change\n')
        state = self.install / '.watchdog/install-update'
        state.mkdir(parents=True, exist_ok=True)
        # A hand-set hold (a last check ten years ahead) hides nothing.
        (state / 'last-check').write_text(str(time.time() + 10 * 365 * 86400))
        available = 'install update: ' + target[:7] + AVAILABLE
        # Busy: the drain clock stays inactive until an explicit update. A read-only check that
        # started it would drain running sessions later without anyone asking for the update.
        agent = self.agent()
        self.session('42', agent)
        self.assertEqual(self.watchdog(), available)
        self.assertIn(available, self.check_lines())
        self.assertTrue(self.alive(agent))
        self.assertEqual(self.admit('43'), 0)
        (state / 'admitted/43').unlink()
        # Idle, with the same green target: an older updater installed here.
        self.end(agent)
        (state / 'last-check').unlink()
        self.assertEqual(self.watchdog(), available)
        self.assertEqual(self.snapshot(), before)
        self.assertEqual(self.head(), self.pin)
        self.assertEqual(self.receipt()['anwisa_pin'], self.pin)
        self.assertEqual(self.pids(), self.started)
        self.assertFalse(list(self.install.glob('backup-*')))
        self.assertIn(available, self.check_lines())
        # The check stays hourly: the next tick asks GitHub nothing.
        calls = self.calls.read_text()
        self.assertEqual(self.watchdog(), available)
        self.assertEqual(self.calls.read_text(), calls)

    def test_operator_run_installs_only_on_an_idle_install(self):
        target = self.target('scripts/sortie/mac/check-extra.sh', '# fixture template change\n')
        backup = 'backup-' + date.today().isoformat() + '-' + target[:7]
        (self.install / 'admit-on-start').touch()
        agent = self.agent()
        self.session('42', agent)
        before = self.snapshot()
        self.assertEqual(self.update(), 'install update: ' + target[:7] + ' held (session running: #42)')
        self.assertEqual(self.snapshot(), before)
        self.assertEqual(self.head(), self.pin)
        self.assertEqual(self.pids(), self.started)
        self.assertTrue(self.alive(agent))
        self.assertIn('install update: ' + target[:7] + ' held (session running: #42)', self.check_lines())
        # The run has ended: intake is open and nothing installs by itself.
        self.assertEqual(self.admit('43'), 0)
        (self.install / '.watchdog/install-update/admitted/43').unlink()
        self.end(agent)
        self.assertEqual(self.watchdog(), 'install update: ' + target[:7] + AVAILABLE)
        self.assertEqual(self.head(), self.pin)
        # The operator runs it again once the session has finished.
        self.assertEqual(self.update(), 'install update: ' + target[:7] + ' installed; backup ' + backup)
        self.assertEqual(self.head(), target)
        self.assertEqual(self.drift(), NO_DRIFT)
        self.assertEqual(len(self.pids()), 1)
        self.assertNotEqual(self.pids(), self.started)
        # No session ran when Sortie restarted: the stop ended no agent, and the restarted Sortie
        # admitted none until the run had verified it.
        self.assertFalse((self.install / 'agent-stopped').exists(), 'the restart stopped a running session')
        self.assertEqual((self.install / 'admit.rc').read_text(), '75\n')
        self.assertEqual(self.admit('44'), 0)

    def end(self, pid):
        """The session finishes by itself."""
        os.kill(pid, signal.SIGUSR1)
        for _ in range(100):
            if not self.alive(pid):
                return
            time.sleep(0.1)
        self.fail('agent did not end')

    def test_drain_of_an_older_updater_holds_nothing(self):
        state = self.install / '.watchdog/install-update'
        state.mkdir(parents=True, exist_ok=True)
        # The durable drain and wait clock an older updater rewrote on every watchdog tick.
        (state / 'drain').write_text(repr(time.time()) + '\n')
        (state / 'waiting').touch()
        self.assertEqual(self.admit('60'), 0)
        self.assertEqual(self.watchdog(), 'install update: current at ' + self.pin[:7])

    def test_session_admitted_while_target_renders_is_not_stopped(self):
        before = self.snapshot()
        target = self.target('scripts/sortie/mac/render.py', DURING_RENDER)
        # Sortie admits issue 42 through the hook and starts its agent while the target renders.
        starting = ('touch ' + str(self.install / 'spawn-agent') + ' && SORTIE_ISSUE_IDENTIFIER=42 ' +
                    self.admit_line())
        self.assertEqual(self.update(FIXTURE_DURING_RENDER=starting),
                         'install update: ' + target[:7] + ' held (session running: #42)')
        self.assertEqual(self.pids(), self.started)
        self.assertTrue(self.alive(self.agent()), 'the update stopped a session that had entered')
        self.assertEqual(self.snapshot(), before)
        self.assertEqual(self.head(), self.pin)
        self.assertFalse(list(self.install.glob('backup-*')))

    def test_setup_deferred_after_admission_does_not_hold(self):
        target = self.target('scripts/sortie/mac/check-extra.sh', '# fixture template change\n')
        backup = 'backup-' + date.today().isoformat() + '-' + target[:7]
        # Issue 1078 is admitted, then a later hook step defers its setup on every Sortie retry.
        self.labels.write_text('anwisa:stage-review\n')
        workspace = self.base / 'workspace'
        workspace.mkdir()
        for _ in range(3):
            proc = subprocess.run(['/bin/sh', str(self.install / 'hooks/before_run.sh')], cwd=workspace,
                                  env=dict(self.env, SORTIE_ISSUE_IDENTIFIER='1078'),
                                  capture_output=True, text=True, timeout=60)
            self.assertEqual(proc.returncode, 75, proc.stdout + proc.stderr)
            self.assertIn('Review setup deferred', proc.stdout)
        # No agent is below Sortie: the deferred issue is no running session.
        self.assertEqual(self.update(), 'install update: ' + target[:7] + ' installed; backup ' + backup)
        self.assertEqual(self.head(), target)

    def test_unreadable_session_state_holds(self):
        before = self.snapshot()
        target = self.target('scripts/sortie/mac/check-extra.sh', '# fixture template change\n')
        agent = self.agent()
        self.session('42', agent)
        with sqlite3.connect(self.install / 'sortie.db') as con:
            con.execute('alter table session_metadata rename to moved_away')
        self.assertEqual(self.update(), 'install update: ' + target[:7] + ' held (session state unavailable)')
        self.assertEqual(self.pids(), self.started)
        self.assertTrue(self.alive(agent))
        self.assertEqual(self.snapshot(), before)
        self.assertEqual(self.head(), self.pin)

    def test_failed_restart_rolls_back_to_previous_pin(self):
        before = self.snapshot()
        target = self.target('scripts/sortie/mac/WORKFLOW.md', '\n<!-- ' + REFUSED + ' -->\n',
                             remove=['scripts/sortie/mac/watchdog-extra.sh'])
        backup = 'backup-' + date.today().isoformat() + '-' + target[:7]
        self.assertEqual(self.update(), 'install update: rolled back: Sortie not running after restart; ' +
                         self.pin[:7] + ' restored from ' + backup + ' (Sortie running); ' +
                         target[:7] + ' skipped')
        # The retired script is back with every other file of A.
        self.assertEqual(self.snapshot(), before)
        self.assertEqual(self.receipt()['anwisa_pin'], self.pin)
        self.assertEqual(self.head(), self.pin)
        self.assertEqual(self.drift(), NO_DRIFT)
        self.assertEqual(len(self.pids()), 1)
        self.assertNotIn(REFUSED, (self.install / 'WORKFLOW.md').read_text())
        self.assertEqual((self.install / backup / 'anwisa-pin.prev').read_text().strip(), self.pin)
        # The failed target is not retried; a newer green main is.
        self.assertIn(target[:7] + ' was rolled back, waiting for a newer green main', self.update())
        self.assertEqual(self.snapshot(), before)

    def test_python_bytecode_does_not_hold_update(self):
        clone = self.install / 'anwisa'
        paths = ('scripts/lib/__pycache__/x.pyc', 'scripts/lib/__pycache__/marker',
                 'scripts/lib/loose.pyc')
        for relative in paths:
            path = clone / relative
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(b'generated Python cache')
        target = self.target('scripts/sortie/mac/check-extra.sh', '# fixture template change\n')
        self.assertIn(target[:7] + ' installed; backup', self.update())
        self.assertEqual(self.head(), target)
        self.assertEqual(self.receipt()['anwisa_pin'], target)
        self.assertEqual(self.drift(), NO_DRIFT)
        self.assertEqual(self.git(clone, 'status', '--porcelain'), '')
        for relative in paths:
            self.assertTrue((clone / relative).is_file(), relative)

    def check_dirty_clone_holds_update(self, relative):
        before = self.snapshot()
        self.target('scripts/sortie/mac/check-extra.sh', '# fixture template change\n')
        path = self.install / 'anwisa' / relative
        original = path.read_bytes() if path.exists() else b''
        path.write_bytes(original + b'\n# local change\n')
        self.assertEqual(self.update(),
                         'install update: held (anwisa clone is not the clean pinned checkout)')
        self.assertEqual(self.head(), self.pin)
        self.assertEqual(self.snapshot(), before)
        self.assertEqual(self.pids(), self.started)
        self.assertFalse(list(self.install.glob('backup-*')))

    def test_untracked_source_holds_update(self):
        self.check_dirty_clone_holds_update('scripts/untracked.py')

    def test_modified_source_holds_update(self):
        self.check_dirty_clone_holds_update('scripts/sortie/mac/check-extra.sh')

    def test_non_template_target_moves_only_the_clone(self):
        before = self.snapshot()
        target = self.target('docs/roles/worker.md', 'later role text\n')
        self.assertEqual(self.update(), 'install update: ' + target[:7] + ' installed (anwisa clone only)')
        after = self.snapshot()
        receipt = json.loads(before.pop('render-inputs.json'))
        self.assertEqual(json.loads(after.pop('render-inputs.json')), dict(receipt, anwisa_pin=target))
        self.assertEqual(after, before)
        self.assertEqual(self.head(), target)
        self.assertEqual(self.pids(), self.started)
        self.assertEqual(self.drift(), NO_DRIFT)
        self.assertFalse(list(self.install.glob('backup-*')))

    def binary_target(self, mode='ok', version='9.9.9-mac99', patch=False):
        """The target's real build entry point, with no upstream clone or Go build."""
        readme = self.source / 'scripts/sortie/mac/README.md'
        if patch:
            with (readme.parent / 'sortie-setup-defer.patch').open('a') as stream:
                stream.write('\n# new build fixture\n')
            version = re.search(r'^## Sortie build: (\S+)$', readme.read_text(), re.M)[1]
        else:
            readme.write_text(re.sub(r'^## Sortie build: \S+$', '## Sortie build: ' + version,
                                     readme.read_text(), flags=re.M))
        code = SORTIE.replace('@BUILD@', version if mode != 'wrong' else '0.0.0-wrong').replace('@REFUSED@', REFUSED)
        if mode == 'unhealthy':
            code = code.replace('workflow = Path(sys.argv[-1])', 'sys.exit(1)\nworkflow = Path(sys.argv[-1])')
        if mode in ('migrates', 'writes'):
            # A new release that touches the database at its first start and then fails.
            change = ('insert into schema_migrations values (46)' if mode == 'migrates' else
                      "insert or replace into session_metadata values ('7', 'new', '', 'now')")
            code = code.replace('workflow = Path(sys.argv[-1])', '''import sqlite3
con = sqlite3.connect(Path(sys.argv[-1]).with_name('sortie.db'))
con.execute(%r)
con.commit()
os._exit(1)  # A crash: in WAL mode the change stays in sortie.db-wal.
workflow = Path(sys.argv[-1])''' % change)
        counter = self.base / 'build-count'
        ci = self.source / 'scripts/anwisa/ci.py'
        ci.parent.mkdir(parents=True, exist_ok=True)
        ci.write_text('''import argparse, sys
from pathlib import Path
parser = argparse.ArgumentParser()
parser.add_argument('command', choices=['build'])
parser.add_argument('--output', required=True)
args = parser.parse_args()
assert sys.flags.isolated and sys.flags.dont_write_bytecode
assert sys.version_info >= (3, 12) and Path(sys.executable).name == 'python3.12'
counter = Path(%r)
counter.write_text(str(int(counter.read_text() if counter.exists() else '0') + 1))
print('::group::earlier step', flush=True)
print('earlier-step-output', flush=True)
print('::endgroup::', flush=True)
print('::group::fixture compile', flush=True)
print('https://fixture.invalid/private-build-output', flush=True)
print('https://fixture.invalid/private-build-error', file=sys.stderr, flush=True)
mode = %r
if mode == 'fail' or mode == 'fail-once' and int(counter.read_text()) == 1:
    for number in range(230):
        print('diagnostic-' + str(number), flush=True)
    for value in ('TOKEN=fixture-value', 'secret: fixture-value', 'password=fixture-value',
                  'private_key=fixture-value', 'api_key=fixture-value',
                  'ghp_fixturevalue', 'github_pat_fixturevalue', 'sk-fixturevalue',
                  'https://fixture.invalid/step-output'):
        print(value, flush=True)
    print('stderr attempt ' + counter.read_text(), file=sys.stderr, flush=True)
    print('::endgroup::', flush=True)
    print('outside-step-output', file=sys.stderr, flush=True)
    sys.exit(1)
binary = Path(args.output) / 'bin/sortie'
binary.parent.mkdir(parents=True)
binary.write_text(%r)
binary.chmod(0o755)
print('::endgroup::', flush=True)
''' % (str(counter), mode, code))
        target = self.commit('New Sortie build')
        self.green.write_text(target + '\n')
        return target, version

    def builds(self):
        return int((self.base / 'build-count').read_text())

    def test_binary_install_and_second_install_share_cache(self):
        second = self.render('sortie-second')
        previous = (self.install / 'bin/sortie').read_bytes()
        old_version = subprocess.check_output([str(self.install / 'bin/sortie'), '--version'], text=True).split()[1]
        target, version = self.binary_target()
        self.assertIn(target[:7] + ' installed; backup ', self.update())
        self.assertEqual(subprocess.check_output([str(self.install / 'bin/sortie'), '--version'], text=True).strip(),
                         'sortie ' + version)
        self.assertEqual((self.install / ('bin/sortie-' + old_version)).read_bytes(), previous)
        backup = next(self.install.glob('backup-*'))
        self.assertEqual((backup / 'bin/sortie').read_bytes(), previous)
        self.assertEqual(self.drift(), NO_DRIFT)
        self.assertEqual(self.head(), target)
        self.assertEqual(self.receipt()['anwisa_pin'], target)
        first = self.install
        self.install = second
        try:
            self.assertIn(target[:7] + ' installed; backup ', self.update())
            self.assertEqual(self.drift(), NO_DRIFT)
            self.assertEqual(self.builds(), 1)
        finally:
            self.sortie('stop')
            self.install = first

    def test_failed_step_tail_is_filtered_and_overwritten(self):
        self.binary_target('fail')
        self.update()
        log = self.install / '.watchdog/install-update/build-failed.log'
        # Last 200 raw step lines: 190 diagnostics, 9 dropped lines, one stderr line.
        expected = ['diagnostic-' + str(n) for n in range(40, 230)]
        self.assertEqual(log.read_text().splitlines(), expected + ['stderr attempt 1'])
        self.update()  # The next operator run retries once.
        self.assertEqual(log.read_text().splitlines(), expected + ['stderr attempt 2'])

    def test_build_failure_retries_once_then_holds_until_new_green(self):
        marker = self.install / '.watchdog/install-update/build-failed'
        for mode, label in [('fail', 'fixture compile'), ('wrong', 'binary version')]:
            with self.subTest(mode=mode):
                before = self.snapshot()
                target, _ = self.binary_target(mode)
                attempts = self.builds() if (self.base / 'build-count').exists() else 0
                status = self.update()
                self.assertEqual(status, 'install update: ' + target[:7] + ' build failed (' + label +
                                 '); held; the next install run retries once')
                self.assertEqual(json.loads(marker.read_text()), dict(target=target, attempt=1, label=label))
                self.assertEqual(self.snapshot(), before)
                self.assertEqual(self.head(), self.pin)
                self.assertEqual(self.pids(), self.started)
                self.assertEqual(self.update(), 'install update: ' + target[:7] + ' build failed (' + label +
                                 '); held, waiting for a newer green main')
                self.assertEqual(json.loads(marker.read_text())['attempt'], 2)
                self.assertEqual(self.builds(), attempts + 2)
                self.assertIn('waiting for a newer green main', self.update())
                self.assertEqual(self.builds(), attempts + 2)
        target, _ = self.binary_target()
        self.assertIn(target[:7] + ' installed; backup ', self.update())
        self.assertFalse(marker.exists())

    def test_successful_build_retry_installs_and_clears_marker(self):
        target, version = self.binary_target('fail-once')
        self.assertIn('the next install run retries once', self.update())
        self.assertEqual(self.builds(), 1)
        self.assertIn(target[:7] + ' installed; backup ', self.update())
        self.assertEqual(self.builds(), 2)
        self.assertFalse((self.install / '.watchdog/install-update/build-failed').exists())
        self.assertEqual(self.head(), target)
        self.assertEqual(self.receipt()['anwisa_pin'], target)
        self.assertEqual(self.drift(), NO_DRIFT)
        self.assertEqual(subprocess.check_output([str(self.install / 'bin/sortie'), '--version'], text=True).strip(),
                         'sortie ' + version)

    def test_legacy_build_failure_gets_one_retry(self):
        target, _ = self.binary_target('fail')
        self.update()
        marker = self.install / '.watchdog/install-update/build-failed'
        marker.write_text(target + '\n')
        self.assertIn('waiting for a newer green main', self.update())
        self.assertEqual(self.builds(), 2)
        self.assertEqual(json.loads(marker.read_text())['attempt'], 2)

    def test_unhealthy_binary_rolls_back_binary_files_and_pin(self):
        before = self.snapshot()
        target, _ = self.binary_target('unhealthy')
        self.assertIn('rolled back: Sortie not running after restart', self.update())
        after = self.snapshot()
        kept = [key for key in after if key.startswith('bin/sortie-')]
        self.assertEqual(len(kept), 1)
        self.assertEqual(after.pop(kept[0]), before['bin/sortie'])
        self.assertEqual(after, before)
        self.assertEqual(self.head(), self.pin)
        self.assertEqual(self.receipt()['anwisa_pin'], self.pin)
        self.assertEqual(self.drift(), NO_DRIFT)
        self.assertEqual(len(self.pids()), 1)
        self.assertIn(target[:7] + ' was rolled back', self.update())

    def test_rollback_undoes_a_database_migration_only(self):
        database = self.install / 'sortie.db'

        def read(path, query):
            con = sqlite3.connect(path)
            try:
                return con.execute(query).fetchone()[0]
            finally:
                con.close()
        with sqlite3.connect(database) as con:
            con.execute('pragma journal_mode=wal')
            con.execute('create table schema_migrations (version integer)')
            con.execute('insert into schema_migrations values (24)')
        for number, mode, kept in ((98, 'writes', 1), (99, 'migrates', 0)):
            with self.subTest(mode=mode):
                with sqlite3.connect(database) as con:
                    con.execute('delete from session_metadata')
                target, _ = self.binary_target(mode, version=f'9.9.{number}-mac99')
                self.assertIn('rolled back: Sortie not running after restart', self.update())
                # The previous binary refuses a newer schema; without a migration the newest rows stay.
                self.assertEqual(read(database, 'select max(version) from schema_migrations'), 24)
                self.assertEqual(read(database, 'select count(*) from session_metadata'), kept)
                backup, = self.install.glob('backup-*-' + target[:7])
                self.assertEqual(read(backup / 'sortie.db', 'select max(version) from schema_migrations'), 24)
                self.assertEqual(len(self.pids()), 1)

    def test_failed_database_restore_leaves_the_live_one_whole(self):
        database = self.install / 'sortie.db'
        with sqlite3.connect(database) as con:
            con.execute('pragma journal_mode=wal')
            con.execute('create table schema_migrations (version integer)')
            con.execute('insert into schema_migrations values (24)')
        con.close()
        # The copy back cannot be written: its temporary name leads nowhere.
        (self.install / '.sortie.db.install-update').symlink_to(self.base / 'missing/sortie.db')
        target, _ = self.binary_target('migrates')
        status = self.update()
        backup, = self.install.glob('backup-*-' + target[:7])
        self.assertIn('rolled back: Sortie not running after restart', status)
        self.assertIn('; sortie.db NOT restored (FileNotFoundError), copy it from ' + backup.name, status)
        # The migration is still in the write-ahead log, so the live file has lost nothing.
        for path, version in ((database, 46), (backup / 'sortie.db', 24)):
            con = sqlite3.connect(path)
            try:
                self.assertEqual(con.execute('select max(version) from schema_migrations').fetchone()[0], version)
            finally:
                con.close()
        self.assertNotEqual(self.head(), target)

    def test_failed_database_copy_leaves_the_live_one(self):
        database = self.install / 'sortie.db'
        with sqlite3.connect(database) as con:
            con.execute('create table schema_migrations (version integer)')
            con.execute('insert into schema_migrations values (24)')
            con.execute('create table history (row blob)')
            con.execute('insert into history values (zeroblob(4000000))')
        before = self.snapshot()
        target, _ = self.binary_target()
        # The copy breaks off half-way, as on a full disk; every other file fits.
        self.assertIn('rolled back: install step failed (OperationalError)', self.update(largest_file=2_000_000))
        con = sqlite3.connect(database)
        try:
            self.assertEqual(con.execute('select max(version) from schema_migrations').fetchone()[0], 24)
            self.assertEqual(con.execute('select length(row) from history').fetchone()[0], 4_000_000)
        finally:
            con.close()
        backup, = self.install.glob('backup-*-' + target[:7])
        self.assertEqual([p.name for p in backup.iterdir() if 'database' in p.name or 'sortie.db' in p.name], [])
        self.assertEqual(self.snapshot(), before)
        self.assertEqual(len(self.pids()), 1)

    def test_patch_build_cached_while_busy_then_installed(self):
        before = self.snapshot()
        target, _ = self.binary_target(patch=True)
        agent = self.agent()
        self.session('42', agent)
        self.assertIn(' held (session running: #42)', self.update())
        self.assertEqual(self.snapshot(), before)
        self.assertEqual(self.pids(), self.started)
        self.assertEqual(self.builds(), 1)
        self.assertIn(' held (session running: #42)', self.update())
        self.assertEqual(self.builds(), 1)
        # A cached binary is version-checked on every use, even while sessions hold.
        cached = next((self.base / 'Library/Caches/anwisa/sortie-builds').glob('*/sortie'))
        cached.write_text('#!/bin/sh\necho sortie 0.0.0-wrong\n')
        self.assertIn(' held (session running: #42)', self.update())
        self.assertEqual(self.builds(), 2)
        self.end(agent)
        self.assertIn(target[:7] + ' installed; backup ', self.update())
        self.assertEqual(self.builds(), 2)
        self.assertEqual(self.head(), target)
        self.assertEqual(self.drift(), NO_DRIFT)

    def test_missing_build_toolchain_holds_without_poisoning_target(self):
        target, _ = self.binary_target()
        before = self.snapshot()
        # Keep the real updater, git and process tools; omit each required build tool.
        tools = self.base / 'without-build-tools'
        tools.mkdir()
        for name in ('python3', 'git', 'ps', 'pgrep'):
            (tools / name).symlink_to(shutil.which(name))
        shutil.copy2(self.base / 'tools/gh', tools / 'gh')
        for missing in ('python3.12', 'go', 'make'):
            with self.subTest(missing=missing):
                for name in ('python3.12', 'go', 'make'):
                    (tools / name).unlink(missing_ok=True)
                    if name != missing:
                        (tools / name).symlink_to(self.base / 'tools' / name)
                self.assertEqual(self.update(PATH=str(tools)), 'install update: ' + target[:7] +
                                 ' held (build toolchain missing: ' + missing + ')')
        self.assertFalse((self.install / '.watchdog/install-update/build-failed').exists())
        self.assertEqual(self.snapshot(), before)
        self.assertIn(target[:7] + ' installed; backup ', self.update())

    def test_red_target_changes_nothing(self):
        before = self.snapshot()
        red = self.target('scripts/sortie/mac/check-extra.sh', '# not green yet\n', green=False)
        self.assertEqual(self.update(), 'install update: current at ' + self.pin[:7] +
                         '; newer anwisa main not green yet')
        self.assertNotEqual(red, self.pin)
        self.assertEqual(self.snapshot(), before)
        self.assertEqual(self.head(), self.pin)
        self.assertEqual(self.pids(), self.started)


if __name__ == '__main__':
    unittest.main()
