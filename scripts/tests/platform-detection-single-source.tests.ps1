# The tri-state "$IsWindows is null on Windows PowerShell
# 5.1, only ever runs on Windows" check had drifted into a FOURTH inline copy (fixture-hook.ps1
# x2, proc.ps1 x2) beside its canonical home, Test-IsWindowsPlatform in scripts/lib/platform.ps1
# - the same class of drift already seen for Resolve-GhExe (26 copies) and for
# Set-GhOutputEncoding (a re-duplication AFTER a consolidation). All four were folded back
# into Test-IsWindowsPlatform; this file is AC-4's answer to "is there a check
# that a copy does not come back a fifth time" - modeled directly on
# scripts/tests/gh-output-encoding-single-source.tests.ps1, the same shape built for
# the exact same class of regression, one function earlier.
#
# What this checks, narrowly: the raw tri-state expression - `$IsWindows` compared against
# `$null` with an `-or $IsWindows`, in either operand order (`$null -eq $IsWindows -or
# $IsWindows` and its `-not (...)` negation both use the same core comparison) - does not appear
# as literal PowerShell CODE anywhere under scripts/ except inside
# scripts/lib/platform.ps1's own Test-IsWindowsPlatform. The pattern matches the comparison
# itself, not a prose mention: a comment explaining WHY platform.ps1 does this (several already
# exist, deliberately, e.g. this file's own header above) would still not match, because the
# regex requires the actual PowerShell operators `-eq` and `-or`, not just the words "IsWindows"
# and "null" nearby.
#
# Deliberately narrower than "must call Test-IsWindowsPlatform everywhere": a file testing
# platform.ps1 itself, or a file that legitimately reads $IsWindows for some OTHER purpose (not
# this specific null-or-true comparison), is not this test's concern - only the exact
# reconstructed comparison is.

. "$PSScriptRoot\_harness.ps1"

Write-Case 'the null-or-true $IsWindows comparison exists in exactly one place under scripts/'

$scriptsRoot = Join-Path $script:RepoRoot "scripts"
$psFiles = @(Get-TrackedFiles -RepoRoot $script:RepoRoot -ScopeRelative "scripts" -Filter "*.ps1")

# Both operand orders count as the same copy - PowerShell does not care which side of `-eq`
# `$null` is on, and neither should this check.
$copyPattern = '(?:\$null\s*-eq\s*\$IsWindows\s*-or\s*\$IsWindows|\$IsWindows\s*-or\s*\$null\s*-eq\s*\$IsWindows)'

$copyHolders = @($psFiles | Where-Object {
    # TOCTOU, same class as gh-output-encoding-single-source.tests.ps1's own fix:
    # $psFiles is a single Get-TrackedFiles (`git ls-files`) snapshot taken above; a sibling
    # *.tests.ps1 run in the same parallel batch can create-then-delete a real
    # zzz-issue616-*.tests.ps1 file directly under scripts/tests/ between that snapshot and this
    # Get-Content call - untracked, so it never entered this snapshot, but the
    # same guard also covers a tracked file deleted mid-run by some other process.
    # Silently exclude a file that vanished mid-scan rather than fail the whole test on it.
    try {
        (Get-Content -LiteralPath $_.FullName -Raw) -match $copyPattern
    }
    catch [System.Management.Automation.ItemNotFoundException] {
        $false
    }
})
$copyRelPaths = @($copyHolders | ForEach-Object { $_.FullName.Substring($scriptsRoot.Length + 1).Replace('\', '/') })

Test-Case "exactly one file under scripts/ contains the raw tri-state comparison" (
    $copyHolders.Count -eq 1
) "found $($copyHolders.Count) file(s) with the raw comparison: $($copyRelPaths -join ', ') - expected exactly lib/platform.ps1 (a re-inlined copy elsewhere is the regression this test exists to catch)"

if ($copyHolders.Count -ge 1) {
    Test-Case "the one occurrence lives in scripts/lib/platform.ps1" (
        $copyRelPaths -contains "lib/platform.ps1"
    ) "occurrence(s) found at: $($copyRelPaths -join ', ') - none of them is lib/platform.ps1, the canonical home"
}

Complete-Tests
