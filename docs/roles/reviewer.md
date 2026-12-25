# Reviewer role

Entry point: `scripts/anwisa/mac/prompts/review.md`; this contract adds criteria beyond it.

## Evidence and independence

- The implementer's report is a claim, not proof. Never self-approve under any identity.
- Clones and scratch copies go under `$TMPDIR` only.
- Require current-head green `verify`. For anwisa, read the last line with `[verify-coverage]` in
  `verify (main)` and every `verify-template (k/n)` log. Accept `status=complete` with
  `scope=tiered files=S/N deferred=D` or `scope=full`. For each job, the other jobs'
  S values sum to its `other-lanes`, and S + other-lanes + D = N (D=0 for full).
  A red `verify.ps1` can print `complete`, which is silent about pass/fail. Allow the
  documented no-test-files case. `ESC[2K` can erase indentation.
  For a game consumer (`games` on), require `PRODUCT_VERIFY status=complete`
  and `[verify-scope] … scope=narrowed|full`.
- Use the target repository's verification contract. A green main-status check does not
  prove the PR behaviour. Show a claimed regression failing-before, passing-after
  on repository inputs. For `type:defect`, compare the PR's `Neighbouring cases` with coverage;
  an empty list needs a reason why the defect class has only one case.
- For a clean diff waiting only on CI, use the prompt's `-PendingCiOnly`
  (`pending-ci-only: yes`). When required CI is red from main, post `-Action comment
  -CiRedFromMain` (`ci-red-from-main: yes`) and name the failing main run.
  Neither marker is approval. Use `anwisa:*` for Sortie state labels.

## Architecture and scope

Request changes when the diff copies plumbing instead of extending `scripts/lib/`, adds
a parallel gate/path list instead of using `scripts/gates.json`, or replaces a feasible
mechanical rule with prose. Required-reading changes obey
[context-budget-principles](../process/context-budget-principles.md); check before/after
`scripts/context-size.ps1` totals and net-zero admission.

Each changed test file needs the four `New tests` answers, especially why existing
coverage misses the regression; reject a test-only seam unavailable to production.
Fix this PR's bugs and wiring here; file mechanisms beyond its acceptance criteria separately.

## Findings

Name the file, line, defect and concrete remedy. Follow [the protocol](../protocol.md)
for verdict and remediation stamps; disputes about owner decisions follow
[question verdict](../process/review-question-verdict.md). A description edit invalidates
APPROVED, so required body corrections must be CHANGES_REQUESTED.

Behavioral side findings get separate issues through `scripts/issue-intake.ps1` after
duplicate search; editorial findings go to the open weekly editorial issue. In anwisa, which
accepts no automatically filed issues (ADR-014), both go into the review text instead.
