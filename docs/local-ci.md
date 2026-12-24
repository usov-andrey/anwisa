# Local CI

**Rows 5-7 below describe deleted scripts.** `scripts/review-
independence-check.ps1` and `scripts/review-independence-gate-touch-check.ps1` were removed
when the independent-reviewer process they guarded at the time was retired. That process is
history; the reviewer App's current role in a merge is described in
[`docs/process/review-policy.md`](process/review-policy.md).
Kept below as history, same as the rest of this document's already-deleted-workflow record —
not a live gate list.

**This is partly stale — corrected here rather than left to mislead.** GitHub
Actions was unused from 2026-08-14 (when the three workflow files this document
describes were deleted) through 2026-08-22, when a self-hosted runner was stood back up and
`.github/workflows/verify.yml` added — that workflow's conclusion is now the
**authoritative** verify. `pr-hygiene.yml`
and `review-independence.yml` are still gone; only `verify.yml` came back, and it runs
`verify.ps1` wholesale rather than any of the individual jobs the table below describes. **No
check-run from the table below appears on a PR, and none of *those specific jobs* are coming
back**; the table stays a record of what they did, kept because the local equivalents in the
second table are matched against it. The workflow files themselves are readable in git history.

After those workflows were deleted, the merge gate became `verify` in GitHub Actions on the
self-hosted runner: the worker armed native auto-merge (`gh pr merge <N> --auto --squash`) and
GitHub merged when that context went green. The current required checks, including the
reviewer App's `anwisa/review-required`, are described in
[`docs/process/review-policy.md`](process/review-policy.md).
The text gates alongside `verify` (`linked-issue`, `pr-overlap`, `rule-answer-check`) plus `gate-removal-notice` publish from
`.github/workflows/pr-gates.yml`. Earlier, those gates lived in `scripts/merge-pr.ps1`
 and ran on the merging machine — that script is deleted. There is no local pre-push
hook any more either (2026-08-28 — `.githooks/pre-push` removed); a worker may still
run `verify.ps1`/`verify-incremental.ps1` by hand before pushing (recommended practice, not
a gate, `docs/roles/worker.md` Step 3). Local CI below is a separate,
older mechanism: it publishes commit statuses on demand and is not what gates a merge.

This document is **not required reading** (AGENTS.md's Required Reading Order points at role
references, none of which link here) - same rule as `worklogs/`, `reviews/`,
`proposals/` (skill dev-process, Documentation Discipline).

Local CI does not reimplement any gate's logic. Every gate already exists as a PowerShell
script; this project only adds the scaffolding that runs those scripts locally and publishes
their result to the PR the same way CI used to - via commit **statuses**
(`scripts/publish-ci-status.ps1`), not the Checks API. The two are different GitHub API objects
that both render in a PR's "checks" list, but are not interchangeable - see the "what does not
reproduce 1:1" column below for what that swap costs, gate by gate.

The classic commit Status a gate's own "publish verdict" step writes via
`scripts/publish-ci-status.ps1` (its `-Context`, i.e. StatusContext) is what branch protection
actually reads at merge time - `gh pr checks` and the Checks-API rollup shown on a PR's page are
**not** the source of truth: they list every CheckRun/Status attempt across every triggering
event with no indication of which one branch protection consulted, and can show a same-named
gate's real verdict sitting next to a stale or no-op'd twin (see
`.github/workflows/pr-gates.yml`'s own "Phantom twins" and "Two-suite race" header sections for two
worked examples of that gap in practice).

## AC-1: the seven check-runs, as they existed in the deleted workflows

Read directly from `.github/workflows/verify.yml`, `pr-hygiene.yml`, and
`review-independence.yml` while those files still existed - not paraphrased from memory. The
files are deleted now; the last version of each is in git history.

