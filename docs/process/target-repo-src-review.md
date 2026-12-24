# Target-repo src/ changes get an independent reviewer

Model dispatcher session references below are historical. Sortie on the owner's Mac
selects tasks and launches sessions, one process per repository (`scripts/anwisa/mac/README.md`).
The older factory launcher was deleted, together with its claim/coordination, lease and
identity code (see tag `anwisa-2.x-final`).

**A process rule, not a gate.** It closes the coverage gap below; this file states only
the rule.

## The gap this closes

A product-code PR can merge with **zero review** while `review-required` stays green. That
gate is not miscalibrated: by design it requires an independent
`APPROVED` verdict only for gates/CI, sync/ownership, merge/cleanup, decisions and
required-reading changes — a target repository's product code was never in that class, and a
target's own client-surface review check need not cover the rest of its product tree.
Independent review is already the largest recurring cost; turning the whole product tree into
a fourth blocking gate class (option C) would put every one of its pushes through a
review-required recompute. Leaving it fully to dispatcher discretion (option A) is the status
quo that leaves the gap open.

## The rule

Any PR that changes the product/game code (the tree conventionally named `src` at the
target repository's root) gets an independent reviewer subagent before merge, launched the
same way any other required review is launched (`the retired model dispatcher role` "Each tick" /
`LAUNCH_REVIEW`, `scripts/gh-reviewer.ps1`). This held even though
`review-required-check.ps1` (since deleted, tag `anwisa-2.x-final`) did not put the PR in scope and the merge was not
blocked waiting for it under branch protection — it is a process expectation on the
dispatcher, not a CI gate.

**The dispatcher may self-approve a PR only when it is outside that class** — docs,
evidence, or the harness's own scripts. A PR touching the product tree is never
dispatcher-self-approved under any identity, including a subagent it spawns and names (same
standing rule as `.claude/skills/dev-process/SKILL.md` §2 already states for a worker's own
PR).

This rule did not change `review-required-check.ps1` (since deleted, tag `anwisa-2.x-final`) or the set of required status
checks (AC-4) — the honest machine criterion for "this diff touches the product tree" is
cheap and already computable per-PR, but "an independent reviewer subagent was actually
launched" is a process fact, not a signal `gh` can observe after the fact with the
reliability a required context demands. Turning it into a gate today would be the same
"check that LOOKS stronger than what it verifies" mistake
`self-approval-notice-check.ps1`'s own header warns against. (Historical reference: tag `anwisa-2.x-final`.)

## Mechanized visibility, not a new gate

`self-approval-notice-check.ps1` (advisory only, never blocking — see its header) (Historical reference: tag `anwisa-2.x-final`.)
carries one more finding kind: an `APPROVED` verdict whose session stamp names the
**dispatcher's own** `ANWISA_AGENT` identity (a `win-dispatcher-*` session) on a merged PR whose
diff touches the target repository's product tree. This is `SELF-APPROVAL-SRC` — a distinct
finding from the existing `SELF-APPROVAL` (worker self-approving its own PR), because here
the dispatcher approving is not inherently forbidden everywhere (documentation and tooling PRs
are fine) — only on the class this rule carves out. Same no-throw, advisory-only, exit-0
contract as every other finding this script reports: it makes a rule violation **visible on
the next tick**, it does not and must not block the merge that already happened.

## Where this is pointed at

- `the retired model dispatcher role` — one-line pointer, "Watching for a self-approved review
  verdict" section.
- Each target repository's own `AGENTS.md` (and any sibling repository this harness
  dispatches into) — one-line pointer to this file via its GitHub blob URL, the same
  cross-repo-canon pattern `token-economy.md` already uses. (Historical reference: tag `anwisa-2.x-final`.)

## What this does not do

- Does not add a required status check, a branch-protection context, or any new blocking
  gate (AC-4).
- Does not retroactively flag that PR or any other PR merged before this rule landed.
- Does not relax `docs/process/review-rounds.md`, `consumer:docs/process/game-client-review.md`,
  or any existing review-required class — those stay exactly as they are.
