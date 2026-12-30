"""Reaction triage: real rendered hook, real shlock/SQLite, isolated GitHub command boundary."""
import importlib.util
import json
import os
from pathlib import Path
import shlex
import shutil
import socket
import sqlite3
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

REPO = Path(sys.argv.pop(1)).resolve()
FIXTURES = Path(__file__).resolve().parent
ACTIVE, STAGE, HANDOFF = 'anwisa:sortie', 'anwisa:stage-review', 'anwisa:sortie-review'
METADATA = {'type:task', 'area:core'}
SHLOCK = os.environ['SORTIE_SHLOCK_BIN']
SQLITE = shutil.which('sqlite3')
# Export command functions because the installed hook intentionally fixes PATH.
# Execute the unchanged POSIX hook with bash (also its existing fixture runner).
# shlock is the real platform executable, not a fixture lock implementation.
HOOK_RUNNER = '''gh() { "$FIXTURE_PYTHON" -B "$FIXTURE_GH" "$@"; }
sqlite3() {
  printf '%s\\n' "$FIXTURE_SQLITE" >> "$REACTION_FIXTURE/sqlite-calls"
  "$FIXTURE_SQLITE" "$@"
}
shlock() {
  "$FIXTURE_SHLOCK" "$@" || return
  # INN shlock writes %10ld, unlike macOS. Reformat only this serial case's real lock.
  if [ "$FIXTURE_PAD_LOCK" = 1 ]; then printf '%10s\\n' "$$" > "$FIXTURE_LOCK_FILE"; fi
}
export -f gh sqlite3 shlock
exec bash "$FIXTURE_HOOK"
'''
# Made-up accounts; the template has no built-in owner or reviewer.
OWNER_ARGS = ['--trusted-author', 'owner-login', '--trusted-author', 'reviewer-login', '--reviewer-login', 'reviewer-login']


