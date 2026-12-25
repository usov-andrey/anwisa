"""Exercise the rendered CLI with a made-up repository and fake GitHub responses."""
from datetime import datetime, timezone
import json
import os
import re
import shlex
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(sys.argv.pop(1)).resolve()
# Made-up accounts; the template has no built-in owner or reviewer.
OWNER_ARGS = ['--trusted-author', 'owner-login', '--trusted-author', 'reviewer-login', '--reviewer-login', 'reviewer-login']
# The CLI runs nine hours east of UTC, so a local time written with a Z suffix misses the send window.
# A POSIX zone string needs no zone database on the runner.
ZONE = {'TZ': 'JST-9'}


class Handoff(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.base = Path(self.temp.name)
        self.install = self.base / 'install'
        subprocess.run([sys.executable, '-B', str(ROOT / 'scripts/anwisa/mac/render.py'),
                        '--repo', 'example/widget', '--dir', str(self.install), '--name', 'widget',
                        '--slots', '2', '--output', str(self.install), *OWNER_ARGS], check=True, capture_output=True)
        self.repo = self.install / 'repo'
        self.repo.mkdir()
        subprocess.run(['git', 'init', '-q', '-b', 'main', str(self.repo)], check=True)
        (self.repo / '.anwisa').mkdir()
        (self.repo / '.anwisa/handoff.json').write_text(json.dumps({'acceptance_command': [sys.executable, '-c',
            'import sys; sys.exit(0 if "acceptance: []" in sys.stdin.read() else 1)']}))
        subprocess.run(['git', '-C', str(self.repo), 'add', '.'], check=True)
        subprocess.run(['git', '-C', str(self.repo), '-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.invalid', 'commit', '-qm', 'Fixture'], check=True)
        self.default_branch = 'main'
        self.issue = {'title': "Widget's work", 'state': 'open', 'body': '## Acceptance\n```yaml\nacceptance: []\n```\n',
                      'labels': [{'name': 'type:feature'}, {'name': 'area:tools'}],
                      'assignees': [], 'milestone': {'state': 'open', 'title': 'Soon'}}
        self.prs = []
        self.branches = []
        self.bin = self.base / 'bin'
        self.bin.mkdir()
        gh = self.bin / 'gh'
        gh.write_text('#!' + sys.executable + '\n' + '''import json, os, sys
from pathlib import Path
base = Path(os.environ['FAKE_GH'])
args = sys.argv
if '--method' in args:
    if (base / 'write-fails').exists():
        sys.exit(1)
    target = base / 'writes.json'
    writes = json.loads(target.read_text()) if target.exists() else []
    writes.append({'method': args[args.index('--method') + 1], 'path': args[2], 'payload': json.loads(sys.stdin.read() or 'null')})
    target.write_text(json.dumps(writes))
    print('{}')
elif '/pulls?' in args[2]:
    print((base / 'prs.json').read_text())
elif '/branches?' in args[2]:
    print((base / 'branches.json').read_text())
elif '/issues/' in args[2]:
    print((base / 'issue.json').read_text())
else:
    print((base / 'repository.json').read_text())
''')
        gh.chmod(0o755)

    def run_cli(self):
        (self.base / 'repository.json').write_text(json.dumps({'default_branch': self.default_branch}))
        (self.base / 'issue.json').write_text(json.dumps(self.issue))
        (self.base / 'prs.json').write_text(json.dumps(self.prs))
        (self.base / 'branches.json').write_text(json.dumps(self.branches))
        return subprocess.run([sys.executable, '-B', str(self.install / 'send-to-work.py'), '42',
                               '--repo-root', str(self.repo)], text=True, capture_output=True,
                              env=dict(os.environ, PATH=str(self.bin) + os.pathsep + os.environ['PATH'], FAKE_GH=str(self.base),
                                       **ZONE))

    def pr(self, **changes):
        pr = {'number': 7, 'body': 'Closes #42\n', 'draft': False,
              'head': {'ref': 'feature/issue-42', 'repo': {'full_name': 'example/widget'}}}
        pr.update(changes)
        self.prs = [pr]

    def test_failures(self):
        cases = [({'body': ''}, 'Acceptance:'), ({'body': '## Acceptance\n```yaml\ninvalid\n```'}, 'parser rejected'),
                 ({'body': self.issue['body'] * 2}, 'exactly one'),
                 ({'labels': []}, 'type:*'), ({'labels': []}, 'area:*'),
                 ({'milestone': None}, 'open milestone'), ({'milestone': {'state': 'closed'}}, 'open milestone'),
                 ({'labels': self.issue['labels'] + [{'name': 'no-roadmap'}]}, 'no-roadmap'),
                 ({'assignees': [{'login': 'EXAMPLE'}]}, 'Unassign')]
        original = dict(self.issue)
        for changes, message in cases:
            with self.subTest(changes=changes, message=message):
                self.issue = dict(original, **changes)
                result = self.run_cli()
                self.assertNotEqual(result.returncode, 0, result.stdout)
                self.assertIn(message, result.stderr)
                self.assertFalse((self.base / 'writes.json').exists())

    def handoff(self, **extra):
        config = json.loads((self.repo / '.anwisa/handoff.json').read_text())
        config.update(extra)
        (self.repo / '.anwisa/handoff.json').write_text(json.dumps(config))

    def test_milestone_requirement_switch(self):
        original = dict(self.issue)
        # Explicit true behaves as the default: no milestone is refused.
        self.handoff(milestone_required=True)
        self.issue = dict(original, milestone=None)
        result = self.run_cli()
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn('open milestone', result.stderr)
        self.assertFalse((self.base / 'writes.json').exists())
        # Off: an issue without a milestone is submitted.
        self.handoff(milestone_required=False)
        result = self.run_cli()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn('milestone', result.stderr)
        writes = json.loads((self.base / 'writes.json').read_text())
        self.assertEqual(writes[0]['path'], 'repos/example/widget/issues/42/labels')
        (self.base / 'writes.json').unlink()
        # Off still checks a milestone that is set, and the no-roadmap label.
        for changes in ({'milestone': {'state': 'closed', 'title': 'Old'}},
                        {'milestone': {'state': 'open', 'title': 'No-Roadmap'}},
                        {'milestone': None, 'labels': original['labels'] + [{'name': 'no-roadmap'}]}):
            with self.subTest(changes=changes):
                self.issue = dict(original, **changes)
                result = self.run_cli()
                self.assertNotEqual(result.returncode, 0, result.stdout)
                self.assertIn('open milestone', result.stderr)
                self.assertFalse((self.base / 'writes.json').exists())
        # Only a JSON boolean switches; anything else is refused by name.
        self.issue = dict(original)
        for value in ('false', 0, None):
            with self.subTest(value=value):
                self.handoff(milestone_required=value)
                result = self.run_cli()
                self.assertNotEqual(result.returncode, 0, result.stdout)
                self.assertIn('milestone_required', result.stderr)
                self.assertFalse((self.base / 'writes.json').exists())

    def test_aggregates_failures(self):
        self.issue.update(body='', labels=[], milestone=None, assignees=[{'login': 'example'}])
        self.pr(draft=True, body='details')
        result = self.run_cli()
        self.assertNotEqual(result.returncode, 0)
        for message in ('Acceptance:', 'parser rejected', 'type:*', 'area:*', 'open milestone', 'Unassign', 'is draft', 'start its body'):
            self.assertIn(message, result.stderr)
        self.assertFalse((self.base / 'writes.json').exists())

    def test_defect_source(self):
        message = ('Add one found-by:* label: found-by:owner when the owner saw the defect first, '
                   'found-by:agent or found-by:audit otherwise.')
        cases = [('type:defect', [], False),
                 ('type:defect', ['found-by:owner', 'found-by:agent'], False),
                 ('type:defect', ['found-by:audit'], True),
                 ('type:task', [], True)]
        writes = self.base / 'writes.json'
        for kind, sources, allowed in cases:
            with self.subTest(kind=kind, sources=sources):
                writes.unlink(missing_ok=True)
                self.issue['labels'] = [{'name': label} for label in [kind, 'area:tools', *sources]]
                result = self.run_cli()
                if allowed:
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertEqual(json.loads(writes.read_text()), [
                        {'method': 'POST', 'path': 'repos/example/widget/issues/42/labels',
                         'payload': {'labels': ['status:next']}}])
                else:
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn(message, result.stderr)
                    self.assertFalse(writes.exists())

    def test_code_failures(self):
        for changes, message in [({'draft': True}, 'is draft'), ({'body': 'Details\nCloses #42'}, 'start its body'),
                                 ({'head': {'ref': 'owner-work', 'repo': {'full_name': 'example/widget'}}}, 'git branch -m owner-work feature/issue-42')]:
            with self.subTest(changes=changes):
                self.pr(**changes)
                result = self.run_cli()
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(message, result.stderr)
                self.assertFalse((self.base / 'writes.json').exists())
        self.prs = []
        subprocess.run(['git', '-C', str(self.repo), 'checkout', '-q', '-b', 'feature/issue-42'], check=True)
        result = self.run_cli()
        self.assertIn('Create an open PR', result.stderr)
        self.assertIn('--title ' + shlex.quote(self.issue['title']), result.stderr)

    def test_code_must_be_pushed(self):
        branch = 'feature/issue-42'
        remote = self.base / 'origin.git'
        subprocess.run(['git', 'init', '-q', '--bare', str(remote)], check=True)
        subprocess.run(['git', '-C', str(self.repo), 'remote', 'add', 'origin', str(remote)], check=True)
        subprocess.run(['git', '-C', str(self.repo), 'switch', '-q', '-c', branch], check=True)
        self.pr()

        def remote_response():
            tip = subprocess.run(['git', '--git-dir', str(remote), 'rev-parse', 'refs/heads/' + branch],
                                 text=True, capture_output=True)
            self.branches = [] if tip.returncode else [{'name': branch, 'commit': {'sha': tip.stdout.strip()}}]
            self.prs[0]['head']['sha'] = tip.stdout.strip() if not tip.returncode else None

        def rejected():
            remote_response()
            result = self.run_cli()
            self.assertNotEqual(result.returncode, 0, result.stdout)
            self.assertIn('Push the code: git push -u origin ' + branch, result.stderr)
            self.assertFalse((self.base / 'writes.json').exists())

        # A local-only branch cannot supply the PR until it has been pushed.
        rejected()
        subprocess.run(['git', '-C', str(self.repo), 'push', '-q', '-u', 'origin', branch], check=True)
        (self.repo / 'code.txt').write_text('Owner-accepted session code')
        subprocess.run(['git', '-C', str(self.repo), 'add', 'code.txt'], check=True)
        subprocess.run(['git', '-C', str(self.repo), '-c', 'user.name=Fixture',
                        '-c', 'user.email=fixture@example.invalid', 'commit', '-qm', 'Session code'], check=True)
        # The open PR still contains the old remote tip.
        rejected()
        subprocess.run(['git', '-C', str(self.repo), 'push', '-q', 'origin', branch], check=True)
        remote_response()
        result = self.run_cli()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads((self.base / 'writes.json').read_text()), [
            {'method': 'POST', 'path': 'repos/example/widget/issues/42/labels',
             'payload': {'labels': ['status:next']}}])

    def test_remote_branch_repair(self):
        self.pr(head={'ref': 'owner-work', 'repo': {'full_name': 'example/widget'}})
        self.branches = [{'name': 'owner-work'}]
        result = self.run_cli()
        self.assertNotEqual(result.returncode, 0)
        for command in ('git fetch origin owner-work:refs/heads/owner-work',
                        'git branch -m owner-work feature/issue-42',
                        'git push -u origin feature/issue-42', 'gh pr close 7',
                        'git push origin --delete owner-work',
                        '--title ' + shlex.quote(self.issue['title'])):
            self.assertIn(command, result.stderr)
        self.branches.append({'name': 'feature/issue-42'})
        result = self.run_cli()
        self.assertIn('git merge --no-edit owner-work', result.stderr)
        self.assertNotIn('git branch -m owner-work', result.stderr)
        self.assertFalse((self.base / 'writes.json').exists())

    def test_success_and_rename_and_no_code(self):
        for code, label in [(True, 'status:next'), (True, 'work:ready'), (False, 'work:ready')]:
            with self.subTest(code=code, label=label):
                self.prs = []
                if code:
                    self.pr()
                settings = self.install / 'label-names.json'
                values = json.loads(settings.read_text())
                values['ready_label'] = label
                settings.write_text(json.dumps(values))
                (self.base / 'writes.json').unlink(missing_ok=True)
                result = self.run_cli()
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stdout.splitlines()[0], 'Issue #42 sent to the factory.')
                self.assertEqual(json.loads((self.base / 'writes.json').read_text()), [{'method': 'POST', 'path': 'repos/example/widget/issues/42/labels', 'payload': {'labels': [label]}}])

    def test_task_only_unrelated_checkout(self):
        for branch in ('feature/issue-100', 'work/issue/100', 'trunk', 'develop'):
            with self.subTest(branch=branch):
                self.default_branch = branch if branch in ('trunk', 'develop') else 'main'
                subprocess.run(['git', '-C', str(self.repo), 'switch', '-q', '-C', branch], check=True)
                self.branches = [{'name': branch}]
                (self.repo / 'unrelated.txt').write_text('Unrelated session work')
                (self.base / 'writes.json').unlink(missing_ok=True)
                result = self.run_cli()
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertNotIn(branch, result.stderr)
                self.assertEqual(json.loads((self.base / 'writes.json').read_text()), [{'method': 'POST', 'path': 'repos/example/widget/issues/42/labels', 'payload': {'labels': ['status:next']}}])
        subprocess.run(['git', '-C', str(self.repo), 'switch', '-q', '-C', 'feature/issue-42'], check=True)
        self.pr()
        (self.base / 'writes.json').unlink(missing_ok=True)
        result = self.run_cli()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('uncommitted files', result.stderr)
        self.assertFalse((self.base / 'writes.json').exists())

    def test_installed_instruction(self):
        self.assertTrue((self.install / 'queue-child.py').exists())
        self.assertTrue((self.install / 'send-to-work.py').exists())
        text = (self.install / 'handoff.md').read_text()
        self.assertIn('send-to-work.py', text)
        self.assertIn('owner', text)
        self.assertNotIn('status:next', text)
        line = f'For task hand-over to Sortie, follow [the shared instruction]({self.install}/handoff.md).'
        self.assertIn(line, text)
        self.assertIn(line, (ROOT / 'scripts/anwisa/mac/README.md').read_text().replace('@DIR@', str(self.install)))
        self.assertFalse((self.install / 'AGENTS.md').exists())


