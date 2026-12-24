# Names a verify step killed by its own `timeout-minutes`.
#
# GitHub ends a job killed by the job limit as `cancelled`, the same as a manual cancel. The
# workflow therefore gives the long step a limit below the job's: a step killed by it FAILS (red,
# not cancelled), and the step runs verify with the exit code written to -ExitFile. This script
# runs after a red step: no exit file = verify.ps1 never ended = the step limit killed it.
#
# Output (one line, also an Actions annotation and step summary when those exist):
#   timeout: <name> names the step limit (<limit> min) as the cause, after <N> min
#   not-timeout: <name> ended with exit code <rc> after <N> min - an ordinary failure
# Exit: always 0 (the red step already failed the job; this only explains it).

[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Name,
    [Parameter(Mandatory)][string]$ExitFile,
    [Parameter(Mandatory)][long]$StartEpoch,
    [Parameter(Mandatory)][int]$LimitMinutes,
    [long]$NowEpoch = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
)

$ErrorActionPreference = 'Stop'
$minutes = [math]::Round(($NowEpoch - $StartEpoch) / 60, 1)

if (Test-Path -LiteralPath $ExitFile) {
    $rc = (Get-Content -LiteralPath $ExitFile -Raw).Trim()
    $line = "not-timeout: $Name ended with exit code $rc after $minutes min - an ordinary failure"
    Write-Host $line
    return
}

$line = "timeout: $Name hit timeout-minutes ($LimitMinutes min) after $minutes min - not a manual cancel"
Write-Host "::error::$line"
Write-Host $line
if ($env:GITHUB_STEP_SUMMARY) { Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Value $line }
