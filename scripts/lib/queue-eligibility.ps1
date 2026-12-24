# Shared queue-eligibility rules - "what can be picked up right now".
#
# Before this file, the same three rules (held labels, exception labels, lane:* pin) lived
# only inside the old status script's own Select-QueueHead, and a second reader
# (scripts/next-tasks.ps1) needs the identical filter. (Historical: tag anwisa-2.x-final.)
# A rule lives in one place, following DRY and KISS - so
# this file is the ONE place the filter is written, dot-sourced by both
# callers (grep for a second implementation of this filter and find none).
#
# `blocked` was removed from the exception-label list below. Under the
# old model a blocked issue was moved to `status:backlog` with the `blocked` label as its
# named exception - a denormalized copy of a fact the tracker's native blocked-by relation
# already carries (same "one fact, one place" principle that removed the `v:*`
# labels for milestones). Under the new model a blocked issue STAYS in `status:next` and is
# excluded from this function's output by computation - Test-IssueHasOpenBlocker below reads
# the native relation's live `state` directly, the same field
# scripts/blocked-triage-check.ps1 already reads for its own checks. The moment the last (Historical: tag anwisa-2.x-final.)
# blocker closes, the issue reappears in the next call's output with no label to remove and
# nothing to remember - unblocking is automatic by construction.
# `umbrella` is a queue exception: a parent issue records the overall outcome,
# while its child issues carry the actionable work. Status labels on that parent are not queue
# instructions; the lightweight blocked-triage check reports stale status labels for cleanup.
#
# CALLER CONTRACT: `Get-EligibleQueueIssues` expects each issue object to carry `.number`,
# `.title`, `.labels` (array of `{name}`), and - when the caller wants the open-blocker
# exclusion applied - `.blockedBy` in the exact shape `gh issue list --json ...,blockedBy`
# returns (`{ nodes: [{number,state,...}], totalCount }`). A caller that does not request
# `blockedBy` in its own `--json` field list simply gets an issue object with no `blockedBy`
# property at all; Test-IssueHasOpenBlocker treats that the same as "no relation" (never
# blocked), so omitting the field degrades to the label-only filter rather than throwing.

# Labels that hold an issue (both status:in-progress and status:review, not just the first).
$script:HeldLabels = @("status:in-progress", "status:review")

# Queue-entry exceptions from docs/roles/worker.md: an issue carrying one of these is not a
# candidate for launch_worker, whatever its status label says. `blocked` is deliberately NOT
# here (see header above). `lane:mac`/`lane:research` are not named here either:
# both are retired (docs/roles/worker.md), and the wildcard match below already keeps any
# lane:*-labeled issue - retired or not - out of queue selection without this array needing
# to name either literal label. `frozen` was removed: the label
# is retired - waiting is now `status:backlog` plus a
# wake-condition first line in the issue body, not a label - so it can never again be applied
# and this array never needed to name it as a live exception.
#
# `journal` is here as belt-and-braces (chosen over a new triage condition): the label
# itself carries no mechanical force on its own - it is purely documentary/findability, same
# as `digest` (`digest`'s identical gap is left untouched, a separate pre-existing asymmetry).
# Without this entry, a journal-sink issue that has `status:next` put back on it by hand, or
# by a future triage helper that does not know about this class, would silently re-enter the
# claimable queue with nothing going red and no gate in between.
#
# No label for "not triaged": the queue takes only `status:next`, so an issue with no
# `status:*` is never picked and needs no exception here - the PM pass gives it a status.
#
# Sortie probe window: an issue carrying one of the three probe state labels belongs
# to the Sortie runtime, so the current loop must not claim it too (double work). TO REVERT when
# the probe ends: drop the three "probe:sortie*" entries and record the undo on the probe issue.
$script:QueueExceptionLabels = @("needs-owner", "debt:accepted", "journal", "umbrella", "probe:sortie", "probe:sortie-review", "probe:sortie-done")
# 3.1 rename: the renamed probe labels hold an issue too; their names live in the map.
. (Join-Path $PSScriptRoot 'label-names.ps1')
$script:QueueExceptionLabels = @(Get-AnwisaLabelReadNames -Names $script:QueueExceptionLabels)

