#Requires -Version 7
# Files one task per non-code finding of a verify run. Date checks (GOALS.md
# freshness), the run-time budget and a test that failed once and passed on a re-run of the
# same sha do not depend on the code at that sha, so they never make `main` red;
# they become a task instead, through scripts/lib/issue-intake.ps1 (born without `status:*`,
# fingerprint `noncode:<check>`: a repeat is a comment, never a twin).
#
# Reads `NONCODE-FINDING: <check> | <detail>` lines (printed by scripts/verify.ps1) from -LogPath;
# -Flaky <test file> ... adds one `flaky:<item>` finding per item (green on the re-run); a
# comma-joined value is split, as `pwsh -File` binds `-Flaky a,b` as one string.
#
#   pwsh scripts/non-code-findings-to-issue.ps1 -LogPath verify-main.log -RunUrl <url> [-Flaky a,b] [-Repo o/r]

[CmdletBinding()]
param(
    [string]$LogPath,
    [string]$RunUrl,
    [string]$Repo,
    [string]$GhPath,
    [string]$StartDir,
    [string[]]$Flaky = @(),
    # Log of the first (red) run whose failed items passed on the re-run: each becomes a flaky finding.
    [string]$FlakyLogPath,
    [string[]]$Labels = @("type:defect", "area:ci")
)

$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot

. "$PSScriptRoot\lib\gh-encoding.ps1"
. "$PSScriptRoot\lib\gh.ps1"
. "$PSScriptRoot\lib\issue-intake.ps1"
. "$PSScriptRoot\lib\verify-log-failures.ps1"

function Get-NonCodeFindings {
    param([string[]]$Lines, [string[]]$Flaky = @())
    $found = [ordered]@{}
    foreach ($line in $Lines) {
        if ($line -match '^NONCODE-FINDING:\s*([^|]+?)\s*\|\s*(.*)$') {
            if (-not $found.Contains($Matches[1])) { $found[$Matches[1]] = $Matches[2] }
        }
    }
    foreach ($item in $Flaky) {
        if ($item) { $found["flaky:$item"] = "failed, then passed on a re-run of the same sha" }
    }
    return $found
}

function Invoke-NonCodeFindingsToIssue {
    param([string]$LogPath, [string]$RunUrl, [string]$Repo, [string]$GhPath, [string]$StartDir, [string[]]$Flaky, [string]$FlakyLogPath, [string[]]$Labels = @("type:defect", "area:ci"))
    if (-not $RunUrl) { throw "-RunUrl is required" }
    $Flaky = @(@($Flaky) | ForEach-Object { ([string]$_ -split ',').Trim() } | Where-Object { $_ })
    if ($FlakyLogPath -and (Test-Path -LiteralPath $FlakyLogPath)) {
        $Flaky = @(@($Flaky) + @(Get-VerifyLogRedItems -Lines @(Get-Content -LiteralPath $FlakyLogPath -Encoding UTF8)) | Where-Object { $_ })
        if ($Flaky.Count -eq 0) { $Flaky = @("unidentified failure") }
    }
    Set-GhOutputEncoding
    $ghExe = Resolve-GhExe -GhPath $GhPath
    $repoSlug = Resolve-Repo -Repo $Repo -StartDir $(if ($StartDir) { $StartDir } else { $root })
    $lines = if ($LogPath -and (Test-Path -LiteralPath $LogPath)) { @(Get-Content -LiteralPath $LogPath -Encoding UTF8) } else { @() }
    $found = Get-NonCodeFindings -Lines $lines -Flaky $Flaky
    if ($found.Count -eq 0) { Write-Host "no non-code findings"; return }
    foreach ($check in $found.Keys) {
        $detail = $found[$check]
        $title = "Non-code check red (does not redden main): $check"
        $body = @(
            "A verify run reported a check that does not depend on the code at its sha: the verdict of ``main`` was not changed."
            ""
            "- Check: ``$check``"
            "- Detail: $detail"
            "- Run: $RunUrl"
        ) -join "`n"
        $repeat = "Repeat: $detail ($RunUrl)"
        $r = New-IntakeIssue -PipelineOwn -GhExe $ghExe -Repo $repoSlug -Title $title -Body $body -Labels (@($Labels) + 'found-by:audit') `
            -Fingerprint "noncode:$check" -RepeatComment $repeat
        if ($r.ExitCode -ne 0) { throw "gh issue create failed for '$check': $($r.Output) $($r.StdErr)" }
        Write-Host "non-code finding '$check': $($r.Action) $($r.Output)"
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    Invoke-NonCodeFindingsToIssue -LogPath $LogPath -RunUrl $RunUrl -Repo $Repo -GhPath $GhPath -StartDir $StartDir -Flaky $Flaky -FlakyLogPath $FlakyLogPath -Labels $Labels
}
