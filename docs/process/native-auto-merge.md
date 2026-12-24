# Native auto-merge

Model dispatcher session references below are historical. Sortie on the owner's Mac
selects tasks and launches sessions, one process per repository (`scripts/anwisa/mac/README.md`).
The older factory launcher was deleted, together with its claim/coordination, lease and
identity code (see tag `anwisa-2.x-final`).

Not required reading (same rule as `docs/local-ci.md`, `worklogs/`,
`reviews/`, `proposals/` — skill dev-process, Documentation Discipline).

## What changed

`allow_auto_merge` is now `true` on the repository (`gh api -X PATCH repos/<owner>/<repo>
--field allow_auto_merge=true`, verified via `gh api repos/<owner>/<repo> --jq
.allow_auto_merge`). This lets a PR carry `gh pr merge --auto --squash`: GitHub itself queues
the squash merge and performs it the moment every required status check on the PR's current
head goes green — no polling process, no lock file, no heartbeat.

This document records the change that introduced native auto-merge; the review and protection
settings it describes are the **historical bootstrap settings** of that time, not current
policy. The current review and required-check policy is
[`review-policy.md`](review-policy.md). Under the bootstrap policy, `gh pr merge --auto` was set
only after an independent reviewer returned `APPROVED`, because branch protection alone did not
require review (see AC-3/AC-4 below). What native auto-merge delegates to branch protection is
one precondition: every required status check is green on the PR's current head.
With native auto-merge the merge is performed by the GitHub server once the required checks
turn green, not by `scripts/auto-merge-sweep.ps1` or a manual `scripts/merge-pr.ps1` call; both
have since been deleted (see the closing addendum).

## AC-3: what should be a required status check, and why

Branch protection on `main` under the bootstrap policy (historical; read the current settings
with `gh api repos/<owner>/<repo>/branches/main/protection` and the policy in
[`review-policy.md`](review-policy.md)): `enforce_admins=true`, one required context — `verify` — and
`required_pull_request_reviews` was `null` (no approval count enforced by GitHub itself).

`verify` was required then, and `verify/full` was not — and the reason is structural, not a
missing mechanism and not "it happens to be red right now" (that claim expires the moment the
witness re-runs; see the false-red shape below). `verify/full` already has exactly the
plumbing `verify` has: `scripts/verify-witness-sweep.ps1` POSTs a real GitHub commit status,
context `verify/full` by default (its `-Context` parameter, line 183), to
`repos/{repo}/statuses/{sha}`. It is one `required_status_checks.contexts` edit away from being
required, as the plan intended: commit statuses such as `verify/full` are published by the
local witness and/or GitHub Actions. The reason to leave it out is two properties
of the witness that do not expire with the next green run: (a) when the witness's
`verify.ps1` run comes back red, it discards which check inside that run actually failed, so a
false red on `verify/full` cannot be diagnosed after the fact, only rerun and hoped away; (b)
once a SHA has been marked red the witness never re-checks that exact SHA again, so if
the red was ever a false one, that commit is permanently unmergeable under a `verify/full`
required gate — pushing a new commit is the only way out, which is a workaround for the gate's
own defect, not a use of the gate. Together, (a) and (b) mean a required `verify/full` can turn
one flaky run into a stuck PR with no diagnostic path and no retry path on the same commit —
a structural risk independent of whether any one head's witness run happens to be green at the
moment someone reads this. A false red has exactly this shape: the witness reports FAILURE on a
head where the Actions `verify` passed, never re-checks that head, and only a later docs-only
commit comes back green — nothing in the pipeline can force the original head itself to go green.
Requiring `verify/full` would make such a red not self-healing; adding it to
`required_status_checks.contexts` is
a real, concrete next step — gated on gaps (a) and (b) being fixed first, not blocked
by any plumbing gap.

