#!/usr/bin/env python3
"""Hold review setup without spending sessions (requires the mac4 patch).

A missing PR without a no-change claim goes back to the implementer immediately.
Once head CI is complete, a PR that conflicts with main or is red only on PR-form checks
goes back to the implementer without a reviewer or decision session. The return removes
the stage label and exits 75; mac13's setup retry then releases the claim instead of
starting the frozen review rule, and the next poll dispatches the implementer.
"""
import importlib.util
import json
import os
from pathlib import Path
import re
import sqlite3
import subprocess
import sys

import review_run_hold

ROOT = Path(__file__).resolve().parent
STAGE = '@LABEL@:stage-review'
DECIDE = '@LABEL@:decide'
ACTIVE = ('@ACTIVE_LABEL@', '@ACTIVE_LABEL_ALT@')
HANDOFF = ('@HANDOFF_LABEL@', '@HANDOFF_LABEL_ALT@')
DONE = '@DONE_LABEL@'


def gh(*args, codes=(0,)):
    result = subprocess.run(['gh', *args], capture_output=True, text=True, timeout=30)
    if result.returncode not in codes:
        raise RuntimeError('GitHub readiness snapshot failed')
    return result


def read_gh(*args, codes=(0,), no_checks=False):
    result = subprocess.run(['gh', *args], capture_output=True, text=True, timeout=30)
    # gh reports an observed empty check collection as an error, before its JSON
    # exporter runs. Match only that checks diagnostic; other errors must fail setup.
    if (no_checks and result.returncode == 1 and result.stdout == '' and
            re.fullmatch(r"no checks reported on the '[^\r\n]+' branch", result.stderr.strip())):
        return []
    if result.returncode not in codes:
        raise RuntimeError('GitHub readiness snapshot failed')
    return json.loads(result.stdout)


def form_checks():
    """Install input form_checks: contexts that judge only the PR form (body, links)."""
    inputs = json.loads((ROOT / 'render-inputs.json').read_text(encoding='utf-8'))
    return set(inputs.get('form_checks') or ())


def activate_implementer(issue):
    names = {label['name'] for label in read_gh('issue', 'view', issue, '--repo', '@REPO@',
                                                 '--json', 'labels')['labels']}
    edit = [] if names & set(ACTIVE) else ['--add-label', ACTIVE[0]]
    for label in (STAGE, *HANDOFF):
        if label in names:
            edit += ['--remove-label', label]
    if edit:
        gh('issue', 'edit', issue, '--repo', '@REPO@', *edit)


def return_missing_pr(issue):
    # stage_hops is Sortie's current lineage, also used for stage.previous_outcome.
    # Workspace status may be stale or overwritten by a deferred reviewer.
    with sqlite3.connect((ROOT / 'sortie.db').as_uri() + '?mode=ro', uri=True) as con:
        hop = con.execute('SELECT previous_outcome FROM stage_hops '
                          'WHERE identifier = ? AND target_label = ?', (issue, STAGE)).fetchone()
    if hop and hop[0] == 'no_change':
        return 0  # The independent reviewer must verify the claim.
    # Keep the receipt across failed label writes, then clear it after a successful
    # return so a later stage-review occurrence gets its own comment.
    record = ROOT / '.watchdog/review-ready' / f'missing-pr-{issue}'
    if not record.exists():
        gh('issue', 'comment', issue, '--repo', '@REPO@', '--body',
           f'Review not started: no open PR found on feature/issue-{issue}.\n'
           'Implementer: resume the task and open its PR, or declare no-change-needed with evidence; '
           'the review starts by itself.')
        record.parent.mkdir(parents=True, exist_ok=True)
        record.write_text('missing PR\n', encoding='utf-8')
    activate_implementer(issue)
    record.unlink()
    print(f'Review not started: no open PR; issue #{issue} returned to the implementer.')
    return 75


