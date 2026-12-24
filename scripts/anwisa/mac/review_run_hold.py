#!/usr/bin/env python3
"""Publish a review deferral for a repository-owned Actions run."""
import argparse
import fcntl
import json
from pathlib import Path
import re
import subprocess
import sys
import time

REPO = '@REPO@'
RUN_HOLD_SECONDS = 6 * 60 * 60
PENDING = ('queued', 'in_progress')
WORKSPACE_STATE = Path('.sortie')
HISTORY = WORKSPACE_STATE / 'review-run-holds.json'
EXIT_RECORD = WORKSPACE_STATE / 'review-ci-pending'


def run_status(run_id):
    """Read with the controller's gh identity. Return None for a missing or foreign run."""
    try:
        result = subprocess.run(
            ['gh', 'api', f'repos/{REPO}/actions/runs/{run_id}', '--jq',
             '{id, repository: .repository.full_name, status}'],
            capture_output=True, text=True, timeout=30, check=True)
        run = json.loads(result.stdout)
        repository = run['repository'].lower()
        if str(run['id']) == run_id and repository:
            if repository != REPO.lower():
                return None
            status = run['status']
            if isinstance(status, str) and status:
                return status
    except subprocess.CalledProcessError as error:
        if re.fullmatch(r'gh: [^\r\n]+ \(HTTP 404\)', error.stderr.strip()):
            return None
    except (subprocess.SubprocessError, ValueError, KeyError, TypeError, AttributeError, OSError):
        pass
    raise RuntimeError(f'Actions run {run_id} could not be read in {REPO}.')


def read_history():
    try:
        return json.loads(HISTORY.read_text(encoding='utf-8'))
    except FileNotFoundError:
        return []


def write_state(path, text):
    temporary = path.with_suffix('.tmp')
    temporary.write_text(text, encoding='utf-8')
    temporary.replace(path)


def waiting(pr, head):
    """Retire the active hold once, preserving its receipt for repeat attempts."""
    history = read_history()
    if not history or not history[-1]['active']:
        return False
    record = history[-1]
    run_id = record['run']
    if ((record['pr'], record['head']) == (pr, head.lower())
            and time.time() - record['recorded_at'] < RUN_HOLD_SECONDS
            and run_status(run_id) in PENDING):
        print(f'Review setup deferred: Actions run {run_id} pending; retry without consuming a session.')
        return True
    record['active'] = False
    write_state(HISTORY, json.dumps(history))
    print(f'Review setup released: Actions run {run_id} no longer holds this head.')
    return False


def defer(pr, head, run_id, body_file):
    if not re.fullmatch(r'[1-9][0-9]*', run_id):
        raise ValueError('Actions run ID must be a positive number.')
    if not re.fullmatch(r'[0-9a-fA-F]{40}', head):
        raise ValueError('Pass the full reviewed head SHA.')
    head = head.lower()
    WORKSPACE_STATE.mkdir(exist_ok=True)
    with (WORKSPACE_STATE / 'review-run.lock').open('a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        history = read_history()
        if any((item['pr'], item['head'], item['run']) == (pr, head, run_id) for item in history):
            raise ValueError(f'Actions run {run_id} already deferred review at {head}.')
        if EXIT_RECORD.exists() or (history and history[-1]['active']):
            raise ValueError('This review already has a pending deferral.')
        try:
            status = run_status(run_id)
        except RuntimeError:
            status = None
        if status is None:
            raise ValueError(f'Actions run {run_id} could not be verified in {REPO}.')
        if status not in PENDING:
            raise ValueError(f'Actions run {run_id} in {REPO} is neither queued nor in progress.')

        launcher = Path(__file__).with_name('pwsh-startup.py')
        reviewer_args = '@REVIEWER_ARGUMENT@'.split()
        posted = subprocess.run(
            [sys.executable, '-B', str(launcher), '--reviewer', *reviewer_args,
             '-Repo', REPO, '-PR', str(pr), '-Action', 'comment', '-ReviewedSha', head,
             '-ReviewerAgent', 'sortie-reviewer', '-ReviewerModel', '@REVIEW_MODEL@',
             '-PendingEvidenceRun', run_id, '-BodyFile', body_file])
        if posted.returncode:
            return posted.returncode
        history.append(dict(pr=pr, head=head, run=run_id, recorded_at=time.time(), active=True))
        write_state(HISTORY, json.dumps(history))
        # mac8 consumes this one-shot signal, leaving HISTORY for before_run.
        write_state(EXIT_RECORD, f'{head}\n{run_id}\n')
        write_state(WORKSPACE_STATE / 'status',
                    f'needs-human-review\nReview deferred on Actions run {run_id} at {head}.\n')
        return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--pr', type=int, required=True)
    parser.add_argument('--head', required=True)
    parser.add_argument('--run', required=True)
    parser.add_argument('--body-file', required=True)
    args = parser.parse_args()
    try:
        return defer(args.pr, args.head, args.run, args.body_file)
    except (ValueError, OSError) as error:
        print(f'Review deferral refused: {error}', file=sys.stderr)
        return 1


if __name__ == '__main__':
    sys.exit(main())
