"""Release A installed readers against a synthetic moved release B, with real git/renders.

Reuse the existing process, GitHub and binary fixtures. No live installation is touched.
"""
import importlib.util
import json
from pathlib import Path
import shutil
import subprocess
import sys
import unittest

REPO = Path(sys.argv.pop(1)).resolve()
OLD = 'scripts/sortie/mac'
NEW = 'scripts/anwisa/mac'


def fixture(name, path):
    sys.argv.insert(1, str(REPO))
    spec = importlib.util.spec_from_file_location(name, path)
    loaded = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(loaded)
    return loaded


update = fixture('path_update', Path(__file__).with_name('test_install_update.py'))
sys.path.insert(0, str(REPO / 'scripts/tests/fixtures/anwisa-onboard'))
onboard = fixture('path_onboard', REPO / 'scripts/tests/fixtures/anwisa-onboard/test_onboard.py')


def move_template(source):
    target = source / NEW
    target.parent.mkdir(parents=True, exist_ok=True)
    shutil.move(str(source / OLD), target)
    # The producer changes only in the synthetic B, never in the release A tree.
    readme = target / 'README.md'
    readme.write_text(readme.read_text().replace('## Sortie build:', '## Anwisa build:'))
    for patch in target.glob('sortie-*.patch'):
        patch.rename(patch.with_name(patch.name.replace('sortie-', 'anwisa-', 1)))
    return target


class PathUpgrade(update.InstallUpdateFixture):
    def moved(self, refused=False):
        mac = move_template(self.source)
        # A managed retirement plus a new file prove this was rendered, not clone-only.
        (mac / 'watchdog-extra.sh').unlink()
        (mac / 'path-bridge.txt').write_text('moved template\n')
        if refused:
            with (mac / 'WORKFLOW.md').open('a') as stream:
                stream.write('\n<!-- ' + update.REFUSED + ' -->\n')
        target = self.commit('Synthetic release B: moved template')
        self.green.write_text(target + '\n')
        return target

    def test_installed_A_upgrades_moved_B_and_updates_new_root_again(self):
        # This installed command is A's updater; it stays running while B replaces it.
        state = self.install / 'local-state.txt'
        state.write_text('preserved owner state')
        before_db = (self.install / 'sortie.db').read_bytes()
        target = self.moved()
        self.assertIn(target[:7] + ' installed; backup', self.update())
        self.assertEqual(self.head(), target)
        self.assertEqual(self.receipt()['anwisa_pin'], target)
        self.assertEqual((self.install / 'path-bridge.txt').read_text(), 'moved template\n')
        self.assertFalse((self.install / 'watchdog-extra.sh').exists())
        self.assertFalse((self.install / '.watchdog/install-update/failed-target').exists())
        self.assertEqual(self.drift(), update.NO_DRIFT)
        self.assertEqual(len(self.pids()), 1)
        self.assertNotEqual(self.pids(), self.started)
        self.assertIn('"msg":"tick completed"', (self.install / 'sortie.log').read_text())
        self.assertEqual((self.install / 'sortie.db').read_bytes(), before_db)
        self.assertEqual(state.read_text(), 'preserved owner state')
        # A second update confined to the new root must not be called clone-only.
        newer = self.target(NEW + '/path-bridge.txt', 'second target\n')
        self.assertIn(newer[:7] + ' installed; backup', self.update())
        self.assertEqual(self.receipt()['anwisa_pin'], newer)
        self.assertEqual((self.install / 'path-bridge.txt').read_text(), 'moved template\nsecond target\n')
        self.assertEqual(self.drift(), update.NO_DRIFT)

    def test_moved_B_failure_restores_A_managed_set_pin_and_process(self):
        (self.install / 'local-state.txt').write_text('preserved rollback state')
        before_db = (self.install / 'sortie.db').read_bytes()
        before = self.snapshot()
        target = self.moved(refused=True)
        self.assertIn('rolled back: Sortie not running after restart', self.update())
        self.assertEqual(self.snapshot(), before)
        self.assertEqual((self.install / 'sortie.db').read_bytes(), before_db)
        self.assertEqual(self.head(), self.pin)
        self.assertEqual(self.receipt()['anwisa_pin'], self.pin)
        self.assertTrue((self.install / 'watchdog-extra.sh').is_file())
        self.assertFalse((self.install / 'path-bridge.txt').exists())
        self.assertEqual((self.install / '.watchdog/install-update/failed-target').read_text().strip(), target)
        self.assertEqual(self.drift(), update.NO_DRIFT)
        self.assertEqual(len(self.pids()), 1)
        self.assertNotEqual(self.pids(), self.started)

    def test_old_location_control_still_installs(self):
        self.assert_candidate_installs()

    def test_moved_patch_changes_build_and_invalid_versions_hold(self):
        before = self.snapshot()
        mac = move_template(self.source)
        # A moved target uses its own ci.py too. No real compiler runs: each valid
        # binary change reaches this failing build; invalid headings never get that far.
        ci = self.source / 'scripts/anwisa/ci.py'
        ci.write_text("import sys\nassert sys.flags.isolated and sys.flags.dont_write_bytecode\n"
                      "print('::group::path bridge build', flush=True)\nsys.exit(1)\n")
        readme = mac / 'README.md'
        original = readme.read_text()
        patch = next(mac.glob('*.patch'))
        patch_bytes = patch.read_bytes()
        for change in ('missing', 'ambiguous', 'patch-edit', 'patch-add', 'patch-remove', 'build-change'):
            with self.subTest(change=change):
                readme.write_text(original)
                patch.write_bytes(patch_bytes)
                extra = mac / 'new.patch'
                extra.unlink(missing_ok=True)
                if change == 'patch-edit':
                    patch.write_bytes(patch_bytes + b'\n# changed build input\n')
                elif change == 'patch-add':
                    extra.write_text('new build input')
                elif change == 'patch-remove':
                    patch.unlink()
                elif change == 'build-change':
                    readme.write_text(original.replace('## Anwisa build: ', '## Anwisa build: 9.'))
                elif change == 'missing':
                    readme.write_text('no build heading\n')
                else:
                    readme.write_text(original + '\n## Sortie build: 9.9.9\n')
                target = self.commit('Changed binary input: ' + change)
                self.green.write_text(target + '\n')
                result = self.update()
                failed = self.install / '.watchdog/install-update/build-failed'
                if change in ('missing', 'ambiguous'):
                    self.assertIn('install update: held (', result)
                    self.assertFalse(failed.exists() and failed.read_text().strip() == target)
                else:
                    self.assertEqual(result, 'install update: ' + target[:7] +
                                     ' build failed (path bridge build); held; the next install run retries once')
                    self.assertEqual(json.loads(failed.read_text()),
                                     dict(target=target, attempt=1, label='path bridge build'))
                self.assertEqual(self.head(), self.pin)
                self.assertEqual(self.snapshot(), before)
                self.assertEqual(self.pids(), self.started)
                self.assertFalse((self.install / '.watchdog/install-update/failed-target').exists())


