# What the PR gates read from a task: one list, used by the gates themselves
# (defect-triage-check.ps1) and by the PM pass (lib/triage.ps1 (Historical: tag anwisa-2.x-final.)
# Select-TriageNotReady), so a task in `status:next` is one no gate will redden for its body.
# scripts/tests/issue-body-requirements.tests.ps1 fails when a gate stops reading from here.
#
# The PR-side half of the list (`part of #N` in the body against `fix(#N)` in the commits and the
# title) is not a property of the task: the PR author writes both (the old launcher did it
# mechanically), linked-issue-check.ps1 reads them.

# Defects filed from this instant must carry the neighboring-cases section. Later
# than the instant that rule merged, so no defect filed before it is flagged for a section nobody
# was asked for.
$script:IssueBodyNeighborCasesFrom = [datetime]::Parse(
    '2026-09-04T00:00:00Z', [System.Globalization.CultureInfo]::InvariantCulture,
    [System.Globalization.DateTimeStyles]::RoundtripKind)

# Matched case-insensitively on any line, with markdown heading/bullet decoration allowed in front:
# the form field's label ("class of defect") and the shorter "neighboring cases" both count, in
# English only.
$script:IssueBodyNeighborCasesPattern = "(?im)^[\s>#*_-]*(defect\s+class|class\s+of\s+(?:the\s+)?defect|neighbou?r(?:ing)?\s+cases)"

# The requirements by id: what the gate needs, and the line a PM or worker reads when it is missing.
$script:IssueBodyRequirements = @(
    [pscustomobject]@{ Id = 'neighbor-cases'; Reader = 'reviewer'; Missing = 'no "Neighbouring cases" section (type:defect)' }
    # No PR gate reads the milestone since roadmap-link was removed; only the PM pass repairs it.
    [pscustomobject]@{ Id = 'milestone'; Reader = 'PM pass'; Missing = 'no milestone; inherit an open source milestone or request controller assignment' }
    # Scope 'loop': read by the loop's scripts (issue-intake at filing; the old launcher at claim), never by
    # the PM pass or the PM agent - an open choice needs the owner, the marker is a one-word edit by the author.
    [pscustomobject]@{ Id = 'open-choice'; Scope = 'loop'; Reader = 'issue-intake'; Missing = 'unresolved choice between options (the owner''s decision must be recorded in the issue body)' }
    [pscustomobject]@{ Id = 'post-merge-unmarked'; Scope = 'loop'; Reader = 'issue-intake'; Missing = 'an "after merge" item without the "observation" mark (the PR closes the task anyway)' }
    [pscustomobject]@{ Id = 'live-checks'; Scope = 'loop'; Reader = 'issue-intake'; Missing = 'no "Live checks" section (enter 0 when no live check is needed)' }
)

# An unresolved choice, in the words tasks were written with: "AC-1 or AC-2", "choice ... is the owner's",
# "the choice ... is the owner's". Quoted/backticked text is not a statement of the task and is dropped first.
$script:IssueBodyOpenChoicePattern = "(?i)\bAC-\d+\s*or\s*AC-\d+|choice[^.\n]{0,80}(?:is|belongs to)\s+(?:the\s+)?owner|owner'?s\s+choice"
# A recorded decision, as a line of its own in the body (a comment does not count).
$script:IssueBodyDecisionPattern = "(?im)^[\s>#*_-]*(?:owner\s+decision|decision)\s*[:\-—]\s*\S"
# An acceptance item (`AC-N`, or a checkbox) that waits for something after the merge.
$script:IssueBodyPostMergePattern = "(?i)after\s+(?:the\s+)?merge|post-?merge"
$script:IssueBodyObservationPattern = "(?i)observation"

# Pure: the body without inline code, "..." and guillemet-quoted (U+00AB ... U+00BB) spans.
function Remove-IssueBodyQuotedText {
    param([AllowNull()][string]$Body)
    $t = [regex]::Replace([string]$Body, '```[\s\S]*?```', ' ')
    $t = [regex]::Replace($t, '`[^`\n]*`', ' ')
    $t = [regex]::Replace($t, '\u00AB[^\u00BB\n]*\u00BB', ' ')
    return [regex]::Replace($t, '"[^"\n]*"', ' ')
}

