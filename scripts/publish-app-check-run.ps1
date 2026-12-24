# One-shot CLI: publish a check run on a client repository's PR from the GitHub App's own
# identity. The reverse channel ADR-011 D4 recommends: no workflow file lives
# in the client repository, this process runs on our own side (today: by hand).
#
# Secret handling (docs/SECRETS.md's rule, extended to this App the same way reviewer.env/
# routine.env already are): the App ID and installation id are not secret (visible in the App's
# own settings page and in every webhook payload), but the PRIVATE KEY is. This script takes
# only a PATH to the key file (-PrivateKeyPath), never the key content, and never prints or logs
# it. Where that file actually lives (VPS-side secrets store, path named, content never printed)
# is documented in docs/SECRETS.md's "GitHub App private key" section - read that before wiring
# a real caller.
#
# Exit codes, same convention as scripts/gh-reviewer.ps1: 0 - check run published; 1 - a
# REFUSAL (GitHub rejected the request - bad credentials, wrong installation, PR/SHA not found);
# 2 - usage/config error (missing file, missing parameter, unexpected exception before any
# network call).
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$AppId,
    [Parameter(Mandatory = $true)][string]$InstallationId,
    [Parameter(Mandatory = $true)][string]$PrivateKeyPath,
    [Parameter(Mandatory = $true)][string]$Owner,
    [Parameter(Mandatory = $true)][string]$Repo,
    [Parameter(Mandatory = $true)][string]$HeadSha,
    [Parameter(Mandatory = $false)][string]$Name = "anwisa/review-required",
    [Parameter(Mandatory = $true)][ValidateSet("queued", "in_progress", "completed")][string]$Status,
    [Parameter(Mandatory = $false)][ValidateSet("success", "failure", "neutral", "cancelled", "timed_out", "action_required", "")][string]$Conclusion = "",
    [Parameter(Mandatory = $false)][string]$Summary = ""
)

$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "lib\github-app-api.ps1")

$rsa = $null
try {
    $rsa = Import-GitHubAppPrivateKey -PrivateKeyPath $PrivateKeyPath
    try {
        $token = Get-GitHubAppInstallationToken -AppId $AppId -InstallationId $InstallationId -PrivateKey $rsa
    }
    catch {
        Write-Host "REFUSAL: could not obtain an installation token - $($_.Exception.Message)"
        exit 1
    }

    try {
        $checkRunArgs = @{
            InstallationToken = $token
            Owner             = $Owner
            Repo              = $Repo
            Name              = $Name
            HeadSha           = $HeadSha
            Status            = $Status
            Summary           = $Summary
        }
        if ($Conclusion) { $checkRunArgs["Conclusion"] = $Conclusion }
        $result = New-GitHubCheckRun @checkRunArgs
        Write-Host "Check run published: $($result.html_url)"
        exit 0
    }
    catch {
        Write-Host "REFUSAL: could not publish the check run - $($_.Exception.Message)"
        exit 1
    }
}
catch {
    Write-Host "publish-app-check-run.ps1 failed: $($_.Exception.Message)"
    exit 2
}
finally {
    if ($rsa) { $rsa.Dispose() }
}
