# Regressions for the head-evidence stamp scripts/verify.ps1 prints
# (scripts/lib/verify-head-evidence.ps1) and the mechanical staleness check that reads it back
# out of a PR body (scripts/verify-evidence-check.ps1). See both files' own headers for the
# recurring defect this closes - three PRs in one day quoted a green
# local run whose commit no longer matched the PR's actual head.
#
# Three parts:
#   1. Pure unit tests of scripts/lib/verify-head-evidence.ps1's functions.
#   2. AC-4's own scenario: run, then the tree changes, then the OLD stamp is reported against
#      the NEW head - proven caught, not by construction alone.
#   3. Structural canaries over scripts/verify.ps1 - the wiring (dot-source, both call sites)
#      actually exists, same role Part 2 of scripts/tests/verify-coverage.tests.ps1 plays for
#      its own coverage report.

. "$PSScriptRoot\_harness.ps1"
. (Join-Path $script:RepoRoot "scripts\lib\verify-head-evidence.ps1")

# ---------------------------------------------------------------------------------------
# Part 1: pure unit tests
# ---------------------------------------------------------------------------------------

Write-Case "New-VerifyHeadStamp: exact shape, round-trips through Get-VerifyHeadStamp"
$stamp = New-VerifyHeadStamp -Sha "abc1234" -Dirty "no"
Test-Case "stamp text matches the documented shape" ($stamp -eq "verify-head: abc1234 dirty=no") "got: $stamp"
$parsed = Get-VerifyHeadStamp -Body $stamp
Test-Case "round-trips: sha" ($parsed.Sha -eq "abc1234") "got: $($parsed | ConvertTo-Json -Compress)"
Test-Case "round-trips: dirty" ($parsed.Dirty -eq "no") "got: $($parsed | ConvertTo-Json -Compress)"

Write-Case "Get-VerifyHeadStamp: no stamp in the body at all returns `$null"
Test-Case "empty body" ($null -eq (Get-VerifyHeadStamp -Body "")) "expected `$null"
Test-Case "unrelated body" ($null -eq (Get-VerifyHeadStamp -Body "Fixes an unrelated bug, no evidence here.")) "expected `$null"

Write-Case "Get-VerifyHeadStamp: a body with TWO stamps (a rerun) reads the LAST one, not the first"
$twoStampBody = @"
First run before a fix:
verify-head: oldsha0000 dirty=yes

Reran after fixing the file:
verify-head: newsha1111 dirty=no
"@
$latest = Get-VerifyHeadStamp -Body $twoStampBody
Test-Case "picks the second (later) stamp's sha" ($latest.Sha -eq "newsha1111") "got: $($latest | ConvertTo-Json -Compress)"
Test-Case "picks the second (later) stamp's dirty flag" ($latest.Dirty -eq "no") "got: $($latest | ConvertTo-Json -Compress)"

Write-Case "Get-VerifyHeadDirtyWarningLines: warns only on dirty=yes"
Test-Case "dirty=yes produces at least one warning line" ((@(Get-VerifyHeadDirtyWarningLines -Dirty "yes")).Count -gt 0) "expected non-empty"
Test-Case "dirty=no produces no warning lines" ((@(Get-VerifyHeadDirtyWarningLines -Dirty "no")).Count -eq 0) "expected empty"
Test-Case "dirty=unknown produces no warning lines (a separate failure mode, not a silent dirty tree)" ((@(Get-VerifyHeadDirtyWarningLines -Dirty "unknown")).Count -eq 0) "expected empty"

Write-Case "Test-VerifyEvidenceFresh: the four statuses"
$freshBody = "verify-head: samesha dirty=no"
$freshResult = Test-VerifyEvidenceFresh -Body $freshBody -ActualHeadSha "samesha"
Test-Case "matching sha, clean tree -> fresh" ($freshResult.Status -eq "fresh") "got: $($freshResult | ConvertTo-Json -Compress)"

$missingResult = Test-VerifyEvidenceFresh -Body "no stamp here at all" -ActualHeadSha "samesha"
Test-Case "no stamp -> missing" ($missingResult.Status -eq "missing") "got: $($missingResult | ConvertTo-Json -Compress)"

$staleResult = Test-VerifyEvidenceFresh -Body "verify-head: oldsha dirty=no" -ActualHeadSha "newsha"
Test-Case "mismatched sha -> stale" ($staleResult.Status -eq "stale") "got: $($staleResult | ConvertTo-Json -Compress)"

$dirtyResult = Test-VerifyEvidenceFresh -Body "verify-head: samesha dirty=yes" -ActualHeadSha "samesha"
Test-Case "matching sha, dirty tree -> dirty" ($dirtyResult.Status -eq "dirty") "got: $($dirtyResult | ConvertTo-Json -Compress)"

