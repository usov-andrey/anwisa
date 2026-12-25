# Puts one task or PR through the conveyor ahead of the queue.
#
#   scripts\expedite.ps1 -Pr 1402 -Reason "worktree fix blocks every worker"
#   scripts\expedite.ps1 -Issue 1401 -Reason "..."
#   scripts\expedite.ps1 -Pr 1402 -Sync     # .github/workflows/expedite.yml: label only if urgent
#   scripts\expedite.ps1 -Pr 1402 -Clear    # .github/workflows/expedite.yml: on merge/close
#
# Who: the owner, the dispatcher, the factory loop or the PM - one entry point for all. The
# owner may instead put `priority:expedite` on any issue or PR by hand: expedite.yml then
# runs this script with -Sync, with the same effect.
#
# What it does (explicit call, or -Sync when the PR / a closing issue already carries
# `priority:expedite` or `conveyor-blocker`; never `wave:0`):
#   1. puts `priority:expedite` on the issue(s) and the open PR(s) and records the reason in a
#      comment on each (a -Sync call comments only when it added a label). The supplier
#      repository accepts no automatically filed issues or issue comments (ADR-014): there the
#      reason and the preempt log go to the run log and the job summary, and only labels change;
#   2. starts the PR's required `verify` job on the reserved runner (label `expedite`,
#      registered with the scripts/vps/ runbook) through verify.yml's workflow_dispatch. A plain
#      `gh run rerun` would not do: a rerun replays the ORIGINAL event payload, so the labels
#      verify.yml's `runs-on` reads would be the old ones. The dispatched run joins the PR's
#      `verify-<N>` concurrency group, so a run of the same PR still queued on the regular lane
#      is cancelled by it. Once the PR carries the label, every later push routes to the
#      reserved runner by verify.yml's own `runs-on` expression, no script needed;
#   3. fallback when the reserved runner is already busy with ANOTHER urgent PR: the job is
#      dispatched to the regular `verify` lane instead, and a regular runner is freed for it by
#      scripts/lib/expedite.ps1's Get-ExpeditePreemptPlan (superseded head first, then a PR in
#      rework, never an urgent PR, an APPROVED PR or a run older than the threshold in
#      scripts/expedite-config.json). Queued non-urgent runs are moved behind it
#      the same way.
#      Every cancelled run is re-queued (`gh run rerun`) and every cancel is logged, with the
#      reason and the expedited PR, in a comment on that PR (AC-3).
# -Clear removes `priority:expedite` from the PR (and, once merged, from the issues it closes)
# or from the closed issue. Nothing else reads the label after that.
#
# Gates (`pr-gates.yml`, `gates` runners) are not routed: its jobs take seconds on two
# dedicated runners and never queue behind `verify`.

