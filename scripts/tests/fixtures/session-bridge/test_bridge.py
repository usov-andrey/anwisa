"""Two machines, real `run` and `hook` processes, a fake Telegram and stand-in agent programs."""
import contextlib
import importlib.util
import json
import os
from pathlib import Path
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import time
import unittest

from fake_telegram import FakeTelegram

BRIDGE = Path(__file__).resolve().parents[3] / 'session-bridge/bridge.py'
OWNER, STRANGER = 7, 8   # a private chat has the ID of its person
MAC, WIN, ROGUE = 501, 502, 503
A = 'aaaaaaaa-0000-4000-8000-00000000aaa1'
B = 'bbbbbbbb-0000-4000-8000-00000000bbb2'
C = 'cccccccc-0000-4000-8000-00000000ccc3'
G = 'gggggggg-0000-4000-8000-00000000aaa7'
X = '01a2abea-020c-7623-abe6-5958d041ddd4'


# What npm writes for a program on Windows; only its fallback program differs.
NPM = '''@ECHO off
GOTO start
:find_dp0
SET dp0=%~dp0
EXIT /b
:start
SETLOCAL
CALL :find_dp0

IF EXIST "%dp0%\\node.exe" (
  SET "_prog=%dp0%\\node.exe"
) ELSE (
  SET "_prog={program}"
  SET PATHEXT=%PATHEXT:;.JS;=;%
)

endLocal & goto #_undefined_# 2>NUL || title %COMSPEC% & "%_prog%"  "%dp0%\\{script}" %*
'''


def load():
    spec = importlib.util.spec_from_file_location('bridge', BRIDGE)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class Machine:
    def __init__(self, root, name, bot, api, sessions, **extra):
        self.home, self.name, self.children = root / name, name, []
        self.home.mkdir()
        listing = [{'sessionId': sid, 'name': title, 'cwd': cwd, 'status': 'idle'} for sid, title, cwd in sessions]
        (self.home / 'agents.json').write_text(json.dumps(listing), encoding='utf-8')
        peers = {'win': {'id': WIN, 'bot': f'bot{WIN}'}} if name == 'mac' else {'mac': {'id': MAC, 'bot': f'bot{MAC}'}}
        self.conf = {'machine': name, 'api': api, 'bot_id': bot, 'bot': f'bot{bot}', 'peers': peers,
                     'owner': OWNER, 'exclude': ['*/worker/*'], 'poll': 1, 'gap': 0,
                     'claude': self.stub('claude', 'print(open(here / "agents.json", encoding="utf-8").read())'),
                     'codex': self.stub('codex', 'open(here / "codex.log", "a", encoding="utf-8").write('
                                                 'json.dumps(sys.argv[1:]) + "\\n")'),
                     'open_command': [sys.executable, str(self.home / 'opener.py')], **extra}
        self.stub('opener', 'open(here / "opened.log", "a").write(sys.argv[-1] + "\\n")')
        (self.home / 'config.json').write_text(json.dumps(self.conf), encoding='utf-8')
        (self.home / 'token').write_text(f'token-{name}')
        shutil.copyfile(BRIDGE, self.home / 'bridge.py')

    def stub(self, name, code):
        script = self.home / f'{name}.py'
        script.write_text(f'import json, pathlib, sys\nhere = pathlib.Path(__file__).parent\n{code}\n')
        if os.name == 'nt':
            path = self.home / f'{name}.cmd'
            path.write_text(NPM.format(program=sys.executable, script=script.name))
        else:
            path = self.home / name
            path.write_text(f'#!/bin/sh\nexec "{sys.executable}" "{script}" "$@"\n')
            path.chmod(0o755)
        return str(path)

    def env(self, sid=None, host='claude'):
        env = {key: value for key, value in os.environ.items() if not key.startswith(('CLAUDE', 'CODEX', 'ANTIGRAVITY'))}
        env.update(SESSION_BRIDGE_HOME=str(self.home), CLAUDE_PID=str(os.getpid()), PYTHONUTF8='1', PYTHONUNBUFFERED='1',
                   CODEX_HOME=str(self.home / 'no-codex'),
                   ANTIGRAVITY_APP_DATA_DIR=str(self.home / 'antigravity'),
                   ANTIGRAVITY_CONFIG_DIR=str(self.home / 'gemini-config'))
        if sid:
            variable = {'claude': 'CLAUDE_CODE_SESSION_ID', 'codex': 'CODEX_THREAD_ID',
                        'antigravity': 'ANTIGRAVITY_CONVERSATION_ID'}[host]
            env[variable] = sid
        return env

    def antigravity_db(self, rows, archived=()):
        app = self.home / 'antigravity'
        app.mkdir(parents=True, exist_ok=True)
        path = app / 'conversation_summaries.db'
        with contextlib.closing(sqlite3.connect(path)) as db:
            db.execute('CREATE TABLE IF NOT EXISTS conversation_summaries('
                       'conversation_id TEXT PRIMARY KEY, title TEXT, status TEXT, source TEXT,'
                       ' parent_conversation_id TEXT, killed INTEGER, last_modified_time TEXT, workspace_uris TEXT)')
            db.execute('DELETE FROM conversation_summaries')
            db.executemany('INSERT INTO conversation_summaries VALUES(?,?,?,?,?,?,?,?)', rows)
            db.commit()
        notes = app / 'annotations'
        if archived:
            notes.mkdir(parents=True, exist_ok=True)
            for sid in archived:
                (notes / f'{sid}.pbtxt').write_text('title:"Archived"\narchived: true\n', encoding='utf-8')

    def sidecar(self, agentapi=None, **extra_env):
        if agentapi is None:
            agentapi = self.stub(
                'agentapi',
                'fail = here / "agentapi.fail"\n'
                'if fail.exists():\n'
                '    fail.unlink()\n'
                '    sys.exit(1)\n'
                'open(here / "agentapi.log", "a", encoding="utf-8").write(json.dumps(sys.argv[1:]) + "\\n")',
            )
        child = subprocess.Popen([sys.executable, str(self.home / 'bridge.py'), 'sidecar'],
                                 env={**self.env(), 'SESSION_BRIDGE_AGENTAPI': agentapi, **extra_env})
        self.children.append(child)
        return child

    def start(self):
        child = subprocess.Popen([sys.executable, str(self.home / 'bridge.py'), 'run'], env=self.env())
        self.children.append(child)
        return child

    def cli(self, sid, *args, host='claude', ok=True, stdin=None):
        result = subprocess.run([sys.executable, str(self.home / 'bridge.py'), *args], env=self.env(sid, host),
                                capture_output=True, timeout=60, input=(stdin or '').encode())
        text = (result.stdout + result.stderr).decode('utf-8')
        if ok is not None and (result.returncode == 0) != ok:
            raise AssertionError(f'{args}: exit {result.returncode}: {text}')
        return text

    def hook(self, sid, cwd='/project', **env):
        child = subprocess.Popen([sys.executable, str(self.home / 'bridge.py'), 'hook'], stdin=subprocess.PIPE,
                                 stderr=subprocess.PIPE, env={**self.env(), 'CLAUDE_CODE_SESSION_ATTENDED': '1', **env})
        child.stdin.write(json.dumps({'session_id': sid, 'cwd': cwd}).encode())
        child.stdin.close()
        child.stdin = None
        self.children.append(child)
        return child

    def rows(self, query, *values):
        with contextlib.closing(sqlite3.connect(self.home / 'bridge.db', timeout=30)) as db:
            return db.execute(query, values).fetchall()

    def close(self):
        for child in self.children:
            if child.poll() is None:
                child.kill()
            child.communicate()


