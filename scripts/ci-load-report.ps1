#Requires -Version 7
# Read-only diagnostic report for GitHub Actions capacity and load.
[CmdletBinding()]
param(
    # Additional repositories are explicit caller inputs.
    [string[]]$Repo = $(
        . (Join-Path $PSScriptRoot 'lib/supplier-repo.ps1')
        Get-AnwisaSupplierRepo
    ),
    [ValidateRange(1, 90)][int]$Days = 7,
    [string]$GhPath,
    [datetime]$Now = [datetime]::UtcNow,
    [switch]$NoColor
)

$ErrorActionPreference = 'Stop'

function ConvertTo-UtcDate {
    param($Value)
    if ($null -eq $Value -or [string]::IsNullOrWhiteSpace([string]$Value)) { return $null }
    try {
        $parsed = [datetime]::Parse([string]$Value, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal)
        if ($parsed.Year -le 1) { return $null }
        return $parsed.ToUniversalTime()
    } catch { return $null }
}

function Get-Percentile {
    param([double[]]$Values, [double]$Percentile)
    $sorted = @($Values | Sort-Object)
    if ($sorted.Count -eq 0) { return $null }
    $index = [Math]::Ceiling($Percentile * $sorted.Count) - 1
    return [double]$sorted[[Math]::Max(0, [Math]::Min($index, $sorted.Count - 1))]
}

