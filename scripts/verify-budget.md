# verify.ps1 run budget

## Provenance

Anwisa's harness once carried an inherited timing file. It was deleted when the game layer was
stripped out (correctly — it described a pipeline anwisa does not run: a game tier, an
editor-divergence check, none of which exist here). Nothing replaced it: `verify.ps1` prints
`[timing] stage=... seconds=...` for every stage and a `stage=TOTAL` line for the whole run,
and `scripts/tests/verify-speed.tests.ps1` pins that the *lines exist* — but
nothing compared the number they carry to anything. A regression was therefore invisible by
construction: the run could double in time and every check would still stay green, and a
slowdown that only a person notices is found late, if at all.

This file is anwisa's own replacement — measured on anwisa's own surface — plus the comparison `scripts/lib/verify-budget.ps1` reads out of it.

## Recorded baseline

The first baseline was a local measurement; the current numbers are CI medians (see
"Machine-readable budget" and "Revision policy" below).

- **Measurement date:** the first baseline was recorded on 2026-08-29; each revision records
  its own window in the commit that moves the number.
- **Machine:** the current numbers come from the self-hosted Linux CI runners that run
  `verify`, so a threshold is compared against the same hardware it fires on. The first
  baseline came from a contended developer machine, deliberately: real `verify.ps1` runs happen
  under contention, and a baseline measured under it already carries some of that noise (see
  "Why a flat multiplier" below).
- **Surface:**
  - the top-level gate stages of `scripts/gates.json`'s `verify-stage` tier (confirmed by
    `scripts/verify-stage-id-map-check.ps1`'s own `Invoke-Step` count), one per-stage line each
    below;
  - the infrastructure test files under `scripts/tests/*.tests.ps1`, counted by the run's
    `[verify-coverage]` line. The surface keeps growing, which is why the revision policy below
    exists.

## Machine-readable budget

`scripts/lib/verify-budget.ps1` parses exactly this block (regex on the `key=value` lines,
not the markdown around it) — keep the lines below in this shape; do not rename the
keys or drop the fenced block without updating that file's own parser in the same change.

```
verify_budget_total_seconds=2169
verify_budget_multiplier=3
verify_budget_stage_multiplier=2
verify_budget_stage_grace_seconds=30
verify_profile_supplier_execution_median_seconds=750
```

`verify_budget_total_seconds` is the median of `[timing] stage=TOTAL` over recent completed
`verify-main` runs on CI. A median, not the latest or the fastest run, because a single run on
a shared runner can be far slower or faster than usual for reasons that have nothing to do
with the code.

`verify_profile_supplier_execution_median_seconds` is the weekly job-level ceiling
for the configured supplier. The weekly profiler compares it with the median CI job
duration from job start to completion. See the week-50 revision under Revision policy.

### Per-stage budget

`stage=<id> seconds=<median>` — one line for each stage of the `verify-stage` tier from
`scripts/gates.json`. The numbers are medians over recent successful runs of the `verify` job on
CI, collected by `scripts/verify-profile.ps1` from the `[timing] stage=` lines in those runs'
logs, not measured by hand on a local machine: a per-stage threshold must be compared against
the same hardware it will fire on.

A stage added to `gates.json` together with its budget has no successful CI runs yet. Its
number is then taken from a single `[timing] stage=<id>` line of a verify run (CI where one
exists, otherwise a local run in the task worktree), and it is recomputed as a median once
enough successful CI runs accumulate — an ordinary revision, not a blocker.

```
stage=required-reading seconds=0.07
stage=links seconds=0.37
stage=ci-history-check seconds=0.10
stage=exec-bit-check seconds=0.68
stage=verify-stage-id-map-check seconds=0.82
stage=declared-paths-check seconds=1.09
stage=workflow-timeout-check seconds=0.74
stage=label-dictionary-check seconds=7.44
stage=link-check seconds=4.14
stage=function-duplication-check seconds=1.94
stage=brief-background-ban-check seconds=0.46
stage=pin-reachability-check seconds=2.22
stage=mojibake seconds=17.2
stage=ps1-bom-check seconds=2.78
stage=windows-only-calls-check seconds=2.22
stage=comment-language seconds=6.62
stage=standalone-docs seconds=3.00
stage=operational-project-name-check seconds=0.75
stage=publish-scan seconds=2.04
stage=factory-version-chain-sync-check seconds=0.41
stage=worklog-format-check seconds=0.76
stage=context-size seconds=0.94
stage=infra-tests seconds=2173.94
```

