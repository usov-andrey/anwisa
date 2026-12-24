# Regression for scripts/publish-ci-status.ps1.
#
# Runs the real script against scripts/tests/helpers/fake-gh-statuses.ps1, a small stand-in for
# the Statuses API subset of `gh api` - no network call, no real GitHub state touched. Every
# case is checked by exit code, the fake's own recorded state, and message content, never by
# timing (timing-based checks flake). Structure mirrors
# scripts/tests/publish-independent-approve-check.tests.ps1, which was the closest template at
# the time and has since been deleted with its subject; it is in git history.

. "$PSScriptRoot\_harness.ps1"

$script:FakeGhStatuses = Get-TestShim "fake-gh-statuses"
$script:PublishScript = Join-Path $script:RepoRoot "scripts\publish-ci-status.ps1"
$script:StateDir = Join-Path $script:LockRoot "publish-status-scratch"
New-Item -ItemType Directory -Force -Path $script:StateDir | Out-Null

function New-StatePath([string]$name) {
    return Join-Path $script:StateDir "$name.json"
}

function Get-Statuses([string]$statePath) {
    if (-not (Test-Path $statePath)) { return @() }
    $text = Get-Content -LiteralPath $statePath -Raw -Encoding UTF8
    if (-not $text.Trim()) { return @() }
    return @(($text | ConvertFrom-Json).statuses)
}

# Runs publish-ci-status.ps1 as a child process (own PowerShell host, per Start-Child's contract
# in _harness.ps1) so its `exit N` terminates that process, not this test runner.
function Invoke-PublishStatus {
    param(
        [string]$StatePath,
        [string]$Repo,
        [string]$Sha,
        [string]$Context,
        [string]$State,
        [string]$OutName,
        [string]$Description,
        [string]$TargetUrl,
        [string]$GhPathOverride
    )
    $outFile = Get-OutPath $OutName
    $gh = if ($GhPathOverride) { $GhPathOverride } else { $script:FakeGhStatuses }
    $descArg = if ($Description) { "-Description '$Description'" } else { "" }
    $urlArg = if ($TargetUrl) { "-TargetUrl '$TargetUrl'" } else { "" }
    $cmd = "`$env:ANWISA_GH_STATUSES_STATE='$StatePath'; & '$script:PublishScript' " +
    "-Repo '$Repo' -Sha '$Sha' -Context '$Context' -State '$State' -GhPath '$gh' $descArg $urlArg"
    $p = Start-Child $cmd $outFile
    $p.WaitForExit()
    $text = if (Test-Path $outFile) { Get-Content -LiteralPath $outFile -Raw -Encoding UTF8 } else { "" }
    return [pscustomobject]@{ ExitCode = $p.ExitCode; Output = $text }
}

# Invokes the fake directly (not through publish-ci-status.ps1) to prove the GET/combined-status
# read-back path itself works, independent of the publisher script.
function Invoke-FakeGet([string]$StatePath, [string]$Repo, [string]$Sha) {
    $outFile = Get-OutPath "fake-get-$([guid]::NewGuid().ToString('N').Substring(0,6))"
    $cmd = "`$env:ANWISA_GH_STATUSES_STATE='$StatePath'; & '$script:FakeGhStatuses' api 'repos/$Repo/commits/$Sha/status' --method GET"
    $p = Start-Child $cmd $outFile
    $p.WaitForExit()
    $text = if (Test-Path $outFile) { Get-Content -LiteralPath $outFile -Raw -Encoding UTF8 } else { "" }
    if ($p.ExitCode -ne 0) { throw "fake GET failed (exit $($p.ExitCode)): $text" }
    return ($text | ConvertFrom-Json)
}

Write-Case "A fresh status POST succeeds and is recorded - pending"

$state1 = New-StatePath "sha-aaa111"
$r1 = Invoke-PublishStatus -StatePath $state1 -Repo "example/repo" -Sha "aaa111" -Context "local-ci/verify" -State "pending" -OutName "pub1"
Test-Case "pending publish: exit 0" ($r1.ExitCode -eq 0) "output: $($r1.Output)"
$statuses1 = @(Get-Statuses $state1)
Test-Case "pending publish: exactly one status recorded" ($statuses1.Count -eq 1) "statuses: $($statuses1 | ConvertTo-Json -Depth 6)"
Test-Case "pending publish: context matches" ($statuses1[0].context -eq "local-ci/verify") "statuses: $($statuses1 | ConvertTo-Json -Depth 6)"
Test-Case "pending publish: sha matches" ($statuses1[0].sha -eq "aaa111") "statuses: $($statuses1 | ConvertTo-Json -Depth 6)"
Test-Case "pending publish: state is pending" ($statuses1[0].state -eq "pending") "statuses: $($statuses1 | ConvertTo-Json -Depth 6)"

Write-Case "A second status on the same context/sha records success, does not remove the pending history"

