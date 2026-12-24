#Requires -Version 7
# Whether a pull request merges cleanly into its base, for the review stage.
# GitHub computes `mergeable` lazily: right after a push or a main merge it answers UNKNOWN,
# so one snapshot is not an answer. UNKNOWN is asked again after 60 s, at most three times.
#
# Usage: pwsh -NoProfile -File scripts/pr-mergeable.ps1 -Pr <n> [-Repo owner/name]
# Exit codes: 0 MERGEABLE, 1 CONFLICTING, 2 unknown (still UNKNOWN, or gh failed).
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][int]$Pr,
    [string]$Repo,
    [int]$RetrySeconds = 60,
    [int]$Retries = 3,
    # Test seam, same pattern as scripts/gh-comment.ps1.
    [string]$GhPath
)

$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/lib/gh.ps1"

function Get-PrMergeable {
    param([string]$GhExe, [int]$Pr, [string]$Repo, [int]$RetrySeconds, [int]$Retries)

    $ghArgs = @('pr', 'view', "$Pr", '--json', 'mergeable,mergeStateStatus')
    if ($Repo) { $ghArgs += @('--repo', $Repo) }
    $state = 'UNKNOWN'
    for ($attempt = 0; $attempt -le $Retries; $attempt++) {
        if ($attempt -gt 0) { Start-Sleep -Seconds $RetrySeconds }
        $result = Invoke-Gh -GhExe $GhExe -GhArgs $ghArgs
        if ($result.ExitCode -ne 0) {
            Write-Host "pr-mergeable: gh pr view $Pr failed: $($result.StdErr)"
            return 2
        }
        $view = ($result.Output -join "`n") | ConvertFrom-Json
        $state = "$($view.mergeable)"
        Write-Host "pr-mergeable: #$Pr mergeable=$state mergeStateStatus=$($view.mergeStateStatus)"
        if ($state -eq 'MERGEABLE') { return 0 }
        if ($state -eq 'CONFLICTING') { return 1 }
    }
    return 2
}

# Runs only when executed, never when dot-sourced by its tests.
if ($MyInvocation.InvocationName -ne '.') {
    exit (Get-PrMergeable -GhExe (Resolve-GhExe -GhPath $GhPath) -Pr $Pr -Repo $Repo `
            -RetrySeconds $RetrySeconds -Retries $Retries)
}
