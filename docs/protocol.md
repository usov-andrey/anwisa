# Protocol

Sortie on the owner's Mac selects tasks and launches sessions, one process per repository;
see [`scripts/anwisa/mac/README.md`](../scripts/anwisa/mac/README.md). This protocol records
the brief and result formats of the old launcher, since deleted (see tag `anwisa-2.x-final`).

Two blocks travel between roles. Both are YAML, both are published as GitHub comments on
the issue they belong to, and both name their own schema on the first line.

An issue body is **never** copied into a brief. The worker reads the contract itself, by
id, from the tracker — a copy in the brief is a second source that goes stale.

## `task-brief-v1` (legacy factory loop -> worker)

```yaml
schema: task-brief-v1
issue: 2
repository: usov-andrey/anwisa
base: origin/main
model: sonnet
return: worker-result-v1
```

**`model`, required.** The model the legacy factory loop actually launched this worker
with — the same literal value it put in the call's `Agent model:` field (`sonnet`, `opus`, …),
not a wish and not a category. `scripts/gates.json` carries the configured models;
the brief states it explicitly anyway, because a default says what should have happened and
this field has to say what did. The worker returns the same value in `worker-result-v1` and
stamps it into its PR body as `rfg-implementer-model:`, which is what makes
`model-regression-report.ps1` able to compare defect rates across models at all. (Historical reference: tag `anwisa-2.x-final`.)

**The value is the exact model id** (`claude-sonnet-5-5`, …), never the class
alias: roles still pick a class (`sonnet` / `opus`), and `scripts/lib/model-resolve.ps1`
turns it into the id from `scripts/gates.json` → `models` (the old brief renderer wrote
that id into `model:`). The alias changed meaning under us — Claude Code 2.1.220 served `opus`
/ `sonnet` as Opus 5 / Sonnet 5 — so older stamps reading `opus` / `sonnet` are a different,
unverified model and stay a separate row in the report by design, not a split of one model.

The archived loop selected model aliases by role and issue requirements. Current
Sortie installations resolve their models from render inputs.

**The git commit's `Co-Authored-By:` trailer is a different mechanism and is not kept in
sync with this stamp, by design.** Both name a model, and both can be read on
the same PR, but they come from different places and answer different questions:

- `rfg-implementer-model:` is written on purpose, once, by the worker itself, from the
  literal `model` value above — the same source `worker-result-v1` returns.
- `Co-Authored-By: Claude <name> <noreply@anthropic.com>` is appended to every commit
  message automatically by Claude Code's own built-in git-commit instructions (the CLI
  tool's fixed template for "Committing changes with git", not anything in this
  repository's files) — one commit at a time, as each commit is made, before the PR (and
  its stamp) exist.

Traced on a game-repository PR: the PR body carries `rfg-implementer-model:
opus`, yet all four of its commits, and
the squash-merge commit `f1d0910` GitHub built from them, carry `Co-Authored-By: Claude
Sonnet 5 <noreply@anthropic.com>` — literally, not "opus" reworded. The template is not
session-aware in the way the stamp is: it is fixed text the CLI shows in its own tool
description, not a value this repository, `docs/roles/worker.md`, or `CLAUDE.md`/`AGENTS.md`
supplies or can override. There is no repository-level hook for the text of a git commit
message Claude Code writes on its own initiative.

**Decision: do not attempt to sync them.** Two reasons, not one:

1. There is nothing in this repository to change — the trailer's template lives in the
   Claude Code CLI itself, upstream of every project file it reads. A worker rewriting its
   own trailer after the fact (`git commit --amend`/`-x`) would need to run on every commit,
   forever, to guard against a mechanism this repository does not control and cannot detect
   drifting back.
2. It costs nothing to leave alone: `model-regression-report.ps1` (`Resolve-PrModel` (Historical reference: tag `anwisa-2.x-final`.)
   in `scripts/lib/model-stamp.ps1`) reads model attribution exclusively from the PR body's
   `rfg-implementer-model:` and the review verdict's `rfg-reviewer-model:` stamps — never
   from a commit message or trailer. The cross-model regression comparison is
   unaffected by what the `Co-Authored-By:` line says.

The trailer stays what it has always been — GitHub's own co-authorship credit on the
commit — and is not a provenance source for anything in this harness. `rfg-implementer-model:`
and `rfg-reviewer-model:` remain the only stamps to read for "which model ran this."

**`protected_paths` removed.** This schema used to carry a dispatcher-supplied
list of files owned by other in-flight work. That contract went stale the moment the worker
started to look up live file ownership itself, immediately before its first edit
(`open-pr-file-owners.ps1`, since removed; see tag `anwisa-2.x-final`) — a list assembled at
brief time can no longer be trusted by the time the worker acts on it (`main`, and the set
of open PRs, both keep moving in between). No producer or consumer of this schema in this
repository ever populated or read `protected_paths`, so nothing depends on the field: it is
deleted outright, not deprecated-in-place. The wire protocol carries only stable facts the
worker cannot get more reliably from a live source itself; transient ownership is exactly
the kind of fact that belongs to GitHub, not to this brief.

