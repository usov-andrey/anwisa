# Weekly verify profile: reads the Actions API for the last 7 days,
# compares against the 7 days before that, and reports where verify is going.
#
# WHY THIS EXISTS. Verify needs a process that runs automatically every week, improves it and
# prevents degradation.
# Verify execution time and queue time can grow many times over without anything noticing,
# because the only standing time gate is a flat 3x multiplier on TOTAL
# (scripts/verify-budget.md): a run that grows from 2 to 30 minutes never gets near a ceiling
# set at three times its baseline. This script is the missing
# measurement, run weekly by .github/workflows/verify-profile-weekly.yml, which writes its output
# to the run log and the job summary (-OutFile). It measures and reports; it never edits a gate
# and never closes anything.
#
# READ-ONLY. Every GitHub call here is a GET. The one write in the whole mechanism is
# `-OpenIssue`, which creates the weekly tracking issue and nothing else. The supplier repository
# accepts no automatically filed issues (ADR-014): -OpenIssue for it is refused first, before the
# profile and before any GitHub call.
#
# API COST. Run listing is paginated (cheap). Job timings are fetched per run, which is one
# call each, so the sample is bounded by -JobSample (default 60 this week / 30 last week). Stage
# medians need whole job logs, bounded by -StageLogSample (default 5 per window).
#
# SEVERAL REPOSITORIES. -Repo takes several slugs and profiles each the same way, with two
# differences handled here rather than by a second script: a repository whose verify does not
# print `[timing] stage=` lines gets "no data" in the stage table instead of an invented one; and
# the execution threshold depends on the repository (see Get-VerifyProfileThresholds below).
#
# Exit codes: 0 - profile produced (violations are reported, not an error - this script is a
# measurement, and a red exit here would only teach a reader to ignore the workflow); 2 -
# usage/configuration error (no `gh`, an API call failed).
#
# Usage:
#   ./scripts/verify-profile.ps1                                   # this repo, markdown to stdout
#   ./scripts/verify-profile.ps1 -Repo <supplier-repo>,<other-repo>
#   ./scripts/verify-profile.ps1 -Repo ... -OpenIssue -IssueRepo <consumer-repo>   # never the supplier: refused
#   ./scripts/verify-profile.ps1 -Now 2026-09-08T00:00:00Z        # pin the window (AC-6)
#   ./scripts/verify-profile.ps1 -DigestLine                       # AC-5: one line, no tables

[CmdletBinding()]
param(
    [string[]]$Repo,
    [string]$GhPath,
    [Nullable[datetime]]$Now,
    [string]$JobName = "verify",
    [int]$JobSample = 60,
    [int]$PreviousJobSample = 30,
    [int]$StageLogSample = 5,
    [switch]$OpenIssue,
    [string]$IssueRepo,
    [switch]$DigestLine,
    [string]$OutFile
)

$ErrorActionPreference = "Stop"

$root = Split-Path -Parent $PSScriptRoot
. "$PSScriptRoot\lib\gh-encoding.ps1"
. "$PSScriptRoot\lib\gh.ps1"
. "$PSScriptRoot\lib\issue-intake.ps1"
. "$PSScriptRoot\lib\verify-profile.ps1"
. "$PSScriptRoot\lib\verify-profile-report.ps1"
. "$PSScriptRoot\lib\verify-budget.ps1"

# The supplier named in .anwisa/factory.json uses the ceiling recorded for its infrastructure
# suite in scripts/verify-budget.md. Other repositories use the 300-second default.
. (Join-Path $PSScriptRoot 'lib/supplier-repo.ps1')
$script:DefaultExecutionMedianThreshold = 300
$script:QueueP90Threshold = 1800
$script:StageGrowthThreshold = 25
# Stale-run share threshold, 25 percent. A run cancelled by a later run on the same PR counts as
# stale. Some of that is genuine supersession by a new push, but metadata churn (label updates,
# claim comments, body edits) also re-triggers pr-gates.yml on an unchanged head through the
# per-PR concurrency group, and cancels a run whose gates could not give a different answer.
# That same-head churn is reducible waste; the fix belongs to the workflow triggers (narrow the
# event types or short-circuit a same-head re-run), not to this threshold, and workflow-trigger
# changes of that class have gone subtly wrong before. 25 is a provisional ceiling while that fix
# is open, not a claim that the waste is fine; revisit it down once same-head re-runs stop.
$script:StaleShareThreshold = 25