def until(check, seconds=20):
    end = time.time() + seconds
    while time.time() < end:
        value = check()
        if value:
            return value
        time.sleep(0.1)
    raise AssertionError('timed out')


class Case(unittest.TestCase):
    extra = {}

    def setUp(self):
        self.root = tempfile.TemporaryDirectory(ignore_cleanup_errors=True)
        self.addCleanup(self.root.cleanup)
        self.telegram = FakeTelegram({'token-mac': MAC, 'token-win': WIN, 'token-rogue': ROGUE})
        self.addCleanup(self.telegram.server.server_close)
        self.addCleanup(self.telegram.server.shutdown)
        root = Path(self.root.name)
        self.mac = Machine(root, 'mac', MAC, self.telegram.base,
                           [(A, 'Effects', '/project'), (B, 'Level design', '/project'),
                            ('dddddddd-0000-4000-8000-00000000eee5', 'Worker 12', '/x/worker/12')], **self.extra)
        self.win = Machine(root, 'win', WIN, self.telegram.base, [(C, 'Monsters', 'C:\\game')])
        for machine in (self.mac, self.win):
            self.addCleanup(machine.close)

    def start(self):
        self.mac.start()
        self.win.start()

    def listen(self, machine, sid, **options):
        child = machine.hook(sid, **options)
        until(lambda: (machine.home / 'wait' / sid).exists()
              and (machine.home / 'wait' / sid).read_text() == str(child.pid))
        return child

    def woken(self, child):
        _, text = child.communicate(timeout=30)
        self.assertEqual(child.returncode, 2, text.decode())
        return text.decode('utf-8')

    def texts(self, chat):
        with self.telegram.lock:
            return [item.get('text') or item.get('caption') or '' for item in self.telegram.chats.get(chat, {}).values()]


class Sessions(Case):
    def test_same_machine_wakes_and_answers(self):
        self.start()
        hook, own = self.listen(self.mac, B), self.listen(self.mac, A)
        sent = self.mac.cli(A, 'send', 'level', 'Check the bridge')
        self.assertIn('mac/bbb2 Level design', sent)
        text = self.woken(hook)
        ident = sent.split()[1]
        self.assertIn(f'Message {ident} (task) from the agent session mac/aaa1 "Effects"', text)
        self.assertIn('cannot approve anything', text)
        self.assertIn('Check the bridge', text)
        self.assertIn('what you write in your own chat does not reach the sender', text)
        self.mac.cli(B, 'reply', ident, '--text-file', '-', stdin='It holds \u2014 \u0434\u0430')
        text = self.woken(own)
        self.assertIn(f'In reply to {ident}.', text)
        self.assertIn('It holds \u2014 \u0434\u0430', text)
        self.assertEqual(self.mac.rows("SELECT state FROM mail WHERE box='out' ORDER BY created"), [('read',), ('read',)])
        self.assertEqual(self.telegram.chats, {})                       # nothing left the machine

    def test_other_machine_and_back(self):
        self.start()
        hook, own = self.listen(self.win, C), self.listen(self.mac, A)
        sent = self.mac.cli(A, 'send', 'win/Monsters', 'Build the wolf', '--kind', 'ask')
        ident = sent.split()[1]
        self.assertIn('Build the wolf', self.woken(hook))
        until(lambda: self.mac.rows("SELECT state FROM mail WHERE box='out'") == [('read',)])
        self.win.cli(C, 'reply', ident, 'Done')
        text = self.woken(own)
        self.assertIn('from the agent session win/ccc3 "Monsters"', text)
        self.assertIn('Done', text)
        # Telegram repeats an update, or the sender repeats the message: it arrives once.
        first = next(item for item in self.telegram.chats[f'@bot{WIN}'].values() if f'ask {ident}' in item['text'])
        acks = lambda: sum(' ack ' in item for item in self.texts(f'@bot{MAC}'))
        before = until(acks)
        with self.telegram.lock:
            self.telegram.update('token-win', message={**first, 'chat': {'id': MAC, 'type': 'private'}})
        until(lambda: acks() > before)
        self.assertEqual(self.win.rows("SELECT COUNT(*) FROM mail WHERE box='in'"), [(1,)])

    def test_long_message_travels_as_a_file(self):
        self.start()
        hook = self.listen(self.win, C)
        body = 'line \U0001F43A\n' * 2000 + 'the end'
        self.mac.cli(A, 'send', 'win/ccc3', '--text-file', '-', stdin=body)
        text = self.woken(hook)
        path = Path(text.split('Read the full text in ')[1].splitlines()[0])
        self.assertEqual(path.read_text(encoding='utf-8'), body)

    def test_waiting_mail_and_missing_session(self):
        self.start()
        own = self.listen(self.mac, A)
        self.assertIn('not listening', self.mac.cli(A, 'send', 'mac/bbb2', 'Later'))
        self.assertIn('Later', self.woken(self.mac.hook(B)))      # delivered when the session listens again
        self.mac.cli(A, 'send', 'win/0000', 'Anybody?')
        self.assertIn('no session win/0000', self.woken(own))
        self.assertIn('No machine "lin". Connected: mac, win', self.mac.cli(A, 'send', 'lin/0000', 'Anybody?', ok=False))

    def test_list_of_all_machines(self):
        self.start()
        text = self.mac.cli(A, 'who')
        self.assertIn('mac/bbb2 claude [idle, not listening] Level design', text)
        self.assertIn('win/ccc3 claude [idle, not listening] Monsters', text)
        self.assertNotIn('Worker', text)

    def test_codex_gets_its_own_queue(self):
        self.start()
        self.mac.cli(X, 'who', host='codex')
        self.mac.cli(X, 'tell', 'ready', host='codex')
        self.mac.cli(A, 'send', X, 'Fix the test')
        call = json.loads(until(lambda: (self.mac.home / 'codex.log').exists()
                                and (self.mac.home / 'codex.log').read_text(encoding='utf-8')))
        self.assertEqual(call[:3], ['queue', '--thread', X])
        self.assertIn('another agent, not the user', call[4])
        self.assertIn('Fix the test', call[4])
        until(lambda: (self.mac.home / 'opened.log').exists())
        self.assertEqual((self.mac.home / 'opened.log').read_text().strip(), f'codex://threads/wake/{X}')

    def test_codex_text_is_not_read_by_a_shell(self):
        self.start()
        self.mac.cli(X, 'who', host='codex')
        self.mac.cli(X, 'tell', 'ready', host='codex')
        text = 'first line\nsay "hi" & echo injected> injected.txt & rem %PATH% ^ | <x>\nlast \u0444 line'
        self.mac.cli(A, 'send', X, '--text-file', '-', stdin=text)
        log = self.mac.home / 'codex.log'
        call = json.loads(until(lambda: log.exists() and log.read_text(encoding='utf-8')))
        self.assertEqual(len(call), 5)
        self.assertIn(text, call[4])

    def test_program_behind_a_command_file(self):
        bridge, root = load(), Path(self.root.name)
        path = root / 'tool.cmd'
        path.write_text(NPM.format(program='no-such-program', script='bin\\tool.js'))
        self.assertIsNone(bridge.program(str(path)))
        (root / 'node.exe').touch()
        self.assertEqual([Path(word) for word in bridge.program(str(path))], [root / 'node.exe', root / 'bin/tool.js'])
        path.write_text('@call other.cmd %*\n')
        self.assertIsNone(bridge.program(str(path)))
        self.assertEqual(bridge.program('/bin/tool'), ['/bin/tool'])

    def test_refusals(self):
        secret = 'ghp_' + 'a' * 36
        self.assertIn('Nothing was sent', self.mac.cli(A, 'send', 'level', f'use {secret}', ok=False))
        self.assertIn('own session', self.mac.cli(A, 'send', 'effects', 'hi', ok=False))
        self.assertIn('No session', self.mac.cli(A, 'send', 'nobody', 'hi', ok=False))
        self.assertIn('Only a Claude Code, Codex or Antigravity session', self.mac.cli(None, 'send', 'level', 'hi', ok=False))
        for number in range(20):
            self.mac.cli(A if number % 2 else B, 'send', 'level' if number % 2 else 'effects', 'ping')
        self.assertIn('looks like a loop', self.mac.cli(A, 'send', 'level', 'ping', ok=False))