Beyond `verify` and `verify/full`, this section originally claimed the seven text gates below
printed console output only and nothing else in this project's gate set published a GitHub
commit status. That was true when this PR was written and stopped being true within the same
day, from two directions at once: three of the
seven (`independent-approve`, `gate-self-touch-notice`, `ac4-mutation-proof`) were retired
outright once the review role they protected was retired — there is no gate left
there to publish a status for. The other four (`linked-issue`, `roadmap-link`, `pr-overlap`,
`rule-answer-check`) each gained a second, independent invocation as a `.github/workflows/
pr-gates.yml` job that runs on the PR's own head and does publish a real commit status via
`scripts/publish-ci-status.ps1` — console-only is no longer their whole
story, `.github/workflows/verify.yml` is no longer the only workflow file in the repository,
and "would first need its own Actions job" is a step that already happened for these four.
None of the four are in `required_status_checks.contexts` (see AC-4 below for why that still
matters) — a published, non-required status can still be red on a PR's head without blocking
its native auto-merge, a gap named here so it stays visible.

Explicitly **not** required today, named so the gap is visible rather than assumed away:

- `verify/full` — see above: a real, live status, left out of required contexts today because
  a false red on it is undiagnosable and non-recoverable on the same SHA, not
  because no mechanism exists and not because of its state at any one moment. This was already
  true before this issue (the witness was a pre-check, not the merge gate — the *Actions*
  `verify` check is authoritative, not the witness); this issue does not change that relationship, it only changes who acts on
  `verify`'s green result.
- `linked-issue`, `roadmap-link`, `pr-overlap`, `rule-answer-check` now publish a status
  (`.github/workflows/pr-gates.yml`, see above) but none is in `required_status_checks.contexts`
  — a red verdict on any of the four is visible on the PR but does not by itself block native
  auto-merge; `independent-approve`, `gate-self-touch-notice`, `ac4-mutation-proof` no longer
  exist as gates at all (retired with the review role); the merge-result `verify`
  re-run has no separate status of its own — see AC-4 point 1 for why that one is not a gap.
- The original configuration used a separate independent approval before auto-merge.
  Branch protection now requires the reviewer App's `anwisa/review-required` check.
  The App uses `review-policy.json` to determine which changes require independent review.

## AC-4: what `merge-pr.ps1` checks that native auto-merge does not

`scripts/merge-pr.ps1` ran eight things before merging at the time this section was written
(see its own header comment for the full gate-to-origin table and for what changed since):
`linked-issue`, `roadmap-link`, `pr-overlap`, `independent-approve`, `gate-self-touch-notice`,
`ac4-mutation-proof`, `rule-answer-check`, and `Invoke-VerifyOnMergeResultGate` (the full
`verify.ps1` tier re-run against the actual **merge result** — base merged with the PR head —
not just the PR's own head). Four of those eight (`independent-approve`,
`gate-self-touch-notice`, `ac4-mutation-proof`, `Invoke-VerifyOnMergeResultGate`) were retired
outright the same day — the reasoning below for why each one's *absence* from
required status checks was not a problem still holds for the four that remain callable; it no
longer describes what `merge-pr.ps1` itself ran later.

Native auto-merge, as configured by this issue, gates on exactly one required context —
`verify` (`verify/full` is a second real candidate, excluded because a false red on it is
undiagnosable and non-recoverable on the same SHA — see AC-3). What that buys, and what it
does not:

1. **The merge-result re-run is *not* structurally lost — it is already covered by how
   `verify.yml` runs, with a staleness caveat.** `actions/checkout@v5` on a `pull_request`
   trigger checks out `refs/pull/<N>/merge` by default (GitHub's own auto-generated
   merge-of-base-and-head ref), not the PR head alone — confirmed by reading
   `.github/workflows/verify.yml`: no `ref:` override is set, so `verify` already runs
   `scripts/verify.ps1` against a merge result, the same shape of check
   `Invoke-VerifyOnMergeResultGate` performs locally. `merge-pr.ps1`'s own version is not
   unconditional either: `Invoke-VerifyOnMergeResultGate` skips the full re-run when the
   merge-result worktree's tree is byte-identical to the PR head's own tree AND that head SHA
   already carries a `pass` entry in the verify-witness-sweep index
   (`Test-MergeResultTreeMatchesHead` + `Test-HeadAlreadyWitnessedGreen`, `scripts/merge-pr.ps1`)
   — so the local gate's own guarantee already leans on the same witness status
   AC-3 above excludes from required contexts for reliability, not on an independent re-run
   every single time. The remaining gap versus native auto-merge is staleness, not absence:
   GitHub regenerates `refs/pull/<N>/merge` when the PR or its base changes, but this branch
   protection has `strict: false` (`gh api repos/<owner>/<repo>/branches/main/protection --jq
   .required_status_checks`), so a `verify` check that went green against an earlier merge ref
   is not automatically invalidated if `main` moves before the auto-merge fires — whereas
   `merge-pr.ps1` rebuilds the merge-result worktree fresh immediately before merging whenever
   the skip conditions above don't hold. Turning on "Require branches to be up to date before
   merging" (`strict: true`) closes most of this gap and is a candidate follow-up, not done in
   this issue (`main`'s current merge cadence is low enough, ~1 PR at a time, that the race
   window is small, but "small" is not "zero" and is worth naming rather than assuming away).

2. **Of the other seven, three no longer exist and four are visible but not required.** Three
   (`independent-approve`, `gate-self-touch-notice`, `ac4-mutation-proof`) were retired outright
   the same day this was written, along with the review role they protected — there
   is nothing left there to be "lost". The remaining four (`linked-issue`, `roadmap-link`,
   `pr-overlap`, `rule-answer-check`) do publish a GitHub commit status today, via
   `.github/workflows/pr-gates.yml` — `verify.yml` is no longer the only
   workflow file in `.github/workflows/`. None of the four is in
   `required_status_checks.contexts`, so a red verdict on any of them is visible on the PR
   before merge but does not by itself block native auto-merge — the same gap as in AC-3,
   one level up (a removed *gate*, not a removed status). Per-gate detail as originally
   written, still accurate for what each gate checks even though the "no status published"
   framing above it is not:
   - `linked-issue`, `roadmap-link` — PR-hygiene checks tying the PR to its issue correctly.
     A PR merged by native auto-merge with no linked issue, or with an early closing keyword,
     would not be caught before merge.
   - `pr-overlap` (`scripts/pr-overlap-gate.ps1`) — compares this PR's changed files against
     every OTHER currently open PR's changed files, with an exclusion list and an `overlap-ok`
     exemption (its own header). It has no `protected_paths` concept — that field belongs to
     the Bootstrap Mode task brief (`bootstrap-mode.md`; its producer was deleted, see tag
     `anwisa-2.x-final`), a different mechanism entirely; `grep -n protected_paths
     scripts/pr-overlap-gate.ps1` returns nothing. The actual, checkable, low-risk fact today is
     that `gh pr list --state open` currently returns only this PR — a transient state of
     the queue, not a project configuration, and it says nothing about what happens once a
     second PR is open. Under native auto-merge as configured, this comparison does not run at
     all; the risk is real whenever concurrency rises above one, not mitigated by anything named
     here.
   - `independent-approve` (`scripts/review-independence-check.ps1`) — verifies the approving
     review came from the separate reviewer account, not the implementer's own.
   - `gate-self-touch-notice` (`scripts/review-independence-gate-touch-check.ps1`) — a
     different, narrower check: verifies a PR that touches the review-independence gate's OWN
     executable files says so in its own body, so a PR that could weaken the gate does not pass
     silently on the very version it proposes.
   - `ac4-mutation-proof` — proves the AC-4 guard's own Pester coverage would actually catch a
     mutation. Not re-derivable from `verify.ps1`'s own suite as run in `verify.yml` unless that
     specific proof step is folded in; today it is not.
   - `rule-answer-check` — checks the PR body answers a question raised by the issue/rule
     contract. Per-PR, not per-tree; `verify.ps1` (and hence `verify.yml`) cannot run it, since
     it has no PR object to read a body from.

   **Compensation status, stated plainly rather than assumed:** none of the seven is currently
   compensated by any GitHub-native mechanism. `independent-approve` is the one with the
   highest cost if silently skipped — it is what stands between an unreviewed PR and a merge —
   and it is covered only procedurally by this issue's own rollout order (auto-merge armed post-
   APPROVED only), which is a real mitigation for *this* PR and any PR following the same manual
   discipline, but is not enforced by branch protection and would not survive a session that
   skips the step. `gate-self-touch-notice` shares that same procedural-only coverage but is
   lower-stakes on its own (a narrower trigger condition — only PRs touching the gate's own
   files). The remaining five (`linked-issue`, `roadmap-link`, `pr-overlap`, `ac4-mutation-proof`,
   `rule-answer-check`) have no compensation at all under native auto-merge as configured here —
   a PR merged this way is not checked for any of them. Porting each into its own Actions job
   (or another status-publishing mechanism) so it can join `required_status_checks.contexts` is
   the concrete next step named by AC-3/AC-4 together; not done in this issue (scope is AC-1/
   AC-2: enable the primitive and prove it works on one PR — dismantling the rest of the
   custom pipeline is explicitly out of scope).

