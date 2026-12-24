"""Exercise production entry points. Native mode requires an unlocked signing identity."""
import importlib.util
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch

ROOT = Path(sys.argv.pop(1)).resolve()
TEMPLATE = ROOT / 'scripts/anwisa/mac'


def load(path):
    spec = importlib.util.spec_from_file_location(path.stem.replace('-', '_'), path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class Signing(unittest.TestCase):
    def setUp(self):
        self.signer = load(TEMPLATE / 'sign-sortie.py')
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.work = Path(self.temp.name)

    def test_sign_requires_certificate_identifier_and_verification(self):
        signer, calls = self.signer, []
        fingerprint = 'A' * 40
        def command(*args):
            calls.append(args)
            if args[:3] == ('codesign', '-d', '-v'):
                if not any('--force' in call for call in calls):
                    return 'Identifier=a.out\nSignature=adhoc\n'
                return 'Identifier=com.anwisa.sortie\nAuthority=Anwisa Sortie Signing\n'
            if args[:3] == ('codesign', '-d', '-r-'):
                return 'designated => ' + signer.requirement(fingerprint) + '\n'
            return ''
        with patch.object(signer.Path, 'home', return_value=self.work), \
                patch.object(signer.sys, 'platform', 'darwin'), patch.object(signer, 'identity', return_value=fingerprint), \
                patch.object(signer, 'command', side_effect=command):
            signer.sign(self.work / 'sortie')
        signing = next(call for call in calls if '--force' in call)
        self.assertIn(fingerprint, signing)
        self.assertIn('com.anwisa.sortie', signing)
        self.assertIn('=designated => ' + signer.requirement(fingerprint), signing)
        self.assertTrue(any('--verify' in call for call in calls))
        with patch.object(signer.Path, 'home', return_value=self.work), \
                patch.object(signer, 'certificate', return_value=fingerprint), \
                patch.object(signer, 'command', side_effect=[
                    'Identifier=com.anwisa.sortie\n',
                    'designated => ' + signer.requirement(fingerprint) + ' and cdhash H\"' + 'B' * 40 + '\"\n']):
            with self.assertRaises(signer.SigningError):
                signer.check(self.work / 'sortie')
        with patch.object(signer, 'command', return_value='Identifier=a.out\nSignature=adhoc\n'):
            with self.assertRaises(signer.SigningError):
                signer.check(self.work / 'sortie')

    @unittest.skipUnless(sys.platform == 'darwin', 'requires macOS codesign')
    def test_native_inline_requirement_through_sign_entry_point(self):
        # Substitute the keychain boundary with ad-hoc signing, retaining real codesign
        # parsing and canonicalization. This is syntax evidence, not certificate/TCC proof.
        signer, fingerprint = self.signer, 'A' * 40
        binary = self.work / 'sortie'
        shutil.copyfile('/usr/bin/true', binary)
        binary.chmod(0o755)
        actual_command = signer.command
        def without_keychain(*args):
            args = list(args)
            args[args.index('--sign') + 1] = '-'
            return actual_command(*args)
        with patch.object(signer, 'identity', return_value=fingerprint), \
                patch.object(signer, 'check', side_effect=[signer.SigningError('unsigned'), None]), \
                patch.object(signer, 'command', side_effect=without_keychain):
            signer.sign(binary)
        dr = actual_command('codesign', '-d', '-r-', binary)
        self.assertIn('designated => ' + signer.requirement(fingerprint), dr.splitlines())
        # The production verification argument is also inline, not a pathname.
        with patch.object(signer.Path, 'home', return_value=self.work), \
                patch.object(signer, 'command', side_effect=[
                    'Identifier=com.anwisa.sortie\n', dr, '']) as command:
            signer.check(binary, fingerprint)
        self.assertIn('=' + signer.requirement(fingerprint), command.call_args.args)

    def test_identity_is_pinned_and_never_rotated_when_missing(self):
        signer = self.signer
        with patch.object(signer.Path, 'home', return_value=self.work), \
                patch.object(signer, 'certificate', return_value='B' * 40), patch.object(signer, 'command') as command:
            self.assertEqual(signer.identity(), 'B' * 40)
            self.assertEqual(signer.identity(), 'B' * 40)
            signer.certificate.return_value = None
            with self.assertRaisesRegex(signer.SigningError, 'restore'):
                signer.identity()
            command.assert_not_called()

    def test_ci_build_invokes_signer_after_make(self):
        ci, calls = load(ROOT / 'scripts/anwisa/ci.py'), []
        # Real archive from a tiny local source; no upstream network or compilation here.
        source = self.work / 'source'
        source.mkdir()
        subprocess.run(['git', 'init', '-q', str(source)], check=True)
        (source / 'file').write_text('source')
        for args in [('add', '.'), ('-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.invalid',
                                  'commit', '-qm', 'source')]:
            subprocess.run(['git', '-C', str(source), *args], check=True)
        ci.COMMIT = subprocess.check_output(['git', '-C', str(source), 'rev-parse', 'HEAD'], text=True).strip()
        ci.PATCHES = ()
        with patch.object(ci, 'run', side_effect=lambda label, args, **kw: calls.append(list(map(str, args)))):
            ci.build(source, self.work / 'output')
        self.assertEqual(calls[-1][-2:], [str(TEMPLATE / 'sign-sortie.py'), str(self.work / 'output/bin/sortie')])
        self.assertEqual(calls[-2][0], 'make')

    def test_cached_binary_and_backup_are_signed_before_install_and_rollback(self):
        update = load(TEMPLATE / 'install-update.py')
        updater = object.__new__(update.Updater)
        updater.state = self.work / 'state'
        updater.state.mkdir()
        # Build reaches the real cache-hit branch without a Go/toolchain dependency.
        source = self.work / 'source'
        shutil.copytree(ROOT / 'scripts/anwisa', source / 'scripts/anwisa')
        updater.drift = load(TEMPLATE / 'install-drift.py')
        with patch.object(update.Path, 'home', return_value=self.work), \
                patch.object(update.shutil, 'which', return_value='/fixture/tool'), \
                patch.object(updater, 'version_matches', side_effect=lambda binary, version: binary.exists()), \
                patch.object(update.subprocess, 'run') as build, patch.object(updater, 'sign_binary') as sign:
            # Seed the cache via the first build using the same output shape as ci.py.
            def compiled(args, **kw):
                binary = Path(args[-1]) / 'bin/sortie'
                binary.parent.mkdir(parents=True)
                binary.write_text('fixture')
                return subprocess.CompletedProcess(args, 0, stdout='')
            build.side_effect = compiled
            binary = updater.build(source)
            updater.build(source)
            self.assertEqual(build.call_count, 1)
            self.assertEqual(sign.call_count, 2)
            self.assertEqual(sign.call_args.args[0], binary)
            binary.unlink()
            build.side_effect = lambda args, **kw: subprocess.CompletedProcess(
                args, 1, stdout='::group::sign Sortie\n::error::sign Sortie failed\n')
            with self.assertRaisesRegex(update.BuildFailed, 'persistent signing'):
                updater.build(source)
            binary.write_text('fixture')
        updater.dir = self.work / 'install'
        updater.dir.mkdir()
        updater.clone = source
        previous, fresh = self.work / 'previous', self.work / 'fresh'
        previous.mkdir()
        fresh.mkdir()
        (updater.dir / 'bin').mkdir()
        (updater.dir / 'bin/sortie').write_text('old')
        updater.sortie = lambda action: 0
        updater.git = lambda *args: ''
        updater.started = lambda: 'unhealthy'
        updater.sortie_pids = lambda: [1]
        with patch.object(updater, 'sign_binary', side_effect=lambda path, template: path.write_text(path.read_text() + '-signed')) as sign:
            result = updater.install('a' * 40, 'b' * 40, previous, fresh, binary)
        self.assertIn('rolled back', result)
        self.assertEqual((updater.dir / 'bin/sortie').read_text(), 'old-signed')
        self.assertEqual(sign.call_count, 2)
        # Exercise sign_binary itself, including a retryable failure rather than ad-hoc fallback.
        with patch.object(update.sys, 'platform', 'darwin'), patch.object(update, 'run') as run:
            updater.sign_binary(binary, TEMPLATE)
            self.assertIn(str(TEMPLATE / 'sign-sortie.py'), run.call_args.args)
            run.side_effect = RuntimeError('blocked')
            with self.assertRaises(update.BuildFailed):
                updater.sign_binary(binary, TEMPLATE)

    def test_backup_signing_failure_cleans_backup_and_retries_without_stopping_sortie(self):
        update = load(TEMPLATE / 'install-update.py')
        updater = object.__new__(update.Updater)
        updater.dir, updater.state = self.work / 'install', self.work / 'state'
        updater.dir.mkdir()
        updater.state.mkdir()
        previous, fresh, binary = self.work / 'previous', self.work / 'fresh', self.work / 'sortie'
        previous.mkdir()
        fresh.mkdir()
        binary.write_text('new')
        (updater.dir / 'bin').mkdir()
        installed = updater.dir / 'bin/sortie'
        installed.write_text('old')
        pin, target = 'a' * 40, 'b' * 40
        # Substitute supplier/render/keychain boundaries; tick, drain, install and copying are real.
        updater.clone = self.work / 'source'
        updater.receipt = Mock(return_value={'anwisa_pin': pin})
        updater.drift = Mock()
        updater.drift.compare.return_value = update.NO_DIFFERENCES
        updater.drift.template_path.return_value = TEMPLATE
        updater.drift.build_version.return_value = 'fixture'
        updater.migrate_parking = Mock()
        updater.target = Mock(return_value=(target, False))
        updater.git = Mock(return_value='scripts/anwisa/mac/sign-sortie.py')
        updater.binary_change = Mock(return_value=True)
        updater.render = Mock(side_effect=lambda inputs, sha, scratch: previous if sha == pin else fresh)
        updater.build = Mock(return_value=binary)
        updater.sessions = Mock(return_value=[])
        updater.sortie = Mock(return_value=0)
        updater.started = Mock(return_value=None)
        for _ in range(2):
            # Staged signing succeeds; the copied rollback binary hits a locked keychain.
            with patch.object(updater, 'sign_binary', side_effect=[None, update.BuildFailed('persistent signing')]) as sign:
                result = updater.tick()
            self.assertIn('install update: ' + update.short(target) + ' held (persistent signing', result)
            self.assertEqual(sign.call_args.args[0].parent.parent.parent, updater.dir)
            self.assertEqual(list(updater.dir.glob('backup-*')), [])
            self.assertEqual(installed.read_text(), 'old')
            updater.sortie.assert_not_called()
            updater.started.assert_not_called()
            self.assertFalse((updater.state / 'failed-target').exists())
            self.assertFalse((updater.state / 'build-failed').exists())
            self.assertFalse((updater.state / 'draining').exists())
        with patch.object(updater, 'sign_binary'):
            result = updater.tick()
        self.assertIn('installed; backup ', result)
        self.assertEqual(installed.read_text(), 'new')
        self.assertEqual(len(list(updater.dir.glob('backup-*'))), 1)
        self.assertEqual(updater.sortie.call_args.args, ('stop',))

    def test_rendered_health_line_runs_read_only_signing_check(self):
        install = self.work / 'render'
        subprocess.run([sys.executable, '-B', str(TEMPLATE / 'render.py'), '--repo', 'owner/example',
                        '--dir', str(install), '--name', 'example', '--slots', '1', '--output', str(install),
                        '--trusted-author', 'owner-login', '--trusted-author', 'reviewer-login', '--reviewer-login', 'reviewer-login'],
                       check=True, capture_output=True)
        # Run the installed check entry point, substituting unrelated process/network sources.
        driver = install / 'driver.sh'
        driver.write_text('''python3() {
  case "$*" in *sign-sortie.py*) echo "signing-call: $*";; esac
}
gh() { :; }; pgrep() { :; }; find() { :; }
export -f python3 gh pgrep find
source "$(dirname "$0")/check.sh"
''')
        result = subprocess.run(['bash', str(driver)], capture_output=True, text=True, timeout=30)
        self.assertIn('sign-sortie.py --check ' + str(install / 'bin/sortie'), result.stdout)

    @unittest.skipUnless(os.environ.get('SORTIE_SIGNING_NATIVE') == '1', 'native rebuild requires unlocked macOS keychain')
    def test_native_two_real_sortie_builds_have_identical_requirement(self):
        self.assertEqual(sys.platform, 'darwin')
        requirements, hashes = [], []
        # A real version update must produce different code; deterministic identical
        # rebuilds would also preserve an ad-hoc cdhash and cannot prove this contract.
        checkout = self.work / 'candidate'
        shutil.copytree(ROOT / 'scripts/anwisa', checkout / 'scripts/anwisa')
        builder = checkout / 'scripts/anwisa/ci.py'
        for name in ('before', 'after'):
            if name == 'after':
                code = builder.read_text()
                self.assertIn('VERSION=1.27.0-mac24', code)
                builder.write_text(code.replace('VERSION=1.27.0-mac24',
                                                'VERSION=1.27.0-mac24-signing-proof'))
            output = self.work / name
            command = [sys.executable, '-I', '-B', str(builder), 'build', '--output', str(output)]
            if os.environ.get('SORTIE_SOURCE_DIR'):
                command += ['--source', os.environ['SORTIE_SOURCE_DIR']]
            subprocess.run(command, check=True, timeout=1800)
            binary = output / 'bin/sortie'
            self.signer.check(binary)
            hashes.append(hashlib.sha256(binary.read_bytes()).hexdigest())
            # codesign also emits Executable= on stderr; compare only the requirement.
            requirements.append(next(line for line in self.signer.command('codesign', '-d', '-r-', binary).splitlines()
                                     if line.startswith('designated => ')))
            print(f'native signing {name}: sha256={hashes[-1]} {requirements[-1]}', flush=True)
            # Actual ad-hoc signature must be rejected by the same health implementation.
            self.signer.command('codesign', '--force', '--sign', '-', binary)
            with self.assertRaises(self.signer.SigningError):
                self.signer.check(binary)
        self.assertNotEqual(hashes[0], hashes[1], 'version update must change the real binary')
        self.assertEqual(requirements[0], requirements[1])


if __name__ == '__main__':
    unittest.main()
