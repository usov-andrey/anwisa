# Regression for _harness.ps1's New-DirectoryWithRetry.
#
# Context: local-ci-run.tests.ps1 and main-checkout-drift-check.tests.ps1 both failed with (Historical: tag anwisa-2.x-final.)
# "Could not find a part of the path" under extremely heavy parallel load on this machine
# (an independent review: a full verify.ps1 -SkipInfraTests:$false run alongside roughly
# 85 concurrent pwsh.exe processes, swept-dead-pid=26 in the same run), then both re-ran fully
# green in isolation seconds later - transient filesystem contention under load, not a logic
# bug. The fix wraps every `New-Item -ItemType Directory -Force` call those two files make for
# their own scratch/fixture roots in a bounded retry (New-DirectoryWithRetry, _harness.ps1),
# the same shape Reset-Locks already uses for removal contention in this same file.
#
# This file proves New-DirectoryWithRetry itself, independent of either fixed caller:
#   - the happy path (real New-Item, default -Action) still creates a directory, including a
#     parent chain that does not exist yet - nothing about ordinary usage changed;
#   - a fake -Action that ALWAYS fails exhausts every attempt and throws a clear error naming
#     the path and the failure, rather than looping forever or failing silently - proves the
#     loop has a bound and reports its own exhaustion;
#   - a fake -Action that fails on its first two calls and only succeeds on the third DOES
#     eventually return normally, having been called exactly three times - direct, deterministic
#     proof of the retry behaviour itself (this is the actual bug fix: the real New-Item call
#     behaves exactly like this shape under transient contention, succeeding a beat after an
#     immediate failure). A real transient filesystem race is not reproducible on demand from
#     inside a regression test - it needs the genuine heavy concurrent load this issue is about
#     - so the injected -Action stands in for "New-Item, but on the Nth call instead of the
#     first", which is the only thing this function's own retry loop is responsible for.

. "$PSScriptRoot\_harness.ps1"

$script:RetryFixtureRoot = Join-Path $script:LockRoot "harness-directory-retry-scratch"
New-Item -ItemType Directory -Force -Path $script:RetryFixtureRoot | Out-Null

Write-Case "happy path: the real New-Item action creates the target directory, including a multi-segment parent chain that does not exist yet"

$happyTarget = Join-Path $script:RetryFixtureRoot "a\b\c"
New-DirectoryWithRetry -Path $happyTarget
Test-Case "directory now exists" (Test-Path -LiteralPath $happyTarget -PathType Container) "target: $happyTarget"

Write-Case "an action that ALWAYS fails exhausts every attempt and throws a clear error, never hangs and never silently succeeds"

$script:AlwaysFailCalls = 0
$alwaysFailAction = {
    param($p)
    $script:AlwaysFailCalls++
    throw "simulated permanent failure #$script:AlwaysFailCalls for $p"
}

$threw = $false
$errorMessage = ""
$alwaysFailTarget = Join-Path $script:RetryFixtureRoot "always-fails"
try {
    New-DirectoryWithRetry -Path $alwaysFailTarget -MaxAttempts 4 -DelayMilliseconds 10 -Action $alwaysFailAction
}
catch {
    $threw = $true
    $errorMessage = $_.Exception.Message
}
Test-Case "threw after exhausting attempts" $threw "no exception was raised for an always-failing action"
Test-Case "error names the target path" ($errorMessage -match [regex]::Escape($alwaysFailTarget)) "message: $errorMessage"
Test-Case "the action was actually retried MaxAttempts (4) times, not just called once" ($script:AlwaysFailCalls -eq 4) "calls: $script:AlwaysFailCalls"

Write-Case "an action that fails on its first two calls and succeeds on the third DOES eventually return normally - proves the retry itself, not just the happy path"

$script:FlakyCalls = 0
$flakyTarget = Join-Path $script:RetryFixtureRoot "flaky\nested"
$flakyAction = {
    param($p)
    $script:FlakyCalls++
    if ($script:FlakyCalls -lt 3) { throw "simulated transient failure #$script:FlakyCalls for $p" }
    New-Item -ItemType Directory -Force -Path $p -ErrorAction Stop | Out-Null
}

$flakyThrew = $false
try {
    New-DirectoryWithRetry -Path $flakyTarget -MaxAttempts 10 -DelayMilliseconds 10 -Action $flakyAction
}
catch {
    $flakyThrew = $true
}
Test-Case "did not throw (the retry absorbed the first two failures)" (-not $flakyThrew) "an exception escaped despite the third call succeeding"
Test-Case "directory exists after the retry" (Test-Path -LiteralPath $flakyTarget -PathType Container) "target: $flakyTarget"
Test-Case "the action was called exactly 3 times (2 failures + the succeeding call), not more" ($script:FlakyCalls -eq 3) "calls: $script:FlakyCalls"

Complete-Tests
