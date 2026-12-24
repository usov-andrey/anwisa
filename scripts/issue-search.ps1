#Requires -Version 7
# Finds issues by words - the PM's only way to look further back than the packet's 3-day closed list.
#
#   pwsh scripts/issue-search.ps1 -Repo owner/repo -Query "words" [-State open|closed|all]
#
# One `gh search issues` call; prints at most 10 lines `#N state title`, nothing else. Exit 1 on a gh failure.

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Repo,
    [Parameter(Mandatory = $true)][string]$Query,
    [ValidateSet('open', 'closed', 'all')][string]$State = 'all',
    [string]$GhPath
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib\gh-encoding.ps1')
. (Join-Path $PSScriptRoot 'lib\gh.ps1')

function Invoke-IssueSearchMain {
    Set-GhOutputEncoding
    $gh = Resolve-GhExe -GhPath $GhPath
    $ghArgs = @('search', 'issues', '--repo', $Repo, '--limit', '10', '--json', 'number,state,title')
    if ($State -ne 'all') { $ghArgs += @('--state', $State) }
    $ghArgs += @('--', $Query)
    $r = Invoke-Gh -GhExe $gh -GhArgs $ghArgs
    if ($r.ExitCode -ne 0) { throw "gh search issues failed: $($r.Output) $($r.StdErr)" }
    $text = ([string]($r.Output | Out-String)).Trim()
    if (-not $text) { return 0 }
    foreach ($row in @($text | ConvertFrom-Json | ForEach-Object { $_ } | Select-Object -First 10)) {
        [Console]::Out.WriteLine("#$($row.number) $(([string]$row.state).ToLowerInvariant()) $($row.title)")
    }
    return 0
}

if ($MyInvocation.InvocationName -ne '.') {
    try { exit (Invoke-IssueSearchMain) }
    catch { Write-Host "issue-search: $($_.Exception.Message)" -ForegroundColor Red; exit 1 }
}
