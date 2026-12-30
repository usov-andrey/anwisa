#!/usr/bin/env python3
"""The sessions: health line. Uses live Sortie session ids, not agent role guesses."""
import json
from pathlib import Path
import re
import sqlite3
import subprocess
import sys
from datetime import datetime, timezone

# Isolated Python (-I) omits the script directory; add only our installed module.
sys.path.insert(0, str(Path(__file__).resolve().parent))
from transcripts import ANTIGRAVITY, for_run, timestamp

# Generic long-running commands, and the profile's (render.py hook point session_commands).
# Each pattern compiles alone: valid patterns stay valid side by side.
COMMANDS = [re.compile(name) for name in ['pwsh', 'lune', 'python3', *json.loads(r'@SESSION_COMMANDS_JSON@')]]


def main(install):
    install = Path(install).absolute()
    pattern = str(install / 'bin/sortie') + ' --log-format json .*' + str(install / 'WORKFLOW.md')
    found = subprocess.run(['pgrep', '-f', pattern], capture_output=True, text=True, timeout=30)
    roots = {int(pid) for pid in found.stdout.split() if pid.isdigit()}
    try:
        with sqlite3.connect((install / 'sortie.db').as_uri() + '?mode=ro', uri=True) as con:
            con.row_factory = sqlite3.Row
            live = [dict(r) for r in con.execute('select issue_id, session_id, agent_pid from session_metadata')]
    except sqlite3.OperationalError:
        live = []
    # Only process ids/ancestry are read, never commands (which may contain credentials).
    ps = subprocess.run(['ps', '-axo', 'pid=,ppid=,comm='], capture_output=True, text=True, check=True)
    processes = {}
    for line in ps.stdout.splitlines():
        parts = line.split(None, 2)
        if len(parts) == 3 and parts[0].isdigit() and parts[1].isdigit():
            processes[int(parts[0])] = (int(parts[1]), Path(parts[2]).name)
    now = datetime.now(timezone.utc)
    items = []
    for meta in live:
        issue = str(meta['issue_id'])
        pid = str(meta['agent_pid'] or '')
        if not issue.isdigit() or not pid.isdigit() or int(pid) not in processes:
            continue
        ancestor = int(pid)
        seen = set()
        # A stale row whose pid was reused outside this install is not below Sortie.
        while ancestor in processes and ancestor not in roots and ancestor not in seen:
            seen.add(ancestor)
            ancestor = processes[ancestor][0]
        if ancestor not in roots:
            continue
        workspace = install / 'repo/.claude/worktrees' / issue
        records = []
        for agent in ('codex', 'claude-code', ANTIGRAVITY):
            records += for_run(dict(workspace=str(workspace), session_id=meta['session_id'], agent_adapter=agent))
        if not records:
            items.append(f' #{issue} age=unknown log - agent=unknown tools=unknown transcript=unknown')
        for rec in records:
            start = timestamp(rec['start'])
            if not start:
                continue
            children = {int(pid)}
            while True:
                added = {p for p, (parent, _) in processes.items() if parent in children} - children
                if not added:
                    break
                children.update(added)
            running = any(command.fullmatch(processes[p][1]) for p in children - {int(pid)} for command in COMMANDS)
            logs = list(workspace.rglob('*.log')) if workspace.is_dir() else []
            logs += list(Path('/tmp').glob('*' + issue + '*.log'))
            latest = 0
            for log in logs:
                try:
                    mtime = log.stat().st_mtime
                    if mtime >= start.timestamp():
                        latest = max(latest, mtime)
                except OSError:
                    pass
            age = max(0, int((now - start).total_seconds() / 60))
            quiet = max(0, int((now.timestamp() - latest) / 60)) if latest else None
            mark = '!' if age > 120 or (running and quiet is not None and quiet > 15) else ''
            log = str(quiet) + 'm' if quiet is not None else '-'
            items.append(f" #{issue} {age}m{' cmd' if running else ''} log {log}{mark} agent={rec['agent']} tools={rec['tools']}")
    print('sessions:' + (''.join(items) or ' none'))


if __name__ == '__main__':
    main(sys.argv[1] if len(sys.argv) > 1 else Path(__file__).resolve().parent)
