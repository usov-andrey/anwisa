# Markdown rendering for the weekly verify profile: the issue body, and the
# one-line digest string AC-5 folds into the dispatcher's daily digest.
#
# Kept apart from scripts/lib/verify-profile.ps1 (the arithmetic) for the reason
# scripts/script-size-check.ps1 exists to make visible: one file that both computes and renders
# grows past what a reader holds in one pass. The split is also what lets
# scripts/tests/verify-profile.tests.ps1 assert the rendered text against hand-built report
# objects, with no API and no clock involved.
#
# The issue title and body are English tracker text (AGENTS.md "Language"). The
# digest line stays in Russian: it goes into the owner's digest, not into an
# issue. That literal, and the legacy Russian issue title the dedupe still recognises, are why
# this file keeps its UTF-8 BOM (scripts/ps1-bom-check.ps1).
#
# Dot-sourced: . "$PSScriptRoot/lib/verify-profile-report.ps1"

# One "current | previous | delta" table row.
function Format-VerifyProfileMetricRow {
    param(
        [Parameter(Mandatory)][string]$Label,
        $Current,
        $Previous,
        [switch]$Raw,
        [string]$Unit = ""
    )
    $fmt = {
        param($v)
        if ($null -eq $v) { return "n/a" }
        if ($Raw) { return ("{0}{1}" -f $v, $Unit) }
        return (Format-VerifyProfileSeconds $v)
    }
    $delta = Get-VerifyProfileDeltaPercent -Current $Current -Previous $Previous
    return ("| {0} | {1} | {2} | {3} |" -f $Label, (& $fmt $Current), (& $fmt $Previous), (Format-VerifyProfileDelta $delta))
}

