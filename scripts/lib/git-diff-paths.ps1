# Shared rename-aware parsing of `git diff --name-status -M` output, for both path->guard
# narrowing implementations.
#
# Why this exists: an earlier fix covered one instance of the same defect
# (scripts/lib/verify-scope.ps1) - `git diff --name-only`, even with `-M` passed alongside it,
# reports ONLY the new name of a renamed file (`git mv pr-gates.yml pr-gates2.yml` then
# `git diff --name-only -M` prints just "pr-gates2.yml" - reproduced against a throwaway repo
# while writing that fix). The question whether the two path->guard implementations,
# scripts/lib/verify-scope.ps1 and .githooks/pre-push, agree was closed as moot once the bash
# one was deleted - but scripts/verify-incremental.ps1's own Get-ChangedPaths was a SECOND
# PowerShell implementation of the same decision, still alive, still using bare `--name-only`,
# and so still carrying the same defect class independently. Reproduced live: with rename
# detection on (this repository's git default), `git diff --name-only <base> -- scripts/` after
# a `git mv` inside scripts/ prints only the new path - the renamed-FROM path silently drops out
# of the seed set verify-incremental.ps1 feeds to Get-IncrementalTestSelection's
# content-reference match, the same failure already fixed in the other caller.
#
# This file is the one decision both callers share: they now parse the SAME `--name-status -M`
# line shape through this one function, instead of each hand-rolling its own
# rename handling (or, verify-incremental.ps1's case before this fix, having none at all). A
# future third caller gets rename-safety by calling this function, not by re-deriving the R/C
# line format again.
#
# Pure parsing, no git invocation of its own: callers already differ in which git command
# produces the diff (verify-scope.ps1 diffs two commits; verify-incremental.ps1 diffs a ref
# against the current working tree, scoped to a pathspec) - that decision stays with the caller,
# only the line-shape parsing is shared.

function Get-RenameAwareChangedPaths {
    param(
        # Not [Parameter(Mandatory = $true)]: PowerShell's implicit binder validation on a
        # mandatory [string[]] rejects ANY blank element in the array outright ("Cannot bind
        # argument ... because it is an empty string") before this function's own body - which
        # does its own, deliberate `if (-not $line) { continue }` skip below - ever runs. Real
        # `git diff --name-status` output routinely carries a blank line (the child process
        # capture from Get-GitOutput/`2>&1` does not strip one), so a caller passing that
        # straight through would throw on the empty-string element instead of the line being
        # harmlessly skipped. [AllowNull()]/[AllowEmptyString()] apply to the parameter as a
        # whole, not to individual array elements, so they do not fix this - dropping Mandatory
        # (and defaulting to an empty array) is what actually does; the function still requires a
        # real array via ordinary usage, $NameStatusLines is never meaningfully "optional".
        [string[]]$NameStatusLines = @()
    )

    $result = [System.Collections.Generic.List[string]]::new()
    foreach ($line in $NameStatusLines) {
        if (-not $line) { continue }
        $parts = $line -split "`t"
        $status = $parts[0]
        if ($status -match '^[RC]' -and $parts.Count -ge 3) {
            # Rename ("R###") or copy ("C###"): parts[1] is the old path, parts[2] the new one -
            # both are real paths this diff is about, so both become seeds. Losing the old name
            # is exactly the defect above: a guard that names the pre-rename path in its own
            # text (scripts/tests/pr-gates-invariants-check.tests.ps1 names
            # ".github/workflows/pr-gates.yml" literally) becomes invisible to the very diff that
            # renamed its target.
            $result.Add($parts[1])
            $result.Add($parts[2])
        }
        elseif ($parts.Count -ge 2) {
            $result.Add($parts[1])
        }
    }
    return @($result)
}
