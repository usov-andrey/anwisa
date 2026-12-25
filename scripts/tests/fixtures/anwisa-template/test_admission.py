"""Admission at the real patched tracker, poll and CLI boundaries, plus install receipts."""
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

REPO = Path(sys.argv.pop(1)).resolve()
spec = importlib.util.spec_from_file_location('ci', REPO / 'scripts/anwisa/ci.py')
ci = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ci)
spec = importlib.util.spec_from_file_location('render', ci.TEMPLATE / 'render.py')
render = importlib.util.module_from_spec(spec)
spec.loader.exec_module(render)


class Admission(unittest.TestCase):
    @unittest.skipUnless(os.environ.get('SORTIE_SOURCE_DIR'),
                         'Go integration runs in anwisa-template with its pinned upstream source')
    def test_real_patched_sortie(self):
        # The dedicated template CI supplies upstream and Go. Ordinary offline
        # verify still checks every install receipt without introducing network/tool setup.
        with tempfile.TemporaryDirectory(prefix='sortie-admission-') as scratch:
            scratch = Path(scratch)
            source = os.environ['SORTIE_SOURCE_DIR']
            output = scratch / 'source'
            # Reuse production archive/patch path; suppress unrelated build suites here.
            original = ci.run
            def build_step(label, args, **kwargs):
                if args[0] == 'git':
                    original(label, args, **kwargs)
            ci.run = build_step
            try:
                ci.build(Path(source), output)
            finally:
                ci.run = original
            subprocess.run(['go', 'test', './internal/scm/github', './internal/orchestrator',
                            './cmd/sortie', '-count=1', '-timeout=90s', '-run', '^TestAdmission_'],
                           cwd=output, check=True, timeout=120, env=ci.go_test_env())

    def test_each_install_preserves_its_admission_settings(self):
        with tempfile.TemporaryDirectory(prefix='sortie-admission-render-') as scratch:
            for name in ['golden', 'anwisa', 'readability']:
                with self.subTest(name=name):
                    out = Path(scratch) / name
                    args = dict(repo='owner/' + name, directory='/tmp/sortie-' + name, name=name,
                                slots=3, anwisa_pin='a' * 40, trusted_authors=['owner-login', 'reviewer-login'], reviewer_login='reviewer-login')
                    render.render(out, **args)
                    receipt = json.loads((out / 'render-inputs.json').read_text())
                    self.assertEqual(receipt['admission']['wip_limit'], 4)
                    receipt['admission'].update(wip_limit=6, ready_labels=['ready:custom'], remainders=True, owner_login='human')
                    inputs = Path(scratch) / (name + '.json')
                    inputs.write_text(json.dumps(receipt))
                    # The updater uses the same receipt render boundary; no live install edits.
                    fresh = Path(scratch) / (name + '-updated')
                    render.render_inputs(inputs, fresh)
                    workflow = (fresh / 'WORKFLOW.md').read_text()
                    admission = json.loads(next(line.split('admission: ', 1)[1]
                                                for line in workflow.splitlines() if line.startswith('  admission: ')))
                    self.assertEqual(admission['wip_limit'], 6)
                    self.assertNotIn('ready_labels', admission)
                    self.assertNotIn('remainders', admission)
                    self.assertNotIn('ready:custom', workflow)
                    self.assertEqual(admission['owner_login'], 'human')
                    self.assertEqual(admission['active_label'], 'anwisa:sortie')
                    self.assertEqual(admission['parking_labels'], ['anwisa:sortie-stuck', 'anwisa:stuck'])
                    report = (fresh / 'check-extra.sh').read_text()
                    self.assertIn('"$d/bin/sortie" wip "$d/WORKFLOW.md"', report)
                    self.assertNotIn('wip_limit=', report)
                    self.assertEqual(json.loads((fresh / 'render-inputs.json').read_text())['admission'],
                                     {'wip_limit': 6, 'owner_login': 'human'})

    def test_parking_migration_runs_through_installed_updater(self):
        spec = importlib.util.spec_from_file_location('update_fixture', Path(__file__).with_name('test_install_update.py'))
        module = importlib.util.module_from_spec(spec)
        sys.argv.insert(1, str(REPO))
        spec.loader.exec_module(module)

        class ParkingUpdate(module.InstallUpdateFixture):
            """This tree's template is installed from the fixture's own supplier repository."""

            def runTest(self):
                # The one-time repair of dual-labelled parks runs on the install's next run,
                # before any newer target exists; a failed read leaves it to retry.
                parked = self.base / 'parked.json'
                issues = [dict(number=n, state='open', labels=[{'name': label} for label in labels])
                          for n, labels in [(1, ['anwisa:sortie', 'anwisa:active', 'anwisa:sortie-stuck']),
                                            (2, ['anwisa:active', 'anwisa:stuck']),
                                            (3, ['anwisa:sortie']), (4, ['anwisa:sortie-stuck'])]]
                parked.write_text(json.dumps(issues))
                state = self.install / '.watchdog/install-update'
                self.assertIn('held (gh failed', self.update(FIXTURE_PARKED_ISSUES=str(parked), FIXTURE_PARKING_READ_FAIL='1'))
                self.assertFalse((state / 'parking-labels-v1').exists())
                self.assertEqual(json.loads(parked.read_text()), issues)
                self.assertIn('current at ', self.update(FIXTURE_PARKED_ISSUES=str(parked)))
                self.assertTrue((state / 'parking-labels-v1').exists())
                result = json.loads(parked.read_text())
                self.assertEqual([[item['name'] for item in issue['labels']] for issue in result],
                                 [['anwisa:sortie-stuck'], ['anwisa:stuck'], ['anwisa:sortie'], ['anwisa:sortie-stuck']])
                # A subsequent owner requeue is left alone by this one-time migration.
                result[0]['labels'] = [{'name': 'anwisa:sortie'}]
                parked.write_text(json.dumps(result))
                self.assertIn('current at ', self.update(FIXTURE_PARKED_ISSUES=str(parked)))
                self.assertEqual(json.loads(parked.read_text()), result)

                self.candidate()
                target, version = module.InstallUpdate.binary_target(self)
                self.assertIn(target[:7] + ' installed; backup ', self.update())
                self.assertEqual(self.head(), target)
                self.assertEqual(self.receipt()['admission'], {'wip_limit': 4, 'owner_login': 'owner'})
                self.assertIn('current at ', self.update(FIXTURE_PARKED_ISSUES=str(parked)))
                self.assertEqual(json.loads(parked.read_text()), result)
                self.assertEqual(self.drift(), module.NO_DRIFT)
                self.assertEqual(subprocess.check_output([str(self.install / 'bin/sortie'), '--version'],
                                                        text=True).strip(), 'sortie ' + version)

        result = unittest.TestResult()
        ParkingUpdate().run(result)
        self.assertEqual(result.errors + result.failures, [], str(result.errors + result.failures))


if __name__ == '__main__':
    unittest.main()
