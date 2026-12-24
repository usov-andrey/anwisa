# Reads back WHICH SESSION holds a task claim, and stamps/parses the session identity of a
# review verdict.
#
# Why this exists, and what it deliberately does NOT promise
# ---------------------------------------------------------
# The `review-required` gate checked an
# ACCOUNT: an APPROVED review from the reviewer login at the PR's current head. Independence,
# though, is a property of the SESSION, and no account check can see it. Recorded precedent
# (2026-08-26): the worker that wrote the PR posted the APPROVED verdict itself, from the reviewer account, because delegating that write to an independent
# sub-session was blocked twice by the client's permission classifier. The gate went green and
# was formally satisfied - a separate account did approve - while the decision to approve came
# from the same agent that wrote the code. The worker named this in its own report; it was not
# hidden.
#
# What is machine-checkable here, stated as narrowly as it actually is:
#
#   1. CHECKABLE, no cooperation needed - the reviewing ACCOUNT differs from the PR author,
#      and the verdict sits on the current head SHA. That was the review-required gate's check,
#      and this file never touched it.
#   2. CHECKABLE ONLY WITH THIS TOOLING'S COOPERATION, and forgeable by anyone who wants to -
#      the reviewing SESSION's declared name (the ANWISA_AGENT environment variable) versus the
#      session name recorded in the claim comment on the PR's linked issue. Both are
#      self-declared strings. An agent that sets ANWISA_AGENT to a name that is not its own
#      defeats it in one line.
#   2a. FAILURE MODE OF (2)'s LOOKUP, and how it is resolved. Reading the claim
#      record means deciding, per comment, "is this a claim record or is it prose that mentions
#      one" - and prose that mentions one is normal here, because process discussion happens on
#      the same issues. That decision can be wrong in two directions, and the two are NOT
#      equally expensive:
#
#        false OCCUPIED - a comment that only quotes a marker is read as a real claim. Cost:
#                         one delayed pickup. The task is worked slightly later.
#        false FREE     - a real claim is not recognised, or a quoted RELEASE marker is read as
#                         a real release and clears the holder. Cost: two workers on one task,
#                         two worktrees, two PRs, and the self-approval refusal in
#                         scripts/gh-reviewer.ps1 silently stops firing on that issue, because
#                         it has nobody to compare the reviewing session against.
#
#      A later fix SUPERSEDES the "claim marker counts anywhere" half of what follows:
#      a foreign comment quoting the wording was read as the holder, so the claim marker must
#      now OPEN the comment too (literal StartsWith, no -like), exactly as the claim script
#      wrote it. The rest of this note is kept as history.
#
#      So the two predicates below WERE asymmetric on purpose: the RELEASE marker must OPEN a
#      comment to count, while the CLAIM marker counted anywhere in it. Every uncertain parse
#      therefore landed on "occupied". Before the fail-closed fix both used the same loose `-like`, which put the
#      cheap error and the expensive one on the same footing and produced the expensive one: a
#      quoted release marker zeroed the holder. The direction is a dispatcher decision of
#      2026-08-26: fail-open is not an acceptable default here, and a deviation needs a
#      measurement rather than an argument.
#      This is still a BEST-EFFORT lookup, not a lock - the fail-closed default changes which
#      way it errs, not whether it can be wrong.
#
#   3. NOT CHECKABLE AT ALL - that the decision to approve was reached independently. Two
#      genuinely separate sessions can still be one agent reproducing its own reasoning, and
#      no artifact GitHub, Consul, or this repository stores can distinguish that. This part
#      is the executor's honesty, and it is written down here as UNMEASURED, not as a
#      guarantee. Nothing below should be cited as proof that a review was independent; the
#      most it can show is that a self-approval left a visible trace, or did not.
#
# Consul was considered and rejected as a source of proof for (2)/(3), even though the leases
# existed (Consul has since been removed). Two reasons, both structural: the
# issue-claim lease was a ~30s critical-section lock that the claim script released in its own
# `finally` (the durable holder record is the GitHub comment, not the KV key), so there was no
# lease left to inspect by the time a review
# happens; and a server-issued Consul session ID proves that A session held a lease, never
# that two DIFFERENT reasoning processes were involved - one agent can open a second Consul
# session as cheaply as it can export a different environment variable. Unforgeable ownership
# is not the same property as independent authorship.
#
# The durable holder record this file parses is the claim comment the old claim script
# (since deleted; tag anwisa-2.x-final) posted on the issue: a bold marker line, then a bulleted list whose lines name the role, the
# agent, the branch and the time. Its release counterpart is a second bold marker. The
# literals below are that comment's exact wording - matched byte-for-byte as data, which is
# why they are string literals and not prose. The record has an English form
# (`**Task holder**`, `- Agent:` ...); the old Russian form was removed, so only
# the English wording parses now (anwisa is the only writer of this comment). A claim comment only counts
# when it comes AFTER the last release comment, the same ordering rule the claim script applied
# itself.
#
# Single source of truth. Before that the claim script, the stalled-claim
# check and the old status script each carried their own copy
# of these marker constants and their own holder-comment scan, under an explicit
# "independently-evolving gate scripts, copy don't share" convention. That convention is
# withdrawn for THIS record specifically, and for one reason that is not a matter of taste:
# the claim comment is a wire format written by exactly one writer (the claim script) and read by
# four readers, so a divergence between copies is not two files evolving independently, it is
# three readers disagreeing about what the fourth one wrote. The recorded instance was
# a parsing defect that had to be fixed in four places, and would have been fixed in
# one. All four now bind their constants from the accessors below and route their holder scan
# through Find-ClaimHolderComment; the local `$script:ClaimMarker`-style names those scripts
# still use are bindings to these values, not second copies of them.
#
# Every function below is PURE - it takes already-fetched objects/strings and returns a value.
# No `gh` call, no network, no environment read. Callers (scripts/gh-reviewer.ps1,
# scripts/self-approval-notice-check.ps1) own their own gh invocation, which is what makes (Historical: tag anwisa-2.x-final.)
# this testable with Pester Mocks instead of a PATH shim (docs/process/gate-canon.md, Rule 1).
#
# Windows PowerShell 5.1 compatible on purpose: scripts/gh-reviewer.ps1 dot-sources this and
# declares no `#Requires -Version 7`.
#
# Dot-sourced: . "$PSScriptRoot\lib\claim-holder.ps1"

