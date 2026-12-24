#Requires -Version 7
# Files a defect for a red daily verify straight from the workflow that ran it.
# Once the LLM dispatcher is gone nobody reads the "RED - main is broken"
# commit status of verify-daily.yml, and the insurance rule "the daily caught what the PR-time
# test selection missed => fix the test<->file link" only works if the red run itself opens the
# task.
#
# For every failed item in the verify log (test files from the infra-tier failure marker,
# gates from the gate failure marker; both live in scripts/data/daily-red-strings.json):
#   - an OPEN issue whose title carries the same item already exists -> a "repeat" comment with
#     the run link, nothing new is created;
#   - otherwise -> a new issue `type:defect wave:0` with the item, the run link and the full
#     failed list, filed through scripts/lib/issue-intake.ps1: born on
#     no `status:*` with fingerprint `test:<item>` and urgent triage `main-red`.
# A red run whose log names no failed item still files one issue keyed "unidentified failure".
#
# Runs with the built-in GITHUB_TOKEN (`issues: write` in the workflow); no personal token.
# Unlike the advisory siblings this one FAILS LOUDLY (throws, non-zero exit) when `gh` fails: a
# red daily that silently opened nothing is the exact gap it closes.
#
#   pwsh scripts/daily-red-to-issue.ps1 -LogPath verify-daily.log -RunUrl <url> [-Repo o/r] [-HeadSha <sha>]
#   pwsh scripts/daily-red-to-issue.ps1 -LogDir <dir> -RunUrl <url>
#
# -LogDir (issue 4058): the daily runs as several lane jobs, and verify-daily-status passes the
# downloaded artifacts of all of them - one subdirectory per job with its verify-daily.log and,
# when verify.ps1 ended on its own, verify.exit. The logs are read as one, so an item that two
# jobs report is filed or commented once per run; a job with a log but no verify.exit was killed
# by its step limit, which counts as -TimedOut.
#
# With -HeadSha and -Kind main the run's head is compared with the current `main`; if
# main has moved on, nothing is filed and no repeat comment is added - the next verify-main run on
# the fresh head decides. -Kind daily ignores -HeadSha: the daily is the only full, unscoped run
# (verify-main is diff-selected), so no fresh-head run would re-detect its red.

[CmdletBinding()]
param(
    [string]$LogPath,
    [string]$LogDir,
    [string]$RunUrl,
    [string]$Repo,
    [string]$GhPath,
    [string]$StartDir,
    [string[]]$Labels = @("type:defect", "wave:0"),
    # Opt in to Sortie's queue for red main; daily runs keep their intake route.
    [string]$QueueLabel,
    [Nullable[datetime]]$NowUtc,
    # `main`: a red verify-main run after a merge - overlays the `main` block of
    # the strings file (title prefix, repeat comment, body head/rule) on the daily wording.
    [ValidateSet("daily", "main")][string]$Kind = "daily",
    # Head the red run verified: when main has moved on, nothing is filed.
    [string]$HeadSha,
    # The step limit killed verify; the runner's "timed out" line is an annotation, not in the tee'd log.
    [switch]$TimedOut
)

$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot

. "$PSScriptRoot\lib\gh-encoding.ps1"
. "$PSScriptRoot\lib\gh.ps1"
. "$PSScriptRoot\lib\verify-log-failures.ps1"
. "$PSScriptRoot\lib\issue-intake.ps1"
. "$PSScriptRoot\lib\label-names.ps1"

$script:Str = Get-Content -LiteralPath (Join-Path $PSScriptRoot "data/daily-red-strings.json") -Raw -Encoding UTF8 | ConvertFrom-Json
function Set-DailyRedKind {
    param([string]$Kind)
    $script:Str = Get-Content -LiteralPath (Join-Path $PSScriptRoot "data/daily-red-strings.json") -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($Kind -eq "main") {
        foreach ($p in $script:Str.main.PSObject.Properties) { $script:Str.($p.Name) = $p.Value }
    }
    $script:TitlePrefix = $script:Str.titlePrefix
}
Set-DailyRedKind -Kind "daily"
$script:UnknownItem = $script:Str.unknownItem

function Get-DailyRedFailedItems {
    param([string[]]$Lines)
    return Get-VerifyLogRedItems -Lines $Lines
}

# When no failed item is named, the body says what the log does show (killed step,
# timeout, failure summary) - the lines are the evidence, so the cause is in the issue at once.
function Get-DailyRedFoundCause {
    param([string[]]$Lines)
    $found = [System.Collections.Generic.List[string]]::new()
    foreach ($line in $Lines) {
        if ($line -notmatch $script:Str.causePattern) { continue }
        $text = ($line -replace '^\S*\d{4}-\d\d-\d\dT[\d:.]+Z\s*', '').Trim()
        if ($text.Length -gt 300) { $text = $text.Substring(0, 300) }
        if ($text -and -not $found.Contains($text)) { $found.Add($text) }
        if ($found.Count -ge [int]$script:Str.causeMax) { break }
    }
    return $found.ToArray()
}