Write-Case "Test-VerifyEvidenceFresh: dirty=unknown never reads as fresh"
$unknownResult = Test-VerifyEvidenceFresh -Body "verify-head: samesha dirty=unknown" -ActualHeadSha "samesha"
Test-Case "matching sha, unknown dirty flag -> dirty, not fresh" ($unknownResult.Status -eq "dirty") "got: $($unknownResult | ConvertTo-Json -Compress)"
Test-Case "the underlying dirty flag is still readable by a caller that wants to tell 'yes' apart from 'unknown'" ($unknownResult.Dirty -eq "unknown") "got: $($unknownResult | ConvertTo-Json -Compress)"

Write-Case "Test-VerifyEvidenceFresh: sha comparison is case-insensitive (git sha hex case can vary by caller)"
$caseResult = Test-VerifyEvidenceFresh -Body "verify-head: ABCDEF1 dirty=no" -ActualHeadSha "abcdef1"
Test-Case "uppercase stamp vs lowercase actual head still matches" ($caseResult.Status -eq "fresh") "got: $($caseResult | ConvertTo-Json -Compress)"

# ---------------------------------------------------------------------------------------
# Part 2: AC-4's own scenario - run, then the tree changes, then the OLD stamp is reported
# against the NEW head. This is exactly the shape of those three PRs: a worker runs
# verify.ps1, edits a file (or had one untracked all along), and reports the SAME old,
# now-stale output.
# ---------------------------------------------------------------------------------------

