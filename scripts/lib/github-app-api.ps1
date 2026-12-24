# GitHub App HTTP calls: exchange a JWT for an installation token, then
# publish a check run with it. Both functions take an -Invoke scriptblock injection point
# (default: a thin real Invoke-RestMethod wrapper) so scripts/tests/publish-app-check-run.tests.ps1
# can assert the exact request shape (URL, method, headers, body) against a fake key, with no
# network call and no real GitHub App - same injection shape already used elsewhere in this repo
# for a hard-to-reproduce real dependency (e.g. scripts/tests/_harness.ps1's New-DirectoryWithRetry
# -Action).
. (Join-Path $PSScriptRoot "github-app-jwt.ps1")

$ErrorActionPreference = "Stop"

# Default real caller: a record of {Method, Uri, Headers, Body} in, a parsed JSON response out.
# Kept tiny on purpose - the injection point is this whole scriptblock, not individual
# Invoke-RestMethod parameters, so a test's fake has the same shape as production instead of a
# parallel, driftable parameter list.
$script:DefaultInvoke = {
    param($Method, $Uri, $Headers, $Body)
    $json = if ($null -ne $Body) { $Body | ConvertTo-Json -Depth 10 } else { $null }
    return Invoke-RestMethod -Method $Method -Uri $Uri -Headers $Headers -Body $json -ContentType "application/json"
}

# Get-GitHubAppInstallationToken: POST /app/installations/{id}/access_tokens, authenticated
# with the App-level JWT (Bearer). Returns the installation token string. GitHub scopes this
# token to exactly the repositories the installation covers (ADR-011 D4's "strong isolation"
# property) and expires it after one hour - callers request a fresh one per invocation rather
# than caching it, since scripts/publish-app-check-run.ps1 is a short-lived one-shot process, not
# a long-running service that would need cache/refresh logic.
function Get-GitHubAppInstallationToken {
    param(
        [Parameter(Mandatory = $true)][string]$AppId,
        [Parameter(Mandatory = $true)][string]$InstallationId,
        [Parameter(Mandatory = $true)][System.Security.Cryptography.RSA]$PrivateKey,
        [Parameter(Mandatory = $false)][DateTimeOffset]$NowUtc = [DateTimeOffset]::UtcNow,
        [Parameter(Mandatory = $false)][scriptblock]$Invoke = $script:DefaultInvoke
    )
    $jwt = New-GitHubAppJwt -AppId $AppId -PrivateKey $PrivateKey -NowUtc $NowUtc
    $headers = @{
        Authorization        = "Bearer $jwt"
        Accept               = "application/vnd.github+json"
        "X-GitHub-Api-Version" = "2022-11-28"
    }
    $uri = "https://api.github.com/app/installations/$InstallationId/access_tokens"
    $response = & $Invoke "POST" $uri $headers $null
    if (-not $response.token) {
        throw "Get-GitHubAppInstallationToken: response had no 'token' field (installation id '$InstallationId')."
    }
    return $response.token
}

# New-GitHubCheckRun: POST /repos/{owner}/{repo}/check-runs using the installation token
# (Bearer). $Name/$HeadSha/$Status/$Conclusion map directly onto the Checks API's own fields -
# see https://docs.github.com/en/rest/checks/runs#create-a-check-run. $Conclusion is required
# only when $Status is "completed" (GitHub's own rule, not re-validated here - the API itself
# rejects a mismatched combination and the caller sees that rejection).
function New-GitHubCheckRun {
    param(
        [Parameter(Mandatory = $true)][string]$InstallationToken,
        [Parameter(Mandatory = $true)][string]$Owner,
        [Parameter(Mandatory = $true)][string]$Repo,
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][string]$HeadSha,
        [Parameter(Mandatory = $true)][ValidateSet("queued", "in_progress", "completed")][string]$Status,
        [Parameter(Mandatory = $false)][ValidateSet("success", "failure", "neutral", "cancelled", "timed_out", "action_required", "")][string]$Conclusion = "",
        [Parameter(Mandatory = $false)][string]$Summary = "",
        [Parameter(Mandatory = $false)][scriptblock]$Invoke = $script:DefaultInvoke
    )
    $headers = @{
        Authorization        = "Bearer $InstallationToken"
        Accept               = "application/vnd.github+json"
        "X-GitHub-Api-Version" = "2022-11-28"
    }
    $uri = "https://api.github.com/repos/$Owner/$Repo/check-runs"
    $body = [ordered]@{
        name     = $Name
        head_sha = $HeadSha
        status   = $Status
    }
    if ($Status -eq "completed") {
        if (-not $Conclusion) {
            throw "New-GitHubCheckRun: -Conclusion is required when -Status is 'completed'."
        }
        $body["conclusion"] = $Conclusion
    }
    if ($Summary) {
        $body["output"] = [ordered]@{ title = $Name; summary = $Summary }
    }
    return & $Invoke "POST" $uri $headers $body
}