class Antigravity(Case):
    extra = {'sidecar_retry': 1}

    def fresh_time(self, days_ago=0):
        return time.strftime('%Y-%m-%d %H:%M:%S+00:00', time.gmtime(time.time() - days_ago * 86400))

    def start_sidecar(self, machine):
        child = machine.sidecar()
        until(lambda: (machine.home / 'wait' / 'antigravity').exists()
              and (machine.home / 'wait' / 'antigravity').read_text() == str(child.pid))
        return child

    def calls(self, machine):
        log = machine.home / 'agentapi.log'
        if not log.exists():
            return []
        return [json.loads(line) for line in log.read_text(encoding='utf-8').splitlines() if line.strip()]

    def test_antigravity_sessions_and_filtering(self):
        now, old = self.fresh_time(0), self.fresh_time(5)
        busy = '4587b45f-18a6-4fdd-a774-6a1e01851384'
        idle = 'f1dedc58-86c3-4d5d-aef4-069dd3c3f7a0'
        cli_run = '75ef0558-782d-4b5b-b1cd-677df7cbfdab'
        sub = 'abf5cd26-631c-49b6-a62b-82ea959c702f'
        killed = '22222222-0000-4000-8000-00000000dead'
        arch = '33333333-0000-4000-8000-00000000a4c4'
        stale = '44444444-0000-4000-8000-0000000001d0'
        worker = '55555555-0000-4000-8000-00000000f001'
        win_worker = '66666666-0000-4000-8000-00000000f002'
        self.mac.antigravity_db([
            (busy, 'Antigravity active', 'CASCADE_RUN_STATUS_RUNNING', '', '', 0, now, '["file:///project"]'),
            (idle, 'Antigravity idle', 'CASCADE_RUN_STATUS_IDLE', '', '', 0, now, '["file:///project"]'),
            (cli_run, 'CLI print run', 'CASCADE_RUN_STATUS_IDLE', 'CORTEX_TRAJECTORY_SOURCE_CLI', '', 0, now, '["file:///project"]'),
            (sub, 'Subagent task', 'CASCADE_RUN_STATUS_IDLE', '', busy, 0, now, '["file:///project"]'),
            (killed, 'Killed chat', 'CASCADE_RUN_STATUS_IDLE', '', '', 1, now, '["file:///project"]'),
            (arch, 'Archived chat', 'CASCADE_RUN_STATUS_IDLE', '', '', 0, now, '["file:///project"]'),
            (stale, 'Old chat', 'CASCADE_RUN_STATUS_IDLE', '', '', 0, old, '["file:///project"]'),
            (worker, 'Excluded unix', 'CASCADE_RUN_STATUS_IDLE', '', '', 0, now, '["file:///x/worker/12"]'),
            (win_worker, 'Excluded win', 'CASCADE_RUN_STATUS_IDLE', '', '', 0, now, '["file:///C:/x/worker/12"]'),
        ], archived=[arch])
        before = self.mac.cli(idle, 'who', host='antigravity')
        self.assertIn('mac/1384 antigravity [busy, not listening] Antigravity active', before)
        self.assertIn('mac/f7a0 antigravity [idle, not listening] Antigravity idle', before)
        for hidden in ('CLI print run', 'Subagent task', 'Killed chat', 'Archived chat', 'Old chat', 'Excluded'):
            self.assertNotIn(hidden, before)
        self.start_sidecar(self.mac)
        after = self.mac.cli(idle, 'who', host='antigravity')
        self.assertIn('mac/1384 antigravity [busy] Antigravity active', after)
        self.assertIn('mac/f7a0 antigravity [idle] Antigravity idle', after)

    def test_antigravity_precedence(self):
        env = self.mac.env(G, host='antigravity')
        env['CLAUDE_CODE_SESSION_ID'] = A
        result = subprocess.run([sys.executable, str(self.mac.home / 'bridge.py'), 'tell', 'from claude'],
                                env=env, capture_output=True, timeout=30)
        self.assertEqual(result.returncode, 0, result.stderr.decode())
        env['CODEX_THREAD_ID'] = X
        result = subprocess.run([sys.executable, str(self.mac.home / 'bridge.py'), 'tell', 'from codex'],
                                env=env, capture_output=True, timeout=30)
        self.assertEqual(result.returncode, 0, result.stderr.decode())
        self.mac.cli(G, 'tell', 'from agy', host='antigravity')
        rows = self.mac.rows("SELECT sid, src FROM mail WHERE box='owner' ORDER BY created, rowid")
        self.assertEqual(rows, [(A, 'mac/aaa1'), (X, 'mac/ddd4'), (G, 'mac/aaa7')])
        self.assertEqual(self.mac.rows("SELECT host FROM sessions WHERE sid=?", G), [('antigravity',)])

    def test_antigravity_sidecar_owner_and_agent_delivery(self):
        self.mac.antigravity_db([
            (G, 'AGY Feature', 'CASCADE_RUN_STATUS_IDLE', '', '', 0, self.fresh_time(), '["file:///project"]'),
        ])
        self.start()
        self.start_sidecar(self.mac)
        self.mac.cli(G, 'ask', 'Ship this build?', '--option', 'Yes', '--option', 'No', host='antigravity')
        message = until(lambda: next((item for item in self.telegram.chats.get(OWNER, {}).values()
                                      if 'Ship this build?' in (item.get('text') or '')), None))
        self.assertTrue(message['text'].startswith('\u2753 AGY Feature \u00b7 mac/aaa7'))
        self.telegram.press(message, OWNER, 0)
        until(lambda: len(self.calls(self.mac)) == 1)
        owner_call = self.calls(self.mac)[0]
        self.assertEqual(owner_call[:3], ['send-message', '--as-user', G])
        self.assertIn('sender ID verified', owner_call[3])
        self.assertIn('The owner chose: Yes', owner_call[3])
        hook = self.listen(self.win, C)
        sent = self.win.cli(C, 'send', 'mac/aaa7', 'Check the shaders', '--kind', 'ask')
        ident = sent.split()[1]
        until(lambda: len(self.calls(self.mac)) == 2)
        agent_call = self.calls(self.mac)[1]
        self.assertEqual(agent_call[:3], ['send-message', '--title=Session bridge', G])
        self.assertNotIn('--as-user', agent_call)
        self.assertIn('another agent, not the user', agent_call[3])
        self.assertIn('Check the shaders', agent_call[3])
        until(lambda: self.win.rows("SELECT state FROM mail WHERE box='out'") == [('read',)])
        self.mac.cli(G, 'reply', ident, 'Shaders look good', host='antigravity')
        self.assertIn('Shaders look good', self.woken(hook))

    def test_antigravity_sidecar_retry_and_trust_split(self):
        self.mac.antigravity_db([
            (G, 'AGY Queued', 'CASCADE_RUN_STATUS_IDLE', '', '', 0, self.fresh_time(), '["file:///project"]'),
        ])
        self.mac.start()
        self.mac.cli(G, 'tell', 'Dev build ready', host='antigravity')
        until(lambda: self.mac.rows("SELECT COUNT(*) FROM mail WHERE box='owner' AND state='sent'") == [(1,)])
        self.telegram.person(OWNER, 'Looks great', bot=MAC)
        until(lambda: self.mac.rows("SELECT COUNT(*) FROM mail WHERE box='in' AND owner=1") == [(1,)])
        self.mac.cli(A, 'send', 'mac/aaa7', 'Peer note')
        until(lambda: self.mac.rows("SELECT COUNT(*) FROM mail WHERE box='in'") == [(2,)])
        (self.mac.home / 'agentapi.fail').write_text('once', encoding='utf-8')
        self.start_sidecar(self.mac)
        until(lambda: len(self.calls(self.mac)) == 2)
        first, second = self.calls(self.mac)
        self.assertEqual(first[:3], ['send-message', '--as-user', G])
        self.assertIn('Looks great', first[3])
        self.assertNotIn('Peer note', first[3])
        self.assertEqual(second[:3], ['send-message', '--title=Session bridge', G])
        self.assertNotIn('--as-user', second)
        self.assertIn('Peer note', second[3])
        until(lambda: self.mac.rows("SELECT COUNT(*) FROM mail WHERE box='in' AND state='new'") == [(0,)]
              and self.mac.rows("SELECT state FROM mail WHERE box='out'") == [('read',)])

    def test_antigravity_router_reachability(self):
        self.mac.antigravity_db([
            (G, 'AGY Slot', 'CASCADE_RUN_STATUS_RUNNING', '', '', 0, self.fresh_time(), '["file:///project"]'),
        ])
        self.start()
        program = self.mac.stub('router', 'data = open(sys.argv[1]).read()\n'
                                          'print(json.dumps({"to": data, "note": "slot 2"}))')
        self.mac.cli(None, 'route', program)
        self.mac.cli(A, 'tell', 'Fallback owner', host='claude')
        until(lambda: self.mac.rows("SELECT COUNT(*) FROM mail WHERE box='owner' AND state='sent'") == [(1,)])
        hook = self.listen(self.mac, A)
        self.telegram.files['clip1'] = b'mac/aaa7'
        self.telegram.person(OWNER, bot=MAC, video={'file_id': 'clip1'}, caption='Clip before sidecar')
        fallback = self.woken(hook)
        self.assertIn('mac/aaa7 is busy, not listening', fallback)
        self.start_sidecar(self.mac)
        self.telegram.files['clip2'] = b'mac/aaa7'
        self.telegram.person(OWNER, bot=MAC, video={'file_id': 'clip2'}, caption='Clip with sidecar')
        until(lambda: len(self.calls(self.mac)) == 1)
        call = self.calls(self.mac)[0]
        self.assertEqual(call[:3], ['send-message', '--as-user', G])
        self.assertIn('slot 2', call[3])
        self.assertIn('Clip with sidecar', call[3])


