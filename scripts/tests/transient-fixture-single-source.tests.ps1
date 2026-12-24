# The transient-fixture name-exclusion pattern used to be the
# literal string "zzz-issue616-*", hardcoded in six places (scripts/verify-staged.ps1 and four
# scripts/tests/*.tests.ps1 files) - a future test naming its own transient fixture anything
# else silently reproduced the plan-vs-disk race (see scripts/lib/transient-fixture.ps1) in files
# it had nothing to do with (reproduced directly). Modeled directly on
# scripts/tests/gh-output-encoding-single-source.tests.ps1 - the same shape built
# for the exact same class of regression, one shared value earlier.
#
# What this checks, narrowly: neither the OLD literal ("zzz-issue616-") nor a re-inlined copy
# of the CURRENT one ("zzz-transient-") appears as a PowerShell string literal anywhere under
# scripts/ except inside scripts/lib/transient-fixture.ps1's own single definition of
# $script:TransientFixturePrefix. The old-literal check exists so a reverted or hand-merged
# copy of the old code is caught the same way a re-inlined copy of the new one would be -
# both are the same regression, just at different points in time.
#
# Deliberately narrower than "must call Test-TransientFixtureName everywhere": a file that
# legitimately needs the prefix VALUE (Get-ChildItem -Filter, a generated fixture name) reads
# it from $script:TransientFixturePrefix, sourced from the one definition - this test does not
# care how a caller uses the shared value, only that no second literal copy of either name
# exists to drift from it.

. "$PSScriptRoot\_harness.ps1"

Write-Case "the transient-fixture name prefix has exactly one literal definition under scripts/"

$scriptsRoot = Join-Path $script:RepoRoot "scripts"
$psFiles = @(Get-TrackedFiles -RepoRoot $script:RepoRoot -ScopeRelative "scripts" -Filter "*.ps1")

$canonicalRelPath = "lib/transient-fixture.ps1"
$definitionPattern = '(?m)^\$script:TransientFixturePrefix\s*='

