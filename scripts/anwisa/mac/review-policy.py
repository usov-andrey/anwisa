#!/usr/bin/env python3
"""Controller-owned review scope; read only immutable GitHub objects, never PR code.

The caller uses its ordinary read identity for classification/CI and mints the
reviewer App identity only for check publication. Automatic merges use the
controller identity and GitHub protection, with an exact-head compare-and-swap.
Mixed automatic/reviewer paths take the strictest mode and require independent
exact-head review through the reviewer App.
"""
import base64
import importlib.util
import json
import os
from pathlib import Path
import re
import runpy
import subprocess
import sys

ROOT = Path(__file__).resolve().parent
CHECK = 'anwisa/review-required'
REPOSITORY_INPUTS = runpy.run_path(str(ROOT / 'repository_inputs.py'))
RepositoryInputError = REPOSITORY_INPUTS['RepositoryInputError']

RANK = {'auto': 0, 'reviewer': 1, 'owner': 2}


def api(path, *, env=None, method='GET', body=None):
    args = ['gh', 'api', '-X', method, path]
    if body is not None:
        args += ['--input', '-']
    result = subprocess.run(args, input=json.dumps(body) if body is not None else None,
                            capture_output=True, text=True, env=env, timeout=30)
    if result.returncode:
        raise RuntimeError('review policy API read/publication unavailable')
    return json.loads(result.stdout)


def content(repo, path, ref):
    # A contents 404 is ambiguous (missing file or inaccessible repository). Listing
    # the root first distinguishes an absent policy from an API/permission failure.
    listing = api(f'repos/{repo}/contents?ref={ref}')
    entry = next((item for item in listing if item['name'] == path), None)
    if entry is None:
        return None
    if entry['type'] != 'file':
        raise ValueError('policy/manifest must be a file')
    obj = api(f'repos/{repo}/git/blobs/{entry["sha"]}')
    if obj['encoding'] != 'base64':
        raise ValueError('policy/manifest encoding unavailable')
    return json.loads(base64.b64decode(obj['content'], validate=False))


def glob_regex(glob):
    if not isinstance(glob, str) or not glob or '\\' in glob:
        raise ValueError('invalid policy glob')
    glob = glob.removeprefix('/')
    if not glob or any(part in ('', '.', '..') for part in glob.split('/')):
        raise ValueError('invalid policy glob')
    parts, i = [], 0
    while i < len(glob):
        if glob[i:i+3] == '**/':
            parts.append('(?:.*/)?'); i += 3
        elif glob[i:i+2] == '**':
            parts.append('.*'); i += 2
        elif glob[i] == '*':
            parts.append('[^/]*'); i += 1
        elif glob[i] == '?':
            parts.append('[^/]'); i += 1
        else:
            parts.append(re.escape(glob[i])); i += 1
    return re.compile('^' + ''.join(parts) + '$')


def classify(policy, paths):
    if policy is None:
        return 'reviewer'
    if (not isinstance(policy, dict) or type(policy.get('schemaVersion')) is not int or
            policy['schemaVersion'] != 1 or policy.get('default', 'reviewer') not in RANK or
            not isinstance(policy.get('rules'), list)):
        raise ValueError('invalid review policy')
    rules = []
    for rule in policy['rules']:
        if (not isinstance(rule, dict) or not {'glob', 'mode'} <= set(rule) or set(rule) - {'glob', 'mode', 'requiresGate', 'exclude'} or
                rule.get('mode') not in RANK):
            raise ValueError('invalid review policy rule (unsupported conditions fail closed)')
        if 'requiresGate' in rule and rule['requiresGate'] != 'arch-content-pure':
            raise ValueError('unsupported policy gate')
        excluded = rule.get('exclude', [])
        if not isinstance(excluded, list):
            raise ValueError('invalid policy exclusions')
        rules.append((glob_regex(rule['glob']), rule['mode'], [glob_regex(path) for path in excluded]))
    modes = []
    for path in paths:
        if (not isinstance(path, str) or path.startswith('/') or '\\' in path or
                any(part in ('', '.', '..') for part in path.split('/'))):
            raise ValueError('invalid changed path')
        # A policy cannot remove review from its own future edits.
        matches = [mode for pattern, mode, excluded in rules if pattern.fullmatch(path) and
                   not any(exception.fullmatch(path) for exception in excluded)]
        modes.append('reviewer' if path == 'review-policy.json' else
                     max(matches, key=RANK.get) if matches else policy.get('default', 'reviewer'))
    return max(modes, key=RANK.get) if modes else 'reviewer'