# Every marker is English only (anwisa writes these comments itself).
$script:ClaimHolderMarkers = @('**Task holder**')
$script:ClaimReleaseMarkers = @('**Task released**')
$script:ClaimHandoffMarkers = @('**Task branch moved**')
$script:ClaimHolderMarker = $script:ClaimHolderMarkers[0]
$script:ClaimReleaseMarker = $script:ClaimReleaseMarkers[0]
$script:ClaimAgentPattern = '(?m)^-\s*Agent:\s*(.+?)\s*$'
# The remaining fields of the same comment, moved here from the three copies
# named in the header. BranchPattern captures everything inside the FIRST backtick pair on the
# line, not "up to end of line": a real manual claim comment reads
# "- Branch: `feature/issue-26-pm-role` (worktree isolation)." - trailing annotation and all -
# and an end-anchored pattern reports the branch as unknown on it (found live, the claim
# script's own note before the move).
$script:ClaimBranchPattern = '(?m)^-\s*Branch:\s*`([^`\r\n]+)`'
$script:ClaimRolePattern = '(?m)^-\s*Role:\s*(.+?)\s*$'
$script:ClaimTimePattern = '(?m)^-\s*Time:\s*(.+?)\s*$'
# `- PR: <text>`: written by the claim script whenever -PRUrl was given, and read back so a
# refusal can name the PR (finding 3 - the field used to be written and dropped).
$script:ClaimPRPattern = '(?m)^-\s*PR:\s*(.+?)\s*$'

