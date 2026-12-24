# Three-outcome "does an approval survive a main-merge" classifier (the rule set by the
# stale-approval measurement,
# docs/metrics/2026-09-25-issue-1147-stale-approval-measurement.md). Shared by every review (Historical: tag anwisa-2.x-final.)
# gate caller so none carries a second copy of this rule (dev-process skill rule 6, "no
# branching on judgment -> script").
#
# A review's `commit` field (GraphQL) is not a stable record of the reviewed head: GitHub may
# reassign it once the PR head advances, so it can name a commit newer than the review's own
# `submittedAt`. Any answer to "did
# the PR's OWN diff change" is therefore derived from git itself - `git patch-id` of the PR's own
# diff against its merge-base with the target branch, compared between the reviewed head and the
# PR's current head - never from a GitHub-served "commit" field.
#
# Rule: if the PR's own diff is unchanged and main never touched a PR file, the approval stands (CI
# still runs); if main touched the same files, a cheap Sonnet check looks only at the diff; a
# full Opus review is required only when the PR's own diff itself changed.
#
# Three outcomes:
#   Stands     - same patch-id AND no file the PR itself touches was touched by the target
#                branch between the two merge-bases. The standing approval is still valid; CI
#                still runs, but no new review is required.
#   RangeDiff  - same patch-id, but the target branch touched at least one file the PR also
#                touches. A cheap Sonnet range-diff/overlap check is required - not a full Opus
#                review - and its verdict still goes through scripts/gh-reviewer.ps1 the normal
#                way, stamping the new head.
#   FullReview - patch-id differs: the PR's OWN diff changed (a new code commit, or a merge
#                commit whose conflict resolution touched a hunk the PR itself carries). Full
#                independent review required, same as before that decision.
#
# A capture that re-runs evidence recapture (docs/evidence/** snapshots) is not special-cased: those files are ordinary PR files, so a commit that
# changes them changes the PR's own patch-id like any other content commit, and correctly lands on
# FullReview without a separate rule.
#
# REBASED HEADS. The comment above already documented the assumption
# this relies on: "a merge preserves its own prior head as an ancestor of the new head, so no
# separate fetch is needed for the ordinary case". A MERGE of the base into the PR branch (what
# `gh pr update-branch` does by default) makes the new head a two-parent merge commit with the
# pre-update head as an ancestor and an identical patch-id. A REBASE of the PR branch onto a
# moved base rewrites every PR commit instead and does not preserve that ancestry -
# the reviewed head becomes an ORPHAN commit no ref points to any more. A caller whose local
# checkout never had a reason to fetch that specific, now-unreferenced SHA (a fresh scratch
# clone (the former scripts/lib/scratch-clone.ps1, since removed), or any checkout that only ever
# fetches branches/tags) then has no local copy of it at all - not merely "unreachable from a
# ref it does have", genuinely absent from its object store - and every function below throws,
# which Get-ApprovalOutcomeAtHead's own catch turns into 'FullReview': a full review demanded
# for a diff that never changed, purely because the object was never fetched. Get-EnsureGitRef
# closes that gap the same way a caller effectively already does BY HAND today (e.g.
# `git fetch origin pull/<n>/head` before diagnosing a PR) - by requesting the exact SHA from the
# remote implied by $BaseRef before giving up. Git servers (GitHub included) keep an abandoned
# commit fetchable by its exact SHA for some time after nothing references it any more (the same
# mechanism a `git fetch origin <sha>` by hand already relies on) - this is a best-effort
# recovery, not a guarantee: an object the remote has since garbage-collected still fails, and
# every existing "fails closed to FullReview" behavior (this file's own header, and
# scripts/lib/review-verdict.ps1's) is completely unchanged for that case - only a MISSING-BUT-
# STILL-FETCHABLE object now succeeds where it used to throw outright.

# True when $Sha already resolves to a commit object in the checkout at $RepoPath - no network
# call, just `git cat-file`.
function Test-GitCommitPresent {
    param([Parameter(Mandatory = $true)][string]$RepoPath, [Parameter(Mandatory = $true)][string]$Sha)

    git -C $RepoPath cat-file -e "$Sha^{commit}" 2>$null
    return ($LASTEXITCODE -eq 0)
}

