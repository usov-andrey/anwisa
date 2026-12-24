#!/bin/bash
# Optional health lines shared by installs.
d="$(cd "$(dirname "$0")" && pwd)"
@HOOK_STATUS_LINES@
# The agent runs table issue and when runs-sync.sh last changed it.
[ -s "$d/runs-issue" ] && echo "runs table: #$(cat "$d/runs-issue") changed $(cat "$d/.watchdog/runs.synced" 2>/dev/null || echo 'not synced yet')"
# Issues Sortie stopped on the per-issue token ceiling (agent.max_tokens): they leave the queue silently.
held=$(sqlite3 -readonly "$d/sortie.db" "select group_concat(issue_id, ' ') from budget_hold_notices" 2>/dev/null)
echo "budget held: ${held:-none}"
@HOOK_STATUS_LINES_LATE@
# Running agent sessions: the turn limit is a 4 h backstop, so hangs are spotted here.
# A frozen agent is caught by Sortie's stall_timeout; this line looks for a hung command instead. Per session:
# issue, age, whether a long command runs below its agent PID, and minutes since the
# newest *.log of that workspace (or /tmp/*<issue>*.log) changed.
# Only logs written after the session started count: a review or a retry inherits the implementer's old logs,
# and those say nothing about its own command ("log -" until the session writes one).
# "!" marks age over 120 min, or a running command whose logs have been quiet for over 15 min.
# The live minted session id selects the transcript for either adapter. Only facts
# are printed; process command lines and transcript text can contain credentials.
/usr/bin/python3 -I "$d/session-status.py" "$d"
# Use Sortie's own configured admission count; no second policy in the health check.
if [ -f "$d/app.json" ]; then
  python3 -B "$d/app-token.py" exec --sortie -- "$d/bin/sortie" wip "$d/WORKFLOW.md"
else
  SORTIE_GH_TOKEN="$(gh auth token 2>/dev/null)" "$d/bin/sortie" wip "$d/WORKFLOW.md"
fi