# Pure: the loop-scope requirement ids a task body misses.
function Get-IssueBodyLoopGaps {
    param([AllowNull()][string]$Body)
    $text = Remove-IssueBodyQuotedText -Body $Body
    $gaps = [System.Collections.Generic.List[string]]::new()
    if ($text -match $script:IssueBodyOpenChoicePattern -and $text -notmatch $script:IssueBodyDecisionPattern) { $gaps.Add('open-choice') }
    # These two headings identify the Sortie task template. Older copies used either
    # of the two run headings, so both still satisfy the section requirement.
    $sections = [regex]::Replace($text, '(?s)<!--.*?-->', '')
    if ($sections -match '(?im)^#{2,6}[ \t]+Acceptance criteria[ \t]*\r?$' -and
        $sections -match '(?im)^#{2,6}[ \t]+Baseline[ \t]*\r?$' -and
        $sections -notmatch '(?im)^#{2,6}[ \t]+Live (?:checks|(?:\u0053tudio )?runs)[ \t]*\r?$') {
        $gaps.Add('live-checks')
    }
    foreach ($line in @($text -split "`r?`n")) {
        if ($line -notmatch '^\s*(?:[-*+]\s*(?:\[[ xX]\]\s*)?)?(?:\*\*)?AC-\d+|^\s*[-*+]\s*\[[ xX]\]') { continue }
        if ($line -match $script:IssueBodyPostMergePattern -and $line -notmatch $script:IssueBodyObservationPattern) { $gaps.Add('post-merge-unmarked'); break }
    }
    return @($gaps)
}

# The mark the pass appends to an AC item that waits for something after the merge.
# English now; $script:IssueBodyObservationPattern still accepts the legacy Russian mark.
$script:IssueBodyObservationMark = ' (observation, does not hold the task)'

# Pure: the body with the observation mark appended to every unmarked post-merge AC item,
# the mechanical fix of the 'post-merge-unmarked' gap. Lines inside ``` fences are left alone.
function Add-IssueBodyObservationMarks {
    param([AllowNull()][string]$Body)
    $inFence = $false
    $out = foreach ($line in @(([string]$Body) -split "`r?`n")) {
        if ($line -match '^\s*```') { $inFence = -not $inFence; $line; continue }
        if ($inFence) { $line; continue }
        if (@(Get-IssueBodyLoopGaps -Body $line) -contains 'post-merge-unmarked') { $line.TrimEnd() + $script:IssueBodyObservationMark } else { $line }
    }
    return ($out -join "`n")
}

# Pure: the claim-time answer for a task row {labels, body}. Only a `status:next` task is checked.
# The unmarked post-merge item is repaired by the pass itself (FixCalls: body edit + comment, the task stays
# queued); what code cannot repair (an open choice) is Gaps: the gh calls move it to `status:backlog` with a
# "body not ready: ..." comment. Returns {Gaps; Reason; Calls; FixCalls}.
function Get-IssueBodyClaimRefusal {
    param([Parameter(Mandatory = $true)]$Issue, [Parameter(Mandatory = $true)][int]$Number, [Parameter(Mandatory = $true)][string]$Repo)
    $names = @(Get-IssueBodyLabelNames -Labels $Issue.labels)
    $gaps = if ($names -contains 'status:next') { @(Get-IssueBodyLoopGaps -Body ([string]$Issue.body)) } else { @() }
    $fixCalls = @()
    if ($gaps -contains 'post-merge-unmarked') {
        $marked = Add-IssueBodyObservationMarks -Body ([string]$Issue.body)
        if (@(Get-IssueBodyLoopGaps -Body $marked) -notcontains 'post-merge-unmarked') {
            $fixCalls = @(
                , @('issue', 'edit', "$Number", '--repo', $Repo, '--body', $marked)
                , @('issue', 'comment', "$Number", '--repo', $Repo, '--body', "Loop: appended ``$($script:IssueBodyObservationMark.Trim())`` to the after-merge item, the task stays in ``status:next``. If this is a real merge condition, remove the mark from the body.")
            )
            $gaps = @($gaps | Where-Object { $_ -ne 'post-merge-unmarked' })
        }
    }
    if ($gaps.Count -eq 0) { return [pscustomobject]@{ Gaps = @(); Reason = ''; Calls = @(); FixCalls = $fixCalls } }
    $reason = Format-IssueBodyGaps -Gaps $gaps
    $calls = @(
        , @('issue', 'edit', "$Number", '--repo', $Repo, '--add-label', 'status:backlog', '--remove-label', 'status:next')
        , @('issue', 'comment', "$Number", '--repo', $Repo, '--body', "Loop: ``status:backlog``, no agent started. Body not ready: $reason. Handed to the PM: the PM edits the body, back to ``status:next`` only after the edit.")
    )
    return [pscustomobject]@{ Gaps = $gaps; Reason = $reason; Calls = $calls; FixCalls = $fixCalls }
}

