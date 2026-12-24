# Gate canon: ready framework only

Model dispatcher session references below are historical. Sortie on the owner's Mac
selects tasks and launches sessions, one process per repository (`scripts/anwisa/mac/README.md`).
The older factory launcher was deleted, together with its claim/coordination, lease and
identity code (see tag `anwisa-2.x-final`).

Not required reading (same rule as `docs/local-ci.md`, `docs/process/native-auto-merge.md`,
`worklogs/`, `reviews/`, `proposals/` — skill dev-process, Documentation Discipline).

## Provenance

- **Decision:** new gates go only through a ready framework, plus a wave:3 migration queue
  for the existing ones.
- **Reason:** a series of audits (project audit → agent-orchestrator audit → alternatives
  review → ready gate systems) asked whether the harness had rebuilt what existing tools
  already do. Continuation of `proposals/2026-08-14-machinery-inventory-vs-ready-alternatives.md`.

## Root cause

The defect stream in the merge/review gates does not come from check *logic* — place-leak,
mojibake, pr-size are specific to this project and stay ours — it comes from the homegrown
**wiring** around that logic: the runner, `gh` calls, PowerShell 5.1 encodings, timing,
cross-platform quirks, homegrown test shims. Examples: `Invoke-Gh` / `2>&1`, BOM/encodings,
`verify.ps1` runtime hitting 606s (over the 600s synchronous tool-call timeout), gate ordering
inside `merge-pr.ps1` (since deleted), fake-`gh` shims on macOS. This wiring is commoditized —
ready-made tools already solve it.

## Rule 1 — new gates only in the ready framework

From the date of this decision, no new gate builds its own runner or wiring. Target stack,
in cost-of-adoption order:

1. **pwsh 7** instead of PowerShell 5.1 for gate scripts — removes the BOM/codepage/
   `NativeCommandError` defect class outright.
2. **Pester** for gate tests — built-in `Mock` instead of fake-`gh` PATH shims.
3. **Lefthook** (or pre-commit) as the hook runner — parallelism, changed-file filtering,
   one YAML, identical on Windows and macOS.
4. **Danger** for PR rules (pr-size, linked-issue, roadmap-link, worklog-existence).
5. **Claude Code hooks (PreToolUse)** for agent prohibitions currently held only as
   SKILL.md prose (force-push into `main`, routing around a gate). Was, until the merge pipeline's removal: “merging
   outside `merge-pr.ps1`” — that script is deleted and GitHub itself performs every merge
   now. (`--no-verify` dropped as this item's example: there is no local
   `.githooks/pre-push` any more for that flag to bypass.)

## Rule 2 — migration by displacement, not big-bang

The existing ~125 scripts are not rewritten at once. A wave:3 defect found in a gate's
homegrown wiring is **not patched in place** — the gate moves into the framework instead.
The wave:3 queue (tooling defects) becomes the migration queue by construction: apply
Rule 2 at the next wave:3 wiring defect rather than a point fix.

## What this does not change

- product- and platform-specific check logic (place-leak, mesh-size, editor-divergence,
  architecture-eval) — stay in the target project's own repository, and become thin plugins
  inside the framework as each is migrated.
