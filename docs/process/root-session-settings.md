# Root session settings

Model dispatcher session references below are historical. Sortie on the owner's Mac
selects tasks and launches sessions, one process per repository (`scripts/anwisa/mac/README.md`).
The older factory launcher was deleted, together with its claim/coordination, lease and
identity code (see tag `anwisa-2.x-final`).

Not required reading (same rule as `docs/local-ci.md` — skill dev-process, Documentation
Discipline): read this when you touch `.claude/settings.json` coverage, a hook script under
`scripts/hooks/`, or the `permissions.allow` block, and when deploying or auditing the root
file this document specifies.

## Problem this file exists to close

`docs/process/gate-canon.md`'s "Rule 1 item 5, extended" and "Rule 1 item 5, mirrored"
sections used to claim this repository's `.claude/settings.json` covers every session and every
subagent. It covers only sessions whose primary working directory is this repository. Claude Code
reads `.claude/settings.json` from the session's primary working directory, and subagents inherit
their parent session's permissions and **do not** load `.claude/settings.json` from their own
working directory (Claude Code sub-agents docs). A session started from a workspace root `<SD>`
above this repository therefore does not load this repo's `.claude/settings.json` — neither the
`hooks` block (`deny-main-checkout-writes.ps1`, `stop-guard.ps1`, `deny-ci-wait.ps1`) nor the
`permissions.allow` block — for itself or any of its subagents.

## Designed fix: a root-level `<SD>/.claude/settings.json`

A settings file placed at the workspace root, not inside any project repository, is read as
the primary working directory's settings by every session and every subagent started from
`<SD>`. Its content mirrors this repo's own
`.claude/settings.json`, with two required changes:

1. **Hook script paths must resolve from the root, not from this repo.** `${CLAUDE_PROJECT_DIR}`
   expands to the session's own project root — `<SD>` for a root-started session — so a hook
   command must spell out the path down into this repository explicitly:

   ```json
   "command": "pwsh -NoProfile -File \"${CLAUDE_PROJECT_DIR}/personal/projects/anwisa/scripts/hooks/stop-guard.ps1\""
   ```

   for every hook command this repo's own `.claude/settings.json` already wires (`deny-ci-wait.ps1`,
   `deny-main-checkout-writes.ps1`, `stop-guard.ps1` for both `Stop` and `SubagentStop`). Each
   machine uses its own workspace root path (`~/SD` on macOS, for example — not assumed identical
   across platforms; confirm on the machine before deploying).

2. **The `permissions.allow` block is the same ADR-009 D1 list** already in this repo's
   `.claude/settings.json` (`gh run cancel/rerun/watch`, `gh workflow run`, `gh pr
   update-branch/create/edit/comment/merge`, `gh issue create/edit/comment`, `gh label`, `git
   commit/push/fetch/checkout/restore/worktree`, `ssh`, `scp`, for both `Bash(...)` and
   `PowerShell(...)` forms) — copied verbatim, not re-derived, so the two files cannot drift on
   which classes are allowed. The `deny` block (`.env*`/agent-secrets reads) copies the same
   way.

### Verified: hook scripts work with a root cwd

Both hook scripts already resolve "this repository" from their own script location, not from
the session's current working directory, so a root cwd does not change their behavior:

- `scripts/hooks/deny-main-checkout-writes.ps1`'s own header states the main-checkout root is
  "discovered at run time via `git rev-parse ...`" run from the hook's own location — its
  exact design point (the incident this hook exists to close was itself a
  cwd-vs-`$PSScriptRoot` divergence bug, so this hook was written to not repeat that mistake).
- `scripts/hooks/stop-guard.ps1` reads `cwd`/branch state from the Stop-hook JSON payload
  Claude Code itself sends (the session's real working directory at the time), which is exactly
  what should happen regardless of whether that cwd is `<SD>` or a path inside this repo — the
  hook's own checks (background tasks, branch-ahead-of-upstream, waiting-on-monitor text) are
  session-state checks, not repo-identity checks, so a root cwd introduces no new failure mode
  for it.

Neither hook was changed by this issue's own work — this is a design-time verification against
the already-shipped scripts, not a code change.

## What is in scope for this repository, and what is not

Packaging and deploying this file spans repository and
machine boundaries this repository does not own. This document is the anwisa-side design and
verification; it deliberately stops short of the following, left as explicitly open follow-up:

- **Landing this file live at `<SD>/.claude/settings.json` on a machine.** Not done by
  this change. A dispatcher or the owner applies the content above once its `personal-projects/`
  path is confirmed correct on the machine in question.
- **Versioning this file in `personal-skills-core`** with a one-step
  bootstrap install, so a `git pull` on each machine keeps it current. This repository has no
  standing to author a change in a sibling private repository from inside a worker session
  scoped to this repository (`docs/roles/worker.md`'s own file-ownership and cross-repo
  boundaries) — this is named here as the next concrete step for whoever picks up that repo,
  not silently done and not silently skipped.
- **The actual macOS root path and its own settings file.** Needs confirmation on that machine
  before the content above is deployed there verbatim.

## Liveness check

A root file existing and being well-formed is still only static proof, the same gap
the since-removed static hook wiring checker had left open for this repo's own `.claude/settings.json`
(see `gate-canon.md`'s AC-1 note). `hook-liveness-check.ps1` proves a (Historical reference: tag `anwisa-2.x-final`.)
hook actually fired by scanning a real session transcript for that hook's own block/deny
reason text, rather than only its filename or issue number appearing in unrelated prose — see
that script's header for the full contract and its documented allow-path limitation. Run it
against a transcript from a session that was actually started at `<SD>` once the root file is
deployed, to close AC-1 for real rather than by inspection of the settings file alone.