# Pure: label names of a gh row; entries are {name} objects or plain strings.
function Get-IssueBodyLabelNames {
    param($Labels)
    return @(@($Labels) | ForEach-Object { if ($_ -and $_.name) { [string]$_.name } elseif ($_) { [string]$_ } } | Where-Object { $_ })
}

# Pure: whether the body carries the neighboring-cases section.
function Test-IssueBodyNeighborCases {
    param([AllowNull()][string]$Body)
    return ([string]$Body -match $script:IssueBodyNeighborCasesPattern)
}

# Pure: reviewer sections may contain subheadings. Accepted neighbour sections also
# use paragraph labels, optionally bold, with content on the same line or following lines.
# A paragraph-label section ends at the next heading; a heading section at its next peer.
function Get-PrBodyReviewSection {
    param([string]$Body, [string]$Heading, [switch]$AllowParagraphLabel)
    $level = 0
    $content = [System.Collections.Generic.List[string]]::new()
    foreach ($line in @($Body -split '\r?\n')) {
        if ($line -match '^\s{0,3}(#{1,6})\s+(.+?)\s*#*\s*$') {
            $headingLevel = $Matches[1].Length
            $title = $Matches[2]
            if ($level -and $headingLevel -le $level) { break }
            if (-not $level -and $title -match $Heading) { $level = $headingLevel; continue }
        }
        if (-not $level -and $AllowParagraphLabel -and
            $line -match ('(?i)^\s*(?:\*\*)?(?:' + $Heading + ')\s*(?:\*\*)?\s*:\s*(?:\*\*)?(.*)$')) {
            $level = 7
            $content.Add($Matches[1])
            continue
        }
        if ($level) { $content.Add($line) }
    }
    return ($content -join "`n").Trim()
}

# Pure: the PR-side half of the same rule (docs/roles/reviewer.md, "A PR closing a type:defect").
# Status of the PR body's neighbor-cases section: 'ok' (a per-neighbour list item, or the "class = one
# case, because ..." line), 'no-section', 'empty-section'. The section runs to the next markdown heading.
function Get-PrBodyNeighborCasesStatus {
    param([AllowNull()][string]$Body)
    $inSection = $false
    $found = $false
    foreach ($line in @(([string]$Body) -split "`r?`n")) {
        if ($line -match '^\s{0,3}#{1,6}\s') {
            $inSection = ($line -match '(?i)neighbou?r(?:ing)?\s+cases')
            if ($inSection) { $found = $true }
            continue
        }
        if (-not $inSection) { continue }
        # The one-case line, in English.
        if ($line -match '(?i)class\s*=\s*one\s+case,?\s+because\s+\S') { return 'ok' }
        if ($line -match '^\s*(?:[-*+]|\d+[.)])\s+\S') { return 'ok' }
    }
    if ($found) { return 'empty-section' }
    return 'no-section'
}

# The legacy no-roadmap exemption applies only to issues created before this UTC cutoff.
# New issues require a milestone; unknown creation dates do not establish legacy status.
$script:IssueRoadmapMilestoneFrom = [datetime]::Parse(
    '2026-11-04T00:00:00Z', [System.Globalization.CultureInfo]::InvariantCulture,
    [System.Globalization.DateTimeStyles]::RoundtripKind)

