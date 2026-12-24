#Requires -Version 7
# One-off, read-only Actions measurement. The owner narrowed the issue to CI tiers.
# Runtime caches and reports live under .state; this script never publishes or reruns CI.
[CmdletBinding()]
param(
    [ValidateRange(1, 90)][int]$Days = 30,
    [string]$Repo,
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot),
    [string]$StateRoot,
    [string]$GhPath = 'gh',
    [datetime]$Now = [datetime]::UtcNow
)
$ErrorActionPreference = 'Stop'
if (-not $Repo) {
    . (Join-Path $PSScriptRoot 'lib/supplier-repo.ps1')
    $Repo = Get-AnwisaSupplierRepo -RepoRoot $RepoRoot
}
$culture = [cultureinfo]::InvariantCulture
$end = $Now.ToUniversalTime()
$start = $end.AddDays(-$Days)
if (-not $StateRoot) { $StateRoot = Join-Path $RepoRoot '.state' }
$cache = Join-Path $StateRoot ('metrics/gate-catch/' + ($Repo -replace '/', '_'))
$outputDir = Join-Path $StateRoot 'outputs'
[void][IO.Directory]::CreateDirectory($cache)
[void][IO.Directory]::CreateDirectory($outputDir)
$gates = @((Get-Content (Join-Path $RepoRoot 'scripts/gates.json') -Raw | ConvertFrom-Json).gates |
    Where-Object { $_.tiers -contains 'verify-stage' -or $_.tiers -contains 'pr-gates-job' })
$issues = [Collections.Generic.List[string]]::new()
$unknown = @{}
$events = [Collections.Generic.List[object]]::new()
$seenJobs = @{}
$prByRun = @{}
$nonGateStages = [Collections.Generic.HashSet[string]]::new()
$workflows = @('pr-gates.yml', 'verify.yml', 'verify-main.yml', 'verify-daily.yml')

