# The two PM-pass hold lists, collected from GitHub (the pure part: lib/triage.ps1).
# Requires lib/gh.ps1 (Invoke-Gh) and lib/triage.ps1 dot-sourced first.
#
#   Get-TriageHolds -GhExe <gh> -Repo o/r [-HarnessRoot <root>] [-NowUtc <utc>]
#       -> {StaleClaims; BacklogPrs}: held issues with no activity for 45+ minutes,
#          and open PRs whose task sits in status:backlog.

function Get-TriageHoldJson {
    param([string]$GhExe, [string[]]$GhArgs)
    $r = Invoke-Gh -GhExe $GhExe -GhArgs $GhArgs
    if ($r.ExitCode -ne 0) { throw "gh $($GhArgs[0..1] -join ' ') failed: $($r.Output) $($r.StdErr)" }
    $text = ([string]($r.Output | Out-String)).Trim()
    if (-not $text) { return @() }
    return @($text | ConvertFrom-Json | ForEach-Object { $_ })
}

# No `commits` here - its nested authors connection multiplies the GraphQL node count past
# GitHub's 500000 limit. A push bumps the PR's updatedAt, which is the activity signal that is left.
function Get-TriageHoldPrListArgs {
    param([Parameter(Mandatory = $true)][string]$Repo)
    return @('pr', 'list', '--repo', $Repo, '--state', 'open', '--limit', '100', '--json', 'number,title,body,createdAt,updatedAt')
}

function Get-TriageHolds {
    param([Parameter(Mandatory = $true)][string]$GhExe, [Parameter(Mandatory = $true)][string]$Repo, [string]$HarnessRoot = '', [datetime]$NowUtc = [datetime]::UtcNow)
    $held = @()
    foreach ($label in 'status:in-progress', 'status:review') {
        $held += @(Get-TriageHoldJson -GhExe $GhExe -GhArgs @('issue', 'list', '--repo', $Repo, '--state', 'open', '--label', $label, '--limit', '200', '--json', 'number,title,labels,updatedAt,comments'))
    }
    $held = @($held | Group-Object { [int]$_.number } | ForEach-Object { $_.Group[0] })
    $backlog = @(Get-TriageHoldJson -GhExe $GhExe -GhArgs @('issue', 'list', '--repo', $Repo, '--state', 'open', '--label', 'status:backlog', '--limit', '500', '--json', 'number,title,labels'))
    $prs = @(Get-TriageHoldJson -GhExe $GhExe -GhArgs (Get-TriageHoldPrListArgs -Repo $Repo))
    return [pscustomobject]@{
        StaleClaims = @(Select-TriageStaleClaims -Issues $held -Prs $prs -Repo $Repo -NowUtc $NowUtc)
        BacklogPrs  = @(Select-TriageBacklogPrs -BacklogIssues $backlog -Prs $prs -Repo $Repo -NowUtc $NowUtc)
    }
}

# Pure: the packet section for both lists (English, like the rest of the packet).
function Format-TriageHoldsSection {
    param($Holds, [string]$Repo)
    $sb = [System.Text.StringBuilder]::new()
    $stale = @($Holds.StaleClaims); $prs = @($Holds.BacklogPrs)
    $null = $sb.AppendLine("## Stale claims ($($stale.Count))").AppendLine()
    $null = $sb.AppendLine('Decide each one, there is no third option: `{"issue": N, "decision": "release-claim", "reason": "one line"}` -')
    $null = $sb.AppendLine('the claim is released, the task goes to `status:next`; if it was released before ("released before"), the task goes to `status:backlog` with a signal to the loop.').AppendLine()
    foreach ($s in $stale) {
        $null = $sb.AppendLine("- #$($s.Number) $($s.Title) [$($s.Label)] - holder: $(if ($s.Holder) { $s.Holder } else { 'not found' }); last activity: $($s.LastActivity.ToString('u')) ($($s.IdleMinutes) min ago); PR: $(if (@($s.Prs).Count) { (@($s.Prs) | ForEach-Object { "#$_" }) -join ', ' } else { 'none' }); released before: $($s.PriorReleases)")
    }
    $null = $sb.AppendLine().AppendLine("## Open PRs whose task is in status:backlog ($($prs.Count))").AppendLine()
    $null = $sb.AppendLine('Decide each one: `{"issue": N, "decision": "pr-to-next", "reason": "..."}` (the task goes to `status:next`, the PR moves on) or').AppendLine('`{"pr": M, "decision": "pr-close", "reason": "..."}` (the PR is closed). "Leave it as is" is not an option.').AppendLine()
    foreach ($p in $prs) {
        $null = $sb.AppendLine("- PR #$($p.Pr) $($p.PrTitle) - task #$($p.Issue) $($p.IssueTitle); PR open for $($p.AgeHours) h; last activity: $($p.LastActivity.ToString('u'))")
    }
    return $sb.ToString()
}
