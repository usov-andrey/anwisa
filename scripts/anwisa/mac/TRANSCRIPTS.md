# Transcript facts

All installs render `transcripts.py` and `session-status.py`. `check-extra.sh`'s
`sessions:` line uses the live minted id from read-only `session_metadata`, checks
that its PID exists and reads the matching Codex, Claude Code or Antigravity transcript. It
retains age, descendant command activity and log quiet time, adding agent/tool
counts. Logs older than the session do not count. Finished/stale PIDs are omitted.
The command processes beyond `pwsh`, `lune` and `python3` come from the profiles'
`session_commands` hook point.
Which tool calls a run counts, and their canonical commands, come from the profiles'
`transcript_calls` hook point (README, section Profiles); without one a run has tool
counts only.

`runs-report.py` retains Sortie's measured token totals and outcomes. It adds agent
and transcript session/tool/finished counts. Unknown/missing transcripts stay
`unknown`; transcript usage is never substituted for unavailable Sortie telemetry.

Completed runs use their actual `run_history.agent_adapter`, workspace and time
interval for every role. Rows written before Sortie 1.33 have no session id in that
table (NULL once 1.33 has migrated it): timestamped events from a matching workspace
must fall within the run.
A resumed session may contribute separate, bounded records to several runs. Tool
counts, counted calls and reported start/end include only events within each run's
interval; commands without timestamps are omitted. A completed run is marked
finished from its completion boundary. No matching events means unknown activity.
A row with `session_id` is matched by that exact id, which narrows the search but still
respects any supplied run boundaries. Active metadata uses
the exact id today. No role-to-agent assumption or current WORKFLOW default is used.
Codex files remain under `~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl`.
Claude files are `~/.claude/projects/<workspace encoded with non-alphanumerics
replaced by hyphens>/<minted session id>.jsonl`. Antigravity files are
`~/.gemini/antigravity-cli/brain/<session id>/.system_generated/logs/transcript.jsonl`; they name no
workspace, so a run without a session id has no Antigravity transcript. Subagent directories are excluded.

The output boundary is an allowlist: times, validated ids, known agents/roles,
counts and the profile's canonical command names only. No prompt, assistant prose,
reasoning, tool result or arbitrary command argument is persisted or printed.
A command is evidence of intent, not evidence that a launch or test succeeded.
Malformed/truncated JSONL lines are skipped; missing files are unknown. Tool call
ids are deduplicated, so repeated Claude assistant snapshots do not inflate counts.