class PathOnboard(onboard.Onboard):
    @classmethod
    def setUpClass(cls):
        super().setUpClass()
        old = cls.supplier / OLD
        old.parent.mkdir(parents=True, exist_ok=True)
        shutil.move(str(cls.supplier / NEW), old)
        cls.git('-C', cls.supplier, 'add', '--all')
        cls.git('-C', cls.supplier, '-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.invalid',
                'commit', '-m', 'Old-layout control')
        cls.pin = cls.git('-C', cls.supplier, 'rev-parse', 'HEAD').stdout.strip()

    def test_onboard_resolves_receipt_pin_in_each_location(self):
        # Source HEAD is B; requesting A must still render A from the old location.
        supplier = self.work / 'supplier'
        self.git('clone', '--quiet', '--no-hardlinks', self.supplier, supplier)
        self.supplier = supplier
        move_template(supplier)
        self.git('-C', supplier, 'add', '--all')
        self.git('-C', supplier, '-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.invalid',
                 'commit', '-m', 'Synthetic moved supplier')
        new_pin = self.git('-C', supplier, 'rev-parse', 'HEAD').stdout.strip()
        self.env.update(ONBOARD_PERMISSION='write', ONBOARD_INVITATION='none')
        for pin, location in ((self.pin, OLD), (new_pin, NEW)):
            with self.subTest(location=location):
                self.destination = self.work / ('install-' + pin[:7])
                self.inputs.update(directory=str(self.destination), anwisa_pin=pin)
                result = self.onboard()
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual(self.git('-C', self.destination / 'anwisa', 'rev-parse', 'HEAD').stdout.strip(), pin)
                self.assertTrue((self.destination / 'anwisa' / location / 'render.py').is_file())
                self.assertEqual(json.loads((self.destination / 'render-inputs.json').read_text())['anwisa_pin'], pin)
                drift = subprocess.run([sys.executable, '-B', self.destination / 'install-drift.py'],
                                       capture_output=True, text=True, timeout=60)
                self.assertEqual(drift.stdout.strip(), update.NO_DRIFT, drift.stderr)


if __name__ == '__main__':
    # Only these new criteria. The original fixture wrappers retain their own suites.
    suite = unittest.TestSuite(cls(name) for cls in (PathUpgrade, PathOnboard)
                              for name in cls.__dict__ if name.startswith('test_'))
    result = unittest.TextTestRunner(verbosity=2).run(suite)
    raise SystemExit(0 if result.wasSuccessful() else 1)