[CmdletBinding()]
param(
    [int]$Pr,
    [int]$Issue,
    [string]$Reason,
    [switch]$Sync,
    [switch]$Clear,
    [string]$Repo,
    [string]$GhPath,
    # Regular `verify` runners (the GITHUB_TOKEN of a workflow cannot list runners). Used only to
    # tell "all regular runners busy" from "one idle" when nothing is queued yet.
    [int]$VerifyRunnerCount = 4,
    [int]$CancelWaitSeconds = 90,
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\lib\gh-encoding.ps1"
. "$PSScriptRoot\lib\gh.ps1"
. "$PSScriptRoot\lib\expedite.ps1"
. "$PSScriptRoot\lib\issue-references.ps1"
. "$PSScriptRoot\lib\legacy-env.ps1"
. "$PSScriptRoot\lib\supplier-repo.ps1"

$script:ExpGhExe = $null
$script:ExpRepo = $null
$script:ExpLog = New-Object System.Collections.Generic.List[string]

function Write-ExpLog([string]$Line) {
    $script:ExpLog.Add($Line)
    Write-Host $Line
}

function Invoke-ExpGh {
    param([string[]]$GhArgs, [switch]$AllowFail, [switch]$Mutation)
    if ($Mutation -and $script:ExpDryRun) {
        Write-ExpLog "dry-run: gh $($GhArgs -join ' ')"
        return ''
    }
    $r = Invoke-Gh -GhExe $script:ExpGhExe -GhArgs $GhArgs
    if ($r.ExitCode -ne 0) {
        if ($AllowFail) { return $null }
        throw "gh $($GhArgs -join ' ') failed: $($r.Output) $($r.StdErr)"
    }
    return $r.Output
}

function ConvertFrom-ExpJson([string]$Text) {
    if (-not $Text -or -not $Text.Trim()) { return $null }
    return ($Text | Out-String) | ConvertFrom-Json
}

function Get-ExpLabelNames($Item) {
    return @(if ($Item -and $Item.labels) { $Item.labels | ForEach-Object { [string]$_.name } })
}

function Get-ExpPr([int]$Number) {
    return ConvertFrom-ExpJson (Invoke-ExpGh -GhArgs @('pr', 'view', "$Number", '--repo', $script:ExpRepo, '--json',
            'number,state,labels,headRefName,headRefOid,isDraft,reviewDecision,closingIssuesReferences,body'))
}

function Get-ExpIssue([int]$Number) {
    return ConvertFrom-ExpJson (Invoke-ExpGh -GhArgs @('issue', 'view', "$Number", '--repo', $script:ExpRepo, '--json',
            'number,state,labels,closedByPullRequestsReferences'))
}

# The issue(s) and PR(s) one call acts on: -Pr -> that PR + the issues it closes; -Issue -> that
# issue + every PR that closes it.
function Resolve-ExpTargets {
    param([int]$Pr, [int]$Issue)
    $prs = @(); $issues = @()
    if ($Pr) {
        $p = Get-ExpPr $Pr
        $prs = @($p)
        $issues = @(foreach ($n in @(Get-PrTaskNumbers -Pr $p)) { Get-ExpIssue ([int]$n) })
    }
    else {
        $i = Get-ExpIssue $Issue
        $issues = @($i)
        $prs = @(foreach ($ref in @($i.closedByPullRequestsReferences)) { if ($ref) { Get-ExpPr ([int]$ref.number) } })
    }
    return [pscustomobject]@{ Prs = @($prs | Where-Object { $_ }); Issues = @($issues | Where-Object { $_ }) }
}

function Add-ExpLabel([int]$Number) {
    [void](Invoke-ExpGh -Mutation -GhArgs @('api', '-X', 'POST', "repos/$script:ExpRepo/issues/$Number/labels", '-f', "labels[]=$script:ExpediteLabel"))
}

function Remove-ExpLabel([int]$Number) {
    $encoded = [uri]::EscapeDataString($script:ExpediteLabel)
    # 404 = label already absent; not an error for a clean-up.
    [void](Invoke-ExpGh -Mutation -AllowFail -GhArgs @('api', '-X', 'DELETE', "repos/$script:ExpRepo/issues/$Number/labels/$encoded"))
}

function Add-ExpComment([int]$Number, [string]$Body) {
    if (Test-AnwisaSupplierRepo -Repo $script:ExpRepo) {
        # No comment in the supplier repository (ADR-014): the text stays in the run log and the job summary.
        Write-ExpLog "#${Number}, not posted as a comment (ADR-014): $Body"
        if ($env:GITHUB_STEP_SUMMARY) {
            [IO.File]::AppendAllText($env:GITHUB_STEP_SUMMARY, "#### expedite: #${Number}`n`n$Body`n`n", [Text.UTF8Encoding]::new($false))
        }
        return
    }
    [void](Invoke-ExpGh -Mutation -GhArgs @('api', '-X', 'POST', "repos/$script:ExpRepo/issues/$Number/comments", '-f', "body=$Body"))
}

# In-flight `verify` jobs, one object per job, with the PR it belongs to and its lane.
function Get-ExpVerifyJobs {
    param([object[]]$OpenPrs)
    $byBranch = @{}
    foreach ($p in @($OpenPrs)) { if ($p) { $byBranch[[string]$p.headRefName] = $p } }
    $issueLabelCache = @{}
    $jobs = New-Object System.Collections.Generic.List[object]
    $runs = @(Get-InFlightWorkflowRuns -GhExe $script:ExpGhExe -Repo $script:ExpRepo | Where-Object { [string]$_.path -like '*.github/workflows/verify.yml*' })
    foreach ($run in $runs) {
        $prObj = $byBranch[[string]$run.head_branch]
        if (-not $prObj) { continue }
        $jobList = ConvertFrom-ExpJson (Invoke-ExpGh -GhArgs @('api', "repos/$script:ExpRepo/actions/runs/$($run.id)/jobs"))
        foreach ($job in @($jobList.jobs)) {
            if (-not $job -or $job.status -notin @('queued', 'in_progress', 'waiting', 'pending')) { continue }
            # Only these jobs compete for the runner that expedite dispatches onto.
            $runnerLabels = @($job.labels)
            if ($runnerLabels -notcontains 'verify' -and $runnerLabels -notcontains $script:ExpediteRunnerLabel) { continue }
            $issueLabels = @(foreach ($taskNumber in @(Get-PrTaskNumbers -Pr $prObj)) {
                    $key = [string]$taskNumber
                    if (-not $issueLabelCache.ContainsKey($key)) { $issueLabelCache[$key] = @(Get-ExpLabelNames (Get-ExpIssue ([int]$taskNumber))) }
                    $issueLabelCache[$key]
                })
            $jobs.Add([pscustomobject]@{
                    RunId          = [long]$run.id
                    PrNumber       = [int]$prObj.number
                    Status         = if ($job.status -eq 'in_progress') { 'in_progress' } else { 'queued' }
                    Lane           = if ($runnerLabels -contains $script:ExpediteRunnerLabel) { 'expedite' } else { 'verify' }
                    HeadSha        = [string]$run.head_sha
                    PrHeadSha      = [string]$prObj.headRefOid
                    ReviewDecision = [string]$prObj.reviewDecision
                    IsDraft        = [bool]$prObj.isDraft
                    Urgent         = (Test-ExpediteUrgent -PrLabels (Get-ExpLabelNames $prObj) -IssueLabels $issueLabels)
                    StartedAt      = if ($job.started_at) { ConvertTo-ExpediteUtcText $job.started_at } else { ConvertTo-ExpediteUtcText $run.created_at }
                    CreatedAt      = ConvertTo-ExpediteUtcText $run.created_at
                })
        }
    }
    return $jobs.ToArray()
}

function Test-ExpVerifyGreenAtHead([string]$Sha) {
    $out = Invoke-ExpGh -AllowFail -GhArgs @('api', "repos/$script:ExpRepo/commits/$Sha/check-runs?check_name=verify&per_page=20")
    $data = ConvertFrom-ExpJson $out
    if (-not $data -or -not $data.check_runs) { return $false }
    $latest = @($data.check_runs) | Sort-Object { [datetime]$_.started_at } -Descending | Select-Object -First 1
    return ($latest.status -eq 'completed' -and $latest.conclusion -eq 'success')
}

function Wait-ExpRunsTerminal([long[]]$RunIds) {
    if ($script:ExpDryRun -or $RunIds.Count -eq 0) { return }
    $deadline = (Get-Date).AddSeconds($script:ExpCancelWaitSeconds)
    while ((Get-Date) -lt $deadline) {
        $open = @($RunIds | Where-Object {
                $r = ConvertFrom-ExpJson (Invoke-ExpGh -AllowFail -GhArgs @('api', "repos/$script:ExpRepo/actions/runs/$_"))
                $r -and $r.status -ne 'completed'
            })
        if ($open.Count -eq 0) { return }
        Start-Sleep -Seconds 5
    }
}

# Frees a regular runner for the expedited PR. Returns log lines.
function Invoke-ExpPreempt {
    param([int]$ForPr, [object[]]$Jobs)
    $candidates = @($Jobs | Where-Object { $_.Lane -eq 'verify' -and $_.PrNumber -ne $ForPr })
    $runningCount = @($candidates | Where-Object Status -eq 'in_progress').Count
    $queuedCount = @($candidates | Where-Object Status -eq 'queued').Count
    $needsRunner = ($queuedCount -gt 0 -or $runningCount -ge $script:ExpVerifyRunnerCount)
    $plan = Get-ExpeditePreemptPlan -Candidates $candidates -NeedsRunner $needsRunner -ProtectAfterMinutes (Get-ExpeditePreemptProtectMinutes)
    $victims = @()
    if ($plan.Running) { $victims += [pscustomobject]@{ Job = $plan.Running; Why = $plan.Reason } }
    foreach ($q in $plan.QueuedAhead) { $victims += [pscustomobject]@{ Job = $q; Why = 'queued-ahead' } }
    $lines = @()
    if ($victims.Count -eq 0) {
        return @("preempt: none ($($plan.Reason); running=$runningCount queued=$queuedCount runners=$script:ExpVerifyRunnerCount)")
    }
    $runIds = @($victims | ForEach-Object { $_.Job.RunId } | Select-Object -Unique)
    foreach ($id in $runIds) { [void](Invoke-ExpGh -Mutation -AllowFail -GhArgs @('run', 'cancel', "$id", '--repo', $script:ExpRepo)) }
    Wait-ExpRunsTerminal -RunIds $runIds
    foreach ($v in $victims | Sort-Object { $_.Job.RunId } -Unique) {
        $requeued = Invoke-ExpGh -Mutation -AllowFail -GhArgs @('run', 'rerun', "$($v.Job.RunId)", '--repo', $script:ExpRepo)
        $state = if ($null -ne $requeued) { 're-queued' } else { 'RE-QUEUE FAILED - rerun it by hand' }
        $lines += "preempt: cancelled run $($v.Job.RunId) of #$($v.Job.PrNumber) ($($v.Job.Status)) for expedite of #$ForPr, reason=$($v.Why); $state"
    }
    return $lines
}

function Invoke-ExpDispatch {
    param([object]$PrObj, [object[]]$Jobs)
    $n = [int]$PrObj.number
    $mine = @($Jobs | Where-Object { $_.PrNumber -eq $n -and $_.HeadSha -eq $PrObj.headRefOid })
    $expediteBusyByOther = @($Jobs | Where-Object { $_.Lane -eq 'expedite' -and $_.PrNumber -ne $n -and $_.Status -eq 'in_progress' }).Count -gt 0
    if (@($mine | Where-Object { $_.Lane -eq 'expedite' -and ($_.Status -eq 'in_progress' -or -not $expediteBusyByOther) }).Count -gt 0) {
        return @("#${n}: verify at head already on the expedite runner")
    }
    if (@($mine | Where-Object { $_.Status -eq 'in_progress' }).Count -gt 0 -and $expediteBusyByOther) {
        return @("#${n}: verify at head already running on a regular runner")
    }
    if (Test-ExpVerifyGreenAtHead -Sha $PrObj.headRefOid) {
        return @("#${n}: verify already green at head $($PrObj.headRefOid)")
    }
    $lane = if ($expediteBusyByOther) { 'verify' } else { 'expedite' }
    $lines = @()
    $ok = Invoke-ExpGh -Mutation -AllowFail -GhArgs @('workflow', 'run', 'verify.yml', '--repo', $script:ExpRepo, '--ref', [string]$PrObj.headRefName, '-f', "pr=$n", '-f', "lane=$lane")
    if ($null -ne $ok) {
        $lines += "#${n}: verify dispatched on lane=$lane (ref $($PrObj.headRefName))"
    }
    else {
        # A branch cut before verify.yml gained its workflow_dispatch trigger has none. Updating it
        # from main brings the trigger AND starts a pull_request run whose runs-on reads the new
        # label (a push voids a standing approval - expedite outranks it).
        $upd = Invoke-ExpGh -Mutation -AllowFail -GhArgs @('pr', 'update-branch', "$n", '--repo', $script:ExpRepo)
        $lines += if ($null -ne $upd) { "#${n}: dispatch refused (branch predates the dispatch trigger); branch updated from main, its pull_request run routes by label" } else { "#${n}: dispatch refused and update-branch failed - push to the branch to re-route it" }
    }
    if ($lane -eq 'verify') { $lines += @(Invoke-ExpPreempt -ForPr $n -Jobs $Jobs) }
    return $lines
}

function Invoke-ExpediteMain {
    [CmdletBinding()]
    param([int]$Pr, [int]$Issue, [string]$Reason, [switch]$Sync, [switch]$Clear, [string]$Repo, [string]$GhPath,
        [int]$VerifyRunnerCount = 4, [int]$CancelWaitSeconds = 90, [switch]$DryRun)

    $script:ExpVerifyRunnerCount = $VerifyRunnerCount
    $script:ExpCancelWaitSeconds = $CancelWaitSeconds
    $script:ExpDryRun = [bool]$DryRun
    if (($Pr -and $Issue) -or (-not $Pr -and -not $Issue)) { throw 'expedite.ps1: pass exactly one of -Pr <N> or -Issue <N>' }
    if (-not $Sync -and -not $Clear -and -not $Reason) { throw 'expedite.ps1: -Reason "<text>" is required for an explicit expedite' }
    $script:ExpLog.Clear()
    $script:ExpGhExe = Resolve-GhExe -GhPath $GhPath
    $script:ExpRepo = Resolve-RepoSlug -Repo $Repo -StartDir (Split-Path -Parent $PSScriptRoot)

    $t = Resolve-ExpTargets -Pr $Pr -Issue $Issue

    if ($Clear) {
        # A PR's close clears the PR (and, once merged, the issues it closes); an issue's close
        # clears the issue. An open PR of a closed issue keeps its label until it closes itself.
        $merged = @($t.Prs | Where-Object { $_.state -eq 'MERGED' }).Count -gt 0
        $toClear = @(
            foreach ($p in $t.Prs) { if ($Pr -or $p.state -ne 'OPEN') { $p } }
            foreach ($i in $t.Issues) { if ($Issue -or $merged -or $i.state -eq 'CLOSED') { $i } }
        )
        foreach ($item in $toClear) {
            if ((Get-ExpLabelNames $item) -contains $script:ExpediteLabel) {
                Remove-ExpLabel ([int]$item.number)
                Write-ExpLog "clear: #$($item.number) label removed"
            }
        }
        if ($script:ExpLog.Count -eq 0) { Write-ExpLog 'clear: nothing carried the label' }
        return $script:ExpLog.ToArray()
    }

    $prLabels = @($t.Prs | ForEach-Object { Get-ExpLabelNames $_ })
    $issueLabels = @($t.Issues | ForEach-Object { Get-ExpLabelNames $_ })
    if ($Sync -and -not (Test-ExpediteUrgent -PrLabels $prLabels -IssueLabels $issueLabels)) {
        Write-ExpLog 'sync: not urgent (no priority:expedite / conveyor-blocker) - nothing to do'
        return $script:ExpLog.ToArray()
    }
    if ($Sync -and -not $Reason) {
        $trigger = @(@($prLabels) + @($issueLabels) | Where-Object { $script:ExpediteTriggerLabels -contains $_ } | Select-Object -Unique) -join ', '
        $Reason = "auto (expedite.yml): carries $trigger"
    }
    $actor = if ($agent = Get-AnwisaEnv -Name 'ANWISA_AGENT') { $agent } elseif ($env:GITHUB_ACTOR) { "$env:GITHUB_ACTOR via expedite.yml" } else { 'owner' }

    $openPrs = @($t.Prs | Where-Object { $_.state -eq 'OPEN' })
    $added = @()
    foreach ($item in @($t.Issues | Where-Object { $_.state -eq 'OPEN' }) + $openPrs) {
        if ((Get-ExpLabelNames $item) -notcontains $script:ExpediteLabel) { Add-ExpLabel ([int]$item.number); $added += [int]$item.number }
    }
    if (-not $Sync -or $added.Count -gt 0) {
        foreach ($item in @($t.Issues | Where-Object { $_.state -eq 'OPEN' }) + $openPrs) {
            Add-ExpComment ([int]$item.number) "**priority:expedite** - set by $actor. Reason: $Reason"
        }
    }
    Write-ExpLog "label: added to $(if ($added) { ($added | ForEach-Object { "#$_" }) -join ', ' } else { 'nothing (already set)' })"

    if ($openPrs.Count -eq 0) {
        Write-ExpLog 'no open PR yet - its pull_request run will route to the expedite runner by label once it exists'
        return $script:ExpLog.ToArray()
    }
    $allOpen = ConvertFrom-ExpJson (Invoke-ExpGh -GhArgs @('pr', 'list', '--repo', $script:ExpRepo, '--state', 'open', '--limit', '200', '--json',
            'number,labels,headRefName,headRefOid,isDraft,reviewDecision,closingIssuesReferences,body'))
    $jobs = @(Get-ExpVerifyJobs -OpenPrs @($allOpen))
    $preemptLines = @()
    foreach ($p in $openPrs) {
        foreach ($line in @(Invoke-ExpDispatch -PrObj $p -Jobs $jobs)) {
            Write-ExpLog $line
            if ($line -like 'preempt: cancelled*') { $preemptLines += $line }
        }
        if ($preemptLines.Count -gt 0) {
            Add-ExpComment ([int]$p.number) ("**expedite preempt log**`n" + (($preemptLines | ForEach-Object { "- $_" }) -join "`n"))
            $preemptLines = @()
        }
    }
    return $script:ExpLog.ToArray()
}

if ($MyInvocation.InvocationName -ne '.') {
    Set-GhOutputEncoding
    [void](Invoke-ExpediteMain -Pr $Pr -Issue $Issue -Reason $Reason -Sync:$Sync -Clear:$Clear -Repo $Repo -GhPath $GhPath `
            -VerifyRunnerCount $VerifyRunnerCount -CancelWaitSeconds $CancelWaitSeconds -DryRun:$DryRun)
}
