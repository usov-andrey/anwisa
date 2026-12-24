"""Repair closed, merged Sortie handoffs without posting comments (dry run by default)."""
import argparse
from datetime import datetime, timezone
import json
from pathlib import Path
import subprocess

LABEL_MAP = Path(__file__).with_name('mac') / 'label-names.json'


def api(endpoint, method='GET', payload=None):
    args = ['gh', 'api', endpoint, '--method', method]
    data = None
    if payload is not None:
        args += ['--input', '-']
        data = json.dumps(payload)
    result = subprocess.run(args, input=data, capture_output=True, text=True, timeout=60, check=True)
    return json.loads(result.stdout) if result.stdout.strip() else None


def candidates(repo, handoffs):
    """Snapshot every page before writes change the listing's pagination."""
    owner, name = repo.split('/')
    found = {}
    query = '''query($owner:String!,$name:String!,$label:String!,$after:String) {
      repository(owner:$owner,name:$name) {
        issues(states:CLOSED,labels:[$label],first:100,after:$after) {
          nodes { number }
          pageInfo { hasNextPage endCursor }
        }
      }
    }'''
    for label in handoffs:
        after = None
        while True:
            response = api('graphql', 'POST', {'query': query, 'variables': dict(
                owner=owner, name=name, label=label, after=after)})
            if response.get('errors'):
                raise RuntimeError(response['errors'])
            page = response['data']['repository']['issues']
            for issue in page['nodes']:
                found[issue['number']] = issue
            if not page['pageInfo']['hasNextPage']:
                break
            after = page['pageInfo']['endCursor']
    return sorted(found)


def merged_closers(repo, number):
    owner, name = repo.split('/')
    query = '''query($owner:String!,$name:String!,$number:Int!,$after:String) {
      repository(owner:$owner,name:$name) {
        issue(number:$number) { closedByPullRequestsReferences(first:100,after:$after) {
          nodes { number merged repository { nameWithOwner } }
          pageInfo { hasNextPage endCursor }
        } }
      }
    }'''
    after, merged = None, []
    while True:
        response = api('graphql', 'POST', {'query': query, 'variables': dict(
            owner=owner, name=name, number=number, after=after)})
        if response.get('errors'):
            raise RuntimeError(response['errors'])
        page = response['data']['repository']['issue']['closedByPullRequestsReferences']
        merged += [f"{pr['repository']['nameWithOwner']}#{pr['number']}"
                   for pr in page['nodes'] if pr['merged']]
        if not page['pageInfo']['hasNextPage']:
            return merged
        after = page['pageInfo']['endCursor']


def repair(repo, number, handoffs, target, apply):
    base = f'repos/{repo}/issues/{number}'
    issue = api(base)
    stale = sorted({l['name'] for l in issue['labels']} & set(handoffs))
    result = dict(repo=repo, issue=number, target=target, handoff=stale)
    if issue['state'] != 'closed' or not stale:
        return dict(result, status='skipped-state-changed')
    linked = merged_closers(repo, number)
    if not linked:
        return dict(result, status='skipped-no-merged-closing-pr')
    result['merged_prs'] = linked
    if not apply:
        return dict(result, status='would-repair')
    # Add first: a failed removal leaves a recoverable pair of state labels.
    api(base + '/labels', 'POST', {'labels': [target]})
    from urllib.parse import quote
    for label in stale:
        api(base + '/labels/' + quote(label, safe=''), 'DELETE')
    after = api(base)
    labels = {l['name'] for l in after['labels']}
    if after['state'] != 'closed' or target not in labels or labels & set(handoffs):
        raise RuntimeError(f'{repo}#{number}: repair readback failed')
    return dict(result, status='repaired')


def backfill(repos, written, apply):
    pairs = {p['role']: p for p in json.loads(LABEL_MAP.read_text())['labels']}
    handoffs = [pairs['handoff'][key] for key in ('legacy', 'anwisa')]
    other = 'anwisa' if written == 'legacy' else 'legacy'
    results = []
    for repo in repos:
        catalog = set()
        page = 1
        while True:
            labels = api(f'repos/{repo}/labels?per_page=100&page={page}')
            catalog.update(l['name'] for l in labels)
            if len(labels) < 100:
                break
            page += 1
        target = next((pairs['done'][key] for key in (written, other) if pairs['done'][key] in catalog), None)
        if target is None:
            raise RuntimeError(f'{repo}: neither configured terminal label exists')
        for number in candidates(repo, handoffs):
            try:
                result = repair(repo, number, handoffs, target, apply)
            except Exception as error:
                # Do not include subprocess stdout/stderr: issue bodies and credentials
                # are not part of the evidence receipt.
                result = dict(repo=repo, issue=number, status='error', error=type(error).__name__)
            results.append(result)
            print(json.dumps(result), flush=True)
    return results


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--repo', action='append', dest='repos', required=True,
                        help='Caller-supplied owner/repository; repeat for each repository')
    parser.add_argument('--written-labels', choices=('legacy', 'anwisa'), default='legacy')
    parser.add_argument('--apply', action='store_true')
    parser.add_argument('--report', type=Path, required=True)
    args = parser.parse_args()
    results = backfill(args.repos, args.written_labels, args.apply)
    args.report.write_text(json.dumps(dict(at=datetime.now(timezone.utc).isoformat(),
                                          apply=args.apply, results=results), indent=2) + '\n')
    return int(any(r['status'] == 'error' for r in results))


if __name__ == '__main__':
    raise SystemExit(main())