**Timeout ordering for `infra-tests`.** Its per-stage threshold (see "Per-stage threshold"
below) must stay **below** the hard
`$InfraTestsTimeoutSeconds` of `verify.ps1`, and that timeout must stay below the `verify.yml`
job limit. Otherwise a slow run is force-terminated before the budget can report it: the job
ends `cancelled`, the `[budget-stage] ... EXCEEDED` line never appears, and the overrun is
indistinguishable from a manual cancellation. When the `infra-tests` baseline is revised, the
timeout is checked against the new threshold in the same change.

The `TOTAL` threshold may sit above the job limit: on CI, exceeding `TOTAL` is then reachable
only if the job is not cut off first, and `infra-tests` is cut off earlier by its own timeout.

One `verify.ps1` stage is intentionally not recorded here and never will be: `verify.ps1` adds
it to its id map itself, because its name cannot appear in repository files
(`verifyStagePatternExemptions` in `scripts/gates.json` explains the rule in full).
`scripts/tests/verify-budget.tests.ps1` checks coverage against the list from `gates.json`, so
the exception does not create a hole: a new gate without a budget entry turns verify red.

Per-file `scripts/tests/*.tests.ps1` timings, which `verify.ps1` also prints, are not
recorded here: they are a breakdown **inside** the `infra-tests` stage, and a separate budget for each file
would count the same slowdown a hundred times.

`Get-VerifyBudget` reports an error when a required budget record is missing or invalid.

## Threshold rule (AC-2)

`scripts/verify.ps1` computes `threshold = verify_budget_total_seconds * verify_budget_multiplier`
and compares the run's own `stage=TOTAL` against it, printing one line either way:

```
[budget] baseline=1655.00 threshold=4965.00 actual=1802.30 status=OK margin=0.36x
[budget] baseline=1655.00 threshold=4965.00 actual=5100.40 status=EXCEEDED margin=1.03x
```

`status=EXCEEDED` on `TOTAL` is a non-code finding: `verify.ps1` prints it as a
`NONCODE-FINDING: budget-total` line, `scripts/verify-findings-report.ps1` prints it to the
`verify-main` run log and job summary (a consumer repository's own workflow files it as a task
with `scripts/non-code-findings-to-issue.ps1`; anwisa accepts no automatically filed issues,
ADR-014), and it never reaches the failure list that drives a red `main` — a slow host is not a
code verdict. `margin` is `actual / threshold`, so a passing run always reads as a fraction
below 1.0 and an exceeding one as a value above 1.0 — readable without doing the division by
hand.

## Per-stage threshold

A flat ceiling on `TOTAL` does not see a single stage going bad: a gate that grows from 30 s to
300 s barely moves a `TOTAL` measured in tens of minutes, so a run can grow many times over
while a ×3 `TOTAL` budget stays green. So each stage has its own ceiling:

```
[budget-stage] stage=mojibake baseline=17.20 threshold=34.40 actual=19.80 status=OK
[budget-stage] stage=mojibake baseline=17.20 threshold=34.40 actual=120.50 status=EXCEEDED
```


`status=EXCEEDED` is a **warning, not a failure**: the line is printed in yellow,
a `::warning::` annotation is added on CI, and at the end of the run there is a "PER-STAGE BUDGET
WARNINGS" list. The stage verdict is decided only by its exit code. For why, see the section
"Exceeding is a warning, not red" below.

A stage counts as exceeded only when **both** conditions hold:

1. `actual > baseline * verify_budget_stage_multiplier` (×2), and
2. `actual - baseline > verify_budget_stage_grace_seconds` (30 s).

The second condition is not over-caution. Half of the recorded stages fit in single-digit seconds, and
`required-reading` in 0.07 s; at such numbers scheduler noise regularly doubles the time, and a
gate on a multiplier alone would go red almost every morning. That is exactly the scenario the
"Why a flat multiplier" section below warns about: a gate that goes red on ordinary noise
gets disabled within a week. A threshold of 30 s of absolute growth makes the question meaningful — "has
the stage become noticeably longer by the wall clock", not "has the proportion shifted".

The same `verify_budget_stage_grace_seconds` is read by `scripts/verify-profile.ps1` when it decides
which weekly growth of a stage counts as a violation: the growth the weekly report calls a
violation and the growth a run warns about are one question, not two.

A per-stage number is revised by the same rule as the baseline (the "Revision policy" section
below), with one refinement: the numbers are taken from the latest weekly report of
`scripts/verify-profile.ps1` (the median over CI runs), not from a single local run.

## Exceeding is a warning, not red

A single wall-clock measurement cannot tell a real regression (reproduces) from a spike caused
by runner neighbours (does not reproduce) — both give the same number. A stage on a shared,
contended runner can exceed its threshold on one attempt and fit well inside it on the next
attempt of the same commit.

