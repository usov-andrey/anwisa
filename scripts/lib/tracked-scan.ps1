# Tracked-file candidate scan for "exactly one" / "single source" checks.
#
# THE DEFECT CLASS. A check whose invariant is stated about TRACKED source - "function X is
# defined in exactly one file under scripts/", "there is exactly one canonical schema under
# contracts/" - built its candidate list with `Get-ChildItem -Recurse`, a raw filesystem walk.
# That walk cannot tell a committed file from one that merely happens to be sitting in this
# working tree: another worktree's stray output, an editor backup, a half-finished worker's own
# scratch file, a file staged but not yet committed by someone else entirely. The check's
# VERDICT then depends on what garbage happens to be on disk at scan time, not on what the
# repository actually contains - the same class already found for the neighbouring
# repository-content policy checks (see scripts/lib/branch-pin-check.ps1's header for that
# earlier fix). `git ls-files` scopes the candidate list to the INDEX - exactly the tracked
# contents the check's own stated invariant is about - so an untracked file can no longer flip
# a verdict a tracked one would not have flipped.
#
# NOT FOR EVERY DISK WALK. A gate whose job IS to look at the filesystem - a staging directory
# handed in by the caller (scripts/publish-scan.ps1), a transient-
# fixture sweep that must see files other tests just created on disk before they are ever
# committed - keeps its own `Get-ChildItem`. scripts/pin-reachability-check.ps1 used to be
# on this list; review found its real, default invocation (scripts/tests, wired from
# scripts/verify.ps1) has no such caller-supplied-directory reason, so it now uses
# Get-TrackedFiles too. Swapping the files still on this list to `git ls-files` would break the
# exact behaviour they exist for.
#
# Dot-sourced as: . "$PSScriptRoot/lib/tracked-scan.ps1" (from scripts/*.ps1) or
#                 . (Join-Path $script:RepoRoot "scripts\lib\tracked-scan.ps1") (from a test).

# Returns tracked files under $ScopeRelative (a repo-relative directory, e.g. "scripts" or
# "contracts") whose leaf name matches $Filter (a `-like` glob, e.g. "*.ps1" or a literal
# filename). Each result is a PSCustomObject with FullName/Name, the two properties every
# caller here already used off a Get-ChildItem FileInfo - swapping the source in did not
# require changing what callers do with the result.
#
# TRACKED AND PRESENT, not just tracked. `git ls-files` lists the INDEX, which still holds a
# file after it is deleted from the working tree but before `git rm`/`git add` records the
# deletion - a legitimate, common working-tree state (delete a doc, run a check before
# staging). Every caller here reads the file's content once it gets a candidate back, so an
# index entry with nothing on disk is not a candidate for them, it is a crash: rfg-reviewer
# opus found link-check.ps1 throwing unhandled on exactly this state in review. The
# File existence filter below is what makes "tracked" mean what every caller already assumed it
# meant.
function Get-TrackedFiles {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$ScopeRelative,
        [Parameter(Mandatory = $true)][string]$Filter
    )

    $scopeNormalized = $ScopeRelative -replace '\\', '/'
    $raw = & git -C $RepoRoot ls-files -z -- $scopeNormalized
    if ($LASTEXITCODE -ne 0) {
        throw "'git ls-files' failed in '$RepoRoot' for scope '$scopeNormalized' - without the tracked-file list this check would be guessing."
    }

    if ($raw) {
        foreach ($relPath in ($raw -split "`0")) {
            if (-not $relPath) { continue }
            $relativeFile = $relPath.Replace('\', '/').Replace('/', [IO.Path]::DirectorySeparatorChar)
            $name = [IO.Path]::GetFileName($relativeFile)
            if ($name -notlike $Filter) { continue }
            $fullName = [IO.Path]::Combine($RepoRoot, $relativeFile)
            $providerPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($fullName)
            if ([IO.File]::Exists($providerPath)) {
                [pscustomobject]@{ FullName = $fullName; Name = $name }
            }
        }
    }
}
