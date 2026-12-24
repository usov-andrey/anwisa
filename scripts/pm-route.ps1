# Produces the dependency portion of a PM route from GitHub Issues' native relations only.
# It deliberately has no input for a prose "plan": a sequence which has not
# been recorded in `blockedBy` is not a route and cannot be published through this command.

[CmdletBinding()]
param(
    [string]$Repo,
    [string]$GhPath,
    [int]$IssueListLimit = 200,
    [switch]$Pretty
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
. "$PSScriptRoot\lib\gh-encoding.ps1"
. "$PSScriptRoot\lib\gh.ps1"
Set-GhOutputEncoding

function Get-PmNativeRoute {
    [CmdletBinding()]
    param([object[]]$Issues)

    return @(
        foreach ($issue in @($Issues | Sort-Object number)) {
            $openBlockers = @(if ($issue.blockedBy -and $issue.blockedBy.nodes) {
                $issue.blockedBy.nodes | Where-Object { $_.state -eq 'OPEN' } | ForEach-Object { [int]$_.number } | Sort-Object
            })
            [ordered]@{
                number     = [int]$issue.number
                title      = [string]$issue.title
                route      = if ($openBlockers.Count -gt 0) { 'blocked' } else { 'can-parallel' }
                blocked_by = @($openBlockers)
            }
        }
    )
}

function Invoke-PmRouteMain {
    [CmdletBinding()]
    param([string]$Repo, [string]$GhPath, [int]$IssueListLimit = 200, [string]$StartDir)

    $resolvedStartDir = if ($StartDir) { $StartDir } else { $root }
    $ghExe = Resolve-GhExe -GhPath $GhPath
    $repoSlug = Resolve-RepoSlug -Repo $Repo -StartDir $resolvedStartDir
    $listResult = Invoke-Gh -GhExe $ghExe -GhArgs @('issue', 'list', '--repo', $repoSlug, '--state', 'open', '--limit', "$IssueListLimit", '--label', 'status:next', '--json', 'number,title,blockedBy')
    if ($listResult.ExitCode -ne 0) {
        throw "gh issue list --label status:next failed: $($listResult.Output) $($listResult.StdErr)"
    }
    $issues = if ($listResult.Output.Trim()) { ($listResult.Output | Out-String) | ConvertFrom-Json } else { @() }
    if (@($issues).Count -ge $IssueListLimit) {
        throw "gh issue list returned $(@($issues).Count) 'status:next' issue(s), which is >= -IssueListLimit of $IssueListLimit; refusing to publish a possibly-incomplete PM route"
    }
    return @(Get-PmNativeRoute -Issues @($issues))
}

if ($MyInvocation.InvocationName -ne '.') {
    $result = @(Invoke-PmRouteMain -Repo $Repo -GhPath $GhPath -IssueListLimit $IssueListLimit)
    if ($Pretty) { Write-Output (ConvertTo-Json -InputObject $result -Depth 5) }
    else { Write-Output (ConvertTo-Json -InputObject $result -Depth 5 -Compress) }
}
