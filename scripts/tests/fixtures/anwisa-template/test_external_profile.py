"""A receipt from the built-in profile era cannot render without an external profile."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(sys.argv.pop(1))
TEMPLATE = ROOT / 'scripts/anwisa/mac'


class ExternalProfile(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.base = Path(temporary.name).resolve()

    def render(self, output, *options):
        return subprocess.run([sys.executable, '-B', str(TEMPLATE / 'render.py'), '--output', str(output),
                               *map(str, options)], capture_output=True, text=True, timeout=30)

    def test_legacy_receipt_requires_an_external_profile(self):
        receipt = self.base / 'receipt.json'
        inputs = json.loads((ROOT / 'examples/consumer/render-inputs.json').read_text())
        for index, profiles in enumerate(({}, {'profile_dirs': []}, {'profile_dirs': ['games']})):
            with self.subTest(profiles=profiles):
                receipt.write_text(json.dumps(dict(inputs, games=True, **profiles)))
                output = self.base / f'failed-{index}'
                result = self.render(output, '--inputs', receipt)
                self.assertEqual(result.returncode, 2, result.stderr)
                self.assertIn('--profile-dir', result.stderr)
                self.assertFalse(output.exists())


if __name__ == '__main__':
    unittest.main()
