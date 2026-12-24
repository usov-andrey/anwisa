"""Rendered watchdog/check behaviour with stale channel files and made-up installs."""
import importlib.util
import os
from pathlib import Path
import subprocess
import sys
import unittest

REPO = Path(sys.argv.pop(1)).resolve()
sys.argv.insert(1, str(REPO))
spec = importlib.util.spec_from_file_location('drift_fixture', Path(__file__).with_name('test_install_drift.py'))
drift = importlib.util.module_from_spec(spec)
spec.loader.exec_module(drift)


class Switch(drift.InstalledDrift):
    def test_rendered_profiles_retire_channel_and_ignore_stale_state(self):
        for games, name in [(False, 'supplier'), (True, 'game-a'), (True, 'game-b')]:
            with self.subTest(profile=name):
                output = self.install(games, name)
                state = output / '.watchdog/pin-channel'
                state.mkdir(parents=True)
                (state / 'status').write_text('pin channel: stale status must stay hidden\n')
                lines = self.check_lines(output)
                self.assertIn(drift.NO_DRIFT, lines)
                self.assertFalse(any('pin channel:' in line for line in lines), lines)
                workflow = (output / 'WORKFLOW.md').read_text()
                self.assertNotIn('pin-review', workflow)
                self.assertFalse((output / 'pin-review-ready.py').exists())
                self.assertFalse((output / 'prompts/pin-review.md').exists())
                self.assertFalse((output / 'sortie-pin-review.patch').exists())
                self.assertNotIn('pin-review', (output / 'hooks/before_run.sh').read_text())
                # Leave an older channel in place: even a stale executable cannot run.
                marker = output / 'pin-opened'
                (output / 'pin-channel.py').write_text('from pathlib import Path\nPath(' + repr(str(marker)) + ").write_text('unexpected PR')\n")
                # Unrelated watchdog work is replaced at its process boundary, not its shell entry.
                (output / 'check.sh').write_text('#!/bin/sh\necho "' + name + ': pid=1 last_tick=0 min"\n')
                for script in ('watchdog-extra.sh', 'start-sortie.sh'):
                    (output / script).write_text('#!/bin/sh\nexit 0\n')
                    (output / script).chmod(0o755)
                for script in ('install-update.py', 'ci-recovery.py'):
                    (output / script).write_text('pass\n')
                (output / 'repo/.anwisa').mkdir(parents=True)
                (output / 'repo/.anwisa/factory.json').write_text('{}')
                for _ in range(2):
                    result = subprocess.run(['bash', str(output / 'watchdog.sh')], capture_output=True,
                                            text=True, env=dict(os.environ, HOME=str(self.base)), timeout=30)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertFalse(marker.exists())
                    self.assertNotIn('pin channel:', (output / '.watchdog/status.md').read_text())


if __name__ == '__main__':
    unittest.main(defaultTest='Switch.test_rendered_profiles_retire_channel_and_ignore_stale_state')
