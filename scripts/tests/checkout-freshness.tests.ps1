# Self-tests for scripts/lib/checkout-freshness.ps1: the self-check every process
# script this issue names now carries inline, so a script run from a stale checkout says so
# itself instead of depending on a dispatcher having run scripts/main-checkout-drift-check.ps1 (Historical: tag anwisa-2.x-final.)
# first, in the right order, that same tick.
#
# Fixtures are entirely disposable: a bare "origin" repo plus a clone of it as the fixture
# "checkout", both under $script:LockRoot — same pattern as
# scripts/tests/main-checkout-drift-check.tests.ps1, never the real repository. (Historical: tag anwisa-2.x-final.)

. "$PSScriptRoot\_harness.ps1"

$libPath = Join-Path $script:RepoRoot "scripts\lib\checkout-freshness.ps1"
. $libPath

$script:FixtureRoot = Join-Path $script:LockRoot "checkout-freshness-scratch"
New-Item -ItemType Directory -Force -Path $script:FixtureRoot | Out-Null

# Write-CheckoutFreshnessNotice both prints (Write-Host, the Information stream once redirected
# with 6>&1) AND returns the Get-CheckoutFreshnessInfo result as its pipeline output (stream 1) -
# useful for a caller that wants both, but it means a naive `*>&1 | Out-String` capture renders
# the RETURNED OBJECT's own table formatting too, even on the silent path where nothing was
# printed. Redirecting only stream 6 and keeping just the [string] entries isolates the actual
# printed text from the always-present returned object.
function Get-NoticeText {
    param([string]$RepoPath, [string]$ScriptName)
    $raw = @(Write-CheckoutFreshnessNotice -RepoPath $RepoPath -ScriptName $ScriptName 6>&1)
    # A redirected Write-Host call arrives here as an InformationRecord - and, confirmed by
    # direct measurement, `-is [pscustomobject]`/`-isnot [pscustomobject]` does NOT reliably
    # tell it apart from the function's own returned object once both have passed through a
    # redirected pipeline (a known PowerShell adapter quirk, not this file's bug - both types
    # measured `-isnot [pscustomobject]` as $false here even though a freshly-constructed
    # InformationRecord measures $true in isolation). Filtering on the one property shape only
    # the RETURNED info object has (`Checked`) is unambiguous regardless of that quirk.
    $lines = $raw |
        Where-Object { -not ($_.PSObject.Properties.Name -contains 'Checked') } |
        ForEach-Object { $_.ToString() }
    return ($lines -join "`n")
}

