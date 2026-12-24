#!/usr/bin/env python3
"""Weekly numbers of trust in the pipeline, for one target repository.

1. Owner defects (`type:defect` + `found-by:owner`, opened in the window) split into regressions,
   other analysed defects, and defects awaiting analysis.
2. Share found by the owner among defects with a recorded source, with missing sources counted apart.
3. Reviews on a red form: CHANGES_REQUESTED reviews by trusted reviewers whose head (`commit_id`)
   had a form context red at review time, from the check runs and the status history of that SHA.
4. and on: each count the install's profiles supply (render.py hook point trust_counts), per merged
   PR: the rows of its install event file, per issue of a PR merged in the window (branch
   `feature/issue-N`, else its first closing reference). Two PRs of one issue count once.
Then: change requests per merged PR, on a red code check, and repeated on the same PR head.

GitHub data is read in one pass, at most GH_LIMIT gh calls, and cached in
.state/trust-report/<until date>.json next to this script; the event files are read on each run.
The output has numbers and links only: no review, issue or PR text.
Usage: trust-report.py --install DIR [--repo OWNER/REPO] [--days 7] [--since ISO] [--until ISO]
"""
import argparse
import json
import re
import statistics
import subprocess
import sys
from collections import Counter
from pathlib import Path
from datetime import datetime, timedelta, timezone

GH_LIMIT = 200
CACHE_VERSION = 3
FORM = ('pr-body', 'new-tests-check', 'linked-issue')
REVIEW_REQUIRED = ('review-required', 'anwisa/review-required')
RED = {'failure', 'error', 'timed_out', 'action_required', 'startup_failure'}
# Per merged PR counts: label, unit, install-relative JSON-lines events file and the limit above which
# an issue is listed.
COUNTS = json.loads(r'@TRUST_COUNTS_JSON@')
COMMIT_BATCH = 10
SEARCH_LIMIT = 1000
SEARCH = '''query($q: String!, $cursor: String) {
  search(query: $q, type: ISSUE, first: 100, after: $cursor) {
    issueCount pageInfo { hasNextPage endCursor }
    nodes { ... on PullRequest { number mergedAt headRefName
      closingIssuesReferences(first: 5) { nodes { number repository { nameWithOwner } } }
      reviews(first: 100, states: CHANGES_REQUESTED) { totalCount
        nodes { url submittedAt author { login } commit { oid } } } } }
  }
}'''


def commits_query(owner, name, shas):
    commits = ' '.join(f'c{i}: object(oid: "{sha}") {{ ... on Commit {{ checkSuites(first: 100) {{ totalCount '
                       f'nodes {{ checkRuns(first: 30, filterBy: {{checkType: ALL}}) {{ totalCount '
                       f'nodes {{ name conclusion completedAt }} }} }} }} }} }}' for i, sha in enumerate(shas))
    return f'query {{ repository(owner: "{owner}", name: "{name}") {{ {commits} }} }}'


def parse(ts):
    value = datetime.fromisoformat(re.sub(r'\.\d+', '', ts.replace('Z', '+00:00')))
    return value if value.tzinfo else value.replace(tzinfo=timezone.utc)


