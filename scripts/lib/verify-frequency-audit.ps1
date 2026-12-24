# Pure calculations and rendering for the weekly per-check frequency audit. API reads and the scheduled comment live in
# scripts/verify-frequency-audit.ps1 so the counting rules stay testable without GitHub.

function Get-VerifyFrequencyTimingBlock {
    param([string[]]$LogLines)

    $pattern = '\[timing\]\s+stage=(?<name>\S+)\s+seconds=(?<seconds>[0-9]+(?:\.[0-9]+)?)\s*$'
    $end = -1
    for ($i = $LogLines.Count - 1; $i -ge 0; $i--) {
        if ($LogLines[$i] -match $pattern -and $Matches.name -eq 'TOTAL') { $end = $i; break }
    }
    $block = [ordered]@{}
    if ($end -lt 0) { return $block }
    $start = $end
    for ($i = $end - 1; $i -ge 0; $i--) {
        if ($LogLines[$i] -match $pattern) { $start = $i } else { break }
    }
    for ($i = $start; $i -le $end; $i++) {
        if ($LogLines[$i] -match $pattern) {
            $block[$Matches.name] = [double]::Parse($Matches.seconds, [cultureinfo]::InvariantCulture)
        }
    }
    return $block
}

function Get-VerifyFrequencyJournalTimingBlock {
    param([string[]]$Lines)
    $block = [ordered]@{}
    foreach ($line in $Lines) {
        if ($line -match '^\|\s*`(?<name>[^`]+)`\s*\|\s*(?<seconds>[0-9]+(?:\.[0-9]+)?)\s*\|\s*$') {
            $block[$Matches.name] = [double]::Parse($Matches.seconds, [cultureinfo]::InvariantCulture)
        }
    }
    return $block
}

# Classifies one local verify journal comment. Journal comments are written by hand-run local
# verify reports in English (the English heading and result label only). Returns IsTimingJournal
# (the comment has the full-local-verify timings heading) and IsFailed (its result line says
# **FAIL**).
function Get-VerifyFrequencyJournalCommentKind {
    param([string]$Body)
    $isTiming = $Body -match '### Full local `verify\.ps1` timings'
    $isFailed = $Body -match 'Result:\s*\*\*FAIL\*\*'
    return [pscustomobject]@{ IsTimingJournal = [bool]$isTiming; IsFailed = [bool]$isFailed }
}

function Get-VerifyFrequencyMeans {
    param([System.Collections.IEnumerable]$Blocks)
    $samples = @{}
    foreach ($block in @($Blocks)) {
        foreach ($name in @($block.Keys)) {
            if (-not $samples.ContainsKey($name)) { $samples[$name] = [System.Collections.Generic.List[double]]::new() }
            $samples[$name].Add([double]$block[$name])
        }
    }
    $means = [ordered]@{}
    foreach ($name in @($samples.Keys | Sort-Object)) {
        $values = $samples[$name]
        $means[$name] = [pscustomobject]@{
            Mean = [math]::Round(($values | Measure-Object -Average).Average, 2)
            Samples = $values.Count
        }
    }
    return $means
}

function Get-VerifyFrequencyRunSelection {
    param([object[]]$Runs, [int]$TimingSample)
    $timingRuns = @($Runs | Sort-Object { [datetime]$_.created_at } -Descending | Select-Object -First $TimingSample)
    $timingIds = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($run in $timingRuns) { [void]$timingIds.Add([string]$run.id) }

    $byId = [ordered]@{}
    foreach ($run in @($timingRuns) + @($Runs | Where-Object { $_.conclusion -eq 'failure' })) {
        $byId[[string]$run.id] = $run
    }
    return [pscustomobject]@{ Runs = @($byId.Values); TimingIds = $timingIds }
}

function Convert-VerifyFrequencyMeansToChecks {
    param([System.Collections.IDictionary]$Means, [hashtable]$SourceById)
    $checks = [ordered]@{}
    foreach ($name in @($Means.Keys)) {
        $displayName = if ($SourceById.ContainsKey([string]$name)) { [string]$SourceById[[string]$name] } else { [string]$name }
        if ($checks.Contains($displayName)) { continue }
        $checks[$displayName] = $Means[$name]
    }
    return $checks
}

