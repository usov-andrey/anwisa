"""Isolated gh process boundary for the real installed reaction hook; never contacts GitHub."""
import fcntl
import json
import os
from pathlib import Path
import signal
import sys
import time

TASK = 42
base = Path(os.environ['REACTION_FIXTURE'])
args = sys.argv[1:]
with (base / 'transaction.lock').open('w') as lock:
    fcntl.flock(lock, fcntl.LOCK_EX)
    state = json.loads((base / 'state.json').read_text())
    output = ''
    code = 0
    stop = False
    delay_search = False
    event = ' '.join(args[:3])
    # Labels the target repository does not have.
    missing = set(state.get('missing_labels', []))
    # One read request fails once: its command line contains this text.
    fail_read = state.get('fail_read')
    if fail_read and fail_read in ' '.join(args):
        state.pop('fail_read')
        print(f'HTTP 502: read failed ({fail_read})', file=sys.stderr)
        code = 1
    elif args[:2] == ['issue', 'view']:
        output = '\n'.join(['OPEN', *state['labels']])
    elif args[:2] == ['pr', 'list']:
        output = '7'
    elif args[:2] == ['pr', 'comment']:
        # A PR comment by the install's App; later comment reads return it.
        body = args[args.index('--body') + 1]
        state.setdefault('pr_comments', []).append(body)
        state.setdefault('comments', []).append({'body': body, 'created_at': '2026-10-23T02:00:00Z',
                                                 'user': {'login': 'fixture-app[bot]', 'type': 'Bot'}})
    elif args[:2] == ['issue', 'list']:
        output = json.dumps(state['decisions'] if args[args.index('--state') + 1] == 'open'
                            else state.get('closed_decisions', []))
        if state.get('slow_search') and not state['decisions']:
            # Keep both callers inside one handoff window. Without the production
            # per-PR lock the second search also sees empty before either creates.
            delay_search = True
    elif args[:2] == ['issue', 'create']:
        number = 99 + len(state['decisions'])
        labels = args[args.index('--label') + 1].split(',') if '--label' in args else []
        unknown = [label for label in labels if label in missing]
        if unknown:
            # Real gh rejects the whole creation when one label is absent from the repository.
            print(f"could not add label: '{unknown[0]}' not found", file=sys.stderr)
            code = 1
        else:
            state['decisions'].append({'number': number, 'body': args[args.index('--body') + 1],
                                       'labels': [{'name': label} for label in labels],
                                       'milestone': args[args.index('--milestone') + 1] if '--milestone' in args else None})
            output = f'https://github.invalid/owner/game/issues/{number}'
            stop = state.pop('stop_after_create', False)
    elif args[:2] == ['issue', 'edit']:
        if args[2] == '42':
            if state.pop('fail_remove', False):
                code = 1
            else:
                for i, value in enumerate(args):
                    if value == '--remove-label':
                        state['labels'] = [label for label in state['labels'] if label != args[i + 1]]
                    elif value == '--add-label':
                        state['labels'] = sorted(set(state['labels'] + args[i + 1].split(',')))
        else:
            decision = next(d for d in state['decisions'] if str(d['number']) == args[2])
            added = args[args.index('--add-label') + 1].split(',')
            unknown = [label for label in added if label in missing]
            if unknown:
                print(f"'{unknown[0]}' not found", file=sys.stderr)
                code = 1
            elif 'anwisa:sortie' in added and state.pop('fail_publish', False):
                code = 1
            else:
                labels = {label['name'] for label in decision['labels']}
                labels.update(added)
                decision['labels'] = [{'name': label} for label in sorted(labels)]
    elif args[:2] == ['api', f'repos/owner/game/issues/{TASK}']:
        output = json.dumps({'number': 42, 'milestone': {'number': 13, 'title': 'Source stage', 'state': 'open'}})
    elif args[0] == 'api':
        if '/reviews?' in args[-1]:
            output = json.dumps([state['reviews']])
        elif 'comments_on' in state:
            # Per-thread comments: the PR (7) and the task (42) can differ.
            number = args[-1].split('/issues/')[1].split('/')[0]
            output = json.dumps([state['comments_on'].get(number, [])])
        else:
            output = json.dumps([state.get('comments', [])])
    else:
        raise RuntimeError(f'Unexpected gh call: {args}')
    with (base / 'calls.jsonl').open('a') as events:
        events.write(json.dumps({'call': event, 'labels': state['labels'],
                                 'decisions': state['decisions'], 'exit': code}) + '\n')
    (base / 'state.json').write_text(json.dumps(state))
# Freeze one caller's initial snapshot while another real hook completes the
# handoff. Wait outside the API transaction so other requests can still finish.
barrier_fd = os.environ.get('FIXTURE_VIEW_BARRIER_FD')
barrier_marker = Path(os.environ.get('FIXTURE_VIEW_BARRIER_MARKER', base / 'unused'))
if args[:2] == ['issue', 'view'] and barrier_fd and not barrier_marker.exists():
    barrier_marker.touch()
    os.write(int(barrier_fd), b'1')
    if os.read(int(barrier_fd), 1) != b'1':
        raise RuntimeError('View snapshot barrier closed before release')
if delay_search:
    time.sleep(1)
if stop:
    os.kill(os.getppid(), signal.SIGTERM)
print(output)
sys.exit(code)
