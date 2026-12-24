Closes #

<!-- Partial progress on a still-open umbrella issue: no fix/close/resolve words next to
     "#N", even with a suffix like "-partial": GitHub still matches the verb itself and closes
     the issue on merge (GitHub has self-closed a live issue twice on a literal
     "Fixes-partial #<number>"). Do NOT write "Fixes-partial #N" even as a placeholder with the
     letter N and no real number: that text itself matches the linked-issue-check.ps1 gate if
     the PR body keeps this HTML comment untouched. Write
     "part of #N" / "progress on #N" / "see #N" and set the no-issue label, ONLY for an
     issue labelled umbrella. For an ordinary task always write "Closes #N" and move
     the rest of the work to a new issue: the linked-issue gate is red on "part of" + no-issue
     under an ordinary task. -->

## What changed

<!-- One paragraph: what changed in substance, not a list of files (the diff has that). -->

## Acceptance criteria

<!-- AC-1..N from the task, each with a status. An unmet criterion is named as unmet, not
     left out: a PR with part of the criteria is fine, silence about them is not. -->

| AC | Status | Evidence |
|---|---|---|
| AC-1 | | |

## Checks

<!-- Green is made of: the self-hosted `verify`
     (GitHub Actions, .github/workflows/verify.yml) on the PR head, the only required
     gate (there is no local pre-push hook any more; a worker runs only
     scripts/test-changed.ps1 locally), and the gate verdicts
     (linked-issue, pr-overlap, rule-answer-check, gate-removal-notice) from
     .github/workflows/pr-gates.yml. The PR merges by itself (`gh pr merge --auto --squash`)
     as soon as `verify` turns green. -->

- [ ] Locally: `scripts/test-changed.ps1` (worker), its `tests-head …` line in the body; the full verify runs only in CI (see docs/roles/worker.md)
- [ ] Live checks completed (or: not needed, because …)
- [ ] Temporary check scripts are kept in `scripts/tests/*.tests.ps1`, not in a scratchpad

## New tests

<!-- For each added or changed test file: the file name and answers to the four
     questions; the numbering is a hint, shared answers, prose and a table are accepted too. The
     new-tests-check and pr-body gates check one rule (scripts/lib/new-tests-rule.ps1):
     each test file is named and the answers are there. With no test files in the diff, write
     the line "no tests added":
     1. What observable behaviour, invariant or contract does it protect?
     2. Which plausible regression breaks it?
     3. Why does the existing coverage not catch it? (Extending an existing case is better.)
     4. Does it need an export, flag or seam the production caller does not have? If yes, test
        at the real boundary. -->

## Provenance

<!-- Skill dev-process §2: an agent's report is a claim, git is the evidence.
     If the PR relies on an owner decision, link the issue or ADR that records it and state
     the rule and its reason.
     If part of the work was done by another agent, name it and its commits. -->

- Author (implementer role):
- The implementer's model, on the line below, machine-readable: the `model:` value from
  `task-brief-v1` verbatim (`sonnet` / `opus` / …). An empty line does not block the merge, it
  is for the report; a PR without it counts as `unknown` in
  the archived loop model report (tag `anwisa-2.x-final`). (Historical reference: tag `anwisa-2.x-final`.)

rfg-implementer-model:

- The implementer's session, on the line below, machine-readable: your `$ANWISA_AGENT`
  verbatim. An empty line does not block the merge; without it the dispatcher cannot tell a
  live session from a vanished one and always starts a new agent for another round (not an
  error, just more expensive).

rfg-implementer-session:

- Owner decisions the PR relies on: none / …

## Risks and what is left

<!-- What can break, and which follow-up tasks are filed (by issue number). -->