function Get-VerifyFrequencyShare {
    param([System.Collections.IDictionary]$Means, [string]$CheckName)
    $total = $Means['TOTAL']
    if (-not $total -or [double]$total.Mean -le 0) { return $null }
    if ($CheckName -eq 'TOTAL') { return 100.0 }
    if ($CheckName -eq 'infra-tests') { return $null }
    $measurement = $Means[$CheckName]
    if (-not $measurement) { return $null }
    if ($CheckName -like 'scripts/tests/*') {
        $infra = $Means['infra-tests']
        if (-not $infra -or [double]$infra.Mean -le 0) { return $null }
        $testNames = @($Means.Keys | Where-Object { $_ -like 'scripts/tests/*' })
        $sum = 0.0
        foreach ($name in $testNames) { $sum += [double]$Means[$name].Mean }
        if ($sum -le 0) { return $null }
        return [math]::Round((([double]$infra.Mean / [double]$total.Mean) * ([double]$measurement.Mean / $sum)) * 100.0, 1)
    }
    return [math]::Round(([double]$measurement.Mean / [double]$total.Mean) * 100.0, 1)
}

function Get-VerifyFrequencyFullCostRank {
    param([Parameter(Mandatory)]$Report)
    $names = @(@($Report.WindowsFull.Keys) + @($Report.Full.Keys) | Sort-Object -Unique)
    $rows = [System.Collections.Generic.List[object]]::new()
    foreach ($name in $names) {
        if ($name -eq 'TOTAL' -or $name -eq 'infra-tests') { continue }
        $windows = if ($Report.WindowsFull[$name]) { [double]$Report.WindowsFull[$name].Mean } else { 0.0 }
        $linux = if ($Report.Full[$name]) { [double]$Report.Full[$name].Mean } else { 0.0 }
        $total = $windows + $linux
        if ($total -gt 0) {
            $rows.Add([pscustomobject]@{ Name = [string]$name; Mean = $total; WindowsFull = $windows; LinuxFull = $linux })
        }
    }
    return @($rows | Sort-Object Mean -Descending)
}

function Get-VerifyFrequencyRedNames {
    param([string[]]$LogLines)
    $names = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($line in $LogLines) {
        if ($line -match '^\s*-\s+(?<name>[A-Za-z0-9_.-]+(?:\.tests)?\.ps1)\s*$') {
            [void]$names.Add($Matches.name)
        }
        elseif ($line -match '^\s*FAIL:\s+(?<name>[A-Za-z0-9_.-]+(?:\.tests)?\.ps1)\s*$') {
            [void]$names.Add($Matches.name)
        }
    }
    return @($names | Sort-Object)
}

function Add-VerifyFrequencyRedCounts {
    param(
        [Parameter(Mandatory)][System.Collections.IDictionary]$Counts,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.HashSet[string]]$RunIds,
        [Parameter(Mandatory)][string]$RunId,
        [string[]]$Names
    )
    foreach ($name in @($Names | Sort-Object -Unique)) {
        if (-not $Counts.Contains($name)) { $Counts[$name] = 0 }
        $Counts[$name]++
        [void]$RunIds.Add("$RunId|$name")
    }
}