# The remote name implied by a "$Remote/$Branch" ref such as the default 'origin/main' - the
# same remote every other ref this file compares against already resolves through. Falls back to
# 'origin' (this repo's own convention, e.g. scripts/lib/gh.ps1) when $BaseRef carries no '/' at
# all (a bare branch name, which none of this file's own callers pass today, but a future one
# might).
function Get-GitRemoteFromBaseRef {
    param([string]$BaseRef)

    if ($BaseRef -and $BaseRef.Contains('/')) { return $BaseRef.Split('/', 2)[0] }
    return 'origin'
}

# Best-effort: if $Sha is not already present in $RepoPath, ask the remote implied by $BaseRef
# for that exact SHA (`git fetch <remote> <sha>`, not a branch/tag refspec - a request for the
# one object by name, the same shape a person fetching a specific abandoned commit by hand
# already uses). Every failure here - no such remote, the object already garbage-collected, a
# server that refuses to serve an unreached SHA at all - is swallowed: the caller's own
# merge-base/patch-id call right after this still throws its own clear error if the object is
# genuinely unavailable, so a fetch failure here can never turn into a silently wrong answer,
# only into the same fail-closed 'FullReview' this file already produced before this fetch.
function Get-EnsureGitRef {
    param([Parameter(Mandatory = $true)][string]$RepoPath, [Parameter(Mandatory = $true)][string]$Sha, [string]$BaseRef = 'origin/main')

    if ([string]::IsNullOrWhiteSpace($Sha)) { return }
    if ($Sha -notmatch '^[0-9a-fA-F]{7,40}$') { return }
    if (Test-GitCommitPresent -RepoPath $RepoPath -Sha $Sha) { return }

    $remote = Get-GitRemoteFromBaseRef -BaseRef $BaseRef
    git -C $RepoPath fetch --quiet $remote $Sha 2>$null | Out-Null
}

# Resolves the merge-base of $Ref1/$Ref2 in the git checkout at $RepoPath. Throws (never guesses)
# when either ref cannot be resolved locally - a caller lacking the git history needed to answer
# the staleness question must fetch it first, not treat "can't tell" as any of the three outcomes.
function Get-GitMergeBase {
    param([Parameter(Mandatory = $true)][string]$RepoPath, [Parameter(Mandatory = $true)][string]$Ref1, [Parameter(Mandatory = $true)][string]$Ref2)

    $out = git -C $RepoPath merge-base $Ref1 $Ref2 2>&1
    if ($LASTEXITCODE -ne 0) { throw "git merge-base $Ref1 $Ref2 failed: $out" }
    return ([string]$out).Trim()
}

# The PR's own diff, from $FromRef (a merge-base) to $ToRef (a head), reduced to a
# `git patch-id --verbatim` digest - the same hunk content regardless of the commits' own shas,
# author dates, or how many commits it took to get there (a rebase/squash-neutral identity,
# which is exactly what "the PR's own diff changed or not" needs - a difference in COMMIT shape
# with no difference in resulting hunks is not a diff change). Returns $null for an empty diff
# (a merge with nothing of its own - `$FromRef -eq $ToRef`, or every hunk already applied).
#
# `--verbatim`, not `--stable`: `--stable` hashes the diff
# with whitespace ignored, so a commit that only re-indents a line (no textual/semantic change
# by most languages' rules, but a real change in this repo's YAML/Python here-strings,
# where indentation IS content) keeps the same patch-id and reads as no diff change at all - an
# approval standing on code the reviewer never saw. `--verbatim` hashes the hunks byte-for-byte, so a whitespace-only edit changes the id
# and correctly falls through to 'FullReview'.
function Get-GitPatchId {
    param([Parameter(Mandatory = $true)][string]$RepoPath, [Parameter(Mandatory = $true)][string]$FromRef, [Parameter(Mandatory = $true)][string]$ToRef)

    if ($FromRef -eq $ToRef) { return $null }
    $diff = git -C $RepoPath diff "$FromRef..$ToRef" 2>&1
    if ($LASTEXITCODE -ne 0) { throw "git diff $FromRef..$ToRef failed: $diff" }
    $diffText = ($diff -join "`n")
    if ([string]::IsNullOrWhiteSpace($diffText)) { return $null }

    $patchIdOut = $diffText | git -C $RepoPath patch-id --verbatim 2>&1
    if ($LASTEXITCODE -ne 0) { throw "git patch-id failed: $patchIdOut" }
    $firstLine = @($patchIdOut | Where-Object { $_ }) | Select-Object -First 1
    if (-not $firstLine) { return $null }
    return (($firstLine -split '\s+')[0])
}