$r2 = Invoke-PublishStatus -StatePath $state1 -Repo "example/repo" -Sha "aaa111" -Context "local-ci/verify" -State "success" -Description "exit 0" -OutName "pub2"
Test-Case "success publish: exit 0" ($r2.ExitCode -eq 0) "output: $($r2.Output)"
$statuses2 = @(Get-Statuses $state1)
Test-Case "success publish: both pending and success are on record (append-only, like the real API)" ($statuses2.Count -eq 2) "statuses: $($statuses2 | ConvertTo-Json -Depth 6)"
Test-Case "success publish: latest entry is success with the description" (
    $statuses2[1].state -eq "success" -and $statuses2[1].description -eq "exit 0"
) "statuses: $($statuses2 | ConvertTo-Json -Depth 6)"

Write-Case "An over-long description is truncated to GitHub's 140-char cap instead of 422-ing"

# GitHub's commit-status API rejects a description longer than 140 characters with 422. Every
# caller of this script publishes a REQUIRED status context, so a rejected POST does not merely
# lose a message - it leaves that context stuck at its previous state (typically `pending`)
# forever, which is the stranded-required-context failure an earlier review made these callers
# guard against structurally. A CI-side diagnostic naming a run id, a head SHA and a
# reason crosses 140 easily.
$state1b = New-StatePath "sha-longdesc"
# Two constraints on this fixture, both learned the hard way:
#   - No apostrophes: Invoke-PublishStatus above builds a command-line string and wraps each value
#     in single quotes, so an apostrophe truncates the argument in the HARNESS and this case would
#     then be measuring the harness rather than the script.
#   - No 40-hex-character literal: the pin reachability gate reads any such literal
#     under scripts/tests as a commit pin and fails when it is not reachable from origin/main. The
#     short SHA below carries the same meaning for a reader without tripping that gate.
$longDesc = "verify.yml run 33734489924 for head 21eeafda still queued after waiting 55 min - no terminal verify evidence for the example-status-context context"
Test-Case "long-description fixture is actually over the cap (or this case proves nothing)" ($longDesc.Length -gt 140) "length: $($longDesc.Length)"
$r2b = Invoke-PublishStatus -StatePath $state1b -Repo "example/repo" -Sha "longdesc" -Context "example-status-context" -State "failure" -Description $longDesc -OutName "pub2b"
Test-Case "long-description publish: exit 0" ($r2b.ExitCode -eq 0) "output: $($r2b.Output)"
$statuses2b = @(Get-Statuses $state1b)
Test-Case "long-description publish: the status was actually recorded" ($statuses2b.Count -eq 1 -and $statuses2b[0].state -eq "failure") "statuses: $($statuses2b | ConvertTo-Json -Depth 6)"
Test-Case "long-description publish: description trimmed to 140 chars" ($statuses2b[0].description.Length -eq 140) "length: $($statuses2b[0].description.Length) - $($statuses2b[0].description)"
Test-Case "long-description publish: truncation is visible, not silent" ($statuses2b[0].description.EndsWith("...")) "description: $($statuses2b[0].description)"
Test-Case "long-description publish: the leading, most specific part is preserved" ($statuses2b[0].description.StartsWith("verify.yml run 33734489924")) "description: $($statuses2b[0].description)"

Write-Case "A description at exactly the cap is passed through untouched"

$state1c = New-StatePath "sha-exactdesc"
$exactDesc = "x" * 140
$r2c = Invoke-PublishStatus -StatePath $state1c -Repo "example/repo" -Sha "exactdesc" -Context "example-status-context" -State "success" -Description $exactDesc -OutName "pub2c"
Test-Case "exact-cap publish: exit 0" ($r2c.ExitCode -eq 0) "output: $($r2c.Output)"
$statuses2c = @(Get-Statuses $state1c)
Test-Case "exact-cap publish: description passed through unchanged, no ellipsis" (
    $statuses2c.Count -eq 1 -and $statuses2c[0].description -eq $exactDesc
) "statuses: $($statuses2c | ConvertTo-Json -Depth 6)"

Write-Case "A failure state is recorded the same way"

$state2 = New-StatePath "sha-bbb222"
$r3 = Invoke-PublishStatus -StatePath $state2 -Repo "example/repo" -Sha "bbb222" -Context "local-ci/linked-issue" -State "failure" -Description "exit 1" -OutName "pub3"
Test-Case "failure publish: exit 0" ($r3.ExitCode -eq 0) "output: $($r3.Output)"
$statuses3 = @(Get-Statuses $state2)
Test-Case "failure publish: state recorded as failure" ($statuses3.Count -eq 1 -and $statuses3[0].state -eq "failure") "statuses: $($statuses3 | ConvertTo-Json -Depth 6)"

Write-Case "A failing gh call causes the script to exit 2 with a clear message"