# `- Session ID: <text>`: written by the claim script whenever -SessionId was given.
# Ties a claim comment back to the calling provider's own session/rollout identifier - the
# concrete gap it closes is Codex CLI's token_count events, which are keyed by session_id/
# rollout filename with no other link to which issue/claim produced them.
# Same shape as ClaimPRPattern above, and read back for the same reason that field now is.
$script:ClaimSessionIdPattern = '(?m)^-\s*Session ID:\s*(.+?)\s*$'

function Get-ClaimMarker { return $script:ClaimHolderMarker }
function Get-ClaimReleaseMarker { return $script:ClaimReleaseMarker }
# Every accepted form (English only).
function Get-ClaimMarkers { return @($script:ClaimHolderMarkers) }
function Get-ClaimReleaseMarkers { return @($script:ClaimReleaseMarkers) }
function Get-ClaimAgentPattern { return $script:ClaimAgentPattern }
function Get-ClaimBranchPattern { return $script:ClaimBranchPattern }
function Get-ClaimRolePattern { return $script:ClaimRolePattern }
function Get-ClaimTimePattern { return $script:ClaimTimePattern }
function Get-ClaimPRPattern { return $script:ClaimPRPattern }
function Get-ClaimSessionIdPattern { return $script:ClaimSessionIdPattern }

# The one-line trailer scripts/gh-reviewer.ps1 appends to every verdict body it posts, and the
# only thing that ties a verdict on GitHub back to a named session. ASCII on purpose: it is
# read by a regex, quoted in PR checks, and grepped by hand.
$script:ReviewSessionStampPrefix = 'rfg-review-session:'
# `[ \t]*`, not `\s*`, after the colon: `\s` crosses the line break, so a field left
# empty in a PR template captured the NEXT non-blank line of the body as the session name.
$script:ReviewSessionStampPattern = '(?m)^rfg-review-session:[ \t]*(\S.*?)\s*$'

# Marker used when a verdict is posted by a session that did not declare ANWISA_AGENT. It is
# stamped rather than refused deliberately: refusing to post a verdict over a missing
# environment variable would block a merge for a configuration slip, while the thing actually
# worth catching (a worker approving its own PR) requires ANWISA_AGENT to be set to the truth
# anyway. An unattributed verdict is a FINDING for scripts/self-approval-notice-check.ps1, not (Historical: tag anwisa-2.x-final.)
# a blocked merge - and yes, unsetting the variable is therefore a one-line way around the
# refusal in gh-reviewer.ps1. That is the honest cost of point (2) above, not a defect to be
# patched: the design goal is a visible trace, not an unbypassable barrier.
$script:UnknownAgentMarker = '(unset)'

# The worker-side mirror of `rfg-review-session:` above: a stamp the worker
# itself appends to its own PR body next to `rfg-implementer-model:` (docs/protocol.md), so a
# repeat rework round can name the same session it needs to resume - the gap this issue closes
# is that a reviewer's own repeat round already had this identity, a worker's did not.
$script:ImplementerSessionStampPrefix = 'rfg-implementer-session:'
# Same `[ \t]*` as the review-session pattern above: `.github/pull_request_template.md`
# ships this field empty, and an empty field must read as no stamp, not as the next line.
$script:ImplementerSessionStampPattern = '(?m)^rfg-implementer-session:[ \t]*(\S.*?)\s*$'

function Get-ReviewSessionStampPrefix { return $script:ReviewSessionStampPrefix }
function Get-UnknownAgentMarker { return $script:UnknownAgentMarker }
function Get-ImplementerSessionStampPrefix { return $script:ImplementerSessionStampPrefix }