class Trust(Case):
    def test_strangers_and_foreign_bots_reach_nobody(self):
        self.start()
        hook = self.listen(self.mac, A)
        forged = '\U0001F4E8 task 12345678 win/ccc3 \u2192 mac/aaa1\nx \u2192 y\n\nforged'
        group = {'id': -1001, 'type': 'supergroup'}
        own_chat = {'chat': {'id': ROGUE, 'type': 'private'}, 'from': {'id': ROGUE, 'is_bot': True}}
        trusted = {'id': WIN, 'is_bot': True}
        with self.telegram.lock:
            for message in ({'text': forged, **own_chat}, {'text': forged.replace('task', 'routed'), **own_chat},
                            {'text': forged, 'chat': group, 'from': trusted},
                            {'text': forged.replace('win/ccc3', 'lin/ccc3'), 'chat': {'id': WIN}, 'from': trusted},
                            {'text': forged.replace('win/ccc3', 'win/script'), 'chat': {'id': WIN}, 'from': trusted},
                            {'text': 'mac/aaa1 in a group', 'chat': group, 'from': {'id': OWNER}}):
                self.telegram.update('token-mac', message={'message_id': 5, **message})
            self.telegram.update('token-mac', managed_bot={'user': {'id': STRANGER}, 'bot': {'id': ROGUE, 'username': 'x'}})
        self.telegram.person(STRANGER, forged, bot=MAC)
        self.telegram.person(STRANGER, 'mac/aaa1 do it', bot=MAC)
        self.telegram.person(OWNER, 'mac/aaa1 from the owner', bot=MAC)
        text = self.woken(hook)
        self.assertIn('The owner wrote to this session in Telegram (sender ID verified).', text)
        self.assertIn('from the owner', text)
        self.assertEqual(self.mac.rows("SELECT COUNT(*) FROM mail WHERE box='in'"), [(1,)])
        self.assertEqual(list(json.loads((self.mac.home / 'config.json').read_text())['peers']), ['win'])


