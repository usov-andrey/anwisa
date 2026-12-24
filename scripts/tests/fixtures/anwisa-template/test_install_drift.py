"""Acceptance through rendered check.sh and before_run.sh, with offline local clones."""
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(sys.argv.pop(1)) / 'scripts/anwisa/mac'
HEALTH = 'installation - template:'
NO_DRIFT = HEALTH + ' no differences'


class InstalledDrift(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.base = Path(self.temp.name)
        self.source = self.base / 'source'
        shutil.copytree(ROOT, self.source / 'scripts/anwisa/mac', ignore=shutil.ignore_patterns('__pycache__'))
        (self.source / '.gitignore').write_text('.state/\n')
        self.git(self.source, 'init', '--quiet', '--initial-branch=main')
        self.git(self.source, 'add', '.')
        self.git(self.source, '-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.com',
                 'commit', '--quiet', '-m', 'Pinned template')
        self.pin = self.git(self.source, 'rev-parse', 'HEAD').strip()
        self.tools = self.base / 'tools'
        self.tools.mkdir()
        gh = self.tools / 'gh'
        gh.write_text('#!/bin/sh\nprintf \'{"labels":[]}\\n\'\n')
        gh.chmod(0o755)

    def git(self, clone, *args):
        return subprocess.check_output(['git', '-C', str(clone), *args], text=True,
                                       stderr=subprocess.PIPE)

    def before_run(self, output, workspace):
        return subprocess.run(['sh', str(output / 'hooks/before_run.sh')], cwd=workspace,
                              env={**os.environ, 'SORTIE_ISSUE_IDENTIFIER': '42',
                                   'PATH': str(self.tools) + os.pathsep + os.environ['PATH']},
                              capture_output=True, text=True, timeout=30)

    def install(self, with_profile, name=None, extra=()):
        output = self.base / (name or ('profile' if with_profile else 'generic'))
        args = [sys.executable, '-B', str(self.source / 'scripts/anwisa/mac/render.py'),
                '--repo', 'owner/example', '--dir', str(output), '--name', 'example',
                '--slots', '2', '--output', str(output), *extra]
        # Made-up accounts; the template has no built-in owner or reviewer.
        if '--trusted-author' not in extra:
            args += ['--trusted-author', 'owner-login', '--trusted-author', 'reviewer-login']
        if '--reviewer-login' not in extra and '--reviewer-app-file' not in extra:
            args += ['--reviewer-login', 'reviewer-login']
        settings = json.loads((ROOT / 'agents.json').read_text())
        settings['rules']['review']['model'] = 'fixture-custom-model'
        settings_file = self.base / 'agents.json'
        settings_file.write_text(json.dumps(settings))
        args += ['--agents-file', str(settings_file)]
        if with_profile:
            profile = self.base / (output.name + '-profile')
            profile.mkdir()
            (profile / 'anwisa-profile.json').write_text(json.dumps({'files': ['notes.txt']}))
            (profile / 'notes.txt').write_text('Rendered for @NAME@\n')
            args += ['--profile-dir', str(profile)]
        subprocess.run(args, capture_output=True, check=True, text=True)
        return self.attach(output)

    def attach(self, output):
        clone = output / 'anwisa'
        subprocess.run(['git', 'clone', '--quiet', '--no-hardlinks', str(self.source), str(clone)],
                       capture_output=True, check=True)
        self.git(clone, 'checkout', '--quiet', '--detach', self.pin)
        (output / 'bin').mkdir()
        self.build = re.search(r'^## Sortie build: (\S+)$', (ROOT / 'README.md').read_text(), re.M)[1]
        self.binary(output, self.build)
        return output

    def binary(self, output, version):
        binary = output / 'bin/sortie'
        binary.write_text('#!/bin/sh\nprintf "sortie ' + version + '\\n"\n')
        binary.chmod(0o755)

    def check(self, output):
        return next(line for line in self.check_lines(output) if line.startswith(HEALTH))

    def check_lines(self, output):
        # Only unrelated health sources are substituted. Real drift/render/git/binary paths run.
        driver = output / 'fixture-check.sh'
        driver.write_text('''#!/bin/bash
gh() { return 0; }
pgrep() { return 1; }
find() { return 0; }
date() { if [ "$2" = -v-1H ]; then echo 2026-10-24T00:00:00Z; else command date "$@"; fi; }
export -f gh pgrep find date
source "$(dirname "$0")/check.sh"
''')
        proc = subprocess.run(['bash', str(driver)], capture_output=True, text=True,
                              env={**os.environ, 'HOME': str(self.base)}, timeout=30)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertTrue(proc.stdout.startswith(output.name + ': pid='), proc.stdout)
        return proc.stdout.splitlines()

    def test_implementer_bot_is_trusted_with_or_without_a_reviewer_app(self):
        implementer = self.base / 'implementer.json'
        reviewer = self.base / 'reviewer.json'
        app = dict(slug='fixture-implementer', app_id=1, installation_id=2, bot_user_id=3,
                   key_path=str(self.base / 'fixture-implementer-key'))
        implementer.write_text(json.dumps(app))
        reviewer.write_text(json.dumps(dict(app, slug='fixture-reviewer', app_id=4,
                                            installation_id=5, bot_user_id=6,
                                            key_path=str(self.base / 'fixture-reviewer-key'))))
        for name, extra, expected in (
            ('implementer-only', (), ['owner-login', 'reviewer-login', 'fixture-implementer[bot]']),
            ('both-apps', ('--trusted-author', 'owner-login', '--reviewer-app-file', str(reviewer)),
             ['owner-login', 'fixture-reviewer[bot]', 'fixture-implementer[bot]']),
            ('explicit-authors', ('--trusted-author', 'fixture-owner', '--trusted-author', 'fixture-implementer[bot]'),
             ['fixture-owner', 'fixture-implementer[bot]']),
        ):
            with self.subTest(name=name):
                output = self.install(False, name=name, extra=('--app-file', str(implementer), *extra))
                workflow = (output / 'WORKFLOW.md').read_text()
                self.assertEqual(json.loads(re.search(r'^  trusted_authors: (.+)$', workflow, re.M)[1]), expected)
                drift = subprocess.run([sys.executable, '-B', str(output / 'install-drift.py')],
                                       capture_output=True, text=True, check=True, timeout=30)
                self.assertEqual(drift.stdout.strip(), NO_DRIFT)

    def test_matching_and_drift_through_check_sh(self):
        for games in (False, True):
            output = self.install(games)
            # Neither an extra local file nor the original settings source is an input to the check.
            (output / 'private-runtime-data').write_text('DO-NOT-PRINT-CONTENTS')
            (self.base / 'agents.json').unlink()
            receipt = (output / 'render-inputs.json').read_bytes()
            self.assertEqual(self.check(output), NO_DRIFT)
            self.binary(output, '0.0.0-old')
            changed = output / 'WORKFLOW.md'
            original = changed.read_bytes()
            changed.write_bytes(original + b'\nDO-NOT-PRINT-CONTENTS\n')
            line = self.check(output)
            self.assertIn('bin/sortie=0.0.0-old (template=' + self.build + ')', line)
            self.assertIn('WORKFLOW.md', line)
            self.assertNotIn('DO-NOT-PRINT-CONTENTS', line)
            changed.write_bytes(original)
            self.binary(output, self.build)
            missing = output / 'prompts/review.md'
            missing.unlink()
            self.assertIn('prompts/review.md', self.check(output))
            (output / 'bin/sortie').unlink()
            self.assertIn('bin/sortie=unknown', self.check(output))
            self.assertEqual((output / 'render-inputs.json').read_bytes(), receipt)

    def test_check_sh_warns_once_about_missing_owner_inputs(self):
        # Self-update re-rendered receipts older than these inputs; drift stayed clean
        # while pin approvals, report zone and process-cost receipts silently went away.
        documented = re.findall(r'receipt `([a-z_]+)`\. Absent:', (ROOT / 'README.md').read_text())
        self.assertEqual(documented, ['trusted_authors', 'reviewer_login', 'time_zone', 'process_cost_repo', 'form_checks'])
        owner = ['--time-zone', 'UTC', '--process-cost-repo', 'owner/costs',
                 '--form-check', 'pr-body', '--form-check', 'linked-issue']
        for name, extra, dropped, expected in (
                ('legacy', (), None, 'warning: render inputs missing: '
                 "time_zone (runs report times use the Mac's own zone); "
                 'process_cost_repo (process-cost receipts are not read); '
                 'form_checks (a PR red only on its form still gets a review session)'),
                ('no-reviewer', owner, 'reviewer_login',
                 'warning: render input reviewer_login missing: required; add the reviewer account login'),
                ('no-authors', owner, 'trusted_authors',
                 'warning: render input trusted_authors missing: required; add the owner and reviewer logins'),
                ('owner', owner, None, None)):
            output = self.install(False, name, extra)
            if dropped:
                receipt = output / 'render-inputs.json'
                receipt.write_text(json.dumps({key: value for key, value in json.loads(receipt.read_text()).items()
                                               if key != dropped}, indent=2) + '\n')
            lines = self.check_lines(output)
            # Optional inputs leave the install drift-clean; a required one has no default to render with.
            self.assertIn(HEALTH + ' unknown (check render-inputs.json, anwisa pin/clean detached clone, bin/sortie)'
                          if dropped else NO_DRIFT, lines)
            warnings = [line for line in lines if 'render input' in line]
            self.assertEqual(warnings, [expected] if expected else [], name)
        # A reviewer App supplies the login: an authored receipt without reviewer_login renders, so no warning.
        reviewer = self.base / 'reviewer-app.json'
        reviewer.write_text(json.dumps(dict(slug='fixture-reviewer', app_id=4, installation_id=5, bot_user_id=6,
                                            key_path=str(self.base / 'fixture-reviewer-key'))))
        output = self.install(False, 'reviewer-app', (*owner, '--reviewer-app-file', str(reviewer)))
        receipt = output / 'render-inputs.json'
        authored = {key: value for key, value in json.loads(receipt.read_text()).items() if key != 'reviewer_login'}
        receipt.write_text(json.dumps(authored, indent=2) + '\n')
        render = subprocess.run([sys.executable, '-B', str(output / 'anwisa/scripts/anwisa/mac/render.py'),
                                 '--inputs', str(receipt), '--output', str(self.base / 'reviewer-app-preview')],
                                capture_output=True, text=True, timeout=60)
        self.assertEqual(render.returncode, 0, render.stderr)
        self.assertEqual([line for line in self.check_lines(output) if 'render input' in line], [])

    def test_pinned_prompts_and_setup_never_advance_clone(self):
        output = self.install(True)
        for file, role in [('WORKFLOW.md', 'worker'), ('prompts/review.md', 'reviewer')]:
            prompt = (output / file).read_text()
            self.assertIn('a="' + str(output / 'anwisa') + '"', prompt)
            self.assertIn('$a/docs/roles/' + role + '.md', prompt)
            self.assertNotRegex(prompt, r'gh api[^`\n]*contents/docs/roles/')
            self.assertNotRegex(prompt, r'git clone[^`\n]*anwisa')
            self.assertIn('$a/scripts/', prompt)
        # The hook runs with real git: advancing supplier main cannot move the pinned clone.
        (self.source / 'new-release').write_text('later')
        self.git(self.source, 'add', '.')
        self.git(self.source, '-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.com',
                 'commit', '--quiet', '-m', 'Later supplier main')
        workspace = output / 'repo/.claude/worktrees/42'
        workspace.mkdir(parents=True)
        self.git(output / 'repo', 'init', '--quiet')
        self.git(output / 'repo', 'fetch', '--quiet', str(self.source), 'HEAD:refs/remotes/origin/main')
        self.git(workspace, 'init', '--quiet')
        self.git(workspace, 'remote', 'add', 'origin', str(self.source))
        clone = output / 'anwisa'

        def setup():
            return self.before_run(output, workspace)

        proc = setup()
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        # Upgrade the managed Claude settings from a previous render on resume.
        settings = workspace / '.claude/settings.local.json'
        settings.parent.mkdir()
        (workspace / '.git/info/exclude').write_text('/.claude/settings.local.json\n')
        current = json.loads((output / 'claude-settings.json').read_text())
        legacy = json.loads((output / 'claude-settings.json').read_text())
        hooks = legacy['hooks']['PreToolUse'][0]['hooks']
        hooks[:] = [hook for hook in hooks if not hook['command'].endswith('/process-stop-guard.py')]
        settings.write_text(json.dumps(legacy))
        # The review prompt runs blind-read.ps1 with this clone as RepoRoot. Receipts
        # survive normal runs; a killed reader may also leave an owned-PID record.
        for relative in ('.state/blind-reads/r.json', '.state/pids/blind-read-r.txt'):
            record = clone / relative
            record.parent.mkdir(parents=True, exist_ok=True)
            record.write_text('{}\n')
        self.assertEqual(self.git(clone, 'status', '--porcelain'), '')
        proc = setup()
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertEqual(json.loads(settings.read_text()), current)
        legacy['env']['FIXTURE_CUSTOM_SETTING'] = 'example'
        settings.write_text(json.dumps(legacy))
        proc = setup()
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertEqual(json.loads(settings.read_text()), legacy)
        self.assertEqual(self.check(output), NO_DRIFT)
        # Render/binary drift is a controller fault too. Repository setup must not start.
        workflow = output / 'WORKFLOW.md'
        original = workflow.read_bytes()
        workflow.write_bytes(original + b'\nlocal drift\n')
        self.assertEqual(setup().returncode, 75)
        workflow.write_bytes(original)
        self.binary(output, '0.0.0-old')
        self.assertEqual(setup().returncode, 75)
        self.binary(output, self.build)
        # A repository fetch failure remains an ordinary issue/repository failure.
        self.git(workspace, 'remote', 'set-url', 'origin', str(self.base / 'missing-repository'))
        self.assertEqual(setup().returncode, 128)
        self.git(workspace, 'remote', 'set-url', 'origin', str(self.source))
        self.assertEqual(self.git(clone, 'rev-parse', 'HEAD').strip(), self.pin)
        self.assertNotEqual(self.git(clone, 'rev-parse', 'origin/HEAD').strip(),
                            self.git(self.source, 'rev-parse', 'HEAD').strip())
        self.git(clone, 'checkout', '--quiet', '-b', 'accidental-main')
        self.assertEqual(setup().returncode, 75)
        self.assertIn('unknown', self.check(output))
        self.git(clone, 'checkout', '--quiet', '--detach', self.pin)
        (clone / 'scripts/anwisa/mac/README.md').write_text('dirty')
        self.assertEqual(setup().returncode, 75)
        self.assertIn('unknown', self.check(output))
        self.git(clone, 'checkout', '--', 'scripts/anwisa/mac/README.md')
        (clone / 'extra-template').write_text('untracked')
        self.assertEqual(setup().returncode, 75)
        (clone / 'extra-template').unlink()
        self.git(clone, 'fetch', '--quiet', 'origin')
        self.git(clone, 'checkout', '--quiet', '--detach', 'origin/main')
        self.assertEqual(setup().returncode, 75)
        self.assertIn('unknown', self.check(output))

    def test_interrupted_worktree_setup(self):
        output = self.install(False)
        issue_branch = 'feature/issue-42'
        cases = (
            ('merge', ('merge', 'incoming'), 'MERGE_HEAD', 'main'),
            ('cherry-pick', ('cherry-pick', 'incoming'), 'CHERRY_PICK_HEAD', 'issue'),
            ('rebase-merge', ('rebase', '--merge', 'incoming'), 'rebase-merge', 'issue'),
            ('rebase-apply', ('rebase', '--apply', 'incoming'), 'rebase-apply', 'issue'),
        )
        for name, command, marker, published_ref in cases:
            for published in (True, False):
                with self.subTest(operation=name, published=published):
                    base = self.base / f'{name}-{published}'
                    base.mkdir()
                    remote = base / 'remote.git'
                    parent = base / 'parent'
                    worktree = base / 'worktree'
                    self.git(base, 'init', '--quiet', '--bare', '--initial-branch=main', str(remote))
                    self.git(base, 'init', '--quiet', '--initial-branch=main', str(parent))
                    self.git(parent, 'config', 'user.name', 'Fixture')
                    self.git(parent, 'config', 'user.email', 'fixture@example.com')
                    self.git(parent, 'remote', 'add', 'origin', str(remote))
                    self.commit_value(parent, 'base')
                    self.git(parent, 'push', '--quiet', 'origin', 'main')
                    self.git(parent, 'checkout', '--quiet', '-b', 'incoming')
                    self.commit_value(parent, 'incoming')
                    self.git(parent, 'worktree', 'add', '--quiet', '-b', 'topic', str(worktree), 'main')
                    original = self.commit_value(worktree, 'local')
                    self.git(worktree, 'branch', issue_branch,
                             'main' if name == 'rebase-apply' and not published else 'HEAD')
                    if published_ref == 'issue':
                        tip = 'topic' if published else 'main'
                        self.git(worktree, 'push', '--quiet', 'origin', f'{tip}:refs/heads/{issue_branch}')
                    elif published:
                        self.git(worktree, 'push', '--quiet', 'origin', 'topic:refs/heads/main')

                    conflict = subprocess.run(['git', *command], cwd=worktree, capture_output=True, text=True)
                    self.assertNotEqual(conflict.returncode, 0, conflict.stdout + conflict.stderr)
                    state = Path(self.git(worktree, 'rev-parse', '--git-path', marker).strip())
                    self.assertTrue(state.exists(), conflict.stdout + conflict.stderr)
                    self.assertTrue(self.git(worktree, 'ls-files', '--unmerged'))
                    before = self.interrupted_snapshot(worktree, issue_branch)

                    proc = self.before_run(output, worktree)
                    operation = 'rebase' if name.startswith('rebase-') else name
                    if published:
                        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
                        self.assertEqual(proc.stdout.splitlines().count(f'before_run: aborted interrupted {operation}.'), 1)
                        self.assertFalse(state.exists())
                        self.assertEqual(self.git(worktree, 'symbolic-ref', '--short', 'HEAD').strip(), issue_branch)
                        self.assertEqual(self.git(worktree, 'rev-parse', 'HEAD').strip(), original)
                        self.assertEqual(self.git(worktree, 'status', '--porcelain'), '')
                    else:
                        self.assertEqual(proc.returncode, 1, proc.stdout + proc.stderr)
                        self.assertIn(f'interrupted {operation} left intact because local-only commits', proc.stderr)
                        self.assertTrue(state.exists())
                        self.assertEqual(self.interrupted_snapshot(worktree, issue_branch), before)

    def commit_value(self, worktree, value):
        (worktree / 'value').write_text(value + '\n')
        self.git(worktree, 'add', 'value')
        self.git(worktree, 'commit', '--quiet', '-m', value)
        return self.git(worktree, 'rev-parse', 'HEAD').strip()

    def interrupted_snapshot(self, worktree, issue_branch):
        index = Path(self.git(worktree, 'rev-parse', '--git-path', 'index').strip())
        fetch_head = Path(self.git(worktree, 'rev-parse', '--git-path', 'FETCH_HEAD').strip())
        return (self.git(worktree, 'rev-parse', 'HEAD', issue_branch),
                self.git(worktree, '--no-optional-locks', 'status', '--porcelain=v2', '--branch'),
                (worktree / 'value').read_bytes(), index.read_bytes(), fetch_head.exists())


if __name__ == '__main__':
    unittest.main()