class FollowUp(unittest.TestCase):
    """What a successful send tells the calling session to do next; reuses the hand-over fixture."""
    setUp, run_cli = Handoff.setUp, Handoff.run_cli

    def test_success_names_interval_command_and_stop(self):
        # The zone really applies to the CLI's interpreter; otherwise UTC hides a local stamp.
        zone = subprocess.run([sys.executable, '-c', 'import time; print(time.strftime("%z"))'],
                              env=dict(os.environ, **ZONE), capture_output=True, text=True, check=True)
        self.assertEqual(zone.stdout.strip(), '+0900')
        for branch in ('main', 'trunk'):
            with self.subTest(branch=branch):
                self.default_branch = branch
                subprocess.run(['git', '-C', str(self.repo), 'switch', '-q', '-C', branch], check=True)
                before = datetime.now(timezone.utc).replace(microsecond=0)
                result = self.run_cli()
                after = datetime.now(timezone.utc)
                self.assertEqual(result.returncode, 0, result.stderr)
                first, *rest = result.stdout.splitlines()
                self.assertEqual(first, 'Issue #42 sent to the factory.')
                self.assertLessEqual(len(rest), 5)
                text = '\n'.join(rest)
                # The send time bounds the merge that counts: a reopened issue reuses its branch,
                # so a PR merged before this send must not end the follow-up.
                stamps = set(re.findall(r'\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z', text))
                self.assertEqual(len(stamps), 1, text)
                sent_at = stamps.pop()
                stamp = datetime.strptime(sent_at, '%Y-%m-%dT%H:%M:%SZ').replace(tzinfo=timezone.utc)
                self.assertTrue(before <= stamp <= after, (before, sent_at, after))
                for part in ('check issue #42 every 6 hours', f'until its change is merged into {branch}',
                             'schedule a check in 6 hours',
                             'Check (read-only), issue first: gh issue view 42 -R example/widget --json state,stateReason && '
                             f'gh pr list -R example/widget --head feature/issue-42 --base {branch} '
                             '--state all --json number,state,mergedAt',
                             f'Stop when that PR list shows a PR with state MERGED and mergedAt later than {sent_at} '
                             f'(this send): the change has reached {branch}. A PR merged before the send does not count.',
                             f'Also stop if the issue shows state CLOSED and no PR was merged after {sent_at}: report '
                             'to the user that issue #42 was closed without a merge.'):
                    self.assertIn(part, text)

    def test_nothing_sent_prints_no_follow_up(self):
        # A refused hand-over, then a valid one whose label write fails.
        body = self.issue['body']
        self.issue['body'] = ''
        rejected = self.run_cli()
        self.issue['body'] = body
        (self.base / 'write-fails').touch()
        unwritten = self.run_cli()
        for result in (rejected, unwritten):
            self.assertNotEqual(result.returncode, 0, result.stdout)
            self.assertEqual(result.stdout, '')
            self.assertNotIn('6 hours', result.stderr)
            self.assertNotIn('sent to the factory', result.stderr)
        self.assertFalse((self.base / 'writes.json').exists())


if __name__ == '__main__':
    unittest.main()