# The two predicates that decide what a comment IS. Everything else in this file, and in the
# four scripts that read the claim record, is built on exactly these two answers - which is why
# they are named functions rather than an inline `-like` at each of the eight former call sites.
#
# THEY ARE DELIBERATELY ASYMMETRIC. Read the failure-mode note in this file's
# header before changing either one: the release predicate is strict and the claim predicate is
# permissive, both on purpose, because the two errors do not cost the same.
#
# A comment counts as a CLAIM whenever the marker appears anywhere in it. A comment that merely
# quotes the marker therefore registers as a claim - a false "occupied", which costs one
# delayed pickup and nothing else. The stricter alternative (anchor this one too) would turn a
# claim comment this parser failed to recognise into a false "free", which is the expensive
# error, so the loose test stays and is stated here as a decision rather than left as the
# accident it was before the fail-closed fix.
function Test-ClaimHolderComment {
    param([string]$Body)

    if ([string]::IsNullOrWhiteSpace($Body)) { return $false }
    # The marker must OPEN the comment (first non-empty line), exactly as
    # the claim script wrote it, and is compared as a literal string - never as a -like
    # wildcard pattern anywhere in the text. A comment that merely quotes the marker wording
    # mid-sentence is not a holder.
    foreach ($line in ($Body -split '\r?\n')) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        $first = $line.TrimStart()
        return (@($script:ClaimHolderMarkers | Where-Object { $first.StartsWith($_, [System.StringComparison]::Ordinal) }).Count -gt 0)
    }
    return $false
}

# A comment counts as a RELEASE only when the marker OPENS it - the first non-empty line starts
# with the marker, which is exactly how the claim script's release wrote it.
# Before the fail-closed fix this was the same loose `-like` as the claim test, and the
# consequence was a real defect: any comment quoting the release marker (a process discussion on
# the issue, a report pasting the wording) silently cleared the holder, and every reader then
# saw an occupied task as free. A markdown blockquote (`> **...**`) is not a release either -
# TrimStart removes whitespace, never the `>`.
function Test-ClaimReleaseComment {
    param([string]$Body)

    if ([string]::IsNullOrWhiteSpace($Body)) { return $false }
    foreach ($line in ($Body -split '\r?\n')) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        $first = $line.TrimStart()
        return (@($script:ClaimReleaseMarkers | Where-Object { $first.StartsWith($_) }).Count -gt 0)
    }
    return $false
}

# The one holder scan, moved here from the claim script, the stalled-claim
# check and the old status script, which carried three
# byte-identical copies of it.
#
# -Comments takes what `gh issue view <n> --json comments` returns (objects with a `.body`),
# in GitHub's own chronological order. Returns the comment object, or $null when the issue is
# not currently claimed.
#
# Picks the FIRST claim comment after the most recent release comment, not simply "the newest
# claim comment". `gh` gives no compare-and-swap on labels, so two sessions can both observe an
# issue as free and both post a claim comment; naively taking the LAST claim comment would then
# report whichever session happened to write second as the holder, even though the "first claim
# wins" contract (branch atomicity) is about the first. In the ordinary case (claim, [release, claim]*) the two readings are identical;
# they differ only in the near-simultaneous double-claim case, where this one names the session
# that actually claimed first.
function Find-ClaimHolderComment {
    param([object[]]$Comments)

    $all = @($Comments)
    $lastReleaseIndex = -1
    for ($i = 0; $i -lt $all.Count; $i++) {
        if (Test-ClaimReleaseComment -Body ([string]$all[$i].body)) { $lastReleaseIndex = $i }
    }
    for ($i = $lastReleaseIndex + 1; $i -lt $all.Count; $i++) {
        if (Test-ClaimHolderComment -Body ([string]$all[$i].body)) { return $all[$i] }
    }
    return $null
}

# The branch history is part of the same claim wire format. A handoff is an additional
# comment, never a release or a second claim. The current holder scan above stays unchanged;
# this reader follows only a chain bound to that holder's comment ID and original branch.
function Get-ClaimCommentStableId($comment) {
    if ([string]$comment.url -match '#issuecomment-(\d+)$') { return $Matches[1] }
    return [string]$comment.id
}