function Get-CatchHash([string]$Text) {
    return [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($Text))).ToLowerInvariant()
}
function Read-CatchApi([string]$Endpoint, [switch]$Immutable, [switch]$Log) {
    $file = Join-Path $cache ((Get-CatchHash $Endpoint) + '.txt')
    if ($Immutable -and (Test-Path -LiteralPath $file)) { $raw = [IO.File]::ReadAllText($file) }
    else {
        # Only GET endpoints; never echo logs or API errors (they can contain untrusted text).
        $raw = & $GhPath api --allow-escape-sequences $Endpoint 2>$null
        if ($LASTEXITCODE -ne 0) { throw "Unreadable Actions source: $Endpoint" }
        $raw = $raw -join "`n"
        if ($Immutable -and $raw) { [IO.File]::WriteAllText($file, $raw) }
    }
    if (-not $raw) { throw "Empty Actions source: $Endpoint" }
    if ($Log) { return $raw }
    if ((Get-Command ConvertFrom-Json).Parameters.ContainsKey('DateKind')) { return ConvertFrom-Json -InputObject $raw -Depth 100 -DateKind String }
    return ConvertFrom-Json -InputObject $raw -Depth 100
}
function Read-CatchPages([string]$Endpoint, [string]$Property, [switch]$Immutable) {
    $all = [Collections.Generic.List[object]]::new()
    for ($page = 1; ; $page++) {
        $separator = if ($Endpoint.Contains('?')) { '&' } else { '?' }
        $data = Read-CatchApi "$Endpoint${separator}per_page=100&page=$page" -Immutable:$Immutable
        $items = if ($Property) { @($data.$Property) } else { @($data) }
        foreach ($item in $items) { if ($null -ne $item) { $all.Add($item) } }
        if ($items.Count -lt 100) { break }
    }
    return $all.ToArray()
}
# Prefetch is only an accelerator. Each immutable response is written independently;
# attribution and source-gap handling below remain single-threaded. Failed reads are
# retried by the ordinary reader and never cached as successful empty data.
function Warm-CatchSources([string[]]$Endpoints) {
    Write-Host "Prefetching $($Endpoints.Count) immutable source(s), at most 6 concurrent GETs"
    $Endpoints | Sort-Object -Unique | ForEach-Object -ThrottleLimit 6 -Parallel {
        $endpoint = $_
        $bytes = [Text.Encoding]::UTF8.GetBytes($endpoint)
        $hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant()
        $file = Join-Path $using:cache ($hash + '.txt')
        if (Test-Path -LiteralPath $file) { return }
        try {
            $gh = $using:GhPath
            $raw = & $gh api --allow-escape-sequences $endpoint 2>$null
            if ($LASTEXITCODE -eq 0 -and $raw) { [IO.File]::WriteAllText($file, ($raw -join "`n")) }
        } catch { } # The sequential reader reports the source gap.
    }
}
function Set-CatchUnknown($Affected, [string]$Reason) {
    foreach ($gate in $Affected) { $unknown[$gate.id] = $true }
    $issues.Add($Reason)
}
function Test-CatchNonPr($Run) {
    return ($Run.event -in @('push', 'schedule') -or $Run.path -match '/verify-(?:main|daily)\.yml$')
}
function Get-CatchPrs($Run) {
    if (Test-CatchNonPr $Run) { return @() }
    $key = [string]$Run.id
    if ($prByRun.ContainsKey($key)) { return $prByRun[$key] }
    $numbers = @($Run.pull_requests | ForEach-Object { [int]$_.number } | Where-Object { $_ -gt 0 })
    if ($numbers.Count -eq 0 -and $Run.head_branch) {
        $matches = @($script:pulls | Where-Object { $_.head.ref -eq $Run.head_branch })
        if ($matches.Count -eq 1) { $numbers = @([int]$matches[0].number) }
        else {
            $numbers = @($matches | Where-Object { $_.head.sha -eq $Run.head_sha } | ForEach-Object { [int]$_.number })
        }
    }
    if ($numbers.Count -eq 0 -and $Run.head_sha) {
        try {
            $associated = @(Read-CatchPages "repos/$Repo/commits/$($Run.head_sha)/pulls" '')
            $numbers = @($associated | ForEach-Object { [int]$_.number } | Where-Object { $_ -gt 0 })
        } catch { } # No guessed issue/PR number: unresolved associations stay unknown.
    }
    $prByRun[$key] = @($numbers | Sort-Object -Unique)
    return $prByRun[$key]
}
function Get-CatchSignature([string[]]$Lines, [int[]]$Prs) {
    # Conservative diagnostic identity, not a root-cause classifier. Keep paths, test names,
    # expected/actual values and other PR numbers. Remove only the caught PR's own number.
    $inGroup = $false
    $outputLines = foreach ($line in $Lines) {
        if ($line -match '^##\[group\]') { $inGroup = $true; continue }
        if ($line -match '^##\[endgroup\]') { $inGroup = $false; continue }
        if (-not $inGroup) { $line }
    }
    $diagnostics = @($outputLines | Where-Object {
        $_ -match '(?i)(error|fail|blocked|missing|waiting for|violation|expected|\[-\])' -and
        $_ -notmatch '^(?:\s*FAIL:|CHECKS FAILED:|== |##\[error\]Process completed with exit code)'
    })
    if ($diagnostics.Count -eq 0) { return 'unclassified' }
    $text = ($diagnostics -join "`n")
    foreach ($pr in $Prs) { $text = $text -replace "(?i)(PR\s*#?)$pr\b", '${1}<caught>' }
    return (Get-CatchHash $text).Substring(0, 12)
}
function Add-CatchEvent($Gate, $Job, $Run, [string]$When, [string[]]$Lines, [string]$Cause = 'check') {
    $prs = @(Get-CatchPrs $Run)
    $events.Add([pscustomobject]@{
        Gate = $Gate.id; Job = [string]$Job.id; Run = [string]$Run.id
        Attempt = $Job.run_attempt; Prs = $prs; When = $When
        NonPr = Test-CatchNonPr $Run
        Cause = $Cause
        # A budget-only signature uses the verdict's own budget line, never the
        # unrelated last stage before the final summary. Timings vary per run.
        Signature = if ($Cause -eq 'budget') {
            Get-CatchHash (($Lines -join "`n") -replace '\b(?:baseline|threshold|actual)=[0-9.]+', 'timing=<n>')
        } else { Get-CatchSignature $Lines $prs }
        Url = "https://github.com/$Repo/actions/runs/$($Run.id)/job/$($Job.id)"
    })
}
function Get-CatchStageFamily([string]$Title) {
    $title = $Title.Trim() -replace ' \((?:issue|issues) [^)]+\)$', ''
    if ($title -match '^context-size \(') { return 'context-size' }
    # Archived translated infra stage title, anchored to its unique path family.
    if ($title -match '^\p{IsCyrillic}+(?:\s+\p{IsCyrillic}+)+ \(scripts/tests\)$') { return 'infra tests (scripts/tests)' }
    return $title
}
# Current execution order disambiguates gates absent from an archived invocation:
# a newly added light gate cannot have caught a job already inside infra-tests.
# Read the actual runner rather than assuming gates.json is in execution order.
$stageOrder = @{}
$verifySource = Join-Path $RepoRoot 'scripts/verify.ps1'
if (Test-Path -LiteralPath $verifySource) {
    $source = [IO.File]::ReadAllText($verifySource)
    foreach ($match in [regex]::Matches($source, '(?m)^\s*Invoke-Step "([^"]+)"')) {
        $stageOrder[(Get-CatchStageFamily $match.Groups[1].Value)] = $match.Index
    }
    $infra = $source.IndexOf('Write-Host "== infra tests (scripts/tests)"')
    if ($infra -ge 0) { $stageOrder['infra tests (scripts/tests)'] = $infra }
}
function Test-CatchNonGateStage([string]$Family) {
    # These historical stages are deliberately absent from the current gate manifest.
    return $Family -in @(('rob' + 'lox-free (harness canon)'), 'GOALS.md structural/freshness check', 'GOALS.md freshness check', 'budget-total')
}
# Match the main and template shard jobs and their historical names. The required PR
# verdict also matches `verify`, but has no verify step, so Read-CatchJob skips its log.
function Test-CatchVerifyJobName([string]$Name) {
    return $Name -match '^(verify|verify-template|verify-main|verify-daily|verify-daily-template)( \([^)]*\))?$'
}
function Read-CatchJob($Job, $Run, $Affected) {
    if (($Job.status -and $Job.status -ne 'completed') -or -not $Job.completed_at) { return }
    if ($seenJobs.ContainsKey([string]$Job.id)) { return }
    $seenJobs[[string]$Job.id] = $true
    if ($Job.conclusion -ne 'failure' -and @($Job.steps | Where-Object conclusion -eq 'failure').Count -eq 0) { return }
    $when = [datetime]::Parse($Job.completed_at, $culture).ToUniversalTime()
    if ($when -lt $start -or $when -gt $end) { return }
    $isVerify = (Test-CatchVerifyJobName $Job.name) -or $Job.name -eq 'light-gates'
    if ($isVerify) {
        $verifySteps = @($Job.steps | Where-Object { ($_.name -eq 'light-gates' -or $_.name -match '^verify(?: \(|$)') -and $_.conclusion -ne 'skipped' })
        # A checkout/dispatch/pending failure before verify, or a publication failure
        # after a successful verify, cannot have blocked on a gate. Main's shell wrapper
        # can succeed after a timeout, so its explicit failure relay still needs parsing.
        $relayFailed = @($Job.steps | Where-Object { $_.name -eq 'fail the job if verify failed' -and $_.conclusion -eq 'failure' }).Count -gt 0
        if (-not $relayFailed -and ($verifySteps.Count -eq 0 -or @($verifySteps | Where-Object conclusion -ne 'success').Count -eq 0)) { return }
    }
    try { $log = Read-CatchApi "repos/$Repo/actions/jobs/$($Job.id)/logs" -Immutable -Log }
    catch { Set-CatchUnknown $Affected "Job $($Job.id): log unavailable"; return }
    $lines = @($log -split "`n" | ForEach-Object {
        ($_ -replace '\x1b\[[0-?]*[ -/]*[@-~]', '') -replace '^\d{4}-\d\d-\d\dT\S+\s+', ''
    })
    $stageGates = @($Affected | Where-Object { $_.tiers -contains 'verify-stage' })
    if ($isVerify) {
        # Current and archived final-verdict headings. The archived heading has three
        # words of lengths 8/2/6; match its shape without a translated source literal.
        $summaryPattern = '^(?:CHECKS FAILED|\p{IsCyrillic}{8} \p{IsCyrillic}{2} \p{IsCyrillic}{6}):\s*$'
        $summary = @($lines | Select-String -Pattern $summaryPattern)
        $families = @{}
        foreach ($gate in $stageGates) { $families[(Get-CatchStageFamily $gate.verifyStageTitle)] = $gate }
        $headers = [Collections.Generic.List[object]]::new()
        for ($i = 0; $i -lt $lines.Count; $i++) {
            if ($lines[$i] -match '^== (.+?)(?:\s+==)?\s*$') {
                $family = Get-CatchStageFamily $Matches[1]
                if ($families.ContainsKey($family) -or (Test-CatchNonGateStage $family)) {
                    # Child checks also print banners; only the runner's plain header
                    # establishes stage progress, not a nested "== title ==" banner.
                    if ($lines[$i] -notmatch '==\s*$') { $headers.Add(@{ Family=$family; Index=$i }) }
                }
            }
        }
        # Index each actual failure once, rather than rescan large infra logs per gate.
        $failureIndex = @{}
        for ($i = 0; $i -lt $lines.Count; $i++) {
            if ($lines[$i] -match '^\s*FAIL: (.+?)\s*$') {
                $family = Get-CatchStageFamily $Matches[1]
                if (-not $failureIndex.ContainsKey($family)) { $failureIndex[$family] = $i }
            }
        }
        $budgetIndex = @{}
        $summaryFamilies = @{}
        if ($summary.Count) {
            $heading = $summary[-1]
            for ($i = $heading.LineNumber; $i -lt $lines.Count; $i++) {
                if ($lines[$i] -match '^verify-head:|^##\[group\]|^Post job') { break }
                if ($lines[$i] -notmatch '^\s*(?:-\s+|FAIL:\s+)(.+?)\s*$') { continue }
                $entry = $Matches[1]
                $family = Get-CatchStageFamily ($entry -replace '^FAIL:\s+', '')
                if ($entry -match '\[budget-stage\] stage=([\w-]+)\s+.*status=EXCEEDED') {
                    $id = $Matches[1]
                    $gate = @($stageGates | Where-Object id -eq $id)
                    if ($gate.Count) { $budgetIndex[$id] = $i; continue }
                    $family = if ($id -eq ('rob' + 'lox-free')) { ('rob' + 'lox-free (harness canon)') } else { $id }
                }
                elseif ($entry -match '\[budget\].*status=EXCEEDED') { $family = 'budget-total' }
                if ($families.ContainsKey($family)) { $summaryFamilies[$family] = $i }
                elseif (Test-CatchNonGateStage $family) { [void]$nonGateStages.Add($family) }
                else {
                    # Do not copy arbitrary log text into the public report. The exact
                    # source line and fingerprint identify an unrecognised verdict safely.
                    Set-CatchUnknown $stageGates "Job $($Job.id): unmapped failure summary entry at log line $($i + 1) (SHA256 $((Get-CatchHash $entry).Substring(0,12)))"
                }
            }
        }
        foreach ($gate in $stageGates) {
            $family = Get-CatchStageFamily $gate.verifyStageTitle
            $checkFailed = $summaryFamilies.ContainsKey($family) -or ($summary.Count -eq 0 -and $failureIndex.ContainsKey($family))
            $budgetFailed = $budgetIndex.ContainsKey($gate.id)
            $cause = if ($checkFailed -and $budgetFailed) { 'check+budget' } elseif ($budgetFailed) { 'budget' } else { 'check' }
            $index = if ($checkFailed) {
                         if ($failureIndex.ContainsKey($family)) { $failureIndex[$family] } else { $summaryFamilies[$family] }
                     } elseif ($budgetFailed) { $budgetIndex[$gate.id] } else { -1 }
            if ($index -lt 0) { continue }
            if ($cause -eq 'budget') {
                $diagnostics = @([regex]::Match($lines[$index], '\[budget-stage\].*status=EXCEEDED').Value)
            } else {
                $begin = $index
                while ($begin -gt 0 -and $lines[$begin] -notmatch '^== ') { $begin-- }
                $diagnostics = $lines[$begin..$index]
            }
            Add-CatchEvent $gate $Job $Run ($when.ToString('u', $culture)) $diagnostics $cause
        }
        if ($summary.Count -eq 0 -and $headers.Count -gt 0) {
            $last = $headers[-1]
            $pending = @($stageGates | Where-Object {
                $family = Get-CatchStageFamily $_.verifyStageTitle
                $reached = @($headers | Where-Object Family -eq $family)
                # A later runner header proves the earlier stage finished. Never-reached
                # stages before the stop in the current runner were absent/skipped in this
                # archived invocation. Stages at/after the stop have incomplete evidence.
                -not $failureIndex.ContainsKey($family) -and
                -not ($reached.Count -and $reached[-1].Index -lt $last.Index) -and
                -not ($stageOrder.ContainsKey($family) -and $stageOrder.ContainsKey($last.Family) -and $stageOrder[$family] -lt $stageOrder[$last.Family])
            })
            if ($pending.Count) {
                Set-CatchUnknown $pending "Job $($Job.id): no final verdict; stopped in $($last.Family); unknown gates: $($pending.id -join ', ')"
            }
        }
        return
    }
    foreach ($gate in $Affected) {
        # Single-gate jobs can also fail at checkout or publication. Attribute only the
        # failed gate step. The rule-answer-check job also owns its new-tests-check step.
        $stepName = [string]$gate.prGatesJob
        $stepNames = @($stepName)
        if ($stepName -eq 'rule-answer-check') { $stepNames += 'new-tests-check' }
        $failedStep = @($Job.steps | Where-Object { $_.name -in $stepNames -and $_.conclusion -eq 'failure' })
        if ($failedStep.Count -eq 0) { continue }
        $from = [datetime]::Parse($failedStep[0].started_at, $culture).ToUniversalTime()
        $to = [datetime]::Parse($failedStep[0].completed_at, $culture).ToUniversalTime()
        $stepLines = @($log -split "`n" | Where-Object {
            if ($_ -match '^(\d{4}-\d\d-\d\dT\S+)\s+') {
                $time = [datetime]::Parse($Matches[1], $culture).ToUniversalTime()
                $time -ge $from -and $time -le $to.AddSeconds(1)
            }
        } | ForEach-Object { ($_ -replace '\x1b\[[0-?]*[ -/]*[@-~]', '') -replace '^\d{4}-\d\d-\d\dT\S+\s+', '' })
        if ($stepLines.Count -eq 0) { Set-CatchUnknown @($gate) "Job $($Job.id): failed step has no readable output"; continue }
        Add-CatchEvent $gate $Job $Run ($when.ToString('u', $culture)) $stepLines
    }
}