function Get-VerifyProfileThresholds {
    param([Parameter(Mandatory)][string]$RepoSlug, [Parameter(Mandatory)]$Budget)
    $executionMedian = if ($RepoSlug -eq (Get-AnwisaSupplierRepo)) {
        $Budget.ProfileSupplierExecutionMedianSeconds
    } else {
        $script:DefaultExecutionMedianThreshold
    }
    return [pscustomobject]@{
        ExecutionMedianSeconds  = $executionMedian
        QueueP90Seconds         = $script:QueueP90Threshold
        StageGrowthPercent      = $script:StageGrowthThreshold
        StageGrowthGraceSeconds = $Budget.StageGraceSeconds
        StaleSharePercent       = $script:StaleShareThreshold
    }
}

function Invoke-GhApiJson {
    param(
        [Parameter(Mandatory)][string]$Path,
        [string]$Jq,
        [switch]$Paginate
    )
    $ghArgs = @("api", $Path, "-H", "Accept: application/vnd.github+json")
    if ($Paginate) { $ghArgs += "--paginate" }
    if ($Jq) { $ghArgs += @("--jq", $Jq) }
    $r = Invoke-Gh -GhExe $script:GhExe -GhArgs $ghArgs
    # A newer gh refuses to print raw text (the plain-text job-log endpoint, never the `--jq`
    # JSON calls above) that carries terminal escape sequences unless told to anyway - it names
    # the exact flag in its own stderr. verify.ps1's [timing] lines are ANSI-free, but color
    # output earlier in the same job log is not, and gh rejects the whole response for that,
    # not just the offending lines (run 36174692681). Retrying once with the flag
    # it names is the documented way to opt back into the raw text; an older gh that has never
    # heard of the flag does not hit this branch at all, so nothing changes for it.
    if ($r.ExitCode -ne 0 -and "$($r.StdErr)" -match '--allow-escape-sequences') {
        $r = Invoke-Gh -GhExe $script:GhExe -GhArgs ($ghArgs + "--allow-escape-sequences")
    }
    if ($r.ExitCode -ne 0) {
        throw "gh api $Path failed (exit $($r.ExitCode)): $($r.StdErr)"
    }
    # Invoke-Gh hands back one joined string; every caller here wants lines (one JSON object
    # per line from `--jq ... | @json`, or one log line from the plain-text log endpoint).
    return @($r.Output -split "`r?`n")
}

# Every workflow run created in [$From, $To). The API's own `created` range filter does the
# windowing server-side, so a quiet week costs one page and a busy one pages only over what it
# actually holds.
function Get-VerifyProfileRuns {
    param(
        [Parameter(Mandatory)][string]$RepoSlug,
        [Parameter(Mandatory)][datetime]$From,
        [Parameter(Mandatory)][datetime]$To
    )
    $range = "{0}..{1}" -f $From.ToString("yyyy-MM-ddTHH:mm:ssZ", [cultureinfo]::InvariantCulture), $To.ToString("yyyy-MM-ddTHH:mm:ssZ", [cultureinfo]::InvariantCulture)
    $jq = '.workflow_runs[] | {id,name,event,status,conclusion,created_at,updated_at,run_started_at,head_branch,head_sha} | @json'
    $out = Invoke-GhApiJson -Path "repos/$RepoSlug/actions/runs?per_page=100&created=$range" -Jq $jq -Paginate
    $runs = @()
    foreach ($line in @($out)) {
        $t = "$line".Trim()
        if (-not $t) { continue }
        $runs += ($t | ConvertFrom-Json)
    }
    # A bare `return $runs` unrolls a one-element array onto the pipeline like any
    # other collection, and a caller that captures it with a plain `=` assignment then gets the
    # single [pscustomobject] itself, not an array holding it - exactly the shape
    # Measure-VerifyProfileRuns -Runs $runs (its own [System.Collections.IEnumerable] parameter)
    # cannot bind, since PSCustomObject implements no such interface. A window with exactly one
    # run (a quiet week, a brand-new target project) hit this every time; two or more runs never
    # did, because PowerShell only collapses a SINGLE emitted object, which is why this went
    # unnoticed until a review reproduced it directly against origin/main. The unary
    # comma below wraps $runs in a one-element array BEFORE it is written to the pipeline, so
    # exactly one object is emitted regardless of $runs's own count - the caller's assignment
    # then collapses that OUTER wrapper back to $runs itself, unchanged, whether $runs holds
    # zero, one, or many runs.
    return , $runs
}

