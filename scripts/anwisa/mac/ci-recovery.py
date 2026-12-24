#!/usr/bin/env python3
"""Watchdog repair for approved PRs blocked by a cancelled required Actions suite.

One persistent attempt per repo/head/run; never merge or approve. The normal Sortie
reaction owns merging. Status is included in the watchdog's existing status issue.
"""
import argparse
import fcntl
import json
from pathlib import Path
import subprocess
import time
from urllib.parse import quote

REPORT_AFTER = 20 * 60
# Owner and reviewer (rendered). A repo without required reviews reports an empty
# reviewDecision even after approval; their latest head review decides there.
TRUSTED = {login.lower() for login in json.loads('@TRUSTED_AUTHORS_JSON@')}


def gh(*args, optional=False):
    result = subprocess.run(['gh', *args], capture_output=True, text=True, timeout=60)
    if result.returncode:
        if optional and '(HTTP 404)' in result.stderr:
            return {}
        # Never relay command output (it may contain credentials).
        raise RuntimeError('GitHub request failed (exit ' + str(result.returncode) + ')')
    return json.loads(result.stdout) if result.stdout.strip() else None


def pages(endpoint, key=None):
    return [item for page in gh('api', '--paginate', '--slurp', endpoint)
            for item in (page[key] if key else page)]


def required(repo, branch):
    base = f'repos/{repo}'
    protection = gh('api', f'{base}/branches/{quote(branch, safe="")}/protection/required_status_checks',
                    optional=True)
    checks = {(c['context'], c.get('app_id')) for c in protection.get('checks', [])}
    checks |= {(c, None) for c in protection.get('contexts', []) if c not in {x[0] for x in checks}}
    for rule in gh('api', f'{base}/rules/branches/{quote(branch, safe="")}'):
        if rule['type'] == 'required_status_checks':
            checks |= {(c['context'], c.get('integration_id'))
                       for c in rule['parameters']['required_status_checks']}
    return checks


def save(path, data):
    temporary = path.with_suffix('.tmp')
    temporary.write_text(json.dumps(data, sort_keys=True) + '\n', encoding='utf-8')
    temporary.replace(path)


def report(state, status):
    path = state / 'status'
    try:
        previous = path.read_text(encoding='utf-8')
    except OSError:
        previous = None
    text = status + '\n'
    path.write_text(text, encoding='utf-8')
    if text != previous:
        print(status, flush=True)


def recover(repo, state):
    state.mkdir(parents=True, exist_ok=True)
    with (state / 'lock').open('w') as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return
        journal = state / 'attempts.json'
        attempts = json.loads(journal.read_text()) if journal.exists() else {}
        messages = []
        try:
            prs = pages(f'repos/{repo}/pulls?state=open&per_page=100')
            for pr in prs:
                try:
                    messages.extend(inspect(repo, pr['number'], attempts, journal))
                except (RuntimeError, subprocess.TimeoutExpired, KeyError, TypeError, ValueError):
                    messages.append(f'ci-recovery: PR #{pr["number"]}: inspection failed; operator check needed')
        except (RuntimeError, subprocess.TimeoutExpired, KeyError, TypeError, ValueError):
            messages.append('ci-recovery: PR discovery failed; operator check needed')
        status = '\n'.join(messages) or 'ci-recovery: no approved blocked PR needs cancellation recovery'
        report(state, status)


def approved(repo, number, pr):
    if pr['reviewDecision'] == 'APPROVED':
        return True
    if pr['reviewDecision']:
        return False  # Protection requires reviews and has decided against approval.
    # COMMENTED does not change a decision; DISMISSED and CHANGES_REQUESTED revoke it.
    reviews = [r for r in pages(f'repos/{repo}/pulls/{number}/reviews?per_page=100')
               if r['commit_id'] == pr['headRefOid']
               and (r.get('user') or {}).get('login', '').lower() in TRUSTED
               and r['state'] in ('APPROVED', 'CHANGES_REQUESTED', 'DISMISSED')]
    return bool(reviews) and max(reviews, key=lambda r: r['id'])['state'] == 'APPROVED'


