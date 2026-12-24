#Requires -Version 7
# Gate: no GitHub-hosted runner in a repository's workflows (owner rule).
# A consumer enables it through gateSets.treeGates (ADR-007); scripts/onboard.ps1 adds it by default.
# Red on: runs-on naming ubuntu-*/macos-*/windows-* (inline, matrix, block list, mapping), a runs-on
# that proves no self-hosted runner (no `self-hosted` literal, no label declared in the repo's own
# .anwisa/factory.json ciHosts.runners or privateRunners), and an external reusable workflow (jobs.<id>.uses).
# The public-CI switch is judged by its fallback branch, the runner every repository
# other than the public usov-andrey/anwisa gets. The logic is scripts/lib/hosted-runners.ps1, also
# used by factory-config-check.ps1.
#
# Usage: pwsh -File scripts/hosted-runner-check.ps1 [-RepoRoot <tree to judge>]
# This existing tree gate also enforces bounded Git history and the PR language baseline.
# Exit codes: 0 clean, 1 a violation (printed).
[CmdletBinding()]
param(
    [string]$RepoRoot
)

$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/lib/hosted-runners.ps1"

$scriptRepoRoot = (Resolve-Path -LiteralPath (Split-Path -Parent $PSScriptRoot)).Path.TrimEnd('\', '/')
if (-not $RepoRoot) { $RepoRoot = $scriptRepoRoot }
$RepoRoot = (Resolve-Path -LiteralPath $RepoRoot).Path.TrimEnd('\', '/')

$wfDir = Join-Path $RepoRoot '.github/workflows'
$count = if (Test-Path -LiteralPath $wfDir) { @(Get-ChildItem -LiteralPath $wfDir -File | Where-Object { $_.Extension -in '.yml', '.yaml' }).Count } else { 0 }
$findings = @(Get-RepoHostedRunnerFindings $RepoRoot)
if ($findings.Count -gt 0) {
    foreach ($f in $findings) { Write-Host "error: $f" -ForegroundColor Red }
    Write-Host "FAIL: hosted-runner-check: $($findings.Count) violation(s) - GitHub-hosted runners are forbidden; use the repository's self-hosted runners"
    exit 1
}
Write-Host "ok: hosted-runner-check: $count workflow file(s), every runs-on is self-hosted"
& python3 -IB (Join-Path $PSScriptRoot 'ci-history-check.py') $RepoRoot
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

# Only the pinned gate judging a consumer PR workspace uses the consumer baseline.
if ($RepoRoot -cne $scriptRepoRoot -and $env:GITHUB_EVENT_NAME -eq 'pull_request' -and $env:GITHUB_WORKSPACE -and
    (Resolve-Path -LiteralPath $env:GITHUB_WORKSPACE).Path.TrimEnd('\', '/') -ceq $RepoRoot) {
    $eventData = Get-Content -LiteralPath $env:GITHUB_EVENT_PATH -Raw | ConvertFrom-Json
    $base = $eventData.pull_request.base.sha
    if ($base -cnotmatch '^[0-9a-f]{40}$') {
        Write-Error 'comment-language: expected a PR base commit SHA in the GitHub event'
        exit 1
    }
    & python3 -IB (Join-Path $PSScriptRoot 'consumer-language.py') check $RepoRoot --base $base
    exit $LASTEXITCODE
}
exit 0