**Decision.** Neither a confirming retry (both measurements run under the same load) nor
CPU time (load dampens it but does not zero it) separates host load from a
regression on a single measurement. So a per-stage exceedance is a warning (`Resolve-VerifyBudgetStageResult`
in `scripts/lib/verify-budget.ps1`, the single place where this is decided), and real stage growth is caught
where it can be told apart from noise — across many runs: the weekly
`verify-profile-weekly.yml` compares `[timing]` medians against this same budget and writes the
report to its run log and job summary.

## Confirming retry before red — history, since removed

Before the warning rule above, a stage that exceeded its per-stage budget was run once more
right away, and the decision was made on the second measurement. It reduced false reds on the
contended `gates` lane but did not remove them: the retry is also wall-clock, and if the lane
stays contended across both consecutive measurements, both inflations coincide and the retry
proves nothing. More retries have the same flaw and only raise the cost of each false red. The
retry was removed once exceedances became warnings: it had nothing left to decide, and on a
loaded runner it only lengthened the run.

The retry was never run for `infra-tests` (a second full run does not fit inside the job
timeout) or for a stage that already failed on content (its exit code decides regardless of
timing).

**The budget does not measure itself.** The budget helpers are not separate `verify.ps1`
stages: they wrap the measurement of another stage, and `Invoke-Step` measures the whole
wrapped call with one stopwatch. Any overhead the wrapper adds lands in the `actual` of the
stage it wraps, not in a separate unbudgeted measurement.

## CPU time for network-free light-gates stages

**Why.** The confirming retry left recurring false reds on the shared `gates` lane, and a third
or Nth retry has the same flaw. Contention delays the moment the OS gives a process a CPU
slice; by itself that adds little CPU work. Wall-clock time counts both the waiting and the
work; CPU time counts mostly the work.

**Not unconditionally.** CPU time would hide a real regression in a stage that waits on the
network: a slower network call costs wall-clock time, not CPU time, so CPU time would turn a
false EXCEEDED into a false OK. CPU time is therefore used only for stages verified BY CODE
(`grep` for `gh api|issue|pr|run|repos`, `Invoke-RestMethod`, `Invoke-WebRequest`,
`Start-Process`, `Start-Job` — not by guesswork) to make no network calls.
`label-dictionary-check` calls `gh api` and stays on wall-clock time.

**`label-dictionary-check` stays open.** The same contention affects it, but neither remedy
fits: CPU time would be blind to a real network regression, and an absolute floor wide enough
to absorb contention would also absorb a real regression — there is no wall-clock number that
tells one from the other. Choosing a floor is a sizing decision with an accepted risk of a false
OK, not a code fix, and needs an explicit decision.

**The classification lives in `scripts/gates.json`, not in a separate list.** Each such stage
carries `"cpuTimeBudget": true` in its own `scripts/gates.json` entry — the same file where
`prGatesJob`/`pwsh7`/`scanUsage` already live for each gate. `Test-VerifyBudgetUsesCpuTime`
(`scripts/lib/verify-budget.ps1`) reads this field through the caching
`Get-VerifyBudgetGatesManifest`, not a separate hardcoded array — a second list would drift
from `gates.json`.

**CPU is measured on the stage's CHILD process, not on the verify.ps1 parent.** Each of these
stages runs its gate script as a separate child process `pwsh -File <gate>.ps1`; the parent
spends almost no CPU, so reading the parent's `TotalProcessorTime` would effectively switch
the budget off. `Invoke-VerifyBudgetedGateProcess` starts the child via
`[System.Diagnostics.Process]::Start()` (not via the `&` operator, which leaves no `Process`
object after completion) and after `WaitForExit()` reads `TotalProcessorTime` from that child.
`verify.ps1` calls this helper for every CPU-time stage, and `Invoke-VerifyBudgetedStageAttempt`
fails hard if a CPU stage did not call it (no number to compare) — the code itself prevents
this mistake from recurring silently.

**The wall-clock baselines stay valid as CPU budgets.** Under normal load a child process's CPU
time and wall-clock time for these stages are close (within the noise the recorded baselines
already carry), so the existing medians are not recomputed. CPU time is dampened by
contention, not immune to it: on a contended runner part of the scheduling delay still lands
in counted CPU time, and a stage can read about twice its uncontended baseline. That still fits,
because a stage is exceeded only when it is both over `baseline * 2` and more than 30 s over the
baseline — for small baselines the 30 s grace dominates. A real regression (a slower algorithm,
more files to scan) still consumes more CPU and still exceeds the threshold.