# One repository's section of the issue body: the metric table, the top-5 stages by growth, and
# this repository's own violation list (AC-2/AC-3).
function Format-VerifyProfileRepoSection {
    param(
        [Parameter(Mandatory)]$Report,
        [int]$TopStages = 5
    )
    $cur = $Report.Current
    $prev = $Report.Previous
    $lines = @()
    $lines += "## $($Report.Repo)"
    $lines += ""
    $lines += ("Window: ``{0}`` .. ``{1}`` (previous week: ``{2}`` .. ``{3}``)." -f `
        $Report.WindowStart.ToString("yyyy-MM-dd", [cultureinfo]::InvariantCulture), $Report.WindowEnd.ToString("yyyy-MM-dd", [cultureinfo]::InvariantCulture), `
        $Report.PreviousWindowStart.ToString("yyyy-MM-dd", [cultureinfo]::InvariantCulture), $Report.WindowStart.ToString("yyyy-MM-dd", [cultureinfo]::InvariantCulture))
    $lines += ""
    $lines += ("Job ``{0}`` sample: {1} runs this week, {2} last week; stage logs read: {3}." -f `
        $Report.JobName, $cur.Jobs.Sample, $prev.Jobs.Sample, $cur.StageLogsRead)
    $lines += ""
    $lines += "| Metric | This week | Last week | Δ |"
    $lines += "|---|---|---|---|"
    $lines += (Format-VerifyProfileMetricRow -Label "execution, median" -Current $cur.Jobs.ExecutionMedian -Previous $prev.Jobs.ExecutionMedian)
    $lines += (Format-VerifyProfileMetricRow -Label "execution, p90" -Current $cur.Jobs.ExecutionP90 -Previous $prev.Jobs.ExecutionP90)
    $lines += (Format-VerifyProfileMetricRow -Label "execution, max" -Current $cur.Jobs.ExecutionMax -Previous $prev.Jobs.ExecutionMax)
    $lines += (Format-VerifyProfileMetricRow -Label "queue, median" -Current $cur.Jobs.QueueMedian -Previous $prev.Jobs.QueueMedian)
    $lines += (Format-VerifyProfileMetricRow -Label "queue, p90" -Current $cur.Jobs.QueueP90 -Previous $prev.Jobs.QueueP90)
    $lines += (Format-VerifyProfileMetricRow -Label "total runs" -Current $cur.Runs.Total -Previous $prev.Runs.Total -Raw)
    $lines += (Format-VerifyProfileMetricRow -Label "runner hours (estimate)" -Current $cur.Jobs.RunnerHoursEstimate -Previous $prev.Jobs.RunnerHoursEstimate -Raw -Unit " h")
    $lines += (Format-VerifyProfileMetricRow -Label "stale run share" -Current $cur.Runs.StaleShare -Previous $prev.Runs.StaleShare -Raw -Unit "%")
    $lines += ""

    $lines += "### Runs by workflow"
    $lines += ""
    $lines += "| Workflow | This week | Last week | stale | stale share |"
    $lines += "|---|---|---|---|---|"
    foreach ($wf in @($cur.Runs.ByWorkflow.Keys | Sort-Object { -[int]$cur.Runs.ByWorkflow[$_] })) {
        $before = $(if ($prev.Runs.ByWorkflow.Contains($wf)) { $prev.Runs.ByWorkflow[$wf] } else { 0 })
        $total = [int]$cur.Runs.ByWorkflow[$wf]
        $wfStale = $(if ($cur.Runs.StaleByWorkflow -and $cur.Runs.StaleByWorkflow.Contains($wf)) { [int]$cur.Runs.StaleByWorkflow[$wf] } else { 0 })
        $wfShare = $(if ($total -gt 0) { "{0}%" -f ([math]::Round(100.0 * $wfStale / $total, 1)) } else { "n/a" })
        $lines += ("| {0} | {1} | {2} | {3} | {4} |" -f $wf, $total, $before, $wfStale, $wfShare)
    }
    $lines += ""
    $eventParts = @(@($cur.Runs.ByEvent.Keys | Sort-Object) | ForEach-Object { "``$_`` $($cur.Runs.ByEvent[$_])" })
    $lines += ("Runs by event: " + ($eventParts -join ", "))
    $lines += ""

    $lines += "### Top stages by week-over-week growth"
    $lines += ""
    # Filtered through the same predicate Get-VerifyProfileViolations asks (AC-3): unfiltered,
    # the ~155 per-file scripts/tests/* rows always outrank the 20 gate stages that actually
    # carry a budget, and the table stops being about stages at all.
    $growth = @($Report.StageGrowth | Where-Object { Test-VerifyProfileBudgetableStage -Stage $_.Stage } | Select-Object -First $TopStages)
    if ($growth.Count -eq 0) {
        $lines += "No ``[timing] stage=`` lines in the logs read - the stage breakdown is unavailable for this repository."
    }
    else {
        $lines += "| Stage | This week | Last week | Δ | Sample |"
        $lines += "|---|---|---|---|---|"
        foreach ($row in $growth) {
            $lines += ("| ``{0}`` | {1} | {2} | {3} | {4} |" -f $row.Stage, (Format-VerifyProfileSeconds $row.CurrentSeconds), (Format-VerifyProfileSeconds $row.PreviousSeconds), (Format-VerifyProfileDelta $row.DeltaPercent), $row.Samples)
        }
    }
    $lines += ""

    $lines += "### Threshold violations (AC-3)"
    $lines += ""
    if (@($Report.Violations).Count -eq 0) {
        $lines += "None."
    }
    else {
        foreach ($v in @($Report.Violations)) { $lines += "- $v" }
    }
    return ($lines -join "`n")
}

# The whole issue body: what opened it, how to reproduce it, one section per repository, and
# the closing rule AC-3 states - a violation is closed by a PR or by a justified budget
# revision, never by closing this issue by hand.
function Format-VerifyProfileIssueBody {
    param(
        [Parameter(Mandatory)][System.Collections.IEnumerable]$Reports,
        [Parameter(Mandatory)][string]$Command,
        [System.Collections.IEnumerable]$Unavailable = @()
    )
    $all = @($Reports)
    $violationCount = (@($all | ForEach-Object { @($_.Violations) }) | Measure-Object).Count
    $lines = @()
    $lines += "Opened automatically by ``scripts/verify-profile.ps1`` on a schedule (``.github/workflows/verify-profile-weekly.yml``)."
    $lines += ""
    $lines += "The mechanism exists so that verify degradation is found on its own, not after the owner asks: execution and queue time can grow many times over while the flat x3 budget on TOTAL stays green."
    $lines += ""
    $lines += "Reproduce locally:"
    $lines += ""
    $lines += "``````"
    $lines += $Command
    $lines += "``````"
    $lines += ""
    $lines += ("Total threshold violations: **{0}**." -f $violationCount)
    $lines += ""
    foreach ($report in $all) {
        $lines += (Format-VerifyProfileRepoSection -Report $report)
        $lines += ""
    }
    # A repository the run could not read is named here rather than quietly dropped. Silence
    # would read as "nothing to report about it", which is the exact failure this whole
    # mechanism exists to end.
    $missing = @($Unavailable)
    if ($missing.Count -gt 0) {
        $lines += "## Repositories that could not be read"
        $lines += ""
        foreach ($m in $missing) {
            $lines += ("- ``{0}`` - {1}" -f $m.Repo, $m.Error)
        }
        $lines += ""
        $lines += "No profile was built for these repositories this week: there are no numbers, not 'the numbers are fine'. Needed from the owner: give the workflow a token with Actions read access to these repositories (secret ``VERIFY_PROFILE_GH_TOKEN``), if access is needed."
        $lines += ""
    }

    $lines += "---"
    $lines += ""
    $lines += "## How this is closed (AC-3)"
    $lines += ""
    $lines += "Each violation is closed either by a PR that speeds the check up or by a justified budget revision under ``scripts/verify-budget.md`` (section 'Revision policy'). Closing this issue by hand without one of the two is not a closure: next Monday opens it again with the same numbers."
    return ($lines -join "`n")
}

# The weekly issue title (English only). Test-VerifyProfileIssueTitle is the same-week
# dedupe: an exact, case-sensitive match of this title for the given week.
function Get-VerifyProfileIssueTitle {
    param([Parameter(Mandatory)][int]$Week)
    return ("Verify profile · week {0}" -f $Week)
}

function Test-VerifyProfileIssueTitle {
    param([AllowEmptyString()][string]$Title, [Parameter(Mandatory)][int]$Week)
    return ($Title -ceq (Get-VerifyProfileIssueTitle -Week $Week))
}

# AC-5: the single line the dispatcher folds into the daily digest. Deliberately one line and
# deliberately built here, next to the issue body, so the digest and the weekly issue can never
# quote two different numbers for the same week.
function Format-VerifyProfileDigestLine {
    param(
        [Parameter(Mandatory)]$Report,
        [int]$OpenViolations
    )
    $execDelta = Get-VerifyProfileDeltaPercent -Current $Report.Current.Jobs.ExecutionMedian -Previous $Report.Previous.Jobs.ExecutionMedian
    return ("verify: PR median {0} ({1} vs last week), queue p90 {2}, open violations {3}" -f `
        (Format-VerifyProfileSeconds $Report.Current.Jobs.ExecutionMedian), `
        (Format-VerifyProfileDelta $execDelta), `
        (Format-VerifyProfileSeconds $Report.Current.Jobs.QueueP90), `
        $OpenViolations)
}
