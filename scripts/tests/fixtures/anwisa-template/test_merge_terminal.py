"""Closed handoffs through the patched engine and the one-off label-only repair."""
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


class MergeTerminal(unittest.TestCase):
    @unittest.skipUnless(os.environ.get('SORTIE_SOURCE_DIR'), 'template CI supplies pinned upstream and Go')
    def test_patched_reconcile_with_both_rendered_label_sets(self):
        ci = module('ci', REPO / 'scripts/anwisa/ci.py')
        render = module('render', ci.TEMPLATE / 'render.py')
        with tempfile.TemporaryDirectory(prefix='merge-terminal-') as scratch:
            scratch = Path(scratch)
            output = scratch / 'source'
            original = ci.run
            def patch_step(label, args, **kwargs):
                if args[0] == 'git':
                    original(label, args, **kwargs)
            with mock.patch.object(ci, 'run', patch_step):
                ci.build(Path(os.environ['SORTIE_SOURCE_DIR']), output)
            for written in ('legacy', 'anwisa'):
                install = scratch / written
                render.render(install, repo='owner/repo', directory=str(install), name=written,
                              slots=1, written_labels=written, trusted_authors=['owner-login', 'reviewer-login'], reviewer_login='reviewer-login')
                result = subprocess.run(['go', 'test', './internal/orchestrator', '-count=1',
                                         '-timeout=90s', '-v', '-run', '^TestMergeCompletionClosed$'],
                                        cwd=output, capture_output=True, text=True, timeout=120,
                                        env=dict(os.environ, SORTIE_TEMPLATE_WORKFLOW=str(install / 'WORKFLOW.md')))
                self.assertEqual(result.returncode, 0, written + '\n' + result.stdout + result.stderr)
                self.assertIn('--- PASS: TestMergeCompletionClosed', result.stdout)

    def test_backfill_requires_closed_handoff_and_merged_closer(self):
        repair = module('backfill', REPO / 'scripts/anwisa/backfill-merge-terminal.py')
        for written in ('legacy', 'anwisa'):
            handoff = 'anwisa:sortie-review' if written == 'legacy' else 'anwisa:review'
            done = 'anwisa:sortie-done' if written == 'legacy' else 'anwisa:done'
            other = 'anwisa:review' if written == 'legacy' else 'anwisa:sortie-review'
            for scenario in ('merged', 'open', 'unmerged', 'dry-run', 'already-repaired'):
                with self.subTest(written=written, scenario=scenario):
                    labels = ['keep', handoff, other]
                    if scenario == 'already-repaired':
                        labels = ['keep', done]
                    calls = []
                    def api(endpoint, method='GET', payload=None):
                        nonlocal labels
                        calls.append((endpoint, method, payload))
                        if endpoint == 'graphql':
                            return {'data': {'repository': {'issue': {'closedByPullRequestsReferences': {
                                'nodes': [{'number': 10, 'merged': scenario != 'unmerged',
                                           'repository': {'nameWithOwner': 'other/repo'}}],
                                'pageInfo': {'hasNextPage': False}}}}}}
                        if method == 'GET':
                            return {'state': 'open' if scenario == 'open' else 'closed',
                                    'labels': [{'name': l} for l in labels]}
                        if method == 'POST':
                            labels += [l for l in payload['labels'] if l not in labels]
                        elif method == 'DELETE':
                            from urllib.parse import unquote
                            labels.remove(unquote(endpoint.rsplit('/', 1)[-1]))
                    with mock.patch.object(repair, 'api', api):
                        result = repair.repair('owner/repo', 7, [handoff, other], done, scenario != 'dry-run')
                    writes = [(e, m) for e, m, _ in calls if m != 'GET' and e != 'graphql']
                    if scenario == 'merged':
                        self.assertEqual(result['status'], 'repaired')
                        self.assertEqual(labels, ['keep', done])
                        self.assertEqual([m for _, m in writes], ['POST', 'DELETE', 'DELETE'])
                    else:
                        self.assertEqual(writes, [])
                    self.assertFalse(any('/comments' in e for e, _, _ in calls))

    def test_backfill_cli_requires_caller_repository_context(self):
        import contextlib
        import io
        repair = module('backfill', REPO / 'scripts/anwisa/backfill-merge-terminal.py')
        calls = []
        def api(endpoint, method='GET', payload=None):
            calls.append((endpoint, method, payload))
            if endpoint == 'graphql':
                return {'data': {'repository': {'issues': {'nodes': [],
                        'pageInfo': {'hasNextPage': False}}}}}
            return [{'name': 'anwisa:sortie-done'}]
        with tempfile.TemporaryDirectory() as scratch, mock.patch.object(repair, 'api', api):
            report = Path(scratch) / 'report.json'
            with mock.patch.object(sys, 'argv', ['backfill', '--report', str(report)]), \
                    contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as error:
                repair.main()
            self.assertEqual(error.exception.code, 2)
            self.assertEqual(calls, [])
            with mock.patch.object(sys, 'argv', ['backfill', '--repo', 'owner/first', '--repo', 'owner/second',
                                                '--apply', '--report', str(report)]):
                self.assertEqual(repair.main(), 0)
            self.assertEqual([path for path, _, _ in calls if path != 'graphql'],
                             ['repos/owner/first/labels?per_page=100&page=1',
                              'repos/owner/second/labels?per_page=100&page=1'])
            self.assertTrue(report.exists())

    def test_backfill_snapshots_all_pages_and_both_handoff_names(self):
        repair = module('backfill', REPO / 'scripts/anwisa/backfill-merge-terminal.py')
        cursors = []
        def api(endpoint, method='GET', payload=None):
            self.assertEqual((endpoint, method), ('graphql', 'POST'))
            cursor = payload['variables']['after']
            cursors.append(cursor)
            return {'data': {'repository': {'issues': {
                'nodes': [{'number': 7 if cursor is None else 8}],
                'pageInfo': {'hasNextPage': cursor is None, 'endCursor': 'page2'}}}}}
        with mock.patch.object(repair, 'api', api):
            self.assertEqual(repair.candidates('owner/repo', ['handoff', 'alias']), [7, 8])
        self.assertEqual(cursors, [None, 'page2', None, 'page2'])


if __name__ == '__main__':
    unittest.main()
