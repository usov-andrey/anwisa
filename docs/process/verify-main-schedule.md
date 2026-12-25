# verify-main sweep — on every push to `main`, with a 12-hour backstop

Model dispatcher session references below are historical. Sortie on the owner's Mac
selects tasks and launches sessions, one process per repository (`scripts/anwisa/mac/README.md`).
The older factory launcher was deleted, together with its claim/coordination, lease and
identity code (see tag `anwisa-2.x-final`).

Not required reading (same rule as `docs/process/native-auto-merge.md`,
`docs/local-ci.md` — skill dev-process, `AGENTS.md`
Documentation Discipline).

Renamed from `verify-main-hourly.md`: the interval is no longer hourly, so the
old filename stopped matching its own content. The commit-status context the workflow
publishes, `verify-main-hourly`, is unchanged by this rename — it is an API string read by
`verify-main-status-check.ps1` and the workflow's own guard step, not a filename, (Historical reference: tag `anwisa-2.x-final`.)
and renaming it is out of this issue's scope.

## What it does

`.github/workflows/verify-main.yml` runs `scripts/verify.ps1` against `main`'s own tip, to
catch a class of breakage the per-PR `verify` job structurally cannot see: two PRs that are
each fine on their own diff but conflict once merged together (only visible in the merged
result, not in any single PR's diff).

## History: disabled, then re-enabled at a wider interval

A full run against `main`'s tip, scheduled every hour on a single-slot runner lane, occupied
that lane almost entirely, so gate jobs for ready PRs, each worth seconds, sat queued behind
it. The schedule was disabled.

The per-PR `verify` run had meanwhile become scoped to the PR's diff. The sweep against
`main`'s tip never scopes: `Get-VerifyAutoScope` deliberately does not narrow when `HEAD`
equals the merge-base against `origin/main` — that is what makes it able to catch merge-only
breakage at all, not a bug to fix — so it kept paying the full, now disproportionate, cost.

Two conditions were set for turning the schedule back on: an unchanged-tip guard step
(below) and a reader for the published status. The guard alone is not enough: it only makes an
*idle* cycle free, and on a working day `main` moves in nearly every hour, so a bare hourly
schedule would still return most of the original problem. The interval was widened as well:
the guard makes an unchanged tip free regardless of interval, and widening cuts how often a
*changed* tip pays the full cost.

## Detection delay accepted

The failure mode `verify-main` exists to catch — a breakage from two PRs interacting, only
visible in the merged result and invisible in either PR's own diff — is caught on the next
push-triggered run, with the 12-hour schedule as the backstop, and `verify-daily.yml` runs the
full suite daily. Between two runs, that class of breakage is caught only by the next full
`verify.ps1` run on some PR whose diff happens to touch the affected area. Accepted, not solved.

## Conditions that were required before re-enabling (both closed)

1. **The run must not fire against an unchanged `main` tip.** Implemented in
   `.github/workflows/verify-main.yml`: a guard step reads the latest
   `verify-main-hourly` status for the current tip. Only `success` proves this exact commit was
   checked; the workflow cancels that no-op run so Actions does not show it as another
   successful check. A `failure`, `error`, `pending`, or missing status runs verification, with
   failed status explicitly retried. No second "last checked SHA" store is needed; the
   published status remains the source of truth.
2. **The published status has a reader** — the `verify-main-hourly` status this workflow publishes has a
   reader, `verify-main-status-check.ps1`, called from the dispatcher's Digest step. (Historical reference: tag `anwisa-2.x-final`.)

## Current state

`cron: "0 */12 * * *"` in `.github/workflows/verify-main.yml` is the backstop; every push to
`main` also triggers a run (see "No timer, no cancellation" below). The schedule is 12 hours
rather than shorter because `verify-daily.yml` runs the whole un-narrowed suite against
`main`'s tip every day, this job protects no merge, and the unchanged-tip guard already skips
most cycles. `verify-main-status-check.ps1`'s `-StaleAfterHours` default is twice the (Historical reference: tag `anwisa-2.x-final`.)
interval. The workflow is **`active`**.

- **A hard job ceiling.** The workflow has a `timeout-minutes` ceiling, so even a genuinely
  stuck run releases the runner without a human noticing and cancelling it.
- **The constraint "heavy scheduled tasks must not share a runner with PR gates" is
  satisfied structurally, not by policy.** `pr-gates.yml`'s jobs run on runners carrying the
  `gates` label, and the heavy workflows on runners carrying disjoint labels (renamed from the
  GitHub-default `[self-hosted, linux]`, see below). Disjoint labels cannot land on the same
  runner process (`.github/workflows/pr-gates.yml`'s own header, the section on the `gates`
  lane), so a `verify-main` run cannot queue a PR's cheap `pr-gates` checks behind it,
  regardless of timing — provided every runner is registered as the next bullet requires.
- **The disjoint-label guarantee must survive pooling.** Runners shared between projects, so
  that an idle project's capacity isn't wasted, must keep their lane labels. A runner registered
  with the full default label set plus `gates` takes both lanes, so the light `gates`-labelled
  jobs this section is about can again land on the same runner as a heavy run and queue FIFO
  behind it. The rule: register every runner with `--no-default-labels` and one lane label —
  the `runs-on` label of the workflows it serves (`verify`, `expedite`, `verify-main` or
  `gates`) — so no runner carries two lane labels.

**One full run per host.** A second runner for full, unscoped `verify.ps1` runs on the *same*
host was evaluated and rejected ("Verify lane stays at one slot"): one full run already
saturates a host's CPU, so a second concurrent run there would only split the same core budget
rather than add real parallelism. That reasoning is per host — a second, separately-resourced
host gives a lane a second, non-competing slot.

`verify-main-status-check.ps1` reads the workflow's live state on every dispatcher Digest tick (Historical reference: tag `anwisa-2.x-final`.)
and flags it loudly if it is ever anything other than `active`, so a future accidental disable
does not go unnoticed.

## Range narrowing

A tip that HAD moved used to pay the full, unscoped `scripts/verify.ps1` run regardless of
interval — the unchanged-tip guard only makes an *idle* cycle free. A "diff against main's own
tip" is structurally empty by `Get-VerifyAutoScope`'s own design (HEAD == merge-base(origin/main)
here, always), so narrowing needed a different base, not new machinery.

