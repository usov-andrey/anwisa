# Resolve PRs for the completed evidence workflow, including an empty workflow_run.pull_requests
# payload, then check disclosure on each current PR head.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$EventPath,
    [Parameter(Mandatory)][string]$Repo,
    [string]$ConfigPath = (Join-Path (Get-Location).Path '.anwisa/factory.json')
)

$ErrorActionPreference = 'Stop'
$event = Get-Content -LiteralPath $EventPath -Raw | ConvertFrom-Json
$numbers = @($event.workflow_run.pull_requests | ForEach-Object { $_.number } | Where-Object { $_ } | Select-Object -Unique)
if ($numbers.Count -eq 0) {
    $sha = $event.workflow_run.head_sha
    if (-not $sha) { throw 'Completed evidence workflow has no head SHA' }
    $linked = & gh api "repos/$Repo/commits/$sha/pulls" --jq '.[].number'
    if ($LASTEXITCODE -ne 0) { throw "Cannot resolve PR for workflow head $sha" }
    $numbers = @($linked | Where-Object { $_ } | Select-Object -Unique)
}
if ($numbers.Count -eq 0) { throw 'Completed evidence workflow has no associated PR' }
foreach ($number in $numbers) {
    & "$PSScriptRoot/evidence-disclosure-check.ps1" -PRNumber ([int]$number) -Repo $Repo -ConfigPath $ConfigPath
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
}
