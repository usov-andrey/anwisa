# Shared "approval stands at head" predicate.
#
# The review gate and the PR lane status read both needed the same answer to
# "does an APPROVED review from the reviewer account still stand at the PR's current head" - a
# review is a verdict, not an append-only approval token, so GitHub keeps every reviewer
# submission at a commit and only the reviewer's LATEST decisive verdict (APPROVED /
# CHANGES_REQUESTED / DISMISSED - a COMMENTED review never withdraws a standing approval) at the
# CURRENT head may satisfy the rule. The lane status read's first draft copied this block verbatim
# (same decisive-states array, same login/commit_id/state filter, same two-key Sort-Object)
# instead of extending scripts/lib/ - the review flagged it as exactly the drift-risk this file
# exists to close: if the review gate's tie-break or decisive-state list ever changed,
# the copy would silently diverge with no test catching it. Both callers now delegate to this one
# function instead of maintaining two copies.
#
# Dot-sourced: . "$PSScriptRoot/lib/review-verdict.ps1"

$script:ReviewDecisiveStates = @("APPROVED", "CHANGES_REQUESTED", "DISMISSED")

# GitHub reassigns a review's own `commit_id` metadata field to the PR's NEW head
# once the head advances (empirically observed: the last review's commit_id
# silently repoints itself to a merge commit created hours after the review was submitted, so
# a stale approval reads as "at the current head" when it plainly is not). `commit_id` is
# therefore not a reliable "which commit did this review actually look at" signal any more.
#
# The fix is scripts/gh-reviewer.ps1 stamping the head it reviewed into the review BODY
# (`rfg-review-head: <full sha>`, alongside the existing `rfg-review-session:`/
# `rfg-reviewer-model:` stamps it already writes) - a review/comment body is never rewritten by
# GitHub once posted, unlike `commit_id`. Get-ReviewHeadStamp reads that stamp back;
# Test-ReviewStandsAtHead prefers it whenever present and falls back to the old `commit_id`
# comparison only for a review posted before this stamp existed (no stamp in the body at all) -
# a historical review this fix could not have applied to, not a case worth re-litigating.
# Not restricted to hex ($HeadSha in production is always a git SHA, but this stamp is an
# internal marker only this file's own functions write and read - Get-ClaimAgentPattern/
# Get-ClaimBranchPattern-adjacent, `\S.*?` shape matching claim-holder.ps1's own field
# patterns, so test fixtures can use readable fake shas the same way every other test file in
# this repo already does, e.g. "oldhead1111111111", not real hex).
$script:ReviewHeadStampPrefix = 'rfg-review-head:'
$script:ReviewHeadStampPattern = '(?m)^rfg-review-head:\s*(\S.*?)\s*$'

function Get-ReviewHeadStampPrefix { return $script:ReviewHeadStampPrefix }

function New-ReviewHeadStamp {
    param([string]$Head)
    return "$($script:ReviewHeadStampPrefix) $Head"
}

# Appends the stamp to a verdict body, preserving whatever the reviewer/gh-reviewer.ps1 already
# wrote (same "append, never overwrite" shape as claim-holder.ps1's Add-ReviewSessionStamp).
function Add-ReviewHeadStamp {
    param([string]$Body, [string]$Head)

    $stamp = New-ReviewHeadStamp -Head $Head
    if ([string]::IsNullOrWhiteSpace($Body)) { return $stamp }
    return ($Body.TrimEnd() + "`n`n" + $stamp)
}

# Returns the head sha a verdict body was stamped with, or $null when it carries no stamp at
# all (posted outside scripts/gh-reviewer.ps1, or before the stamp existed).
function Get-ReviewHeadStamp {
    param([string]$Body)

    if ([string]::IsNullOrWhiteSpace($Body)) { return $null }
    if ($Body -match $script:ReviewHeadStampPattern) { return $Matches[1].Trim() }
    return $null
}

# Whether $Review (one element of the `gh api .../reviews` payload) was actually submitted
# against $HeadSha - see the header above for why this is not simply `$Review.commit_id -eq
# $HeadSha` any more.
function Test-ReviewStandsAtHead {
    param($Review, [string]$HeadSha)

    $stamped = Get-ReviewHeadStamp -Body ([string]$Review.body)
    if ($stamped) {
        return ([string]::Equals($stamped, $HeadSha, [System.StringComparison]::OrdinalIgnoreCase))
    }
    return $Review.commit_id -eq $HeadSha
}