## What this means for server-side merging

Native auto-merge, once armed on a PR that already carries an `APPROVED` review, delegates the
*merge action* itself to the GitHub server, and the central question — does the merge
happen server-side, not by our own sweep — is answered yes for that action. But native
auto-merge is **not**, on its own, a drop-in replacement for `docs/roles/worker.md` step 6 or
for `scripts/auto-merge-sweep.ps1`: today's branch protection requires zero approvals, so
arming auto-merge before a review exists would merge unreviewed code, and seven of the eight
gates `merge-pr.ps1` runs today have no GitHub-native equivalent yet. `verify/full` is a
separate status, not one of those eight gates (the eighth is `Invoke-VerifyOnMergeResultGate`,
see AC-4 above) — it has the plumbing to become a required context but is excluded because a
false red on it is undiagnosable and non-recoverable on the same SHA. Follow-up work still
needs to (a) decide how the review-independence requirement becomes something branch protection
itself enforces (a required-reviewers rule, or a status check that encodes it), (b) either port
each remaining console-only gate to a status check or explicitly retire it, and (c) resolve
gaps (a) and (b) of AC-3 before `verify/full` can safely join required contexts — before the custom
sweep/lock/heartbeat machinery can be safely removed. This issue proves the primitive works; it
does not yet prove the full pipeline is replaceable end to end. **All three of (a), (b) and (c)
are settled and this paragraph's conclusion is superseded — see the two addenda below:**
review-independence was abolished rather than encoded, the remaining console-only gates
were ported to `.github/workflows/pr-gates.yml` or retired,
and `verify/full` was abolished as a gate instead of promoted, which dissolves gaps (a) and (b)
rather than solving them. The custom machinery was later removed (see the last addendum).

## Addendum: the staleness gap in AC-4 point 1, and why `strict: true` stayed off

AC-4 point 1 above named the gap and moved on: `strict: true` "closes most of this gap" and is
"a candidate follow-up, not done in this issue". A follow-up asked for its price.

**The merge-ref claim holds.** `actions/checkout@v5` in `.github/workflows/verify.yml` carries no
`ref:` override and the workflow triggers only on `pull_request`, so `verify` runs against
`refs/pull/<N>/merge` rather than the PR head alone.

**Nothing checked `main`'s own tip.** With `verify.yml` triggered only on `pull_request`, every
published status lived on a PR head SHA (merge-ref checked out under it), never on `main`'s own
commit object. The merge-result re-run was never repeated for the merge commit that actually
lands — only for the merge-ref GitHub computed before it. The follow-up became
`.github/workflows/verify-main.yml`: a `push`-triggered workflow re-running `verify.ps1` against
`main`'s real tip; detection only, no protection change, no owner action.

**Nothing updates a stale PR branch.** No automation in this repository brings a PR branch back
up to date with `main`. `strict: true` does not re-run anything by itself; it refuses to merge a
PR whose required check ran against a base older than `main`'s current tip. Something has to push
a merge of `main` into the branch (or a rebase) before the check can re-run. Without that, a PR
invalidated by another PR's merge sits blocked until a human or an agent session notices and
updates it by hand.

