# Review rounds

Rules for a repeat review round on the same PR. Split out of `docs/roles/reviewer.md`
because the reviewer role has no spare pooled-context budget.

Sortie on the owner's Mac runs review as a stage in its one-process-per-repository cycle; see
[`scripts/anwisa/mac/README.md`](../../scripts/anwisa/mac/README.md). The publication and
round-launch rules below that name the loop describe the old launcher, since deleted (see tag
`anwisa-2.x-final`).

## What does not reach the reviewer

Two states of a PR go back to the implementer without a reviewer or decision session.
`scripts/anwisa/mac/review-ready.py` checks them in `before_run` of the review stage and of a
decision task:

- **Conflict with main.** The PR is `CONFLICTING`. This is checked before waiting for CI,
  because GitHub may never run CI on a conflicting head.
- **Only form checks are red.** All checks of the head are complete, and every red one is in
  the install's `form_checks` set in `render-inputs.json`. These are checks of the PR body and
  its links, such as `pr-body`, `new-tests-check` and `linked-issue`.

In both cases the hook removes the stage label (or closes the decision task) and puts the
active label back. It posts one PR comment per head, naming the red form checks or the
conflict and ending with "Implementer: fix and push; the review starts by itself". Then it
exits 75: mac4 records no session and no failed run, and the mac13 setup retry, seeing the
stage label gone, releases the issue to the next poll, which starts the implementer. Why: both
states are visible from the PR alone before any session starts, and the fix is the
implementer's either way, so a review or decision session on them adds nothing.

A red `verify` or any other check outside the set still goes to the review, with the code
findings in the same round. The reviewer runs `scripts/pr-mergeable.ps1` again before
publishing a verdict, because main can move during the review.

## Round 1 lists every finding

Round 1 checks the whole diff, not only the first defect found, before publishing
`CHANGES_REQUESTED`. Grep-check templated over-claims a rubber-stamp reviewer might
otherwise trust without verifying — words like "already", "restored", "complete" asserting
prior work is done. Dribbling one finding per round forces avoidable extra rounds
(precedent: a round 1 that surfaced only one dedup finding needed a round 2 for the
rest).

## Current dispatch

Sortie does not continue a reviewer session between rounds: every round is a new review session
at the PR's current head, and `before_run` holds the review stage without a session while CI
runs. For session dispatch and CI deferral, follow the current review prompt,
[`scripts/anwisa/mac/prompts/review.md`](../../scripts/anwisa/mac/prompts/review.md). The
sections marked historical below describe the old launcher and are kept for their reasons.

When a queued or in-progress Actions run in the same repository is the sole
missing evidence, the reviewer can defer with a head-bound COMMENTED review
carrying `pending-evidence-run: <id>`. It costs no rejected round and leaves the
review stage active without an implementer session. The hold releases on any run
conclusion, an unreadable run, a changed head, or after six hours. The resumed
review judges the evidence and can defer a given run and head only once. A run
that was never started is a finding for the implementer.

## Historical: a repeat round was SendMessage to the same reviewer

Under the old launcher, round 2 (or later) was a `SendMessage` to the reviewer session that
posted the prior round's verdict, never a new `Agent` call and never a different declared
identity for the same review. Reason: the continued session already held the diff and the
prior findings, while a fresh agent had to rebuild that context before it could judge the fix.
`pr-next-action.ps1` (since deleted, tag `anwisa-2.x-final`) read the prior round's agent
identity off the standing stamp (`rfg-review-session:` on a review verdict,
`rfg-implementer-session:` on a PR body) into its `priorAgent`/`roundSummary` fields, so the
rule did not depend on the dispatcher remembering it.

## Cap: 2 rounds

At most 2 review rounds per PR. A PR still failing after round 2 on the **same** finding is a
case for the judge (`needs-judgment:pr-stuck`), not a round 3.

The cap counts repeated rounds on one disputed finding, not rounds in absolute number. Tell
the two shapes apart by asking whether the new round's finding is the same finding as a prior
round or a different one introduced by the fix that just landed:

- **Same finding persists.** Round 2's fix didn't actually resolve round 1's finding — the
  defect the reviewer flagged is still there. This is the case the cap targets: a genuine
  review disagreement or a repeated miss, and it goes to the judge rather than
  spinning a round 3.
- **Fix introduced a different, new defect.** Round 2's fix resolved round 1's finding but
  broke something else in doing so. Verifying that fresh regression is a normal fix-verify
  cycle, not a repeat of the earlier dispute, and does not count against the cap the same
  way — it proceeds as an ordinary next round (still capped in its own right against
  repeating *that* pattern indefinitely).