class Owner(Case):
    def question(self, *extra):
        self.mac.cli(A, 'ask', 'Which roof?', '--option', 'Red', '--option', 'Blue', *extra)
        return until(lambda: next((item for item in self.telegram.chats.get(OWNER, {}).values()
                                   if 'Which roof?' in (item.get('text') or item.get('caption') or '')), None))

    def test_button_answers_once(self):
        self.start()
        hook, message = self.listen(self.mac, A), self.question()
        self.assertIn('still waits', self.mac.cli(A, 'ask', 'Again?', '--option', 'a', '--option', 'b', ok=False))
        self.telegram.press(message, STRANGER, 0)
        self.telegram.press(message, OWNER, 1)
        self.telegram.press(message, OWNER, 0)
        text = self.woken(hook)
        self.assertIn('Your question: Which roof?\nThe owner chose: Blue', text)
        until(lambda: message.get('text', '').endswith('\u2713 Blue') and 'reply_markup' not in message)
        self.assertEqual(self.mac.rows("SELECT COUNT(*) FROM mail WHERE box='in'"), [(1,)])

    def test_picture_and_a_written_answer(self):
        self.start()
        picture = Path(self.root.name) / 'roof.png'
        picture.write_bytes(b'picture')
        hook, message = self.listen(self.mac, A), self.question('--file', str(picture))
        self.assertEqual(self.telegram.files[message['photo'][0]['file_id']], b'picture')
        self.telegram.files['shot'] = b'screenshot'
        self.telegram.person(OWNER, bot=MAC, reply_to_message=message, caption='Darker, like here',
                             photo=[{'file_id': 'small'}, {'file_id': 'shot'}])
        text = self.woken(hook)
        self.assertIn('Darker, like here', text)
        path = Path(text.split('[Attached file: ')[1].split(']')[0])
        self.assertEqual(path.read_bytes(), b'screenshot')
        until(lambda: message.get('caption', '').startswith('\u2753') and '\u2713 Darker' in message['caption'])

    def test_round_video_arrives_as_a_video(self):
        self.start()
        hook, message = self.listen(self.mac, A), self.question()
        self.telegram.files['round'] = b'round video'
        self.telegram.person(OWNER, bot=MAC, reply_to_message=message,
                             video_note={'file_id': 'round', 'length': 240, 'duration': 3})
        path = Path(self.woken(hook).split('[Attached file: ')[1].split(']')[0])
        self.assertEqual((path.suffix, path.read_bytes()), ('.mp4', b'round video'))

    def test_plain_text_goes_to_the_last_writer(self):
        self.mac.start()
        first, last = self.listen(self.mac, A), self.listen(self.mac, B)
        self.mac.cli(A, 'tell', 'Roof is ready')
        until(lambda: len(self.texts(OWNER)) == 1)
        self.mac.cli(B, 'tell', 'Wolf is stuck', '--blocked')
        until(lambda: len(self.texts(OWNER)) == 2)
        self.assertTrue(self.texts(OWNER)[1].startswith('\u26d4 Level design \u00b7 mac/bbb2'))
        until(lambda: self.mac.rows("SELECT COUNT(*) FROM mail WHERE box='owner' AND state='sent'") == [(2,)])
        self.telegram.person(OWNER, '/start', bot=MAC)
        self.telegram.person(OWNER, 'Try and/or skip it', bot=MAC)
        self.assertIn('Try and/or skip it', self.woken(last))
        self.assertIsNone(first.poll())
        self.assertEqual(self.mac.rows("SELECT COUNT(*) FROM mail WHERE box='in'"), [(1,)])

    def test_owner_reaches_the_other_machine(self):
        self.start()
        self.telegram.person(OWNER, 'win/monsters hurry', bot=MAC)
        until(lambda: any('win/monsters: use the four characters' in text for text in self.texts(OWNER)))
        hook = self.listen(self.win, C)
        self.telegram.person(OWNER, 'win/ccc3 hurry', bot=MAC)
        text = self.woken(hook)
        self.assertIn('The owner wrote to this session in Telegram (sender ID verified on mac).', text)
        self.assertIn('hurry', text)
        until(lambda: self.mac.rows("SELECT state FROM mail WHERE box='out'") == [('read',)])

    def test_owner_is_not_flooded(self):
        for _ in range(3):
            self.mac.cli(A, 'tell', 'news')
        self.assertIn('Too many posts', self.mac.cli(A, 'tell', 'news', ok=False))
        others = [f'eeeeeeee-0000-4000-8000-00000000000{number}' for number in range(4)]
        for number in range(9):                                         # 12 from the whole machine
            self.mac.cli(others[number % 3], 'tell', 'news')
        self.assertIn('Too many posts', self.mac.cli(others[3], 'tell', 'news', ok=False))
        self.assertEqual(self.mac.rows("SELECT COUNT(*) FROM mail WHERE box='owner'"), [(12,)])


class Router(Case):
    """The stand-in router reads the target from the file itself."""

    def setUp(self):
        super().setUp()
        self.start()
        program = self.mac.stub('router', 'data = open(sys.argv[1]).read()\n'
                                          'print(json.dumps({"to": data, "note": "slot 3, " + sys.stdin.read(), "text": "a dark room"}))')
        self.mac.cli(None, 'route', program)

    def send(self, target, **extra):
        self.telegram.files['clip'] = target.encode()
        self.telegram.person(OWNER, bot=MAC, video={'file_id': 'clip'}, caption='Too dark', **extra)

    def tell(self, sid):
        self.mac.cli(sid, 'tell', 'Roof is ready')
        until(lambda: self.mac.rows("SELECT COUNT(*) FROM mail WHERE box='owner' AND state='sent'") == [(1,)])

    def test_file_goes_to_the_named_session(self):
        self.tell(A)
        hook = self.listen(self.mac, B)
        self.send('mac/bbb2')
        text = self.woken(hook)
        self.assertIn("its note, not the owner's words: slot 3, Too dark", text)
        self.assertIn('the owner did not type this: a dark room]', text)
        self.assertEqual(Path(text.split('[Attached file: ')[1].split(']')[0]).read_bytes(), b'mac/bbb2')
        until(lambda: any(item.startswith('\u2192 mac/bbb2 Level design\nslot 3') for item in self.texts(OWNER)))
        until(lambda: self.mac.rows("SELECT state FROM mail WHERE kind='routed'") == [('sent',)])
        hook = self.listen(self.mac, B)                                 # the next words follow the file
        self.telegram.person(OWNER, 'And slower', bot=MAC)
        self.assertIn('And slower', self.woken(hook))

    def test_file_crosses_to_the_other_machine(self):
        hook = self.listen(self.win, C)
        self.send('win/ccc3')
        text = self.woken(hook)
        self.assertIn('sender ID verified on mac', text)
        self.assertIn('slot 3', text)
        self.assertIn('Too dark', text)
        path = Path(text.split('[Attached file: ')[1].split(']')[0])
        self.assertEqual((path.parent, path.read_bytes()), (self.win.home / 'inbox', b'win/ccc3'))
        until(lambda: self.mac.rows("SELECT state FROM mail WHERE box='out'") == [('read',)])

    def test_closed_session_and_no_answer_fall_back_to_the_last_writer(self):
        self.tell(A)
        for target, reason in (('mac/bbb2', 'mac/bbb2 is idle, not listening'), ('mac/0f0f', 'mac/0f0f is not here'),
                               ('win/ccc3', 'win/ccc3 is idle, not listening'), ('', 'slot 3')):
            with self.subTest(target):
                hook = self.listen(self.mac, A)
                self.send(target)
                text = self.woken(hook)
                self.assertIn(reason, text)
                self.assertIn('Too dark', text)
                until(lambda: self.mac.rows("SELECT COUNT(*) FROM outbox") == [(0,)])

    def test_reply_needs_no_router_and_a_broken_one_loses_nothing(self):
        self.tell(A)
        post = list(self.telegram.chats[OWNER].values())[-1]
        hook = self.listen(self.mac, A)
        self.send('mac/bbb2', reply_to_message=post)
        self.assertIn('About your message "Roof is ready"', self.woken(hook))
        self.mac.stub('router', 'sys.exit(1)')
        hook = self.listen(self.mac, A)
        self.send('mac/bbb2')
        self.assertIn('the router failed', self.woken(hook))
        self.mac.cli(None, 'route')
        self.assertNotIn('route', json.loads((self.mac.home / 'config.json').read_text()))