$definers = @($psFiles | Where-Object {
    # TOCTOU, same class as gh-output-encoding-single-source.tests.ps1's own fix:
    # $psFiles is a single Get-TrackedFiles (`git ls-files`) snapshot taken above; a sibling
    # *.tests.ps1 run in the same parallel batch can create-then-delete a real
    # zzz-issue616-*.tests.ps1 (or zzz-transient-*.tests.ps1) file directly under
    # scripts/tests/ between that snapshot and this Get-Content call - untracked, so it never
    # entered this snapshot, but the same guard also covers a tracked file
    # deleted mid-run by some other process. Silently exclude a file that vanished mid-scan
    # rather than fail the whole test on it.
    try {
        (Get-Content -LiteralPath $_.FullName -Raw) -match $definitionPattern
    }
    catch [System.Management.Automation.ItemNotFoundException] {
        $false
    }
})
$definerRelPaths = @($definers | ForEach-Object { $_.FullName.Substring($scriptsRoot.Length + 1).Replace('\', '/') })

Test-Case "exactly one file under scripts/ defines `$script:TransientFixturePrefix" (
    $definers.Count -eq 1
) "found $($definers.Count) definition(s): $($definerRelPaths -join ', ') - expected exactly $canonicalRelPath (a re-duplicated copy elsewhere is the regression this test exists to catch)"

if ($definers.Count -ge 1) {
    Test-Case "the one definition lives in scripts/$canonicalRelPath" (
        $definerRelPaths -contains $canonicalRelPath
    ) "definition(s) found at: $($definerRelPaths -join ', ') - none of them is $canonicalRelPath, the canonical home"
}

# Second half: no file other than the canonical one embeds either the retired literal
# (zzz-issue616-) or a re-inlined copy of the current one (zzz-transient-) as a quoted string.
# This file itself is excluded alongside the canonical one: its own header above discusses
# both names in quoted prose for documentation, which would otherwise self-match and fail this
# test against itself - the exclusion is by path, not by weakening the pattern, so a REAL
# re-inlined copy anywhere else still gets caught.
# Not anchored to "right after a quote": a bare '[''"]' prefix let a copy slip through inside
# e.g. -notlike "*zzz-transient-*" or a here-string, where the name is not the first thing
# after the opening quote (review round 1, finding N3). A negative lookbehind for a word
# character or hyphen catches the name wherever it appears as a standalone token, while still
# not matching it as a substring of some unrelated longer identifier.
$copyPattern = '(?<![\w-])(zzz-issue616-|zzz-transient-)'
$selfRelPath = "tests/transient-fixture-single-source.tests.ps1"
$copyHolders = @($psFiles | Where-Object {
        $relPath = $_.FullName.Substring($scriptsRoot.Length + 1).Replace('\', '/')
        if ($relPath -eq $canonicalRelPath -or $relPath -eq $selfRelPath) {
            return $false
        }
        # Documentation may quote the old/current name while explaining the invariant; only
        # executable PowerShell lines are candidates for a re-inlined string literal. Keeping
        # the negative-lookbehind pattern above means embedded copies in code (including
        # -notlike and here-string content) still remain visible to this check.
        # TOCTOU: $psFiles is the same Get-TrackedFiles (`git ls-files`) snapshot
        # reused from the first half above - a sibling *.tests.ps1's real, transient
        # zzz-issue616-*.tests.ps1 fixture is untracked, so it never entered this snapshot;
        # a tracked file vanishing mid-scan is still guarded the same way.
        try {
            ((Get-Content -LiteralPath $_.FullName) | Where-Object {
                $_.TrimStart() -notlike '#*'
            }) -join "`n" -match $copyPattern
        }
        catch [System.Management.Automation.ItemNotFoundException] {
            $false
        }
    })
$copyRelPaths = @($copyHolders | ForEach-Object { $_.FullName.Substring($scriptsRoot.Length + 1).Replace('\', '/') })

Test-Case "no file other than $canonicalRelPath embeds the transient-fixture prefix as a raw string literal" (
    $copyHolders.Count -eq 0
) "found a re-inlined copy in: $($copyRelPaths -join ', ') - expected every caller to read `$script:TransientFixturePrefix (or call Test-TransientFixtureName) instead of hardcoding the name again (this is exactly how the old zzz-issue616- literal spread to six places)"

# Review round 1, finding B1: the two age-gated sweeps (run-tests-crash-cleanup.tests.ps1,
# verify-staged-batch-coverage-isolation.tests.ps1) used to build their Get-ChildItem -Filter
# by interpolating $script:TransientFixturePrefix directly into a bare string. An empty/unset
# prefix silently collapsed that interpolation to "*.tests.ps1" - matching, and then deleting,
# every real test file in scripts/tests. Get-TransientFixtureFilter is the fix: it throws
# instead of returning a degraded filter. Pin both directions here so a future edit that
# removes the guard, or reintroduces a bare interpolation elsewhere, reddens this file.
Write-Case "review B1: an empty/unset prefix must not turn the sweep filter into `"*.tests.ps1`""

$originalPrefix = $script:TransientFixturePrefix
try {
    $script:TransientFixturePrefix = ""
    $threw = $false
    $filterOnEmpty = $null
    try {
        $filterOnEmpty = Get-TransientFixtureFilter
    } catch {
        $threw = $true
    }
    Test-Case "Get-TransientFixtureFilter throws rather than returning a filter on an empty prefix" (
        $threw
    ) "expected a throw with `$script:TransientFixturePrefix = `"`" - got filter `"$filterOnEmpty`" instead, which Get-ChildItem -Filter would read as `"*.tests.ps1`" (matches every real test file)"
} finally {
    $script:TransientFixturePrefix = $originalPrefix
}

Test-Case "Get-TransientFixtureFilter returns the expected glob once the prefix is restored" (
    (Get-TransientFixtureFilter) -eq "$originalPrefix*.tests.ps1"
) "expected `"$originalPrefix*.tests.ps1`", got `"$(Get-TransientFixtureFilter)`" - restoring `$script:TransientFixturePrefix after the empty-prefix case above should return normal behavior"

# New-TransientFixtureName is the one place
# that builds a real fixture NAME (as opposed to Get-TransientFixtureFilter's directory-scan
# glob, pinned above). Same empty/unset-prefix guard, same reason: a caller that silently gets
# an unprefixed name would create a fixture outside the recognized pattern, reproducing the
# plan-vs-disk race with nothing to warn its author.
Write-Case "New-TransientFixtureName builds a correctly-prefixed, recognized name"

Test-Case "New-TransientFixtureName prepends the shared prefix to the caller's suffix" (
    (New-TransientFixtureName "crash-seq-abc123.tests.ps1") -eq "${script:TransientFixturePrefix}crash-seq-abc123.tests.ps1"
) "expected `"${script:TransientFixturePrefix}crash-seq-abc123.tests.ps1`", got `"$(New-TransientFixtureName 'crash-seq-abc123.tests.ps1')`""

Test-Case "a name built by New-TransientFixtureName is itself recognized by Test-TransientFixtureName" (
    Test-TransientFixtureName (New-TransientFixtureName "crash-seq-abc123.tests.ps1")
) "New-TransientFixtureName's own output should always satisfy Test-TransientFixtureName - if it does not, the two functions have drifted apart"

$originalPrefixForName = $script:TransientFixturePrefix
try {
    $script:TransientFixturePrefix = ""
    $threwForName = $false
    $nameOnEmpty = $null
    try {
        $nameOnEmpty = New-TransientFixtureName "crash-seq-abc123.tests.ps1"
    } catch {
        $threwForName = $true
    }
    Test-Case "New-TransientFixtureName throws rather than returning an unprefixed name on an empty prefix" (
        $threwForName
    ) "expected a throw with `$script:TransientFixturePrefix = `"`" - got name `"$nameOnEmpty`" instead, which would not be recognized as transient by Test-TransientFixtureName"
} finally {
    $script:TransientFixturePrefix = $originalPrefixForName
}

Complete-Tests
