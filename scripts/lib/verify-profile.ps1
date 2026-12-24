# Weekly "verify profile" arithmetic: pure functions only.
#
# WHY A SEPARATE LIB. scripts/verify-profile.ps1 is the half that talks to the Actions API -
# it cannot be exercised without a network and a week of real runs behind it. Everything that
# turns those responses into numbers, deltas and threshold verdicts lives here instead, so
# scripts/tests/verify-profile.tests.ps1 can feed hand-built runs/jobs/log lines straight into
# it and assert the arithmetic. Same split, same reason, as scripts/lib/verify-budget.ps1's own
# header records for Get-VerifyBudget vs. Get-VerifyBudgetVerdict.
#
# WHAT THE AUDIT MEASURED, RESTATED AS DEFINITIONS (the audit's own "Facts" section):
#   queue      - job.started_at minus job.created_at. The wait before a runner picks the job
#                up. This is the number that grew to hours in the other target project this
#                mechanism also profiles while its execution barely moved, so the two are never
#                summed into one "duration".
#   execution  - job.completed_at minus job.started_at. Deliberately the WHOLE job, not the
#                one step that runs verify.ps1: the two repositories name that step
#                differently ("verify" here, "verify game and toolchain" there), and the
#                difference between them is checkout plus job setup, ~2% of the total. One
#                repo-neutral definition beats a per-repo step-name table that silently
#                reports nothing the day a step is renamed.
#   stale      - a run that was cancelled, or that a later run of the same workflow on the
#                same branch superseded by carrying a different head_sha (i.e. a new push
#                landed while this one was still queued). Runner time spent on an answer
#                nobody can use any more.
#
# Dot-sourced: . "$PSScriptRoot/lib/verify-profile.ps1"

# Normalizes -Repo into a flat list of slugs, splitting each element on ',' and trimming
# whitespace. Why this exists here rather than trusting the caller's array:
# `pwsh <file> -Repo a,b` from a bash `run:` step (as
# .github/workflows/verify-profile-weekly.yml does) never reaches PowerShell's own comma-to-
# array parsing - bash only splits on whitespace, so `[string[]]$Repo` receives ONE element,
# "a,b" in full, which then gets used as a single (invalid) repository slug. Splitting here
# makes `-Repo a,b` work the same way whether it arrives as one comma-joined string from bash
# or as a real two-element array from interactive PowerShell (an already-split array is just
# a no-op pass through the same split/trim, so double-splitting is impossible - there is
# nothing left to split on). Empty elements from stray commas ("a,", "a,,b", "a, b") are
# dropped rather than turned into a slug nothing can resolve.
function Get-VerifyProfileRepoSlugs {
    param([string[]]$Repo)
    if (-not $Repo -or $Repo.Count -eq 0) { return @() }
    $slugs = @()
    foreach ($item in $Repo) {
        if ($null -eq $item) { continue }
        foreach ($part in ("$item" -split ",")) {
            $trimmed = $part.Trim()
            if ($trimmed) { $slugs += $trimmed }
        }
    }
    return $slugs
}

# Linear-interpolation percentile over an unsorted sample; $null for an empty sample (never 0 -
# "no data" and "zero seconds" must not print the same way, the whole point of the audit being
# reproducible).
function Get-VerifyProfilePercentile {
    param(
        [double[]]$Values,
        [Parameter(Mandatory)][double]$Percentile
    )
    if (-not $Values -or $Values.Count -eq 0) { return $null }
    $sorted = @($Values | Sort-Object)
    if ($sorted.Count -eq 1) { return [math]::Round($sorted[0], 2) }
    $rank = ($Percentile / 100.0) * ($sorted.Count - 1)
    $lo = [math]::Floor($rank)
    $hi = [math]::Ceiling($rank)
    if ($lo -eq $hi) { return [math]::Round($sorted[[int]$lo], 2) }
    $value = $sorted[[int]$lo] + ($rank - $lo) * ($sorted[[int]$hi] - $sorted[[int]$lo])
    return [math]::Round($value, 2)
}

function Get-VerifyProfileMedian {
    param([double[]]$Values)
    return (Get-VerifyProfilePercentile -Values $Values -Percentile 50)
}