# Returns the reviewer's latest decisive verdict (APPROVED/CHANGES_REQUESTED/DISMISSED) at
# $HeadSha as a 0-or-1-element array, or an empty array if none exists. Pure - $ReviewsData is
# the already-fetched/parsed `gh api .../reviews` payload; callers own the `gh` call itself so
# each can keep its own mocking/error-handling shape.
function Get-LatestDecisiveReviewAtHead {
    param($ReviewsData, [string]$HeadSha, [string]$ExpectedLogin)

    return @($ReviewsData | Where-Object {
            $_.user.login -eq $ExpectedLogin -and
            $_.state -in $script:ReviewDecisiveStates -and
            (Test-ReviewStandsAtHead -Review $_ -HeadSha $HeadSha)
        } | Sort-Object @{ Expression = { [datetime]$_.submitted_at }; Descending = $true },
            @{ Expression = { [long]$_.id }; Descending = $true } | Select-Object -First 1)
}

# Marker a COMMENTED verdict carries when the reviewer's own content review found nothing to
# flag and the ONLY reason it is not APPROVED is that required CI has no result yet on this head.
# docs/roles/reviewer.md requires this exact line whenever that is the case, so
# the PR route can tell "already reviewed, only CI is outstanding" apart from
# "no review has looked at this head at all" without parsing free text - the same "stamp, not
# prose" shape scripts/gh-reviewer.ps1 already uses for rfg-review-head/rfg-remediation.
#
# Provenance: before this marker existed, every such COMMENTED verdict was
# invisible to the PR route (it only ever looked at APPROVED/CHANGES_REQUESTED reviews), so
# the dispatcher's own next-action read "no verdict stands at the current head" and launched a
# brand-new reviewer round purely to re-confirm a judgement the reviewer had already recorded -
# an extra round spent only on the approval, repeated on every PR whose last verdict was
# waiting for CI.
$script:CiOnlyPendingMarkerPattern = '(?m)^pending-ci-only:\s*yes\s*$'

function New-CiOnlyPendingMarker { return 'pending-ci-only: yes' }

# Appends the marker to a review body, same shape as Add-ReviewHeadStamp above - the caller
# (scripts/gh-reviewer.ps1's -PendingCiOnly switch) never types the literal marker text itself,
# closing the "AC-2: mechanism, not prose" gap round-2 review found: before this function had a
# caller, a reviewer had to type `pending-ci-only: yes` by hand into the body with nothing
# checking it was spelled right, which is exactly the kind of mandatory-rule-as-prose
# docs/roles/reviewer.md's own Architecture section forbids.
function Add-CiOnlyPendingMarker {
    param([string]$Body)

    $marker = New-CiOnlyPendingMarker
    if ([string]::IsNullOrWhiteSpace($Body)) { return $marker }
    return ($Body.TrimEnd() + "`n`n" + $marker)
}

function Add-PendingEvidenceRunMarker {
    param([string]$Body, [string]$RunId)

    return ($Body.TrimEnd() + "`n`npending-evidence-run: $RunId")
}

function Test-CiOnlyPendingMarker {
    param([string]$Body)
    if ([string]::IsNullOrWhiteSpace($Body)) { return $false }
    return [bool]($Body -match $script:CiOnlyPendingMarkerPattern)
}

# The reviewer's latest COMMENTED, ci-only-pending verdict that still stands at $HeadSha (same
# "0-or-1-element array" shape as Get-LatestDecisiveReviewAtHead above), or an empty array when
# none exists - e.g. no review has looked at this head yet, the standing COMMENTED review
# predates this marker, or a newer commit has since moved the head out from under it
# (Test-ReviewStandsAtHead already refuses a stale head the same way it does for a decisive
# verdict).
function Get-LatestCiOnlyPendingReviewAtHead {
    param($ReviewsData, [string]$HeadSha, [string]$ExpectedLogin)

    return @($ReviewsData | Where-Object {
            $_.user.login -eq $ExpectedLogin -and
            $_.state -eq 'COMMENTED' -and
            (Test-CiOnlyPendingMarker -Body ([string]$_.body)) -and
            (Test-ReviewStandsAtHead -Review $_ -HeadSha $HeadSha)
        } | Sort-Object @{ Expression = { [datetime]$_.submitted_at }; Descending = $true },
            @{ Expression = { [long]$_.id }; Descending = $true } | Select-Object -First 1)
}