def return_to_implementer(issue, pr, head, reason, decision=None):
    """Hand the PR back without a session; one comment per head (.watchdog/review-ready)."""
    record = ROOT / '.watchdog/review-ready' / f'{pr}-{head}'
    if not record.exists():
        gh('pr', 'comment', str(pr), '--repo', '@REPO@', '--body',
           f'Review not started at {head}: {reason}.\n'
           'Implementer: fix and push; the review starts by itself.')
        record.parent.mkdir(parents=True, exist_ok=True)
        record.write_text(reason + '\n', encoding='utf-8')
    activate_implementer(issue)
    if decision:
        # The decision this replaces would be `return`: close it the way decide.md does. It
        # keeps its decide label, which reaction-triage.sh reads to reset the rejected rounds.
        names = {label['name'] for label in read_gh('issue', 'view', decision, '--repo', '@REPO@',
                                                     '--json', 'labels')['labels']}
        edit = ['--add-label', DONE]
        for label in ACTIVE:
            if label in names:
                edit += ['--remove-label', label]
        gh('issue', 'edit', decision, '--repo', '@REPO@', *edit)
        gh('issue', 'close', decision, '--repo', '@REPO@', '--comment',
           f'No decision session: PR #{pr} at {head} went back to the implementer of #{issue} ({reason}).')
    print(f'Review not started: {reason}; PR #{pr} returned to the implementer of #{issue}.')
    return 75  # A setup hold: no session and no failed run are charged.


def main():
    issue = os.environ['SORTIE_ISSUE_IDENTIFIER']
    labels = {label['name'] for label in read_gh('issue', 'view', issue, '--repo', '@REPO@',
                                                  '--json', 'labels')['labels']}
    decision = None
    if STAGE in labels:
        prs = read_gh('pr', 'list', '--repo', '@REPO@', '--state', 'open', '--head',
                      'feature/issue-' + issue, '--json', 'number,headRefOid,mergeable')
        if not prs:
            return return_missing_pr(issue)
        pr = prs[0]
        task = issue
        if review_run_hold.waiting(pr['number'], pr['headRefOid']):
            return 75
    elif DECIDE in labels:
        # A decision task names its PR with the reaction-triage marker; its task is the PR branch.
        body = read_gh('issue', 'view', issue, '--repo', '@REPO@', '--json', 'body')['body']
        marker = re.search(r'^decide-pr: @REPO@#(\d+)$', body or '', re.M)
        if not marker:
            return 0
        pr = read_gh('pr', 'view', marker[1], '--repo', '@REPO@',
                     '--json', 'number,state,headRefOid,headRefName,mergeable')
        branch = re.fullmatch(r'feature/issue-(\d+)', pr['headRefName'])
        if pr['state'] != 'OPEN' or not branch:
            return 0
        task, decision = branch[1], issue
    else:
        return 0
    number, head = pr['number'], pr['headRefOid']
    # A conflicting head may never get CI, so the conflict needs no wait for it.
    if pr.get('mergeable') == 'CONFLICTING':
        return return_to_implementer(task, number, head, 'conflict with main', decision)
    checks = read_gh('pr', 'checks', str(number), '--repo', '@REPO@',
                     '--json', 'name,bucket', codes=(0, 1, 8), no_checks=True)
    ci = [check for check in checks if check['name'] not in ('review-required', 'anwisa/review-required')]
    if not ci or any(check['bucket'] == 'pending' for check in ci):
        print('Review setup deferred: head CI pending; retry without consuming a session.')
        return 75  # EX_TEMPFAIL: mac4 preserves the workspace and session reserve.
    red = sorted({check['name'] for check in ci if check['bucket'] == 'fail'})
    form = form_checks()
    if red and all(name in form for name in red):
        return return_to_implementer(task, number, head, 'red form checks: ' + ', '.join(red), decision)
    if not decision:
        spec = importlib.util.spec_from_file_location('review_policy', ROOT / 'review-policy.py')
        policy = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(policy)
        try:
            mode = policy.auto_check('@REPO@', number, head)
        except policy.RepositoryInputError as error:
            print(f'Review readiness unavailable: {error}', file=sys.stderr)
            return 1
        if mode == 'pending':
            print('Review setup deferred: auto policy required CI pending; retry without consuming a session.')
            return 75
        if mode == 'auto':
            print('Review setup deferred: auto policy merged without a review session.')
            return 75
        # Completed non-green/missing required CI falls through to independent review.
    # Red code checks (verify) and any check outside the form set are judged by the review.
    return 0


if __name__ == '__main__':
    try:
        sys.exit(main())
    except (KeyError, ValueError, OSError, RuntimeError, sqlite3.Error, subprocess.TimeoutExpired):
        print('Review readiness unavailable; refusing to start the reviewer.', file=sys.stderr)
        sys.exit(1)