function Update-RedMainIssueLabels {
    param([string]$GhExe, [string]$Repo, [int]$Number, [string]$QueueLabel)
    $add = @('main-red', 'wave:0')
    if ($QueueLabel) {
        # Read current labels, including on a fingerprint repeat whose title has changed.
        $r = Invoke-Gh -GhExe $GhExe -GhArgs @('issue', 'view', "$Number", '--repo', $Repo, '--json', 'labels')
        if ($r.ExitCode -ne 0) { throw "gh issue view #$Number failed: $($r.Output) $($r.StdErr)" }
        $issue = ($r.Output | Out-String) | ConvertFrom-Json
        $prefix = ($QueueLabel -split ':', 2)[0] + ':'
        $owned = @($issue.labels | Where-Object { ([string]$_.name).StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase) })
        if ($owned.Count -eq 0) { $add += $QueueLabel }
    }
    $r = Invoke-Gh -GhExe $GhExe -GhArgs @('issue', 'edit', "$Number", '--repo', $Repo, '--add-label',
        ($add -join ','))
    if ($r.ExitCode -ne 0) { throw "gh issue edit #$Number failed: $($r.Output) $($r.StdErr)" }
}

# The lines of every lane log under $LogDir (sorted by job directory) and whether any lane was
# killed by its step limit (a log with no verify.exit beside it).
function Read-DailyRedLaneLogs {
    param([Parameter(Mandatory)][string]$LogDir)
    $lines = [System.Collections.Generic.List[string]]::new()
    $timedOut = $false
    $logs = @(Get-ChildItem -LiteralPath $LogDir -Filter 'verify-daily.log' -File -Recurse -ErrorAction SilentlyContinue |
        Sort-Object { $_.FullName } -Culture ([cultureinfo]::InvariantCulture))
    foreach ($log in $logs) {
        foreach ($line in @(Get-Content -LiteralPath $log.FullName -Encoding UTF8)) { $lines.Add([string]$line) }
        if (-not (Test-Path -LiteralPath (Join-Path $log.DirectoryName 'verify.exit') -PathType Leaf)) { $timedOut = $true }
    }
    return [pscustomobject]@{ Lines = $lines.ToArray(); TimedOut = $timedOut; Count = $logs.Count }
}