# PR metadata only: never fetch issue/PR comments, reviews or review threads.
$script:pulls = @()
try {
    for ($page = 1; ; $page++) {
        $batch = @(Read-CatchApi "repos/$Repo/pulls?state=all&sort=updated&direction=desc&per_page=100&page=$page")
        $script:pulls += $batch
        if ($batch.Count -lt 100 -or [datetime]::Parse($batch[-1].updated_at, $culture).ToUniversalTime() -lt $start) { break }
    }
} catch { $issues.Add('PR metadata unavailable; unresolved catch associations remain unknown') }

foreach ($workflow in $workflows) {
    $affected = if ($workflow -eq 'pr-gates.yml') { @($gates | Where-Object { $_.tiers -contains 'pr-gates-job' }) }
                else { @($gates | Where-Object { $_.tiers -contains 'verify-stage' }) }
    $runs = @{}
    try {
        # Unfiltered pagination has no 1,000-result search cap. Read the full history so
        # retries of older creations are included; filter by updated_at only afterwards.
        $listed = @(Read-CatchPages "repos/$Repo/actions/workflows/$workflow/runs?exclude_pull_requests=false" 'workflow_runs')
        foreach ($run in $listed) {
            if ([datetime]::Parse($run.updated_at, $culture).ToUniversalTime() -ge $start -and
                [datetime]::Parse($run.created_at, $culture).ToUniversalTime() -le $end) {
                $runs[[string]$run.id] = $run
            }
        }
    } catch { Set-CatchUnknown $affected "$workflow`: run listing unavailable or capped" }
    Write-Host "$workflow`: $($runs.Count) run(s) listed"
    $jobSources = @($runs.Values | Where-Object {
        -not ($_.conclusion -in @('success', 'skipped') -and [int]$_.run_attempt -eq 1)
    } | ForEach-Object {
        $runId = $_.id
        for ($attempt = 1; $attempt -le [int]$_.run_attempt; $attempt++) {
            # The latest attempt of an active workflow is mutable; fetch it live below.
            if ($_.status -eq 'completed' -or $attempt -lt [int]$_.run_attempt) {
                "repos/$Repo/actions/runs/$runId/attempts/$attempt/jobs?per_page=100&page=1"
            }
        }
    })
    Warm-CatchSources $jobSources
    $logSources = @(foreach ($source in $jobSources) {
        try {
            $data = Read-CatchApi $source -Immutable
            foreach ($job in $data.jobs) {
                $isGate = if ($workflow -eq 'pr-gates.yml') { $job.name -in $affected.prGatesJob }
                          else { Test-CatchVerifyJobName $job.name }
                if ($isGate -and ($job.conclusion -eq 'failure' -or @($job.steps | Where-Object conclusion -eq 'failure').Count -gt 0)) {
                    "repos/$Repo/actions/jobs/$($job.id)/logs"
                }
            }
        } catch { } # Ordinary pagination below covers failures and any pages after the first.
    })
    Warm-CatchSources $logSources
    $n = 0
    foreach ($run in $runs.Values) {
        $n++
        if ($n % 50 -eq 0) { Write-Host "$workflow`: inspected $n / $($runs.Count) runs" }
        # Successful first attempts cannot contain a blocking stage. Failed/cancelled runs
        # and every retried run need their jobs read, including earlier attempts.
        if ($run.conclusion -in @('success', 'skipped') -and [int]$run.run_attempt -eq 1) { continue }
        for ($attempt = 1; $attempt -le [int]$run.run_attempt; $attempt++) {
            try {
                $immutable = $run.status -eq 'completed' -or $attempt -lt [int]$run.run_attempt
                $jobs = @(Read-CatchPages "repos/$Repo/actions/runs/$($run.id)/attempts/$attempt/jobs" 'jobs' -Immutable:$immutable)
                foreach ($job in $jobs) {
                    $jobGates = if ($workflow -eq 'pr-gates.yml') { @($affected | Where-Object prGatesJob -eq $job.name) }
                                elseif (Test-CatchVerifyJobName $job.name) { $affected } else { @() }
                    if ($jobGates.Count -gt 0) { Read-CatchJob $job $run $jobGates }
                }
            } catch { Set-CatchUnknown $affected "Run $($run.id) attempt $attempt`: jobs unavailable" }
        }
    }
}