def inspect(repo, number, attempts, journal):
    fields = 'state,isDraft,headRefOid,baseRefName,mergeStateStatus,reviewDecision'
    pr = gh('pr', 'view', str(number), '--repo', repo, '--json', fields)
    if (pr['state'] != 'OPEN' or pr['isDraft'] or pr['mergeStateStatus'] != 'BLOCKED'
            or not approved(repo, number, pr)):
        return []
    sha = pr['headRefOid']
    prefix = f'{repo}/{sha}/'
    prior = [v for k, v in attempts.items() if k.startswith(prefix)]
    now = time.time()
    if prior and now - min(v['at'] for v in prior) >= REPORT_AFTER:
        return [f'ci-recovery: PR #{number} head {sha}: STILL BLOCKED after one recovery; operator check needed']
    required_checks = required(repo, pr['baseRefName'])
    checks = pages(f'repos/{repo}/commits/{sha}/check-runs?filter=all&per_page=100', 'check_runs')
    candidates = {}
    running = False
    for context, app in required_checks:
        matching = [c for c in checks if c['head_sha'] == sha and c['name'] == context
                    and app in (None, -1, c['app']['id'])]
        if not matching:
            continue
        # Suite creation, not completion or job allocation order, owns protection.
        latest = max(matching, key=lambda c: (c['check_suite']['id'], c['id']))
        if latest['status'] != 'completed':
            running = True
        # The always-running verify verdict can fail when a lane is cancelled.
        elif latest['conclusion'] == 'cancelled' or (
                context == 'verify' and latest['conclusion'] == 'failure'):
            candidates[latest['id']] = latest
    messages = []
    if candidates:
        runs = pages(f'repos/{repo}/actions/runs?head_sha={sha}&per_page=100', 'workflow_runs')
        for check in candidates.values():
            matching = [r for r in runs if r['head_sha'] == sha and
                        r['check_suite_id'] == check['check_suite']['id']]
            if len(matching) != 1:
                messages.append(f'ci-recovery: PR #{number}: required suite has no unique Actions run; operator check needed')
                continue
            run = matching[0]
            if run['status'] != 'completed' or run['conclusion'] != 'cancelled':
                if check['conclusion'] == 'cancelled' or run['status'] != 'completed':
                    messages.append(f'ci-recovery: PR #{number} run {run["id"]}: Actions run is not a completed cancellation; waiting for GitHub')
                continue
            key = prefix + str(run['id'])
            if key in attempts:
                messages.append(f'ci-recovery: PR #{number} run {run["id"]}: recovery already attempted; waiting at most 20 minutes')
                continue
            jobs = pages(f'repos/{repo}/actions/runs/{run["id"]}/jobs?per_page=100', 'jobs')
            # Rerun the WHOLE workflow only when EVERY job requests self-hosted.
            # Cancelled-before-dispatch jobs with unknown labels fail closed.
            if not jobs or any('self-hosted' not in j.get('labels', []) for j in jobs):
                messages.append(f'ci-recovery: PR #{number} run {run["id"]}: self-hosted execution unproven; operator check needed')
                continue
            # Recheck head/approval immediately before mutation; edits are not new heads.
            current = gh('pr', 'view', str(number), '--repo', repo, '--json', fields)
            if current != pr or not approved(repo, number, current):
                messages.append(f'ci-recovery: PR #{number}: state changed; retry inspection next tick')
                continue
            attempts[key] = {'at': now}
            save(journal, attempts)  # At most once even after crash or command failure.
            # A cancelled run needs a full rerun, rather than --failed (failed jobs only).
            try:
                gh('api', '--method', 'POST', f'repos/{repo}/actions/runs/{run["id"]}/rerun')
            except (RuntimeError, subprocess.TimeoutExpired):
                messages.append(f'ci-recovery: PR #{number} run {run["id"]}: rerun request failed; attempt consumed; operator check needed')
                continue
            messages.append(f'ci-recovery: PR #{number} head {sha}: reran cancelled required run {run["id"]} once (self-hosted)')
    if messages:
        return messages
    if running:
        return [f'ci-recovery: PR #{number} head {sha}: required checks still running; waiting']
    if prior:
        return [f'ci-recovery: PR #{number} head {sha}: recovery submitted; waiting at most 20 minutes for GitHub to unblock']
    return [f'ci-recovery: PR #{number} head {sha}: BLOCKED without a cancelled required Actions run; operator check needed']


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--repo', required=True)
    parser.add_argument('--state', type=Path, required=True)
    args = parser.parse_args()
    try:
        recover(args.repo, args.state)
    except (OSError, ValueError, TypeError):
        # Never discard an unreadable journal: it may already contain the attempt.
        status = 'ci-recovery: recovery state unreadable; operator check needed'
        args.state.mkdir(parents=True, exist_ok=True)
        report(args.state, status)
