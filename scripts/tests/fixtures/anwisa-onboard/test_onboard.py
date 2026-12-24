"""Use the same CLI as a maintainer; real git and renders, simulated GitHub and binary."""
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import unittest

from rehearse import github_fixture

ROOT = Path(sys.argv.pop(1)).resolve()
ONBOARD = ROOT / 'scripts/anwisa/onboard.ps1'
RENDER = ROOT / 'scripts/anwisa/mac/render.py'
BINARY = '''#!/usr/bin/env python3
import json, sys
from pathlib import Path
if sys.argv[1:] == ['--version']:
    print('sortie @BUILD@')
elif sys.argv[1:4] == ['validate', '--format', 'json']:
    text = Path(sys.argv[4]).read_text()
    assert 'trusted_authors:' in text
    # Real Sortie validation probes writability by creating workspace.root.
    import re
    root = re.search(r'^  root: (.+)$', text, re.M)[1]
    Path(root).mkdir(parents=True, exist_ok=True)
    print(json.dumps({'valid': True}))
else: sys.exit(1)
'''


class Onboard(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.temporary = tempfile.TemporaryDirectory(prefix='anwisa-onboard-test-')
        cls.base = Path(cls.temporary.name).resolve()
        # Commit the candidate template into a supplier fixture; cloning a working tree's
        # HEAD would silently test old code while implementation is in progress.
        cls.supplier = cls.base / 'supplier'
        shutil.copytree(ROOT / 'scripts/anwisa', cls.supplier / 'scripts/anwisa',
                        ignore=shutil.ignore_patterns('__pycache__'))
        # The substituted Sortie is a Python script; native signing is tested separately.
        (cls.supplier / 'scripts/anwisa/mac/sign-sortie.py').write_text(
            'import sys\nfrom pathlib import Path\np=Path(sys.argv[-1])\np.write_text(p.read_text()+"\\n# signed-by-fixture\\n")\n')
        shutil.copy(ROOT / '.gitignore', cls.supplier)
        cls.git('init', '-b', 'main', cls.supplier)
        cls.git('-C', cls.supplier, 'add', '.')
        cls.git('-C', cls.supplier, '-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.invalid',
                'commit', '-m', 'Candidate supplier')
        cls.pin = cls.git('-C', cls.supplier, 'rev-parse', 'HEAD').stdout.strip()

    @classmethod
    def tearDownClass(cls):
        cls.temporary.cleanup()

    @staticmethod
    def git(*args):
        return subprocess.run(['git', *map(str, args)], check=True, capture_output=True, text=True, timeout=30)

    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(dir=self.base)
        self.addCleanup(self.temporary.cleanup)
        self.work = Path(self.temporary.name)
        self.env = github_fixture(self.work)
        self.env.pop('ONBOARD_PERMISSION', None)
        self.env.pop('ONBOARD_INVITATION', None)
        self.destination = self.work / 'install'
        self.inputs = json.loads((ROOT / 'examples/consumer/render-inputs.json').read_text())
        self.inputs.update(directory=str(self.destination), anwisa_pin=self.pin)
        self.receipt = self.work / 'inputs.json'
        self.binary = self.work / 'sortie'
        build = re.search(r'^## Sortie build: (\S+)$',
                          (ROOT / 'scripts/anwisa/mac/README.md').read_text(), re.M)[1]
        self.binary.write_text(BINARY.replace('@BUILD@', build))
        self.binary.chmod(0o755)

    def onboard(self, entrypoint=ONBOARD):
        self.receipt.write_text(json.dumps(self.inputs))
        self.calls = self.work / (self.destination.name + '-github-calls.jsonl')
        # run-tests.ps1 owns the file deadline and cleans up the process tree on timeout.
        return subprocess.run(['pwsh', '-NoProfile', '-File', str(entrypoint), '-InputsFile', str(self.receipt),
                               '-SortieBinary', str(self.binary), '-AnwisaSource', str(self.supplier),
                               '-RepositorySource', str(self.supplier)],
                              env={**self.env, 'ONBOARD_CALLS': str(self.calls)},
                              capture_output=True, text=True)

    def test_reviewer_access_and_state_labels_through_pinned_install(self):
        """3.1 rename, release A: every label the installed writers add exists after onboarding."""
        pairs = {e['role']: e for e in json.loads((ROOT / 'scripts/anwisa/mac/label-names.json').read_text())['labels']}
        roles = ('active', 'handoff', 'done', 'stuck')
        legacy, renamed = ([pairs[r][s] for r in roles] for s in ('legacy', 'anwisa'))
        half = legacy[:2] + renamed[2:]
        # Exercise each accepted access path in a catalog case to reuse its full install.
        # (written_labels, repository catalog, installs?, permission, invitation)
        cases = [
            (None, [], True, 'write', 'none'),
            ('anwisa', [], True, 'maintain', 'none'),
            (None, legacy, True, 'admin', 'none'),
            ('anwisa', renamed, True, 'read', 'write'),
            (None, legacy + renamed, True, 'write', 'none'),
            ('anwisa', legacy + renamed, True, 'write', 'none'),
            (None, renamed, False, 'write', 'none'),
            ('anwisa', legacy, False, 'write', 'none'),
            (None, half, False, 'write', 'none'),
            ('anwisa', half, False, 'write', 'none'),
        ]
        for case, (written, repository, installs, role, invitation) in enumerate(cases):
            with self.subTest(written=written, repository=repository, role=role, invitation=invitation):
                self.destination = self.work / ('labels-' + str(case))
                self.inputs['directory'] = str(self.destination)
                self.inputs.pop('written_labels', None)
                if written:
                    self.inputs['written_labels'] = written
                self.env.update(ONBOARD_LABELS='\n'.join(repository),
                                ONBOARD_PERMISSION=role, ONBOARD_INVITATION=invitation)
                entrypoint = ROOT / 'scripts/sortie/onboard.ps1' if role == 'maintain' else ONBOARD
                result = self.onboard(entrypoint)
                made = [args[2] for args in map(json.loads, self.calls.read_text().splitlines())
                        if args[:2] == ['label', 'create']] if self.calls.exists() else []
                writers = renamed if written else legacy
                if not installs:
                    self.assertNotEqual(result.returncode, 0, result.stdout)
                    self.assertIn('would write absent labels', result.stderr)
                    self.assertFalse(self.destination.exists(), result.stdout + result.stderr)
                    self.assertEqual(made, [])
                    continue
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                clone = self.destination / 'anwisa'
                self.assertEqual(self.git('-C', clone, 'rev-parse', 'HEAD').stdout.strip(), self.pin)
                self.assertEqual(self.git('-C', clone, 'status', '--porcelain').stdout, '')
                self.assertNotEqual(self.git('-C', clone, 'rev-parse', '--abbrev-ref', 'HEAD').stdout.strip(), 'main')
                rendered = json.loads((self.destination / 'render-inputs.json').read_text())
                self.assertEqual(rendered['trusted_authors'], self.inputs['trusted_authors'])
                self.assertTrue((self.destination / 'repo/.git').is_dir())
                self.assertIn('# signed-by-fixture', (self.destination / 'bin/sortie').read_text())
                self.assertEqual([name for name in made if name in legacy + renamed], writers)
                self.assertIn('anwisa:stage-review', made)
                workflow = (self.destination / 'WORKFLOW.md').read_text()
                self.assertIn('\n  handoff_state: ' + pairs['handoff']['anwisa' if written else 'legacy'] + '\n',
                              workflow)
                # Every label the rendered engine settings and reaction hook add exists after onboarding.
                targets = set(re.findall(r'^\s*(?:handoff_state|target_state|escalation_label): (\S+)$', workflow, re.M))
                hook = (self.destination / 'hooks/reaction-triage.sh').read_text()
                targets |= set(re.findall(r'^(?:ACTIVE|HANDOFF|STUCK)="([^"]+)"$', hook, re.M))
                self.assertEqual(targets, set(writers))
                self.assertLessEqual(targets, set(made + repository))

    def test_missing_read_only_and_unavailable_reviewer_access_fail_before_install(self):
        for role, invitation in [('none', 'none'), ('read', 'read'), ('unavailable', 'unavailable')]:
            with self.subTest(role=role, invitation=invitation):
                self.destination = self.work / ('refused-' + role)
                self.inputs['directory'] = str(self.destination)
                self.env.update(ONBOARD_PERMISSION=role, ONBOARD_INVITATION=invitation)
                result = self.onboard(ROOT / 'scripts/sortie/onboard.ps1' if role == 'read' else ONBOARD)
                self.assertNotEqual(result.returncode, 0, result.stdout)
                self.assertIn('needs write access', result.stderr)
                self.assertFalse(self.destination.exists(), result.stdout + result.stderr)

    def test_existing_install_is_not_overwritten(self):
        self.destination.mkdir()
        sentinel = self.destination / 'keep'
        sentinel.write_text('owner data')
        result = self.onboard()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('never overwritten', result.stderr)
        self.assertEqual(sentinel.read_text(), 'owner data')
        self.assertFalse(self.calls.exists())

    def test_profile_files_install_beside_onboarded_paths_but_never_over_them(self):
        """Onboarding adds bin/sortie and the repo and anwisa clones after the render; a profile cannot take them."""
        profile = self.work / 'profile'
        for relative in ('bin/helper.sh', 'repo/notes.txt'):
            (profile / relative).parent.mkdir(parents=True, exist_ok=True)
            (profile / relative).write_text('#!/bin/sh\n')
        for files, error in [(['bin/helper.sh'], None),
                             (['repo/notes.txt'], 'repo/notes.txt is inside repo/, the clone onboarding creates')]:
            with self.subTest(files=files):
                (profile / 'anwisa-profile.json').write_text(json.dumps({'files': files}))
                self.destination = self.work / ('install-' + str(error is None))
                self.inputs.update(directory=str(self.destination), profile_dirs=[str(profile)])
                result = self.onboard()
                if error is None:
                    self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                    self.assertEqual((self.destination / 'bin/helper.sh').read_text(), '#!/bin/sh\n')
                    self.assertIn('# signed-by-fixture', (self.destination / 'bin/sortie').read_text())
                else:
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn(error, result.stderr)
                    self.assertFalse(self.destination.exists())

    def test_receipt_cli_preserves_trust_and_can_be_replayed_by_installed_drift(self):
        self.receipt.write_text(json.dumps(self.inputs))
        preview = self.work / 'preview'
        result = subprocess.run([sys.executable, '-B', RENDER, '--inputs', self.receipt, '--output', preview],
                                capture_output=True, text=True, timeout=30)
        self.assertEqual(result.returncode, 0, result.stderr)
        workflow = (preview / 'WORKFLOW.md').read_text()
        trust_line = next(line.strip() for line in workflow.splitlines() if line.strip().startswith('trusted_authors:'))
        self.assertEqual(trust_line, 'trusted_authors: ["example-owner", "example-reviewer"]')
        self.assertIn("TRUSTED='[\"example-owner\", \"example-reviewer\"]'",
                      (preview / 'hooks/trusted-comments.sh').read_text())
        for prompt in ('review.md',):
            self.assertIn('-ExpectedLogin example-reviewer', (preview / 'prompts' / prompt).read_text())
        replay = self.work / 'replay'
        result = subprocess.run([sys.executable, '-B', RENDER, '--inputs', preview / 'render-inputs.json',
                                 '--output', replay], capture_output=True, text=True, timeout=30)
        self.assertEqual(result.returncode, 0, result.stderr)
        for path in preview.rglob('*'):
            if path.is_file():
                self.assertEqual(path.read_bytes(), (replay / path.relative_to(preview)).read_bytes())

    def test_empty_trust_and_mixed_cli_settings_are_rejected(self):
        self.inputs['trusted_authors'] = []
        self.receipt.write_text(json.dumps(self.inputs))
        for options in [[], ['--repo', 'other/repo']]:
            result = subprocess.run([sys.executable, '-B', RENDER, '--inputs', self.receipt,
                                     '--output', self.work / 'preview', *options],
                                    capture_output=True, text=True, timeout=30)
            self.assertNotEqual(result.returncode, 0)
            self.assertFalse((self.work / 'preview').exists())


if __name__ == '__main__':
    unittest.main()