# True when at least one native blocked-by relation on this issue is still OPEN. A missing
# `.blockedBy` property, a `totalCount` of zero, or every node already CLOSED all read as "not
# blocked" - the same "silence is the safe default" posture
# scripts/blocked-triage-check.ps1 already uses for incomplete relation data. (Historical: tag anwisa-2.x-final.)
function Test-IssueHasOpenBlocker($issue) {
    if (-not $issue.blockedBy) { return $false }
    $nodes = @(if ($issue.blockedBy.nodes) { $issue.blockedBy.nodes } else { @() })
    return (@($nodes | Where-Object { $_.state -eq "OPEN" })).Count -gt 0
}

# `wave:N` label -> integer; unwaved issues sort last (99), same default
# the old status script's Select-QueueHead already used before this file existed.
function Get-IssueWave($labels) {
    $wave = 99
    foreach ($l in @($labels)) { if ($l -match '^wave:(?<w>\d+)$') { $wave = [int]$Matches['w'] } }
    return $wave
}

# The filter itself: held, exception-labeled, lane-pinned, or open-blocked issues are dropped;
# everything else comes back as a plain {Number, Title, Wave} record, unsorted - callers that
# want the deterministic order call Sort-QueueCandidates (or Select-QueueHead) below.
function Get-EligibleQueueIssues($issues) {
    $candidates = @()
    foreach ($i in @($issues)) {
        $labels = @($i.labels | ForEach-Object { $_.name })
        if ($labels | Where-Object { $script:HeldLabels -contains $_ }) { continue }
        if ($labels | Where-Object { $script:QueueExceptionLabels -contains $_ }) { continue }
        if ($labels | Where-Object { $_ -like "lane:*" }) { continue }
        if (Test-IssueHasOpenBlocker $i) { continue }
        $candidates += [pscustomobject]@{
            Number = [int]$i.number
            Title  = [string]$i.title
            Wave   = Get-IssueWave $labels
        }
    }
    return $candidates
}

# The issues Get-EligibleQueueIssues drops for an open blocker ONLY (held, exception-labeled
# and lane-pinned ones are dropped on purpose and stay out). {Number, Title, Wave, Labels, Blockers}, Blockers
# = numbers of the OPEN blocked-by nodes. The loop names them in its pass (`skip: blocked-by #N`).
function Get-BlockedQueueIssues($issues) {
    $blocked = @()
    foreach ($i in @($issues)) {
        $labels = @($i.labels | ForEach-Object { $_.name })
        if ($labels | Where-Object { $script:HeldLabels -contains $_ }) { continue }
        if ($labels | Where-Object { $script:QueueExceptionLabels -contains $_ }) { continue }
        if ($labels | Where-Object { $_ -like "lane:*" }) { continue }
        if (-not (Test-IssueHasOpenBlocker $i)) { continue }
        $blocked += [pscustomobject]@{
            Number   = [int]$i.number
            Title    = [string]$i.title
            Wave     = Get-IssueWave $labels
            Labels   = $labels
            Blockers = @($i.blockedBy.nodes | Where-Object { $_.state -eq 'OPEN' } | ForEach-Object { [int]$_.number })
        }
    }
    return $blocked
}

# Deterministic order: wave ascending, then issue number ascending - the tie-break
# the old status script's Select-QueueHead already used, kept identical here so a
# caller that sorts the whole list (scripts/next-tasks.ps1) and a caller that only wants the (Historical: tag anwisa-2.x-final.)
# head (Select-QueueHead below) can never disagree on order.
function Sort-QueueCandidates($candidates) {
    return @($candidates | Sort-Object Wave, Number)
}

# The deterministic queue head - same contract the old status script's own
# Select-QueueHead had before this file existed: $null when nothing is eligible, otherwise the
# single {Number, Title, Wave} record Sort-QueueCandidates ranks first.
function Select-QueueHead($issues) {
    $sorted = Sort-QueueCandidates (Get-EligibleQueueIssues $issues)
    if ($sorted.Count -eq 0) { return $null }
    return $sorted[0]
}