# Windows gets the same .cmd as before; POSIX gets an extensionless, executable /bin/sh twin
# with the same contract - one stderr line, exit code 7. The path is handed
# over via -GhPath, so only the CONTENT has to match across platforms, not the file name.
#
# This one really does have to be a program, not just a path that fails to start: before this
# branch the .cmd was unrunnable on macOS, so the three checks below passed for the wrong
# reason - "gh could not be launched" instead of "gh ran and exited non-zero", which is what
# they claim to prove. Verified after the change: the shim runs and $LASTEXITCODE is 7.
$failGhCmd = New-TestShimFile -Directory $script:StateDir -Name "fake-gh-always-fails" -BatchBody @"
@echo off
echo simulated gh failure 1>&2
exit /b 7
"@ -ShBody @"
echo "simulated gh failure" >&2
exit 7
"@

$state3 = New-StatePath "sha-ccc333"
$r4 = Invoke-PublishStatus -StatePath $state3 -Repo "example/repo" -Sha "ccc333" -Context "local-ci/verify" -State "success" -OutName "pub4" -GhPathOverride $failGhCmd
Test-Case "failing gh: exit 2" ($r4.ExitCode -eq 2) "output: $($r4.Output)"
Test-Case "failing gh: message names the failure clearly" (
    $r4.Output -match "publish-ci-status.ps1 failed" -and $r4.Output -match "gh api"
) "output: $($r4.Output)"
Test-Case "failing gh: nothing was recorded (the call never reached the real state file)" (
    (Get-Statuses $state3).Count -eq 0
) "statuses: $((Get-Statuses $state3) | ConvertTo-Json -Depth 6)"

Write-Case "Multiple contexts on the same SHA don't clobber each other"

$state4 = New-StatePath "sha-ddd444"
Invoke-PublishStatus -StatePath $state4 -Repo "example/repo" -Sha "ddd444" -Context "local-ci/verify" -State "success" -OutName "pub5a" | Out-Null
Invoke-PublishStatus -StatePath $state4 -Repo "example/repo" -Sha "ddd444" -Context "local-ci/linked-issue" -State "failure" -OutName "pub5b" | Out-Null
Invoke-PublishStatus -StatePath $state4 -Repo "example/repo" -Sha "ddd444" -Context "local-ci/roadmap-link" -State "pending" -OutName "pub5c" | Out-Null
$statuses5 = @(Get-Statuses $state4)
Test-Case "three distinct contexts: all three recorded" ($statuses5.Count -eq 3) "statuses: $($statuses5 | ConvertTo-Json -Depth 6)"
Test-Case "three distinct contexts: verify still success" (
    ($statuses5 | Where-Object { $_.context -eq "local-ci/verify" }).state -eq "success"
) "statuses: $($statuses5 | ConvertTo-Json -Depth 6)"
Test-Case "three distinct contexts: linked-issue still failure" (
    ($statuses5 | Where-Object { $_.context -eq "local-ci/linked-issue" }).state -eq "failure"
) "statuses: $($statuses5 | ConvertTo-Json -Depth 6)"
Test-Case "three distinct contexts: roadmap-link still pending" (
    ($statuses5 | Where-Object { $_.context -eq "local-ci/roadmap-link" }).state -eq "pending"
) "statuses: $($statuses5 | ConvertTo-Json -Depth 6)"

Write-Case "Reading back via the fake's GET (combined-status) path returns what got published"

$combined = Invoke-FakeGet -StatePath $state4 -Repo "example/repo" -Sha "ddd444"
Test-Case "combined status: total_count is 3 (one per context)" ($combined.total_count -eq 3) "combined: $($combined | ConvertTo-Json -Depth 6)"
Test-Case "combined status: overall state is failure (worst of success/failure/pending)" ($combined.state -eq "failure") "combined: $($combined | ConvertTo-Json -Depth 6)"
$combinedContexts = @($combined.statuses | ForEach-Object { $_.context })
Test-Case "combined status: all three contexts present" (
    ($combinedContexts -contains "local-ci/verify") -and
    ($combinedContexts -contains "local-ci/linked-issue") -and
    ($combinedContexts -contains "local-ci/roadmap-link")
) "combined: $($combined | ConvertTo-Json -Depth 6)"

# A later status on an already-seen context updates the combined view to the LATEST value, not
# the first - proves the fake's GET dedupes to "most recent per context" the same way the real
# combined-status endpoint does, not just "everything ever posted".
Invoke-PublishStatus -StatePath $state4 -Repo "example/repo" -Sha "ddd444" -Context "local-ci/roadmap-link" -State "success" -OutName "pub5d" | Out-Null
$combined2 = Invoke-FakeGet -StatePath $state4 -Repo "example/repo" -Sha "ddd444"
Test-Case "combined status after update: still 3 contexts (no duplicate entry)" ($combined2.total_count -eq 3) "combined: $($combined2 | ConvertTo-Json -Depth 6)"
Test-Case "combined status after update: roadmap-link now reads success" (
    ($combined2.statuses | Where-Object { $_.context -eq "local-ci/roadmap-link" }).state -eq "success"
) "combined: $($combined2 | ConvertTo-Json -Depth 6)"
Test-Case "combined status after update: overall state still failure (linked-issue is still failure)" ($combined2.state -eq "failure") "combined: $($combined2 | ConvertTo-Json -Depth 6)"

Complete-Tests