function Invoke-DailyRedToIssueMain {
    [CmdletBinding()]
    param(
        [string]$LogPath, [string]$LogDir, [string]$RunUrl, [string]$Repo, [string]$GhPath, [string]$StartDir,
        [string[]]$Labels = @("type:defect", "wave:0"), [Nullable[datetime]]$NowUtc,
        [string]$QueueLabel,
        [ValidateSet("daily", "main")][string]$Kind = "daily",
        [string]$HeadSha,
        [switch]$TimedOut
    )

    Set-DailyRedKind -Kind $Kind
    if ($QueueLabel -and $QueueLabel -notmatch '^[^,:\s]+:[^,\s]+$') { throw '-QueueLabel must be one prefix:name label' }
    # The task of a red main carries `main-red` (the factory loop reads it: while main is red only
    # this task's PR is merged) and wave:0 from the first moment; no PM label is awaited.
    if ($Kind -eq "main") {
        foreach ($l in @("main-red", "wave:0")) { if ($Labels -notcontains $l) { $Labels = @($Labels) + $l } }
    }
    if ((-not $LogPath -and -not $LogDir) -or -not $RunUrl) { throw "-LogPath (or -LogDir) and -RunUrl are required" }
    if ($LogPath -and $LogDir) { throw "pass -LogPath or -LogDir, not both" }
    Set-GhOutputEncoding
    $ghExe = Resolve-GhExe -GhPath $GhPath
    $resolvedStartDir = if ($StartDir) { $StartDir } else { $root }
    $repoSlug = Resolve-Repo -Repo $Repo -StartDir $resolvedStartDir
    $now = if ($NowUtc) { $NowUtc } else { [datetime]::UtcNow }
    $date = $now.ToString('dd.MM')

    # A red run on a head main has already moved past files nothing (neither a new
    # issue nor a repeat comment) - the verify-main run on the fresh head decides.
    if ($HeadSha -and $Kind -eq "main") {
        $mr = Invoke-Gh -GhExe $ghExe -GhArgs @("api", "repos/$repoSlug/commits/main", "--jq", ".sha")
        if ($mr.ExitCode -ne 0) { throw "gh api commits/main failed: $($mr.Output) $($mr.StdErr)" }
        $mainSha = ($mr.Output | Out-String).Trim()
        if ($mainSha -and $mainSha -ne $HeadSha) {
            Write-Host "stale run head: run head $HeadSha, main is at $mainSha - nothing filed, the run on the fresh head decides"
            return
        }
    }

    if ($Kind -eq "main" -and $QueueLabel) {
        # 3.1 rename: generated game workflows still pass the legacy name; a renamed
        # repository has only its counterpart.
        $QueueLabel = Resolve-AnwisaWriteLabel -GhExe $ghExe -Repo $repoSlug -Name $QueueLabel
        if ($Labels -notcontains $QueueLabel) { $Labels = @($Labels) + $QueueLabel }
    }

    if ($LogDir) {
        $lane = Read-DailyRedLaneLogs -LogDir $LogDir
        $lines = @($lane.Lines)
        if ($lane.TimedOut) { $TimedOut = [switch]::new($true) }
        Write-Host "daily-red-to-issue: read $($lane.Count) lane log(s) under $LogDir"
    }
    else {
        $lines = if (Test-Path -LiteralPath $LogPath) { @(Get-Content -LiteralPath $LogPath -Encoding UTF8) } else { @() }
    }
    $items = @(Get-DailyRedFailedItems -Lines $lines | Select-Object -Unique)
    $causeBlock = $null
    if ($items.Count -eq 0) {
        $items = @($script:UnknownItem)
        $cause = @(Get-DailyRedFoundCause -Lines $lines)
        if ($TimedOut) {
            $last = @($lines | Where-Object { $_ -and $_.Trim() } | Select-Object -Last 1)
            $cause = @($script:Str.causeTimedOut) + @($last | ForEach-Object { ($script:Str.causeLastLine -f ($_.Trim() -replace '^\S*\d{4}-\d\d-\d\dT[\d:.]+Z\s*', '')) }) + $cause
        }
        $causeBlock = if ($cause.Count -gt 0) {
            $script:Str.bodyCauseHeading + "`n" + (($cause | ForEach-Object { "- ``$_``" }) -join "`n")
        } else {
            $script:Str.bodyCauseHeading + "`n" + $script:Str.bodyCauseNone
        }
    }

    $r = Invoke-Gh -GhExe $ghExe -GhArgs @("issue", "list", "--repo", $repoSlug, "--state", "open", "--limit", "1000", "--search", "$($script:TitlePrefix) in:title", "--json", "number,title")
    if ($r.ExitCode -ne 0) { throw "gh issue list failed: $($r.Output) $($r.StdErr)" }
    $parsed = ($r.Output | Out-String) | ConvertFrom-Json
    $all = @(if ($parsed) { $parsed } else { @() })
    $open = @($all | Where-Object { ([string]$_.title).StartsWith($script:TitlePrefix) })

    $listBlock = ($items | ForEach-Object { "- ``$_``" }) -join "`n"
    foreach ($item in $items) {
        $existing = $open | Where-Object { ([string]$_.title).EndsWith(": $item") } | Select-Object -First 1
        if ($existing) {
            $cr = Invoke-Gh -GhExe $ghExe -GhArgs @("issue", "comment", "$($existing.number)", "--repo", $repoSlug, "--body", ($script:Str.repeatComment -f $date, $item, $RunUrl))
            if ($cr.ExitCode -ne 0) { throw "gh issue comment #$($existing.number) failed: $($cr.Output) $($cr.StdErr)" }
            Write-Host ($script:Str.repeatHost -f $existing.number, $item)
            # An older issue of the same item must carry the mark too, or the line stops with no task to launch.
            if ($Kind -eq "main") {
                Update-RedMainIssueLabels -GhExe $ghExe -Repo $repoSlug -Number $existing.number -QueueLabel $QueueLabel
            }
            continue
        }
        $title = "$($script:TitlePrefix) ${date}: $item"
        $body = @(
            $script:Str.bodyHead
            ""
            ($script:Str.bodyRun -f $RunUrl)
            ""
            $script:Str.bodyList
            $listBlock
            $(if ($causeBlock) { ""; $causeBlock })
            ""
            $script:Str.bodyRule
            $script:Str.bodyNote
            ""
            $script:Str.bodyClassHeading
            $script:Str.bodyClass
            $(if ($script:Str.bodyLinkItem) { ""; $script:Str.bodyLinkItem })
        ) -join "`n"
        $cr = New-IntakeIssue -PipelineOwn -GhExe $ghExe -Repo $repoSlug -Title $title -Body $body -Labels (@($Labels) + 'found-by:audit') `
            -Fingerprint "test:$item" -UrgentReason 'main-red' -RepeatComment ($script:Str.repeatComment -f $date, $item, $RunUrl)
        if ($cr.ExitCode -ne 0) { throw "gh issue create failed for '$item': $($cr.Output) $($cr.StdErr)" }
        if ($Kind -eq 'main' -and $QueueLabel -and $cr.Action -eq 'commented') {
            Update-RedMainIssueLabels -GhExe $ghExe -Repo $repoSlug -Number $cr.Number -QueueLabel $QueueLabel
        }
        Write-Host ($script:Str.created -f $cr.Output)
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    Invoke-DailyRedToIssueMain -LogPath $LogPath -LogDir $LogDir -RunUrl $RunUrl -Repo $Repo -GhPath $GhPath -StartDir $StartDir -Labels $Labels -QueueLabel $QueueLabel -NowUtc $NowUtc -Kind $Kind -HeadSha $HeadSha -TimedOut:$TimedOut
}