- Process contract rules (issue = owner's interface) — unchanged. The other two this line
  used to name are both retired and must not be read as live: second-account review (retired
  2026-08-24) and “merge only via `merge-pr.ps1`” (script deleted, GitHub's own
  native auto-merge performs the merge).
- The orchestrator question (agent-orchestrator, Orca) — separate topic, deferred to S1;
  Orca stays a candidate for the observability layer.

## Rule 1 status: checkable, not just prose

`scripts/pwsh7-requires-check.ps1` + `scripts/pwsh7-gates.json` make "new/migrated gate
scripts declare `#Requires -Version 7` as their first line" a machine-checkable statement
instead of prose living only here and in SKILL.md. A gate becomes "migrated" for that check
by being listed in the manifest; `scripts/tests/pwsh7-requires-check.tests.ps1` (picked up
automatically by `scripts/tests/run-tests.ps1`, hence `verify.ps1`) re-proves it on every run,
including against Windows PowerShell 5.1 to show the marker actually blocks execution there,
not just reads as a string. `scripts/verify.ps1` itself stays untouched as a runner - that is
Rule 1's Lefthook step, not this one.

A second gate joined the manifest under this same rule: `scripts/ps1-bom-check.ps1`
(PLATFORM.md §1's BOM/non-ASCII pitfall). Unlike `pwsh7-requires-check.ps1`, `verify.ps1` DOES
invoke it directly - via an explicitly resolved `pwsh`
executable, not whatever engine is currently running `verify.ps1`, since the whole point of
running under pwsh 7 here is reading a scanned file's true UTF-8 content correctly, independent
of the engine `verify.ps1` itself happens to be running under.

## Rule 1 item 5, extended: Stop/SubagentStop is a Claude-Code-only gate

`scripts/hooks/stop-guard.ps1`, wired in `.claude/settings.json`'s `Stop` and `SubagentStop`
events, mechanizes the prohibition "do not end the turn while waiting on a monitor or
background task": a session that ends its turn that way loses its work, and a prose warning in
the brief alone did not prevent it.
It is the same class of gate as item 5 above
(a Claude Code hook mechanizing a prohibition SKILL.md/worker.md prose alone could not hold),
scoped to a different event pair.

**This gate covers Claude Code sessions in this repository only. A hook installed in one client
does not close the class until what happens in the others is named, so they are named here, not
left to be assumed closed:**

- **Claude Code:** covered, but only for a session whose **primary working directory is this
  repository**. `stop_hook_active` gives built-in infinite-loop protection (Claude Code also
  hard-caps at 8 consecutive blocks regardless of what any hook does), and the hook is
  versioned in this repo's own `.claude/settings.json` — but that file is read from the
  session's primary working directory only, and a subagent inherits its parent session's
  permissions/settings rather than loading its own working directory's `.claude/settings.json`
  (Claude Code sub-agents docs: "Subagents explicitly do not load settings from their own
  working directory"). A session started from a directory above this repository, such as a
  workspace root `<SD>`, therefore does not load this repo's `.claude/settings.json` — hooks
  and the `permissions.allow` block below alike are **inert for that session and all its
  subagents**. Coverage is real only where a
  **root-level** `<SD>/.claude/settings.json` also exists and references this repo's hook
  scripts by an absolute or `${CLAUDE_PROJECT_DIR}`-relative path — see
  [`docs/process/root-session-settings.md`](root-session-settings.md) for that file's designed
  content and its own machine-by-machine deployment status (design and anwisa-side pieces only;
  landing it live on each machine and versioning it in `personal-skills-core` are tracked there
  as separate, still-open follow-ups, not implied done by this paragraph).
- **Liveness, not just static wiring:** The `.claude/settings.json` entry only proves a hook is referenced; no static wiring checker remains. `hook-liveness-check.ps1` scans a real session transcript for the hook block/deny reason text (not merely its filename or issue number, which a transcript can mention without the hook ever firing) — see the script header for the exact marker and allow-path limitation. (Historical reference: tag `anwisa-2.x-final`.)
- **Codex CLI:** has a comparable stop-hook concept, but — per the research done for this
  gate — no documented equivalent of `stop_hook_active`/the consecutive-block cap. Not
  wired by this change; wiring one later needs its own loop-protection design, not a copy of
  `stop-guard.ps1`'s Claude-Code-specific contract.
- **Antigravity:** no documented equivalent hook mechanism at all. A session running there is
  **not covered by anything in this file or `scripts/hooks/stop-guard.ps1`** — the class stays
  closed for that client only by prose (`docs/roles/worker.md`'s turn-ending rules) and the
  manual detectors, the same arrangement that did not hold for Claude Code before this gate
  existed.

## Rule 1 item 5, mirrored: the versioned allow-list is the mechanics of ADR-009

`.claude/settings.json`'s `permissions.allow` is the Claude-Code-side mechanics of
[ADR-009](../decisions/ADR-009-reversible-actions-without-owner-approval.md) D1/D2: a hook
mechanizes a prohibition, an allow-rule mechanizes a permission. Without the allow-list the
auto-mode classifier can stop a session on `gh run cancel`, `git commit`, `git push` or
`gh issue comment` — each a reversible action, each a halt.

- **Which classes:** exactly ADR-009 D1 — CI control (`gh run cancel/rerun/watch`, `gh
  workflow run`, `gh pr update-branch`), git short of rewriting `main` (`commit`, `push`,
  `fetch`, `checkout`, `restore`, `worktree`), tracker writes (`gh issue`/`gh pr` create, edit,
  comment, merge, `gh label`) and the agents-only VPS fleet (`ssh`, `scp`). Force-push to `main`
  is held by branch protection and `worker.md`, not by the absence of an allow-rule.
- **What is deliberately absent:** `gh api` (its `DELETE` forms reach irreversible objects),
  `gh repo delete`, and every ADR-009 D3 class. Adding a rule here needs a D1 justification in
  the PR; a rule for a D3 class needs the owner's class answer recorded first.
- **Deny wins:** the secrets deny-rules above the allow block stay authoritative regardless of
  any allow-rule; hook wiring remains documented in `.claude/settings.json`.
- **Coverage, by the same boundary as above:** Claude Code sessions whose **primary working
  directory is this repository**. For a session started from a directory above it, such as
  `<SD>`, this file's `permissions.allow` block is as inert as its `hooks` block above, for the
  identical reason (subagents inherit the parent session's settings, and the parent session's
  own project root is `<SD>`, which carries no `.claude/settings.json` unless one is deployed
  there). Codex reads its own approval policy; Antigravity has no equivalent. For those
  clients, and for root-started Claude Code sessions until
  [`docs/process/root-session-settings.md`](root-session-settings.md)'s root file is deployed,
  the class is held by ADR-009 prose only.

## Rule 3 — rationale lives once

Provenance comments copied verbatim into several places drift apart: one copy is corrected and
the others keep the old reason. "Moves, not copies" already applies to *code* duplication
(copies of `Resolve-GhExe` were collapsed into `scripts/lib/gh.ps1`); this rule names the same
principle for long *prose* rationale blocks, which drift the same way code does but are not
caught by any duplication gate that only scans function definitions.

An expanded rationale - a paragraph or more explaining WHY a mechanism exists, not just what
it does - lives exactly once: at the function's own definition (its lib file), or in an ADR /
this canon for a cross-cutting decision. Every other call site gets a short pointer instead -
"see scripts/lib/gh-encoding.ps1's own header" - not a re-paraphrase of the
same rationale. This does not ban restating a fact in one sentence where local context needs
it (e.g. "this is a moved definition, not a new copy") - it bans copying the multi-paragraph
WHY itself.

Precedent already in this codebase, now the model going forward: `Set-GhOutputEncoding`'s
rationale (why `[Console]::OutputEncoding` must be forced to UTF-8) lives once, in
`scripts/lib/gh-encoding.ps1`'s header (moved there out of the old
scripts/lib/proc.ps1, which itself replaced duplicate copies); every
caller's own comment is one line pointing at that file, not a restatement.

No new machine gate is required by this rule alone (a duplication scan was left optional and
deferred); the discipline is enforced the same way Rule 2's migration-by-displacement
is - at the next PR that touches a rationale block, not by a retroactive sweep.

## Follow-up issues (wave:3, `status:backlog` until PM promotes)

- pwsh 7 for gate scripts
- Pester for new gate tests
- Lefthook pilot on pre-push (`verify.ps1` stays, Lefthook wraps and parallelizes it)

Created from the decision's PM checklist.