# Marker a COMMENTED verdict carries when the diff is clean and the ONLY reason it is not APPROVED
# is a required check that is red on this head because of a cause on main. Without
# it the PR route sees "no verdict at head" and launches the same reviewer on the same head again
# (until the launch cap). docs/roles/reviewer.md requires this exact line.
$script:CiRedFromMainMarkerPattern = '(?m)^ci-red-from-main:\s*yes\s*$'

function New-CiRedFromMainMarker { return 'ci-red-from-main: yes' }

function Add-CiRedFromMainMarker {
    param([string]$Body)

    $marker = New-CiRedFromMainMarker
    if ([string]::IsNullOrWhiteSpace($Body)) { return $marker }
    return ($Body.TrimEnd() + "`n`n" + $marker)
}

function Test-CiRedFromMainMarker {
    param([string]$Body)
    if ([string]::IsNullOrWhiteSpace($Body)) { return $false }
    return [bool]($Body -match $script:CiRedFromMainMarkerPattern)
}

# The reviewer's latest COMMENTED verdict at $HeadSha when it carries the ci-red-from-main marker
# (0-or-1-element array, same shape as Get-LatestCiOnlyPendingReviewAtHead).
function Get-LatestCiRedFromMainReviewAtHead {
    param($ReviewsData, [string]$HeadSha, [string]$ExpectedLogin)

    return @($ReviewsData | Where-Object {
            $_.user.login -eq $ExpectedLogin -and
            $_.state -eq 'COMMENTED' -and
            (Test-CiRedFromMainMarker -Body ([string]$_.body)) -and
            (Test-ReviewStandsAtHead -Review $_ -HeadSha $HeadSha)
        } | Sort-Object @{ Expression = { [datetime]$_.submitted_at }; Descending = $true },
            @{ Expression = { [long]$_.id }; Descending = $true } | Select-Object -First 1)
}

# Whether the reviewer account's latest decisive verdict at $HeadSha is specifically APPROVED.
#
# An approval stands only at the same head AND while the PR description
# has not been edited since it was submitted - a push moves the head and is already
# caught by $HeadSha above, but editing the PR's own body/description does not move the head at
# all, so a stale approval used to read as standing forever after such an edit (empirical cases:
# a "Neighboring cases" section added 20 minutes after the PR opened, before review; a stale
# "AC-1 unverified live" sentence left uncorrected in an already-approved PR). $BodyLastEditedAt is the PR's GraphQL `lastEditedAt` (null if the body was never
# edited after creation - Get-PrBodyLastEditedAt below is the one reader of that field so both
# callers ask GitHub the same way). Only a body edit AFTER the winning approval's own
# `submitted_at` voids it - an edit BEFORE a later approval is an ordinary "described, then
# reviewed" order and must not be penalized (two test cases: approval-then-edit has no approval;
# edit-then-approval has one).
function Test-ApprovalStandsAtHead {
    param($ReviewsData, [string]$HeadSha, [string]$ExpectedLogin, $BodyLastEditedAt = $null)

    $latest = @(Get-LatestDecisiveReviewAtHead -ReviewsData $ReviewsData -HeadSha $HeadSha -ExpectedLogin $ExpectedLogin)
    if ($latest.Count -ne 1 -or $latest[0].state -ne "APPROVED") { return $false }

    if ($BodyLastEditedAt) {
        $editedAt = [datetime]$BodyLastEditedAt
        $submittedAt = [datetime]$latest[0].submitted_at
        if ($editedAt -gt $submittedAt) { return $false }
    }
    return $true
}

# Single reader of a PR's GraphQL `lastEditedAt` field (the moment its body/title was last
# edited by a human or agent action, not `updatedAt` - that REST/GraphQL field also moves on
# label changes, comments and other activity unrelated to the description text, which would
# make Test-ApprovalStandsAtHead above void approvals for reasons that have nothing to do with
# the guarded content). Returns $null when the PR body was never edited after creation (GitHub's
# own answer, not a sentinel this file invents) - callers pass that straight through to
# -BodyLastEditedAt above, where a $null leaves the ordinary head-only check unchanged.
function Get-PrBodyLastEditedAt {
    param($GhExe, [string]$Repo, [int]$PRNumber)

    # Argument list from scripts/lib/gh-pr-batch.ps1: the factory loop prefetches
    # this read under the same key, so the list has exactly one definition.
    $ghArgs = Get-PrBodyLastEditedAtArgs -PRNumber $PRNumber -Repo $Repo
    $result = Invoke-Gh -GhExe $GhExe -GhArgs $ghArgs
    if ($result.ExitCode -ne 0) {
        throw "gh api graphql (PR #$PRNumber lastEditedAt) failed: $($result.Output) $($result.StdErr)"
    }
    $data = $result.Output | ConvertFrom-Json
    return $data.data.repository.pullRequest.lastEditedAt
}

