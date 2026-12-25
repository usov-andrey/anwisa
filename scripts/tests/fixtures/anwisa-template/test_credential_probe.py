"""Credential probes through the production archive/patch and real worker boundaries."""
import importlib.util
import os
import json
import signal
import shlex
import shutil
import time
import uuid
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

REPO = Path(sys.argv.pop(1)).resolve()


class CredentialProbe(unittest.TestCase):
    @unittest.skipUnless(os.environ.get('SORTIE_SOURCE_DIR') or os.environ.get('SORTIE_CREDENTIAL_SOURCE_DIR'),
                         'template CI supplies pinned upstream and Go')
    def test_worker_and_runtime(self):
        self.assertGreaterEqual(sys.version_info[:2], (3, 12),
                                'pinned-source archive extraction requires Python 3.12+; '
                                'select that interpreter on PATH before running the CI runner')
        spec = importlib.util.spec_from_file_location('credential_ci', REPO / 'scripts/anwisa/ci.py')
        ci = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(ci)
        with tempfile.TemporaryDirectory(prefix='credential-worker-') as scratch:
            output = Path(scratch) / 'source'
            original = ci.run
            def patch_step(label, args, **kwargs):
                if args[0] == 'git':
                    original(label, args, **kwargs)
            with patch.object(ci, 'run', patch_step):
                ci.build(Path(os.environ.get('SORTIE_SOURCE_DIR') or os.environ['SORTIE_CREDENTIAL_SOURCE_DIR']), output)
            subprocess.run(['go', 'test', './internal/orchestrator', '-count=1', '-timeout=60s',
                            '-run', '^TestCredentialProbe_'], cwd=output, check=True, timeout=90,
                           env=ci.go_test_env())


    @unittest.skipUnless(os.environ.get('SORTIE_CREDENTIAL_DIAGNOSTIC_WORKSPACE'),
                         'explicit bounded live comparison only')
    def test_live_workspace_comparison(self):
        workspace = Path(os.environ['SORTIE_CREDENTIAL_DIAGNOSTIC_WORKSPACE']).resolve()
        # No response text or environment is logged. This keeps the provider's
        # machine-readable verdict and timings without exposing workspace content.
        with tempfile.TemporaryDirectory(prefix='sortie-credential-', dir='/tmp') as neutral, \
                tempfile.TemporaryDirectory(prefix='credential-hook-observer-') as observer:
            # Observe the real project Stop hook without changing its script or
            # settings. Forward stdin, stdout, stderr and the exit code unchanged.
            # The same PATH is used for all three scenarios. Never log arguments,
            # hook input, model output, settings values or the environment.
            observer = Path(observer)
            receipts = observer / 'stop-hook.log'
            pwsh = shutil.which('pwsh')
            self.assertIsNotNone(pwsh, 'project hook observation requires pwsh')
            shim = observer / 'pwsh'
            shim.write_text('#!/bin/sh\n'
                            'for arg do\n'
                            '  case "$arg" in */scripts/hooks/stop-guard.ps1)\n'
                            f'    printf "started\\n" >> {shlex.quote(str(receipts))}\n'
                            f'    {shlex.quote(pwsh)} "$@"\n'
                            '    code=$?\n'
                            f'    printf "exit=%s\\n" "$code" >> {shlex.quote(str(receipts))}\n'
                            '    exit "$code";;\n'
                            '  esac\n'
                            'done\n'
                            f'exec {shlex.quote(pwsh)} "$@"\n')
            shim.chmod(0o700)
            env = dict(os.environ, PATH=str(observer) + os.pathsep + os.environ['PATH'])
            # A fail-open Stop payload proves the observer sees the actual hook
            # before spending a live request. Its receipt is excluded below.
            subprocess.run(['pwsh', '-NoProfile', '-File',
                            str(workspace / 'scripts/hooks/stop-guard.ps1')],
                           input=b'{"stop_hook_active":true}', env=env,
                           stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                           check=True, timeout=10)
            self.assertEqual(receipts.read_text().splitlines(), ['started', 'exit=0'])
            receipts.unlink()
            for name, cwd, flags in [('workspace', workspace, []),
                                     ('workspace_user_settings', workspace,
                                      ['--setting-sources', 'user']),
                                     ('neutral', Path(neutral), ['--setting-sources', 'user',
                                                                '--disable-slash-commands'])]:
                args = ['claude', '-p', 'Say exactly: SORTIE_CREDENTIAL_OK',
                        '--output-format', 'stream-json', '--verbose',
                        '--dangerously-skip-permissions', '--session-id', str(uuid.uuid4()),
                        '--model', 'claude-opus-5-5', '--effort', 'high', '--tools', '',
                        '--strict-mcp-config', '--no-session-persistence', *flags]
                started = time.monotonic()
                proc = subprocess.Popen(args, cwd=cwd, stdout=subprocess.PIPE,
                                        stderr=subprocess.PIPE, start_new_session=True, env=env)
                timed_out = False
                try:
                    stdout, _ = proc.communicate(timeout=20)
                except subprocess.TimeoutExpired:
                    timed_out = True
                    os.killpg(proc.pid, signal.SIGKILL)
                    stdout, _ = proc.communicate()
                events = []
                for line in stdout.decode(errors='replace').splitlines():
                    try:
                        events.append(json.loads(line))
                    except ValueError:
                        pass
                result = next((e for e in reversed(events) if e.get('type') == 'result'), {})
                text = result.get('result', '')
                hook_receipts = receipts.read_text().splitlines() if receipts.exists() else []
                if receipts.exists():
                    receipts.unlink()
                print(json.dumps(dict(scenario=name, cwd=str(cwd),
                                      duration_ms=round((time.monotonic()-started)*1000),
                                      timed_out=timed_out, exit_code=proc.returncode,
                                      subtype=result.get('subtype'),
                                      project_stop_hook_ran='started' in hook_receipts,
                                      project_stop_hook_exits=[int(line[5:]) for line in hook_receipts
                                                               if line.startswith('exit=')],
                                      marker=text.strip() == 'SORTIE_CREDENTIAL_OK',
                                      safeguard='reasoning_extraction' in text or
                                                'safeguards flagged this message' in text,
                                      input_tokens=result.get('usage', {}).get('input_tokens'))),
                      flush=True)


if __name__ == '__main__':
    unittest.main()