Not the same field as `bootstrap-task-brief-v1`'s own `protected_paths`
(`bootstrap-mode.md`) — a separate schema whose producer and tests were deleted (Historical reference: tag `anwisa-2.x-final`.);
this note does not touch that mechanism.

## `worker-result-v1` (worker -> dispatcher)

```yaml
schema: worker-result-v1
issue: 2
model: sonnet
status: pr_open
branch: feat/issue-2-verify-gate
head: 0000000
pr: 3
changed_paths:
  - scripts/verify.ps1
verify: pass
next: await_review
findings: []
```

- `model`: the value `task-brief-v1` carried, returned unchanged. Returned rather
  than assumed by the dispatcher from what it launched: a session that was resumed, retried or
  handed over on a different model is exactly the row a comparison must not silently mislabel.
- `status`: `pr_open` | `blocked` | `released` | `no_change`
- `verify`: `pass` | `fail` | `skipped`
- `next`: `await_review` | `address_failure` | `fix_tracker` | `none`
- `findings`: free-text lines naming what broke in the process itself. Not optional —
  an empty list is a claim that nothing broke.

Full logs, reasoning transcripts, issue bodies and diffs are never returned to the
dispatcher. `changed_paths` is the diff's index, not the diff.

## `review-verdict-v1` (reviewer -> dispatcher)

```yaml
schema: review-verdict-v1
issue: 2
pr: 3
head: 0000000
verdict: APPROVED
```

**`rfg-reviewer-model`.** Every verdict `scripts/gh-reviewer.ps1` posts also
carries `rfg-reviewer-model: <model>` next to `rfg-review-session:` — same stamp shape, taken
from `-ReviewerModel`/`ANWISA_AGENT_MODEL`, and `unattributed` when the session declared none. Missing is
a finding, never a refusal: an unnamed session defeats the independence check, an unnamed model
only costs one row of a table.

**`rfg-implementer-session`.** The worker's own agent id, stamped into the PR
body next to `rfg-implementer-model:` — same "`key: value` anywhere in the body" shape as
`rfg-review-session:`, read by the same `scripts/lib/claim-holder.ps1`
(`Get-ImplementerSessionAgent`). A `CHANGES_REQUESTED` verdict classified `FIX_CODE`
(`rfg-remediation:` below) is a rework round on the same PR, not a new task: this stamp is
how `pr-next-action.ps1` (since deleted, tag `anwisa-2.x-final`) found the implementer session a rework round should resume
via `SendMessage`, instead of the dispatcher launching a fresh worker with no memory of the
PR. Sortie sessions have no agent id and resume from `.sortie/progress.md`, so an empty or missing
stamp is at most a note in the verdict: never a reason to request changes.

`verdict`: `APPROVED` | `CHANGES_REQUESTED`. The verdict is bound to the head commit it
was issued against; a push after a verdict voids it in the ordinary case. An owner decision
(on a stale-approval measurement) carves out one narrower exception for a
standing `APPROVED`: a push that only merges the target branch into the PR, changing neither
the PR's own diff (`git patch-id` unchanged against the new merge-base) nor any file the PR
itself touches, leaves the approval standing at the new head — CI still runs, but no new
verdict is required. A same-diff push where the target branch DID touch an overlapping file
needs only a cheap Sonnet range-diff/overlap check, not a fresh full review, but still blocks
until that check is posted. Anything else — the PR's own diff itself changing, including a
merge commit whose conflict resolution touches a hunk the PR carries — voids the verdict in
full, same as before that decision. `Get-ApprovalOutcomeAtHead`/`Get-ReviewStalenessOutcomeFromGit`
(`scripts/lib/review-verdict.ps1`/`scripts/lib/review-staleness.ps1`; their old caller
`review-required-check.ps1` was deleted, tag `anwisa-2.x-final`) compute all of this from
git alone — merge-base, patch-id, changed-file diff — never from a review's own
`commit_id`/GraphQL `commit` field, both of which GitHub can reassign to a later head after
the fact (seen in a live case). A cross-repo caller (the a consumer publisher, `-Repo`
different from this checkout) used to have no local history of the target repo to compare
against and always fell back to `FullReview`; this was closed by
giving `review-required-check.ps1` (tag `anwisa-2.x-final`) a `-RepoPath`/`-BaseRef` pair (default: this checkout /
`origin/main`, unchanged for every same-repo caller).
The implementer's own report is not a review input — the diff, the issue, and the reviewer's
own runs are.

**The cross-repo a consumer publisher is removed.** `review-required` is no longer a
required check on a consumer's `main` (GitHub CODEOWNERS plus branch protection carries the review
requirement), so the scheduled publisher workflow, its script, the staleness sentry and the
event-republish helper are deleted, and `REVIEWER_GH_TOKEN` is no longer read by any workflow.