def iso(value):
    return value.astimezone(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')


class Gh:
    """Counts gh calls; refuses the call that would pass the limit."""

    def __init__(self, limit):
        self.limit, self.calls = limit, 0

    def __call__(self, *args):
        if self.calls >= self.limit:
            return None
        self.calls += 1
        result = subprocess.run(['gh', *args], capture_output=True, text=True, timeout=120)
        if result.returncode != 0:
            lines = result.stderr.strip().splitlines()
            sys.exit(f'gh call {self.calls} failed: exit {result.returncode}' + (f': {lines[-1]}' if lines else ''))
        return json.loads(result.stdout)


def window_reviews(pr, history, since, until, missing):
    """Classify repeats using every visible rejection by each trusted reviewer on this PR."""
    earliest = {}
    for r in history:
        key = (r['reviewer'], r['sha'])
        earliest[key] = min(earliest.get(key, r['submitted']), r['submitted'])
    for r in history:
        submitted, author, sha = r['submitted'], r['reviewer'], r['sha']
        if since <= submitted < until:
            repeat = None
            if sha:
                if earliest[author, sha] < submitted:
                    repeat = True
                elif not missing and earliest.get((author, None), submitted) >= submitted:
                    repeat = False
            yield dict(number=pr, url=r['url'], submitted=submitted, sha=sha, repeat=repeat)


def fetch(gh, repo, since, until, reviewers):
    """Keep the fields needed for the numbers and links."""
    data = dict(version=CACHE_VERSION, repo=repo, since=since, until=until, incomplete=[],
                unread_prs=None, unread_reviews=0, unknown_checks=[])
    pages = gh('api', '--paginate', '--slurp',
               f'repos/{repo}/issues?state=all&labels=type:defect&since={since}&per_page=100')
    data['defects'] = []
    for page in pages:
        for issue in page:
            if 'pull_request' in issue or not since <= iso(parse(issue['created_at'])) < until:
                continue
            labels = {label['name'] for label in issue['labels']}
            source_recorded = any(label.startswith('found-by:') for label in labels)
            analysed = any(label.startswith('class:') for label in labels)
            owner = 'found-by:owner' in labels
            data['defects'].append(dict(number=issue['number'],
                                        owner=owner if source_recorded else None,
                                        regression=None if owner and not analysed else 'class:regression' in labels))
    data['merged'], data['reviews'] = [], []
    query, cursor = f'repo:{repo} is:pr updated:>={since} created:<{until}', None
    read_prs, search_slots = 0, 0
    while True:
        args = ['api', 'graphql', '-f', 'query=' + SEARCH, '-f', 'q=' + query]
        page = gh(*args, *(['-f', 'cursor=' + cursor] if cursor else []))
        if page is None:
            data['incomplete'].append('pull request search stopped at the gh call limit')
            break
        search = page['data']['search']
        if not cursor and search['issueCount'] > SEARCH_LIMIT:
            data['incomplete'].append(f"search found {search['issueCount']} pull requests, reads {SEARCH_LIMIT}")
        search_slots += len(search['nodes'])
        for pr in search['nodes']:
            if not pr:
                continue
            read_prs += 1
            branch = re.fullmatch(r'feature/issue-(\d+)', pr['headRefName'] or '')
            closing = [n['number'] for n in pr['closingIssuesReferences']['nodes']
                       if n['repository']['nameWithOwner'].lower() == repo.lower()]
            issue = branch[1] if branch else (str(closing[0]) if closing else None)
            nodes = [r for r in pr['reviews']['nodes'] if r]
            missing = max(0, pr['reviews']['totalCount'] - len(nodes))
            history = [dict(url=r['url'], submitted=r['submittedAt'], sha=(r['commit'] or {}).get('oid'),
                            reviewer=r['author']['login']) for r in nodes
                       if (r['author'] or {}).get('login') in reviewers]
            if pr['mergedAt'] and since <= pr['mergedAt'] < until:
                data['merged'].append(dict(number=pr['number'], issue=issue, rejections=len(history),
                                           unread_reviews=missing))
            if missing:
                data['unread_reviews'] += missing
                data['incomplete'].append(f"PR {pr['number']}: {pr['reviews']['totalCount']} change requests, "
                                          f'reads {len(nodes)}')
            data['reviews'].extend(window_reviews(pr['number'], history, since, until, missing))
        data['unread_prs'] = max(0, search['issueCount'] - read_prs)
        if not search['pageInfo']['hasNextPage'] or search_slots >= SEARCH_LIMIT:
            break
        cursor = search['pageInfo']['endCursor']
    data['checks'] = {}
    shas = sorted({r['sha'] for r in data['reviews'] if r['sha']})
    owner, name = repo.split('/')
    for start in range(0, len(shas), COMMIT_BATCH):
        batch = shas[start:start + COMMIT_BATCH]
        page = gh('api', 'graphql', '-f', 'query=' + commits_query(owner, name, batch))
        if page is None:
            data['incomplete'].append('check runs stopped at the gh call limit')
            break
        for i, sha in enumerate(batch):
            suites = (page['data']['repository'][f'c{i}'] or {}).get('checkSuites')
            if suites is None:
                data['unknown_checks'].append(sha)
                suites = dict(totalCount=0, nodes=[])
            if suites['totalCount'] > len(suites['nodes']) or any(
                    s['checkRuns']['totalCount'] > len(s['checkRuns']['nodes']) for s in suites['nodes']):
                data['incomplete'].append(f'{sha}: more check runs than one page')
                data['unknown_checks'].append(sha)
            data['checks'][sha] = [dict(name=c['name'], conclusion=(c['conclusion'] or '').lower(),
                                        completed=c['completedAt'])
                                   for s in suites['nodes'] for c in s['checkRuns']['nodes']
                                   if c['completedAt']]
    # Statuses are the required contexts; a re-run on the same head replaces the latest one, so
    # only their history tells the state at review time.
    data['statuses'] = {}
    for sha in shas:
        pages = gh('api', '--paginate', '--slurp', f'repos/{repo}/commits/{sha}/statuses?per_page=100')
        if pages is None:
            data['incomplete'].append('statuses stopped at the gh call limit')
            break
        data['statuses'][sha] = [dict(name=s['context'], conclusion=s['state'], completed=s['created_at'])
                                 for page in pages for s in page]
    return data


def red_contexts(runs, submitted):
    """Red contexts at review time: the latest check run and the latest status of each
    context completed by then; either one red makes the context red."""
    red = set()
    for source in runs:
        latest = {}
        for run in sorted(source, key=lambda r: r['completed']):
            if run['completed'] <= submitted:
                latest[run['name']] = run['conclusion']
        red |= {name for name, conclusion in latest.items() if conclusion in RED}
    return sorted(red)


def receipt(install):
    path = install / 'render-inputs.json'
    return json.loads(path.read_text(encoding='utf-8')) if path.exists() else {}


def events(install, name, relative):
    """Event rows per issue of this install; rows of other installs are skipped."""
    counts = {}
    path = install / relative
    for line in path.read_text(encoding='utf-8').splitlines() if path.exists() else []:
        row = json.loads(line)
        if name and row.get('install', name) != name:
            continue
        counts[str(row['issue'])] = counts.get(str(row['issue']), 0) + 1
    return counts


def percent(part, whole):
    return f'{part} of {whole} ({100 * part / whole:.0f}%)' if whole else f'{part} of 0'


def review_rounds(data, reviews, first):
    merged = data['merged']
    totals = [m['rejections'] for m in merged if not m['unread_reviews']]
    size = len(totals)
    distribution = (f'median {statistics.median(totals):g}, mean {statistics.mean(totals):.1f}, '
                    f'largest {max(totals)}; 0: {percent(totals.count(0), size)}, '
                    f'1: {percent(totals.count(1), size)}, 2 or more: '
                    f'{percent(sum(n >= 2 for n in totals), size)}' if totals else 'no known merged PRs')
    if size < len(merged):
        distribution += f'; merged PRs with unknown totals {len(merged) - size}'

    unknown_checks = set(data['unknown_checks'])
    known_code = [r for r in reviews if r['red'] is not None and r['sha'] not in unknown_checks]
    code = [[name for name in r['red'] if name not in FORM and name not in REVIEW_REQUIRED]
            for r in known_code]
    contexts = Counter(name for names in code for name in names)
    context_counts = ', '.join(f'{name} ({n})' for name, n in sorted(contexts.items())).replace('|', r'\|')
    red_code = f"{percent(sum(bool(names) for names in code), len(code))}; contexts: {context_counts or 'none'}"
    if len(known_code) < len(reviews):
        red_code += f'; head or check history unknown {len(reviews) - len(known_code)}'

    known_repeats = [r for r in reviews if r['repeat'] is not None]
    repeats = Counter(r['number'] for r in known_repeats if r['repeat'])
    repeat = percent(sum(repeats.values()), len(known_repeats))
    if len(known_repeats) < len(reviews):
        repeat += f'; head or earlier reviews unknown {len(reviews) - len(known_repeats)}'
    if data['unread_reviews']:
        unread = f"; unread review records {data['unread_reviews']}"
        red_code += unread
        repeat += unread

    link = f"https://github.com/{data['repo']}/pull/"
    many = [f"{link}{m['number']} ({'at least ' if m['unread_reviews'] else ''}{m['rejections']})"
            for m in sorted(merged, key=lambda m: m['number']) if m['rejections'] >= 3]
    repeated = [f'{link}{pr} ({n})' for pr, n in sorted(repeats.items())]
    return ([f'| {first}. Change requests per merged PR | {distribution} |',
             f'| {first + 1}. Change requests on a red code check | {red_code} |',
             f'| {first + 2}. Repeat change requests on the same head | {repeat} |'],
            ['- PRs with 3 or more change requests: ' + (', '.join(many) or 'none'),
             '- PRs with repeat change requests: ' + (', '.join(repeated) or 'none')])


def report(data, counts, calls, cached):
    """counts: (profile count, rows per issue) pairs, numbered from 4."""
    repo = data['repo']
    owner = [d for d in data['defects'] if d['owner']]
    regressions = [d for d in owner if d['regression']]
    unanalysed = [d for d in owner if d['regression'] is None]
    other_analysed = len(owner) - len(regressions) - len(unanalysed)
    missing_source = [d for d in data['defects'] if d['owner'] is None]
    owner_share = percent(len(owner), len(data['defects']) - len(missing_source))
    if missing_source:
        owner_share += f'; source not recorded {len(missing_source)}'
    reviews = []
    for r in data['reviews']:
        runs = [data[source].get(r['sha']) for source in ('checks', 'statuses')]
        reviews.append(dict(r, red=None if None in runs else red_contexts(runs, r['submitted'])))
    known = [r for r in reviews if r['red'] is not None]
    red = [dict(r, red=[name for name in r['red'] if name in FORM]) for r in known]
    red = [r for r in red if r['red']]
    issues = sorted({m['issue'] for m in data['merged'] if m['issue']}, key=int)
    lines = [f'## Pipeline trust: {repo}', '',
             f"Window: {data['since']} — {data['until']}; gh calls: {calls}"
             f"{' (cached data)' if cached else ''}.", '',
             '| number | value |', '|---|---|',
             f'| 1. owner defects; regressions among them | {len(owner)}; `class:regression` '
             f'{len(regressions)}, analysed without regression {other_analysed}, not analysed {len(unanalysed)} |',
             f'| 2. defects found by the owner | {owner_share} |',
             f'| 3. change requests on a red form (proxy) | {percent(len(red), len(known))}'
             f"{f'; head unknown {len(reviews) - len(known)}' if len(known) < len(reviews) else ''} |"]
    numbers = [str(number) for number in range(4, 4 + len(counts))]
    for number, (count, rows) in zip(numbers, counts):
        per_issue = [rows.get(i, 0) for i in issues]
        if per_issue:
            lines.append(f"| {number}. {count['label']} | median {statistics.median(per_issue):g}, "
                         f"mean {statistics.mean(per_issue):.1f}, total {sum(per_issue)}; above {count['limit']}: "
                         f"{percent(sum(n > count['limit'] for n in per_issue), len(per_issue))} |")
        else:
            lines.append(f"| {number}. {count['label']} | no merged PR with an issue |")
    rows, links = review_rounds(data, reviews, 4 + len(counts))
    lines.extend(rows)
    if counts:
        unmatched = sum(1 for m in data['merged'] if not m['issue'])
        lines += ['', f"Merged PRs without an issue (not in {', '.join(numbers)}): {unmatched}."]
    for note in data['incomplete']:
        lines.append(f'Incomplete: {note}.')
    if data['unread_prs'] != 0:
        unread_prs = 'unknown' if data['unread_prs'] is None else data['unread_prs']
        lines.append(f'Incomplete: unread PR candidates {unread_prs} across the review-round numbers.')
    link = f'https://github.com/{repo}/issues/'
    lines += ['', '### Links', '',
              '- regressions: ' + (', '.join(link + str(d['number']) for d in regressions) or 'none'),
              '- owner defects not analysed: '
              + (', '.join(link + str(d['number']) for d in unanalysed) or 'none'),
              '- defects with source not recorded: '
              + (', '.join(link + str(d['number']) for d in missing_source) or 'none'),
              '- red form: ' + (', '.join(f"{r['url']} ({'+'.join(r['red'])})" for r in red) or 'none')]
    for count, rows in counts:
        lines.append(f"- above {count['limit']} {count['unit']}: "
                     + (', '.join(f'{link}{i} ({rows[i]})' for i in issues if rows.get(i, 0) > count['limit'])
                        or 'none'))
    return '\n'.join(lines + links)


def main():
    parser = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    parser.add_argument('--repo', help="owner/name; default: the install's receipt repo")
    parser.add_argument('--install', required=True, type=Path)
    parser.add_argument('--days', type=int, default=7)
    parser.add_argument('--since', help='inclusive UTC ISO time; default: until minus days')
    parser.add_argument('--until', help='exclusive UTC ISO time; default: today 00:00 UTC')
    parser.add_argument('--reviewer', action='append',
                        help="trusted reviewer login; default: the install's trusted_authors")
    parser.add_argument('--state', type=Path, default=Path(__file__).resolve().parent / '.state/trust-report')
    args = parser.parse_args()
    today = datetime.now(timezone.utc).replace(hour=0, minute=0, second=0, microsecond=0)
    until = parse(args.until) if args.until else today
    since = parse(args.since) if args.since else until - timedelta(days=args.days)
    since, until = iso(since), iso(until)
    install = args.install.expanduser()
    inputs = receipt(install)
    repo = args.repo or inputs.get('repo') or parser.error('--repo is required without an install receipt')
    reviewers = tuple(args.reviewer or inputs.get('trusted_authors') or
                      parser.error('--reviewer is required without trusted_authors in the install receipt'))
    # A blank login would count no reviewer at all and still report.
    if any(not isinstance(login, str) or not login.strip() for login in reviewers):
        parser.error('reviewer logins must be nonempty: check --reviewer and trusted_authors')
    cache = args.state / (until[:10] + '.json')
    key = f"{repo} {since} {until} {','.join(sorted(reviewers))}"
    stored = json.loads(cache.read_text(encoding='utf-8')) if cache.exists() else {}
    gh = Gh(GH_LIMIT)
    cached = stored.get(key, {}).get('version') == CACHE_VERSION
    if not cached:
        stored[key] = fetch(gh, repo, since, until, reviewers)
        args.state.mkdir(parents=True, exist_ok=True)
        tmp = cache.with_suffix('.new')
        tmp.write_text(json.dumps(stored, indent=1), encoding='utf-8')
        tmp.replace(cache)
    counts = [(count, events(install, inputs.get('name'), count['events'])) for count in COUNTS]
    print(report(stored[key], counts, gh.calls, cached))


if __name__ == '__main__':
    main()
