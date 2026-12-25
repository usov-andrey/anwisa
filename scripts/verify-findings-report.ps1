#Requires -Version 7
# Prints the findings of a verify run to the run log and the job summary.
#
# The supplier repository accepts no automatically filed issues or automated report comments on
# issues (ADR-014), so its own workflows report here what
# scripts/non-code-findings-to-issue.ps1 and scripts/daily-red-to-issue.ps1 file as tasks in a
# consumer's repository:
#   - non-code: the `NONCODE-FINDING: <check> | <detail>` lines of the log (a date check, the
#     run-time budget); they never turn main red;
#   - flaky: the failed items of -FlakyLogPath, a first run whose failed test files passed on the
#     re-run of the same sha;
#   - failed (with -Red): the failed items of a red run, or `unidentified failure` when the log
#     names none (-TimedOut, or a lane log of -LogDir with no verify.exit: the step limit killed
#     verify).
#
# No GitHub call: it reads local logs, prints one line per finding (non-code and flaky findings
# also as a `::warning::` annotation, since their run stays green) and appends a Markdown table
# to -SummaryPath (default $GITHUB_STEP_SUMMARY; nothing is written when it is unset or there is
# no finding). A missing log is no finding, not an error. Exit 0; 2 for a usage error.
#
#   pwsh scripts/verify-findings-report.ps1 -Title verify-main -LogPath verify-main.log [-FlakyLogPath verify-main.log] [-Red [-TimedOut]] [-RunUrl <url>]
#   pwsh scripts/verify-findings-report.ps1 -Title verify-daily -LogDir <lane logs> -Red [-RunUrl <url>]

[CmdletBinding()]
param(
    [string]$Title = 'verify',
    [string]$LogPath,
    [string]$LogDir,
    [string]$FlakyLogPath,
    [switch]$Red,
    [switch]$TimedOut,
    [string]$RunUrl,
    [string]$SummaryPath = $env:GITHUB_STEP_SUMMARY
)

$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\lib\verify-log-failures.ps1"

$script:FindingsUnknownItem = 'unidentified failure'

function Read-VerifyFindingsLog {
    param([string]$Path)
    if ($Path -and (Test-Path -LiteralPath $Path -PathType Leaf)) { return @(Get-Content -LiteralPath $Path -Encoding UTF8) }
    return @()
}

# Pure: the findings of one run, as rows {Kind, Item, Detail} in log order.
function Get-VerifyFindings {
    param([string[]]$Lines = @(), [AllowNull()][string[]]$FlakyLines, [switch]$Red, [switch]$TimedOut)
    $rows = [System.Collections.Generic.List[object]]::new()
    $nonCode = Get-NonCodeFindings -Lines $Lines
    foreach ($check in $nonCode.Keys) {
        $rows.Add([pscustomobject]@{ Kind = 'non-code'; Item = [string]$check; Detail = [string]$nonCode[$check] })
    }
    if ($null -ne $FlakyLines) {
        $flaky = @(Get-VerifyLogRedItems -Lines $FlakyLines | Select-Object -Unique)
        if ($flaky.Count -eq 0) { $flaky = @($script:FindingsUnknownItem) }
        foreach ($item in $flaky) {
            $rows.Add([pscustomobject]@{ Kind = 'flaky'; Item = [string]$item; Detail = 'failed, then passed on a re-run of the same sha' })
        }
    }
    if ($Red) {
        $failed = @(Get-VerifyLogRedItems -Lines $Lines | Select-Object -Unique)
        if ($failed.Count -eq 0) {
            $why = if ($TimedOut) { 'verify did not finish within its step limit; the log names no failed item' } else { 'the log names no failed item; read the run log' }
            $rows.Add([pscustomobject]@{ Kind = 'failed'; Item = $script:FindingsUnknownItem; Detail = $why })
        }
        foreach ($item in $failed) {
            $rows.Add([pscustomobject]@{ Kind = 'failed'; Item = [string]$item; Detail = 'red in this run' })
        }
    }
    return $rows.ToArray()
}

