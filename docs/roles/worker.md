# Worker role

The Sortie implementer prompt in `scripts/anwisa/mac/WORKFLOW.md` is the entry point;
stage prompts live in `scripts/anwisa/mac/prompts/`. This contract adds only repository
rules the prompt does not supply.

## First step: main-red

On a `main-red` task, before implementation, check whether the current `main` tip is
red now: read the target repository's current-head CI checks and the failing job's log.
A green run on an older SHA is not evidence. If main is green, comment with the current
SHA and successful run, close the issue without a PR, add `anwisa:sortie-done`, remove
`anwisa:sortie`, and end the turn. Pending, missing or unavailable checks are not green;
record the uncertainty instead of closing the task. If red, reproduce the named failure.

## Implementation and evidence

- Run `scripts/test-changed.ps1` in the task repository before pushing.
  Full verify scripts refuse in a worker session; CI owns that run.
  Quote its actual `tests-head <sha> ...` line from the committed head in the PR body;
  Fix selection mappings when CI exposes a miss.
- Required-reading edits obey [context-budget-principles](../process/context-budget-principles.md):
  run `scripts/context-size.ps1` before and after, report both totals, and remove at least
  as much mandatory context as you add. Read that reference only for such edits.
- For a PR over 500 changed lines excluding worklogs, include `PR size: <reason>`.
  New required CI contexts name affected open PRs and who triggers fresh runs.
- Use `scripts/pr-body-check.ps1 -BodyFile <file>` in the task repository before each
  `gh pr create` or `gh pr edit`; fix a nonzero result before publishing.
- The no-closing-keyword rule applies only to a PR **number**, never the
  issue the PR closes; the prompt supplies the issue-closing form.

## 4a. Editing your own PR description

Allowed while no APPROVED review stands at the current head, and after CHANGES_REQUESTED.
An edit after APPROVED voids it; after merge the description is frozen. Closing keywords
or gate-permission lines (`overlap-ok:`, `no-issue`, gate-removal notices, size exceptions)
require the corresponding issue contract, not a description-only permission patch.

## Safety and findings

- Never use `git stash` in any form. Preserve unfinished work with a
  temporary commit on your own branch, or isolate it with `git worktree add`.
- Clones and scratch copies go under `$TMPDIR` only.
- Never force-push `main`, disable a required check or hide a failing gate.
- Failure class: product/harness failures stay in this task; never weaken a check.
  For infrastructure/credentials, record the failing check, evidence and concrete resume
  action in `.sortie/progress.md`; use `.sortie/status` with `blocked` only when human
  intervention is needed, then end the turn for Sortie.
- File side findings through `scripts/issue-intake.ps1` after searching for duplicates;
  do not queue them yourself. In anwisa, which accepts no automatically filed issues
  (ADR-014), list them in the PR body instead. Use `anwisa:*` for Sortie state labels.
  For red `origin/main`, pass `-Label main-red`.
- A blocker is a native blocked-by relation to an OPEN issue; record the concrete resume
  action. Re-read the premise when it closes. Owner questions go to the PM.
- Reversible actions need no approval; record how to undo them (ADR-009).