**Tests.** `scripts/tests/verify-budget.tests.ps1` covers both directions through a real child
process: a child that only sleeps stays far under the threshold even though its wall-clock time
alone would exceed it, and `scripts/tests/fixtures/verify-budget-cpu-work.ps1` run with three
times a live-measured baseline iteration count exceeds a threshold derived from that live
baseline, so the test does not depend on machine speed. A guard test greps the source of every
`cpuTimeBudget: true` stage for the same network/subprocess patterns and turns red on a match,
so a later PR cannot add a network call to one of them without moving it back to wall-clock
time.

## Why a flat multiplier, not per-machine numbers (AC-1/AC-2)

A ceiling measured on one machine gives false red on another. Two ways to avoid it were on the
table — normalize by something machine-independent, or pick a ceiling generous enough that
ordinary machine-to-machine and load-to-load variance never gets near it, only an actual
order-of-magnitude regression does. This file picks the second: **`verify_budget_multiplier=3`**.
The baseline itself carries contention noise, so a 3x multiplier on top of it is intentionally
wide, not tight. A run that is merely somewhat slower — a busier machine, a few more test
files, CI vs. a personal VM — stays inside 3x. A run that hangs, loops, or regresses by a
multiple of its baseline trips it. Normalizing by CPU count/clock instead would need calibrated
numbers from several machines; the flat multiplier needs none.

## Revision policy (AC-3)

The surface `verify.ps1` covers grows on purpose — every new gate, every new
`scripts/tests/*.tests.ps1` file — and `TOTAL` grows with it. That growth is not a
regression and must not be absorbed by silently loosening the multiplier whenever the budget
fires; that would turn this file into a number nobody trusts — and a gate pinned to today's
number gets disabled within a week.

A deliberate revision follows this shape, every time:

1. **Only after a real, examined overrun.** `status=EXCEEDED` fires first. Read
   `scripts/verify.ps1`'s own `[timing] stage=...` breakdown for the run — which stage grew,
   and why (a new gate, a new test file, a real slowdown in existing code). A revision is
   never the first response; it is the response *after* confirming the growth is deliberate
   and expected, not a bug to fix instead.
2. **Re-measure, don't guess.** Take the median of `[timing]` lines over recent CI runs (the
   latest weekly report of `scripts/verify-profile.ps1` for per-stage numbers) — not the
   exceeded run's own number, which may itself carry a one-off spike.
3. **Update this file's metadata together with the number** — measurement window, machine and
   surface all move together in the same commit as the number. A number with no matching
   date/surface is unreadable after a month.
4. **Check the timeout ordering** for `infra-tests` (above) whenever its baseline moves.
5. **Say why, in the PR/commit body** — one line naming the new gate(s) or test file(s) that
   grew the surface, or the specific slower step, so the revision reads as a deliberate
   response to a named change, not a number moved to make a gate stop complaining.
6. **The multiplier itself (`verify_budget_multiplier`) changes far more rarely than the
   baseline** — only if the accepted "generous, not per-machine" strategy above is itself
   revisited. Do not raise the multiplier merely because a single revision was inconvenient;
   that is the baseline's job, not the multiplier's.

### Week 50 weekly execution ceiling

The profile for 2026-12-07 to 2026-12-14 UTC (end exclusive) measured a 727-second median across
27 `verify (main)` jobs on self-hosted Linux CI. The previous week's median was
19.4 minutes. In five successful jobs sampled for stage timing, median
`infra-tests` time fell from 22.6 to 10.8 minutes. The 18 jobs created after the
interactive-submit coverage landed had a 712-second median. PR scope and host
load varied across both samples.

The required PR test selection includes `interactive-submit.tests.ps1` as an
invariant. On December 9 it gained two cases. One exercises a real 90-second
delay before a successful call and one checks that a hung call fails its own
case. The delayed call occupies a test slot for at least 90 seconds. The file's
median on the 18 subsequent jobs was 158.94 seconds. One successful job took
728 seconds, including 648.43 seconds in `infra-tests` and 149.80 seconds in
the interactive-submit suite. The job runs several test files in parallel, so
the job-level impact of the delay depends on when the other files finish.

The weekly ceiling moves from 720 to 750 seconds to retain that coverage with
23 seconds of headroom above the full-window median. The 30-second increase
leaves later weekly medians above 12.5 minutes actionable.

## Boundaries carried over from the original task

- `scripts/timings.md` is not restored — its numbers described a pipeline (game tier) that
  does not exist in anwisa any more.
- This gate is deliberately not tight enough to catch single-digit-percent noise — see "Why
  a flat multiplier" above. That is a design choice, not an oversight: a gate that reds on
  ordinary machine noise gets disabled within a week, which is worse than no gate at all.
