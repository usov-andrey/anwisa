Not required reading (see `SKILL.md` §5) — consulted only when writing a review or proposal.
Format detail split out of `SKILL.md` to keep the required-reading char budget
(`scripts/context-size.ps1`) under its 16,000-char ceiling — the same
"detail lives outside the required chain" pattern described in the project's history in
[README.md](../../../README.md#history).

`worklogs/` is retired in this repo: local session history already exists on the machine, and
the shift digest is the durable work-journal. What follows covers `reviews/` and `proposals/` only.

# Session Logs — filenames & format

- One file per session, appended to as you go. An agent does not read or rewrite another
  agent's log — that discipline is what keeps `reviews/`, `proposals/` out of
  the mandatory reading chain.
- ASCII-only filenames, date first: `reviews/2026-08-07T1610-codex-task005-review.md`,
  `proposals/2026-08-05-pvp-scope.md`. Non-ASCII in the name has broken `pathspec` handling on
  this project before.
- 8,000-character ceiling per file (`proposals/` is exempt from this ceiling only).
  Past the ceiling, split into a new dated file rather than growing the old one past the
  ceiling; anwisa has no `GAME.md`/`PLATFORM.md`-style destination to compress overflow
  content into.
- First line of every file is exactly one of: `Review. Not required reading.` /
  `Proposal. Not required reading.`
- `reviews/` = subsystem/architecture write-ups — a PR's review
  verdict is the `gh pr review` event (SKILL.md §2), never a file here. `proposals/` = options
  with consequences, no commitment to do them.
