# GitHub App JWT construction (AC-3 - "a response handler ... publishes a check run
# under the App's identity (JWT -> installation token)"). Pure function, no network call, so
# scripts/tests/github-app-jwt.tests.ps1 can prove its shape against an ephemeral RSA key
# generated at test time - never a real App private key.
#
# GitHub's own contract (docs "Authenticating as a GitHub App"): a JWT signed RS256 with the
# App's private key, header {"alg":"RS256","typ":"JWT"}, claims {iat, exp, iss}. `iss` is the
# App ID (string form). `exp` must be at most 10 minutes (600s) after `iat`; GitHub rejects a
# longer window outright. `iat` is backdated by up to 60s in this implementation to absorb clock
# drift between this host and GitHub's - a documented recommendation, not a workaround for a
# bug: without it, a fast local clock can hand GitHub a JWT whose `iat` is technically still in
# GitHub's future skew window and gets rejected.
$ErrorActionPreference = "Stop"

function ConvertTo-Base64Url {
    param([Parameter(Mandatory = $true)][byte[]]$Bytes)
    $b64 = [Convert]::ToBase64String($Bytes)
    return $b64.TrimEnd('=').Replace('+', '-').Replace('/', '_')
}

# New-GitHubAppJwt: builds and signs the JWT. $PrivateKey is an already-loaded
# [System.Security.Cryptography.RSA] (never a raw PEM string passed around as an argument -
# callers load it once from a file path with Import-GitHubAppPrivateKey below and dispose it
# when done, keeping the key material out of process argument lists and logs, same rule
# docs/SECRETS.md states for every other credential in this repo).
#
# $NowUtc is injectable (defaults to [DateTimeOffset]::UtcNow) so the test file can assert exact
# iat/exp values instead of a tolerance window.
function New-GitHubAppJwt {
    param(
        [Parameter(Mandatory = $true)][string]$AppId,
        [Parameter(Mandatory = $true)][System.Security.Cryptography.RSA]$PrivateKey,
        [Parameter(Mandatory = $false)][DateTimeOffset]$NowUtc = [DateTimeOffset]::UtcNow,
        [Parameter(Mandatory = $false)][int]$ClockDriftBackdateSeconds = 60,
        [Parameter(Mandatory = $false)][int]$LifetimeSeconds = 540
    )
    if ($LifetimeSeconds -gt 600) {
        throw "New-GitHubAppJwt: LifetimeSeconds ($LifetimeSeconds) exceeds GitHub's own 600s (10 minute) maximum."
    }
    $iat = $NowUtc.ToUnixTimeSeconds() - $ClockDriftBackdateSeconds
    $exp = $iat + $LifetimeSeconds

    $header = [ordered]@{ alg = "RS256"; typ = "JWT" }
    $payload = [ordered]@{ iat = $iat; exp = $exp; iss = $AppId }

    $headerJson = ($header | ConvertTo-Json -Compress)
    $payloadJson = ($payload | ConvertTo-Json -Compress)
    $headerB64 = ConvertTo-Base64Url ([System.Text.Encoding]::UTF8.GetBytes($headerJson))
    $payloadB64 = ConvertTo-Base64Url ([System.Text.Encoding]::UTF8.GetBytes($payloadJson))
    $signingInput = "$headerB64.$payloadB64"

    $signature = $PrivateKey.SignData(
        [System.Text.Encoding]::UTF8.GetBytes($signingInput),
        [System.Security.Cryptography.HashAlgorithmName]::SHA256,
        [System.Security.Cryptography.RSASignaturePadding]::Pkcs1
    )
    $signatureB64 = ConvertTo-Base64Url $signature

    return "$signingInput.$signatureB64"
}

# Import-GitHubAppPrivateKey: loads a PEM private key from disk into an RSA object. The path is
# a filesystem path only, never the key content - callers (scripts/publish-app-check-run.ps1)
# take the path from an environment variable / secrets-store location, matching the naming-only
# reference rule for secrets in this repo.
function Import-GitHubAppPrivateKey {
    param([Parameter(Mandatory = $true)][string]$PrivateKeyPath)
    if (-not (Test-Path -LiteralPath $PrivateKeyPath)) {
        throw "Import-GitHubAppPrivateKey: no file at '$PrivateKeyPath'."
    }
    $pem = Get-Content -LiteralPath $PrivateKeyPath -Raw
    $rsa = [System.Security.Cryptography.RSA]::Create()
    $rsa.ImportFromPem($pem)
    return $rsa
}