# Percentage change from $Previous to $Current. $null when there is nothing to compare against
# (no previous sample, or a previous value of 0 - a division by zero reported as "+Inf%" reads
# like a measurement when it is really an absence).
function Get-VerifyProfileDeltaPercent {
    param($Current, $Previous)
    if ($null -eq $Current -or $null -eq $Previous) { return $null }
    if ([double]$Previous -eq 0) { return $null }
    return [math]::Round((([double]$Current - [double]$Previous) / [double]$Previous) * 100.0, 1)
}

# Formats a delta for a table cell. The "no comparison" text is deliberately the same token
# every other formatter here uses, so a reader scanning a column never has to decide whether
# two different spellings mean two different things. The cells land in the weekly issue body,
# so the units are English tracker text: "n/a", "s", "min".
function Format-VerifyProfileDelta {
    param($DeltaPercent)
    if ($null -eq $DeltaPercent) { return "n/a" }
    $sign = if ([double]$DeltaPercent -ge 0) { "+" } else { "" }
    return ("{0}{1}%" -f $sign, [double]$DeltaPercent)
}

function Format-VerifyProfileSeconds {
    param($Seconds)
    if ($null -eq $Seconds) { return "n/a" }
    $s = [double]$Seconds
    if ($s -lt 90) { return ("{0} s" -f [math]::Round($s, 1)) }
    return ("{0} min" -f [math]::Round($s / 60.0, 1))
}

# The stage ids that exist in a run's own [timing] block but are NOT gate stages with a budget
# of their own:
#   TOTAL                    - the whole-run number scripts/verify-budget.md already covers.
#   scripts/tests/<file>     - one per infrastructure test file, re-emitted by verify.ps1 out of
#                              run-tests.ps1's output; they are a breakdown INSIDE the
#                              infra-tests stage, not stages beside it (double counting).
#   one id ending in "-free" - the harness canon's platform-name gate. Matched by SHAPE and
#                              never named: writing that id into any tracked file under scripts/
#                              other than scripts/verify.ps1 is exactly what the gate itself
#                              forbids (see scripts/gates.json's own verifyStagePatternExemptions
#                              for the identical match-by-shape discipline).
function Test-VerifyProfileBudgetableStage {
    param([Parameter(Mandatory)][string]$Stage)
    if ($Stage -eq "TOTAL") { return $false }
    if ($Stage -like "scripts/tests/*") { return $false }
    if ($Stage -like "*-free") { return $false }
    return $true
}

# Pulls the FINAL [timing] summary block out of one job log. verify.ps1 prints that block once,
# at the very end of the run, terminated by "stage=TOTAL" - but a log can carry earlier
# [timing] lines too (a test that runs a nested verify.ps1 prints its own). Anchoring on the
# LAST "stage=TOTAL" line and walking backwards over the contiguous [timing] lines above it
# selects the outer run's own block and nothing else.
#
# Returns an ordered hashtable stage -> seconds, empty when the log has no such block (which is
# the honest answer for a repository whose verify.ps1 does not print [timing] lines at all -
# the other target project this mechanism also profiles, since the audit's own finding; the
# caller reports "no data", it does not invent numbers).
function Get-VerifyProfileTimingBlock {
    param([string[]]$LogLines)

    $result = [ordered]@{}
    if (-not $LogLines -or $LogLines.Count -eq 0) { return $result }

    # Actions log lines are prefixed with an ISO timestamp; tolerate it and its absence.
    $pattern = '\[timing\]\s+stage=(?<stage>\S+)\s+seconds=(?<sec>[0-9]+(?:\.[0-9]+)?)\s*$'
    $totalIndex = -1
    for ($i = $LogLines.Count - 1; $i -ge 0; $i--) {
        if ($LogLines[$i] -match $pattern -and $Matches['stage'] -eq 'TOTAL') { $totalIndex = $i; break }
    }
    if ($totalIndex -lt 0) { return $result }

    $first = $totalIndex
    for ($i = $totalIndex - 1; $i -ge 0; $i--) {
        if ($LogLines[$i] -match $pattern) { $first = $i } else { break }
    }
    for ($i = $first; $i -le $totalIndex; $i++) {
        if ($LogLines[$i] -match $pattern) {
            $stage = $Matches['stage']
            $seconds = [double]::Parse($Matches['sec'], [System.Globalization.CultureInfo]::InvariantCulture)
            # A duplicate id inside one block can only come from a stage that ran twice; the
            # larger number is the one a budget must survive.
            if ($result.Contains($stage) -and [double]$result[$stage] -ge $seconds) { continue }
            $result[$stage] = $seconds
        }
    }
    return $result
}

