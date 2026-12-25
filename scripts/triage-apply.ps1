#Requires -Version 7
# Applies the PM's structured triage answer: labels, comments and closing
# are done by code from the answer, never by the model by hand, so every decision is the same
# shape and checkable.
#
#   pwsh scripts/triage-apply.ps1 -Repo owner/repo -DecisionFile decisions.json [-DryRun]
#
# decisions.json: [{"issue":N,"decision":"next|backlog|duplicate-of|already-fixed-by|close|not-ready|absorbed-by",
#                   (not-ready: a status:next task whose body a gate reads as a hole -> status:backlog),
#                   "wave":0..9 (next),"target":M (duplicate-of / already-fixed-by / absorbed-by = the open rework),"reason":"..."}]
# A decision for an issue that already has a status:* (or is umbrella/digest/journal/needs-owner), or one that fails the schema, is refused and
# reported; the others are still applied. Exit: 0 all applied, 2 some refused, 1 gh failure.
#
# Hold decisions, for the two lists of the packet only: {"issue":N,"decision":"release-claim",
# "reason":".."} (status:next - or status:backlog when the claim expired before, with a
# `triage-apply: SIGNAL ...` line for the PM in this output; it writes nowhere else),
# {"issue":N,"decision":"pr-to-next","reason":".."} and {"pr":M,"decision":"pr-close","reason":".."}.

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Repo,
    [Parameter(Mandatory = $true)][string]$DecisionFile,
    [switch]$DryRun,
    [string]$GhPath,
    [string]$RepoRoot = (Get-Location).Path,
    # The cycle's places (0 = no queue guard) and the current milestone title for the body repair.
    [int]$Places = 0,
    [string]$CurrentMilestone = ''
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib\gh-encoding.ps1')
. (Join-Path $PSScriptRoot 'lib\gh.ps1')
. (Join-Path $PSScriptRoot 'lib\issue-intake.ps1')
. (Join-Path $PSScriptRoot 'lib\triage.ps1')
. (Join-Path $PSScriptRoot 'lib\target-labels.ps1')
. (Join-Path $PSScriptRoot 'lib\owned-process.ps1')
. (Join-Path $PSScriptRoot 'lib\triage-holds.ps1')