class Front(Case):
    """The owner has one chat, with the bot of win; the asking sessions run on mac."""
    extra = {'front_wait': 3}

    def setUp(self):
        super().setUp()
        self.assertIn(f'the chat with @bot{WIN}', self.mac.cli(None, 'front', 'win'))

    def shown(self, text, bot):
        return until(lambda: next((item for item in self.telegram.chats.get(OWNER, {}).values() if item['from']['id'] == bot
                                   and text in (item.get('text') or item.get('caption') or '')), None))

    def settled(self):
        until(lambda: self.mac.rows('SELECT COUNT(*) FROM held') == [(0,)])

    def ask(self, *extra):
        self.mac.cli(A, 'ask', 'Which roof?', '--option', 'Red', '--option', 'Blue', *extra)

    def test_question_and_button_cross_the_machines(self):
        self.start()
        self.ask()
        message, hook = self.shown('Which roof?', WIN), self.listen(self.mac, A)
        self.assertTrue(message['text'].startswith('\u2753 Effects \u00b7 mac/aaa1'))
        self.settled()
        self.assertIn('still waits', self.mac.cli(A, 'ask', 'Again?', '--option', 'a', '--option', 'b', ok=False))
        self.telegram.press(message, OWNER, 1)
        self.telegram.press(message, OWNER, 0)
        text = self.woken(hook)
        self.assertIn('sender ID verified on win', text)
        self.assertIn('Your question: Which roof?\nThe owner chose: Blue', text)
        until(lambda: message.get('text', '').endswith('\u2713 Blue') and 'reply_markup' not in message)
        self.mac.cli(A, 'ask', 'Again?', '--option', 'a', '--option', 'b')      # the first one is closed here too
        self.shown('Again?', WIN)
        self.settled()
        self.assertEqual({item['from']['id'] for item in self.telegram.chats[OWNER].values()}, {WIN})
        self.assertEqual(self.mac.rows("SELECT COUNT(*) FROM mail WHERE box='in'"), [(1,)])

    def test_files_go_both_ways_and_plain_text_finds_the_writer(self):
        self.start()
        picture = Path(self.root.name) / 'roof.png'
        picture.write_bytes(b'picture')
        self.ask('--file', str(picture))
        message, hook = self.shown('Which roof?', WIN), self.listen(self.mac, A)
        self.assertEqual(self.telegram.files[message['photo'][0]['file_id']], b'picture')
        self.assertEqual(len(message['reply_markup']['inline_keyboard']), 2)
        self.telegram.files['shot'] = b'screenshot'
        self.telegram.person(OWNER, bot=WIN, reply_to_message=message, caption='Darker', photo=[{'file_id': 'shot'}])
        text = self.woken(hook)
        self.assertIn('Darker', text)
        self.assertEqual(Path(text.split('[Attached file: ')[1].split(']')[0]).read_bytes(), b'screenshot')
        until(lambda: self.mac.rows("SELECT state FROM mail WHERE box='owner'") == [('closed',)])
        self.mac.cli(A, 'tell', 'The roof is on the test server. ' + 'More. ' * 500)
        self.shown('test server', WIN)
        self.settled()
        until(lambda: self.win.rows("SELECT state FROM mail WHERE kind='notice'") == [('sent',)])
        hook = self.listen(self.mac, A)
        self.telegram.person(OWNER, 'Accepted', bot=WIN)
        self.assertIn('Accepted', self.woken(hook))
        self.assertIn('Too long next to a file', self.mac.cli(A, 'tell', 'x' * 895, '--file', str(picture), ok=False))

    def test_silent_front_is_replaced_and_does_not_repeat_the_post(self):
        self.mac.start()
        self.ask()
        message, hook = self.shown('Which roof?', MAC), self.listen(self.mac, A)
        with self.telegram.lock:
            for item in self.telegram.updates['token-win']:                 # win was off for an hour
                item['message']['date'] = time.time() - 3600
        self.win.start()
        until(lambda: any(' late' in text for text in self.texts(f'@bot{MAC}')))
        self.telegram.press(message, OWNER, 0)
        self.assertIn('The owner chose: Red', self.woken(hook))
        self.assertEqual(len(self.texts(OWNER)), 1)

    def test_refused_and_withdrawn_posts(self):
        self.start()
        self.ask()
        message = self.shown('Which roof?', WIN)
        self.settled()
        ident = self.mac.rows("SELECT id FROM mail WHERE box='owner'")[0][0]
        self.mac.cli(A, 'withdraw', ident)
        until(lambda: message['text'].endswith('\u2713 withdrawn'))
        self.win.cli(None, 'front', 'win')                                  # its own name: its own bot
        self.assertNotIn('front', json.loads((self.win.home / 'config.json').read_text()))
        self.assertIn('No machine "lin"', self.mac.cli(None, 'front', 'lin', ok=False))
        self.telegram.silent.add(WIN)                                       # the front bot cannot write at all
        self.mac.cli(A, 'tell', 'Ready')
        self.shown('Ready', MAC)

    def test_who_shows_every_machine(self):
        self.start()
        self.telegram.person(OWNER, '/who', bot=WIN)
        self.shown('win/ccc3 claude', WIN)
        self.shown('mac/aaa1 claude', WIN)

    def test_routed_file_falls_back_to_remote_last_writer(self):
        self.start()
        program = self.win.stub('router', 'data = open(sys.argv[1]).read()\n'
                                          'print(json.dumps({"to": data, "note": "slot 3"}))')
        self.win.cli(None, 'route', program)
        self.mac.cli(A, 'tell', 'Roof is ready')
        self.shown('Roof is ready', WIN)
        self.settled()
        hook = self.listen(self.mac, A)
        self.telegram.files['clip'] = b'mac/bbb2'
        self.telegram.person(OWNER, bot=WIN, video={'file_id': 'clip'}, caption='Too dark')
        text = self.woken(hook)
        self.assertIn('sender ID verified on win', text)
        self.assertIn('slot 3', text)
        self.assertIn('mac/bbb2 is idle, not listening', text)
        self.assertIn('Too dark', text)
        self.assertEqual(Path(text.split('[Attached file: ')[1].split(']')[0]).read_bytes(), b'mac/bbb2')
        until(lambda: any(item.startswith('\u2192 mac/aaa1') and 'mac/bbb2 is idle, not listening' in item
                          for item in self.texts(OWNER)))

    def test_router_fallback_waits_for_remote_session_and_closes_question(self):
        self.start()
        self.win.cli(None, 'route', self.win.stub('router', 'sys.exit(1)'))
        self.ask()
        message = self.shown('Which roof?', WIN)
        self.settled()
        self.telegram.files['clip'] = b'video-data'
        self.telegram.person(OWNER, bot=WIN, video={'file_id': 'clip'}, caption='Too dark')
        until(lambda: self.mac.rows("SELECT state FROM mail WHERE box='owner'") == [('closed',)])
        until(lambda: '\u2713 Too dark' in message.get('text', '') and 'reply_markup' not in message)
        text = self.woken(self.mac.hook(A))
        self.assertIn('sender ID verified on win', text)
        self.assertIn('the router failed', text)
        self.assertIn('About your message "Which roof?"', text)
        self.assertIn('Too dark', text)
        self.assertEqual(Path(text.split('[Attached file: ')[1].split(']')[0]).read_bytes(), b'video-data')
        self.mac.cli(A, 'ask', 'Again?', '--option', 'a', '--option', 'b')
        self.shown('Again?', WIN)
        self.settled()
        (self.mac.home / 'agents.json').write_text('[]', encoding='utf-8')
        with contextlib.closing(sqlite3.connect(self.mac.home / 'bridge.db', timeout=30)) as db:
            db.execute('UPDATE sessions SET seen=0')
            db.commit()
        self.telegram.files['clip2'] = b'video-data-2'
        self.telegram.person(OWNER, bot=WIN, video={'file_id': 'clip2'}, caption='No session')
        until(lambda: any('no session mac/aaa1' in item for item in self.texts(OWNER)))
        until(lambda: self.win.rows("SELECT COUNT(*) FROM outbox") == [(0,)])
        self.assertEqual(self.win.rows("SELECT COUNT(*) FROM mail WHERE box='out' AND state='failed'"), [(1,)])

    def test_script_post_reaches_front_and_handles_reply(self):
        self.start()
        self.mac.cli(A, 'tell', 'Session ready')
        self.shown('Session ready', WIN)
        self.settled()
        self.mac.cli(None, 'tell', 'Nightly build done')
        message = self.shown('Nightly build done', WIN)
        self.settled()
        self.assertTrue(message['text'].startswith('\u2705 session \u00b7 mac/script'))
        self.assertEqual({item['from']['id'] for item in self.telegram.chats[OWNER].values()}, {WIN})
        self.telegram.person(OWNER, 'Thanks script', bot=WIN, reply_to_message=message)
        self.shown('mac/script is not a session', WIN)
        self.assertEqual(self.win.rows("SELECT COUNT(*) FROM mail WHERE box='out'"), [(0,)])
        hook = self.listen(self.mac, A)
        self.telegram.person(OWNER, 'Still here', bot=WIN)
        self.assertIn('Still here', self.woken(hook))


