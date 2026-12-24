# Regression for scripts/lib/github-app-api.ps1: the installation-token
# exchange and check-run publish call, proven against an EPHEMERAL fake key and an INJECTED
# -Invoke scriptblock - no real GitHub App, no network call. Each fake -Invoke both returns a
# canned response and records the exact {Method, Uri, Headers, Body} it was called with, so
# these cases assert the real request shape rather than merely "it returned something".

. "$PSScriptRoot\_harness.ps1"
. (Join-Path $script:RepoRoot "scripts\lib\github-app-api.ps1")
. (Join-Path $script:RepoRoot "scripts\lib\github-app-jwt.ps1")

$script:FixtureRoot = Join-Path $script:LockRoot "publish-app-check-run-scratch"
New-Item -ItemType Directory -Force -Path $script:FixtureRoot | Out-Null
Register-ExtraCleanupPath $script:FixtureRoot

$fakeKey = [System.Security.Cryptography.RSA]::Create(2048)
$fakeKeyPath = Join-Path $script:FixtureRoot "fake-app-key.pem"
[System.IO.File]::WriteAllText($fakeKeyPath, $fakeKey.ExportRSAPrivateKeyPem())

Write-Case "AC-3: Import-GitHubAppPrivateKey loads the fake PEM and its JWT still verifies (round trip)"

$loadedKey = Import-GitHubAppPrivateKey -PrivateKeyPath $fakeKeyPath
try {
    $now = [DateTimeOffset]::Parse("2026-09-25T10:00:00Z")
    $jwt = New-GitHubAppJwt -AppId "42" -PrivateKey $loadedKey -NowUtc $now
    $parts = $jwt.Split('.')
    $signingInput = "$($parts[0]).$($parts[1])"
    $sigPad = $parts[2].Replace('-', '+').Replace('_', '/')
    switch ($sigPad.Length % 4) { 2 { $sigPad += '==' } 3 { $sigPad += '=' } }
    $sigBytes = [Convert]::FromBase64String($sigPad)
    $verified = $fakeKey.VerifyData([System.Text.Encoding]::UTF8.GetBytes($signingInput), $sigBytes,
        [System.Security.Cryptography.HashAlgorithmName]::SHA256, [System.Security.Cryptography.RSASignaturePadding]::Pkcs1)
    Test-Case "JWT signed with the PEM loaded back from disk verifies against the original in-memory key" $verified "VerifyData returned false"
}
finally { $loadedKey.Dispose() }

Write-Case "AC-3: Get-GitHubAppInstallationToken posts to the right URL with a Bearer JWT, and returns the token"

$capturedInstallCall = $null
$fakeInvokeInstall = {
    param($Method, $Uri, $Headers, $Body)
    Set-Variable -Name capturedInstallCall -Value @{ Method = $Method; Uri = $Uri; Headers = $Headers; Body = $Body } -Scope 2
    return @{ token = "ghs_fake_installation_token" }
}.GetNewClosure()

$token = Get-GitHubAppInstallationToken -AppId "42" -InstallationId "999" -PrivateKey $fakeKey -NowUtc $now -Invoke $fakeInvokeInstall
Test-Case "returned token matches the fake response's 'token' field" ($token -eq "ghs_fake_installation_token") "got '$token'"
Test-Case "request method is POST" ($capturedInstallCall.Method -eq "POST") "got '$($capturedInstallCall.Method)'"
Test-Case "request URI targets installation 999's access_tokens endpoint" ($capturedInstallCall.Uri -eq "https://api.github.com/app/installations/999/access_tokens") "got '$($capturedInstallCall.Uri)'"
Test-Case "Authorization header is 'Bearer <jwt>' (3 dot-separated parts)" ($capturedInstallCall.Headers.Authorization -match '^Bearer [^.]+\.[^.]+\.[^.]+$') "got '$($capturedInstallCall.Headers.Authorization)'"

Write-Case "AC-3: a response with no 'token' field is refused, not silently accepted as an empty token"

$emptyThrew = $false
try {
    Get-GitHubAppInstallationToken -AppId "42" -InstallationId "999" -PrivateKey $fakeKey -NowUtc $now -Invoke { param($m, $u, $h, $b) return @{} } | Out-Null
}
catch { $emptyThrew = $true }
Test-Case "missing 'token' field throws instead of returning null/empty" $emptyThrew "expected a throw, got none"

Write-Case "AC-3: New-GitHubCheckRun posts the right owner/repo/name/head_sha/status with the installation token as Bearer"

$capturedCheckRunCall = $null
$fakeInvokeCheckRun = {
    param($Method, $Uri, $Headers, $Body)
    Set-Variable -Name capturedCheckRunCall -Value @{ Method = $Method; Uri = $Uri; Headers = $Headers; Body = $Body } -Scope 2
    return @{ html_url = "https://github.com/example-owner/example-repo/runs/1" }
}.GetNewClosure()

$checkRunResult = New-GitHubCheckRun -InstallationToken "ghs_fake_installation_token" -Owner "example-owner" -Repo "example-repo" `
    -Name "anwisa/review-required" -HeadSha "abc123def456" -Status "completed" -Conclusion "success" -Summary "Approved" -Invoke $fakeInvokeCheckRun

Test-Case "returned result carries the fake html_url" ($checkRunResult.html_url -eq "https://github.com/example-owner/example-repo/runs/1") "got '$($checkRunResult.html_url)'"
Test-Case "check-run URI targets the right owner/repo" ($capturedCheckRunCall.Uri -eq "https://api.github.com/repos/example-owner/example-repo/check-runs") "got '$($capturedCheckRunCall.Uri)'"
Test-Case "Authorization header carries the installation token as Bearer" ($capturedCheckRunCall.Headers.Authorization -eq "Bearer ghs_fake_installation_token") "got '$($capturedCheckRunCall.Headers.Authorization)'"
Test-Case "body head_sha matches the requested SHA" ($capturedCheckRunCall.Body.head_sha -eq "abc123def456") "got '$($capturedCheckRunCall.Body.head_sha)'"
Test-Case "body status is 'completed'" ($capturedCheckRunCall.Body.status -eq "completed") "got '$($capturedCheckRunCall.Body.status)'"
Test-Case "body conclusion is 'success'" ($capturedCheckRunCall.Body.conclusion -eq "success") "got '$($capturedCheckRunCall.Body.conclusion)'"

Write-Case "AC-3: -Status completed with no -Conclusion is refused (GitHub's own required-pairing rule, checked before the call)"

$conclusionThrew = $false
try {
    New-GitHubCheckRun -InstallationToken "x" -Owner "o" -Repo "r" -Name "n" -HeadSha "s" -Status "completed" -Invoke { param($m, $u, $h, $b) return @{} } | Out-Null
}
catch { $conclusionThrew = $true }
Test-Case "missing Conclusion for a completed status throws instead of sending an invalid request" $conclusionThrew "expected a throw, got none"

$fakeKey.Dispose()
Complete-Tests
