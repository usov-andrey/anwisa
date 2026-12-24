# Closes an OPEN non-umbrella task whose `part of #N` / `progress on #N` PR is MERGED.
# A task is resolved once its PR is merged.
#
# The scan is Get-MergedPrResolutionCandidates below: it reads the merged PR's body, so it also
# catches a task nobody holds. The rest of this file only does the I/O: list, comment naming the
# PR, close. Run as a loop maintenance step for every repo the
# loop serves (-Repo), once per pass; the first run closes the backlog (-Limit sets how far back the
# merged PRs are read), later runs find a handful at most.
#
# Undo: reopen the issue. A task the owner reopened on purpose is not closed again for the same PR -
# the comment carries a marker `merged-pr-close:#<PR>` and an issue that already has it is skipped.
#
# Output: one line per closed issue and `factory-counters: {"closed":N,"candidates":M}`.
# Exit 0 also when nothing was found; 1 when GitHub could not be read.

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Repo,
    [string]$GhPath,
    [int]$Limit = 300,
    [int]$IssueLimit = 1000,
    [switch]$DryRun
)

$ErrorActionPreference = "Stop"

. "$PSScriptRoot\lib\gh-encoding.ps1"
. "$PSScriptRoot\lib\gh.ps1"
. "$PSScriptRoot\lib\issue-references.ps1"

# A merged PR that names an OPEN task leaves that task resolved. Pure. $MergedPrs: objects
# with number/body/mergedAt; $OpenIssues: objects with number/labels (name list or label objects).
# A task is a candidate when a merged PR names it with `part of`/`progress on` and it is OPEN, not
# an `umbrella` (an umbrella is resolved by its own AC) and not held right now (`status:in-progress`:
# a live worker may be on it; the claim release clears the label first).
# A task that another OPEN PR still names (`part of #N` / `progress on #N` / a closing
# keyword; $OpenPrs: objects with number/body) is not a candidate - the rest of the work is already
# in that PR, and closing the task would leave it without a worker (seen live: one PR merged
# while a sibling PR for the same task was still open).
# Needs scripts/lib/issue-references.ps1. Returns {Issue; Pr; MergedAt}, newest merge per issue.
function Get-MergedPrResolutionCandidates {
    [CmdletBinding()]
    param(
        [AllowEmptyCollection()][object[]]$MergedPrs = @(),
        [AllowEmptyCollection()][object[]]$OpenIssues = @(),
        [AllowEmptyCollection()][object[]]$OpenPrs = @()
    )
    $open = @{}
    foreach ($i in @($OpenIssues | Where-Object { $_ })) {
        $names = @(@($i.labels) | Where-Object { $_ } | ForEach-Object { if ($_ -is [string]) { $_ } else { [string]$_.name } })
        if ($names -contains 'umbrella' -or $names -contains 'status:in-progress') { continue }
        $open[[int]$i.number] = $true
    }
    foreach ($pr in @($OpenPrs | Where-Object { $_ })) {
        $body = Remove-MarkdownCodeSpans ([string]$pr.body)
        foreach ($n in @(@(Get-TrancheReferenceNumbers $body) + @(Get-ClosingKeywordIssueNumbers $body))) {
            $open.Remove([int]$n)
        }
    }
    $best = @{}
    foreach ($pr in @($MergedPrs | Where-Object { $_ -and $_.mergedAt })) {
        $body = Remove-MarkdownCodeSpans ([string]$pr.body)
        # Tranche references only: a closing keyword on a merged PR already closed its issue (GitHub),
        # so an OPEN one is a deliberate reopen - and a keyword scan also reads "does not close #N".
        foreach ($n in @(Get-TrancheReferenceNumbers $body)) {
            if (-not $open.ContainsKey([int]$n)) { continue }
            $at = [datetime]$pr.mergedAt
            if (-not $best.ContainsKey([int]$n) -or $at -gt $best[[int]$n].MergedAt) {
                $best[[int]$n] = [pscustomobject]@{ Issue = [int]$n; Pr = [int]$pr.number; MergedAt = $at }
            }
        }
    }
    return @($best.Values | Sort-Object Issue)
}

function Get-MergedPrCloseMarker([int]$Pr) { return "merged-pr-close:#$Pr" }

# `gh api --paginate --slurp` returns an array of pages; flatten to the event objects.
function Expand-TimelineEvents($Items) {
    foreach ($i in @($Items)) {
        if ($null -eq $i) { continue }
        if ($i -is [System.Array]) { Expand-TimelineEvents $i } else { $i }
    }
}

