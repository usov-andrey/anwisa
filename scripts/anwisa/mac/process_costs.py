"""Explicit process-cost receipts; read GitHub, never discover or publish costs."""
from datetime import datetime, timezone
import json
from pathlib import Path
import re


def render_input(key, inputs=Path(__file__).resolve().parent / 'render-inputs.json'):
    """An optional value from this install's render receipt; None when absent."""
    try:
        return json.loads(inputs.read_text(encoding='utf-8')).get(key) or None
    except (OSError, ValueError, AttributeError):
        return None


# The repository holding process-cost receipt issues: a render input, not a template constant.
SOURCE = render_input('process_cost_repo')


def instant(value):
    result = datetime.fromisoformat(value.replace('Z', '+00:00'))
    if result.tzinfo is None:
        raise ValueError('UTC timestamp required')
    return result.astimezone(timezone.utc)


def pages(gh, endpoint, key=None):
    result = gh('api', '--paginate', '--slurp', endpoint)
    if not isinstance(result, list):
        raise ValueError('GitHub data unavailable: ' + endpoint)
    rows = []
    for page in result:
        entries = page.get(key) if key and isinstance(page, dict) else page
        if not isinstance(entries, list) or any(not isinstance(row, dict) for row in entries):
            raise ValueError('invalid GitHub page: ' + endpoint)
        rows.extend(entries)
    return rows


def table(body):
    rows, active = [], False
    for line in (body or '').splitlines():
        if not line.strip().startswith('|'):
            active = False
            continue
        cells = [c.strip() for c in line.strip().strip('|').split('|')]
        if cells == ['repo', 'PR', 'review (UTC)', 'kind']:
            active = True
        elif active and all(re.fullmatch(r':?-+:?', c) for c in cells):
            continue
        elif active:
            if len(cells) != 4:
                raise ValueError('invalid table row')
            repo, pr, timestamp, kind = cells
            if not re.fullmatch(r'[\w.-]+/[\w.-]+', repo) or not pr.isdigit() or int(pr) < 1:
                raise ValueError('invalid repo or PR')
            if kind not in ('body-only', 'mixed') or not timestamp.endswith('Z'):
                raise ValueError('invalid kind or UTC timestamp')
            rows.append((repo, int(pr), instant(timestamp), kind))
    if not rows:
        raise ValueError('missing process-cost table')
    return rows


def receipts(gh):
    warnings, records = [], []
    if not SOURCE:
        return [], ['process-cost receipts not read: render input process_cost_repo missing']
    try:
        issues = pages(gh, f'repos/{SOURCE}/issues?state=all&labels=process-cost&per_page=100')
    except (ValueError, TypeError, KeyError) as error:
        return [], [str(error)]
    for issue in issues:
        ref = f"{SOURCE}#{issue.get('number', '?')}"
        try:
            if issue.get('state') != 'closed':
                raise ValueError('receipt is not closed')
            parent = gh('api', f"repos/{SOURCE}/issues/{issue['number']}/parent")
            if not isinstance(parent, dict) or not parent.get('number') or not parent.get('repository_url', '').endswith('/' + SOURCE):
                raise ValueError('missing parent in anwisa')
            records.append((ref, f"{SOURCE}#{parent['number']}", table(issue.get('body'))))
        except (ValueError, TypeError, KeyError) as error:
            warnings.append(ref + ': ' + str(error))
    return records, warnings