# Queue and execution for the profiled job of one run. Returns $null when the run has no job by
# that name, or when the job never started (still queued) - a job with no started_at has no
# execution to measure, and counting it as zero would drag every median toward zero.
function Get-VerifyProfileJobTiming {
    param(
        [Parameter(Mandatory)][string]$RepoSlug,
        [Parameter(Mandatory)]$Run,
        [Parameter(Mandatory)][string]$JobName
    )
    $jq = '.jobs[] | {id,name,conclusion,created_at,started_at,completed_at} | @json'
    $out = Invoke-GhApiJson -Path "repos/$RepoSlug/actions/runs/$($Run.id)/jobs?per_page=100" -Jq $jq
    $job = $null
    foreach ($line in @($out)) {
        $t = "$line".Trim()
        if (-not $t) { continue }
        $candidate = $t | ConvertFrom-Json
        # Split runs use the main test job for timing and stage logs. Keep the exact job
        # name as a fallback for single-job runs and as the selector for custom job names.
        if ($JobName -eq 'verify' -and $candidate.name -eq 'verify (main)') {
            $job = $candidate
            break
        }
        if ($null -eq $job -and $candidate.name -eq $JobName) { $job = $candidate }
    }
    if (-not $job.created_at -or -not $job.started_at -or -not $job.completed_at) { return $null }
    return [pscustomobject]@{
        JobId            = $job.id
        Conclusion       = $job.conclusion
        # A rerun keeps the original run.created_at. That includes earlier attempts and
        # the time before somebody requested the rerun, rather than runner queue time.
        QueueSeconds     = ([datetime]$job.started_at - [datetime]$job.created_at).TotalSeconds
        ExecutionSeconds = ([datetime]$job.completed_at - [datetime]$job.started_at).TotalSeconds
    }
}

function Get-VerifyProfileJobLogLines {
    param(
        [Parameter(Mandatory)][string]$RepoSlug,
        [Parameter(Mandatory)][long]$JobId
    )
    # Plain-text log for ONE job, not the whole run's zip archive: the archive would have to be
    # downloaded, written to disk and unpacked to answer a question one job's text already
    # answers.
    $out = Invoke-GhApiJson -Path "repos/$RepoSlug/actions/jobs/$JobId/logs"
    return @($out)
}

