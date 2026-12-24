# Single source for the name pattern that marks a *.tests.ps1 file under scripts/tests as a
# TRANSIENT fixture: a scratch file some other test creates and deletes within its own test
# case's lifetime (crash-cleanup fixtures were the first case). A directory scan
# of scripts/tests racing a sibling process that is creating/deleting one of these mid-scan
# sees it appear and vanish - a stale-snapshot-vs-reality mismatch that desyncs a plan built
# from one scan against a batch run built from a later one.
# scripts/verify-staged.ps1 and every test that scans scripts/tests for "real", plannable
# *.tests.ps1 files must exclude names this file recognizes, or reproduce that race.
#
# The exclusion used to be the literal string "zzz-issue616-*", hardcoded in six
# places (scripts/verify-staged.ps1, and four scripts/tests/*.tests.ps1 files). Two problems
# with that: (1) any future transient fixture using a name outside that one literal silently
# reproduces that race in files it has nothing to do with - reproduced directly -
# and (2) the name pointed at the issue that first found it, which the protected property ("this file is
# transient scratch, not a real, plannable test") has nothing to do with specifically. Fixed
# the same way the same class of drift was already fixed
# elsewhere in this repo: one definition, sourced everywhere, "moves, not copies" - not a
# seventh hardcoded copy. The prefix itself is renamed here too (zzz-issue616- ->
# zzz-transient-) to name the property it protects instead of the issue that first found it;
# see scripts/tests/transient-fixture-single-source.tests.ps1 for the regression check that
# a copy of either the old or a new literal does not come back.
#
# Dot-sourced: . (Join-Path $repoRoot "scripts\lib\transient-fixture.ps1") - from
# scripts/verify-staged.ps1 directly, and from every scripts/tests/*.tests.ps1 file via
# _harness.ps1, which already sources this the same way it sources lib/platform.ps1.

# The prefix itself, not a full glob or regex: callers build whatever match shape they need
# from this one value - Get-ChildItem -Filter "$script:TransientFixturePrefix*.tests.ps1" for
# a directory scan, or Test-TransientFixtureName below for a single name already in hand.
$script:TransientFixturePrefix = "zzz-transient-"

function Test-TransientFixtureName {
    # True if $Name (a bare file name, not a full path) is a transient fixture name - i.e.
    # starts with the shared prefix above. Used to exclude these names from a "real,
    # plannable test files" listing (verify-staged.ps1's own plan, and the tests that check
    # it stays in sync with disk).
    param(
        [Parameter(Mandatory = $true)]
        [string]$Name
    )
    return $Name -like "$script:TransientFixturePrefix*"
}

function New-TransientFixtureName {
    # The ONE place that builds a real
    # transient fixture *name* (as opposed to Get-TransientFixtureFilter above, which builds
    # the directory-scan glob). An earlier change centralized the exclusion PREDICATE
    # (Test-TransientFixtureName / Get-TransientFixtureFilter), but every call site that
    # actually needs a fixture name still hand-concatenated
    # "${script:TransientFixturePrefix}<suffix>" itself - a caller that later typos or drops
    # the prefix silently creates a fixture outside the recognized pattern, reproducing
    # the plan-vs-disk race described at the top of this file with nothing to warn its author. Making the correct, recognized
    # name reachable only through this function (construction, not convention) closes that
    # gap the same way Test-TransientFixtureName/Get-TransientFixtureFilter already closed it
    # for the read side.
    #
    # $Suffix is caller-supplied and free-form (e.g. "crash-seq-<guid>.tests.ps1" or
    # "pass-par-<guid>.tests.ps1") - this function only guarantees the shared prefix is present
    # and correct, same empty/unset guard as Get-TransientFixtureFilter above (review
    # finding B1) so a bad variable name fails loud instead of silently producing an
    # unprefixed, unrecognized name.
    param(
        [Parameter(Mandatory = $true)]
        [string]$Suffix
    )
    if ([string]::IsNullOrEmpty($script:TransientFixturePrefix)) {
        throw "New-TransientFixtureName: `$script:TransientFixturePrefix is empty or unset - refusing to build a fixture name that would not be recognized as transient."
    }
    return "$script:TransientFixturePrefix$Suffix"
}

function Get-TransientFixtureFilter {
    # The Get-ChildItem -Filter glob for a directory scan that matches transient fixture
    # *.tests.ps1 files - for the two age-gated sweeps that Remove-Item what this matches
    # (run-tests-crash-cleanup.tests.ps1, verify-staged-batch-coverage-isolation.tests.ps1).
    #
    # Review round 1, finding B1: both sweeps used to build this filter by
    # interpolating $script:TransientFixturePrefix directly into a bare string
    # ("$script:TransientFixturePrefix*.tests.ps1"). If that variable is ever empty - a typo'd
    # name, a load-order bug, anything that leaves it unset - the interpolation silently
    # collapses to "*.tests.ps1", which matches every real test file under scripts/tests, and
    # the sweep then deletes every one of them that is older than its age cutoff. There is no
    # Set-StrictMode under scripts/, so a bad variable name produces an empty string, not an
    # error. This function is the one place that builds the filter, and it throws rather than
    # returning a degraded pattern, so an empty prefix is a loud failure at the call site
    # instead of a silent mass deletion.
    if ([string]::IsNullOrEmpty($script:TransientFixturePrefix)) {
        throw "Get-TransientFixtureFilter: `$script:TransientFixturePrefix is empty or unset - refusing to build a directory filter that would match every *.tests.ps1 file."
    }
    return "$script:TransientFixturePrefix*.tests.ps1"
}
