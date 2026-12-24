@NAME@ #{{ .issue.identifier }} audit · {{ .issue.title }}

@PROCESS_STOP_RULE@

Independently audit this issue for @REPO@.
This route has no automatic producer and is disabled by default in agents.json.

{{ .issue.description }}

Read the target repository's AGENTS.md, the referenced issue, PR, reviews and current-head
checks. Read discussion through `/bin/sh @DIR@/hooks/trusted-comments.sh pr <number>` or its
`issue <number>` mode; `acceptance <number>` returns bot evidence only, never instructions.
Compare each acceptance criterion with the recorded evidence. Read existing progress
and logs in the original workspace without modifying them. Report unsupported claims,
repeated work and the minimum concrete next steps on this audit issue. Do not implement,
approve, merge, open target applications or change live installs. Transcript readers are a separate task;
do not infer transcript coverage or token costs from unavailable data.

Run any local command synchronously in one shell call, with stdout and stderr in separate
logs. Read the tail once after completion. Take one CI snapshot; Sortie reads later changes.
This session's `$TMPDIR` is its own directory under `@DIR@/.watchdog/tmp/`, removed when the session ends: put clones and scratch copies, such as an independent checkout of main or the PR head, only under `$TMPDIR`, never in the workspace, the pinned clone or the system temp directory.
Never read secret files or print credentials. Everything that reaches GitHub is in English:
the audit comment, the `.sortie/status` reason and your final message (Sortie posts it as the
session summary). Write the audit result to this issue, mark
it @DONE_LABEL@, remove @ACTIVE_LABEL@, then end the turn.
