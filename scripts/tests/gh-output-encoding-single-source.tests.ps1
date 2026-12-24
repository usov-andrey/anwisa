# `Set-GhOutputEncoding` re-duplicated into three local copies
# (defect-triage-check.ps1, pr-size-check.ps1, worklog-existence-check.ps1) after an earlier (Historical: tag anwisa-2.x-final.)
# consolidation - the exact class of drift that consolidation was fixing (11 copies collapsed
# into scripts/lib/proc.ps1). The consolidation did not add a machine check that the
# collapse stays collapsed; this file is that check, so the class does not come back a fourth
# time by hand. The single definition later moved again, out of proc.ps1's three-domain
# grab bag into its own cohesive scripts/lib/gh-encoding.ps1 - this test's canonical-home
# assertion below was updated to match, same protection either way.
#
# What this checks, narrowly: `function Set-GhOutputEncoding` is defined in exactly one file
# under scripts/ - scripts/lib/gh-encoding.ps1. The regex is anchored to the start of a line
# (`(?m)^function\s+Set-GhOutputEncoding\b`) so a prose mention of the function name - in a
# comment, a header, or this very file's own explanation above - can never be mistaken for a
# real definition; only an actual `function Set-GhOutputEncoding ...` declaration matches.
# Scoped to scripts/ only: worktrees living under .claude/worktrees/ are sibling directories
# checked out at other commits/branches, not part of this repo's own scripts/ tree, so they
# cannot pollute this scan.

. "$PSScriptRoot\_harness.ps1"

Write-Case "Set-GhOutputEncoding has exactly one definition under scripts/"

$scriptsRoot = Join-Path $script:RepoRoot "scripts"
$psFiles = @(Get-TrackedFiles -RepoRoot $script:RepoRoot -ScopeRelative "scripts" -Filter "*.ps1")

$definitionPattern = '(?m)^function\s+Set-GhOutputEncoding\b'

$definers = @($psFiles | Where-Object {
    # TOCTOU: $psFiles is a single Get-TrackedFiles (`git ls-files`) snapshot taken
    # above; a sibling *.tests.ps1 run in the same parallel batch (run-tests-crash-cleanup.tests.ps1,
    # run-tests-crash-cleanup-sweep-isolation.tests.ps1, verify-staged.tests.ps1,
    # verify-staged-batch-coverage-isolation.tests.ps1 - real, non-isolated fixtures by design,
    # see their own headers) can create-then-delete a real zzz-issue616-*.tests.ps1 file
    # directly under scripts/tests/ between that snapshot and this Get-Content call - untracked,
    # so it never entered this snapshot at all, but a TRACKED file could still be
    # deleted mid-run by some other process, and the same guard covers that case too. A file
    # that existed only in the snapshot is not a definer of anything - it is silently excluded,
    # not a test failure, the same way a file that never existed at all would be.
    try {
        (Get-Content -LiteralPath $_.FullName -Raw) -match $definitionPattern
    }
    catch [System.Management.Automation.ItemNotFoundException] {
        $false
    }
})
$definerRelPaths = @($definers | ForEach-Object { $_.FullName.Substring($scriptsRoot.Length + 1).Replace('\', '/') })

Test-Case "exactly one file under scripts/ defines Set-GhOutputEncoding" (
    $definers.Count -eq 1
) "found $($definers.Count) definition(s): $($definerRelPaths -join ', ') - expected exactly lib/gh-encoding.ps1 (a re-duplicated copy elsewhere is the regression this test exists to catch)"

if ($definers.Count -ge 1) {
    Test-Case "the one definition lives in scripts/lib/gh-encoding.ps1" (
        $definerRelPaths -contains "lib/gh-encoding.ps1"
    ) "definition(s) found at: $($definerRelPaths -join ', ') - none of them is lib/gh-encoding.ps1, the canonical home"
}

Complete-Tests
