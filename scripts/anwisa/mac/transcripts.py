"""Read local agent transcripts as allowlisted facts, never arbitrary transcript text.

run_history owns adapter, workspace, role and run boundaries. Older databases have no
session id there: match timestamped events in the workspace to the run's interval.
session_metadata supplies the exact minted id for a running session. No credentials,
tool results, prompts, reasoning or assistant prose leave this module.
"""
import json
from pathlib import Path
import re
import sqlite3
from datetime import datetime, timezone

SESSION_ID = r'[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}'
# The tool calls a profile counts (render.py hook point transcript_calls); none without a profile.
CALLS = json.loads(r'@TRANSCRIPT_CALLS_JSON@')
# Sortie's adapter kind for Antigravity (render.py, AGENT_KINDS).
ANTIGRAVITY = 'agent-client-protocol'
KINDS = list(dict.fromkeys(call['kind'] for call in CALLS['commands'] + CALLS['tool_calls']))
CODE_TOOLS = re.compile(r'(?:^|[._])(?:' + '|'.join(map(re.escape, ('Bash', 'exec', 'exec_command', 'run_command', *CALLS['tools'])))
                        + r')$')


def timestamp(value):
    try:
        # macOS's system Python 3.9 accepts 3/6 fraction digits, while Sortie's
        # RFC3339Nano database timestamps can have any precision up to nine.
        value = re.sub(r'\.(\d+)', lambda m: '.' + m[1][:6].ljust(6, '0'), value)
        return datetime.fromisoformat(value.replace('Z', '+00:00')).astimezone(timezone.utc)
    except (ValueError, AttributeError, TypeError):
        return None


def rows(path):
    try:
        with open(path, encoding='utf-8', errors='replace') as stream:
            for line in stream:
                try:
                    value = json.loads(line)
                    if isinstance(value, dict):
                        yield value
                except ValueError:
                    continue  # Includes an unfinished final line of a live transcript.
    except OSError:
        return


def adapter(value):
    return value if value in ('codex', 'claude-code', ANTIGRAVITY) else 'unknown'


def counted_calls(name, arguments):
    """Count only tool inputs. Return the profile's kinds and canonical commands, no user-supplied values."""
    if isinstance(arguments, str):
        try:
            arguments = json.loads(arguments)
        except ValueError:
            pass
    found = []
    # Command patterns read only the code of a code-carrying tool; a direct tool call matches on its own.
    code = arguments if isinstance(arguments, str) else (
        arguments.get('cmd') or arguments.get('command') or arguments.get('code') or ''
    ) if isinstance(arguments, dict) else ''
    if CODE_TOOLS.search(name) and isinstance(code, str):
        for call in CALLS['commands']:
            found.extend((call['kind'], call['command']) for _ in re.finditer(call['pattern'], code))
    for call in CALLS['tool_calls']:
        if re.search(r'(?:^|[._])' + re.escape(call['tool']) + '$', name) and isinstance(arguments, dict) and all(
                type(arguments.get(key)) is type(value) and arguments[key] == value
                for key, value in call['arguments'].items()):
            found.append((call['kind'], call['command']))
    return found


def summarize(events):
    """Project timestamped, allowlisted facts into one run's public record."""
    rec = dict(start='', end='', finished=False, tools=0, calls=[], **dict.fromkeys(KINDS, 0))
    for event in sorted(events, key=lambda e: timestamp(e['ts'])):
        rec['start'] = rec['start'] or event['ts']
        rec['end'] = event['ts']
        rec['tools'] += event['tools']
        if event['finished'] is not None:
            rec['finished'] = event['finished']
        for call in event['calls']:
            rec[call['kind']] += 1
            rec['calls'].append(dict(ts=event['ts'], **call))
    return rec


def antigravity_call(call):
    """One Antigravity tool call as (name, arguments), in the shape the other agents write.

    Its string arguments are JSON-encoded a second time, a command is `CommandLine`, and an MCP call
    names its tool in the arguments of `call_mcp_tool`.
    """
    arguments = {}
    for key, value in (call.get('args') or {}).items() if isinstance(call.get('args') or {}, dict) else ():
        if isinstance(value, str):
            try:
                value = json.loads(value)
            except ValueError:
                pass
        arguments['command' if key == 'CommandLine' else key] = value
    name = call.get('name', '')
    if name == 'call_mcp_tool':
        return f"{arguments.get('ServerName', '')}.{arguments.get('ToolName', '')}", arguments.get('Arguments')
    return name, arguments