# One window (7 days) of one repository: run counts, sampled job timings, sampled stage medians.
function Get-VerifyProfileWindow {
    param(
        [Parameter(Mandatory)][string]$RepoSlug,
        [Parameter(Mandatory)][datetime]$From,
        [Parameter(Mandatory)][datetime]$To,
        [Parameter(Mandatory)][string]$JobName,
        [Parameter(Mandatory)][int]$JobSample,
        [Parameter(Mandatory)][int]$StageLogSample
    )
    $runs = Get-VerifyProfileRuns -RepoSlug $RepoSlug -From $From -To $To
    $runStats = Measure-VerifyProfileRuns -Runs $runs

    $profiled = @($runs | Where-Object { $_.name -eq $JobName -and $_.status -eq 'completed' } |
        Sort-Object { [datetime]$_.created_at } -Descending)
    $sampledRuns = @($profiled | Select-Object -First $JobSample)

    $timings = @()
    foreach ($run in $sampledRuns) {
        $t = Get-VerifyProfileJobTiming -RepoSlug $RepoSlug -Run $run -JobName $JobName
        if ($t) { $timings += $t }
    }
    $jobStats = Measure-VerifyProfileJobs -Jobs $timings -PopulationRunCount $profiled.Count

    $blocks = @()
    $logsRead = 0
    foreach ($t in @($timings | Where-Object { $_.Conclusion -eq 'success' } | Select-Object -First $StageLogSample)) {
        # Stage medians are a bonus reading on top of the queue/execution numbers already
        # gathered above, not a precondition for them: one job's log call failing (a retried
        # escape-sequence rejection that still fails, a transient API error) must cost only that
        # job's stage data, not the whole repository's report (a recurrence - a single
        # unreadable resource turning into "the whole report failed" is exactly the failure
        # mode AC-4's "one repository unavailable" case already guards against one level up).
        try {
            $lines = Get-VerifyProfileJobLogLines -RepoSlug $RepoSlug -JobId $t.JobId
            $logsRead++
            $block = Get-VerifyProfileTimingBlock -LogLines $lines
            if ($block.Count -gt 0) { $blocks += $block }
        }
        catch {
            Write-Host "WARN: could not read the log of job $($t.JobId) in $RepoSlug - $($_.Exception.Message)" -ForegroundColor Yellow
        }
    }

    return [pscustomobject]@{
        Runs          = $runStats
        Jobs          = $jobStats
        StageMedians  = (Get-VerifyProfileStageMedians -Blocks $blocks)
        StageLogsRead = $logsRead
    }
}

function Get-VerifyProfileReport {
    param(
        [Parameter(Mandatory)][string]$RepoSlug,
        [Parameter(Mandatory)][datetime]$WindowEnd,
        [Parameter(Mandatory)][string]$JobName,
        [Parameter(Mandatory)][int]$JobSample,
        [Parameter(Mandatory)][int]$PreviousJobSample,
        [Parameter(Mandatory)][int]$StageLogSample,
        [Parameter(Mandatory)]$Thresholds,
        [string[]]$BudgetStageIds = @()
    )
    $windowStart = $WindowEnd.AddDays(-7)
    $previousStart = $windowStart.AddDays(-7)

    $current = Get-VerifyProfileWindow -RepoSlug $RepoSlug -From $windowStart -To $WindowEnd -JobName $JobName -JobSample $JobSample -StageLogSample $StageLogSample
    $previous = Get-VerifyProfileWindow -RepoSlug $RepoSlug -From $previousStart -To $windowStart -JobName $JobName -JobSample $PreviousJobSample -StageLogSample $StageLogSample

    $report = [pscustomobject]@{
        Repo                = $RepoSlug
        JobName             = $JobName
        WindowStart         = $windowStart
        WindowEnd           = $WindowEnd
        PreviousWindowStart = $previousStart
        Current             = $current
        Previous            = $previous
        StageGrowth         = (Get-VerifyProfileStageGrowth -Current $current.StageMedians -Previous $previous.StageMedians)
        Violations          = @()
    }
    $report.Violations = @(Get-VerifyProfileViolations -Report $report -Thresholds $Thresholds -BudgetStageIds $BudgetStageIds)
    return $report
}

# The stage ids scripts/verify-budget.md records a budget for - the input to AC-3's "a stage
# appeared with no budget entry" question. Only this repository has that file, so it is only
# offered for this repository's own slug; a missing or unparseable file is reported as such by
# Get-VerifyBudget itself and is not silently turned into "no stages declared" (which would
# make the question answer "everything is fine" for the wrong reason).
function Get-VerifyProfileBudgetStageIds {
    param([Parameter(Mandatory)][string]$RepoSlug, [Parameter(Mandatory)][string]$RepoRoot)
    if ($RepoSlug -ne (Resolve-Repo -Repo "" -StartDir $RepoRoot)) { return @() }
    return @((Get-VerifyBudget -RepoRoot $RepoRoot).Stages.Keys)
}

