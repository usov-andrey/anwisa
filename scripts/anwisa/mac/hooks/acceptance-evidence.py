#!/usr/bin/env python3
"""Project bot records as evidence; never emit comment prose or follow embedded text."""
import hashlib
import json
import re
import sys


class InvalidAcceptanceRecord(ValueError):
    """A record failure with a message containing only validated source metadata."""


def require(condition):
    if not condition:
        raise ValueError('invalid acceptance record')


def identifier(value):
    require(isinstance(value, str) and re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9_.:/-]{0,127}', value))
    return value


def snapshot(body):
    match = re.fullmatch(r'<!-- acceptance-snapshot -->\nSHA-256: `([a-f0-9]{64})`\n\n```json\n([^\n]+)\n```', body)
    require(match is not None)
    digest, raw = match.groups()
    require(hashlib.sha256(raw.encode('utf-8')).hexdigest() == digest)
    record = json.loads(raw)
    require(isinstance(record, dict) and set(record) == {'acceptance'})
    rows = record['acceptance']
    require(isinstance(rows, list) and len(rows) > 0)
    criteria = []
    for row in rows:
        require(isinstance(row, dict) and set(row) == {'id', 'text', 'level', 'check'})
        require(isinstance(row['text'], str) and bool(row['text']))
        require(row['level'] in ('pr', 'test-place', 'release'))
        # Criterion text can come from an issue author. It is deliberately not returned.
        criteria.append(dict(id=identifier(row['id']), level=row['level'], check=identifier(row['check'])))
    require(len({row['id'] for row in criteria}) == len(criteria))
    return dict(sha256=digest, criteria=criteria)


def result(body, repo):
    run_url = r'https://github\.com/' + re.escape(repo) + r'/actions/runs/[1-9][0-9]*'
    match = re.fullmatch(
        r'<!-- acceptance-result -->\n<!-- state:([^\n]+) -->\n'
        r'Build: `([a-f0-9]{40})`; round: ([1-9][0-9]*); mode: (report|enforce)\.\n\n'
        r'\| Criterion \| Result \| Run \|\n\|---\|---\|---\|\n(.+?)\n\n'
        r'(?:Round limit exceeded\. Assigned to [A-Za-z0-9-]+ for a decision; automatic requeue stopped\.\n\n)?'
        r'Publication: (' + run_url + r')', body, re.DOTALL)
    require(match is not None)
    raw, sha, round_text, mode, table, publication = match.groups()
    state = json.loads(raw)
    require(isinstance(state, dict) and set(state) == {'sha', 'round', 'status'})
    require(state['sha'] == sha and type(state['round']) is int and state['round'] == int(round_text))
    require(state['status'] in ('pass', 'fail'))
    criteria = []
    for line in table.splitlines():
        row = re.fullmatch(r'\| ([^|\r\n]+?): [^|\r\n]* \| (pass|fail|skipped)'
                           r'(?: \([^|\r\n]*\))? \| \[([^\]\r\n]+)\]\((' + run_url + r')\) \|', line)
        require(row is not None)
        criterion, status, check, url = row.groups()
        # Omit criterion prose, notes and escalation text, even on a genuine bot record.
        criteria.append(dict(id=identifier(criterion), status=status, check=identifier(check), acceptance_url=url))
    require(len(criteria) > 0 and len({row['id'] for row in criteria}) == len(criteria))
    require(state['status'] == ('fail' if any(row['status'] == 'fail' for row in criteria) else 'pass'))
    return dict(sha=sha, round=int(round_text), mode=mode, status=state['status'],
                criteria=criteria, publication_url=publication)


def project(comments, repo, issue):
    require(isinstance(comments, list))
    snapshots, results = [], []
    for comment in comments:
        require(isinstance(comment, dict))
        user = comment.get('user') or {}
        body = comment.get('body') or ''
        require(isinstance(user, dict) and isinstance(body, str))
        kind = next((name for name in ('snapshot', 'result')
                     if isinstance(body, str) and body.startswith('<!-- acceptance-' + name + ' -->')), None)
        if user.get('login') != 'github-actions[bot]' or user.get('type') != 'Bot' or not kind:
            # Evidence eligibility does not decide discussion trust. Never print a body.
            print('trusted-comments: skipped non-evidence comment by {}: {}'.format(
                user.get('login', 'unknown'), comment.get('html_url', '')), file=sys.stderr)
            continue
        comment_id = comment.get('id')
        require(type(comment_id) is int and comment_id > 0)
        url = f'https://github.com/{repo}/issues/{issue}#issuecomment-{comment_id}'
        require(comment.get('html_url') == url)
        try:
            record = snapshot(body) if kind == 'snapshot' else result(body, repo)
        except (ValueError, TypeError, KeyError, OverflowError):
            # Do not echo JSON exceptions: they can contain untrusted comment text.
            raise InvalidAcceptanceRecord(f'invalid acceptance {kind} at {url}') from None
        record.update(comment_id=comment_id, url=url, author='github-actions[bot]')
        (snapshots if kind == 'snapshot' else results).append(record)
    # Return every record, including duplicates, so a caller can check uniqueness explicitly.
    return dict(schema_version=1, evidence_only=True, repo=repo, issue=int(issue),
                snapshot_comment_count=len(snapshots), result_comment_count=len(results),
                snapshots=snapshots, results=results)


if __name__ == '__main__':
    try:
        evidence = project(json.load(sys.stdin), sys.argv[1], sys.argv[2])
    except InvalidAcceptanceRecord as error:
        print(f'trusted-comments: {error}; no evidence emitted', file=sys.stderr)
        sys.exit(1)
    except (ValueError, TypeError, KeyError, OverflowError):
        print('trusted-comments: acceptance evidence invalid; no evidence emitted', file=sys.stderr)
        sys.exit(1)
    print(json.dumps(evidence, indent=2))