def read_transcript(path, agent):
    rec = dict(session='', workspace='', _events=[])
    if agent == ANTIGRAVITY:
        # Its rows name no session or workspace; the directory is the session id.
        rec['session'] = Path(path).parents[2].name
    seen = set()
    for row in rows(path):
        ts = timestamp(row.get('created_at' if agent == ANTIGRAVITY else 'timestamp'))
        event = dict(ts=ts.isoformat().replace('+00:00', 'Z') if ts else '',
                     tools=0, finished=None, calls=[])
        if ts:
            rec['_events'].append(event)
        payload = row.get('payload') or {}
        if not isinstance(payload, dict):
            continue
        if agent == 'codex':
            if row.get('type') == 'session_meta':
                rec['session'], rec['workspace'] = payload.get('id', ''), payload.get('cwd', '')
            if row.get('type') == 'event_msg' and payload.get('type') == 'task_complete':
                event['finished'] = True
            if row.get('type') != 'response_item' or payload.get('type') not in ('function_call', 'custom_tool_call'):
                continue
            blocks = [(payload.get('call_id'), payload.get('name', ''), payload.get('arguments', payload.get('input', '')))]
        elif agent == ANTIGRAVITY:
            if row.get('source') != 'MODEL' or row.get('type') != 'PLANNER_RESPONSE':
                continue
            content = row.get('tool_calls') or []
            blocks = [(None, *antigravity_call(b)) for b in content if isinstance(b, dict)] if isinstance(content, list) else []
            event['finished'] = not blocks
        else:
            rec['session'] = row.get('sessionId') or rec['session']
            rec['workspace'] = row.get('cwd') or rec['workspace']
            message = row.get('message') or {}
            if not isinstance(message, dict) or row.get('type') != 'assistant':
                continue
            if message.get('stop_reason') == 'end_turn':
                event['finished'] = True
            content = message.get('content') or []
            blocks = [(b.get('id'), b.get('name', ''), b.get('input', {}))
                      for b in content if isinstance(b, dict) and b.get('type') == 'tool_use'] if isinstance(content, list) else []
        for call_id, name, args in blocks:
            if not ts:
                continue  # Never borrow another row's timestamp for unattributable facts.
            if call_id and call_id in seen:
                continue
            if call_id:
                seen.add(call_id)
            event['tools'] += 1
            event['finished'] = False
            for kind, command in counted_calls(str(name), args):
                event['calls'].append(dict(kind=kind, cmd=command))
    # Metadata is used for matching only. Only valid identifiers ever reach output.
    if not re.fullmatch(SESSION_ID, str(rec['session'])):
        return None
    return dict(rec, **summarize(rec['_events']))


def candidates(workspace, agent, home=None, session=''):
    if session and not re.fullmatch(SESSION_ID, session):
        return []
    home = Path(home) if home else Path.home()
    if agent == 'claude-code':
        encoded = re.sub(r'[^A-Za-z0-9]', '-', str(workspace))
        root = home / '.claude/projects' / encoded
        return sorted(root.glob(session + '.jsonl' if session else '*.jsonl'))
    if agent == ANTIGRAVITY:
        # Without an id nothing ties a transcript to a workspace.
        path = home / '.gemini/antigravity-cli/brain' / session / '.system_generated/logs/transcript.jsonl'
        return [path] if session and path.is_file() else []
    root = home / '.codex/sessions'
    return sorted(root.glob('*/*/*/rollout-*' + session + '.jsonl'))


def for_run(run, home=None, cache=None):
    agent = adapter(run.get('agent_adapter'))
    if agent == 'unknown' or not run.get('workspace'):
        return []
    result = []
    cache = {} if cache is None else cache
    start, end = timestamp(run.get('started_at')), timestamp(run.get('completed_at'))
    # Sortie 1.33 adds the column to older rows as NULL.
    session = run.get('session_id') or ''
    # Historical records need both boundaries. Exact live ids can omit boundaries,
    # but any boundaries supplied by a caller still constrain their event facts.
    if ((not session and (not start or not end))
            or (run.get('started_at') and not start)
            or (run.get('completed_at') and not end)
            or (start and end and end < start)):
        return []
    key = ('paths', run['workspace'], agent, session)
    if key not in cache:
        cache[key] = candidates(run['workspace'], agent, home, session)
    for path in cache[key]:
        if (agent, path) not in cache:
            cache[agent, path] = read_transcript(path, agent)
        rec = cache[agent, path]
        if not rec or (agent != ANTIGRAVITY and rec['workspace'] != run['workspace']):
            continue
        if session and rec['session'] != session:
            continue
        events = [e for e in rec['_events']
                  if (not start or start <= timestamp(e['ts'])) and (not end or timestamp(e['ts']) <= end)]
        if not events:
            continue
        bounded = dict(session=rec['session'], **summarize(events))
        role = run.get('rule_name')
        bounded.update(agent=agent, role=role if role in ('implement', 'review', 'decide', 'audit') else 'unknown')
        if end:
            bounded['finished'] = True
        result.append(bounded)
    return result


def history(install):
    try:
        with sqlite3.connect((Path(install) / 'sortie.db').resolve().as_uri() + '?mode=ro', uri=True) as con:
            con.row_factory = sqlite3.Row
            return [dict(r) for r in con.execute('select * from run_history order by started_at')]
    except sqlite3.OperationalError:
        return []


def collect(installs, home=None):
    sessions = []
    cache = {}
    for name, root in installs:
        seen = set()
        for run in history(root):
            if not re.fullmatch(r'\d+', str(run.get('identifier', ''))):
                continue
            for rec in for_run(run, home, cache):
                key = (rec['agent'], rec['session'], run.get('started_at'), run.get('completed_at'),
                       run.get('rule_name'), run['identifier'])
                if key in seen:
                    continue
                seen.add(key)
                rec.update(install=name, issue=run['identifier'])
                sessions.append(rec)
    return sessions