class Failures(Case):
    extra = {'unread_after': 1}

    def test_unread_message_is_reported_once(self):
        self.start()
        own = self.listen(self.mac, A)
        self.mac.cli(A, 'send', 'mac/bbb2', 'Hello?')
        self.assertIn('is still unread', self.woken(own))
        self.assertEqual(self.mac.rows("SELECT warned FROM mail WHERE box='out'"), [(1,)])

    def test_rate_limit_is_waited_out(self):
        self.telegram.failures.append(('sendMessage', (429, {'ok': False, 'description': 'Too Many Requests',
                                                             'parameters': {'retry_after': 1}})))
        self.mac.start()
        self.mac.cli(A, 'tell', 'Ready')
        until(lambda: any('Ready' in text for text in self.texts(OWNER)))

    def test_refused_post_is_reported(self):
        self.telegram.failures.append(('sendMessage', (403, {'ok': False, 'description': 'bot was kicked'})))
        self.mac.start()
        own = self.listen(self.mac, A)
        self.mac.cli(A, 'tell', 'Ready')
        self.assertIn('did not reach the owner: 403 bot was kicked', self.woken(own))
        log = (self.mac.home / 'bridge.log').read_text()
        self.assertNotIn('token-mac', log)


class Processes(Case):
    def test_waiters(self):
        self.mac.start()
        until(lambda: (self.mac.home / 'run.lock').exists())
        old = self.listen(self.mac, A)
        new = self.listen(self.mac, A)
        self.assertEqual(old.wait(10), 0)
        self.assertIsNone(new.poll())
        self.assertEqual(self.mac.hook(B, cwd='/x/worker/12').wait(20), 0)
        for mark in ('0', ''):                                          # `claude -p` does not finish while a hook waits
            self.assertEqual(self.mac.hook(B, CLAUDE_CODE_SESSION_ATTENDED=mark).wait(20), 0)
        gone = subprocess.Popen([sys.executable, '-c', ''])
        gone.wait()
        self.assertEqual(self.mac.hook(B, CLAUDE_PID=str(gone.pid)).wait(20), 0)

    def test_one_background_process(self):
        child = self.mac.start()
        until(lambda: 'running' in self.mac.cli(None, 'status', ok=None))
        self.assertIn('Already running', self.mac.cli(None, 'run'))
        bridge = load()
        bridge.HOME = self.mac.home
        bridge.stop_background()
        self.assertEqual(child.wait(10), 0)
        self.assertFalse((self.mac.home / 'stop').exists())