# Pure aggregation surface used by the fixture regression suite.
function Get-CiLoadReportData {
    param(
        [string]$RepoName,
        [int]$Days,
        [datetime]$Now,
        [object[]]$Runners,
        [object[]]$Runs,
        [object[]]$Jobs
    )
    $end = $Now.ToUniversalTime()
    $start = $end.AddDays(-$Days)
    $runnerByName = @{}
    foreach ($runner in $Runners) { $runnerByName[[string]$runner.name] = $runner }

    $onlineByBand = @{ verify = 0; gates = 0; other = 0 }
    $runnerRows = @()
    foreach ($runner in $Runners) {
        $labels = @($runner.labels | ForEach-Object { [string]$_.name })
        $isOnline = [string]$runner.status -eq 'online'
        $bands = @($labels | Where-Object { $_ -in @('verify', 'gates') })
        if ($bands.Count -eq 0) { $bands = @('other') }
        foreach ($band in $bands) { if ($isOnline) { $onlineByBand[$band]++ } }
        $runnerRows += [pscustomobject]@{
            Name = [string]$runner.name; Labels = ($labels -join ', ')
            Online = $isOnline; Busy = [bool]$runner.busy
        }
    }

    $runById = @{}
    foreach ($run in $Runs) { $runById[[string]$run.id] = $run }
    $jobFacts = @()
    foreach ($job in $Jobs) {
        $run = $runById[[string]$job.run_id]
        if (-not $run) { continue }
        # The workflow-job REST schema calls this created_at. Accept queued_at as well so
        # fixtures and compatible API versions can use the semantic name directly.
        $queued = ConvertTo-UtcDate $job.queued_at
        if (-not $queued) { $queued = ConvertTo-UtcDate $job.created_at }
        $jobStart = ConvertTo-UtcDate $job.started_at
        $jobEnd = ConvertTo-UtcDate $job.completed_at
        if (-not $jobEnd) { $jobEnd = $end }
        if ($jobStart) {
            $clipStart = [Math]::Max($jobStart.Ticks, $start.Ticks)
            $clipEnd = [Math]::Min($jobEnd.Ticks, $end.Ticks)
            $minutes = [Math]::Max(0, ($clipEnd - $clipStart) / [TimeSpan]::TicksPerMinute)
        } else { $minutes = 0 }
        $labels = @($job.labels | ForEach-Object { [string]$_ })
        $runnerName = [string]$job.runner_name
        if ($labels.Count -eq 0 -and $runnerByName.ContainsKey($runnerName)) {
            $labels = @($runnerByName[$runnerName].labels | ForEach-Object { [string]$_.name })
        }
        $band = if ($labels -contains 'verify') { 'verify' } elseif ($labels -contains 'gates') { 'gates' } else { 'other' }
        $workflow = [string]$run.name
        if (-not $workflow) { $workflow = [string]$run.path }
        $jobFacts += [pscustomobject]@{
            RunId = [string]$run.id; Workflow = $workflow; Band = $band; Minutes = [double]$minutes
            Queued = $queued; Started = $jobStart; Completed = ConvertTo-UtcDate $job.completed_at; Conclusion = [string]$job.conclusion
            Created = ConvertTo-UtcDate $run.created_at; RunStarted = ConvertTo-UtcDate $run.run_started_at
            RunCompleted = ConvertTo-UtcDate $run.updated_at
            RunAttempt = if ($job.run_attempt) { [int]$job.run_attempt } else { [int]$run.run_attempt }
        }
    }

    $capacityRows = @()
    foreach ($band in @('verify', 'gates', 'other')) {
        $runnerCount = [int]$onlineByBand[$band]
        $capacityRows += [pscustomobject]@{
            Repo = $RepoName; Band = $band; MachineMinutes = [double](($jobFacts | Where-Object Band -eq $band | Measure-Object Minutes -Sum).Sum)
            CapacityMinutes = [double]($runnerCount * $Days * 1440); RunnerCount = $runnerCount
        }
    }

    $daily = @()
    for ($offset = $Days - 1; $offset -ge 0; $offset--) {
        $day = $end.Date.AddDays(-$offset)
        $nextDay = $day.AddDays(1)
        $dayRuns = @($Runs | Where-Object {
            $created = ConvertTo-UtcDate $_.created_at
            $created -and $created -ge $day -and $created -lt $nextDay
        })
        $ids = @{}; foreach ($r in $dayRuns) { $ids[[string]$r.id] = $true }
        $dayJobs = @($jobFacts | Where-Object { $ids.ContainsKey($_.RunId) })
        $greenCount = @($dayRuns | Where-Object { $_.conclusion -eq 'success' }).Count
        $finishedCount = @($dayRuns | Where-Object { $_.status -eq 'completed' }).Count
        $daily += [pscustomobject]@{
            Date = $day.ToString('yyyy-MM-dd', [cultureinfo]::InvariantCulture); Runs = $dayRuns.Count
            MachineMinutes = [double](($dayJobs | Measure-Object Minutes -Sum).Sum)
            GreenPercent = if ($finishedCount -gt 0) { [double]($greenCount * 100 / $finishedCount) } else { $null }
        }
    }

    $workflowRows = @()
    foreach ($group in ($Runs | Group-Object { if ($_.name) { [string]$_.name } else { [string]$_.path } })) {
        $runMinutes = @()
        foreach ($run in $group.Group) {
            $a = ConvertTo-UtcDate $run.run_started_at
            $b = ConvertTo-UtcDate $run.updated_at
            if ($a -and $b -and $b -ge $a) { $runMinutes += [double](($b - $a).TotalMinutes) }
        }
        $workflowRows += [pscustomobject]@{
            Workflow = $group.Name; Runs = $group.Count
            Median = Get-Percentile -Values $runMinutes -Percentile 0.5
            P90 = Get-Percentile -Values $runMinutes -Percentile 0.9
            Maximum = if ($runMinutes.Count) { ($runMinutes | Measure-Object -Maximum).Maximum } else { $null }
            TotalMinutes = [double](($runMinutes | Measure-Object -Sum).Sum)
        }
    }

    # Queue waiting uses first attempts only. Rerun created_at is inherited and must never
    # inflate its wait.
    $waits = @($jobFacts | Where-Object {
        $_.RunAttempt -le 1 -and $_.Queued -and $_.Started -and $_.Started -ge $_.Queued
    } | ForEach-Object { [double](($_.Started - $_.Queued).TotalMinutes) })
    $queueBuckets = @(
        [pscustomobject]@{ Range = '0–1 min'; Count = @($waits | Where-Object { $_ -lt 1 }).Count },
        [pscustomobject]@{ Range = '1–5 min'; Count = @($waits | Where-Object { $_ -ge 1 -and $_ -lt 5 }).Count },
        [pscustomobject]@{ Range = '5–15 min'; Count = @($waits | Where-Object { $_ -ge 5 -and $_ -lt 15 }).Count },
        [pscustomobject]@{ Range = '15–60 min'; Count = @($waits | Where-Object { $_ -ge 15 -and $_ -lt 60 }).Count },
        [pscustomobject]@{ Range = '60+ min'; Count = @($waits | Where-Object { $_ -ge 60 }).Count }
    )
    # Required `verify` latency: per successful run, machine wait (queued ->
    # started) and the check itself (started -> completed) kept apart; grouped by UTC day of the
    # run's creation. A rerun's wait is skipped (inherited created_at); its check time still counts.
    $verifyDaily = @()
    $verifyRuns = @($jobFacts | Where-Object {
        $_.Workflow -eq 'verify' -and $_.Conclusion -eq 'success' -and
        $_.Queued -and $_.Started -and $_.Completed -and $_.Completed -ge $_.Started
    } | Group-Object RunId)
    $verifyByDay = @{}
    foreach ($g in $verifyRuns) {
        # The run starts with a light `reuse` job on the gates lane; the check is the job
        # that ends last. Wait = run's first queueing -> that job's start, so the `verify`
        # runner queue is counted as wait, not as check time.
        $first = $g.Group | Sort-Object Queued | Select-Object -First 1
        $last = $g.Group | Sort-Object Completed | Select-Object -Last 1
        if (-not $first.Created -or $first.Created -lt $start -or $first.Created -ge $end) { continue }
        $dayKey = $first.Created.ToString('yyyy-MM-dd', [cultureinfo]::InvariantCulture)
        if (-not $verifyByDay.ContainsKey($dayKey)) { $verifyByDay[$dayKey] = @() }
        $check = [double](($last.Completed - $last.Started).TotalMinutes)
        $wait = if ($last.RunAttempt -le 1 -and $last.Started -ge $first.Queued) { [double](($last.Started - $first.Queued).TotalMinutes) } else { $null }
        $verifyByDay[$dayKey] += [pscustomobject]@{ Wait = $wait; Check = $check; Total = if ($null -ne $wait) { $wait + $check } else { $null } }
    }
    foreach ($dayKey in ($verifyByDay.Keys | Sort-Object)) {
        $rows = @($verifyByDay[$dayKey])
        $waits = @($rows | Where-Object { $null -ne $_.Wait } | ForEach-Object { $_.Wait })
        $checks = @($rows | ForEach-Object { $_.Check })
        $totals = @($rows | Where-Object { $null -ne $_.Total } | ForEach-Object { $_.Total })
        $totalMedian = Get-Percentile -Values $totals -Percentile 0.5
        $verifyDaily += [pscustomobject]@{
            Date = $dayKey; Runs = $rows.Count
            WaitMedian = Get-Percentile -Values $waits -Percentile 0.5; WaitP90 = Get-Percentile -Values $waits -Percentile 0.9
            CheckMedian = Get-Percentile -Values $checks -Percentile 0.5; CheckP90 = Get-Percentile -Values $checks -Percentile 0.9
            TotalMedian = $totalMedian; TotalP90 = Get-Percentile -Values $totals -Percentile 0.9
            Red = ($null -ne $totalMedian -and $totalMedian -gt 10)
        }
    }
    return [pscustomobject]@{
        Repo = $RepoName; Runners = $runnerRows; Capacity = $capacityRows; Daily = $daily; VerifyLatency = $verifyDaily
        Workflows = $workflowRows; QueueMedian = Get-Percentile -Values $waits -Percentile 0.5
        QueueDistribution = $queueBuckets; QueueSamples = $waits.Count
    }
}