$script:PrevEap = $ErrorActionPreference
$ErrorActionPreference = "Continue"
try {
    # --- AC-1: negative proof, before anything this issue built existed --------------------
    #
    # Reproduces the general stale-checkout defect class, independent of any real anwisa history:
    # a "process script" whose own code changes on origin/main keeps answering with its OLD
    # logic, exits 0, and gives no sign anything is wrong, for as long as the checkout running
    # it has not pulled. This is what let the real incident (the old bootstrap status script, run right
    # after a fix merged, printing the exact answer that merge had just fixed) look like a
    # broken merge instead of a stale checkout.
    Write-Case "AC-1 negative proof: an unpulled checkout runs a process script's OLD logic and gives a confident, wrong answer"

    $originSrc = Join-Path $script:FixtureRoot "origin-src"
    New-Item -ItemType Directory -Force -Path $originSrc | Out-Null
    & git -C $originSrc init -q -b main 2>$null | Out-Null
    & git -C $originSrc config user.email "test@example.invalid" 2>$null | Out-Null
    & git -C $originSrc config user.name "Test" 2>$null | Out-Null

    # v1: the "old" process script - the exact shape of the incident (a confident answer that a
    # later fix changes, with no failure and no hint anything is stale).
    $fakeScriptRel = "fake-process-script.ps1"
    Set-Content -LiteralPath (Join-Path $originSrc $fakeScriptRel) `
        -Value '"{""next_action"":{""type"":""fix_tracker"",""detail"":""single flight is violated""}}"' -NoNewline
    & git -C $originSrc add -A 2>$null | Out-Null
    & git -C $originSrc commit -q -m "v1: fake process script" 2>$null | Out-Null

    $originBare = Join-Path $script:FixtureRoot "origin.git"
    & git clone --bare -q $originSrc $originBare 2>$null | Out-Null

    $checkout = Join-Path $script:FixtureRoot "checkout"
    & git clone -q $originBare $checkout 2>$null | Out-Null
    & git -C $checkout config user.email "test@example.invalid" 2>$null | Out-Null
    & git -C $checkout config user.name "Test" 2>$null | Out-Null

    # v2, on origin only: the "fix" - same shape as the real fix of the single-flight defect.
    # The checkout above never pulls this.
    Set-Content -LiteralPath (Join-Path $originSrc $fakeScriptRel) `
        -Value '"{""next_action"":{""type"":""idle"",""detail"":""nothing to do""}}"' -NoNewline
    & git -C $originSrc add -A 2>$null | Out-Null
    & git -C $originSrc commit -q -m "v2: fix the single-flight defect" 2>$null | Out-Null
    & git -C $originSrc push -q $originBare HEAD:refs/heads/main 2>$null | Out-Null

    $staleOutput = (& pwsh -NoProfile -File (Join-Path $checkout $fakeScriptRel) | Out-String).Trim()
    Test-Case "unpulled checkout still answers (exit code, not silence)" ($LASTEXITCODE -eq 0) "exit code $LASTEXITCODE"
    Test-Case "unpulled checkout gives the OLD, now-wrong answer" ($staleOutput -match 'fix_tracker') $staleOutput
    Test-Case "unpulled checkout does not mention the fix" ($staleOutput -notmatch 'idle') $staleOutput

    & git -C $checkout fetch origin --quiet 2>$null | Out-Null
    & git -C $checkout pull --ff-only -q 2>$null | Out-Null
    $freshOutput = (& pwsh -NoProfile -File (Join-Path $checkout $fakeScriptRel) | Out-String).Trim()
    Test-Case "the SAME path, after 'git pull --ff-only', gives the current answer" ($freshOutput -match 'idle') $freshOutput
}
finally {
    $ErrorActionPreference = $script:PrevEap
}

# --- AC-4: the shared self-check mechanism ---------------------------------------------------

Write-Case "a clean checkout exactly at origin/main's tip: Checked, BehindCount 0, no notice"
$info1 = Get-CheckoutFreshnessInfo -RepoPath $checkout
Test-Case "Checked" ($info1.Checked -eq $true) ($info1 | Out-String)
Test-Case "BehindCount 0" ($info1.BehindCount -eq 0) ($info1 | Out-String)
Test-Case "Branch is main" ($info1.Branch -eq "main") ($info1 | Out-String)
$notice1 = Get-NoticeText -RepoPath $checkout -ScriptName "fake-process-script.ps1"
Test-Case "no notice printed when up to date" ($notice1 -notmatch '!!') $notice1

$script:PrevEap = $ErrorActionPreference
$ErrorActionPreference = "Continue"
try {
    1..2 | ForEach-Object {
        Set-Content -LiteralPath (Join-Path $originSrc "extra-$_.txt") -Value "commit $_" -NoNewline
        & git -C $originSrc add -A 2>$null | Out-Null
        & git -C $originSrc commit -q -m "extra commit $_" 2>$null | Out-Null
    }
    & git -C $originSrc push -q $originBare HEAD:refs/heads/main 2>$null | Out-Null
    & git -C $checkout fetch origin --quiet 2>$null | Out-Null
}
finally {
    $ErrorActionPreference = $script:PrevEap
}