**The price.** Draining N PRs that are all open before the first of them merges, under
`strict: true`, with every stale branch updated as soon as it goes stale (the best case): PR 1
merges after one run, and merging it invalidates the other N−1, each of which needs a branch
update and a fresh run. If each remaining PR is re-run separately after every merge, the queue
costs N + (N−1) + … + 1 = N(N+1)/2 runs instead of N. Without automatic branch updates the queue
does not drain at all until a session pushes updates by hand — a worse failure than the silent
semantic conflict `strict: true` is meant to catch, because it stops all merges rather than
corrupting one.

**Decision:** `strict: true` stays off. The risk it closes (a semantic conflict between two PRs
merged back to back) is real but not an emergency, while the queue stall is. `verify-main.yml`
buys the cheap half — a merge break becomes visible within one run instead of never — without
touching branch protection. `strict: true` stays a live option once it is paired with an
update-branch automation or GitHub's merge queue, which batches re-runs instead of restarting one
PR at a time. The setting is one call if the owner decides to turn it on unpaired:

```powershell
gh api -X PATCH repos/<owner>/<repo>/branches/main/protection/required_status_checks `
  --input - <<< '{"strict":true,"contexts":["verify"]}'
```

## Addendum: "not a drop-in replacement" (AC-4) is superseded, sweep decommission follows

AC-3/AC-4 above judged native auto-merge against the review-gated bootstrap design: auto-merge
was armed only after an `APPROVED` verdict, and seven of `merge-pr.ps1`'s eight gates were named as
uncompensated. That design was later replaced by a gates-only one: a worker armed
`gh pr merge <N> --auto --squash` right after opening its PR, and `verify` was the only gate a PR
cleared before GitHub merged it. AC-4's "no compensation at all under native auto-merge" framing
for `independent-approve` became moot at that point, because no independent-approve gate was left
to compensate for. Whatever review policy applies today, native auto-merge itself enforces only
branch protection's required status checks; any other precondition must be a required check.

The sweep's own reasons were checked rather than assumed: the `lane:mac` case it served was
closed, and the orphan case (a PR whose worker session ended before merge) is covered by native
auto-merge, which survives past the worker's session. Both scheduled tasks (`auto-merge-sweep`,
`verify-witness-sweep`) were disabled first, with the scripts left on disk until PRs had been
seen to merge without them. This file's AC-3/AC-4 sections are history of the design as first
shipped, not a case for keeping the sweep running.

## Addendum: the pipeline is gone, and this file is now history

The sweep could be retired because, while both scheduled tasks were disabled, every PR that
merged was merged by the GitHub server through native auto-merge and none by a sweep. The
deletion followed: `auto-merge-sweep.ps1`,
`auto-merge-sweep-run.ps1`, `auto-merge-sweep-status.ps1`, `merge-pr.ps1`,
`register-auto-merge-sweep-task.ps1`, `register-verify-witness-task.ps1`,
`verify-witness-sweep.ps1`, their tests and `fake-gh` shims, and the two documents
`auto-merge-sweep.md` and `verify-witness-sweep.md` were deleted from the repository, and both
scheduled tasks were unregistered from the machine so its state matches the code.

**The rollback path:** while the scripts were merely disabled, rollback was one
`Enable-ScheduledTask` call. It is not that any more. If native auto-merge ever proves
insufficient, the rollback is **`git revert` of the decommission squash commit** on `main` — that
single commit carries every deletion and every doctrine edit together, so reverting it restores
the scripts, their tests, their docs and the doctrine that referred to them in one consistent
step; the two scheduled tasks would then need re-registering by running
`scripts/register-auto-merge-sweep-task.ps1` and `scripts/register-verify-witness-task.ps1` from
the restored tree.

Everything above this addendum — AC-3, AC-4, "What this means for server-side merging", and the
two earlier addenda — is the record of how the decision was reached. None of it describes a live mechanism.
The live mechanism is one sentence: the worker runs `gh pr merge <N> --auto --squash` when it
opens the PR, and GitHub merges it when every required status check on the PR's current head is
green.