function Format-VerifyFrequencyAuditReport {
    param(
        [Parameter(Mandatory)]$Report,
        [Parameter(Mandatory)][double]$AuditSeconds
    )
    # The report is posted as a comment on the tracking issue, so it is English tracker text.
    # Nothing reads these comments back; units are "s" (seconds) and "n/a" (no sample).
    $lines = @(
        '## Verify: per-check cost and catches',
        '',
        ("History window: {0} .. {1} (90 days). Generated: {2} UTC." -f $Report.From.ToString('yyyy-MM-dd', [cultureinfo]::InvariantCulture), $Report.To.ToString('yyyy-MM-dd', [cultureinfo]::InvariantCulture), $Report.To.ToString('yyyy-MM-dd HH:mm', [cultureinfo]::InvariantCulture)),
        '',
        ("The mean time comes from the last `[timing]` block of each job log. PR verify and PR gates take up to {0} completed workflow runs each; full Linux verify takes up to {1} latest daily and weekly runs; local full runs are read from the local verify journal issue. Red events count every completed unsuccessful Actions run in the 90-day window; code-fix attribution is limited to {2} cases. `scripts/tests/*.tests.ps1` is the breakdown inside `infra-tests`: its shares split that stage's share in proportion to the files' mean times and are not added to the total a second time." -f $Report.CiRunSample, $Report.FullRunSample, $Report.FixAttributionLimit),
        '',
        '| Check | PR verify CI: mean | N | Share | PR gates CI: mean | N | Share | Local full verify: mean | N | Share | Full verify on Linux: mean | N | Share | Red events in 90 days | Confirmed code fixes |',
        '|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|'
    )
    $names = @(@($Report.CheckNames) + @($Report.CI.Keys) + @($Report.WindowsFull.Keys) + @($Report.Full.Keys) + @($Report.Red.Keys) | Sort-Object -Unique)
    foreach ($name in $names) {
        $ci = $Report.CI[$name]
        $local = $Report.WindowsFull[$name]
        $full = $Report.Full[$name]
        $red = if ($Report.Red.Contains($name)) { [int]$Report.Red[$name] } else { 0 }
        $fixes = if ($Report.Fixes.Contains($name)) { [int]$Report.Fixes[$name] } else { 0 }
        $ciMean = if ($ci) { '{0:N2} s' -f $ci.Mean } else { 'n/a' }
        $ciN = if ($ci) { $ci.Samples } else { 0 }
        $ciShare = Get-VerifyFrequencyShare -Means $Report.CI -CheckName $name
        $ciShareText = if ($null -eq $ciShare) { 'n/a' } else { '{0:N1}%' -f $ciShare }
        $prGate = $Report.PrGates[$name]
        $prGateMean = if ($prGate) { '{0:N2} s' -f $prGate.Mean } else { 'n/a' }
        $prGateN = if ($prGate) { $prGate.Samples } else { 0 }
        $prGateShare = if ($prGate -and $Report.PrGateTotal -gt 0) { [math]::Round(($prGate.Mean / $Report.PrGateTotal) * 100.0, 1) } else { $null }
        $prGateShareText = if ($null -eq $prGateShare) { 'n/a' } else { '{0:N1}%' -f $prGateShare }
        $localMean = if ($local) { '{0:N2} s' -f $local.Mean } else { 'n/a' }
        $localN = if ($local) { $local.Samples } else { 0 }
        $localShare = Get-VerifyFrequencyShare -Means $Report.WindowsFull -CheckName $name
        $localShareText = if ($null -eq $localShare) { 'n/a' } else { '{0:N1}%' -f $localShare }
        $fullMean = if ($full) { '{0:N2} s' -f $full.Mean } else { 'n/a' }
        $fullN = if ($full) { $full.Samples } else { 0 }
        $fullShare = Get-VerifyFrequencyShare -Means $Report.Full -CheckName $name
        $fullShareText = if ($null -eq $fullShare) { 'n/a' } else { '{0:N1}%' -f $fullShare }
        $lines += "| ``$name`` | $ciMean | $ciN | $ciShareText | $prGateMean | $prGateN | $prGateShareText | $localMean | $localN | $localShareText | $fullMean | $fullN | $fullShareText | $red | $fixes |"
    }
    $ciTotal = $Report.CI['TOTAL']
    $fullTotal = $Report.Full['TOTAL']
    $ciTotalMean = if ($ciTotal) { '{0:N2} s' -f $ciTotal.Mean } else { 'n/a' }
    $ciTotalN = if ($ciTotal) { $ciTotal.Samples } else { 0 }
    $fullTotalMean = if ($fullTotal) { '{0:N2} s' -f $fullTotal.Mean } else { 'n/a' }
    $fullTotalN = if ($fullTotal) { $fullTotal.Samples } else { 0 }
    $localTotal = $Report.WindowsFull['TOTAL']
    $localTotalMean = if ($localTotal) { '{0:N2} s' -f $localTotal.Mean } else { 'n/a' }
    $localTotalN = if ($localTotal) { $localTotal.Samples } else { 0 }
    $prGateTotalMean = if ($Report.PrGateRunCount -gt 0) { '{0:N2} s' -f $Report.PrGateTotal } else { 'n/a' }
    $prGateTotalShare = if ($Report.PrGateRunCount -gt 0) { '100%' } else { 'n/a' }
    $fullTotalShare = if ($fullTotal) { '100%' } else { 'n/a' }
    $lines += "| **Suite total** | **$ciTotalMean** | $ciTotalN | **100%** | **$prGateTotalMean** | $($Report.PrGateRunCount) | **$prGateTotalShare** | **$localTotalMean** | $localTotalN | **100%** | **$fullTotalMean** | $fullTotalN | **$fullTotalShare** | $($Report.RedEvents) | $($Report.RealFixes) |"
    $lines += ''
    $lines += ("Timings: PR verify - {0} job logs; PR gates - {1} workflow runs; local full Windows verify - {2} local verify journal comments; Linux full verify - {3} Actions logs. In 90 days Actions recorded {4} red PR verify workflow runs, {5} PR gates and {6} full Linux; check causes were counted over every completed failure run and over the unique check names in each run. The local verify journal holds {7} more FAIL comments whose saved text does not name the failed check; they are not distributed over the rows. A red event counts once per check name in one run/journal comment. A code fix counts only with a linked PR, a later green run of the same check and a change to the source file; test edits and reruns without a matching change do not count. Fix attribution is limited to the first {8} cases." -f $Report.CILogCount, $Report.PrGateRunCount, $Report.LocalLogCount, $Report.FullLogCount, $Report.RedRunTotals.CI, $Report.RedRunTotals.PRGates, $Report.RedRunTotals.Full, $Report.LocalUnclassifiedFailCount, $Report.FixAttributionLimit)
    $lines += ''
    $lines += '### Five most expensive checks and frequency'
    $lines += ''
    $costRows = @()
    $costRows = @(Get-VerifyFrequencyFullCostRank -Report $Report)
    $expensive = @($costRows | Sort-Object Mean -Descending | Select-Object -First 5)
    if ($expensive.Count -eq 0) { $lines += 'Not enough measurements for a proposal.' }
    else {
        foreach ($entry in $expensive) {
            $name = [string]$entry.Name
            $mean = [double]$entry.Mean
            $windowsFull = if ($entry.WindowsFull -gt 0) { '{0:N2} s' -f $entry.WindowsFull } else { 'n/a' }
            $linuxFull = if ($entry.LinuxFull -gt 0) { '{0:N2} s' -f $entry.LinuxFull } else { 'n/a' }
            $red = if ($Report.Red.Contains($name)) { [int]$Report.Red[$name] } else { 0 }
            $fixes = if ($Report.Fixes.Contains($name)) { [int]$Report.Fixes[$name] } else { 0 }
            if ($fixes -gt 0) {
                $frequency = 'every PR'
                $reason = "full Windows verify = {0}, full Linux verify = {1}; {2} red events and {3} confirmed code fixes in 90 days, so running it less often could delay detection" -f $windowsFull, $linuxFull, $red, $fixes
            }
            elseif ($red -eq 0) {
                $frequency = 'nightly'
                $reason = "full Windows verify = {0}, full Linux verify = {1}; no red events in 90 days, so the full nightly run keeps coverage at a lower frequency" -f $windowsFull, $linuxFull
            }
            else {
                $frequency = 'every PR until the reds are triaged'
                $reason = "full Windows verify = {0}, full Linux verify = {1}; {2} red events in 90 days, but none is confirmed by a source-code fix yet; better not to lower the frequency before the risk is classified" -f $windowsFull, $linuxFull, $red
            }
            $lines += ("- ``{0}`` - **{1}**: {2:N2} s mean full run, {3} red events in 90 days, {4} confirmed fixes. Rationale: {5}." -f $name, $frequency, $mean, $red, $fixes, $reason)
        }
    }
    $lines += ''
    $lines += ("The audit itself: {0:N2} s; it is advisory-only and does not affect the PR gate." -f $AuditSeconds)
    $lines += ''
    $lines += 'This report describes only the selected repository. Test-spec coverage is declared in `scripts/test-layers.json` and the full daily `verify.ps1`; full daily coverage is kept.'
    return ($lines -join "`n")
}