**Reading a required-context result: "not yet published" is not "blocked".**
`pr-next-action.ps1`'s (since deleted, tag `anwisa-2.x-final`) `WAIT_CI`/`required-checks-pending` outcome
covered both a required context still running and one GitHub has never received a status for at
all — its own `reason` text says so explicitly ("required checks running or not yet
published"). That case is not a verdict: no reviewer has said no, the status simply has not
landed yet (previously: usually waiting on the throttled cron above; now, moments after a
verdict or a push, at most as long as the cron's own worst case, since AC-5's safety net still
applies if the event-driven publish above also fails). A "blocked" outcome — a reviewer's
`CHANGES_REQUESTED` verdict standing at the current head, or a required context that
published an explicit `FAILURE` — is a different `reasonCode`
(`unclassified-changes-requested`, one of the `remediation-*` codes, or `required-check-failure`)
with its own distinct `reason` text naming the failing context or verdict by name. A reader (or
an agent) that sees `required-checks-pending` should read it as "no answer yet", never as "the
answer was no".

**The Sonnet range-diff check is also wired into the legacy factory loop's routing.**
`pr-next-action.ps1` (since deleted, tag `anwisa-2.x-final`) asked the same `Get-ApprovalOutcomeAtHead` classifier for a
stale-head `APPROVED` verdict (previously it never did, and always emitted a full-review
`LAUNCH_REVIEW` regardless of outcome — the "pr-next-action.ps1:174 bug", tag `anwisa-2.x-final`). Its
`LAUNCH_REVIEW` output now carries a `model` field, `$null` by default; for `reasonCode:
'range-diff-check'` (the `RangeDiff` outcome) it is `sonnet` — the legacy factory loop launches the
reviewer role with that model instead of the reviewer's own default, and the verdict is still
posted through `scripts/gh-reviewer.ps1` with `-ReviewerModel sonnet`, stamping
`rfg-reviewer-model: sonnet` and the new head the normal way.

**`rfg-remediation`.** A `CHANGES_REQUESTED` verdict carries an additional,
required, machine-parseable classification of what kind of remediation it needs — not as a
separate field of this YAML block (the actual verdict is a real GitHub PR review, submitted
through `scripts/gh-reviewer.ps1` with `-Action request-changes`, not a comment posting this
schema), but as a stamp line inside that review's own `-Body`, the same "`key: value`
anywhere in the body" shape `scripts/lib/claim-holder.ps1`'s `rfg-review-session:` stamp
already uses:

```
rfg-remediation: FIX_CODE
```

One of the canonical values (`scripts/lib/review-remediation.ps1` is authoritative):

| `rfg-remediation` value | Means | Routes to (role) |
|---|---|---|
| `FIX_CODE` | A concrete finding against the diff itself. | `implementer` |
| `RETRY_REVIEW` | The reviewer's own independent check did not complete (crashed, timed out, cut short by its own tooling) before a verdict was needed, with no code defect established. | `reviewer` |
| `FIX_ENV` | The reviewer reproduced a genuine environment/toolchain fault that blocks running the check at all — never a reason to touch product code. | `environment-owner` |
| `UPDATE_TASK_SCOPE` | Existing contract makes the additional path/module unambiguous. | `pm` |
| `ARCHITECTURE_REVIEW` | A new boundary has multiple valid technical choices. | `architecture-reviewer` |
| `OWNER_DECISION` | Product policy, budget, permission, risk, or an explicit owner-only boundary. | `owner` |

The three Task Scope actions require two more machine-readable lines. `next_role` remains a
deterministic function of the action; `reason` and evidence are constrained, not free prose:

```
rfg-remediation: UPDATE_TASK_SCOPE
rfg-remediation-reason: existing-contract-unambiguous
rfg-remediation-evidence: contracts/module-contract.md:42
```

`UPDATE_TASK_SCOPE` accepts `existing-contract-unambiguous`; `ARCHITECTURE_REVIEW` accepts
`new-boundary-multiple-options`; `OWNER_DECISION` accepts only `product-policy`, `priority`,
`budget`, `external-rights`, `credential`, `risk`, `irreversible`, or `owner-only-boundary`.
An `OWNER_DECISION` goes to the judge, never under a `needs-owner` label. The other two
are technical routes: PM updates the Issue's authoritative scope without code, or an
independent architecture reviewer resolves the boundary and returns the same worker/PR.

The role is a deterministic function of the value (`Get-RemediationRole`), never a second
field a reviewer types independently — that would let `remediation` and a hand-typed role
drift apart. A `CHANGES_REQUESTED` verdict with no recognizable `rfg-remediation:` line, or
an unrecognized value, is **not** defaulted to `FIX_CODE` (or the retired `FIX_REVIEW`):
`pr-next-action.ps1` (since deleted, tag `anwisa-2.x-final`) reported `NEEDS_TRIAGE` and no role — fail-closed,
after a guessed route once sent an implementer to fix code a reviewer's own free-text
verdict never actually blamed.