# Median per stage across several runs' blocks. A stage missing from some blocks is measured
# over the blocks that DO have it (a gate added mid-week is not penalised for the days before
# it existed), and the sample count is carried so the report can say how thin a number is.
function Get-VerifyProfileStageMedians {
    param([System.Collections.IEnumerable]$Blocks)

    $collected = @{}
    foreach ($block in @($Blocks)) {
        if (-not $block) { continue }
        foreach ($stage in @($block.Keys)) {
            if (-not $collected.ContainsKey($stage)) { $collected[$stage] = [System.Collections.Generic.List[double]]::new() }
            $collected[$stage].Add([double]$block[$stage])
        }
    }
    $out = [ordered]@{}
    foreach ($stage in @($collected.Keys | Sort-Object)) {
        $out[$stage] = [pscustomobject]@{
            Stage   = $stage
            Median  = (Get-VerifyProfileMedian -Values $collected[$stage].ToArray())
            Samples = $collected[$stage].Count
        }
    }
    return $out
}

# True when a new push made this run's answer worthless BEFORE the run finished: a later run of
# the same workflow, on the same branch, at a different head_sha, created while this one was
# still going. Cancelled runs are folded in by the caller (Measure-VerifyProfileRuns), not here,
# so this function stays one question.
#
# The "before it finished" clause is the whole point and was learned the expensive way: without
# it, every run on a busy long-lived branch counts as superseded merely because a later commit
# eventually landed there, and `main` alone pushed the measured stale share to 61% - a number
# that says nothing about wasted CI and would have made AC-3's 10% threshold fire permanently
# from day one. A run that ran to completion before the next push is work that was USED, no
# matter what landed afterwards.
#
# $Run.updated_at stands in for "finished": the Actions API sets it at the run's last state
# change, which for a completed run is its completion.
function Test-VerifyProfileRunSuperseded {
    param(
        [Parameter(Mandatory)]$Run,
        [Parameter(Mandatory)][System.Collections.IEnumerable]$AllRuns
    )
    if (-not $Run.updated_at) { return $false }
    $finished = [datetime]$Run.updated_at
    foreach ($other in @($AllRuns)) {
        if ($other.id -eq $Run.id) { continue }
        if ($other.name -ne $Run.name) { continue }
        if ($other.head_branch -ne $Run.head_branch) { continue }
        if ($other.head_sha -eq $Run.head_sha) { continue }
        $otherCreated = [datetime]$other.created_at
        if ($otherCreated -gt [datetime]$Run.created_at -and $otherCreated -lt $finished) { return $true }
    }
    return $false
}

# Run-level counts: total, by workflow, by event, and the stale share (AC-1/AC-3).
#
# StaleByWorkflow: the weekly report's stale-share number alone cannot tell a
# reader which workflow to look at - the 2026-09-18..25 audit's own PM triage guessed
# pr-gates-review.yml first and was wrong (163/182 stale runs, 89.6%, actually traced to
# pr-gates; pr-gates-review.yml measured at 2/150, 1.3%). Carrying the breakdown here, next to
# the count it is a breakdown of, means the next audit finds the culprit itself instead of
# repeating that guess.
function Measure-VerifyProfileRuns {
    param([System.Collections.IEnumerable]$Runs)

    $all = @($Runs)
    $byWorkflow = [ordered]@{}
    $byEvent = [ordered]@{}
    $staleByWorkflow = [ordered]@{}
    $stale = 0
    foreach ($run in $all) {
        $wf = [string]$run.name
        $ev = [string]$run.event
        if (-not $byWorkflow.Contains($wf)) { $byWorkflow[$wf] = 0 }
        $byWorkflow[$wf] = [int]$byWorkflow[$wf] + 1
        if (-not $byEvent.Contains($ev)) { $byEvent[$ev] = 0 }
        $byEvent[$ev] = [int]$byEvent[$ev] + 1
        if (-not $staleByWorkflow.Contains($wf)) { $staleByWorkflow[$wf] = 0 }
        if ($run.conclusion -eq 'cancelled' -or (Test-VerifyProfileRunSuperseded -Run $run -AllRuns $all)) {
            $stale++
            $staleByWorkflow[$wf] = [int]$staleByWorkflow[$wf] + 1
        }
    }
    return [pscustomobject]@{
        Total            = $all.Count
        ByWorkflow       = $byWorkflow
        ByEvent          = $byEvent
        StaleCount       = $stale
        StaleShare       = if ($all.Count -gt 0) { [math]::Round(100.0 * $stale / $all.Count, 1) } else { $null }
        StaleByWorkflow  = $staleByWorkflow
    }
}