def history_policy_path(path, templates):
    return (path.startswith(('.github/workflows/', '.github/actions/')) or
            path.rsplit('/', 1)[-1] in ('action.yml', 'action.yaml') or
            (templates and path.startswith(('scripts/onboard/', 'scripts/lib/workflow_yaml/'))) or
            (templates and path in ('scripts/ci-history-check.py', 'scripts/onboard.ps1', 'scripts/verify.ps1')))


def snapshot(repo, number, profile):
    pr = api(f'repos/{repo}/pulls/{number}')
    head, base = pr['head']['sha'], pr['base']['sha']
    if pr['state'] != 'open' or pr['draft'] or pr['base']['repo']['full_name'].lower() != repo.lower():
        raise ValueError('automatic policy requires an open ready PR in this repository')
    if not all(re.fullmatch('[0-9a-f]{40}', sha) for sha in (head, base)):
        raise ValueError('invalid PR commit')
    files = []
    for page in range(1, 31):
        batch = api(f'repos/{repo}/pulls/{number}/files?per_page=100&page={page}')
        files.extend(batch)
        if len(batch) < 100:
            break
    # GitHub truncates at 3000: do not classify an incomplete list, even at that boundary.
    if len(files) != pr['changed_files'] or len(files) >= 3000:
        raise ValueError('incomplete PR paths')
    paths = []
    for file in files:
        paths.append(file['filename'])
        if file['status'] == 'renamed':
            paths.append(file['previous_filename'])
    policy = content(repo, 'review-policy.json', base)
    if not profile.get('requiresGate') and policy and any(
            isinstance(rule, dict) and 'requiresGate' in rule for rule in policy.get('rules', [])):
        raise ValueError('repository profile does not enable policy gates')
    mode = classify(policy, paths)
    supplier_policy = profile.get('ci') != 'protection'
    if mode == 'auto' and (supplier_policy or profile.get('ciHistory')):
        # Approval through the pinned launcher scans the reviewed tree. The auto
        # route has only paths and never publishes for a CI definition change.
        if any(history_policy_path(path, supplier_policy) for path in paths):
            mode = 'reviewer'
    return pr, mode


def ci_state(repo, head, base, profile):
    if profile.get('ci') == 'protection':
        return game_ci_state(repo, head, base, profile)
    # Anwisa's versioned required-context manifest is authoritative; its CI source
    # is GitHub Actions (15368), matching the protection canon. Never trust a PR edit.
    tree = api(f'repos/{repo}/git/trees/{base}?recursive=1')
    if tree.get('truncated'):
        raise ValueError('incomplete base tree')
    entry = next(x for x in tree['tree'] if x['path'] == 'scripts/required-checks-manifest.json')
    blob = api(f'repos/{repo}/git/blobs/{entry["sha"]}')
    manifest = json.loads(base64.b64decode(blob['content']))
    required = {name for name, value in manifest.items() if value['required'] is True}
    if not required or CHECK in required:
        raise ValueError('invalid required CI manifest')
    return check_states(repo, head, required)