Precedent: one PR's round 1 flagged a `scope=full`/`scope=tiered` contradiction;
round 2's fix corrected it but, as collateral, deleted a required sentence (the
`status=complete` red-run caveat). Round 3 reviewed that deletion — a defect round 1 never
raised — confirmed the sentence was restored, and approved. That round 3 was verification of
a round-2-introduced regression, not a third pass at round 1's dispute, so it was correct and
cheap to run rather than a case for the judge.

## Historical: a missing-evidence CHANGES_REQUESTED went to the worker, not a new agent

Reason: a new agent starts without the worker's context and has to rebuild it before it can
produce the missing evidence. The worker that opened the PR already holds that context, so it
produces the evidence for less.

Under the old launcher, a round whose finding was missing evidence (a red `evidence-required`,
`ui-geometry-audit` or `first-cave-playthrough` check on the PR's first push) was a
`SendMessage` to the **worker** session that opened the PR, never a new `Agent`. A separate
evidence agent was allowed only once that worker session had finished and `ListAgents` no
longer showed it. A missing-evidence finding classifies as `rfg-remediation: FIX_CODE` like any
other diff-level finding (`scripts/lib/review-remediation.ps1`); `pr-next-action.ps1` (tag
`anwisa-2.x-final`) read the worker's `rfg-implementer-session:` stamp off the PR body into
`priorAgent`. Under Sortie the issue returns to the implementer stage; see
[`scripts/anwisa/mac/prompts/review.md`](../../scripts/anwisa/mac/prompts/review.md).

## Historical: a standing ci-only-pending verdict never got a round

A `COMMENTED` verdict carrying `pending-ci-only: yes` (docs/roles/reviewer.md) means the
reviewer already reached a judgement at the current head and withheld only for required CI.
Under the old launcher, once CI turned green, `pr-next-action.ps1` (since deleted, tag
`anwisa-2.x-final`) returned `PUBLISH_CI_ONLY_APPROVAL` for that PR, and a reviewer subagent
launched only to publish that verdict, with no fresh review. Reason: no new judgement was
involved, so a full round would repeat work already done. The current review prompt defers the
stage until CI completes and then starts one new review session at the PR's current head; see
[`scripts/anwisa/mac/prompts/review.md`](../../scripts/anwisa/mac/prompts/review.md).

No separate coverage-log re-check is needed at publish time: the required `verify` context
only reaches `SUCCESS` via `run-tests.ps1`'s own OS exit code (`scripts/lib/verify-coverage.ps1`'s
round-3 design — a child process cannot forge that exit code), which itself cannot happen
without the tiered coverage line completing; a green required check already is that proof.

Attribute a published approval to the reviewer who actually judged the diff, not to the
launcher session: read `rfg-review-session:`/`rfg-reviewer-model:` off the standing
`COMMENTED` review body and pass them through as `gh-reviewer.ps1 -Action approve`'s
`-ReviewerAgent`/`-ReviewerModel` (they default to the CALLER's own `$env:ANWISA_AGENT`/
`$env:ANWISA_AGENT_MODEL` otherwise, per `scripts/gh-reviewer.ps1`) — the original `COMMENTED`
verdict stays on the PR either way, so this only fixes which identity the new `APPROVED`
verdict's own stamps name. `-ReviewedSha` is mandatory for approve: the reviewer's own
head, or `evidence[0].commit` for `PUBLISH_CI_ONLY_APPROVAL`; a moved head refuses the approve.

## Metadata-only defects skip review entirely

A linked-issue, no-issue, or label-only defect is fixed through the metadata scripts, without
restarting review — it is never worth a round. An `APPROVED` verdict recorded at a given head
stays valid after a pure label change at that same head; only a diff change at that head
voids it (`docs/roles/reviewer.md`, "Output").

## Every blocking finding names the next CI check

A blocking finding in a review verdict must name the check that will catch the defect on the
next PR run. State one of these outcomes:

- **Existing check missed it:** name the check and explain why it did not fail on this PR.
- **No check exists, but one is feasible:** name the proposed check and file a follow-up issue.
- **No check can catch it:** explain why automation cannot verify the behavior.

A blocking finding without one of these check outcomes does not block merge. Use this form for
each finding:

```text
Finding: <defect and evidence>
Next CI check: <check name and file, or "none" with reason>
Outcome: <existing check missed it | proposed check + follow-up issue | impossible + reason>
```
