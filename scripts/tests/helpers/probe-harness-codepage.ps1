# Standalone probe run as an isolated CHILD PROCESS by
# scripts/tests/harness-codepage.tests.ps1. Restores the coverage lost
# when scripts/tests/pr-hygiene.tests.ps1's codepage block was deleted
# together with its own helper, probe-workflow-step-under-codepage.ps1 - the only check that
# proved _harness.ps1's OWN top-of-file call to Set-GhOutputEncoding (scripts/lib/proc.ps1)
# decodes correctly under a non-UTF-8 console.
#
# The CALLER sets THIS process's own [Console]::OutputEncoding to a legacy codepage (866/437)
# BEFORE this script starts running - simulating a host whose console never defaults to UTF-8
# (the original symptom), the same model the deleted
# probe-workflow-step-under-codepage.ps1 used before it for _harness.ps1's call site.
#
# This script then sources the REAL test harness (_harness.ps1), which is where
# Set-GhOutputEncoding actually runs under test - exactly as every real *.tests.ps1 file
# triggers it on load, at that file's own top of file (before this script does anything else).
# Only THEN does it capture a real native process's UTF-8 stdout: `git show` on a throwaway
# fixture repo the caller builds (not this project's own commit history, which the i18n gate
# keeps translating to English, so any real Cyrillic commit content here would
# be a moving target). Asserting on THIS script's own output proves the fix runs and works from
# _harness.ps1's own call site, not merely that a legacy codepage can be forced somewhere.
param(
    [Parameter(Mandatory)][string]$FixtureRepoDir,
    [Parameter(Mandatory)][string]$Commit,
    [Parameter(Mandatory)][string]$RelPath
)
$ErrorActionPreference = "Stop"

. (Join-Path $PSScriptRoot "..\_harness.ps1")

try {
    # 2>$null, not 2>&1: under this process's own $ErrorActionPreference = "Stop" (just set by
    # _harness.ps1), merging stderr into the captured stream turns a normal informational git
    # line into a terminating NativeCommandError (documented throughout this repo, e.g.
    # stale-review-check.tests.ps1's New-GitRepo comment). Nothing here needs git's stderr text.
    $rawLines = & git -C $FixtureRepoDir show "$($Commit):$RelPath" 2>$null
    if (-not $rawLines) { throw "git show $($Commit):$RelPath returned empty" }
    Write-Output ($rawLines -join "`n")
}
finally {
    # This probe dot-sources _harness.ps1 above purely to exercise its Set-GhOutputEncoding
    # call, and never calls Complete-Tests - so nothing removes the canary file _harness.ps1
    # writes on every dot-source (measured 41->42 canary files per full verify.ps1 run, 42->44
    # for harness-codepage.tests.ps1 alone). This probe is a GRANDCHILD of run-tests.ps1
    # (harness-codepage.tests.ps1 spawns it via Start-Child), invisible to both cleanup paths that exist: Complete-Tests, which this file never calls,
    # and run-tests.ps1's own sweep, which only reads the canary of its DIRECT child
    # (harness-codepage.tests.ps1's PID), not a grandchild's. Removed here instead - the only
    # place that knows this exact canary exists - in `finally` so it happens even if the git
    # capture above throws.
    Remove-Item -LiteralPath $script:LockRootCanaryPath -Force -ErrorAction SilentlyContinue
}