| # | Check-run name(s) in the PR | Workflow file / job id | Runner | Preparation steps (exact, from the yml) |
|---|---|---|---|---|
| 1 | `verify` | `verify.yml` / `verify` | `windows-latest` | `actions/checkout@v5` (`fetch-depth: 0`) -> bash step "did scripts/\*\* change - decide whether queue checks are needed" (decides `-SkipInfraTests`) -> `CompeyDev/setup-rokit@v0.2.1` ("Rokit and tools from rokit.toml") -> `.\scripts\verify.ps1` (or `-SkipInfraTests`) -> a second `.\scripts\verify.ps1 -SkipInfraTests` run against a deliberately broken canary file ("verify can go red"), expected to fail |
| 2 | `linked-issue` | `pr-hygiene.yml` / `linked-issue` | `ubuntu-latest` | No checkout step at all - reads `github.event.pull_request.body`/`.labels` straight from the event payload via `env:`, then an inline bash step ("PR references an issue") greps for a `no-issue` label or a `close[sd]?/fix(e[sd])?/resolve[sd]?` + `#N` keyword |
| 3 | `roadmap-link` | `pr-hygiene.yml` / `roadmap-link` | `ubuntu-latest`, `permissions: contents: read, issues: read` | Checks the closed issues' roadmap links. New tasks inherit their source's open milestone; never use closed milestones. Missing or closed source milestones are logged for controller assignment. The legacy no-roadmap exemption applies only to issues created before 2026-11-04T00:00:00Z. |
| 4 | `pr-overlap-workflow` (implicit job check, always green) + `pr-overlap` (explicitly published) | `pr-hygiene.yml` / job id `pr-overlap`, displayed name `pr-overlap-workflow` | `ubuntu-latest`, `permissions: contents: read, pull-requests: read, checks: write` | `actions/checkout@v5` pinned to `ref: ${{ github.event.pull_request.base.sha }}` (deliberately base, not head - see the job's own SECURITY comment) -> pwsh step running `./scripts/pr-overlap-check.ps1 -Repo ${{ github.repository }}` (guarded by a `Test-Path` no-op before the script exists on `main`) |
| 5 | `review-independence-workflow` (implicit job check, always green) + `independent-approve` (explicitly published) | `review-independence.yml` / job id `independent-approve`, displayed name `review-independence-workflow` | `ubuntu-latest` | `actions/checkout@v5` pinned to `ref: ${{ github.event.pull_request.head.sha }}` -> pwsh step running `./scripts/review-independence-check.ps1 -PRNumber ... -Repo ...` -> pwsh step publishing via `./scripts/publish-independent-approve-check.ps1 -Conclusion ... -Title ... -Summary ...` |
| 6 | `review-independence-gate-touch-workflow` (implicit job check, always green) + `gate-self-touch-notice` (explicitly published) | `review-independence.yml` / job id `gate-self-touch-notice`, displayed name `review-independence-gate-touch-workflow` | `ubuntu-latest` | Same shape as row 5: `actions/checkout@v5` pinned to PR head -> `./scripts/review-independence-gate-touch-check.ps1 -PRNumber ... -Repo ...` -> published via `./scripts/publish-independent-approve-check.ps1 ... -Name 'gate-self-touch-notice'` |
| 7 | `review-independence-ac4-mutation-proof` | `review-independence.yml` / job id `ac4-mutation-proof` | `windows-latest`, `workflow_dispatch` only (`if: github.event_name == 'workflow_dispatch'`) | `actions/checkout@v5` -> optional step that ephemerally strips the AC-4 guard from the checked-out copy only (`mutate_ac4=true`) -> `pwsh -NoProfile -File scripts/tests/review-independence.tests.ps1`, exit code propagated unmodified |

## AC-2: local equivalents, and what does not reproduce 1:1

| # | Local equivalent | Status | What does NOT reproduce 1:1 locally |
|---|---|---|---|
| 1 | `scripts/verify.ps1` (unchanged) | Already exists on `main` | Uses the runner-provided toolchain. The CI-only "verify can go red" canary sub-step is CI's own self-test that `verify.ps1` can return non-zero at all - it is proof that CI's *own* invocation of `verify.ps1` isn't lying, not a property of the code under test, and local-ci does not re-run it: that canary has already been proven (WORKLOG 03.08.2026) and re-proving it on every local run would only slow local-ci down for no new information. |
| 2 | `scripts/linked-issue-check.ps1` | **Not available on `main` yet - lands with a later PR.** Not silently skipped: until that PR merges, gate 2 has no local equivalent to wire into `local-ci-run.ps1`'s `-Gates` table at all. | N/A until that PR merges. |
| 3 | `roadmap-link-check.ps1` (removed) | **Not available on `main` yet - lands with the same later PR.** Same as row 2. | N/A until that PR merges. |
| 4 | `scripts/pr-overlap-gate.ps1 -PRNumber <n> -Repo <owner/repo>` | **The script this row originally named, `scripts/pr-overlap-check.ps1`, was deleted** — the deletion of the workflow files removed the workflow job that was its only caller, and its comparison algorithm had already been ported to `scripts/pr-overlap-gate.ps1`, which `scripts/merge-pr.ps1` called until that script was deleted; it now runs as the
`pr-overlap` job in `.github/workflows/pr-gates.yml`. The gate below is per-PR and console-only: it has no Checks-API half to publish, so the "what does not reproduce 1:1" column is now a description of what CI used to do, not of a live alternative. | CI swept and republished `pr-overlap` for every currently open PR on `pull_request` events (opened/edited/reopened/synchronize/closed/labeled/unlabeled) via the Checks API, from a checkout pinned to the PR's base SHA. local-ci instead runs on-demand (whenever `local-ci-run.ps1` is invoked for a given PR) and publishes via the commit **Statuses** API, not Checks - a Status has no `checks: write` permission story and no "base vs head checkout" concept the way a Checks-API run does; it is simply POSTed against whatever `-Sha` the caller passes. The two API objects both show up in a PR's checks list in GitHub's UI, but a Status cannot be looked up/updated-in-place by id the way `publish-independent-approve-check.ps1` did for a Checks-API run (that file was deleted too, for the same "no caller left" reason) - `publish-ci-status.ps1` always POSTs a new Status entry; GitHub itself collapses same-context Statuses on a SHA to "most recent wins" for display, but the full history remains queryable, unlike a Checks run's PATCH-in-place semantics. |
| 5 | `scripts/review-independence-check.ps1 -PRNumber <n> -Repo <owner/repo>` (exit 0 = independent approve exists, 1 = not yet, 2 = infra error) | Already exists on `main`, unmodified, called as a subprocess | Same Checks-vs-Statuses gap as row 4. CI additionally reacts live to `pull_request_review` events (a review landing re-triggers the check within seconds); local-ci has no equivalent trigger - it only recomputes when someone runs `local-ci-run.ps1` again, so a status can go stale the moment a review is posted until the next manual run (see AC-6 below). |
| 6 | `scripts/review-independence-gate-touch-check.ps1 -PRNumber <n> -Repo <owner/repo>` | Already exists on `main`, unmodified, called as a subprocess | Same Checks-vs-Statuses gap and same "no live `pull_request_review`/`edited` trigger" gap as row 5. |
| 7 | None - out of scope for local-ci by nature | Not wired into `local-ci-run.ps1` at all, on purpose | `ac4-mutation-proof` is a meta-proof ABOUT the review-independence gate's own Pester coverage (it deliberately mutates a checked-out copy of `review-independence-check.ps1` to prove the test suite catches the mutation), not a verdict about any specific PR's mergeability. It has no "did PR #N pass" shape to publish as a commit status at all - running `scripts/tests/review-independence.tests.ps1` (which `scripts/verify.ps1`/`scripts/tests/run-tests.ps1` already do on every local run) is the closest local equivalent for the ordinary, non-mutated half of it; the mutation half stays a manual `workflow_dispatch`-only exercise, same as in CI. |

## Context-name convention

`local-ci-run.ps1`'s `-Gates` table entries carry a `Name` that is published verbatim as the
commit status's `-Context`. The convention this project uses: prefix with `local-ci/`, e.g.
`local-ci/verify`, `local-ci/linked-issue`, `local-ci/pr-overlap` - so a reader of the PR's
checks list can tell at a glance that local-ci produced a given entry. The prefix originally
separated local-ci from GitHub Actions; Actions is gone, so today a `local-ci/` status is
the only kind of entry a PR here can have at all.

## AC-6: if the owner's machine is off, there is simply no CI

If nobody runs `local-ci-run.ps1` for a PR, no commit statuses get published or refreshed for
it - the PR's checks list shows whatever the last run happened to publish, growing staler with
every new commit that lands without a fresh run. **This is documented behavior, not a defect.**
There is no daemon, no scheduled trigger, no watcher - local-ci only ever runs when explicitly
invoked, same as any other script in this repo (skill dev-process 1.4 governs missing
*tools*, not missing *invocations* - a script that isn't run isn't a broken script).

## Part B (out of scope here)

Wiring `local-ci-run.ps1`'s `-Gates` parameter to the real gate list (that list is now
`.github/workflows/pr-gates.yml`'s job names plus `verify`, not the deleted `merge-pr.ps1`'s
internal list) is separate future work, starting only after the PR that adds
them merges - two of those gates (`linked-issue-check.ps1`, `roadmap-link-check.ps1`) do not
exist on `main` until then, and hardcoding a partial gate list
here now would be exactly the forbidden "second implementation of a gate's logic".
Until Part B lands, callers (including `local-ci-run.ps1`'s own tests) build their own `-Gates`
table by hand.