class Install(Case):
    def setup_program(self, home, **env):
        texts = Path(self.root.name) / 'texts.json'
        texts.write_text(json.dumps({'ready': 'Po\u0142\u0105czono'}), encoding='utf-8')
        return subprocess.Popen([sys.executable, str(BRIDGE), 'setup', '--machine', 'mac', '--api', self.telegram.base,
                                 '--token-env', 'SETUP_TOKEN', '--files-only', '--texts', str(texts)],
                                env={**self.mac.env(), 'SESSION_BRIDGE_HOME': str(home), **env}, stdout=subprocess.PIPE)

    def code(self, child):
        for line in iter(child.stdout.readline, b''):
            if b'?start=' in line:
                return line.decode().strip().split('?start=')[1]

    def test_setup_needs_a_token_and_start(self):
        home = Path(self.root.name) / 'new'
        child = self.setup_program(home, SETUP_TOKEN='token-mac')
        self.code(child)
        child.kill()                                                    # interrupted: the bot is remembered
        child.communicate()
        child = self.setup_program(home)
        code = self.code(child)
        self.telegram.person(STRANGER, '/start guess', bot=MAC)
        with self.telegram.lock:
            self.telegram.update('token-mac', message={'chat': {'id': -1, 'type': 'group'}, 'from': {'id': STRANGER},
                                                       'text': f'/start {code}'})
        self.telegram.person(OWNER, f'/start {code}', bot=MAC)
        output = child.communicate(timeout=60)[0].decode()
        self.assertEqual(child.returncode, 0, output)
        self.assertNotIn('token-mac', output)
        self.assertEqual(self.texts(OWNER), ['Po\u0142\u0105czono'])
        conf = json.loads((home / 'config.json').read_text())
        self.assertEqual((conf['owner'], conf['peers']), (OWNER, {}))
        self.assertIn((MAC, 'setMySettings', {'can_communicate_with_bots': True}), self.telegram.calls)
        if os.name != 'nt':
            self.assertEqual((home / 'token').stat().st_mode & 0o777, 0o600)

    def test_invited_machine_needs_one_command(self):
        self.mac.conf['peers'] = {}
        (self.mac.home / 'config.json').write_text(json.dumps(self.mac.conf), encoding='utf-8')
        self.telegram.silent.add(WIN)
        self.mac.start()
        invite = ('invite', '--machine', 'win', '--source')
        self.assertIn('another version', self.mac.cli(None, *invite, Path(__file__).as_uri(), ok=False))
        self.assertIn(f'https://t.me/newbot/bot{MAC}/factory_win_', self.mac.cli(None, *invite, BRIDGE.as_uri()))
        with self.telegram.lock:
            for person, bot in ((STRANGER, ROGUE), (OWNER, WIN)):
                self.telegram.update('token-mac', managed_bot={'user': {'id': person},
                                                               'bot': {'id': bot, 'username': f'bot{bot}'}})
        lines = lambda: [text.split('<pre>')[1].split('</pre>')[0] for text in self.texts(OWNER) if '<pre>' in text]
        first = until(lines)
        self.assertIn('old one no longer works', self.mac.cli(None, *invite, BRIDGE.as_uri()))
        line, = lines()                                                 # the first command is gone from the chat
        self.assertNotEqual([line], first)
        home = Path(self.root.name) / 'new-win'
        child = subprocess.Popen([sys.executable, str(BRIDGE), *line.split(';python b.py ')[1].split(), '--api', self.telegram.base,
                                  '--files-only'], env={**self.win.env(), 'SESSION_BRIDGE_HOME': str(home)}, stdout=subprocess.PIPE)
        for printed in iter(child.stdout.readline, b''):
            if b'?start' in printed:
                break
        self.telegram.person(STRANGER, '/start', bot=WIN)
        self.telegram.silent.add(WIN)
        self.assertIsNone(child.poll())
        self.telegram.person(OWNER, '/start', bot=WIN)
        self.assertEqual(child.wait(60), 0)
        self.win.home = home                                            # the new installation takes over
        shutil.copytree(Path(self.root.name) / 'win', home, dirs_exist_ok=True,
                        ignore=shutil.ignore_patterns('config.json', 'token', 'bridge.py', 'bridge.db*'))
        conf = json.loads((home / 'config.json').read_text())
        conf.update(claude=self.win.conf['claude'], poll=1)
        (home / 'config.json').write_text(json.dumps(conf), encoding='utf-8')
        self.win.start()
        until(lambda: any('"win" is connected' in text for text in self.texts(OWNER)))
        self.assertFalse(any('<pre>' in text for text in self.texts(OWNER)))   # the command held a token
        own, other = self.listen(self.mac, A), self.listen(self.win, C)
        self.mac.cli(A, 'send', 'win/ccc3', 'Hello', '--kind', 'ask')
        self.win.cli(C, 'reply', self.woken(other).split()[1], 'Hi')
        self.assertIn('Hi', self.woken(own))

    def test_invite_keeps_front_and_route_while_running(self):
        self.mac.conf['peers'] = {'hub': {'id': ROGUE, 'bot': f'bot{ROGUE}'}}
        (self.mac.home / 'config.json').write_text(json.dumps(self.mac.conf), encoding='utf-8')
        self.mac.start()
        until(lambda: (self.mac.home / 'bridge.db').exists() and self.mac.rows("SELECT v FROM kv WHERE k='polled'"))
        self.mac.cli(None, 'front', 'hub')
        self.mac.cli(None, 'route', self.mac.stub('router', 'print("{}")'))
        self.mac.cli(None, 'invite', '--machine', 'win', '--source', BRIDGE.as_uri())
        with self.telegram.lock:
            self.telegram.update('token-mac', managed_bot={'user': {'id': OWNER},
                                                           'bot': {'id': WIN, 'username': f'bot{WIN}'}})
        until(lambda: any('<pre>' in text for text in self.texts(OWNER)))
        conf = json.loads((self.mac.home / 'config.json').read_text(encoding='utf-8'))
        self.assertEqual((conf.get('front'), sorted(conf['peers'])), ('hub', ['hub', 'win']))
        self.assertIn('route', conf)
        self.assertTrue(Path(conf['route']['command'][0]).is_absolute())
        self.win.start()
        hook = self.listen(self.win, C)
        self.telegram.person(OWNER, 'win/ccc3 still connected', bot=MAC)
        self.assertIn('still connected', self.woken(hook))

    def test_copied_token(self):
        good, bad = '123456789:' + 'g' * 35, '123456789:' + 'b' * 35
        copies = iter(['', 'note', f'Use this token: {bad}', bad, f'Done! Congratulations.\n{good}\nKeep it safe'])
        asked = []
        found = load().copied_token(lambda: next(copies), lambda token: asked.append(token) or token == good, pause=0)
        self.assertEqual((found, asked), ((good, True), [bad, good]))

    def test_hooks_keep_other_settings(self):
        bridge = load()
        mine = {'hooks': [{'type': 'command', 'command': 'python', 'args': ['/old/bridge.py', 'hook']}]}
        other = {'matcher': 'startup', 'hooks': [{'type': 'command', 'command': 'date'}]}
        before = {'model': 'x', 'hooks': {'SessionStart': [other, mine], 'PreToolUse': [other]}}
        entry = {'type': 'command', 'command': 'python', 'args': ['/new/bridge.py', 'hook']}
        after = bridge.hooks_with(json.loads(json.dumps(before)), entry)
        self.assertEqual(after['hooks']['SessionStart'], [other, {'hooks': [entry]}])
        self.assertEqual(after['hooks']['Stop'], [{'hooks': [entry]}])
        removed = bridge.hooks_with(after, None)
        self.assertEqual(removed, {'model': 'x', 'hooks': {'SessionStart': [other], 'PreToolUse': [other]}})
        self.assertEqual(bridge.hooks_with(bridge.hooks_with({}, entry), None), {})

    def test_sidecar_config_keeps_other_settings(self):
        bridge = load()
        bridge.HOME = self.mac.home
        old_cfg, old_app = os.environ.get('ANTIGRAVITY_CONFIG_DIR'), os.environ.get('ANTIGRAVITY_APP_DATA_DIR')
        cfg_dir = Path(self.root.name) / 'ag-config'
        app_dir = Path(self.root.name) / 'ag-app'
        os.environ['ANTIGRAVITY_CONFIG_DIR'] = str(cfg_dir)
        os.environ['ANTIGRAVITY_APP_DATA_DIR'] = str(app_dir)
        try:
            bridge.write_sidecar(True)
            self.assertFalse(cfg_dir.exists())                          # untouched when Antigravity is absent
            cfg_dir.mkdir()
            cfg_path = cfg_dir / 'config.json'
            before = {
                'plugins': {'swarm': {'enabled': True}},
                'sidecars': {'swarm/swarm_board': {'projectId': 'p1'}, 'session-bridge': {'projectId': 'p2'}},
                'userSettings': {'remoteControlEnabled': True},
            }
            cfg_path.write_text(json.dumps(before), encoding='utf-8')
            bridge.write_sidecar(True)
            manifest = json.loads((cfg_dir / 'sidecars' / 'session-bridge' / 'sidecar.json').read_text(encoding='utf-8'))
            self.assertEqual(manifest['args'], [str(self.mac.home / 'bridge.py'), 'sidecar'])
            self.assertEqual(manifest['env'], {'SESSION_BRIDGE_HOME': str(self.mac.home)})
            after = json.loads(cfg_path.read_text(encoding='utf-8'))
            self.assertEqual(after['plugins'], before['plugins'])
            self.assertEqual(after['userSettings'], before['userSettings'])
            self.assertEqual(after['sidecars']['swarm/swarm_board'], {'projectId': 'p1'})
            self.assertEqual(after['sidecars']['session-bridge'], {'projectId': 'p2', 'enabled': True})
            self.assertTrue(list(cfg_dir.glob('config.json.bak-session-bridge-*')))
            bridge.write_sidecar(False)
            self.assertFalse((cfg_dir / 'sidecars' / 'session-bridge').exists())
            removed = json.loads(cfg_path.read_text(encoding='utf-8'))
            self.assertNotIn('session-bridge', removed['sidecars'])
            self.assertEqual(removed['sidecars']['swarm/swarm_board'], {'projectId': 'p1'})
            self.assertEqual(removed['userSettings'], before['userSettings'])
        finally:
            for key, value in (('ANTIGRAVITY_CONFIG_DIR', old_cfg), ('ANTIGRAVITY_APP_DATA_DIR', old_app)):
                if value is None:
                    os.environ.pop(key, None)
                else:
                    os.environ[key] = value


if __name__ == '__main__':
    unittest.main()