function Invoke-GhJsonList {
    param($GhExe, [string[]]$GhArgs)
    $r = Invoke-Gh -GhExe $GhExe -GhArgs $GhArgs
    if ($r.ExitCode -ne 0) { throw "gh $($GhArgs -join ' ') failed: $($r.Output) $($r.StdErr)" }
    $text = ($r.Output | Out-String).Trim()
    if (-not $text) { return @() }
    return @($text | ConvertFrom-Json)
}

function Invoke-MergedPrIssueCloseMain {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Repo,
        [string]$GhPath,
        [int]$Limit = 300,
        [int]$IssueLimit = 1000,
        [switch]$DryRun
    )
    try {
        Set-GhOutputEncoding
        $ghExe = Resolve-GhExe -GhPath $GhPath
        $prs = Invoke-GhJsonList $ghExe @("pr", "list", "--repo", $Repo, "--state", "merged", "--limit", "$Limit", "--json", "number,body,mergedAt")
        $issues = Invoke-GhJsonList $ghExe @("issue", "list", "--repo", $Repo, "--state", "open", "--limit", "$IssueLimit", "--json", "number,labels")
        $openPrs = Invoke-GhJsonList $ghExe @("pr", "list", "--repo", $Repo, "--state", "open", "--limit", "$Limit", "--json", "number,body")
        $candidates = @(Get-MergedPrResolutionCandidates -MergedPrs $prs -OpenIssues $issues -OpenPrs $openPrs)

        $closed = 0
        foreach ($c in $candidates) {
            $marker = Get-MergedPrCloseMarker $c.Pr
            # One timeline call gives both the reopen events and the comment bodies (marker).
            $pages = Invoke-GhJsonList $ghExe @("api", "repos/$Repo/issues/$($c.Issue)/timeline", "--paginate", "--slurp")
            $events = @(Expand-TimelineEvents $pages)
            $already = @($events | Where-Object { $_.event -eq 'commented' -and ([string]$_.body).Contains($marker) })
            if ($already.Count -gt 0) {
                Write-Host "skip #$($c.Issue): already closed once for PR #$($c.Pr) and reopened - left open"
                continue
            }
            $reopens = @($events | Where-Object { $_.event -eq 'reopened' -and $_.created_at } | ForEach-Object { [datetime]$_.created_at })
            if ($reopens.Count -gt 0 -and ($reopens | Measure-Object -Maximum).Maximum -gt $c.MergedAt) {
                Write-Host "skip #$($c.Issue): reopened after PR #$($c.Pr) merged"
                continue
            }
            if ($DryRun) {
                Write-Host "DRYRUN: would close #$($c.Issue) (PR #$($c.Pr) merged $($c.MergedAt.ToString('o')))"
                continue
            }
            $body = "Closed mechanically: PR #$($c.Pr) merged ($($c.MergedAt.ToString('yyyy-MM-dd HH:mm', [cultureinfo]::InvariantCulture)) UTC) with ``part of #$($c.Issue)``. A merged task counts as resolved; any remaining work stays in this task. Closed by mistake or the fix is wrong - reopen this task instead of filing a new one; it will not be closed again.`n`n<!-- $marker -->"
            $tmp = [System.IO.Path]::GetTempFileName()
            try {
                [System.IO.File]::WriteAllText($tmp, $body, (New-Object System.Text.UTF8Encoding $false))
                $cm = Invoke-Gh -GhExe $ghExe -GhArgs @("issue", "comment", "$($c.Issue)", "--repo", $Repo, "--body-file", $tmp)
                if ($cm.ExitCode -ne 0) { Write-Host "!! comment on #$($c.Issue) failed: $($cm.Output) $($cm.StdErr) - not closed"; continue }
            }
            finally { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
            $cl = Invoke-Gh -GhExe $ghExe -GhArgs @("issue", "close", "$($c.Issue)", "--repo", $Repo, "--reason", "completed")
            if ($cl.ExitCode -ne 0) { Write-Host "!! close of #$($c.Issue) failed: $($cl.Output) $($cl.StdErr)"; continue }
            $closed++
            Write-Host "closed #$($c.Issue) (PR #$($c.Pr))"
        }
        Write-Host "merged-pr-issue-close: repo=$Repo candidates=$($candidates.Count) closed=$closed"
        Write-Host ("factory-counters: " + (@{ closed = $closed; candidates = $candidates.Count } | ConvertTo-Json -Compress))
        return 0
    }
    catch {
        Write-Host "merged-pr-issue-close.ps1 failed: $($_.Exception.Message)" -ForegroundColor Red
        return 1
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    exit (Invoke-MergedPrIssueCloseMain -Repo $Repo -GhPath $GhPath -Limit $Limit -IssueLimit $IssueLimit -DryRun:$DryRun)
}
