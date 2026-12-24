"""Release B entry points, moved selection, and a genuinely A-installed updater."""
import fnmatch
import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import unittest
from unittest import mock

REPO = Path(sys.argv.pop(1)).resolve()
NEW = 'scripts/anwisa/mac'
OLD = 'scripts/sortie/mac'
# From the supplier repository root, with the paths used by the installed updater:
# git archive --format=tar -o release-a-updater.tar 49303db48736 -- \
#   scripts/sortie/mac/install-update.py scripts/sortie/mac/install-drift.py scripts/sortie/mac/pin-channel.py
RELEASE_A_ARCHIVE = Path(__file__).with_name('release-a-updater.tar')


def fixture(name, path):
    sys.argv.insert(1, str(REPO))
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


update = fixture('cutover_update', Path(__file__).with_name('test_install_update.py'))


class Renders(unittest.TestCase):
    def test_renders_validate_through_canonical_and_compatibility_cli(self):
        # Real configured binary, when supplied by template CI; ordinary mapped checks
        # still exercise every renderer and receipt through the production validate command.
        import os
        import tempfile
        with tempfile.TemporaryDirectory() as tmp:
            binary = os.environ.get('SORTIE_VALIDATE_BIN')
            if not binary:
                binary = Path(tmp) / 'validator'
                binary.write_text('#!/usr/bin/env python3\nimport json, sys\nfrom pathlib import Path\n'
                                  'p = Path(sys.argv[-1])\nassert p.is_file()\n'
                                  'assert "trusted_authors:" in p.read_text()\n'
                                  'print(json.dumps({"valid": True}))\n')
                binary.chmod(0o755)
            for path in ('scripts/anwisa/ci.py', 'scripts/sortie/ci.py'):
                result = subprocess.run([sys.executable, '-B', REPO / path, 'validate', '--binary', binary],
                                        capture_output=True, text=True, timeout=60)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                for scenario in ('validate generic', 'validate profiled', 'validate example'):
                    self.assertIn(scenario, result.stdout)

        for path in ('scripts/sortie/mac/render.py', 'scripts/sortie/mac/install-drift.py'):
            with self.subTest(compatibility=path):
                result = subprocess.run([sys.executable, '-B', REPO / path, '--help'],
                                        capture_output=True, text=True, timeout=30)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_moved_and_compatibility_paths_select_canonical_fixtures_in_worker_and_ci(self):
        paths = [NEW + '/render.py', OLD + '/render.py',
                 'scripts/tests/fixtures/anwisa-template/test_template.py',
                 'scripts/tests/fixtures/anwisa-onboard/test_onboard.py',
                 'scripts/anwisa/onboard.ps1', 'scripts/anwisa/ci.py',
                 'scripts/tests/fixtures/sortie-template/test_template.py',
                 'scripts/tests/fixtures/sortie-onboard/test_onboard.py']
        filters = []
        workflow = (REPO / '.github/workflows/anwisa-template.yml').read_text()
        import re
        filters = re.findall(r"^      - '([^']+)'$", workflow, re.M)
        for path in paths:
            with self.subTest(path=path):
                self.assertTrue(any(fnmatch.fnmatchcase(path, rule) for rule in filters), path)
                # The actual learned-link selector used by test-changed and incremental CI.
                command = (". ./scripts/lib/test-selection-links.ps1; "
                           "@(Get-LinkedTestNames -Changed @('" + path + "') "
                           "-TestsDir ./scripts/tests) | ConvertTo-Json -AsArray")
                result = subprocess.run(['pwsh', '-NoProfile', '-Command', command], cwd=REPO,
                                        capture_output=True, text=True, timeout=30)
                self.assertEqual(result.returncode, 0, result.stderr)
                selected = json.loads(result.stdout)
                expected = 'anwisa-onboard.tests.ps1' if 'onboard' in path else 'anwisa-template.tests.ps1'
                self.assertIn(expected, selected)
        manifest = json.loads((REPO / 'scripts/test-layers.json').read_text())
        layers = {entry['file']: entry['layer'] for entry in manifest['tests']}
        self.assertEqual(layers['anwisa-template.tests.ps1'], 'pr')
        self.assertEqual(layers['anwisa-onboard.tests.ps1'], 'pr')


