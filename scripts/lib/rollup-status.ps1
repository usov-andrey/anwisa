# Shared PR `statusCheckRollup` redness test.
#
# `Test-RollupEntryIsRed`/`Get-RollupEntryTimestamp` started as scripts/pr-overlap-unstick-check.ps1's
# own `Test-PrOverlapIsRed`/`Get-PrOverlapEntryTimestamp`, hardcoded to the single
# job name 'pr-overlap'. The identical allowlist-not-blocklist logic - same
# `statusCheckRollup` shape, same reduce-to-newest-check-run reasoning (a fully green head can
# still carry a permanent CANCELLED check-run entry from an earlier concurrency-group kill) - was
# needed for TWO new scripts (scripts/pr-run-dup-unstick-check.ps1,
# scripts/pr-stale-base-unstick-check.ps1), each watching several job names, not one. A first draft
# duplicated the two functions into both new files; scripts/function-duplication-check.ps1 caught
# it as new debt, and this file is the fix - same "moves, not copies" rule
# scripts/lib/gh.ps1's own header already states for the identical class of drift. `-JobName`
# replaces `-Context`'s hardcoded 'pr-overlap' literal so the same function serves any job name a
# caller passes.
#
# scripts/pr-overlap-unstick-check.ps1 itself is NOT migrated to call this file - it predates it,
# already has its own passing, independently-reviewed test coverage (a long history of
# fixture-driven hardening), and gate-canon.md Rule 2 ("migration by displacement, not
# big-bang") only asks the NEXT wiring defect found in a gate to move into the framework, not a
# retroactive rewrite of a gate that is not itself broken. Its own copy stays as-is.
#
# Dot-sourced: . "$PSScriptRoot/lib/rollup-status.ps1"

# GitHub's own non-blocking values for a classic commit-status `state` / check-run `conclusion` -
# everything else is red by construction (a blocklist only recognizes the failure shapes someone
# already wrote down; a future GitHub conclusion this repo has not met yet would repeat that exact
# silent-OK bug under a blocklist, never under this allowlist).
$script:RollupNonBlockingStates = @('SUCCESS', 'PENDING')
$script:RollupNonBlockingConclusions = @('success', 'neutral', 'skipped')

# `completedAt` when a check-run has finished; `startedAt` for one GitHub has not completed yet;
# `[datetime]::MinValue` when a fixture supplies neither.
#
# For a check-run that is still QUEUED/IN_PROGRESS, `gh pr list
# --json statusCheckRollup` does NOT emit `null` for `completedAt` - it emits Go's zero-time
# sentinel "0001-01-01T00:00:00Z". Read literally, that sorted every in-flight entry OLDEST, behind
# the completed (cancelled) entry it had just superseded, so the newest-entry reduce below called
# a re-queued head red. A `completedAt` in year 1 is therefore "not completed yet": `startedAt`
# decides for it.
function Get-RollupEntryTimestamp($Entry) {
    if (($Entry.PSObject.Properties.Name -contains 'completedAt') -and $Entry.completedAt) {
        $completed = [datetime]$Entry.completedAt
        if ($completed.Year -gt 1) { return $completed }
    }
    if (($Entry.PSObject.Properties.Name -contains 'startedAt') -and $Entry.startedAt) {
        return [datetime]$Entry.startedAt
    }
    return [datetime]::MinValue
}

# True when $Name's live rollup entry is currently red - status OR check-run, `statusCheckRollup`
# mixes both shapes (a real Actions job mints a check-run on every run, not only a classic
# status). When several check-run entries share this name (GitHub never
# drops old ones, unlike the classic-status entry it collapses to one per context), only the
# NEWEST one (by Get-RollupEntryTimestamp) decides - a historical cancelled/timed-out entry must
# not poison a head that has since gone green.
#
# An entry entirely missing for $Name returns $false (NOT red) here - this is the one place this
# shared copy deliberately differs from scripts/pr-overlap-unstick-check.ps1's own rule (which
# treats a totally-missing 'pr-overlap' entry as red, because that ONE job is always expected to
# run). Both callers of this file watch several job names at once, several
# of which legitimately never run on a given PR (e.g. `review-required`'s own path-scoped skip) -
# reading every merely-absent entry as red would fire each caller's own follow-up
# `gh api` lookup for the ordinary, ubiquitous case, not the stuck one. Each caller's own header
# documents this choice against its own use, not repeated per call site here.
function Test-RollupEntryIsRed($StatusCheckRollup, [string]$Name) {
    $entries = @(Get-RollupEntriesForName $StatusCheckRollup $Name)
    if ($entries.Count -eq 0) { return $false }

    foreach ($entry in $entries) {
        if (($entry.PSObject.Properties.Name -contains 'state') -and
            (-not [string]::IsNullOrEmpty($entry.state)) -and
            ($entry.state -notin $script:RollupNonBlockingStates)) {
            return $true
        }
    }

    $newest = Get-RollupNewestCheckRun $StatusCheckRollup $Name
    if ($null -ne $newest) {
        $conclusion = if ($newest.PSObject.Properties.Name -contains 'conclusion') { $newest.conclusion } else { $null }
        if ((-not [string]::IsNullOrEmpty($conclusion)) -and
            ($conclusion -notin $script:RollupNonBlockingConclusions)) {
            return $true
        }
    }

    return $false
}

# Every rollup entry for $Name, whichever shape - classic status (`context`) or check-run (`name`).
function Get-RollupEntriesForName($StatusCheckRollup, [string]$Name) {
    return @($StatusCheckRollup | Where-Object {
            (($_.PSObject.Properties.Name -contains 'context') -and $_.context -eq $Name) -or
            (($_.PSObject.Properties.Name -contains 'name') -and $_.name -eq $Name)
        })
}

# The NEWEST check-run entry for $Name (by Get-RollupEntryTimestamp), or $null when $Name has no
# check-run entry at all. A check-run entry is one carrying `conclusion` or `status` - GitHub keeps
# every historical check-run of a head, so the newest one alone says what the head is doing now.
# This select-then-reduce used to be re-typed inside each
# caller; it lives here once so a fix like the year-1 sentinel above reaches every caller.
function Get-RollupNewestCheckRun($StatusCheckRollup, [string]$Name) {
    $checkRuns = @(Get-RollupEntriesForName $StatusCheckRollup $Name | Where-Object {
            ($_.PSObject.Properties.Name -contains 'conclusion') -or ($_.PSObject.Properties.Name -contains 'status')
        })
    if ($checkRuns.Count -eq 0) { return $null }
    return ($checkRuns | Sort-Object { Get-RollupEntryTimestamp $_ } -Descending | Select-Object -First 1)
}

# A cancelled Actions check-run is distinct from a red status context: GitHub exposes
# cancellation only as a check-run conclusion, so classic contexts are intentionally ignored.
function Test-RollupEntryIsCancelled($StatusCheckRollup, [string]$Name) {
    $entries = @($StatusCheckRollup | Where-Object {
            ($_.PSObject.Properties.Name -contains 'name') -and $_.name -eq $Name -and
            ($_.PSObject.Properties.Name -contains 'conclusion')
        })
    if ($entries.Count -eq 0) { return $false }
    $newest = $entries | Sort-Object { Get-RollupEntryTimestamp $_ } -Descending | Select-Object -First 1
    return $newest.conclusion -eq 'cancelled'
}