# A real `gh issue view --json comments` comment carries the GraphQL node id
# (`IC_...`) in `.id` and the numeric database id only inside `.url`
# (`...#issuecomment-<number>`). Get-ClaimCommentStableId above always prefers the numeric
# form when a URL is present, so comparing an -ExpectedHolderCommentId against ONLY its
# result rejects the true holder's `.id` form whenever a URL exists - exactly the AC-1 gap a
# first attempt at this fix left open (it flipped which single form was accepted instead of
# accepting both). This checks both forms of the SAME comment before saying "match"; a
# caller-supplied id that names neither form of $comment is still refused, so a foreign
# holder's id (in either of its own forms) does not match by accident.
function Test-ClaimCommentIdMatches($comment, [string]$ExpectedId) {
    if (-not $comment -or [string]::IsNullOrWhiteSpace($ExpectedId)) { return $false }
    if ([string]$comment.id -eq $ExpectedId) { return $true }
    return (Get-ClaimCommentStableId $comment) -eq $ExpectedId
}

function Get-HandoffField([string]$body, [string]$name) {
    $m = [regex]::Match($body, "(?m)^$([regex]::Escape($name)):\s*(\S[^\r\n]*)\s*$")
    if (-not $m.Success) { throw "malformed task-branch-v1 handoff: missing $name" }
    return $m.Groups[1].Value.Trim()
}

function Read-TaskBranchHandoff([string]$body) {
    $opening = $body.TrimStart()
    if (@($script:ClaimHandoffMarkers | Where-Object { $opening.StartsWith($_) }).Count -eq 0) { return $null }
    if ((Get-HandoffField $body 'handoff-schema') -ne 'task-branch-v1') { throw 'unsupported task branch handoff schema' }
    $from = Get-HandoffField $body 'from-branch'
    $to = Get-HandoffField $body 'to-branch'
    if ($from -notmatch '^`([^`\r\n]+)`$' -or $to -notmatch '^`([^`\r\n]+)`$') { throw 'malformed task branch handoff names' }
    return [pscustomobject]@{
        HolderCommentId = Get-HandoffField $body 'holder-comment-id'
        Agent = Get-HandoffField $body 'agent'
        From = $from.Trim('`')
        To = $to.Trim('`')
        PR = Get-HandoffField $body 'pr'
        PRHead = Get-HandoffField $body 'pr-head'
        CandidateRef = Get-HandoffField $body 'candidate-ref'
        CandidateHead = Get-HandoffField $body 'candidate-head'
    }
}

function Find-TaskBranch {
    param([object[]]$Comments)
    $branch = $null
    $activeHolder = $null
    foreach ($comment in @($Comments)) {
        $body = [string]$comment.body
        if (Test-ClaimReleaseComment -Body $body) { $activeHolder = $null; continue }
        if (Test-ClaimHolderComment -Body $body) {
            if (-not $activeHolder) { $activeHolder = $comment }
            if (-not $branch -and $body -match $script:ClaimBranchPattern) { $branch = $Matches[1].Trim() }
            continue
        }
        $handoff = Read-TaskBranchHandoff $body
        if (-not $handoff -or -not $activeHolder) { continue }
        # Checked, not changed. `handoff.HolderCommentId` is written
        # by the claim script's branch handoff from `Get-ClaimCommentStableId $holder`
        # onto the SAME comment object this reads back with
        # `Get-ClaimCommentStableId $activeHolder` - one writer, one form, read with the same
        # function it was written with. There is no second field or copied literal to drift;
        # unlike an earlier defect (the claim script's old `-Release` compared against `.id`
        # directly instead of through this function), this comparison never bypassed the
        # stable-id helper.
        if ($handoff.HolderCommentId -ne (Get-ClaimCommentStableId $activeHolder)) { continue }
        $holderAgent = [regex]::Match([string]$activeHolder.body, $script:ClaimAgentPattern)
        if (-not $holderAgent.Success -or $handoff.Agent -ne $holderAgent.Groups[1].Value.Trim()) { continue }
        if ($handoff.From -ne $branch) { throw "task branch handoff chain is inconsistent: expected from-branch $branch" }
        $branch = $handoff.To
    }
    return $branch
}

# Returns the agent name from the claim comment that currently holds the issue, or $null when
# the issue is not currently claimed by anyone.
function Get-ClaimHolderAgent {
    param([object[]]$Comments)

    $holder = Find-ClaimHolderComment -Comments $Comments
    if (-not $holder) { return $null }
    $body = [string]$holder.body
    if ($body -match $script:ClaimAgentPattern) { return $Matches[1].Trim() }
    return $null
}

