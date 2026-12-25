# Weekly per-check cost/catch audit. Read-only Actions/PR/issue API calls;
# the only writes are, with -PostComment, the report comment on the audit issue and that issue
# itself when the repository has none yet. Both issues the audit uses carry the label `journal`
# and are found by exact title, so the script names no issue number of any repository.
# The supplier repository accepts no automatically filed issues or automated report comments on
# issues (ADR-014): -PostComment is refused for it before any API call, and its weekly workflow
# writes the report to the job summary with -OutFile instead.
[CmdletBinding()]
param(
    [string]$Repo,
    [string]$GhPath,
    [int]$CiRunSample = 10,
    [int]$FullRunSample = 3,
    [int]$FixAttributionSample = 5,
    [int]$LaterSuccessSample = 1,
    [Nullable[datetime]]$NowUtc,
    [switch]$PostComment,
    [string]$OutFile,
    [scriptblock]$ApiReader,
    [scriptblock]$Commenter
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
. "$PSScriptRoot\lib\gh-encoding.ps1"
. "$PSScriptRoot\lib\gh.ps1"
. "$PSScriptRoot\lib\issue-intake.ps1"
. "$PSScriptRoot\lib\verify-frequency-audit.ps1"

$script:AuditIssueTitle = 'Verify frequency audit journal'
# The local verify journal: an issue whose comments record local verify runs.
$script:LocalJournalIssueTitle = 'Local verify timings journal'

function Invoke-AuditApi {
    param([Parameter(Mandatory)][string]$Path, [string]$Jq, [switch]$Paginate)
    if ($ApiReader) { return (& $ApiReader $Path $Jq $Paginate) }
    $args = @('api', $Path, '-H', 'Accept: application/vnd.github+json')
    if ($Paginate) { $args += '--paginate' }
    if ($Jq) {
        $jqSwitch = '-' + '-jq'
        $args += $jqSwitch
        $args += $Jq
    }
    $reply = Invoke-Gh -GhExe $script:GhExe -GhArgs $args
    if ($reply.ExitCode -ne 0) { throw "gh api $Path failed (exit $($reply.ExitCode)): $($reply.StdErr) $($reply.Output)" }
    return @($reply.Output -split "`r?`n")
}

function Get-AuditRuns {
    param([string]$RepoSlug, [string]$Workflow, [datetime]$From, [datetime]$To)
    $range = '{0}..{1}' -f $From.ToString('yyyy-MM-ddTHH:mm:ssZ', [cultureinfo]::InvariantCulture), $To.ToString('yyyy-MM-ddTHH:mm:ssZ', [cultureinfo]::InvariantCulture)
    $jq = '.workflow_runs[] | {id,conclusion,status,event,created_at,head_sha,pull_requests:[.pull_requests[].number]} | @json'
    $raw = Invoke-AuditApi -Path "repos/$RepoSlug/actions/workflows/$Workflow/runs?per_page=100&created=$range" -Jq $jq -Paginate
    return @($raw | ForEach-Object { if ("$_".Trim()) { "$_" | ConvertFrom-Json } })
}

function Get-AuditJobAndLog {
    param([string]$RepoSlug, [long]$RunId, [string]$ExpectedJob, [switch]$Lanes)
    $jq = '.jobs[] | {id,name,conclusion,started_at,completed_at} | @json'
    $rawJobs = Invoke-AuditApi -Path "repos/$RepoSlug/actions/runs/$RunId/jobs?per_page=100" -Jq $jq
    $jobs = @($rawJobs | ForEach-Object { if ("$_".Trim()) { "$_" | ConvertFrom-Json } })
    # -Lanes: a run split into lane and shard jobs (issue 4058) is read as one run from all of
    # them - the daily's `verify-daily (k/n)` and `verify-daily-template (k/n)` jobs, and the PR
    # check's `verify (main)` and `verify-template (k/n)` jobs; a historical single-job run is the one-job
    # case of the same rule.
    if ($Lanes) {
        return Get-VerifyFrequencyLaneRunLog -Jobs $jobs -JobName $ExpectedJob -LogReader {
            param($JobId) @(Invoke-AuditApi -Path "repos/$RepoSlug/actions/jobs/$JobId/logs")
        }
    }
    $job = $jobs | Where-Object { $_.name -eq $ExpectedJob } | Select-Object -First 1
    if (-not $job) { return $null }
    $log = Invoke-AuditApi -Path "repos/$RepoSlug/actions/jobs/$($job.id)/logs"
    return [pscustomobject]@{ Job = $job; Lines = @($log); Timings = (Get-VerifyFrequencyTimingBlock -LogLines @($log)) }
}

function Get-AuditJobs {
    param([string]$RepoSlug, [long]$RunId)
    $jq = '.jobs[] | {id,name,conclusion,started_at,completed_at,steps:[.steps[] | {name,conclusion,started_at,completed_at}]} | @json'
    $raw = Invoke-AuditApi -Path "repos/$RepoSlug/actions/runs/$RunId/jobs?per_page=100" -Jq $jq
    return @($raw | ForEach-Object { if ("$_".Trim()) { "$_" | ConvertFrom-Json } })
}

# The number of the `journal` issue with exactly this title, 0 when the repository has none. The
# label is part of the match because anyone can open an issue with the same title in a public
# repository, but only a maintainer can label it. A closed issue counts, an open one wins.
function Find-AuditJournalIssue {
    param([string]$RepoSlug, [string]$Title)
    $jq = '.[] | select(.pull_request == null) | {number,title,state} | @json'
    $raw = Invoke-AuditApi -Path "repos/$RepoSlug/issues?labels=journal&state=all&per_page=100" -Jq $jq -Paginate
    $found = @($raw | ForEach-Object { if ("$_".Trim()) { "$_" | ConvertFrom-Json } } |
        Where-Object { $_.title -ceq $Title } |
        Sort-Object { $_.state -ne 'open' }, { [int]$_.number })
    if ($found.Count -eq 0) { return 0 }
    return [int]$found[0].number
}

function New-AuditIssue {
    param([string]$RepoSlug)
    $body = 'Permanent journal: `scripts/verify-frequency-audit.ps1 -PostComment` posts its weekly report here as a comment. ' +
        'The audit finds this issue by its exact title and the label `journal`; keep both.'
    $r = New-IntakeIssue -PipelineOwn -GhExe $script:GhExe -Repo $RepoSlug -Title $script:AuditIssueTitle -Body $body `
        -Labels @('journal', 'type:process', 'area:tooling')
    if ($r.ExitCode -ne 0 -or -not $r.Number) { throw "gh issue create --repo $RepoSlug failed: $($r.Output) $($r.StdErr)" }
    Write-Host "OK: opened the audit issue #$($r.Number)"
    return [int]$r.Number
}

function Get-AuditLocalJournal {
    param([string]$RepoSlug, [datetime]$From, [datetime]$To)
    $journalIssue = Find-AuditJournalIssue -RepoSlug $RepoSlug -Title $script:LocalJournalIssueTitle
    $raw = @()
    if ($journalIssue) {
        $jq = '.[] | {id,created_at,body} | @json'
        $raw = Invoke-AuditApi -Path "repos/$RepoSlug/issues/$journalIssue/comments?per_page=100" -Jq $jq -Paginate
    }
    else { Write-Host "NOTICE: $RepoSlug has no '$script:LocalJournalIssueTitle' issue; the report has no local verify timings" }
    $blocks = [System.Collections.Generic.List[object]]::new()
    $failed = [System.Collections.Generic.List[object]]::new()
    $unclassifiedFailed = 0
    foreach ($line in $raw) {
        if (-not "$line".Trim()) { continue }
        $comment = "$line" | ConvertFrom-Json
        $created = [datetime]$comment.created_at
        if ($created -lt $From -or $created -ge $To) { continue }
        $body = [string]$comment.body
        # English or legacy Russian journal heading/result label.
        $kind = Get-VerifyFrequencyJournalCommentKind -Body $body
        if (-not $kind.IsTimingJournal) { continue }
        $block = Get-VerifyFrequencyJournalTimingBlock -Lines @($body -split "`r?`n")
        if ($block.Count -gt 0) { $blocks.Add($block) }
        if ($kind.IsFailed) {
            $redNames = @(Get-VerifyFrequencyRedNames -LogLines @($body -split "`r?`n"))
            if ($redNames.Count -gt 0) { $failed.Add([pscustomobject]@{ Id = $comment.id; Names = $redNames }) }
            else { $unclassifiedFailed++ }
        }
    }
    return [pscustomobject]@{ Blocks = $blocks; Failed = $failed; UnclassifiedFailed = $unclassifiedFailed }
}

function Get-RunCheckFailures {
    param([string[]]$LogLines, [hashtable]$StageIdByTitle)
    $names = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($test in @(Get-VerifyFrequencyRedNames -LogLines $LogLines)) {
        $file = if ($test -like '*.tests.ps1') { $test } else { "$test.tests.ps1" }
        [void]$names.Add("scripts/tests/$file")
    }
    foreach ($line in $LogLines) {
        if ($line -match 'FAIL:\s+(?<title>.+?)\s*$' -and $StageIdByTitle.ContainsKey($Matches.title)) {
            [void]$names.Add($StageIdByTitle[$Matches.title])
        }
    }
    return @($names | Sort-Object)
}

function Test-AuditPrGateFix {
    param([string]$RepoSlug, [int]$PrNumber, [string]$CheckPath, [string]$JobName, $RedRun, [object[]]$Runs)
    if ($PrNumber -le 0) { return $false }
    $prRaw = Invoke-AuditApi -Path "repos/$RepoSlug/pulls/$PrNumber" -Jq '{merged_at,number} | @json'
    $pr = "$(($prRaw | Select-Object -First 1))" | ConvertFrom-Json
    if (-not $pr.merged_at) { return $false }
    $filesRaw = Invoke-AuditApi -Path "repos/$RepoSlug/pulls/$PrNumber/files?per_page=100" -Jq '.[] | .filename' -Paginate
    $changed = @($filesRaw | ForEach-Object { "$_".Trim() })
    if ($changed -notcontains $CheckPath) { return $false }
    $laterRuns = @($Runs | Where-Object {
        @($_.pull_requests) -contains $PrNumber -and $_.conclusion -eq 'success' -and
        [datetime]$_.created_at -gt [datetime]$RedRun.created_at -and [datetime]$_.created_at -le [datetime]$pr.merged_at
    } | Sort-Object { [datetime]$_.created_at })
    foreach ($later in $laterRuns) {
        $jobs = @(Get-AuditJobs -RepoSlug $RepoSlug -RunId ([long]$later.id))
        $job = $jobs | Where-Object { $_.name -eq $JobName -and $_.conclusion -eq 'success' } | Select-Object -First 1
        if ($job) { return $true }
    }
    return $false
}

function Invoke-VerifyFrequencyAuditMain {
    [CmdletBinding()]
    param(
        [string]$Repo, [string]$GhPath, [int]$CiRunSample, [int]$FullRunSample,
        [int]$FixAttributionSample, [int]$LaterSuccessSample,
        [Nullable[datetime]]$NowUtc, [switch]$PostComment, [string]$OutFile,
        [scriptblock]$ApiReader, [scriptblock]$Commenter
    )
    $clock = [Diagnostics.Stopwatch]::StartNew()
    try {
        Set-GhOutputEncoding
        $repoSlug = Resolve-Repo -Repo $Repo -StartDir $root
        if ($PostComment -and (Test-AnwisaSupplierRepo -Repo $repoSlug)) { throw "-PostComment refused - $(Get-AnwisaSupplierNoFilingMessage -Repo $repoSlug)" }
        $script:GhExe = Resolve-GhExe -GhPath $GhPath
        $instant = if ($NowUtc) { $NowUtc.ToUniversalTime() } else { [datetime]::UtcNow }
        $from = $instant.AddDays(-90)

        $manifest = Get-Content -LiteralPath (Join-Path $root 'scripts/gates.json') -Raw | ConvertFrom-Json
        $stageIdByTitle = @{}
        $sourceById = @{}
        $prGatePathByJob = @{}
        foreach ($gate in @($manifest.gates)) {
            if ($gate.path) { $sourceById[[string]$gate.id] = [string]$gate.path }
            if ($gate.verifyStageTitle) {
                $stageIdByTitle[[string]$gate.verifyStageTitle] = if ($gate.path) { [string]$gate.path } else { [string]$gate.id }
            }
            if ($gate.prGatesJob -and $gate.path -and $gate.prGatesJob -ne 'light-gates') {
                $prGatePathByJob[[string]$gate.prGatesJob] = [string]$gate.path
            }
        }
        $workflows = @(
            [pscustomobject]@{ Kind = 'CI'; File = 'verify.yml'; Job = 'verify'; Limit = $CiRunSample },
            [pscustomobject]@{ Kind = 'PRGates'; File = 'pr-gates.yml'; Job = '*'; Limit = $CiRunSample },
            [pscustomobject]@{ Kind = 'Full'; File = 'verify-daily.yml'; Job = 'verify-daily'; Limit = $FullRunSample }
        )
        $blocks = @{ CI = [System.Collections.Generic.List[object]]::new(); Full = [System.Collections.Generic.List[object]]::new() }
        $prGateBlocks = [System.Collections.Generic.List[object]]::new()
        $prGateRunCount = 0
        $redCounts = @{}
        $fixCounts = @{}
        $fixPairs = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        $fixAttributionCount = 0
        $redRunTotals = @{ CI = 0; PRGates = 0; Full = 0 }
        $redRunIds = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        $logCounts = @{ CI = 0; Full = 0 }

        foreach ($wf in $workflows) {
            $runs = @(Get-AuditRuns -RepoSlug $repoSlug -Workflow $wf.File -From $from -To $instant | Where-Object { $_.status -eq 'completed' })
            $redRuns = @($runs | Where-Object { $_.conclusion -eq 'failure' })
            $redRunTotals[$wf.Kind] += $redRuns.Count
            $selection = Get-VerifyFrequencyRunSelection -Runs $runs -TimingSample $wf.Limit
            foreach ($run in @($selection.Runs | Sort-Object { [datetime]$_.created_at })) {
                if ($wf.Kind -eq 'PRGates') {
                    $runMeasurements = @{}
                    try { $jobs = @(Get-AuditJobs -RepoSlug $repoSlug -RunId ([long]$run.id)) }
                    catch { Write-Host "WARN: PR-gates jobs #$($run.id) unavailable: $($_.Exception.Message)" -ForegroundColor Yellow; continue }
                    foreach ($job in $jobs) {
                        if ($job.name -eq 'light-gates') {
                            try { $light = Get-AuditJobAndLog -RepoSlug $repoSlug -RunId ([long]$run.id) -ExpectedJob 'light-gates' }
                            catch { Write-Host "WARN: light-gates log #$($run.id) unavailable: $($_.Exception.Message)" -ForegroundColor Yellow; continue }
                            if ($light) {
                                if ($selection.TimingIds.Contains([string]$run.id)) {
                                foreach ($stage in @($light.Timings.Keys)) {
                                    if ($stage -eq 'TOTAL' -or $stage -eq 'infra-tests' -or $stage -like 'scripts/tests/*') { continue }
                                    $path = if ($sourceById.ContainsKey([string]$stage)) { $sourceById[[string]$stage] } else { [string]$stage }
                                    $runMeasurements[$path] = [double]$light.Timings[$stage]
                                }
                                }
                                if ($run.conclusion -eq 'failure') {
                                    Add-VerifyFrequencyRedCounts -Counts $redCounts -RunIds $redRunIds -RunId ([string]$run.id) `
                                        -Names @(Get-RunCheckFailures -LogLines $light.Lines -StageIdByTitle $stageIdByTitle)
                                }
                            }
                            continue
                        }
                        if (-not $prGatePathByJob.ContainsKey([string]$job.name)) { continue }
                        $path = [string]$prGatePathByJob[[string]$job.name]
                        $gateStep = @($job.steps | Where-Object { $_.name -eq $job.name } | Select-Object -First 1)
                        $timingSource = if ($gateStep.Count -gt 0 -and $gateStep[0].started_at -and $gateStep[0].completed_at) { $gateStep[0] } else { $job }
                        if ($selection.TimingIds.Contains([string]$run.id) -and $timingSource.started_at -and $timingSource.completed_at) {
                            $runMeasurements[$path] = [math]::Round(([datetime]$timingSource.completed_at - [datetime]$timingSource.started_at).TotalSeconds, 2)
                        }
                        if ($run.conclusion -eq 'failure' -and $job.conclusion -eq 'failure') {
                            Add-VerifyFrequencyRedCounts -Counts $redCounts -RunIds $redRunIds -RunId ([string]$run.id) -Names @($path)
                            $prNumber = if (@($run.pull_requests).Count -gt 0) { [int]$run.pull_requests[0] } else { 0 }
                            $fixPair = "$prNumber|$path"
                            if ($prNumber -gt 0 -and $fixAttributionCount -lt $FixAttributionSample -and $fixPairs.Add($fixPair)) {
                                $fixAttributionCount++
                                try {
                                    if (Test-AuditPrGateFix -RepoSlug $repoSlug -PrNumber $prNumber -CheckPath $path -JobName $job.name -RedRun $run -Runs $runs) {
                                        if (-not $fixCounts.ContainsKey($path)) { $fixCounts[$path] = 0 }
                                        $fixCounts[$path]++
                                    }
                                }
                                catch { Write-Host "WARN: PR-gate fix attribution PR #$prNumber / $path unavailable: $($_.Exception.Message)" -ForegroundColor Yellow }
                            }
                        }
                    }
                    if ($selection.TimingIds.Contains([string]$run.id) -and $runMeasurements.Count -gt 0) { $prGateBlocks.Add($runMeasurements); $prGateRunCount++ }
                    continue
                }
                try { $jobLog = Get-AuditJobAndLog -RepoSlug $repoSlug -RunId ([long]$run.id) -ExpectedJob $wf.Job -Lanes:($wf.Kind -in @('Full', 'CI')) }
                catch { Write-Host "WARN: log #$($run.id) unavailable: $($_.Exception.Message)" -ForegroundColor Yellow; continue }
                if (-not $jobLog) { continue }
                $kind = $wf.Kind
                if ($selection.TimingIds.Contains([string]$run.id) -and $jobLog.Timings.Count -gt 0) { $blocks[$kind].Add($jobLog.Timings); $logCounts[$kind]++ }
                if ($run.conclusion -ne 'failure') { continue }
                $failedNames = @(Get-RunCheckFailures -LogLines $jobLog.Lines -StageIdByTitle $stageIdByTitle)
                Add-VerifyFrequencyRedCounts -Counts $redCounts -RunIds $redRunIds -RunId ([string]$run.id) -Names $failedNames
                $prNumber = if (@($run.pull_requests).Count -gt 0) { [int]$run.pull_requests[0] } else { 0 }
                foreach ($name in $failedNames) {
                    if ($prNumber -gt 0) {
                        $pair = "$prNumber|$name"
                        if ($fixAttributionCount -ge $FixAttributionSample -or -not $fixPairs.Add($pair)) { continue }
                        $fixAttributionCount++
                        $file = if ($name -like 'scripts/tests/*') { Split-Path -Leaf $name } else { Split-Path -Leaf $name }
                        $source = if ($sourceById.ContainsKey($name)) { $sourceById[$name] } else { $name }
                        if ($file -like '*.tests.ps1') {
                            $source = "scripts/$($file -replace '\.tests\.ps1$','.ps1')"
                        }
                        try {
                            $prRaw = Invoke-AuditApi -Path "repos/$repoSlug/pulls/$prNumber" -Jq '{merged_at,number} | @json'
                            $pr = "$(($prRaw | Select-Object -First 1))" | ConvertFrom-Json
                            if (-not $pr.merged_at) { continue }
                            $filesRaw = Invoke-AuditApi -Path "repos/$repoSlug/pulls/$prNumber/files?per_page=100" -Jq '.[] | .filename'
                            $changed = @($filesRaw | ForEach-Object { "$_".Trim() })
                            $hasLaterGreen = $false
                            $laterRuns = @($runs | Where-Object { @($_.pull_requests) -contains $prNumber -and $_.conclusion -eq 'success' -and [datetime]$_.created_at -gt [datetime]$run.created_at -and [datetime]$_.created_at -le [datetime]$pr.merged_at } | Sort-Object { [datetime]$_.created_at } | Select-Object -First $LaterSuccessSample)
                            foreach ($laterRun in $laterRuns) {
                                $laterLog = Get-AuditJobAndLog -RepoSlug $repoSlug -RunId ([long]$laterRun.id) -ExpectedJob 'verify' -Lanes
                                if ($laterLog -and $laterLog.Timings.Contains($name)) { $hasLaterGreen = $true; break }
                            }
                            if ($source -and $hasLaterGreen -and $changed -contains $source) {
                                if (-not $fixCounts.ContainsKey($name)) { $fixCounts[$name] = 0 }
                                $fixCounts[$name]++
                            }
                        }
                        catch { Write-Host "WARN: fix attribution PR #$prNumber / $name unavailable: $($_.Exception.Message)" -ForegroundColor Yellow }
                    }
                }
            }
        }

        $ciRaw = Get-VerifyFrequencyMeans -Blocks $blocks.CI
        $prGateRaw = Get-VerifyFrequencyMeans -Blocks $prGateBlocks
        $fullRaw = Get-VerifyFrequencyMeans -Blocks $blocks.Full
        $localJournal = Get-AuditLocalJournal -RepoSlug $repoSlug -From $from -To $instant
        $localRaw = Get-VerifyFrequencyMeans -Blocks $localJournal.Blocks
        $ci = Convert-VerifyFrequencyMeansToChecks -Means $ciRaw -SourceById $sourceById
        $prGates = Convert-VerifyFrequencyMeansToChecks -Means $prGateRaw -SourceById $sourceById
        $full = Convert-VerifyFrequencyMeansToChecks -Means $fullRaw -SourceById $sourceById
        $local = Convert-VerifyFrequencyMeansToChecks -Means $localRaw -SourceById $sourceById
        $checkInventory = Get-Content -LiteralPath (Join-Path $root 'scripts/check-inventory.json') -Raw | ConvertFrom-Json
        $checkNames = @($checkInventory.checks | ForEach-Object { [string]$_.file })
        $checkNames += @(Get-ChildItem -LiteralPath (Join-Path $root 'scripts/tests') -Filter '*.tests.ps1' -File | ForEach-Object { "scripts/tests/$($_.Name)" })
        foreach ($comment in $localJournal.Failed) {
            Add-VerifyFrequencyRedCounts -Counts $redCounts -RunIds $redRunIds -RunId "windows:$($comment.Id)" -Names @($comment.Names)
        }
        $report = [pscustomobject]@{
            From = $from; To = $instant; CheckNames = $checkNames; CI = $ci; PrGates = $prGates; PrGateRunCount = $prGateRunCount
            PrGateTotal = [double](($prGates.Values | Measure-Object -Property Mean -Sum).Sum)
            WindowsFull = $local; Full = $full; Red = $redCounts; Fixes = $fixCounts
            CILogCount = $logCounts.CI; LocalLogCount = $localJournal.Blocks.Count; FullLogCount = $logCounts.Full; RedRuns = $redRunIds.Count
            LocalUnclassifiedFailCount = $localJournal.UnclassifiedFailed
            RealFixes = (@($fixCounts.Values | Measure-Object -Sum).Sum)
            RedRunTotals = $redRunTotals; RedRunsInspected = $redRunIds.Count; RedEvents = [int](@($redCounts.Values | Measure-Object -Sum).Sum)
            FixAttributionLimit = $FixAttributionSample; CiRunSample = $CiRunSample; FullRunSample = $FullRunSample
        }
        $clock.Stop()
        $body = Format-VerifyFrequencyAuditReport -Report $report -AuditSeconds $clock.Elapsed.TotalSeconds
        if ($OutFile) { [IO.File]::WriteAllText($OutFile, $body, [Text.UTF8Encoding]::new($false)) }
        Write-Host $body
        if ($PostComment) {
            $issueNumber = Find-AuditJournalIssue -RepoSlug $repoSlug -Title $script:AuditIssueTitle
            if (-not $issueNumber) { $issueNumber = New-AuditIssue -RepoSlug $repoSlug }
            if ($Commenter) { & $Commenter $repoSlug $issueNumber $body }
            else {
                $temp = [IO.Path]::GetTempFileName()
                try {
                    [IO.File]::WriteAllText($temp, $body, [Text.UTF8Encoding]::new($false))
                    $post = & (Join-Path $PSScriptRoot 'gh-comment.ps1') -Number $issueNumber -Kind issue -BodyFile $temp -Repo $repoSlug -GhPath $script:GhExe
                    if ($LASTEXITCODE -ne 0) { throw "gh-comment failed (exit $LASTEXITCODE): $($post -join ' ')" }
                }
                finally { Remove-Item -LiteralPath $temp -Force -ErrorAction SilentlyContinue }
            }
            Write-Host "OK: weekly verify audit posted to issue #$issueNumber"
        }
        return 0
    }
    catch {
        Write-Host "verify-frequency-audit.ps1 failed: $($_.Exception.Message)" -ForegroundColor Red
        return 2
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    exit (Invoke-VerifyFrequencyAuditMain -Repo $Repo -GhPath $GhPath -CiRunSample $CiRunSample `
        -FullRunSample $FullRunSample -FixAttributionSample $FixAttributionSample `
        -LaterSuccessSample $LaterSuccessSample -NowUtc $NowUtc -PostComment:$PostComment -OutFile $OutFile -ApiReader $ApiReader -Commenter $Commenter)
}
