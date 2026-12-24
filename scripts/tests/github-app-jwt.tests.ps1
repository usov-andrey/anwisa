# Regression for scripts/lib/github-app-jwt.ps1: the App-level JWT is built
# and signed correctly against an EPHEMERAL RSA key generated for this test run only - never a
# real App private key (none exists yet; AC-3's own wording is "code ... covered by a test
# with a fake key").

. "$PSScriptRoot\_harness.ps1"
. (Join-Path $script:RepoRoot "scripts\lib\github-app-jwt.ps1")

function ConvertFrom-Base64Url {
    param([string]$Text)
    $padded = $Text.Replace('-', '+').Replace('_', '/')
    switch ($padded.Length % 4) {
        2 { $padded += '==' }
        3 { $padded += '=' }
    }
    return [Convert]::FromBase64String($padded)
}

Write-Case "AC-3: JWT header/claims shape and RS256 signature verify against the fake key's own public half"

$fakeKey = [System.Security.Cryptography.RSA]::Create(2048)
try {
    $now = [DateTimeOffset]::Parse("2026-09-25T10:00:00Z")
    $jwt = New-GitHubAppJwt -AppId "123456" -PrivateKey $fakeKey -NowUtc $now

    $parts = $jwt.Split('.')
    Test-Case "JWT has exactly 3 dot-separated parts" ($parts.Count -eq 3) "got $($parts.Count) parts: $jwt"

    $headerJson = [System.Text.Encoding]::UTF8.GetString((ConvertFrom-Base64Url $parts[0]))
    $header = $headerJson | ConvertFrom-Json
    Test-Case "header alg is RS256" ($header.alg -eq "RS256") "got '$($header.alg)'"
    Test-Case "header typ is JWT" ($header.typ -eq "JWT") "got '$($header.typ)'"

    $payloadJson = [System.Text.Encoding]::UTF8.GetString((ConvertFrom-Base64Url $parts[1]))
    $payload = $payloadJson | ConvertFrom-Json
    Test-Case "iss equals the App id" ($payload.iss -eq "123456") "got '$($payload.iss)'"

    $expectedIat = $now.ToUnixTimeSeconds() - 60
    Test-Case "iat is backdated 60s from NowUtc (clock-drift allowance)" ([int64]$payload.iat -eq $expectedIat) "expected $expectedIat, got $($payload.iat)"

    $lifetime = [int64]$payload.exp - [int64]$payload.iat
    Test-Case "exp - iat is within GitHub's 10-minute (600s) maximum" ($lifetime -le 600 -and $lifetime -gt 0) "got lifetime=$lifetime"

    $signingInput = "$($parts[0]).$($parts[1])"
    $signatureBytes = ConvertFrom-Base64Url $parts[2]
    $verified = $fakeKey.VerifyData(
        [System.Text.Encoding]::UTF8.GetBytes($signingInput),
        $signatureBytes,
        [System.Security.Cryptography.HashAlgorithmName]::SHA256,
        [System.Security.Cryptography.RSASignaturePadding]::Pkcs1
    )
    Test-Case "RS256 signature verifies against the fake key's own public half" $verified "VerifyData returned false"

    Write-Case "AC-3: a DIFFERENT key's signature does not verify against this JWT (tamper/wrong-key detection)"
    $otherKey = [System.Security.Cryptography.RSA]::Create(2048)
    try {
        $verifiedWrongKey = $otherKey.VerifyData(
            [System.Text.Encoding]::UTF8.GetBytes($signingInput),
            $signatureBytes,
            [System.Security.Cryptography.HashAlgorithmName]::SHA256,
            [System.Security.Cryptography.RSASignaturePadding]::Pkcs1
        )
        Test-Case "signature does not verify under an unrelated key" (-not $verifiedWrongKey) "expected false, got $verifiedWrongKey"
    }
    finally { $otherKey.Dispose() }

    Write-Case "AC-3: -LifetimeSeconds over GitHub's 600s maximum is refused, not silently clamped"
    $threw = $false
    try { New-GitHubAppJwt -AppId "123456" -PrivateKey $fakeKey -NowUtc $now -LifetimeSeconds 601 | Out-Null }
    catch { $threw = $true }
    Test-Case "LifetimeSeconds=601 throws instead of being silently accepted" $threw "expected a throw, got none"
}
finally {
    $fakeKey.Dispose()
}

Complete-Tests