class InstalledA(update.InstallUpdateFixture):
    def seed(self):
        # Use the synthetic install's scaffolding and release A's original updater, drift
        # reader and pin channel. The same build inputs in A and B allow a real restart.
        super().seed()
        subprocess.run(['tar', '-xf', RELEASE_A_ARCHIVE, '-C', self.source], check=True, timeout=30)
        watchdog = self.source / OLD / 'watchdog.sh'
        script = watchdog.read_text()
        self.assertIn(update.CHECK, script)
        watchdog.write_text(script.replace(update.CHECK, update.OLD_TICK))

    def candidate_B(self, refused=False):
        shutil.rmtree(self.source / OLD)
        shutil.copytree(REPO / NEW, self.source / NEW, ignore=shutil.ignore_patterns('__pycache__'))
        if refused:
            with (self.source / NEW / 'WORKFLOW.md').open('a') as stream:
                stream.write('\n<!-- ' + update.REFUSED + ' -->\n')
        target = self.commit('actual candidate B template and path relocation')
        self.green.write_text(target + '\n')
        return target

    def test_A_installs_B(self):
        target = self.candidate_B()
        outcome = self.update()
        self.assertIn(target[:7] + ' installed; backup', outcome)
        self.assertEqual(self.head(), target)
        self.assertEqual(self.receipt()['anwisa_pin'], target)
        self.assertTrue((self.install / 'anwisa' / NEW / 'render.py').is_file())
        self.assertEqual(self.drift(), update.NO_DRIFT)
        self.assertEqual(len(self.pids()), 1)
        self.assertIn('"msg":"tick completed"', (self.install / 'sortie.log').read_text())
        self.assertFalse((self.install / '.watchdog/install-update/failed-target').exists())

    def test_A_restores_previous_files_pin_and_state_on_B_failure(self):
        before = self.snapshot()
        database = (self.install / 'sortie.db').read_bytes()
        target = self.candidate_B(refused=True)
        outcome = self.update()
        self.assertIn('rolled back: Sortie not running after restart', outcome)
        self.assertEqual((self.install / '.watchdog/install-update/failed-target').read_text().strip(), target)
        self.assertEqual(self.head(), self.pin)
        self.assertEqual(self.receipt()['anwisa_pin'], self.pin)
        self.assertEqual(self.snapshot(), before)
        self.assertEqual((self.install / 'sortie.db').read_bytes(), database)
        self.assertEqual(self.drift(), update.NO_DRIFT)
        self.assertEqual(len(self.pids()), 1)

    def test_A_preserves_install_when_B_changes_binary_inputs(self):
        before = self.snapshot()
        self.candidate_B()
        target = self.target(NEW + '/cutover-fixture.patch', 'changed binary input\n')
        self.assertEqual(self.update(), f'install update: binary change, manual ({target[:7]})')
        self.assertEqual(self.head(), self.pin)
        self.assertEqual(self.snapshot(), before)
        self.assertEqual(self.pids(), self.started)
        self.assertFalse((self.install / '.watchdog/install-update/failed-target').exists())


if __name__ == '__main__':
    # The updater's fixture origin resolves to a local Git repository.
    os.environ['GIT_ALLOW_PROTOCOL'] = 'file'
    # Only cutover criteria; inherited fixtures keep their original wrappers.
    suite = unittest.TestSuite(cls(name) for cls in (Renders, InstalledA)
                              for name in cls.__dict__ if name.startswith('test_'))
    result = unittest.TextTestRunner(verbosity=2).run(suite)
    raise SystemExit(0 if result.wasSuccessful() else 1)