# scripts/lib/review-staleness.ps1's git-derived three-outcome classifier -
# dot-sourced here so this file stays the ONE shared "what does an approval at a stale head mean"
# entry point for every review gate caller, same reason
# Test-ApprovalStandsAtHead itself was extracted (see the header above).
. "$PSScriptRoot\review-staleness.ps1"
. "$PSScriptRoot\gh-pr-batch.ps1"

# Combines the "approval stands exactly at head" fast path above with the three-outcome
# git classification for the case where it does not. Returns one of:
#   'Stands'     - an approval already stands exactly at $HeadSha (the head-only behavior,
#                   voided by a later PR-description edit as above when $BodyLastEditedAt
#                   is supplied), OR the reviewer's last APPROVED verdict's own head differs from
#                   $HeadSha only by a main-merge that changed none of the PR's own files.
#   'RangeDiff'  - same PR diff (patch-id unchanged), but the target branch touched a PR file in
#                   between - a cheap Sonnet range-diff check is required, not a full review.
#   'FullReview' - no standing APPROVED verdict at all, a later CHANGES_REQUESTED/DISMISSED
#                   superseded it, the PR's own diff changed, or the git context needed to tell
#                   ($RepoPath/$PrFiles) was not supplied, or git itself could not answer (a
#                   reviewed head not reachable locally, e.g. after a force-push) - fails closed
#                   to a full review rather than guessing 'Stands'.
function Get-ApprovalOutcomeAtHead {
    param(
        $ReviewsData,
        [string]$HeadSha,
        [string]$ExpectedLogin,
        [string]$RepoPath,
        [string[]]$PrFiles,
        [string]$BaseRef = 'origin/main',
        $BodyLastEditedAt = $null
    )

    if (Test-ApprovalStandsAtHead -ReviewsData $ReviewsData -HeadSha $HeadSha -ExpectedLogin $ExpectedLogin -BodyLastEditedAt $BodyLastEditedAt) {
        return 'Stands'
    }

    $approvals = @($ReviewsData | Where-Object {
            $_.user.login -eq $ExpectedLogin -and $_.state -eq 'APPROVED'
        } | Sort-Object @{ Expression = { [datetime]$_.submitted_at }; Descending = $true },
            @{ Expression = { [long]$_.id }; Descending = $true })
    if ($approvals.Count -eq 0) { return 'FullReview' }
    $lastApproval = $approvals[0]

    # The reviewer's latest DECISIVE verdict overall (not just at head) must still be this same
    # approval - a later CHANGES_REQUESTED/DISMISSED (at any head) supersedes it, same rule
    # Get-LatestDecisiveReviewAtHead enforces at a fixed head, generalized across heads here.
    $latestDecisive = @($ReviewsData | Where-Object {
            $_.user.login -eq $ExpectedLogin -and $_.state -in $script:ReviewDecisiveStates
        } | Sort-Object @{ Expression = { [datetime]$_.submitted_at }; Descending = $true },
            @{ Expression = { [long]$_.id }; Descending = $true } | Select-Object -First 1)
    if ($latestDecisive.Count -ne 1 -or $latestDecisive[0].id -ne $lastApproval.id) { return 'FullReview' }

    # The fast path above only applies the
    # "voided by a later description edit" guard when the approval already stands EXACTLY at
    # $HeadSha (Test-ApprovalStandsAtHead). $lastApproval is that SAME approval - the git
    # classifier below never looks at a different one - so the guard must also void it here,
    # or a body edit after the approval silently stops mattering the moment the git path takes
    # over (the exact-head case if the fast path's own $BodyLastEditedAt check were skipped, and
    # every no-op main-merge case, since Get-ReviewStalenessOutcomeFromGit returns 'Stands' with
    # no knowledge of the PR body at all). Applying it once here, before the stamp/git checks,
    # covers both.
    if ($BodyLastEditedAt) {
        $editedAt = [datetime]$BodyLastEditedAt
        $submittedAt = [datetime]$lastApproval.submitted_at
        if ($editedAt -gt $submittedAt) { return 'FullReview' }
    }

    # Never fall back to $lastApproval.commit_id here. Staleness is computed only from git,
    # never from a review's commit - `commit_id` is exactly the field GitHub reassigns to a
    # LATER head once the PR advances (see the stamp header above). Feeding a reassigned
    # commit_id into the git classifier as $ReviewedHead would compare the wrong range (the
    # reassigned head to $HeadSha, not the head the reviewer actually looked at) and could return
    # 'Stands' for a diff nobody reviewed - silently widening the hole this stamp exists to
    # close, to cover every later main-merge instead of only the original narrow case. A review
    # with no `rfg-review-head:` stamp (posted before the stamp existed, or from outside
    # scripts/gh-reviewer.ps1, e.g. the GitHub UI) has no git-safe answer, so it fails closed to
    # 'FullReview' instead of guessing from an untrustworthy field.
    $reviewedHead = Get-ReviewHeadStamp -Body ([string]$lastApproval.body)
    if (-not $reviewedHead) { return 'FullReview' }

    if (-not $RepoPath -or -not $PrFiles) { return 'FullReview' }

    try {
        return Get-ReviewStalenessOutcomeFromGit -RepoPath $RepoPath -ReviewedHead $reviewedHead -CurrentHead $HeadSha -PrFiles $PrFiles -BaseRef $BaseRef
    }
    catch {
        return 'FullReview'
    }
}