# Pure: a milestone, or a legacy no-roadmap issue created before the cutoff.
# -Milestone is the gh milestone field; -CreatedAt accepts REST or GraphQL timestamps.
function Test-IssueRoadmapLinked {
    param($Milestone, $Labels, $CreatedAt)
    if ($Milestone -and (($Milestone.title) -or ($Milestone -is [string] -and $Milestone))) { return $true }
    if (@(Get-IssueBodyLabelNames -Labels $Labels) -notcontains 'no-roadmap') { return $false }
    # ConvertFrom-Json may return a DateTime; preserve its timezone before comparing.
    if ($CreatedAt -is [datetime]) { return ($CreatedAt.ToUniversalTime() -lt $script:IssueRoadmapMilestoneFrom) }
    if ($CreatedAt -is [datetimeoffset]) { return ($CreatedAt.UtcDateTime -lt $script:IssueRoadmapMilestoneFrom) }
    $created = [datetime]::MinValue
    $known = [datetime]::TryParse([string]$CreatedAt, [cultureinfo]::InvariantCulture,
        [System.Globalization.DateTimeStyles]::AdjustToUniversal -bor [System.Globalization.DateTimeStyles]::AssumeUniversal, [ref]$created)
    return ($known -and $created -lt $script:IssueRoadmapMilestoneFrom)
}

# Pure: the requirement ids a task still misses. Issue: {labels, milestone, body, createdAt}.
function Get-IssueBodyGaps {
    param([Parameter(Mandatory = $true)]$Issue, [Nullable[datetime]]$NeighborCasesFromUtc)
    $from = if ($NeighborCasesFromUtc) { $NeighborCasesFromUtc.ToUniversalTime() } else { $script:IssueBodyNeighborCasesFrom }
    $names = @(Get-IssueBodyLabelNames -Labels $Issue.labels)
    $gaps = [System.Collections.Generic.List[string]]::new()
    if ($names -contains 'type:defect') {
        $created = [datetime]::MinValue
        $known = [datetime]::TryParse([string]$Issue.createdAt, [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal -bor [System.Globalization.DateTimeStyles]::AssumeUniversal, [ref]$created)
        if ((-not $known -or $created -ge $from) -and -not (Test-IssueBodyNeighborCases -Body ([string]$Issue.body))) { $gaps.Add('neighbor-cases') }
    }
    if (-not (Test-IssueRoadmapLinked -Milestone $Issue.milestone -Labels $Issue.labels -CreatedAt $Issue.createdAt)) { $gaps.Add('milestone') }
    return @($gaps)
}

# Pure: gh calls that repair the gaps code can repair, {Calls; Fixed; Left}. A defect with no
# neighboring-cases section gets a stub appended to its body; a missing milestone is put when the caller
# knows the current one. The comment says what was fixed.
function Get-IssueBodyGapRepair {
    param([Parameter(Mandatory = $true)][int]$Number, [Parameter(Mandatory = $true)][string]$Repo, [string[]]$Gaps = @(), [string]$Body = '', [string]$CurrentMilestone = '')
    $calls = [System.Collections.Generic.List[object]]::new()
    $fixed = [System.Collections.Generic.List[string]]::new()
    $left = [System.Collections.Generic.List[string]]::new()
    $edit = @('issue', 'edit', "$Number", '--repo', $Repo)
    $touch = $false
    foreach ($g in @($Gaps)) {
        if ($g -eq 'neighbor-cases') {
            $stub = "`n`n## Neighbouring cases`n`nStub (automatic): the defect class and the neighbouring cases are not described yet - fill them in when taking the task."
            $edit += @('--body', ([string]$Body + $stub)); $touch = $true; $fixed.Add($g)
        }
        elseif ($g -eq 'milestone' -and $CurrentMilestone) { $edit += @('--milestone', $CurrentMilestone); $touch = $true; $fixed.Add($g) }
        else { $left.Add($g) }
    }
    if ($touch) {
        $calls.Add($edit)
        $calls.Add(@('issue', 'comment', "$Number", '--repo', $Repo, '--body', "PM: card repaired, stays in ``status:next`` (was: $(Format-IssueBodyGaps -Gaps @($fixed)))."))
    }
    return [pscustomobject]@{ Calls = $calls.ToArray(); Fixed = @($fixed); Left = @($left) }
}

# Pure: the human line for a list of gap ids (the reason of a `status:backlog` move).
function Format-IssueBodyGaps {
    param([string[]]$Gaps)
    $lines = foreach ($g in @($Gaps)) { ($script:IssueBodyRequirements | Where-Object { $_.Id -eq $g } | Select-Object -First 1).Missing }
    return (@($lines | Where-Object { $_ }) -join '; ')
}