`.github/workflows/verify-main.yml`'s "find last green tip" step walks back through `HEAD`'s
ancestry for the newest commit that already carries a `success` `verify-main-hourly` status
(the same marker `publish-ci-status.ps1` already publishes and the unchanged-tip guard already
reads — no new state store), and passes it to `scripts/verify.ps1`'s `-AutoScopeBaseRef` when
found. `Get-VerifyAutoScope` diffs against THAT commit instead of `origin/main` for this one
call; since it is an ancestor of `HEAD`, not `HEAD` itself, the HEAD==merge-base guard never
fires and the run narrows to the union of paths changed in `last-green..tip` — the same
evidence-based selection a PR's own scoped run already uses. This is a new, explicit parameter
forwarded to `Get-VerifyAutoScope`'s existing `-BaseRef`, never a relaxation of the guard
itself — every other caller (`.github/workflows/verify.yml`'s thin invocation,
`scripts/verify-incremental.ps1`, a bare local run) passes nothing and keeps diffing against
`origin/main`, guard included, unchanged.

**Empty range:** a genuinely idle tip never reaches the "find last green tip" step at all,
because the unchanged-tip guard step above it already skips the whole job. The "moved but
fully covered by a recent green tip" shape cannot occur either: a green status on the current
tip is exactly what makes the guard skip the run.

**What narrowing buys.** On a busy `main`, many PRs touching `scripts/**` merge inside one
`last-green..tip` window, so the union diff stays wide: an hour-wide range narrows to roughly
half the suite, not to a small fraction. Narrowing helps most when merges touch few areas.

## Range narrowing and the interval

Narrowing does not make a short interval free. Each run of a changed tip still costs a large
share of a full run, so going back to hourly would raise this workflow's occupancy of its
runner rather than hold it steady. The interval is a trade-off between detection delay and
runner occupancy, which the narrowing mechanism itself cannot settle; the decision is to keep
the wide schedule as a backstop and to trigger runs on push instead (below).

## What "unnarrowed automatic run" now means

Before range narrowing, `verify-main` was the only automatic mechanism in this repository
guaranteed to run the complete, unnarrowed `scripts/tests` suite — a property the retired model
dispatcher role and `verify-main-status-check.ps1` both stated as a contract. Range narrowing (Historical reference: tag `anwisa-2.x-final`.)
applies on every changed tip, so that property no longer holds: a changed-tip run covers only
the `last-green..tip` union, never the full suite, unless no prior green tip can be found in
the lookup window. `verify-main-status-check.ps1` still reports `active` + green exactly as (Historical reference: tag `anwisa-2.x-final`.)
before, because "active" and "green" are still true statements about the narrowed run — they
were never a claim about scope. The full-suite guarantee moved to "Daily full unscoped run"
below.

## Weekly full unscoped run (retired)

`verify-weekly.yml` (Sunday 03:00 UTC, `verify-weekly-full` status) was subsumed by
`verify-daily.yml` below and removed: it duplicated the daily run and failed every
week with a 403. The complete-run guarantee now rests on the daily workflow alone.

## Daily full unscoped run