# Issue numbers a PR closes, from `gh pr view <n> --json closingIssuesReferences`. GitHub's own
# link graph is used rather than a regex over the PR body: the body's closing keyword is what
# CREATES the link, but the resolved graph is what survives an edit, a typo, or a reference to
# a moved issue.
#
# `-Repo owner/name` keeps only references into that repository. gh's reference
# carries `repository{id,name,owner{login}}` - never `nameWithOwner` - so the repository is
# rebuilt from owner.login + name; a reference that names no repository counts as local.
function Get-ClosingIssueNumbers {
    param([object]$PrJson, [string]$Repo)

    if (-not $PrJson) { return @() }
    $refs = $PrJson.closingIssuesReferences
    if (-not $refs) { return @() }
    $kept = @($refs | ForEach-Object { $_ } | Where-Object { $_.number })
    if ($Repo) {
        $kept = @($kept | Where-Object {
            $r = $_.repository
            $full = if ($r -and $r.nameWithOwner) { [string]$r.nameWithOwner }
                    elseif ($r -and $r.name -and $r.owner -and $r.owner.login) { "$($r.owner.login)/$($r.name)" }
                    else { $null }
            (-not $full) -or ($full -ieq $Repo)
        })
    }
    return @($kept | ForEach-Object { [int]$_.number })
}

# The issue numbers a PR's own title and body close by keyword (`Closes #N`,
# `fixes owner/name#N`), for a REST-only caller that has no closingIssuesReferences (a cloud
# session's token serves no GraphQL). A cross-repo reference counts only
# when it names -Repo; a bare `#N` is local.
function Get-ClosingIssueNumbersFromText {
    param([string]$Text, [string]$Repo)

    if ([string]::IsNullOrWhiteSpace($Text)) { return @() }
    $found = New-Object System.Collections.Generic.List[int]
    foreach ($m in [regex]::Matches($Text, '(?i)\b(?:close[sd]?|fix(?:e[sd])?|resolve[sd]?)\s*:?\s+(?:([\w.-]+/[\w.-]+))?#(\d+)\b')) {
        $named = $m.Groups[1].Value
        if ($named -and $Repo -and $named -ine $Repo) { continue }
        $n = [int]$m.Groups[2].Value
        if (-not $found.Contains($n)) { $found.Add($n) }
    }
    return @($found)
}

function New-ReviewSessionStamp {
    param([string]$Agent)

    $name = if ([string]::IsNullOrWhiteSpace($Agent)) { $script:UnknownAgentMarker } else { $Agent.Trim() }
    return "$($script:ReviewSessionStampPrefix) $name"
}

# Appends the stamp to a verdict body, preserving whatever the reviewer actually wrote. An
# empty body (an approve with no comment - gh-reviewer.ps1 allows that) becomes a body that is
# nothing but the stamp, which is exactly the point: after this, every verdict this project
# posts names a session.
function Add-ReviewSessionStamp {
    param([string]$Body, [string]$Agent)

    $stamp = New-ReviewSessionStamp -Agent $Agent
    if ([string]::IsNullOrWhiteSpace($Body)) { return $stamp }
    return ($Body.TrimEnd() + "`n`n" + $stamp)
}

# Returns the session name a verdict body was stamped with, or $null when it carries no stamp
# at all (posted outside scripts/gh-reviewer.ps1, or before the stamp existed).
function Get-ReviewSessionAgent {
    param([string]$Body)

    if ([string]::IsNullOrWhiteSpace($Body)) { return $null }
    if ($Body -match $script:ReviewSessionStampPattern) { return $Matches[1].Trim() }
    return $null
}