function New-VerifyProfileIssue {
    param(
        [Parameter(Mandatory)][string]$IssueRepo,
        [Parameter(Mandatory)][string]$Title,
        [Parameter(Mandatory)][string]$Body,
        [Parameter(Mandatory)][bool]$HasViolations
    )
    # Born with no status:* through the intake helper; the PM decides.
    $labels = @("type:process", "area:tooling")
    if ($HasViolations) { $labels += "found-by:audit" }
    $r = New-IntakeIssue -PipelineOwn -GhExe $script:GhExe -Repo $IssueRepo -Title $Title -Body $Body -Labels $labels
    if ($r.ExitCode -ne 0) { throw "gh issue create --repo $IssueRepo failed: $($r.Output) $($r.StdErr)" }
    return $r.Output
}

# Idempotency by exact title: `gh issue list --search` is
# not exact-match syntax, so the list is read and compared here. Closed issues count as
# existing - a week already dealt with is not reopened as a duplicate. The English title or the
# legacy Russian one for the same week both count (Test-VerifyProfileIssueTitle).
function Find-VerifyProfileIssue {
    param([Parameter(Mandatory)][string]$IssueRepo, [Parameter(Mandatory)][int]$Week)
    $r = Invoke-Gh -GhExe $script:GhExe -GhArgs @("issue", "list", "--repo", $IssueRepo, "--state", "all", "--limit", "200", "--json", "number,title,state")
    if ($r.ExitCode -ne 0) { throw "gh issue list --repo $IssueRepo failed: $($r.Output) $($r.StdErr)" }
    foreach ($it in @($r.Output | ConvertFrom-Json)) {
        if (Test-VerifyProfileIssueTitle -Title ([string]$it.title) -Week $Week) { return $it }
    }
    return $null
}

# ISO-8601 week number of the window's last full day, so the title reads the way the owner asks
# for it ("Verify profile · week N") and two runs in the same week collide by title.
function Get-VerifyProfileWeekNumber {
    param([Parameter(Mandatory)][datetime]$WindowEnd)
    $day = $WindowEnd.AddDays(-1)
    return [System.Globalization.ISOWeek]::GetWeekOfYear($day)
}