# Job-level statistics over the sampled jobs. $Jobs entries need QueueSeconds and
# ExecutionSeconds (scripts/verify-profile.ps1 builds them from the API's timestamps).
# RunnerHoursEstimate scales the sample's mean execution up to the window's full run count - an
# estimate, and named one: sampling is what keeps the weekly job's API cost bounded, and the
# audit this reproduces sampled too (60 + 30 runs per repository).
function Measure-VerifyProfileJobs {
    param(
        [System.Collections.IEnumerable]$Jobs,
        [int]$PopulationRunCount = 0
    )
    $all = @($Jobs)
    $queue = @($all | ForEach-Object { [double]$_.QueueSeconds })
    $exec = @($all | ForEach-Object { [double]$_.ExecutionSeconds })
    $meanExec = if ($exec.Count -gt 0) { ($exec | Measure-Object -Average).Average } else { $null }
    $population = if ($PopulationRunCount -gt 0) { $PopulationRunCount } else { $all.Count }
    return [pscustomobject]@{
        Sample              = $all.Count
        Population          = $population
        QueueMedian         = (Get-VerifyProfileMedian -Values $queue)
        QueueP90            = (Get-VerifyProfilePercentile -Values $queue -Percentile 90)
        ExecutionMedian     = (Get-VerifyProfileMedian -Values $exec)
        ExecutionP90        = (Get-VerifyProfilePercentile -Values $exec -Percentile 90)
        ExecutionMax        = $(if ($exec.Count -gt 0) { [math]::Round(($exec | Measure-Object -Maximum).Maximum, 2) } else { $null })
        RunnerHoursEstimate = $(if ($null -ne $meanExec) { [math]::Round(($meanExec * $population) / 3600.0, 2) } else { $null })
    }
}

# Per-stage week-over-week growth, sorted worst first, over EVERY stage id in the run's own
# [timing] block - including TOTAL and the per-file scripts/tests/* rows. The report's "top 5
# stages by growth" (AC-2) and the >25% threshold (AC-3) both narrow this same list through
# Test-VerifyProfileBudgetableStage before reading it, so there is one filtered ordering, not
# two: neither reads this raw list directly.
function Get-VerifyProfileStageGrowth {
    param(
        [System.Collections.IDictionary]$Current,
        [System.Collections.IDictionary]$Previous
    )
    $rows = @()
    if (-not $Current) { return $rows }
    foreach ($stage in @($Current.Keys)) {
        $cur = $Current[$stage]
        $prev = $(if ($Previous -and $Previous.Contains($stage)) { $Previous[$stage].Median } else { $null })
        $rows += [pscustomobject]@{
            Stage          = $stage
            CurrentSeconds = $cur.Median
            PreviousSeconds = $prev
            DeltaPercent   = (Get-VerifyProfileDeltaPercent -Current $cur.Median -Previous $prev)
            Samples        = $cur.Samples
        }
    }
    # Stages with no comparison sort last: an unknown delta is not evidence of growth.
    return @($rows | Sort-Object -Property @{ Expression = { $(if ($null -eq $_.DeltaPercent) { [double]::NegativeInfinity } else { [double]$_.DeltaPercent }) }; Descending = $true })
}