Write-Case "a checkout 2 commits behind origin/main is Checked with the right count"
$info2 = Get-CheckoutFreshnessInfo -RepoPath $checkout
Test-Case "Checked" ($info2.Checked -eq $true) ($info2 | Out-String)
Test-Case "BehindCount 2" ($info2.BehindCount -eq 2) ($info2 | Out-String)

Write-Case "Write-CheckoutFreshnessNotice prints a loud, named notice for that same checkout"
$notice2 = Get-NoticeText -RepoPath $checkout -ScriptName "fake-process-script.ps1"
Test-Case "loud marker" ($notice2 -match '!!') $notice2
Test-Case "names the script" ($notice2 -match 'fake-process-script\.ps1') $notice2
Test-Case "names the count" ($notice2 -match '2 commit\(s\) behind') $notice2
Test-Case "names the ref-staleness caveat honestly (no fetch here)" ($notice2 -match "git fetch") $notice2

Write-Case "scoped to branch 'main' only - a feature-branch checkout is silent even though it IS behind"
$featureCheckout = Join-Path $script:FixtureRoot "feature-checkout"
& git clone -q $originBare $featureCheckout 2>$null | Out-Null
& git -C $featureCheckout checkout -q -b feature/not-main 2>$null | Out-Null
# The clone above lands at origin/main's own tip (it was cloned AFTER the two extra commits
# were pushed at line 115), so origin/main and this new branch would start out level - not
# behind at all. Wind the branch itself back 2 commits so refs/remotes/origin/main (untouched
# by a local reset) is genuinely 2 commits ahead of HEAD, the same real gap $checkout carried
# above - the only difference left is which branch is checked out, which is the actual thing
# this case is testing.
& git -C $featureCheckout reset -q --hard HEAD~2 2>$null | Out-Null
$info3 = Get-CheckoutFreshnessInfo -RepoPath $featureCheckout
Test-Case "not Checked on a non-main branch, regardless of drift" ($info3.Checked -eq $false) ($info3 | Out-String)
Test-Case "BehindCount stays 0 (never read as confirmed up to date by a caller that skips Checked)" ($info3.BehindCount -eq 0) ($info3 | Out-String)
$notice3 = Get-NoticeText -RepoPath $featureCheckout -ScriptName "example-check.ps1"
Test-Case "no notice on a feature branch" ($notice3.Trim() -eq "") $notice3

Write-Case "pulling the main checkout back to the tip clears the notice"
& git -C $checkout pull --ff-only -q 2>$null | Out-Null
$info4 = Get-CheckoutFreshnessInfo -RepoPath $checkout
Test-Case "BehindCount back to 0" ($info4.BehindCount -eq 0) ($info4 | Out-String)
$notice4 = Get-NoticeText -RepoPath $checkout -ScriptName "fake-process-script.ps1"
Test-Case "no notice once caught up" ($notice4.Trim() -eq "") $notice4

# --- degenerate inputs: never a thrown error, always "not checked" --------------------------

Write-Case "a nonexistent path is not checked, never a crash"
$info5 = Get-CheckoutFreshnessInfo -RepoPath (Join-Path $script:FixtureRoot "does-not-exist")
Test-Case "not Checked" ($info5.Checked -eq $false) ($info5 | Out-String)

Write-Case "a directory with no .git at all is not checked, never a crash"
$noGitDir = Join-Path $script:FixtureRoot "no-git"
New-Item -ItemType Directory -Force -Path $noGitDir | Out-Null
$info6 = Get-CheckoutFreshnessInfo -RepoPath $noGitDir
Test-Case "not Checked" ($info6.Checked -eq $false) ($info6 | Out-String)

Write-Case "an empty -RepoPath is not checked, never a crash"
$info7 = Get-CheckoutFreshnessInfo -RepoPath ""
Test-Case "not Checked" ($info7.Checked -eq $false) ($info7 | Out-String)

Complete-Tests