def game_ci_state(repo, head, base, profile):
    # Games have no required-checks manifest. Read protection, preserving its CI
    # contexts; exclude only our check, whose success we are about to publish.
    protection = api(f'repos/{repo}/branches/main/protection/required_status_checks')
    required = {item['context'] for item in protection['checks']} | set(protection['contexts'])
    required.discard(CHECK)
    if 'verify' not in required:
        raise ValueError('game protection must require verify')
    if profile.get('requiresGate') == 'arch-content-pure':
        # requiresGate is a rule inside architecture-check, executed by verify-fast,
        # not a standalone GitHub context. Never edit the game's policy to adapt it.
        tree = api(f'repos/{repo}/git/trees/{base}?recursive=1')
        if tree.get('truncated'):
            raise ValueError('incomplete architecture tree')
        entry = next(x for x in tree['tree'] if x['path'] == 'scripts/architecture-check.ps1')
        blob = api(f'repos/{repo}/git/blobs/{entry["sha"]}')
        source = base64.b64decode(blob['content']).decode('utf-8-sig')
        if not re.search(r'^\s*# rule: arch-content-pure\s*$', source, re.M):
            raise ValueError('arch-content-pure rule is absent')
        required.add('verify-fast')
    return check_states(repo, head, required, include_statuses=True)


def check_states(repo, head, required, *, include_statuses=False):
    runs = []
    for page in range(1, 101):
        result = api(f'repos/{repo}/commits/{head}/check-runs?filter=latest&per_page=100&page={page}')
        runs.extend(result['check_runs'])
        if len(runs) >= result['total_count']:
            break
    if len(runs) != result['total_count']:
        raise ValueError('incomplete head CI')
    if include_statuses:
        return protection_states(repo, head, required, runs)
    states = []
    for name in sorted(required):
        candidates = [run for run in runs if run['name'] == name and run['app']['id'] == 15368]
        if not candidates:
            states.append('red')
            continue
        # A rerun can coexist with an older green suite. Only the newest run from
        # the required publisher counts; an older success cannot cover a pending run.
        latest = max(candidates, key=lambda run: run['id'])
        if latest['head_sha'] != head:
            states.append('red')
        elif latest['status'] in ('queued', 'in_progress', 'waiting', 'requested', 'pending'):
            states.append('pending')
        elif latest['status'] == 'completed' and latest['conclusion'] == 'success':
            states.append('green')
        else:
            states.append('red')
    # Wait for a real required run even when another context has already failed.
    # Once none is running, missing/failed/untrusted CI must reach ordinary review.
    return 'pending' if 'pending' in states else 'red' if 'red' in states else 'green'


def protection_states(repo, head, required, runs):
    # Game workflows publish some protection contexts only as commit statuses.
    # Read the individual records, not the combined status (which hides history).
    statuses = []
    for page in range(1, 101):
        batch = api(f'repos/{repo}/commits/{head}/statuses?per_page=100&page={page}')
        statuses.extend(batch)
        if len(batch) < 100:
            break
    else:
        raise ValueError('incomplete head statuses')
    states = []
    for name in sorted(required):
        sources = []
        checks = [run for run in runs if run['name'] == name and run['app']['id'] == 15368]
        if checks:
            latest = max(checks, key=lambda run: run['id'])
            if latest['head_sha'] != head:
                sources.append('red')
            elif latest['status'] in ('queued', 'in_progress', 'waiting', 'requested', 'pending'):
                sources.append('pending')
            elif latest['status'] == 'completed' and latest['conclusion'] == 'success':
                sources.append('green')
            elif latest['status'] == 'completed' and latest['conclusion'] == 'skipped':
                # Duplicate jobs skipped by another workflow are no evidence.
                # They need a trusted success from the other source to be green.
                pass
            else:
                sources.append('red')
        trusted = [status for status in statuses if status['context'] == name and
                   status['creator']['login'] == 'github-actions[bot]']
        if trusted:
            latest = max(trusted, key=lambda status: status['id'])
            sources.append({'success': 'green', 'pending': 'pending'}.get(latest['state'], 'red'))
        # Neither source may hide the other's active rerun or failure. Missing
        # contexts, foreign publishers and skipped-only checks fail closed.
        states.append('pending' if 'pending' in sources else 'red' if 'red' in sources else
                      'green' if 'green' in sources else 'red')
    return 'pending' if 'pending' in states else 'red' if 'red' in states else 'green'