# AC-3: the fixed list of threshold questions, asked in one place so the report, the label
# decision and the tests can never drift into asking three slightly different sets.
#
# $Thresholds fields: ExecutionMedianSeconds, QueueP90Seconds, StageGrowthPercent,
# StaleSharePercent. $BudgetStageIds is the set of stage ids scripts/verify-budget.md records a
# budget for (empty for a repository that has no budget file of its own - the "stage with no
# budget entry" question is then skipped rather than answered wrongly).
function Get-VerifyProfileViolations {
    param(
        [Parameter(Mandatory)]$Report,
        [Parameter(Mandatory)]$Thresholds,
        [string[]]$BudgetStageIds = @()
    )
    $violations = @()

    $execMedian = $Report.Current.Jobs.ExecutionMedian
    if ($null -ne $execMedian -and [double]$execMedian -gt [double]$Thresholds.ExecutionMedianSeconds) {
        $violations += ("execution-median: {0} > {1}" -f (Format-VerifyProfileSeconds $execMedian), (Format-VerifyProfileSeconds $Thresholds.ExecutionMedianSeconds))
    }

    $queueP90 = $Report.Current.Jobs.QueueP90
    if ($null -ne $queueP90 -and [double]$queueP90 -gt [double]$Thresholds.QueueP90Seconds) {
        $violations += ("queue-p90: {0} > {1}" -f (Format-VerifyProfileSeconds $queueP90), (Format-VerifyProfileSeconds $Thresholds.QueueP90Seconds))
    }

    # Stage growth is asked only of the stages that HAVE a budget - the gates.json `verify-stage`
    # ids. The per-file `scripts/tests/*` timings are a breakdown inside the `infra-tests` stage,
    # so counting them too reports the same slowdown ~100 times over, and `TOTAL` is already
    # covered by the execution-median threshold above.
    #
    # Two conditions, not one: percent AND an absolute increase past the grace. A percentage on
    # its own is meaningless at the bottom of the range - `required-reading` runs in 0.04s, and
    # 0.04 -> 0.08 is "+100%" while costing nothing - and with a handful of sampled logs per
    # window that noise is guaranteed, not hypothetical. The grace is the same constant
    # verify.ps1's own per-stage gate uses (scripts/verify-budget.md,
    # `verify_budget_stage_grace_seconds`), deliberately: a growth this file calls a violation
    # and a growth the gate turns red on should not be two different questions.
    foreach ($row in @($Report.StageGrowth)) {
        if (-not (Test-VerifyProfileBudgetableStage -Stage $row.Stage)) { continue }
        if ($null -eq $row.DeltaPercent -or $null -eq $row.PreviousSeconds -or $null -eq $row.CurrentSeconds) { continue }
        if ([double]$row.DeltaPercent -le [double]$Thresholds.StageGrowthPercent) { continue }
        if (([double]$row.CurrentSeconds - [double]$row.PreviousSeconds) -le [double]$Thresholds.StageGrowthGraceSeconds) { continue }
        $violations += ("stage-growth: {0} {1} ({2} -> {3})" -f $row.Stage, (Format-VerifyProfileDelta $row.DeltaPercent), (Format-VerifyProfileSeconds $row.PreviousSeconds), (Format-VerifyProfileSeconds $row.CurrentSeconds))
    }

    # A stage that runs but has no recorded budget - AC-3's "a stage appeared that has no
    # record in the budget". The majority-of-logs condition is not defensive padding: the sampled
    # logs come from PR-branch runs (verify.yml runs on `pull_request` only, in both
    # repositories), so a gate someone is adding on an in-flight branch shows up in exactly the
    # one log from that branch. Reporting it as a missing budget would flag work that is not
    # merged yet and whose own PR is already required to add the budget record
    # (scripts/tests/verify-budget.tests.ps1). A gate that really did land shows up in every
    # recent log, so it clears this bar the moment it is on main.
    if ($BudgetStageIds -and $BudgetStageIds.Count -gt 0) {
        $logsRead = [int]$Report.Current.StageLogsRead
        $minSamples = [math]::Max(1, [math]::Ceiling($logsRead / 2.0))
        foreach ($stage in @($Report.Current.StageMedians.Keys)) {
            if (-not (Test-VerifyProfileBudgetableStage -Stage $stage)) { continue }
            if ($BudgetStageIds -contains $stage) { continue }
            if ([int]$Report.Current.StageMedians[$stage].Samples -lt $minSamples) { continue }
            $violations += ("stage-without-budget: {0}" -f $stage)
        }
    }

    $staleShare = $Report.Current.Runs.StaleShare
    if ($null -ne $staleShare -and [double]$staleShare -gt [double]$Thresholds.StaleSharePercent) {
        $violations += ("stale-share: {0}% > {1}%" -f $staleShare, $Thresholds.StaleSharePercent)
    }

    return $violations
}