function Invoke-TriageApplyMain {
    param([string]$Repo, [string]$DecisionFile, [switch]$DryRun, [string]$GhPath, [string]$RepoRoot, [int]$Places = 0, [string]$CurrentMilestone = '')
    Set-GhOutputEncoding
    $gh = Resolve-GhExe -GhPath $GhPath
    $decisions = @(Get-Content -LiteralPath $DecisionFile -Raw -Encoding UTF8 | ConvertFrom-Json | ForEach-Object { $_ })
    $refused = 0
    $repoLabels = @()
    $ll = Invoke-Gh -GhExe $gh -GhArgs @('label', 'list', '--repo', $Repo, '--limit', '500', '--json', 'name')
    if ($ll.ExitCode -eq 0) { $repoLabels = @(($ll.Output | Out-String) | ConvertFrom-Json | ForEach-Object { $_.name }) }
    $failed = 0
    if (-not $DryRun) {
        # The labels the harness sets (waiting, status:*) exist in the target repo before any decision.
        try { if (Confirm-TargetRepoLabels -Repo $Repo -GhExe $gh) { $repoLabels = @(((Invoke-Gh -GhExe $gh -GhArgs @('label', 'list', '--repo', $Repo, '--limit', '500', '--json', 'name')).Output | Out-String) | ConvertFrom-Json | ForEach-Object { $_.name }) } }
        catch { Write-Host "triage-apply: FINDING target-labels|$Repo`: $($_.Exception.Message)" -ForegroundColor Red; return 1 }
    }
    $holds = $null
    # Owner-only repos (factoryLoop.pmTriageOwnerOnlyRepos) accept `next` only with priority:expedite.
    $ownerOnly = [bool](Test-TriageOwnerOnly -Repo $Repo -HarnessRoot (Split-Path -Parent $PSScriptRoot))
    foreach ($d in $decisions) {
        if ($script:TriageHoldDecisions -contains [string]$d.decision) {
            # Decided against the lists code builds now, so only a listed hold can be acted on.
            if (-not $holds) { $holds = Get-TriageHolds -GhExe $gh -Repo $Repo -HarnessRoot (Split-Path -Parent $PSScriptRoot) }
            $holdExtra = @{}
            if ([string]$d.decision -eq 'release-claim' -and $Places -gt 0) {
                # The second release goes to the backlog only if the queue guard agrees.
                $lv = Invoke-Gh -GhExe $gh -GhArgs @('issue', 'view', "$([int]$d.issue)", '--repo', $Repo, '--json', 'labels')
                $hl = if ($lv.ExitCode -eq 0) { @((($lv.Output | Out-String) | ConvertFrom-Json).labels | ForEach-Object { $_.name }) } else { @() }
                $hq = Invoke-Gh -GhExe $gh -GhArgs @('issue', 'list', '--repo', $Repo, '--state', 'open', '--label', 'status:next', '--limit', '200', '--json', 'number')
                $hqs = if ($hq.ExitCode -eq 0) { @(($hq.Output | Out-String) | ConvertFrom-Json | ForEach-Object { $_ }).Count } else { 0 }
                $he = Invoke-Gh -GhExe $gh -GhArgs (Get-QueueEventsGhArgs -Repo $Repo -Issue ([int]$d.issue))
                $hev = if ($he.ExitCode -eq 0) { @(ConvertFrom-QueueEventsOutput -Output ([string]($he.Output | Out-String))) } else { @() }
                $holdExtra = @{ Labels = $hl; Places = $Places; QueueSize = $hqs; StatusEvents = $hev }
            }
            $plan = ConvertTo-TriageHoldPlan -Decision $d -Repo $Repo -StaleClaims @($holds.StaleClaims) -BacklogPrs @($holds.BacklogPrs) @holdExtra
            if ($plan.Error) { $refused++; Write-Host "triage-apply: REFUSED $($plan.Decision) #$($plan.Issue)$(if ($plan.Pr) { " PR #$($plan.Pr)" }): $($plan.Error)" -ForegroundColor Yellow; continue }
            foreach ($call in $plan.Calls) {
                if ($DryRun) { Write-Host "DRY: gh $($call -join ' ')"; continue }
                $r = Invoke-Gh -GhExe $gh -GhArgs $call
                if ($r.ExitCode -ne 0) { Write-Host "triage-apply: gh $($call[0..2] -join ' ') failed: $($r.StdErr)" -ForegroundColor Red; return 1 }
            }
            Write-Host "triage-apply: $(if ($plan.Pr) { "PR #$($plan.Pr)" } else { "#$($plan.Issue)" }) -> $($plan.Decision)"
            # The PM's signal is output only: no comment in another repository or issue.
            if ($plan.Signal) { Write-Host "triage-apply: SIGNAL $($plan.Signal)" -ForegroundColor Yellow }
            continue
        }
        $labels = @()
        $v = Invoke-Gh -GhExe $gh -GhArgs @('issue', 'view', "$([int]$d.issue)", '--repo', $Repo, '--json', 'labels,state,body,milestone,createdAt,comments')
        if ($v.ExitCode -ne 0) { Write-Host "triage-apply: #$($d.issue) not readable: $($v.StdErr)" -ForegroundColor Red; return 1 }
        $info = ($v.Output | Out-String) | ConvertFrom-Json
        if ($info.state -eq 'OPEN') { $labels = @($info.labels | ForEach-Object { $_.name }) }
        $extra = @{}
        if ([string]$d.decision -eq 'not-ready' -and $Places -gt 0) {
            # The queue the guard sees = status:next tasks now; the task's own flip history.
            $q = Invoke-Gh -GhExe $gh -GhArgs @('issue', 'list', '--repo', $Repo, '--state', 'open', '--label', 'status:next', '--limit', '200', '--json', 'number')
            $qs = if ($q.ExitCode -eq 0) { @(($q.Output | Out-String) | ConvertFrom-Json | ForEach-Object { $_ }).Count } else { 0 }
            $er = Invoke-Gh -GhExe $gh -GhArgs (Get-QueueEventsGhArgs -Repo $Repo -Issue ([int]$d.issue))
            $evs = if ($er.ExitCode -eq 0) { @(ConvertFrom-QueueEventsOutput -Output ([string]($er.Output | Out-String))) } else { @() }
            $extra = @{ Places = $Places; QueueSize = $qs; StatusEvents = $evs }
        }
        if ([string]$d.decision -eq 'absorbed-by' -and [int]$d.target -gt 0) {
            # The native blocked-by relation takes the rework's database id; only an open issue counts.
            $tv = Invoke-Gh -GhExe $gh -GhArgs @('api', "repos/$Repo/issues/$([int]$d.target)", '--jq', 'select(.state == "open") | .id')
            $tid = [long]0
            if ($tv.ExitCode -eq 0) { [void][long]::TryParse(([string]($tv.Output | Out-String)).Trim(), [ref]$tid) }
            $extra = @{ TargetId = $tid }
        }
        $extra.OwnerOnly = $ownerOnly
        $extra.CommentBodies = @(@($info.comments) | Where-Object { $_ } | ForEach-Object { [string]$_.body })
        $plan =ConvertTo-TriagePlan -Decision $d -Repo $Repo -Labels $labels -RepoLabels $repoLabels -Issue $info -CurrentMilestone $CurrentMilestone @extra
        if ($plan.Error) { $refused++; Write-Host "triage-apply: REFUSED #$($plan.Issue) $($plan.Decision): $($plan.Error)" -ForegroundColor Yellow; continue }
        $failedCall = $null
        foreach ($call in $plan.Calls) {
            if ($DryRun) { Write-Host "DRY: gh $($call -join ' ')"; continue }
            $r = Invoke-Gh -GhExe $gh -GhArgs $call
            if ($r.ExitCode -ne 0) { $failedCall = [pscustomobject]@{ Call = $call; Error = "$($r.StdErr) $($r.Output)".Trim() }; break }
        }
        if ($failedCall) {
            # A gh failure (e.g. "label not found") fails this task and is a finding; the others go on.
            $failed++
            Write-Host "triage-apply: FAILED #$($plan.Issue) $($plan.Decision): gh $($failedCall.Call[0..2] -join ' ') failed: $($failedCall.Error)" -ForegroundColor Red
            Write-Host "triage-apply: FINDING triage-apply-gh-failed|$Repo#$($plan.Issue): decision '$($plan.Decision)' not applied, gh said: $($failedCall.Error)" -ForegroundColor Red
            continue
        }
        Write-Host "triage-apply: #$($plan.Issue) -> $($plan.Decision)$(if ($plan.Unchanged) { ' (unchanged, no comment)' })"
    }
    if ($failed -gt 0) { return 1 }
    return $(if ($refused -gt 0) { 2 } else { 0 })
}

if ($MyInvocation.InvocationName -ne '.') {
    exit (Invoke-TriageApplyMain -Repo $Repo -DecisionFile $DecisionFile -DryRun:$DryRun -GhPath $GhPath -RepoRoot $RepoRoot -Places $Places -CurrentMilestone $CurrentMilestone)
}