Write-Case "AC-4: a stamp captured BEFORE a later commit reads as stale against that later commit's sha, never as fresh"
$fixtureRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("rfg-verify-head-evidence-" + [System.Guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Force -Path $fixtureRoot | Out-Null
try {
    Push-Location $fixtureRoot
    try {
        & git init -q .
        & git config user.email "test@example.invalid"
        & git config user.name "Test"
        Set-Content -LiteralPath (Join-Path $fixtureRoot "docs-example.txt") -Value "before" -NoNewline
        & git add -A
        & git commit -q -m "before the fix"
        $shaBefore = (git rev-parse HEAD).Trim()

        # Worker "reports" this run's stamp - this is the string that would have gone into
        # the PR body.
        $reportedBody = New-VerifyHeadStamp -Sha $shaBefore -Dirty "no"

        # ... then the file changes (the exact shape of those three PRs: a real-slug edit after
        # the gates already ran) and a new commit lands.
        Set-Content -LiteralPath (Join-Path $fixtureRoot "docs-example.txt") -Value "after the fix" -NoNewline
        & git add -A
        & git commit -q -m "after the fix"
        $shaAfter = (git rev-parse HEAD).Trim()

        Test-Case "the two commits are genuinely different (fixture sanity)" ($shaBefore -ne $shaAfter) "before=$shaBefore after=$shaAfter"

        $verdict = Test-VerifyEvidenceFresh -Body $reportedBody -ActualHeadSha $shaAfter
        Test-Case "the stale stamp is caught as stale against the new head, not reported fresh" ($verdict.Status -eq "stale") "got: $($verdict | ConvertTo-Json -Compress)"
        Test-Case "the caught status still names the sha it WAS about, for a reader to compare" ($verdict.CitedSha -eq $shaBefore) "got: $($verdict | ConvertTo-Json -Compress)"

        # And the same body against the head it was ACTUALLY captured at still reads fresh -
        # proves the check flags staleness, not merely "any old stamp is wrong".
        $verdictAtOwnHead = Test-VerifyEvidenceFresh -Body $reportedBody -ActualHeadSha $shaBefore
        Test-Case "the same stamp against ITS OWN head still reads fresh" ($verdictAtOwnHead.Status -eq "fresh") "got: $($verdictAtOwnHead | ConvertTo-Json -Compress)"
    }
    finally {
        Pop-Location
    }
}
finally {
    Remove-Item -Recurse -Force -LiteralPath $fixtureRoot -ErrorAction SilentlyContinue
}

# ---------------------------------------------------------------------------------------
# Part 3: structural canaries over scripts/verify.ps1 - proves the wiring exists, not only
# that the library functions work in isolation (scripts/tests/verify-coverage.tests.ps1's
# own Part 2 plays the identical role for its report).
# ---------------------------------------------------------------------------------------

Write-Case "scripts/verify.ps1 is actually wired to this library and prints the stamp from both call sites"
$verifyPs1Path = Join-Path $script:RepoRoot "scripts\verify.ps1"
$verifyPs1Text = Get-Content -LiteralPath $verifyPs1Path -Raw
Test-Case "dot-sources scripts/lib/verify-head-evidence.ps1" ($verifyPs1Text -match [regex]::Escape('lib/verify-head-evidence.ps1')) "expected a dot-source of the library"
Test-Case "defines Write-VerifyHeadEvidence" ($verifyPs1Text -match 'function Write-VerifyHeadEvidence') "expected the print function to exist"
$callSites = @([regex]::Matches($verifyPs1Text, 'Write-VerifyHeadEvidence\s*$', 'Multiline')).Count
Test-Case "Write-VerifyHeadEvidence is called from at least two places (the normal tail AND the top-level finally, same shape as Write-VerifyCoverageReport)" ($callSites -ge 2) "found $callSites bare call sites"

Write-Case "scripts/tests/run-tests.ps1 -OnlyFiles is also wired (neighbor case 2)"
$runTestsPath = Join-Path $script:RepoRoot "scripts\tests\run-tests.ps1"
$runTestsText = Get-Content -LiteralPath $runTestsPath -Raw
Test-Case "dot-sources scripts/lib/verify-head-evidence.ps1" ($runTestsText -match 'lib[\\/]verify-head-evidence\.ps1') "expected a dot-source of the library"
Test-Case "calls Get-CurrentVerifyHeadEvidence" ($runTestsText -match 'Get-CurrentVerifyHeadEvidence') "expected the shared computation to be called"
Test-Case "prints the stamp via New-VerifyHeadStamp before its own exit" ($runTestsText -match 'New-VerifyHeadStamp') "expected the stamp to actually be formatted and printed"

Write-Case "Get-CurrentVerifyHeadEvidence: reads the real head sha of a real, clean git fixture, via -RepoRoot"
$evidenceFixtureRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("rfg-verify-head-evidence-current-" + [System.Guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Force -Path $evidenceFixtureRoot | Out-Null
try {
    Push-Location $evidenceFixtureRoot
    try {
        & git init -q .
        & git config user.email "test@example.invalid"
        & git config user.name "Test"
        New-Item -ItemType Directory -Force -Path (Join-Path $evidenceFixtureRoot "docs") | Out-Null
        New-Item -ItemType Directory -Force -Path (Join-Path $evidenceFixtureRoot "scripts") | Out-Null
        Set-Content -LiteralPath (Join-Path $evidenceFixtureRoot "docs\example.txt") -Value "clean" -NoNewline
        & git add -A
        & git commit -q -m "clean commit"
        $expectedSha = (git rev-parse HEAD).Trim()

        # -RepoRoot is passed explicitly here (the test harness's own cwd, same as the fixture
        # root at this point) - the case below is what actually proves the parameter does its
        # job from somewhere else.
        $cleanEvidence = Get-CurrentVerifyHeadEvidence -RepoRoot $evidenceFixtureRoot
        Test-Case "sha matches git rev-parse HEAD" ($cleanEvidence.Sha -eq $expectedSha) "got: $($cleanEvidence | ConvertTo-Json -Compress) expected sha=$expectedSha"
        Test-Case "clean tree under docs/ reads dirty=no" ($cleanEvidence.Dirty -eq "no") "got: $($cleanEvidence | ConvertTo-Json -Compress)"

        # Now dirty it under docs/ (untracked, never `git add`-ed) - same "no -uno" scope AC-3
        # relies on to also catch neighbor case 1's untracked-file shape.
        Set-Content -LiteralPath (Join-Path $evidenceFixtureRoot "docs\untracked.txt") -Value "new" -NoNewline
        $dirtyEvidence = Get-CurrentVerifyHeadEvidence -RepoRoot $evidenceFixtureRoot
        Test-Case "sha is unchanged (no new commit)" ($dirtyEvidence.Sha -eq $expectedSha) "got: $($dirtyEvidence | ConvertTo-Json -Compress)"
        Test-Case "an untracked file under docs/ reads dirty=yes" ($dirtyEvidence.Dirty -eq "yes") "got: $($dirtyEvidence | ConvertTo-Json -Compress)"

        # The whole point of -RepoRoot is that the
        # ANSWER must not depend on the calling process's own cwd. Same dirty fixture (an
        # untracked file already sits under docs/ from the case above; add one under scripts/
        # too, since that is the exact path scripts/tests/run-tests.ps1's own subdirectory bug
        # went through) - but this time cd into a SUBDIRECTORY first and call the function with
        # no Push-Location back to the root, the exact shape run-tests.ps1 -OnlyFiles runs in.
        New-Item -ItemType Directory -Force -Path (Join-Path $evidenceFixtureRoot "scripts\tests") | Out-Null
        Set-Content -LiteralPath (Join-Path $evidenceFixtureRoot "scripts\untracked-too.txt") -Value "new" -NoNewline
        Push-Location (Join-Path $evidenceFixtureRoot "scripts\tests")
        try {
            $subdirEvidence = Get-CurrentVerifyHeadEvidence -RepoRoot $evidenceFixtureRoot
            Test-Case "sha is still correct when called from a subdirectory" ($subdirEvidence.Sha -eq $expectedSha) "got: $($subdirEvidence | ConvertTo-Json -Compress) cwd=$(Get-Location)"
            Test-Case "a dirty tree still reads dirty=yes when called from a subdirectory" ($subdirEvidence.Dirty -eq "yes") "got: $($subdirEvidence | ConvertTo-Json -Compress) cwd=$(Get-Location)"
        }
        finally {
            Pop-Location
        }
    }
    finally {
        Pop-Location
    }
}
finally {
    Remove-Item -Recurse -Force -LiteralPath $evidenceFixtureRoot -ErrorAction SilentlyContinue
}

Complete-Tests
