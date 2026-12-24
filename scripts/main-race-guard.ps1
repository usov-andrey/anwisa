#Requires -Version 7
# Post-merge verify of main without strict merge protection.
#
# Without strict, two green branches can give a red main once both are merged. The
# verify-main.yml workflow reacts to every push to main (no throttle, no sleep -
# the old -Action Throttle is gone); this script holds the mechanical helper (settings live in
# scripts/verify-main-config.json):
#
#   -Action RaceCount  Number of red post-merge runs (any trigger, conclusion failure) inside
#                      raceWindowDays. A red run after a push is by definition a merge race:
#                      each branch was green before it merged. Informational only;
#                      the count does not trigger any protection change.
#
# Fails loudly (throws) when `gh` fails; unlike an advisory sentry this runs as a workflow step.

[CmdletBinding()]
param(
    [ValidateSet("RaceCount")][string]$Action,
    [string]$Repo,
    [string]$GhPath,
    [string]$StartDir,
    [string]$WorkflowFile = "verify-main.yml",
    [string]$ConfigPath,
    [Nullable[datetime]]$NowUtc
)

$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot

. "$PSScriptRoot\lib\gh-encoding.ps1"
. "$PSScriptRoot\lib\gh.ps1"

function Get-MainRaceConfig {
    param([string]$Path)
    if (-not $Path) { $Path = Join-Path $PSScriptRoot "verify-main-config.json" }
    return (Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json)
}

function Get-WorkflowRuns {
    param([string]$GhExe, [string]$Repo, [string]$WorkflowFile, [string]$Extra)
    $r = Invoke-Gh -GhExe $GhExe -GhArgs @("api", "repos/$Repo/actions/workflows/$WorkflowFile/runs?per_page=100$Extra")
    if ($r.ExitCode -ne 0) { throw "gh api workflow runs failed: $($r.Output) $($r.StdErr)" }
    $parsed = ($r.Output | Out-String) | ConvertFrom-Json
    return @(if ($parsed -and $parsed.workflow_runs) { $parsed.workflow_runs } else { @() })
}

function Get-RaceRedCount {
    param([string]$GhExe, [string]$Repo, [string]$WorkflowFile, [int]$WindowDays, [datetime]$Now)
    $runs = @(Get-WorkflowRuns -GhExe $GhExe -Repo $Repo -WorkflowFile $WorkflowFile -Extra "&status=completed")
    $since = $Now.AddDays(-$WindowDays)
    return @($runs | Where-Object { $_.conclusion -eq "failure" -and ([datetime]$_.created_at).ToUniversalTime() -ge $since }).Count
}

function Invoke-MainRaceGuardMain {
    [CmdletBinding()]
    param([string]$Action, [string]$Repo, [string]$GhPath, [string]$StartDir,
        [string]$WorkflowFile, [string]$ConfigPath, [Nullable[datetime]]$NowUtc)

    Set-GhOutputEncoding
    $ghExe = Resolve-GhExe -GhPath $GhPath
    $repoSlug = Resolve-Repo -Repo $Repo -StartDir $(if ($StartDir) { $StartDir } else { $root })
    $now = if ($NowUtc) { $NowUtc.ToUniversalTime() } else { [datetime]::UtcNow }
    $cfg = Get-MainRaceConfig -Path $ConfigPath

    $count = Get-RaceRedCount -GhExe $ghExe -Repo $repoSlug -WorkflowFile $WorkflowFile -WindowDays ([int]$cfg.raceWindowDays) -Now $now
    Write-Host "race-red-main: $count red post-merge run(s) in the last $($cfg.raceWindowDays) days in $repoSlug (information only)"
    return $count
}

if ($MyInvocation.InvocationName -ne '.') {
    if (-not $Action) { throw "-Action RaceCount is required" }
    Invoke-MainRaceGuardMain -Action $Action -Repo $Repo -GhPath $GhPath -StartDir $StartDir -WorkflowFile $WorkflowFile -ConfigPath $ConfigPath -NowUtc $NowUtc | Out-Null
}