# Pure: the run-log lines of the findings.
function Format-VerifyFindingsLog {
    param([string]$Title, [object[]]$Findings = @())
    if (@($Findings).Count -eq 0) { return @("${Title} findings: none") }
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add("${Title} findings ($(@($Findings).Count)), also in the job summary; this repository files no issue for them:")
    foreach ($f in $Findings) {
        $lines.Add("  $($f.Kind): $($f.Item) | $($f.Detail)")
        if ($f.Kind -ne 'failed') {
            $text = ("${Title} $($f.Kind) finding: $($f.Item) - $($f.Detail)") -replace '%', '%25' -replace "`r", '%0D' -replace "`n", '%0A'
            $lines.Add("::warning::$text")
        }
    }
    return $lines.ToArray()
}

# Pure: the job-summary Markdown of the findings, '' when there is none.
function Format-VerifyFindingsSummary {
    param([string]$Title, [object[]]$Findings = @(), [string]$RunUrl)
    if (@($Findings).Count -eq 0) { return '' }
    $cell = { param([string]$Text) ($Text -replace '\|', '\|' -replace "`r?`n", ' ') }
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add("### $Title findings")
    $lines.Add('')
    $lines.Add('This repository accepts no automatically filed issues: the findings of this run are listed here and in the run log.')
    $lines.Add('')
    $lines.Add('| Kind | Item | Detail |')
    $lines.Add('|---|---|---|')
    foreach ($f in $Findings) {
        $lines.Add("| $($f.Kind) | ``$(& $cell $f.Item)`` | $(& $cell $f.Detail) |")
    }
    if ($RunUrl) { $lines.Add(''); $lines.Add("Run: $RunUrl") }
    return (($lines -join "`n") + "`n")
}

function Invoke-VerifyFindingsReportMain {
    [CmdletBinding()]
    param([string]$Title = 'verify', [string]$LogPath, [string]$LogDir, [string]$FlakyLogPath,
        [switch]$Red, [switch]$TimedOut, [string]$RunUrl, [string]$SummaryPath)
    if ($LogPath -and $LogDir) { Write-Host 'verify-findings-report: pass -LogPath or -LogDir, not both'; return 2 }
    if ($LogDir) {
        $lane = Read-VerifyLaneLogs -LogDir $LogDir
        $lines = @($lane.Lines)
        if ($lane.TimedOut) { $TimedOut = [switch]::new($true) }
    }
    else { $lines = @(Read-VerifyFindingsLog -Path $LogPath) }
    # A flaky log that is not there names no flaky test (the re-run had nothing to repeat).
    $flakyLines = $null
    if ($FlakyLogPath -and (Test-Path -LiteralPath $FlakyLogPath -PathType Leaf)) { $flakyLines = @(Read-VerifyFindingsLog -Path $FlakyLogPath) }
    $findings = @(Get-VerifyFindings -Lines $lines -FlakyLines $flakyLines -Red:$Red -TimedOut:$TimedOut)
    foreach ($line in @(Format-VerifyFindingsLog -Title $Title -Findings $findings)) { Write-Host $line }
    $summary = Format-VerifyFindingsSummary -Title $Title -Findings $findings -RunUrl $RunUrl
    if ($summary -and $SummaryPath) {
        [System.IO.File]::AppendAllText($SummaryPath, $summary, (New-Object System.Text.UTF8Encoding $false))
    }
    return 0
}

if ($MyInvocation.InvocationName -ne '.') {
    exit (Invoke-VerifyFindingsReportMain -Title $Title -LogPath $LogPath -LogDir $LogDir -FlakyLogPath $FlakyLogPath `
            -Red:$Red -TimedOut:$TimedOut -RunUrl $RunUrl -SummaryPath $SummaryPath)
}