function ConvertTo-FlatApiItems {
    param($Pages, [string]$Property)
    $items = @()
    foreach ($page in @($Pages)) {
        if ($page -is [array]) { foreach ($inner in $page) { $items += @($inner.$Property) } }
        elseif ($page) { $items += @($page.$Property) }
    }
    return ,$items
}

function Invoke-GhJsonPages {
    param([string]$GhExe, [string]$Endpoint)
    $ErrorActionPreference = 'Continue'
    $output = & $GhExe api --paginate --slurp $Endpoint 2>&1
    $code = $LASTEXITCODE
    $script:ErrorActionPreference = 'Stop'
    if ($code -ne 0) { throw "gh api failed for $Endpoint (exit $code): $($output -join "`n")" }
    return ($output -join "`n") | ConvertFrom-Json -Depth 100
}

function Format-Number($Value, [int]$Digits = 1) {
    if ($null -eq $Value -or $Value -is [System.DBNull]) { return '—' }
    return ([double]$Value).ToString("N$Digits", [Globalization.CultureInfo]::InvariantCulture)
}

function Write-MarkdownTable($Rows, [string[]]$Columns) {
    if (@($Rows).Count -eq 0) { Write-Output '(no data)'; return }
    Write-Output ('| ' + ($Columns -join ' | ') + ' |')
    Write-Output ('|' + (($Columns | ForEach-Object { '---' }) -join '|') + '|')
    foreach ($row in $Rows) { Write-Output ('| ' + (($Columns | ForEach-Object { [string]$row.$_ }) -join ' | ') + ' |') }
}

if ($MyInvocation.InvocationName -ne '.') {
    $gh = if ($GhPath) {
        if (-not (Test-Path -LiteralPath $GhPath)) { throw "gh executable not found: $GhPath" }
        (Get-Item -LiteralPath $GhPath).FullName
    } else {
        $cmd = Get-Command gh -CommandType Application -ErrorAction Stop | Select-Object -First 1
        $cmd.Source
    }
    [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
    $since = $Now.ToUniversalTime().AddDays(-$Days).ToString('yyyy-MM-ddTHH:mm:ssZ', [cultureinfo]::InvariantCulture)
    foreach ($repoName in $Repo) {
        if ($repoName -notmatch '^[^/]+/[^/]+$') { throw "Invalid repository slug '$repoName'; expected owner/repo." }
        $encodedSince = [uri]::EscapeDataString(">=$since")
        $runnerPages = Invoke-GhJsonPages $gh "repos/$repoName/actions/runners?per_page=100"
        $runPages = Invoke-GhJsonPages $gh "repos/$repoName/actions/runs?created=$encodedSince&per_page=100"
        $runners = ConvertTo-FlatApiItems $runnerPages 'runners'
        $runs = ConvertTo-FlatApiItems $runPages 'workflow_runs'
        # The workflow-runs endpoint has no bulk-jobs companion. Keep the independent per-run
        # reads bounded and concurrent so a busy week does not take minutes to collect.
        $jobs = @($runs | ForEach-Object -Parallel {
            $endpoint = "repos/$using:repoName/actions/runs/$($_.id)/jobs?per_page=100"
            $ErrorActionPreference = 'Continue'
            $raw = & $using:gh api --paginate --slurp $endpoint 2>&1
            $code = $LASTEXITCODE
            if ($code -ne 0) { throw "gh api failed for $endpoint (exit $code): $($raw -join "`n")" }
            $pages = ($raw -join "`n") | ConvertFrom-Json -Depth 100
            foreach ($page in @($pages)) {
                if ($page -is [array]) { foreach ($inner in $page) { @($inner.jobs) } }
                elseif ($page) { @($page.jobs) }
            }
        } -ThrottleLimit 8)
        $data = Get-CiLoadReportData -RepoName $repoName -Days $Days -Now $Now -Runners $runners -Runs $runs -Jobs $jobs
        Write-Output "## $repoName — CI over the last $Days days (UTC)"
        Write-Output "### Runners"
        $runnerView = @($data.Runners | ForEach-Object { [pscustomobject]@{ Name=$_.Name; Labels=$_.Labels; online=$_.Online; busy=$_.Busy } })
        Write-MarkdownTable $runnerView @('Name','Labels','online','busy')
        Write-Output "### Load and capacity"
        $capacityView = @($data.Capacity | ForEach-Object { [pscustomobject]@{ Lane=$_.Band; 'Runners online'=$_.RunnerCount; 'Machine hours'=(Format-Number ($_.MachineMinutes / 60)); 'Capacity, h'=(Format-Number ($_.CapacityMinutes / 60) 0); 'Load, %'=if ($_.CapacityMinutes -gt 0) { Format-Number (100 * $_.MachineMinutes / $_.CapacityMinutes) } else { '—' } } })
        Write-MarkdownTable $capacityView @('Lane','Runners online','Machine hours','Capacity, h','Load, %')
        Write-Output "### By day"
        $dailyView = @($data.Daily | ForEach-Object { [pscustomobject]@{ Date=$_.Date; Runs=$_.Runs; 'Machine minutes'=(Format-Number $_.MachineMinutes); 'Green, %'=(Format-Number $_.GreenPercent) } })
        Write-MarkdownTable $dailyView @('Date','Runs','Machine minutes','Green, %')
        Write-Output "### By workflow"
        $workflowView = @($data.Workflows | ForEach-Object { [pscustomobject]@{ Workflow=$_.Workflow; Runs=$_.Runs; 'Median, min'=(Format-Number $_.Median); 'P90, min'=(Format-Number $_.P90); 'Maximum, min'=(Format-Number $_.Maximum); 'Total, min'=(Format-Number $_.TotalMinutes) } })
        Write-MarkdownTable $workflowView @('Workflow','Runs','Median, min','P90, min','Maximum, min','Total, min')
        Write-Output "### Required verify check: machine wait and the check itself (successful runs, target median ≤ 10 min)"
        $verifyView = @($data.VerifyLatency | ForEach-Object { [pscustomobject]@{ Date=$_.Date; Runs=$_.Runs; 'Wait, median'=(Format-Number $_.WaitMedian); 'Wait, p90'=(Format-Number $_.WaitP90); 'Check, median'=(Format-Number $_.CheckMedian); 'Check, p90'=(Format-Number $_.CheckP90); 'Total, median'=(Format-Number $_.TotalMedian); 'Total, p90'=(Format-Number $_.TotalP90); Signal=$(if ($_.Red) { 'RED: median > 10 min, tell the PM' } else { 'ok' }) } })
        Write-MarkdownTable $verifyView @('Date','Runs','Wait, median','Wait, p90','Check, median','Check, p90','Total, median','Total, p90','Signal')
        Write-Output "### Queue wait"
        Write-Output "Median: $(Format-Number $data.QueueMedian) min; sample: $($data.QueueSamples) first attempts."
        $queueView = @($data.QueueDistribution | ForEach-Object { [pscustomobject]@{ Wait=$_.Range; Runs=$_.Count } })
        Write-MarkdownTable $queueView @('Wait','Runs')
        Write-Output ''
    }
}