# Files the target branch itself changed between two merge-bases (i.e. what landed on main while
# this PR was open), repo-relative forward-slash paths - the same shape `gh api .../pulls/{n}/files`
# `filename` field already uses, so callers can intersect the two lists directly with no path
# normalization.
function Get-GitChangedFiles {
    param([Parameter(Mandatory = $true)][string]$RepoPath, [Parameter(Mandatory = $true)][string]$FromRef, [Parameter(Mandatory = $true)][string]$ToRef)

    if ($FromRef -eq $ToRef) { return @() }
    $out = git -C $RepoPath diff --name-only "$FromRef..$ToRef" 2>&1
    if ($LASTEXITCODE -ne 0) { throw "git diff --name-only $FromRef..$ToRef failed: $out" }
    return @($out | Where-Object { $_ })
}

# Pure classifier - takes already-computed patch ids and file lists, no git/gh call of its own
# (gate-canon.md Rule 1 item 2's testing shape: Pester + Mock at the call boundary, not a fake
# git/gh PATH shim). $PrFiles is the PR's own full changed-file list; $MainTouchedFiles is what
# the target branch changed between the old and new merge-base (Get-GitChangedFiles's output) -
# the overlap between the two is exactly the rule's "main touched the same files" condition.
function Get-ReviewStalenessOutcome {
    param(
        [string]$OldPatchId,
        [string]$NewPatchId,
        [string[]]$PrFiles,
        [string[]]$MainTouchedFiles
    )

    if ($OldPatchId -ne $NewPatchId) { return 'FullReview' }

    $prFileSet = [System.Collections.Generic.HashSet[string]]::new([string[]]@($PrFiles), [System.StringComparer]::OrdinalIgnoreCase)
    $overlap = @($MainTouchedFiles | Where-Object { $prFileSet.Contains($_) })
    if ($overlap.Count -gt 0) { return 'RangeDiff' }

    return 'Stands'
}

# End-to-end wrapper: given a local checkout, $ReviewedHead, $CurrentHead, the PR's own file
# list, and the target branch ref ($BaseRef, default `origin/main`), returns one of 'Stands' /
# 'RangeDiff' / 'FullReview'. $ReviewedHead does not need to already be present in $RepoPath - a
# merge preserves it as an ancestor of $CurrentHead (the ordinary case, needing no fetch at all),
# and Get-EnsureGitRef covers the other case (a rebase abandoned it, or this
# checkout simply never fetched it) with a best-effort targeted fetch before the merge-base calls
# below, which still throw exactly as before when that also fails to produce the object.
function Get-ReviewStalenessOutcomeFromGit {
    param(
        [Parameter(Mandatory = $true)][string]$RepoPath,
        [Parameter(Mandatory = $true)][string]$ReviewedHead,
        [Parameter(Mandatory = $true)][string]$CurrentHead,
        [string[]]$PrFiles,
        [string]$BaseRef = 'origin/main'
    )

    if ($ReviewedHead -eq $CurrentHead) { return 'Stands' }

    Get-EnsureGitRef -RepoPath $RepoPath -Sha $ReviewedHead -BaseRef $BaseRef
    Get-EnsureGitRef -RepoPath $RepoPath -Sha $CurrentHead -BaseRef $BaseRef

    $oldBase = Get-GitMergeBase -RepoPath $RepoPath -Ref1 $ReviewedHead -Ref2 $BaseRef
    $newBase = Get-GitMergeBase -RepoPath $RepoPath -Ref1 $CurrentHead -Ref2 $BaseRef

    $oldPatchId = Get-GitPatchId -RepoPath $RepoPath -FromRef $oldBase -ToRef $ReviewedHead
    $newPatchId = Get-GitPatchId -RepoPath $RepoPath -FromRef $newBase -ToRef $CurrentHead

    $mainTouched = @(Get-GitChangedFiles -RepoPath $RepoPath -FromRef $oldBase -ToRef $newBase)

    return Get-ReviewStalenessOutcome -OldPatchId $oldPatchId -NewPatchId $newPatchId -PrFiles $PrFiles -MainTouchedFiles $mainTouched
}