def allocate(gh, records, installs, since, until):
    """Reassign only unique full pairs; window membership follows completed_at, like runs-report.

    All history is supplied to match a review across report boundaries. A session keeps its entire
    measured cost in the window where it completed; it is never fractionally split or counted twice.
    """
    warnings, mixed, returns = [], [], []
    claims, seen, pull_cache, ci_cache = {}, set(), {}, {}
    for receipt, source, rows in records:
        for repo, pr, timestamp, kind in rows:
            label = f'{receipt}: {repo} PR {pr} {timestamp:%Y-%m-%dT%H:%M:%SZ}'
            if repo not in installs:
                continue  # Another install's receipt, not a malformed record.
            try:
                if (repo, pr) not in pull_cache:
                    pull_cache[repo, pr] = gh('pr', 'view', str(pr), '--repo', repo,
                                             '--json', 'closingIssuesReferences,headRefName')
                pull = pull_cache[repo, pr]
                if not isinstance(pull, dict):
                    raise ValueError('unknown PR')
                tasks = [str(i['number']) for i in pull.get('closingIssuesReferences', [])
                         if i.get('repository', {}).get('owner', {}).get('login', '') + '/' +
                         i.get('repository', {}).get('name', '') == repo]
                if len(tasks) != 1:
                    raise ValueError('PR must close exactly one task in its repository')
                reviews = pages(gh, f'repos/{repo}/pulls/{pr}/reviews?per_page=100')
                review = [r for r in reviews if r.get('submitted_at') and
                          instant(r['submitted_at']) == timestamp and r.get('state') == 'CHANGES_REQUESTED']
                if len(review) != 1:
                    raise ValueError('review timestamp does not identify one CHANGES_REQUESTED review')
                if kind == 'mixed':
                    if since <= timestamp < until:
                        mixed.append(label + ' → ' + source + ' (mixed; not subtracted)')
                    continue
                name, history = installs[repo]
                task_runs = sorted([r for r in history if str(r['identifier']) == tasks[0]],
                                   key=lambda r: instant(r['started_at']))
                matches = [r for r in task_runs if r['rule_name'] == 'review' and
                           instant(r['started_at']) <= timestamp <= instant(r['completed_at'])]
                if len(matches) != 1:
                    raise ValueError('review session missing or ambiguous')
                reviewer = matches[0]
                following = [r for r in task_runs if instant(r['started_at']) >= instant(reviewer['completed_at'])]
                if not following or following[0]['rule_name'] != 'implement':
                    raise ValueError('next implementer session missing or interrupted by another stage')
                pair = [reviewer, following[0]]
                selected = [r for r in pair if since <= instant(r['completed_at']) < until]
                if not selected:
                    continue
                key = (repo, pr, timestamp)
                if key in seen:
                    continue
                seen.add(key)
                keys = [(repo, r['id']) for r in pair]
                if any(k in claims for k in keys):
                    raise ValueError('session already assigned by another receipt')
                ci = None
                try:
                    # Query by creation day, then by exact session interval and PR/branch. CI can
                    # finish after the agent; its creation time identifies the initiating session.
                    start, end = instant(pair[0]['started_at']), instant(pair[-1]['completed_at'])
                    query = (repo, start.date(), end.date())
                    if query not in ci_cache:
                        ci_cache[query] = pages(gh, f'repos/{repo}/actions/runs?per_page=100&created={start:%Y-%m-%d}..{end:%Y-%m-%d}', 'workflow_runs')
                    ci = [run for run in ci_cache[query] if
                          (any(p.get('number') == pr for p in run.get('pull_requests', [])) or
                           (pull.get('headRefName') and run.get('head_branch') == pull['headRefName'])) and
                          any(instant(r['started_at']) <= instant(run['created_at']) <= instant(r['completed_at']) for r in selected)]
                    ci = list({run['id']: run for run in ci}.values())
                except (ValueError, KeyError, TypeError) as error:
                    warnings.append(label + ': CI unknown: ' + str(error))
                for k in keys:
                    claims[k] = source
                for r in selected:
                    r['process_source'] = source
                returns.append({'source': source, 'receipt': receipt, 'repo': repo, 'pr': pr,
                                'task': tasks[0], 'name': name, 'runs': selected, 'ci': ci})
            except (ValueError, KeyError, TypeError) as error:
                warnings.append(label + ': ' + str(error))
    return returns, mixed, warnings


def report(returns, mixed, warnings):
    out = ['## Process rules', '', 'Sessions moved out of the PR issue work; the overall summary counts them once. '
           'CI is the unique runs created during these sessions for the same PR or branch; unknown means the data is unavailable.', '',
           '| source | returns | sessions | time, s | tokens | CI |',
           '|---|---:|---:|---:|---:|---:|']
    groups = {}
    for item in returns:
        groups.setdefault(item['source'], []).append(item)
    details = []
    for source, items in sorted(groups.items()):
        runs = [r for item in items for r in item['runs']]
        duration = sum((instant(r['completed_at']) - instant(r['started_at'])).total_seconds() for r in runs)
        tokens = sum(r['total_tokens'] or 0 for r in runs)
        incomplete = any(not r['tokens_measured'] or r['unaccounted_turns'] for r in runs)
        ci = len({(item['repo'], c['id']) for item in items for c in (item['ci'] or [])})
        ci_text = str(ci) if all(i['ci'] is not None for i in items) else 'unknown'
        out.append(f'| {source}: {len(items)} returns | {len(items)} | {len(runs)} | {duration:.0f} | {tokens}'
                   f'{" (partial)" if incomplete else ""} | {ci_text} |')
        for item in items:
            ids = ', '.join(str(r['id']) for r in item['runs'])
            ci_ids = ', '.join(str(c['id']) for c in item['ci']) if item['ci'] is not None else 'unknown'
            details.append(f"- {item['receipt']} → {source}; {item['repo']} PR {item['pr']} (issue #{item['task']}): "
                       f"sessions {ids}; CI: {ci_ids or '0'}.")
    if not returns:
        out.append('| — | 0 | 0 | 0 | 0 | — |')
    out += ['', *details, '', *('- ' + line for line in mixed)]
    if warnings:
        out += ['', 'process-cost warnings:', *('- ' + line for line in warnings)]
    return '\n'.join(out)