# A verify run is split into lane jobs (issue 4058): the daily's `verify-daily (k/n)` and
# `verify-daily-template (k/n)` next to the older single `verify-daily` job, and the PR check's
# `verify (main)` and `verify-template (k/n)`. True for the job itself, its template lane and any shard of
# either; false for other jobs of the run (such as verify-daily-status or reuse).
function Test-VerifyFrequencyLaneJobName {
    param([string]$Name, [string]$JobName)
    return "$Name" -match ('^' + [regex]::Escape($JobName) + '(-template)?( \([^)]*\))?$')
}

# One run's log for the audit from all its lane jobs: the lines of every matching job in job
# order, and one timing block - per-file stages are disjoint between shards and are kept as
# they are; a stage several jobs report (TOTAL, infra-tests, the harness gates every job runs)
# keeps its largest value, the longest job's. $LogReader takes a job id and returns its log
# lines. $null when the run has no matching job.
function Get-VerifyFrequencyLaneRunLog {
    param(
        [object[]]$Jobs,
        [Parameter(Mandatory)][string]$JobName,
        [Parameter(Mandatory)][scriptblock]$LogReader
    )
    $lane = @($Jobs | Where-Object { Test-VerifyFrequencyLaneJobName -Name $_.name -JobName $JobName })
    if ($JobName -eq 'verify' -and $lane.name -contains 'verify (main)') {
        # The required verdict job has no test or stage log. Keep the historical single `verify`.
        $lane = @($lane | Where-Object name -ne 'verify')
    }
    if ($lane.Count -eq 0) { return $null }
    $lines = [System.Collections.Generic.List[string]]::new()
    $timings = [ordered]@{}
    foreach ($job in $lane) {
        $log = @(& $LogReader $job.id)
        foreach ($line in $log) { $lines.Add([string]$line) }
        $block = Get-VerifyFrequencyTimingBlock -LogLines $log
        foreach ($stage in @($block.Keys)) {
            if (-not $timings.Contains($stage) -or [double]$block[$stage] -gt [double]$timings[$stage]) { $timings[$stage] = [double]$block[$stage] }
        }
    }
    return [pscustomobject]@{ Job = $lane[0]; Jobs = $lane; Lines = $lines.ToArray(); Timings = $timings }
}
