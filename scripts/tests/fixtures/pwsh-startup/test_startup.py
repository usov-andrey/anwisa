"""Exercise actual rendered launchers; no GitHub, credentials or shared profile writes."""
import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

REPO = Path(sys.argv.pop(1)).resolve()
MAC = REPO / 'scripts/anwisa/mac'
ERROR = ('Unhandled exception. System.IO.FileLoadException: The given assembly name was invalid.\n'
         '   at System.Reflection.AssemblyNameParser.Parse(ReadOnlySpan`1 name)\n')
KEYS = ('DOTNET_MultiCoreJitMinNumCpus', 'COMPlus_MultiCoreJitMinNumCpus')


class Startup(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.base = Path(self.tmp.name).resolve()
        self.env = {k: v for k, v in os.environ.items() if k not in KEYS}
        self.env['XDG_CACHE_HOME'] = str(self.base / 'cache')
        self.tools = self.base / 'bin'
        self.tools.mkdir()
        spec = importlib.util.spec_from_file_location('render', MAC / 'render.py')
        self.render = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(self.render)
        self.install = self.base / 'install'
        self.render.render(self.install, repo='owner/repo', directory=str(self.install),
                           name='install', slots=1,
                           trusted_authors=['owner-login', 'reviewer-login'], reviewer_login='reviewer-login')

    def call(self, args, **kwargs):
        return subprocess.run(list(map(str, args)), env=kwargs.pop('env', self.env),
                              capture_output=True, text=True, timeout=30, **kwargs)

    def executable(self, name, body):
        path = self.tools / name
        path.write_text('#!' + sys.executable + '\n' + body)
        path.chmod(0o755)
        return path

    @unittest.skipIf(os.name == 'nt', 'Mac pipeline uses the Unix XDG profile root')
    def test_torn_profile_through_rendered_pipeline(self):
        real_pwsh = shutil.which('pwsh')
        self.assertIsNotNone(real_pwsh, 'PowerShell is required')
        script = self.base / 'probe.ps1'
        script.write_text('Start-Sleep -Milliseconds 250\n')
        seed = self.call([real_pwsh, '-NoProfile', '-File', script])
        self.assertEqual(seed.returncode, 0, seed.stderr)
        profile = self.base / 'cache/powershell/StartupProfileData-NonInteractive'
        original = profile.read_bytes()
        self.assertIn(b'PublicKeyToken=', original)
        # A plain truncation is rejected safely on .NET 10. A torn name inside
        # surviving records (valid record lengths, invalid assembly syntax) aborts.
        truncated = original[:len(original) // 2]
        torn = original.replace(b'PublicKeyToken=', b'PublicKeyT!!!!!')[:-16]
        profile.write_bytes(truncated)
        raw = self.call([real_pwsh, '-NoProfile', '-File', script])
        self.assertEqual(raw.returncode, 0, raw.stderr)
        profile.write_bytes(torn)
        raw = self.call([real_pwsh, '-NoProfile', '-File', script])
        self.assertIn(raw.returncode, (-6, 134), raw.stderr)
        self.assertIn('System.IO.FileLoadException', raw.stderr)
        self.assertIn('System.Reflection.AssemblyNameParser.Parse', raw.stderr)
        script.write_text('"pipeline-ok"\n& (Get-Process -Id $PID).Path -NoProfile -Command "exit 0"\nexit $LASTEXITCODE\n')
        for data in (truncated, torn):
            profile.write_bytes(data)
            # Environment-only protection: this also covers absolute-path and
            # nested pwsh calls, which cannot be protected with a PATH shim.
            command = '. "$1/pipeline-env.sh"; exec "$2" -NoProfile -File "$3"'
            good = self.call(['/bin/sh', '-c', command, 'probe', self.install, real_pwsh, script])
            self.assertEqual(good.returncode, 0, good.stderr)
            self.assertIn('pipeline-ok', good.stdout)
            self.assertEqual(profile.read_bytes(), data, 'pipeline rewrote the shared-profile analogue')
            good = self.call([sys.executable, '-B', self.install / 'pwsh-startup.py',
                              '-NoProfile', '-File', script])
            self.assertEqual(good.returncode, 0, good.stderr)
            self.assertEqual(profile.read_bytes(), data)

    def test_rendered_environment_reaches_hooks_watchdog_and_agents(self):
        for relative in ('watchdog.sh', 'start-sortie.sh', 'hooks/before_run.sh',
                         'hooks/after_create.sh', 'hooks/reaction-triage.sh'):
            self.assertIn('/pipeline-env.sh"', (self.install / relative).read_text(), relative)
        # Sortie scrubs hook environments. Run the real before_run entry until
        # its first external command; the admission boundary sees the exports.
        self.executable('python3', 'import json, os\nprint(json.dumps({k:os.environ.get(k) for k in ' + repr(KEYS) + '}))\nraise SystemExit(75)\n')
        env = dict(self.env, PATH=str(self.tools) + os.pathsep + self.env['PATH'])
        hook = self.call(['/bin/sh', self.install / 'hooks/before_run.sh'], env=env)
        self.assertEqual(hook.returncode, 75, hook.stderr)
        self.assertEqual(json.loads(hook.stdout), dict.fromkeys(KEYS, 'ffffffff'))
        # The watchdog's actual check child inherits the same setting.
        check = self.install / 'check.sh'
        check.write_text('#!/bin/sh\n"' + str(self.tools / 'python3') + '"\nprintf "install: pid=alive last_tick=0 min\\n"\n')
        (self.install / 'watchdog-extra.sh').write_text('#!/bin/sh\nexit 0\n')
        result = self.call(['bash', self.install / 'watchdog.sh'], env=env)
        self.assertEqual(result.returncode, 0, result.stderr)
        status = (self.install / '.watchdog/status.md').read_text()
        self.assertIn(json.dumps(dict.fromkeys(KEYS, 'ffffffff')), status)
        settings = json.loads((self.install / 'claude-settings.json').read_text())
        self.assertEqual(settings['env'], dict.fromkeys(KEYS, 'ffffffff'))
        # Execute the rendered agent command with a substitute app-server binary.
        # It records both inherited env and Codex's explicit shell env override.
        self.executable('codex', 'import json, os, sys\nprint(json.dumps([sys.argv[1:], {k:os.environ.get(k) for k in ' + repr(KEYS) + '}]))\n')
        workflow = (self.install / 'WORKFLOW.md').read_text()
        # Sortie uses exec with argv; its command-string path splits whitespace
        # without interpreting shell quotes. Preserve the TOML quotes literally.
        command = json.loads(workflow.split('  command:', 1)[1].split('  max_concurrent_agents:', 1)[0])
        agent = self.call(command, env=env)
        self.assertEqual(agent.returncode, 0, agent.stderr)
        argv, inherited = json.loads(agent.stdout)
        self.assertEqual(inherited, dict.fromkeys(KEYS, 'ffffffff'))
        self.assertEqual(argv[-1], 'app-server')
        for key in KEYS:
            self.assertIn(key + '="ffffffff"', argv[1])
        for prompt in ('review.md',):
            self.assertIn('python3 -B "' + str(self.install / 'pwsh-startup.py') + '" --reviewer',
                          (self.install / 'prompts' / prompt).read_text())

    def retry_fixture(self, codes, error):
        state = self.base / 'attempts.json'
        state.write_text('[]')
        self.executable('pwsh', '''import json, os, pathlib, sys
p = pathlib.Path(os.environ['ATTEMPTS'])
calls = json.loads(p.read_text()); calls.append(sys.argv[1:]); p.write_text(json.dumps(calls))
codes = json.loads(os.environ['CODES']); code = codes[min(len(calls)-1, len(codes)-1)]
if code:
    sys.stderr.write(os.environ['STARTUP_ERROR'])
    sys.stderr.flush()
else:
    print('completed-once', flush=True)
os._exit(code)
''')
        env = dict(self.env, PATH=str(self.tools) + os.pathsep + self.env['PATH'],
                   ATTEMPTS=str(state), CODES=json.dumps(codes), STARTUP_ERROR=error)
        return state, env

    def test_reviewer_retry_preserves_arguments_and_final_failure(self):
        arguments = ['-Action', 'request-changes', '-BodyFile', 'a verdict with spaces.md', '-PR', '42']
        for codes, error, count, expected in (([134, 0], ERROR, 2, 0),
                ([134, 134, 0], ERROR, 2, 134), ([1, 0], ERROR, 1, 1),
                ([134, 0], 'ordinary abort\n', 1, 134), ([0], '', 1, 0)):
            with self.subTest(codes=codes, error=error):
                state, env = self.retry_fixture(codes, error)
                result = self.call(['/bin/sh', REPO / 'scripts/gh-reviewer.sh', *arguments], env=env)
                self.assertEqual(result.returncode, expected, result.stderr)
                calls = json.loads(state.read_text())
                self.assertEqual(len(calls), count)
                for call in calls:
                    self.assertEqual(call[:3], ['-NoProfile', '-File', str(REPO / 'scripts/gh-reviewer.ps1')])
                    self.assertEqual(call[3:], arguments)
                self.assertEqual(result.stdout.count('completed-once'), int(expected == 0))

    def test_rendered_reviewer_uses_controller_pinned_script(self):
        state, env = self.retry_fixture([134, 0], ERROR)
        result = self.call([sys.executable, '-B', self.install / 'pwsh-startup.py',
                            '--reviewer', '-Action', 'request-changes'], env=env)
        self.assertEqual(result.returncode, 0, result.stderr)
        expected = ['-NoProfile', '-File', str(self.install / 'anwisa/scripts/gh-reviewer.ps1'),
                    '-Action', 'request-changes']
        self.assertEqual(json.loads(state.read_text()), [expected, expected])

    def test_pin_channel_retry_at_real_run_boundary(self):
        # Import the rendered channel in a child with the same public run() used
        # for every migration/onboard call. Only the external pwsh is substituted.
        driver = '''import importlib.util, sys
spec = importlib.util.spec_from_file_location('channel', sys.argv[1])
channel = importlib.util.module_from_spec(spec); spec.loader.exec_module(channel)
print(channel.run('pwsh', '-NoProfile', '-File', 'migration with spaces.ps1'))
'''
        for codes, error, count, success in (([134, 0], ERROR, 2, True),
                ([134, 134, 0], ERROR, 2, False), ([1, 0], ERROR, 1, False),
                ([134, 0], 'ordinary abort\n', 1, False)):
            with self.subTest(codes=codes, error=error):
                state, env = self.retry_fixture(codes, error)
                result = self.call([sys.executable, '-B', '-c', driver, self.install / 'pin-channel.py'], env=env)
                self.assertEqual(result.returncode == 0, success, result.stderr)
                self.assertEqual(len(json.loads(state.read_text())), count)
                if not success:
                    self.assertIn('pwsh failed (exit ', result.stderr)

    def test_signal_returncode_without_aborting_python(self):
        spec = importlib.util.spec_from_file_location('startup', self.install / 'pwsh-startup.py')
        startup = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(startup)
        for codes, error, count in (([-6, 0], ERROR, 2), ([-6, -6, 0], ERROR, 2),
                                   ([-6, 0], 'ordinary abort', 1)):
            with self.subTest(codes=codes, error=error):
                results = [subprocess.CompletedProcess(['pwsh'], code, b'', error.encode()) for code in codes]
                with patch.object(startup.subprocess, 'run', side_effect=results) as run, \
                        patch.object(startup.time, 'sleep') as wait:
                    result = startup.run(['pwsh', '-NoProfile', '-File', 'verdict.ps1'], env=self.env)
                self.assertIs(result, results[count - 1])
                self.assertEqual(run.call_count, count)
                self.assertEqual(wait.call_count, count - 1)
                if count == 2:
                    wait.assert_called_once_with(1)
                for call in run.call_args_list:
                    self.assertEqual(call.args[0], ['pwsh', '-NoProfile', '-File', 'verdict.ps1'])
                    for key in KEYS:
                        self.assertEqual(call.kwargs['env'][key], 'ffffffff')


if __name__ == '__main__':
    unittest.main()
