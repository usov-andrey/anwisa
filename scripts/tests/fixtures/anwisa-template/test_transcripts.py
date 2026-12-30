"""Fixture acceptance through rendered entry points; never reads the owner's transcripts."""
import importlib.util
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

ROOT = Path(sys.argv.pop(1)) / 'scripts/anwisa/mac'
FIXTURES = Path(__file__).parent / 'transcripts'
INSTALLED_PYTHON = '/usr/bin/python3' if Path('/usr/bin/python3').exists() else sys.executable
# Made-up accounts; the template has no built-in owner or reviewer.
OWNER_ARGS = ['--trusted-author', 'owner-login', '--trusted-author', 'reviewer-login', '--reviewer-login', 'reviewer-login']


class Transcripts(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.base = Path(self.temp.name)
        self.home = self.base / 'home'
        self.home.mkdir()
        self.install = self.base / 'install'
        profile = self.base / 'profile'
        profile.mkdir()
        (profile / 'anwisa-profile.json').write_text(json.dumps({'hooks': {
            'transcript_calls': ['calls.json'], 'session_commands': ['commands.json']}}))
        (profile / 'calls.json').write_text(json.dumps({
            'commands': [{'kind': 'build', 'pattern': r'\bbuild-example\.ps1[ \t]+-Verify\b', 'command': 'build-example.ps1'},
                         {'kind': 'open', 'pattern': r'\bopen-example\.ps1\b', 'command': 'open-example.ps1'}],
            'tool_calls': [{'kind': 'preview', 'tool': 'start_preview', 'arguments': {'ready': True},
                            'command': 'start_preview(ready=true)'}]}))
        (profile / 'commands.json').write_text(json.dumps({'processes': ['ExampleTool']}))
        self.call([sys.executable, '-B', str(ROOT / 'render.py'), '--repo', 'owner/game',
                   '--dir', str(self.install), '--name', 'game', '--slots', '1',
                   '--profile-dir', str(profile), '--output', str(self.install), *OWNER_ARGS])
        # Transcript tests replace the unrelated WIP binary boundary.
        (self.install / 'bin').mkdir()
        binary = self.install / 'bin/sortie'
        binary.write_text('#!/bin/sh\necho "wip: fixture"\n')
        binary.chmod(0o755)
        # Report fixtures have no process-cost receipts and must never query live GitHub.
        bin_dir = self.base / 'bin'
        bin_dir.mkdir()
        gh = bin_dir / 'gh'
        gh.write_text('#!' + sys.executable + '\nprint("[]")\n')
        gh.chmod(0o755)
        self.env = dict(os.environ, HOME=str(self.home),
                        PATH=str(bin_dir) + os.pathsep + os.environ['PATH'])
        self.use_install(self.install)

    def use_install(self, install):
        """Point the fixtures, the database and the reader at one rendered install."""
        self.install = install
        self.workspace = install / 'repo/.claude/worktrees/42'
        self.workspace.mkdir(parents=True, exist_ok=True)
        spec = importlib.util.spec_from_file_location('reader', install / 'transcripts.py')
        self.reader = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(self.reader)

    def render_generic(self, profile=None):
        install = self.base / ('generic-' + profile.name if profile else 'generic')
        self.call([sys.executable, '-B', str(ROOT / 'render.py'), '--repo', 'owner/tool', '--dir', str(install),
                   '--name', 'tool', '--slots', '1', '--output', str(install),
                   *OWNER_ARGS,
                   *(['--profile-dir', str(profile)] if profile else [])])
        return install

    def call(self, args, **kwargs):
        proc = subprocess.run(args, capture_output=True, text=True, timeout=30, **kwargs)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertNotIn('SYNTHETIC_SECRET', proc.stdout + proc.stderr)
        return proc.stdout

    def health_processes(self, roots='500', child=None):
        # Replace OS inventory commands, not the installed status entry point or reader.
        # 42 is a grandchild of this install; 1068 is a reused launchd child;
        # 43 belongs to another install. Include a broken cycle to bound the walk.
        bin_dir = self.base / 'bin'
        pattern = str(self.install / 'bin/sortie') + ' --log-format json .*' + str(self.install / 'WORKFLOW.md')
        pgrep = bin_dir / 'pgrep'
        pgrep.write_text('#!' + sys.executable + '\nimport sys\n'
                         'if sys.argv[1:] == ' + repr(['-f', pattern]) + ':\n'
                         '    print(' + repr(roots) + ')\n')
        pgrep.chmod(0o755)
        ps = bin_dir / 'ps'
        ps.write_text('#!/bin/sh\ncat <<\'PROCESSES\'\n'
                      '1 0 launchd\n500 1 sortie\n501 500 wrapper\n502 501 agent\n'
                      '71099 1 appplaceholdersyncd\n600 1 sortie\n602 600 agent\n'
                      '700 701 agent\n701 700 wrapper\n' + (f'503 502 /Applications/Tool.app/{child}\n' if child else '') +
                      'PROCESSES\n')
        ps.chmod(0o755)

    def fixture(self, agent, kind):
        encoded = ''.join(c if c.isascii() and c.isalnum() else '-' for c in str(self.workspace))
        if agent == 'codex':
            path = self.home / '.codex/sessions/2026/10/23/rollout-00000000-0000-4000-8000-000000000042.jsonl'
        elif agent == 'agent-client-protocol':
            path = (self.home / '.gemini/antigravity-cli/brain/00000000-0000-4000-8000-000000000042' /
                    '.system_generated/logs/transcript.jsonl')
        else:
            path = self.home / '.claude/projects' / encoded / '00000000-0000-4000-8000-000000000042.jsonl'
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text((FIXTURES / f'{agent}-{kind}.jsonl').read_text().replace('WORKSPACE', str(self.workspace)))
        return path

    def run_record(self, agent, role='implement'):
        run = dict(identifier='42', agent_adapter=agent, workspace=str(self.workspace), rule_name=role,
                   started_at='2026-10-23T10:00:00Z', completed_at='2026-10-23T10:06:00Z')
        if agent == 'agent-client-protocol':
            run['session_id'] = '00000000-0000-4000-8000-000000000042'
        return run

    def test_antigravity_needs_the_session_id(self):
        self.fixture('agent-client-protocol', 'active')
        run = self.run_record('agent-client-protocol')
        self.assertEqual(self.reader.for_run(run, self.home)[0]['tools'], 3)
        for session in ('', '00000000-0000-4000-8000-000000000043', '../42'):
            self.assertEqual(self.reader.for_run(dict(run, session_id=session), self.home), [], session)

    def test_rows_migrated_from_before_session_ids_are_reported(self):
        # Sortie 1.33 adds run_history.session_id to older rows as NULL.
        today = datetime.now(timezone.utc).strftime('%Y-%m-%d')
        for agent, found in (('codex', 'sessions=1 tools=3 finished=1'), ('claude-code', 'sessions=1 tools=3 finished=1'),
                             ('agent-client-protocol', 'unknown')):
            with self.subTest(agent=agent):
                path = self.fixture(agent, 'active')
                path.write_text(path.read_text().replace('2026-10-23', today))
                self.database(dict(self.run_record(agent), session_id=None, started_at=today + 'T10:00:00Z',
                                   completed_at=today + 'T10:06:00Z'))
                report = self.call([INSTALLED_PYTHON, '-I', str(self.install / 'runs-report.py'),
                                    'game=' + str(self.install), '--until', today + 'T12:00:00Z'], env=self.env)
                self.assertIn(f'| {agent} | {found} |', report)

    def database(self, run):
        path = self.install / 'sortie.db'
        path.unlink(missing_ok=True)
        con = sqlite3.connect(path)
        extra = dict(configured_model='model', configured_effort='high', status='succeeded', error='',
                     input_tokens=100, cache_read_tokens=80, output_tokens=5, total_tokens=105,
                     tokens_measured=1, unaccounted_turns=0)
        runs = run if isinstance(run, list) else [run]
        data = dict(runs[0], **extra)
        con.execute('create table run_history (' + ','.join(data) + ')')
        for run in runs:
            con.execute('insert into run_history values (' + ','.join('?' for _ in data) + ')',
                        list(dict(run, **extra).values()))
        con.execute('create table session_metadata (issue_id, session_id, agent_pid)')
        con.commit()
        con.close()

    def test_parity_for_active_quiet_finished_and_swapped_roles(self):
        for kind in ('active', 'quiet', 'finished'):
            records = []
            for agent in ('codex', 'claude-code', 'agent-client-protocol'):
                path = self.fixture(agent, kind)
                direct = self.reader.read_transcript(path, agent)
                self.assertEqual(direct['finished'], kind == 'finished')
                rec = self.reader.for_run(self.run_record(agent), self.home)[0]
                self.assertEqual((rec['build'], rec['open'], rec['preview'], rec['tools']),
                                 (1, 1, 1, 3) if kind == 'active' else (0, 0, 0, 0))
                self.assertNotIn('SYNTHETIC_SECRET', json.dumps(rec))
                records.append({k: v for k, v in rec.items() if k != 'agent'})
                # The same adapter may implement, review, decide or audit.
                for role in ('implement', 'review', 'decide', 'audit'):
                    self.assertEqual(self.reader.for_run(self.run_record(agent, role), self.home)[0]['role'], role)
            self.assertEqual(records[0], records[1])
            self.assertEqual(records[0], records[2])

    def test_installed_run_report_reads_actual_adapter_and_keeps_tokens(self):
        reports = []
        today = datetime.now(timezone.utc).strftime('%Y-%m-%d')
        # Compare adapters over one fixed window, independent of command duration or time of day.
        until = today + 'T12:00:00Z'
        for agent in ('codex', 'claude-code', 'agent-client-protocol'):
            self.fixture(agent, 'active')
            run = self.run_record(agent)
            # Keep both fixtures in the same 24-hour report window.
            run.update(started_at=today + 'T10:00:00.123456789Z', completed_at=today + 'T10:06:00.123456789Z')
            path = self.fixture(agent, 'active')
            path.write_text(path.read_text().replace('2026-10-23', today))
            self.database(run)
            text = self.call([INSTALLED_PYTHON, '-I', str(self.install / 'runs-report.py'),
                              'game=' + str(self.install), '--until', until], env=self.env)
            self.assertIn(f'| {agent} | sessions=1 tools=3 finished=1 |', text)
            reports.append(text.replace(agent, 'AGENT'))
        self.assertEqual(*reports)

    def test_live_health_uses_minted_id_and_omits_dead_or_unrelated_pids(self):
        self.health_processes()
        outputs = []
        boundary_outputs = []
        for offset, agent in enumerate(('codex', 'claude-code', 'agent-client-protocol')):
            # Remove the other adapter's same-id fixture: live ids select one transcript.
            for path in self.home.rglob('*.jsonl'):
                path.unlink()
            path = self.fixture(agent, 'quiet')
            # Different start minutes expose accidental age equality without waiting
            # for a wall-clock boundary. Keep the real installed health path.
            events = [json.loads(line) for line in path.read_text().splitlines()]
            field = 'created_at' if agent == 'agent-client-protocol' else 'timestamp'
            for event in events:
                event[field] = (self.reader.timestamp(event[field]) - timedelta(minutes=offset)).isoformat()
            path.write_text(''.join(json.dumps(event) + '\n' for event in events))
            start = self.reader.timestamp(events[0][field])
            self.database(self.run_record(agent))
            with sqlite3.connect(self.install / 'sortie.db') as con:
                con.execute('insert into session_metadata values (?,?,?)', ('42', '00000000-0000-4000-8000-000000000042', '502'))
                con.execute('insert into session_metadata values (?,?,?)', ('99', 'not-present', '99999999'))
                con.executemany('insert into session_metadata values (?,?,?)', [
                    ('1068', 'ended', '71099'), ('43', 'other-install', '602'),
                    ('44', 'cycle', '700'), ('45', 'invalid', 'not-a-pid')])
            driver = self.install / 'health-driver.sh'
            driver.write_text('''#!/bin/bash
gh() { return 0; }
pgrep() { return 1; }
sqlite3() { return 0; }
export -f gh pgrep sqlite3
source "$(dirname "$0")/check-extra.sh"
''')
            before = datetime.now(timezone.utc)
            text = self.call(['bash', str(driver)], env=self.env)
            after = datetime.now(timezone.utc)
            status = re.search(r'^sessions: #42 (\d+)m log (\d+m|-)! agent=' + re.escape(agent) + r' tools=0$',
                               text, re.MULTILINE)
            self.assertIsNotNone(status, text)
            # Validate the displayed age against this invocation's time interval,
            # rather than demanding that two subprocesses read the same minute.
            age = int(status[1])
            self.assertGreaterEqual(age, max(0, int((before - start).total_seconds() / 60)))
            self.assertLessEqual(age, max(0, int((after - start).total_seconds() / 60)))
            self.assertIn('#42', text)
            self.assertIn(f'agent={agent} tools=0', text)
            self.assertNotIn('#99', text)
            for issue in ('1068', '43', '44', '45'):
                self.assertNotIn('#' + issue, text)
            # Log freshness also uses the wall clock and may include /tmp logs.
            # Preserve the session id, command state, hang marker and tool count.
            stable = text[:status.start(1)] + 'AGE' + text[status.end(1):status.start(2)] + 'FRESHNESS' + text[status.end(2):]
            outputs.append(stable.replace(agent, 'AGENT'))
            # Replay the installed Python entry point across a minute boundary without
            # sleeping or adding a production clock flag. Keep -I and the real reader.
            boundary = self.call([INSTALLED_PYTHON, '-I', '-c', '''
import runpy
import sys
from datetime import datetime
from unittest.mock import patch
now = datetime.fromisoformat(sys.argv.pop(1))
class Clock(datetime):
    @classmethod
    def now(cls, tz=None):
        return now.astimezone(tz)
sys.argv = sys.argv[1:]
with patch('datetime.datetime', Clock):
    runpy.run_path(sys.argv[0], run_name='__main__')
''', f'2026-10-24T14:17:0{offset}+00:00',
                str(self.install / 'session-status.py'), str(self.install)], env=self.env)
            self.assertIn(f'#42 {1696 + offset + bool(offset)}m', boundary)
            self.assertIn(f'agent={agent} tools=0', boundary)
            for issue in ('99', '1068', '43', '44', '45'):
                self.assertNotIn('#' + issue, boundary)
            boundary_outputs.append(re.sub(r'(#42 | log )\d+m\b', r'\1MINUTES',
                                           boundary.replace(agent, 'AGENT')))
        self.assertEqual(*outputs)
        self.assertEqual(*boundary_outputs)
        self.health_processes(roots='')
        text = self.call([INSTALLED_PYTHON, '-I', str(self.install / 'session-status.py'), str(self.install)], env=self.env)
        self.assertEqual(text.strip(), 'sessions: none')

    def test_continued_session_is_bounded_per_run_in_reports(self):
        today = datetime.now(timezone.utc).strftime('%Y-%m-%d')
        for agent in ('codex', 'claude-code'):
            with self.subTest(agent=agent):
                path = self.fixture(agent, 'active')
                rows = [json.loads(line) for line in path.read_text().splitlines() if line.startswith('{')]
                # One session is resumed by a second run, then used again later.
                times = ('10:00:01', '10:01:00', '10:04:00', '10:05:00', '10:05:10', '10:06:00')
                for row, time in zip(rows, times):
                    row['timestamp'] = today + 'T' + time + 'Z'
                if agent == 'codex':
                    rows[-1] = dict(timestamp=today + 'T10:06:00Z', type='event_msg',
                                    payload=dict(type='task_complete', last_agent_message='SYNTHETIC_SECRET'))
                else:
                    rows[-1]['message']['stop_reason'] = 'end_turn'
                future = json.loads(json.dumps(rows[2]))
                future['timestamp'] = today + 'T10:08:00Z'
                untimed = json.loads(json.dumps(rows[2]))
                untimed.pop('timestamp')
                for row, call_id in ((future, 'future'), (untimed, 'untimed')):
                    if agent == 'codex':
                        row['payload']['call_id'] = call_id
                    else:
                        row['message']['content'][0]['id'] = call_id
                path.write_text('\n'.join(json.dumps(row) for row in rows + [future, untimed]) + '\n')
                first = self.run_record(agent)
                first.update(started_at=today + 'T10:00:00Z', completed_at=today + 'T10:02:00Z')
                second = dict(first, started_at=today + 'T10:03:00Z', completed_at=today + 'T10:06:00Z')
                cache = {}
                for exact_id in (False, True):
                    runs = [dict(r) for r in (first, second)]
                    if exact_id:
                        for run in runs:
                            run['session_id'] = '00000000-0000-4000-8000-000000000042'
                    matches = [self.reader.for_run(r, self.home, cache) for r in runs]
                    self.assertEqual([len(m) for m in matches], [1, 1])
                    records = [m[0] for m in matches]
                    a, b = records
                    self.assertEqual((a['tools'], a['build'], a['open'], a['preview']), (1, 1, 0, 0))
                    self.assertEqual((b['tools'], b['build'], b['open'], b['preview']), (2, 0, 1, 1))
                    self.assertEqual((a['start'], a['end']), (today + 'T10:00:01Z', today + 'T10:01:00Z'))
                    self.assertEqual((b['start'], b['end']), (today + 'T10:04:00Z', today + 'T10:06:00Z'))
                    self.assertEqual([c['ts'] for c in a['calls']], [today + 'T10:01:00Z'])
                    self.assertEqual([c['ts'] for c in b['calls']], [today + 'T10:04:00Z', today + 'T10:05:00Z'])
                    self.assertTrue(a['finished'] and b['finished'])
                    self.assertEqual(self.reader.for_run(runs[0], self.home, cache), [a])
                    # A live continuation must not inherit an earlier completion event.
                    active = dict(runs[0], session_id=a['session'], started_at=today + 'T10:07:00Z', completed_at='')
                    live = self.reader.for_run(active, self.home, cache)[0]
                    self.assertEqual(live['tools'], 1)
                    self.assertFalse(live['finished'])
                    # No events in the gap, even with the exact id, means unknown.
                    gap = dict(active, started_at=today + 'T10:02:00Z', completed_at=today + 'T10:03:00Z')
                    self.assertEqual(self.reader.for_run(gap, self.home, cache), [])
                    self.database(runs)
                    report = self.call([INSTALLED_PYTHON, '-I', str(self.install / 'runs-report.py'),
                                        'game=' + str(self.install), '--until', today + 'T12:00:00Z'], env=self.env)
                    self.assertIn(f'| {agent} | sessions=1 tools=1 finished=1 |', report)
                    self.assertIn(f'| {agent} | sessions=1 tools=2 finished=1 |', report)

    def test_profile_supplies_counted_calls_and_a_generic_install_counts_none(self):
        """Call kinds come from the external profile's transcript_calls; a generic install counts tools only."""
        self.assertEqual(self.reader.KINDS, ['build', 'open', 'preview'])
        self.use_install(self.render_generic())
        self.assertEqual(self.reader.KINDS, [])
        for agent in ('codex', 'claude-code'):
            with self.subTest(agent=agent):
                self.fixture(agent, 'active')
                rec = self.reader.for_run(self.run_record(agent), self.home)[0]
                self.assertEqual((rec['tools'], rec['calls']), (3, []))
                self.assertFalse({'build', 'open', 'preview'} & set(rec), rec)
        self.assertEqual(self.reader.counted_calls('Bash', {'command': 'pwsh -File build-example.ps1 -Verify'}), [])
        self.assertEqual(self.reader.counted_calls('mcp__preview__start_preview', {'ready': True}), [])

    def test_profile_process_is_a_running_command_only_in_its_install(self):
        """The profile adds its own running command; generic ones stay."""
        active = 'ExampleTool'
        profiled, generic = self.install, self.render_generic()
        for install, child, running in ((profiled, active, True), (generic, active, False), (generic, 'pwsh', True),
                                        (profiled, 'pwsh', True), (profiled, active + 'Helper', False)):
            with self.subTest(install=install.name, child=child):
                self.assertRegex(self.session_line(install, child), r'^sessions: #42 \d+m' + (' cmd' if running else '') + ' log ')

    def session_line(self, install, child):
        """The installed status entry point's line for session 42, whose agent runs child."""
        self.use_install(install)
        for path in self.home.rglob('*.jsonl'):
            path.unlink()
        self.fixture('claude-code', 'quiet')
        self.database(self.run_record('claude-code'))
        con = sqlite3.connect(install / 'sortie.db')
        con.execute('insert into session_metadata values (?,?,?)',
                    ('42', '00000000-0000-4000-8000-000000000042', '502'))
        con.commit()
        con.close()
        self.health_processes(child=child)
        return self.call([INSTALLED_PYTHON, '-I', str(install / 'session-status.py'), str(install)], env=self.env)

    def test_any_profile_declaration_counts_on_its_own(self):
        """A direct tool call counts without a code tool, and process patterns never combine into one."""
        profile = self.base / 'fixture-profile'
        (profile / 'fragments').mkdir(parents=True)
        (profile / 'anwisa-profile.json').write_text(json.dumps({'hooks': {
            'transcript_calls': ['fragments/calls.json'], 'session_commands': ['fragments/commands.json']}}))
        (profile / 'fragments/calls.json').write_text(json.dumps({'tool_calls': [
            {'kind': 'build', 'tool': 'build_project', 'arguments': {'ready': True}, 'command': 'build_project(ready=true)'}]}))
        (profile / 'fragments/commands.json').write_text(json.dumps({'processes': ['(?P<worker>example)', '(?P<worker>other)']}))
        install = self.render_generic(profile)
        self.use_install(install)
        self.assertEqual(self.reader.counted_calls('mcp__fixture__build_project', {'ready': True}),
                         [('build', 'build_project(ready=true)')])
        self.assertEqual(self.reader.counted_calls('mcp__fixture__build_project', '{"ready": true}'),
                         [('build', 'build_project(ready=true)')])
        for name, arguments in (('mcp__fixture__build_project', {'ready': False}),
                                ('mcp__fixture__rebuild_project', {'ready': True}), ('Bash', {'command': 'build_project'})):
            self.assertEqual(self.reader.counted_calls(name, arguments), [], name)
        for child, running in (('other', True), ('example', True), ('pwsh', True), ('another', False)):
            with self.subTest(child=child):
                self.assertRegex(self.session_line(install, child), r'^sessions: #42 \d+m' + (' cmd' if running else '') + ' log ')

    def test_missing_foreign_workspace_and_old_retry_do_not_match(self):
        run = self.run_record('claude-code')
        self.assertEqual(self.reader.for_run(run, self.home), [])
        path = self.fixture('claude-code', 'active')
        run['started_at'] = '2026-10-23T10:06:00Z'
        self.assertEqual(self.reader.for_run(run, self.home), [])
        run = self.run_record('claude-code')
        path.write_text(path.read_text().replace(str(self.workspace), '/other/workspace'))
        self.assertEqual(self.reader.for_run(run, self.home), [])
        run['agent_adapter'] = 'unknown'
        self.assertEqual(self.reader.for_run(run, self.home), [])
        self.assertEqual(self.reader.candidates(str(self.workspace), 'claude-code', self.home, '../secret'), [])
        self.database(self.run_record('codex'))
        self.health_processes()
        with sqlite3.connect(self.install / 'sortie.db') as con:
            con.execute('insert into session_metadata values (?,?,?)', ('42', 'missing', '502'))
        text = self.call([INSTALLED_PYTHON, '-I', str(self.install / 'session-status.py'), str(self.install)], env=self.env)
        self.assertIn('#42 age=unknown log - agent=unknown tools=unknown transcript=unknown', text)

    def test_repeated_claude_snapshots_and_noncommands_not_counted(self):
        path = self.fixture('claude-code', 'active')
        path.write_text(path.read_text() + path.read_text())
        rec = self.reader.read_transcript(path, 'claude-code')
        self.assertEqual(rec['tools'], 3)
        self.assertEqual(len(rec['calls']), 3)
        self.assertEqual(self.reader.counted_calls('Write', {'content': 'build-example.ps1'}), [])
        self.assertEqual(self.reader.counted_calls('mcp__preview__start_preview', {'ready': False}), [])
        self.assertEqual(self.reader.counted_calls('Bash', {'command': 'cat file', 'description': 'build-example.ps1'}), [])
        self.assertEqual(self.reader.counted_calls('exec', 'build-example.ps1\\nother-command -Verify'), [])
        # Identifiers are UUIDs, not arbitrary strings that might carry a credential.
        path.write_text(path.read_text().replace('00000000-0000-4000-8000-000000000042', 'SYNTHETIC_SECRET'))
        self.assertIsNone(self.reader.read_transcript(path, 'claude-code'))


if __name__ == '__main__':
    unittest.main()