The PR-time `verify` run tiers
itself to `scripts/test-layers.json`'s `pr` layer and defers the rest (`scope=tiered`);
that deferral is only honest if the deferred files run somewhere within a day, against `main`'s
own tip — "marks `main` red on failure". `.github/workflows/verify-daily.yml` is that
run: the whole suite, no narrowing of any kind, once a day (`cron: "0 2 * * *"`), publishing a `verify-daily-full` commit status against `main`'s own tip via
`scripts/publish-ci-status.ps1` and failing its own Actions run on red.

Read back by the same `verify-main-status-check.ps1` that already reads the hourly (Historical reference: tag `anwisa-2.x-final`.)
context (`-Context`/`-WorkflowFile` are parameters there, not hardcoded literals): call it with `-Context "verify-daily-full"
-WorkflowFile "verify-daily.yml" -StaleAfterHours 48` (twice the 24-hour daily interval, the
same "twice the cron interval" margin the hourly call uses). That call
is wired into the dispatcher's Digest step's sentry checks (`the retired model dispatcher role`).
Until it was, `verify-daily-full` was published every day and read by nothing, so a
detection window that exists on paper created no actual detection — the precondition
for moving real files into the daily layer.

## Push-triggered runs replaced a minimum interval

Hourly push-triggered runs kept one of the PR `verify` runners busy with `main` almost all the
time, so PRs waited for `verify`. A minimum interval between push-triggered runs was tried first
and superseded by the next section: it traded a longer delay before a red `main` is seen for
less runner time, and its sleeping debounce job held a runner while it waited.

## No timer, no cancellation, own runner, fast re-check of a red main

`verify-main.yml` runs on every push to `main` itself; `verify-main-debounce.yml`,
`-Action Throttle` and `minIntervalMinutes` are gone, so no job waits on a runner for time to
pass. `concurrency: verify-main` has `cancel-in-progress: false`: one running verify and at
most one pending, the newest push replaces only the pending one; the 12-hour `schedule` run
cannot cancel a running verify. The job runs on the `verify-main` runner label (a runner chosen
by CPU load, not a PR `verify` runner). When the latest verdict is red, the first step runs only
the failed test files of that run (`scripts/main-fast-recheck.ps1`, from the `verify-main-log`
artifact) and, if they pass, publishes the green `verify-main-hourly` status that releases the
red-main merge hold before the normal scoped verify. A failed item that is not a test file
skips the fast path.

## Findings go to the run log and the job summary

This repository accepts no automatically filed issues or automated report comments on issues
(ADR-014, amendment of 2026-12-25). `verify-main.yml` and `verify-daily.yml` therefore file
nothing: their findings are
printed by `scripts/verify-findings-report.ps1`, which makes no GitHub call, to the run log and
to the job summary (`$GITHUB_STEP_SUMMARY`):

- a non-code finding (a `NONCODE-FINDING:` line: a date check, the run-time budget) and a test
  that failed and then passed on the re-run of the same sha, each also as a `::warning::`
  annotation, since the run stays green;
- on a red run, the failed items, or `unidentified failure` when the log names none (a verify
  killed by its step limit).

The report step makes no GitHub call and runs before the status steps with
`continue-on-error`, so it never decides a status. `verify-main.yml` publishes the
`verify-main-hourly` status and `verify-daily.yml` the `verify-daily-full` status under their own
unchanged conditions, also when the report itself fails: a failed report no longer skips a red
daily's failure status, as a failed filing step could. The weekly `verify-profile-weekly.yml`
and `verify-frequency-audit-weekly.yml` write their reports to the job summary too. A consumer
repository's own workflows still file into
that repository (`scripts/onboard/game-main-red.steps.yml`); the intake
(`scripts/lib/issue-intake.ps1`) refuses only the supplier named in `.anwisa/factory.json`.

## Scheduled sweeps share the `verify-main` lane

GitHub can delay a scheduled cron by hours, so the daily run can start inside the working day.
On the `verify` label the long daily run would take one of the PR `verify` runners, and a PR
`verify` run created after it would wait behind it. `verify-daily.yml`,
`verify-frequency-audit-weekly.yml` and `verify-profile-weekly.yml` therefore run on
`verify-main`, so the `verify` runners serve PR checks only. The cost moves to the
`verify-main` runner: a push-triggered `verify-main` can wait behind the daily run, delaying a
red-main verdict by up to the daily run's length. While main is red, the red-main merge hold
(`scripts/pr-overlap-gate.ps1`) keeps non-fix PRs unmerged until the delayed `verify-main`
run releases it, so merges can wait up to the daily run's length too. Since issue 4058 the
daily's main lane runs as five shard jobs (`scripts/test-lanes.json`), which the one
`verify-main` runner takes one at a time, so a queued push-triggered run waits behind one shard,
not behind the whole daily; the template lane's eight shards, one file each, run on `probe`.
`public-ci-workflows.tests.ps1` fails when a workflow
with no `pull_request` trigger requests `verify` or the GitHub default labels the `verify`
runners also carry.