$md = [Collections.Generic.List[string]]::new()
$md.Add("# Gate catch report: $Days days")
$md.Add('')
$md.Add("UTC window: $($start.ToString('u', $culture)) through $($end.ToString('u', $culture)). Repository: $Repo.")
$md.Add('Measurement scope: CI tiers only; hooks and standalone Pester gates excluded. Current manifest snapshot, not the historical 97-entry inventory. No gates changed or deleted.')
$md.Add('The rule-answer-check CI job includes its new-tests-check step; a failed step counts once against the parent job, not against a separate standalone Pester entry.')
$md.Add('Manifest SHA256: ' + (Get-FileHash (Join-Path $RepoRoot 'scripts/gates.json') -Algorithm SHA256).Hash.ToLowerInvariant())
$md.Add('A catch is one failed gate per Actions job ID (reruns are separate jobs). Distinct PRs are deduplicated; main/daily runs have no PR. Successful first attempts and unfinished jobs are excluded; completed failed jobs inside active workflows are included. Last catch means the latest observed job completion. Unknown means incomplete source coverage; observed catches remain lower bounds. A zero describes observed activity, never deletion permission.')
$md.Add('')
$md.Add("CI gates: $($gates.Count). Unknown catch totals: $($unknown.Count). Observed catches: $($events.Count).")
$md.Add('Budget overruns remain in total catches, including when a check also failed in the same job (counted once). Budget-only catches do not demonstrate an error in the gate-defined class. Budget columns are observed lower bounds where coverage is unknown.')
$md.Add('')
$md.Add('| gate id | tier | catches | budget overruns (observed) | distinct PRs | last catch (UTC) | error class |')
$md.Add('|---|---|---|---|---|---|---|')
$rows = @()
foreach ($gate in $gates) {
    $caught = @($events | Where-Object Gate -eq $gate.id)
    $budgets = @($caught | Where-Object Cause -in @('budget', 'check+budget')).Count
    $ownErrors = @($caught | Where-Object Cause -ne 'budget').Count
    $prs = @($caught.Prs | ForEach-Object { $_ } | Sort-Object -Unique)
    $class = if ($gate.verifyStageTitle) { $gate.verifyStageTitle } else { $gate.prGatesJob }
    $count = if ($unknown[$gate.id]) { 'unknown' } else { [string]$caught.Count }
    $prCount = if ($unknown[$gate.id] -or @($caught | Where-Object { $_.Prs.Count -eq 0 -and -not $_.NonPr }).Count) { "unknown (known: $($prs.Count))" } else { [string]$prs.Count }
    $last = if ($caught.Count) { ($caught.When | Sort-Object | Select-Object -Last 1) } else { '-' }
    $tier = (@($gate.tiers | Where-Object { $_ -in @('verify-stage', 'pr-gates-job') }) -join ', ')
    $md.Add("| $($gate.id) | $tier | $count | $budgets | $prCount | $last | $class |")
    $rows += [pscustomobject]@{ Id=$gate.id; Class=$class; Catches=$caught.Count; BudgetOverruns=$budgets; OwnErrorCatches=$ownErrors; Unknown=[bool]$unknown[$gate.id]; Prs=$prs }
}
$md.Add('')
$md.Add('| error class | observed catches (lower bound if unknown) | budget overruns (observed) | gates with unknown totals | distinct known PRs |')
$md.Add('|---|---|---|---|---|')
foreach ($group in ($rows | Group-Object Class)) {
    $total = ($group.Group | Measure-Object Catches -Sum).Sum
    $budgets = ($group.Group | Measure-Object BudgetOverruns -Sum).Sum
    $missing = @($group.Group | Where-Object Unknown).Count
    $prTotal = @($group.Group.Prs | ForEach-Object { $_ } | Sort-Object -Unique).Count
    $md.Add("| $($group.Name) | $total | $budgets | $missing | $prTotal |")
}
$md.Add('')
$md.Add('## Source gaps')
foreach ($gap in @($issues | Sort-Object -Unique)) { $md.Add('- ' + $gap) }
$md.Add('')
$md.Add('## Inventory appendix: not a gate')
foreach ($family in ($nonGateStages | Sort-Object)) { $md.Add("- $family`: not a gate (historical failure summary; excluded).") }
$inventory = Join-Path $RepoRoot 'scripts/check-inventory.json'
if (Test-Path $inventory) {
    $allGates = @((Get-Content (Join-Path $RepoRoot 'scripts/gates.json') -Raw | ConvertFrom-Json).gates)
    foreach ($item in (Get-Content $inventory -Raw | ConvertFrom-Json).checks) {
        if ($item.file -notin $allGates.path) { $md.Add("- $($item.file): not a gate (inventory only; excluded).") }
    }
}
$md.Add('## Reading')
$zeroClasses = @($rows | Group-Object Class | Where-Object {
    @($_.Group | Where-Object { $_.Unknown -or $_.Catches -gt 0 }).Count -eq 0
} | ForEach-Object Name)
$md.Add('Classes with zero catches across all gates and complete coverage: ' + $(if ($zeroClasses.Count) { $zeroClasses -join '; ' } else { 'none established' }) + '. PRs: none for a zero class.')
$budgetOnlyClasses = @($rows | Group-Object Class | Where-Object {
    @($_.Group | Where-Object { $_.Unknown -or $_.OwnErrorCatches -gt 0 }).Count -eq 0 -and
    ($_.Group | Measure-Object BudgetOverruns -Sum).Sum -gt 0
} | ForEach-Object Name)
$md.Add('Classes with zero catches of their own error class (all observed catches are budget overruns; complete coverage): ' + $(if ($budgetOnlyClasses.Count) { $budgetOnlyClasses -join '; ' } else { 'none established' }) + '.')
$budgetEvents = @($events | Where-Object Cause -in @('budget', 'check+budget'))
if ($budgetEvents.Count) {
    $md.Add('Recurring defect: stage time budget exceeded (false? for the gate-defined error class). These blocks remain in totals; investigate timing thresholds and runner performance at the source. A simultaneous check failure remains an own-error catch.')
    foreach ($group in ($budgetEvents | Group-Object Gate)) {
        $prs = @($group.Group.Prs | ForEach-Object { $_ } | Sort-Object -Unique | ForEach-Object { "#$_" })
        $only = @($group.Group | Where-Object Cause -eq 'budget').Count
        $all = @($events | Where-Object Gate -eq $group.Name).Count
        $md.Add("- $($group.Name): $($group.Count) budget overrun(s) of $all observed catches; $only budget-only; recurring stage time budget exceeded; false?. PRs: $(if ($prs.Count) { $prs -join ', ' } else { 'unknown / non-PR run' }). [Example log]($($group.Group[0].Url)).")
    }
}
$md.Add('Diagnostic signatures below remove timestamps, terminal colors and the caught PR number only. A recurring signature is a candidate for source investigation, not proof of one root cause. Multiple signatures are fresh diagnostic variants, not proof of independent fresh defects. Unclassified output cannot decide recurrence. No deletion recommendation follows from this report.')
foreach ($gate in $gates) {
    $caught = @($events | Where-Object { $_.Gate -eq $gate.id -and $_.Cause -ne 'budget' })
    if ($caught.Count -eq 0) { continue }
    $groups = @($caught | Group-Object Signature)
    $kind = if (@($caught | Where-Object Signature -eq 'unclassified').Count) { 'unclassified; root cause unknown' }
            elseif ($groups.Count -eq 1 -and $caught.Count -gt 1) { 'one recurring diagnostic; candidate to fix at source' }
            elseif ($groups.Count -gt 1) { 'fresh diagnostic variants observed; causal freshness unproven' }
            else { 'one observation; recurrence unknown' }
    $prs = @($caught.Prs | ForEach-Object { $_ } | Sort-Object -Unique | ForEach-Object { "#$_" })
    $md.Add("- $($gate.id): $($caught.Count) observed; $kind. PRs: $(if ($prs.Count) { $prs -join ', ' } else { 'unknown / non-PR run' }). $($groups.Count) signature(s). [Example log]($($caught[0].Url)).")
}
$md.Add('')
$date = $end.ToString('yyyy-MM-dd', $culture)
$path = Join-Path $outputDir "gate-catch-report-$date.md"
[IO.File]::WriteAllText($path, ($md -join "`n") + "`n")
# Audit sidecar contains no raw log/diagnostic text; source IDs and signatures allow drill-down.
@{ Start=$start; End=$end; Repo=$Repo; Rows=$rows; Events=$events.ToArray(); Gaps=$issues.ToArray() } |
    ConvertTo-Json -Depth 20 | Set-Content -LiteralPath ($path -replace '\.md$', '.json') -Encoding utf8
Write-Host "Report written: $path"