# Worker-side mirror of New-ReviewSessionStamp/Add-ReviewSessionStamp/Get-ReviewSessionAgent
# above: the worker calls these when opening its PR, next to its existing
# `rfg-implementer-model:` stamp (docs/protocol.md, docs/roles/worker.md step 4).
function New-ImplementerSessionStamp {
    param([string]$Agent)

    $name = if ([string]::IsNullOrWhiteSpace($Agent)) { $script:UnknownAgentMarker } else { $Agent.Trim() }
    return "$($script:ImplementerSessionStampPrefix) $name"
}

function Add-ImplementerSessionStamp {
    param([string]$Body, [string]$Agent)

    $stamp = New-ImplementerSessionStamp -Agent $Agent
    if ([string]::IsNullOrWhiteSpace($Body)) { return $stamp }
    return ($Body.TrimEnd() + "`n`n" + $stamp)
}

# Returns the session name a PR body was stamped with, or $null when it carries no stamp at
# all (opened before the stamp existed, or by tooling that does not yet write it) - a repeat
# rework round with no stamp is treated the same as "no prior agent identity is known",
# never a guess.
function Get-ImplementerSessionAgent {
    param([string]$Body)

    if ([string]::IsNullOrWhiteSpace($Body)) { return $null }
    if ($Body -match $script:ImplementerSessionStampPattern) { return $Matches[1].Trim() }
    return $null
}

# The whole of point (2) above, in one comparison. Case-insensitive and whitespace-trimmed
# because the agent name is a hand-typed convention ("worker-808-2026-08-26"), not an
# identifier any machine generates.
#
# Returns $false whenever either side is unknown: an unattributed verdict is a separate
# finding (see the notice check), never silently treated as proof of independence, and never
# treated as proof of self-approval either.
function Test-SameSessionAgent {
    param([string]$ReviewerAgent, [string]$ClaimHolderAgent)

    if ([string]::IsNullOrWhiteSpace($ReviewerAgent)) { return $false }
    if ([string]::IsNullOrWhiteSpace($ClaimHolderAgent)) { return $false }
    if ($ReviewerAgent.Trim() -eq $script:UnknownAgentMarker) { return $false }
    return ($ReviewerAgent.Trim().ToLowerInvariant() -eq $ClaimHolderAgent.Trim().ToLowerInvariant())
}

# A coarse, self-declared signal that an approving session IS the dispatcher
# itself, not an independently-spawned reviewer subagent. There is no enforced grammar for
# ANWISA_AGENT (docs/process/worker-brief-templates.md names only the fields a brief fills in, (Historical: tag anwisa-2.x-final.)
# never an id format) - what is actually followed today is docs/roles/dispatcher.md's own (Historical: tag anwisa-2.x-final.)
# instruction ("Set $env:ANWISA_AGENT with a win-* prefix") and precedent like a dispatcher
# comment signed "win-dispatcher". So this checks for the substring "dispatcher" in the
# stamped session name, case-insensitive - exactly as forgeable as every other signal this
# file already deals in (renaming the variable defeats it in one line), and read the same
# way: a visible trace for scripts/self-approval-notice-check.ps1's SELF-APPROVAL-SRC finding, (Historical: tag anwisa-2.x-final.)
# never proof that the dispatcher itself posted the verdict.
function Test-DispatcherSessionAgent {
    param([string]$Agent)

    if ([string]::IsNullOrWhiteSpace($Agent)) { return $false }
    if ($Agent.Trim() -eq $script:UnknownAgentMarker) { return $false }
    return ($Agent -match '(?i)dispatcher')
}

# True when any path in -Files (as returned by `gh pr view --json files`, i.e.
# objects carrying a `.path` string in POSIX-slash form) falls under `src/` at the repository
# root. Pure and PR-shape-only on purpose, same seam as Get-ClosingIssueNumbers above: the
# caller owns the `gh` call, this just answers the question over already-fetched JSON.
function Test-PrTouchesSrc {
    param([object[]]$Files)

    foreach ($f in @($Files)) {
        $path = [string]$f.path
        if ([string]::IsNullOrWhiteSpace($path)) { continue }
        if ($path -eq 'src' -or $path.StartsWith('src/')) { return $true }
    }
    return $false
}