# The reviewer verdict "question" -
# neither APPROVED nor CHANGES_REQUESTED but "the owner must answer". It is a COMMENTED review whose
# body carries a script-emitted `review-question: <issue number>` line naming the separate
# `needs-owner` issue the reviewer filed (a reviewer disagreeing with a recorded owner decision
# files a question, it never blocks the PR on it). Same "stamp, not prose" shape as the
# `pending-ci-only: yes` marker above: gh-reviewer.ps1 -QuestionIssue writes it, this file reads it.
# A question is not decisive (never in $script:ReviewDecisiveStates) and is not a ci-only-pending
# marker, so a standing question never approves, blocks or suppresses a review round by itself -
# the PR is ruled on by the reviewer's separate APPROVED/CHANGES_REQUESTED verdict.
$script:ReviewQuestionMarkerPattern = '(?m)^review-question:\s*#?(\d+)\s*$'

function New-ReviewQuestionMarker {
    param([int]$IssueNumber)
    if ($IssueNumber -le 0) { throw "review question needs a positive issue number, got '$IssueNumber'." }
    return "review-question: $IssueNumber"
}

function Add-ReviewQuestionMarker {
    param([string]$Body, [int]$IssueNumber)

    $marker = New-ReviewQuestionMarker -IssueNumber $IssueNumber
    if ([string]::IsNullOrWhiteSpace($Body)) { return $marker }
    return ($Body.TrimEnd() + "`n`n" + $marker)
}

# The needs-owner issue number a verdict body names, or $null when it carries no question marker.
function Get-ReviewQuestionIssue {
    param([string]$Body)

    if ([string]::IsNullOrWhiteSpace($Body)) { return $null }
    if ($Body -match $script:ReviewQuestionMarkerPattern) { return [int]$Matches[1] }
    return $null
}

function Test-ReviewQuestionMarker {
    param([string]$Body)
    return ($null -ne (Get-ReviewQuestionIssue -Body $Body))
}

# The reviewer's COMMENTED question verdicts that stand at $HeadSha (all of them, newest first).
function Get-ReviewQuestionsAtHead {
    param($ReviewsData, [string]$HeadSha, [string]$ExpectedLogin)

    return @($ReviewsData | Where-Object {
            $_.user.login -eq $ExpectedLogin -and
            $_.state -eq 'COMMENTED' -and
            (Test-ReviewQuestionMarker -Body ([string]$_.body)) -and
            (Test-ReviewStandsAtHead -Review $_ -HeadSha $HeadSha)
        } | Sort-Object @{ Expression = { [datetime]$_.submitted_at }; Descending = $true },
            @{ Expression = { [long]$_.id }; Descending = $true })
}