class Reaction(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='reaction-')
        self.addCleanup(self.temp.cleanup)
        self.base = Path(self.temp.name)
        self.lock_file = self.base / 'sortie-reaction-triage-owner_game-7.lock'
        self.install = self.base / 'install'
        subprocess.run([sys.executable, '-B', str(REPO / 'scripts/anwisa/mac/render.py'),
                        '--repo', 'owner/game', '--name', 'game', '--dir', str(self.install),
                        '--output', str(self.install), '--slots', '1', *OWNER_ARGS], check=True)
        with sqlite3.connect(self.install / 'sortie.db') as db:
            db.execute('''create table run_history(
                issue_id text not null,
                status text not null default 'succeeded', error text,
                turns_completed integer not null default 0,
                unaccounted_turns integer not null default 0,
                input_tokens integer not null default 0,
                output_tokens integer not null default 0,
                total_tokens integer not null default 0,
                cache_read_tokens integer not null default 0,
                cache_write_tokens integer not null default 0
            )''')
        self.input = self.base / 'input.json'
        self.input.write_text('{"subject":{"pr_number":7}}')
        self.review_input = self.base / 'review-input.json'
        self.review_input.write_text('{"subject":[]}')
        self.state_file = self.base / 'state.json'
        # Match CI's extracted SQLite location outside the hook's fixed PATH,
        # even on macOS where /usr/bin/sqlite3 would otherwise hide the defect.
        self.sqlite = self.base / 'sqlite-tools/sqlite3'
        self.sqlite.parent.mkdir()
        self.sqlite.symlink_to(SQLITE)
        self.save(labels=[ACTIVE, STAGE, HANDOFF], decisions=[], reviews=[
            {'state': state, 'body': 'verdict: CHANGES_REQUESTED\nreason', 'user': {'login': 'reviewer-login'},
             'submitted_at': f'2026-10-23T01:0{i}:00Z', 'html_url': 'https://github.invalid/review'}
            for i, state in enumerate(('CHANGES_REQUESTED', 'DISMISSED', 'COMMENTED'))])
        self.processes = []
        self.addCleanup(self.stop_children)

    def save(self, **changes):
        state = json.loads(self.state_file.read_text()) if self.state_file.exists() else {}
        state.update(changes)
        self.state_file.write_text(json.dumps(state))

    def state(self):
        return json.loads(self.state_file.read_text())

    def stop_children(self):
        for process in self.processes:
            if process.poll() is None:
                process.terminate()
                try:
                    process.communicate(timeout=5)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.communicate()

    def hook_fixture(self, padded_lock=False):
        return dict(REACTION_FIXTURE=str(self.base),
                    FIXTURE_PYTHON=sys.executable, FIXTURE_GH=str(FIXTURES / 'reaction_gh.py'),
                    FIXTURE_SHLOCK=SHLOCK, FIXTURE_HOOK=str(self.install / 'hooks/reaction-triage.sh'),
                    FIXTURE_SQLITE=str(self.sqlite),
                    FIXTURE_LOCK_FILE=str(self.lock_file), FIXTURE_PAD_LOCK=str(int(padded_lock)),
                    TMPDIR=str(self.base))

    def start(self, kind='review', suffix='one', padded_lock=False, view_barrier=None):
        result = self.base / f'result-{suffix}.json'
        result.unlink(missing_ok=True)
        env = dict(os.environ, **self.hook_fixture(padded_lock),
                   SORTIE_ISSUE_IDENTIFIER='42', SORTIE_REACTION_KIND=kind,
                   SORTIE_REACTION_INPUT=str(self.review_input if kind == 'review' else self.input),
                   SORTIE_REACTION_RESULT=str(result))
        env.update({'SORTIE_GH_TOKEN': '', 'GH_TOKEN': ''})
        pass_fds = ()
        if view_barrier is not None:
            pass_fds = (view_barrier.fileno(),)
            env.update(FIXTURE_VIEW_BARRIER_FD=str(view_barrier.fileno()),
                       FIXTURE_VIEW_BARRIER_MARKER=str(self.base / f'view-paused-{suffix}'))
        process = subprocess.Popen(['bash', '-c', HOOK_RUNNER], env=env,
                                   stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                                   pass_fds=pass_fds)
        self.processes.append(process)
        return process, result

    def finish(self, attempt, success=True, check_lock=True):
        process, result = attempt
        out, err = process.communicate(timeout=20)
        if success:
            self.assertEqual(process.returncode, 0, out + err)
            self.assertEqual(json.loads(result.read_text()), {'disposition': 'handled'})
            if check_lock:
                self.assertFalse(self.lock_file.exists(), 'successful hook left its lock behind')
        else:
            self.assertNotEqual(process.returncode, 0, out + err)
            self.assertFalse(result.exists(), out + err)

    def assert_handoff(self, metadata=METADATA):
        state = self.state()
        self.assertEqual(state['decisions'][0]['milestone'], 'Source stage')
        self.assertEqual(state['labels'], [])
        self.assertEqual(len(state['decisions']), 1)
        self.assertEqual({label['name'] for label in state['decisions'][0]['labels']},
                         metadata | {ACTIVE, 'anwisa:decide'})
        calls = [json.loads(line) for line in (self.base / 'calls.jsonl').read_text().splitlines()]
        self.assertEqual(sum(c['call'].startswith('issue create') for c in calls), 1)
        for call in calls:
            if call['decisions'] and ACTIVE in {label['name'] for label in call['decisions'][0]['labels']}:
                self.assertEqual(call['labels'], [], 'decision dispatched before removing original queue labels')

    def assert_unpublished(self):
        # Optional metadata may still be missing after an interrupted creation;
        # no dispatch label may be present.
        self.assertLessEqual({label['name'] for label in self.state()['decisions'][0]['labels']}, METADATA)

    def test_three_rejections_create_once_and_retry_is_idempotent(self):
        self.finish(self.start())
        self.assert_handoff()
        self.finish(self.start())
        self.assert_handoff()

    def test_supplier_install_requests_the_decision_on_the_pr_and_files_no_issue(self):
        # The pinned anwisa clone names this repository as the supplier, in another spelling.
        manifest = self.install / 'anwisa/.anwisa/factory.json'
        manifest.parent.mkdir(parents=True)
        manifest.write_text(json.dumps({'anwisaRepo': 'https://github.com/Owner/Game.git'}))
        # The first attempt stops after the comment; the retry must not post it again.
        self.save(fail_remove=True)
        self.finish(self.start(), success=False)
        self.finish(self.start())
        state = self.state()
        calls = [json.loads(line) for line in (self.base / 'calls.jsonl').read_text().splitlines()]
        self.assertFalse([c for c in calls if c['call'].startswith('issue create')])
        self.assertEqual(state['decisions'], [])
        self.assertEqual(state['labels'], [])
        self.assertEqual(len(state['pr_comments']), 1, state['pr_comments'])
        request = state['pr_comments'][0]
        self.assertTrue(request.startswith('This repository accepts no automatically filed issues (ADR-014)'), request)
        self.assertIn('Unmet criteria for the owner', request)
        issue, pr = '42', '7'
        self.assertIn(f'Decision needed for [owner/game#{issue}]', request)
        self.assertEqual(request.splitlines()[-1], f'decide-pr: owner/game#{pr}')
        # A rejected round after the request asks again; the earlier request does not hide it.
        self.save(labels=[ACTIVE, STAGE, HANDOFF], reviews=state['reviews'] + [
            {'state': 'CHANGES_REQUESTED', 'body': 'verdict: CHANGES_REQUESTED\nagain', 'user': {'login': 'reviewer-login'},
             'submitted_at': '2026-10-23T03:00:00Z', 'html_url': 'https://github.invalid/review'}])
        self.finish(self.start())
        self.assertEqual(len(self.state()['pr_comments']), 2)
        self.assertEqual(self.state()['labels'], [])
        self.assertEqual(self.state()['decisions'], [])

    def test_consumer_install_beside_another_supplier_still_opens_the_decision_issue(self):
        manifest = self.install / 'anwisa/.anwisa/factory.json'
        manifest.parent.mkdir(parents=True)
        manifest.write_text(json.dumps({'anwisaRepo': 'owner/anwisa'}))
        self.finish(self.start())
        self.assert_handoff()
        self.assertNotIn('pr_comments', self.state())

    def test_profile_triage_prompt_reaches_the_decision_verbatim(self):
        # The fragment reaches the hook's expanding here-document; shell syntax and the document's own
        # delimiter on a line of its own are prose.
        fragment = ('The fixture budget is $5, `date` and $(id) stay text, and a \\ too.\n'
                    "A multiline example (it's quoted) ends with the old delimiter:\n\n"
                    '```sh\ncat <<EOF\n$HOME `pwd` \\$ \'single\' "double" )\nEOF\necho after\n```\n\n'
                    'EOF\n'
                    'The last line survives.')
        profile = self.base / 'profile'
        profile.mkdir()
        (profile / 'triage.md').write_text(fragment + '\n')
        (profile / 'anwisa-profile.json').write_text(
            json.dumps({'files': [], 'hooks': {'prompt_triage': ['triage.md']}}))
        shutil.move(self.install / 'sortie.db', self.base / 'sortie.db')
        shutil.rmtree(self.install)
        subprocess.run([sys.executable, '-B', str(REPO / 'scripts/anwisa/mac/render.py'),
                        '--repo', 'owner/game', '--name', 'game', '--dir', str(self.install),
                        '--output', str(self.install), '--slots', '1',
                        '--profile-dir', str(profile), *OWNER_ARGS], check=True)
        shutil.move(self.base / 'sortie.db', self.install / 'sortie.db')
        self.finish(self.start())
        self.assert_handoff()
        body = self.state()['decisions'][0]['body']
        self.assertIn('\n' + fragment + '\n\nPost the decision on the original issue and PR.', body)
        # The hook's own fields (issue 42 and PR 7 of the fixture) still expand around it.
        issue, pr, url = '42', '7', 'https://github.com/owner/game/'
        self.assertTrue(body.startswith(f'Decision needed for [owner/game#{issue}]({url}issues/{issue})'
                                        f' and [PR #{pr}]({url}pull/{pr}).\n'), body)
        self.assertIn('return the original issue to `' + ACTIVE + '`.\n' + fragment, body)

    def test_repository_without_area_label_still_hands_off(self):
        # The target repository lacks area:core; the optional label must not stop the decision.
        self.save(missing_labels=['area:core'])
        self.finish(self.start())
        self.assert_handoff(METADATA - {'area:core'})
        self.finish(self.start())
        self.assert_handoff(METADATA - {'area:core'})

    def test_padded_lock_pid_is_released_after_successful_handoff(self):
        self.finish(self.start(padded_lock=True))
        self.assert_handoff()

    def test_failed_label_edit_retries_unpublished_decision(self):
        self.save(fail_remove=True)
        self.finish(self.start(), success=False)
        self.assertEqual(self.state()['labels'], [ACTIVE, STAGE, HANDOFF])
        self.assert_unpublished()
        self.finish(self.start())
        self.assert_handoff()

    def test_interrupted_creation_retries_and_reclaims_lock(self):
        self.save(stop_after_create=True)
        self.finish(self.start(), success=False)
        self.assertEqual(len(self.state()['decisions']), 1)
        self.assert_unpublished()
        self.finish(self.start())
        self.assert_handoff()

    def test_failed_publication_retries_after_original_labels_are_removed(self):
        self.save(fail_publish=True)
        self.finish(self.start(), success=False)
        self.assertEqual(self.state()['labels'], [])
        self.assert_unpublished()
        self.finish(self.start())
        self.assert_handoff()

    def test_unpublished_decision_leaves_working_implementer_untouched(self):
        # Stop after creation on the real hook path, then simulate the issue being
        # returned to an implementer before a later reaction retries the handoff.
        self.save(stop_after_create=True)
        self.finish(self.start(), success=False)
        self.save(labels=[ACTIVE])
        before = self.state()
        for kind, used in (('review', 0), ('review', 26), ('ci', 26)):
            with self.subTest(kind=kind, used=used):
                self.save(**before)
                with sqlite3.connect(self.install / 'sortie.db') as db:
                    db.execute('delete from run_history')
                    db.executemany('insert into run_history(issue_id) values (?)', [('42',)] * used)
                self.finish(self.start(kind))
                self.assertEqual(self.state(), before)
                self.assert_unpublished()

    def test_parallel_ci_and_review_create_one_decision(self):
        # CI takes the reserve route, review takes the three-rejection route.
        with sqlite3.connect(self.install / 'sortie.db') as db:
            db.executemany('insert into run_history(issue_id) values (?)', [('42',)] * 26)
        self.save(slow_search=True)
        ci = self.start('ci', 'ci')
        review = self.start('review', 'review')
        # Either process may acquire the shared lock after the other exits.
        # Check cleanup only after both contenders have finished.
        self.finish(ci, check_lock=False)
        self.finish(review, check_lock=False)
        self.assertFalse(self.lock_file.exists(), 'completed hooks left their lock behind')
        self.assert_handoff()

    def test_ci_and_conflict_reserve_uses_real_sqlite_outside_hook_path(self):
        # No rejected reviews: only the count from the real database can hand off.
        with sqlite3.connect(self.install / 'sortie.db') as db:
            db.executemany('insert into run_history(issue_id) values (?)', [('42',)] * 26)
        before = self.state()
        for kind in ('ci', 'merge-conflict'):
            with self.subTest(kind=kind):
                self.save(**{**before, 'reviews': []})
                (self.base / 'calls.jsonl').unlink(missing_ok=True)
                sqlite_calls = self.base / 'sqlite-calls'
                sqlite_calls.unlink(missing_ok=True)
                self.finish(self.start(kind, f'reserve-{kind}'))
                self.assertEqual(sqlite_calls.read_text().splitlines(), [str(self.sqlite)])
                self.assert_handoff()

    def test_start_failures_do_not_consume_session_reserve(self):
        before = self.state()
        limit = "agent: usage_limit: You've hit your 5-hour limit"
        failures = (('failed', 'workspace preparation: hook run: exit_code=1'),
                    ('failed', 'agent session start: agent: credential_unverified: the agent runtime '
                     'did not complete a credential verification request'),
                    ('failed', 'agent session start: ' + limit),
                    ('usage_limited', 'agent turn 1: ' + limit))
        for status, failure in failures:
            for real, preparation in ((0, 28), (8, 20), (26, 0)):
                for kind in ('ci', 'merge-conflict', 'review'):
                    self.assert_reserve(before, status, failure, real, preparation, kind)

    def assert_reserve(self, before, status, failure, real, preparation, kind):
        with self.subTest(status=status, failure=failure, real=real, preparation=preparation, kind=kind):
            self.save(**{**before, 'reviews': []})
            (self.base / 'calls.jsonl').unlink(missing_ok=True)
            with sqlite3.connect(self.install / 'sortie.db') as db:
                db.execute('delete from run_history')
                db.executemany('''insert into run_history(issue_id, status, turns_completed)
                    values ('42', 'failed', 1)''', [()] * real)
                db.executemany('''insert into run_history(issue_id, status, error)
                    values ('42', ?, ?)''', [(status, failure)] * preparation)
            self.finish(self.start(kind))
            if real == 26:
                self.assert_handoff()
                self.assertIn('Sessions of the original issue: 26 of 28',
                              self.state()['decisions'][0]['body'])
            else:
                self.assertEqual(self.state()['decisions'], [])
                self.assertEqual(self.state()['labels'], [ACTIVE])
            with sqlite3.connect(self.install / 'sortie.db') as db:
                self.assertEqual(db.execute('select count(*) from run_history').fetchone()[0],
                                 real + preparation, 'triage edited diagnostic history')

    def test_stale_ci_or_conflict_snapshot_cannot_requeue_after_review_handoff(self):
        # Below reserve these reactions used to bypass the per-PR lock entirely.
        # Hold their first label snapshot until a review has published its decision.
        before = self.state()
        for kind in ('ci', 'merge-conflict'):
            with self.subTest(kind=kind):
                self.save(**before)
                (self.base / 'calls.jsonl').unlink(missing_ok=True)
                parent, child = socket.socketpair()
                with parent, child:
                    parent.settimeout(20)
                    stale = self.start(kind, kind, view_barrier=child)
                    self.assertEqual(parent.recv(1), b'1', 'initial label snapshot not reached')
                    try:
                        self.finish(self.start('review', f'first-{kind}'))
                        self.assert_handoff()
                    finally:
                        parent.sendall(b'1')
                    self.finish(stale)
                self.assert_handoff()

    def test_ci_or_conflict_reaction_in_review_counts_rounds(self):
        # A CHANGES_REQUESTED verdict also turns review-required red. Its CI reaction can reach
        # the hook first; handing the issue back there used to hide every round from the review
        # reaction that followed, so a decision was never opened.
        before = self.state()
        for kind in ('ci', 'merge-conflict'):
            with self.subTest(kind=kind):
                self.save(**{**before, 'labels': [HANDOFF]})
                (self.base / 'calls.jsonl').unlink(missing_ok=True)
                self.finish(self.start(kind, kind))
                self.assert_handoff()
                self.finish(self.start('review', f'after-{kind}'))
                self.assert_handoff()

    def test_ci_or_conflict_below_three_rounds_or_after_approval_returns_to_implementer(self):
        reviews = self.state()['reviews']
        approval = {'state': 'APPROVED', 'body': 'verdict: APPROVED\nreason', 'user': {'login': 'reviewer-login'},
                    'submitted_at': '2026-10-23T01:09:00Z', 'html_url': 'https://github.invalid/review'}
        # A trusted APPROVED review is a verdict even without a stamp in its body.
        unstamped = {**approval, 'body': 'Looks good.', 'submitted_at': '2026-10-23T01:10:00Z'}
        for kind in ('ci', 'merge-conflict'):
            for name, history in (('two rounds', reviews[:2]), ('approved after three', reviews + [approval]),
                                  ('unstamped approval after three', reviews + [unstamped])):
                with self.subTest(kind=kind, history=name):
                    self.save(labels=[STAGE, HANDOFF], reviews=history, decisions=[])
                    self.finish(self.start(kind, kind))
                    self.assertEqual(self.state()['decisions'], [])
                    self.assertEqual(self.state()['labels'], [ACTIVE])

    def test_ci_or_conflict_counts_a_latest_rejection_with_text_on_its_verdict_line(self):
        # The count and the latest-verdict guard recognise a rejection by the same prefix.
        reviews = self.state()['reviews']
        latest = {**reviews[-1], 'body': 'verdict: CHANGES_REQUESTED fix the failing test'}
        for kind in ('ci', 'merge-conflict'):
            with self.subTest(kind=kind):
                self.save(labels=[HANDOFF], reviews=reviews[:-1] + [latest], decisions=[])
                (self.base / 'calls.jsonl').unlink(missing_ok=True)
                self.finish(self.start(kind, f'inline-{kind}'))
                self.assert_handoff()

    def test_failed_history_read_changes_nothing_and_retry_keeps_the_decision_cutoff(self):
        # Three rejections settled by a later decision: complete history hands the issue back.
        # A failed read must not look like "no decision yet" and reopen one on the settled rounds.
        line = {'user': {'login': 'owner-login'}, 'body': 'Returned.\ndecide-decision: return',
                'created_at': '2026-10-23T02:00:00Z'}
        issue, pr = '42', '7'
        closed = [{'body': f'decide-pr: owner/game#{pr}', 'closedAt': '2026-10-23T02:00:00Z'}]
        reads = (('reviews', f'pulls/{pr}/reviews', {pr: [line]}, []),
                 ('pr comments', f'issues/{pr}/comments', {pr: [line]}, []),
                 ('issue comments', f'issues/{issue}/comments', {issue: [line]}, []),
                 ('closed decisions', '--state closed', {}, closed))
        before = self.state()
        for kind in ('ci', 'merge-conflict'):
            for name, call, comments, closed_decisions in reads:
                with self.subTest(kind=kind, read=name):
                    self.save(**{**before, 'labels': [STAGE], 'comments_on': comments,
                                 'closed_decisions': closed_decisions, 'fail_read': call})
                    self.finish(self.start(kind, f'failed-{kind}'), success=False)
                    self.assertNotIn('fail_read', self.state(), f'{call} was never read')
                    self.assertEqual(self.state()['labels'], [STAGE])
                    self.assertEqual(self.state()['decisions'], [])
                    self.finish(self.start(kind, f'retry-{kind}'))
                    self.assertEqual(self.state()['labels'], [ACTIVE])
                    self.assertEqual(self.state()['decisions'], [])

    def test_reserve_decision_after_approval_reports_the_real_round_count(self):
        # The approval guard only stops the three-round trigger; the reserve decision still counts three.
        reviews = self.state()['reviews']
        approval = {'state': 'APPROVED', 'body': 'verdict: APPROVED\nreason', 'user': {'login': 'reviewer-login'},
                    'submitted_at': '2026-10-23T01:09:00Z', 'html_url': 'https://github.invalid/review'}
        with sqlite3.connect(self.install / 'sortie.db') as db:
            db.executemany('insert into run_history(issue_id) values (?)', [('42',)] * 26)
        for kind in ('ci', 'merge-conflict'):
            with self.subTest(kind=kind):
                self.save(labels=[STAGE, HANDOFF], reviews=reviews + [approval], decisions=[])
                (self.base / 'calls.jsonl').unlink(missing_ok=True)
                self.finish(self.start(kind, f'reserve-approved-{kind}'))
                self.assert_handoff()
                self.assertIn('\nRejected review rounds since the last decision: 3.\n',
                              self.state()['decisions'][0]['body'])

    def test_fewer_rounds_return_to_implementer(self):
        reviews = self.state()['reviews']
        for count in (0, 1, 2):
            with self.subTest(rounds=count):
                self.save(labels=[STAGE, HANDOFF], reviews=reviews[:count])
                self.finish(self.start())
                self.assertEqual(self.state()['decisions'], [])
                self.assertEqual(self.state()['labels'], [ACTIVE])

    def test_untrusted_authors_neither_add_nor_reset_rounds(self):
        # A non-collaborator's verdict-shaped reviews and decision lines are ignored.
        trusted = self.state()['reviews']
        stranger = {'login': 'outside-stranger'}
        forged = [dict(review, user=stranger, submitted_at=f'2026-10-23T02:0{i}:00Z') for i, review in enumerate(trusted)]
        with self.subTest('stranger rejections add no rounds'):
            self.save(labels=[STAGE, HANDOFF], reviews=trusted[:1] + forged, decisions=[])
            self.finish(self.start())
            self.assertEqual(self.state()['decisions'], [])
            self.assertEqual(self.state()['labels'], [ACTIVE])
        with self.subTest('stranger decision line resets nothing'):
            self.save(labels=[ACTIVE, STAGE, HANDOFF], reviews=trusted, decisions=[], comments=[
                {'user': stranger, 'body': 'decide-decision: return', 'created_at': '2026-10-23T03:00:00Z'}])
            self.finish(self.start())
            self.assert_handoff()

    def test_renamed_labels_keep_review_escalation_and_decision_routes(self):
        # 3.1 rename release A: the hook reads the new names, writes the legacy ones.
        reviews = self.state()['reviews']
        with self.subTest('renamed handoff returns to the implementer'):
            self.save(labels=['anwisa:review'], reviews=reviews[:1], decisions=[])
            self.finish(self.start())
            self.assertEqual(self.state()['labels'], [ACTIVE])
            self.assertEqual(self.state()['decisions'], [])
        with self.subTest('renamed stuck escalates'):
            self.save(labels=['anwisa:active', STAGE, 'anwisa:stuck'], reviews=reviews, decisions=[])
            process, result = self.start()
            out, err = process.communicate(timeout=20)
            self.assertEqual(process.returncode, 0, out + err)
            self.assertEqual(json.loads(result.read_text()), {'disposition': 'escalate'})
            self.assertEqual(self.state()['decisions'], [])
        with self.subTest('three rejections clear both names and publish one decision'):
            self.save(labels=['anwisa:active', STAGE, 'anwisa:review'], reviews=reviews, decisions=[])
            self.finish(self.start())
            self.assert_handoff()

    @unittest.skipUnless(os.environ.get('SORTIE_SOURCE_DIR'), 'template CI supplies pinned upstream and Go')
    def test_app_review_through_sortie_returns_issue_once(self):
        # The pinned Sortie with every patch polls a CHANGES_REQUESTED review by the
        # listed reviewer App (user type Bot, no reviewDecision) on an issue left on the handoff
        # label. Its one review triage is this rendered hook, which returns the issue to the
        # active label, also when a ci reaction already handled the head. The Go test asserts
        # that a second poll, the App's APPROVED review and untrusted reviews start none.
        spec = importlib.util.spec_from_file_location('reaction_ci', REPO / 'scripts/anwisa/ci.py')
        ci = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(ci)
        source = self.base / 'sortie-source'
        original = ci.run
        with mock.patch.object(ci, 'run', lambda label, args, **kwargs:
                               original(label, args, **kwargs) if args[0] == 'git' else None):
            ci.build(Path(os.environ['SORTIE_SOURCE_DIR']), source)
        # Sortie runs the triage with only PATH, HOME and SORTIE_* set, so the fixture
        # boundary travels inside the configured command, as an install's script path does.
        # Linux CI's extracted INN shlock finds libinn only through LD_LIBRARY_PATH.
        fixture = self.hook_fixture()
        if os.environ.get('LD_LIBRARY_PATH'):
            fixture['LD_LIBRARY_PATH'] = os.environ['LD_LIBRARY_PATH']
        triage = ' '.join(f'{key}={shlex.quote(value)}' for key, value in fixture.items())
        triage = f'{triage} exec bash -c {shlex.quote(HOOK_RUNNER)}'
        for case in ('fresh_head', 'ci_handled_head'):
            with self.subTest(case=case):
                (self.base / 'calls.jsonl').unlink(missing_ok=True)
                self.save(labels=[HANDOFF], reviews=[], decisions=[])
                real = subprocess.run(['go', 'test', './internal/orchestrator', '-count=1', '-v', '-run',
                                       f'^TestTrustedAuthorsAppReviewStartsOneTriage$/^{case}$'],
                                      cwd=source, capture_output=True, text=True, timeout=600,
                                      env=ci.go_test_env(SORTIE_TEMPLATE_TRIAGE=triage))
                self.assertEqual(real.returncode, 0, real.stdout + real.stderr)
                self.assertIn(f'--- PASS: TestTrustedAuthorsAppReviewStartsOneTriage/{case}', real.stdout)
                self.assertEqual(real.stdout.count('msg="reaction triage started"'), 1, real.stdout)
                self.assertEqual(self.state()['labels'], [ACTIVE])
                self.assertEqual(self.state()['decisions'], [])
                calls = [json.loads(line)['call'] for line in (self.base / 'calls.jsonl').read_text().splitlines()]
                self.assertEqual(calls.count('issue edit 42'), 1, calls)

    def test_no_review_labels_without_decision_stays_untouched(self):
        for labels in ([], [ACTIVE]):
            with self.subTest(labels=labels):
                self.save(labels=labels)
                self.finish(self.start())
                self.assertEqual(self.state()['labels'], labels)
                self.assertEqual(self.state()['decisions'], [])


if __name__ == '__main__':
    if not os.access(SHLOCK, os.X_OK):
        raise RuntimeError(f'SORTIE_SHLOCK_BIN is not executable: {SHLOCK}')
    if not SQLITE:
        raise RuntimeError('sqlite3 is required')
    unittest.main(verbosity=2)