def auto_check(repo, number, expected_head, *, merge=True):
    # Explicit migrations only; other consumers retain their existing review route.
    directory = REPOSITORY_INPUTS['input_directory'](install=ROOT)
    profile = REPOSITORY_INPUTS['repository_profile'](directory, repo)
    if not profile.get('policy'):
        return None
    # Before the first publication attempt, any unavailable/invalid input can only
    # revoke automatic handling. Ordinary independent review must remain reachable
    # so it can judge CI failures and repair a malformed base policy.
    try:
        pr, mode = snapshot(repo, number, profile)
        head, base = pr['head']['sha'], pr['base']['sha']
        if head != expected_head:
            raise ValueError('head moved during policy classification')
        if mode != 'auto':
            return mode
        state = ci_state(repo, head, base, profile)
        if state != 'green':
            return state
        spec = importlib.util.spec_from_file_location('reviewer_app', ROOT / 'reviewer-app.py')
        reviewer = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(reviewer)
        env = reviewer.environment(repo)
        if env is None:
            raise ValueError('automatic policy requires the reviewer App')
        app_id = int(env['ANWISA_REVIEWER_APP_ID'])
        login = env['ANWISA_REVIEWER_APP_LOGIN']
        # Re-read both pointers after file pagination, CI reads and minting.
        current = api(f'repos/{repo}/pulls/{number}')
        if (current['head']['sha'] != head or current['base']['sha'] != base or
                current['state'] != 'open' or current['draft']):
            raise ValueError('PR changed before automatic publication')
    except Exception:
        # Do not print exception text: API/credential helpers may include secrets.
        print('Automatic review unavailable before publication; independent review required.', file=sys.stderr)
        return 'reviewer'
    # Publication and merge errors must propagate, even if their outcome is unknown.
    # In progress first: an uncertain/failed publication never leaves a new success.
    check = api(f'repos/{repo}/check-runs', env=env, method='POST', body={
        'name': CHECK, 'head_sha': head, 'status': 'in_progress'})
    if (check['app']['id'] != app_id or check['app']['slug'] + '[bot]' != login or
            check['head_sha'] != head):
        raise ValueError('automatic check publisher mismatch')
    conclusion = 'failure'
    try:
        current = api(f'repos/{repo}/pulls/{number}')
        if current['head']['sha'] != head or current['base']['sha'] != base or ci_state(repo, head, base, profile) != 'green':
            raise ValueError('head/base/CI changed before automatic completion')
        conclusion = 'success'
    finally:
        completed = api(f'repos/{repo}/check-runs/{check["id"]}', env=env, method='PATCH', body={
            'status': 'completed', 'conclusion': conclusion,
            'output': {'title': CHECK, 'summary': f'Policy at base {base}: all changed paths are auto; required CI at {head}: {conclusion}.'}})
        if (completed['id'] != check['id'] or completed['conclusion'] != conclusion or
                completed['status'] != 'completed' or completed['app']['id'] != app_id):
            raise ValueError('automatic check completion unconfirmed')
    if not merge:
        # Explicit update delivery already requested GitHub auto-merge. Publish only.
        return 'auto'
    # A stage setup hold does not seed Sortie's after-session merge reaction.
    # Complete this no-session route here using the controller identity. The REST
    # merge endpoint enforces branch protection; never use an admin bypass.
    merged = api(f'repos/{repo}/pulls/{number}/merge', method='PUT', body={
        'sha': head, 'merge_method': 'squash'})
    if merged.get('merged') is not True:
        raise ValueError('automatic merge was not confirmed')
    return 'auto'