function Invoke-VerifyProfileMain {
    [CmdletBinding()]
    param(
        [string[]]$Repo,
        [string]$GhPath,
        [Nullable[datetime]]$Now,
        [string]$JobName,
        [int]$JobSample,
        [int]$PreviousJobSample,
        [int]$StageLogSample,
        [switch]$OpenIssue,
        [string]$IssueRepo,
        [switch]$DigestLine,
        [string]$OutFile
    )
    try {
        # ADR-014: the issue target resolves from the arguments or the local origin, no GitHub
        # call, so the supplier is refused before the profile reads anything.
        $issueTarget = ''
        if ($OpenIssue) {
            $issueTarget = $(if ($IssueRepo) { $IssueRepo } else { Resolve-Repo -Repo "" -StartDir $root })
            if (Test-AnwisaSupplierRepo -Repo $issueTarget) { throw "-OpenIssue refused - $(Get-AnwisaSupplierNoFilingMessage -Repo $issueTarget)" }
        }
        Set-GhOutputEncoding
        $script:GhExe = Resolve-GhExe -GhPath $GhPath
        # -Repo is split on ',' and trimmed here, not just typed as
        # [string[]] - a bash `run:` step (verify-profile-weekly.yml) hands pwsh one
        # comma-joined string, not an array, and Get-VerifyProfileRepoSlugs is the seam that
        # makes that indistinguishable from an already-split PowerShell array.
        $repos = $(if ($Repo -and $Repo.Count -gt 0) { @(Get-VerifyProfileRepoSlugs -Repo $Repo) } else { @(Resolve-Repo -Repo "" -StartDir $root) })
        $instant = $(if ($Now) { [datetime]$Now } else { [datetime]::UtcNow })
        $windowEnd = [datetime]::new($instant.Year, $instant.Month, $instant.Day, 0, 0, 0, [System.DateTimeKind]::Utc)

        # The supplier execution ceiling and the shared stage-growth grace come from this
        # checkout's budget. Get-VerifyBudget reports missing records as configuration errors.
        $budget = Get-VerifyBudget -RepoRoot $root

        # One unreadable repository must not cost the report for the other. The two repositories
        # profiled here are private and their Actions logs are not readable with the same token
        # by default: a scheduled run inside anwisa holds a token scoped to anwisa, so the
        # second target project needs a PAT (secret VERIFY_PROFILE_GH_TOKEN in the workflow).
        # Until that exists, the anwisa half of the report is still worth having - and the
        # missing half is NAMED in the issue body rather than dropped, because a silently absent
        # repository reads as a healthy one.
        $reports = @()
        $unavailable = @()
        foreach ($slug in $repos) {
            $budgetIds = @()
            try { $budgetIds = Get-VerifyProfileBudgetStageIds -RepoSlug $slug -RepoRoot $root } catch { $budgetIds = @() }
            try {
                $reports += Get-VerifyProfileReport -RepoSlug $slug -WindowEnd $windowEnd -JobName $JobName `
                    -JobSample $JobSample -PreviousJobSample $PreviousJobSample -StageLogSample $StageLogSample `
                    -Thresholds (Get-VerifyProfileThresholds -RepoSlug $slug -Budget $budget) -BudgetStageIds $budgetIds
            }
            catch {
                Write-Host "WARN: could not build the profile for $slug - $($_.Exception.Message)" -ForegroundColor Yellow
                $unavailable += [pscustomobject]@{ Repo = $slug; Error = $_.Exception.Message }
            }
        }
        if ($reports.Count -eq 0) {
            throw "no repository could be read: " + (@($unavailable | ForEach-Object { "$($_.Repo) - $($_.Error)" }) -join "; ")
        }

        $violationCount = (@($reports | ForEach-Object { @($_.Violations) }) | Measure-Object).Count

        if ($DigestLine) {
            foreach ($report in $reports) {
                Write-Host ("{0} — {1}" -f $report.Repo, (Format-VerifyProfileDigestLine -Report $report -OpenViolations @($report.Violations).Count))
            }
            return 0
        }

        $command = "./scripts/verify-profile.ps1 -Repo " + ($repos -join ",") + " -Now " + $windowEnd.ToString("yyyy-MM-ddTHH:mm:ssZ", [cultureinfo]::InvariantCulture)
        $body = Format-VerifyProfileIssueBody -Reports $reports -Command $command -Unavailable $unavailable

        if ($OutFile) { [System.IO.File]::WriteAllText($OutFile, $body, (New-Object System.Text.UTF8Encoding $false)) }
        Write-Host $body

        if ($OpenIssue) {
            $target = $issueTarget
            $week = Get-VerifyProfileWeekNumber -WindowEnd $windowEnd
            $title = Get-VerifyProfileIssueTitle -Week $week
            $existing = Find-VerifyProfileIssue -IssueRepo $target -Week $week
            if ($existing) {
                Write-Host ""
                Write-Host "OK: issue for this week already exists - #$($existing.number) ($($existing.state)): $($existing.title)"
            }
            else {
                $url = New-VerifyProfileIssue -IssueRepo $target -Title $title -Body $body -HasViolations ($violationCount -gt 0)
                Write-Host ""
                Write-Host "OK: opened $url (violations: $violationCount)"
            }
        }
        return 0
    }
    catch {
        Write-Host ""
        Write-Host "verify-profile.ps1 failed: $($_.Exception.Message)" -ForegroundColor Red
        return 2
    }
}

# Runs only when executed directly, never when dot-sourced (tests dot-source this file for its
# functions without the CLI side effects).
if ($MyInvocation.InvocationName -ne '.') {
    exit (Invoke-VerifyProfileMain -Repo $Repo -GhPath $GhPath -Now $Now -JobName $JobName `
        -JobSample $JobSample -PreviousJobSample $PreviousJobSample -StageLogSample $StageLogSample `
        -OpenIssue:$OpenIssue -IssueRepo $IssueRepo -DigestLine:$DigestLine -OutFile $OutFile)
}
