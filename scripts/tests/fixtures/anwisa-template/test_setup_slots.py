"""Setup slot regression through the production patch loader and Go scheduler."""
import importlib.util
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

REPO = Path(sys.argv.pop(1)).resolve()


def module(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    loaded = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(loaded)
    return loaded


class SetupSlots(unittest.TestCase):
    @unittest.skipUnless(os.environ.get('SORTIE_SOURCE_DIR'),
                         'template CI supplies pinned upstream and Go')
    def test_real_scheduler(self):
        ci = module('setup_slots_ci', REPO / 'scripts/anwisa/ci.py')
        render = module('setup_slots_render', ci.TEMPLATE / 'render.py')
        with tempfile.TemporaryDirectory(prefix='sortie-setup-slots-') as scratch:
            scratch = Path(scratch)
            source = Path(os.environ['SORTIE_SOURCE_DIR'])
            output = scratch / 'source'
            original = ci.run
            def patch_step(label, args, **kwargs):
                if args[0] == 'git':
                    original(label, args, **kwargs)
            with mock.patch.object(ci, 'run', patch_step):
                ci.build(source, output)
            for name, written in [('anwisa', 'legacy'),
                                         ('golden', 'legacy'), ('readability', 'anwisa')]:
                install = scratch / name
                render.render(install, repo='owner/repo', directory=str(install), name=name,
                              slots=3, written_labels=written,
                              trusted_authors=['owner-login', 'reviewer-login'], reviewer_login='reviewer-login')
                result = subprocess.run(['go', 'test', './internal/orchestrator', '-count=1',
                                         '-timeout=90s', '-v', '-run', '^TestSetupSlots$|^TestRetryPriority_|^TestAdmission_TickDispatchesOnlyTopFour$'],
                                        cwd=output, capture_output=True, text=True, timeout=120,
                                        env=dict(os.environ, SORTIE_TEMPLATE_WORKFLOW=str(install / 'WORKFLOW.md')))
                self.assertEqual(result.returncode, 0, name + '\n' + result.stdout + result.stderr)
                self.assertIn('--- PASS: TestSetupSlots', result.stdout)
                print(name + ': real setup, admission, dispatch, telemetry and event-loop checks passed')


if __name__ == '__main__':
    unittest.main()
