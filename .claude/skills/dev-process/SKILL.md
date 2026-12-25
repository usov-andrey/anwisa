---
name: dev-process
description: AI agent workflow for this harness — task contract, CI gates, review scope, session logs.
---

# Dev Process

## 1. Core Principles

1. CI `verify` red = hard blocker; missing tool = failure, not skip. Workers run no local verify
   ([worker.md](../../../docs/roles/worker.md)).
2. This repository carries no product or domain context — a target project's context lives
   in that project's repository and is read there.
3. A rule states itself in full where it applies; provenance goes to the commit and PR body.
4. Cause claims: symptom+cause or hypothesis.
5. New gates: ready framework only (`docs/process/gate-canon.md`).
6. Script mechanical sequences once: state reads, polling, evidence and waits.
   The caller interprets the result ("covered or not", "matches or not").
7. Handoff 150k: context-growth-audit-1256.md (Historical reference: tag `anwisa-2.x-final`.)

## 2. Roles

- **Planner (PM):** issues, queue order, owner decisions. NOT: code, PR review,
  `needs-owner` labels (nobody sets it).
- **Implementer:** owns the issue — code/tests/docs, opens the PR. NOT: approve own PR
  under any identity, including a subagent it spawns and names.
- **Reviewer:** Sortie's independent review session, dispatched by Sortie for the PR.
  Branch protection requires the reviewer App's `anwisa/review-required` check on the exact
  head; `review-policy.json` names the paths that need no review session. Verdicts go only through `scripts/gh-reviewer.ps1
  -Action approve|request-changes|comment` — never `gh pr review`/`gh api .../reviews`
  directly, even holding the token: an unstamped verdict is flagged
  `UNATTRIBUTED-BYPASS`.

Claims: Sortie (queue labels and its own state). Set `$env:ANWISA_AGENT` first; no fallback.

## 3. Task Contract & Work Cycle

Contract: issue template (`.github/ISSUE_TEMPLATE/task.yml`) — Goal, Precondition,
AC-1..N, Do Not Change, Verify, Out of Scope, Context.

1. Read the contract and precondition.
2. Branch (never `main`); implement; `scripts/test-changed.ps1` green (worker.md).
3. PR into `main`, ref the issue.
4. An independent APPROVED review at the current head (Sortie's review session) is
   required before merge (§2).
5. Sortie workers publish directly: `gh pr create`, then `git push` and
   `gh pr edit --body-file` (worker.md §4a); never approve or merge. Sortie `auto_merge`
   merges once review and CI are green. No UI merge, `gh pr merge` or self-armed
   auto-merge.

Interactive documents: commit on a clean document branch; keep the issue contract and the PR
body in files outside the checkout. Run `pwsh -File scripts/interactive-submit.ps1
-Title '<issue title>' -PRTitle '<PR title>' -IssueBodyFile <issue.md> -PRBodyFile <pr.md>`.
It supplies Closes/tests-head and queues the ready PR for ordinary Sortie adoption → independent
review → green-head merge, without an owner step. Retry after interruption.
Text documents only; code changes use an ordinary task with its implementation/live-check contract.
While anwisa accepts no automatically filed issues (ADR-014), the command refuses before its test
run and any GitHub write: an interactive document goes up as an ordinary PR instead.

One PR, one reason (advisory). Above 500 changed lines (excluding `worklogs/**`),
add `PR size: <reason>`; run `scripts/pr-size-check.ps1` before opening.

## 4. Git & CI Gate

`git push` has no local hook; unset stale `core.hooksPath` once. CI `verify`
(`verify.yml`) is the sole required gate; workers/reviewers run no local verify.

**Forbidden without owner sign-off:** editing `verify.ps1`/a gate script to hide red,
`push --force` into `main`, disabling or skipping a required CI check.

Before pushing over an active/queued run, `gh run cancel <run-id>` and end the turn.
Sortie resumes from issue state (`scripts/anwisa/mac/README.md`); factory-loop is older.

## 5. Session Logs

`reviews/`, `proposals/` — never mandatory reading (`context-size.ps1` enforces); format in
`session-logs.md` there. No worklogs — the shift digest is the durable journal.

## 6. Definition of Done

`test-changed.ps1` green, CI `verify` green; clean tree, branch, PR (§3). Report: files, AC
status, checks, risks. Impossibility claims need tool output, not reasoning — a tool
showing otherwise is a BLOCKING review finding; send to the judge when the limit is real.
