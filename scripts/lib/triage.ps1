# PM triage of agent-filed tasks: the pure parts, no gh calls.
#
#   - Get-TriageTokens / Get-TriageDuplicateCandidates: the deterministic duplicate search the
#     packet hands the PM (shared file names, `Verb-Noun` function names, issue references,
#     intake fingerprint), so the PM does not search on its own.
#   - ConvertTo-TriagePlan: the PM's structured answer -> the exact gh calls. Labels and
#     comments are put by code from that answer, never by the model by hand.
#   - Test-TriageDue / Set-TriageRan / New-TriageBrief (items 2, 2a): when the factory loop
#     starts the PM triage session (hourly, or in the same pass for an urgent item) and its brief.
#
# Requires lib/issue-intake.ps1 (Get-IntakeFingerprint) to be dot-sourced first.

. (Join-Path $PSScriptRoot 'issue-body-requirements.ps1')
. (Join-Path $PSScriptRoot 'claim-holder.ps1')
. (Join-Path $PSScriptRoot 'supplier-repo.ps1')
. (Join-Path $PSScriptRoot 'status-labels.ps1')
. (Join-Path $PSScriptRoot 'queue-removal-guard.ps1')

$script:TriageDecisions = @('next', 'backlog', 'duplicate-of', 'already-fixed-by', 'close', 'not-ready', 'absorbed-by')

# There is no triage label. An issue awaits the PM when it
# is open and carries no `status:*` label, whoever filed it; these kinds are never dispatched and
# never wait for triage.
$script:TriageSkipLabels = @('umbrella', 'digest', 'journal', 'needs-owner', 'process-cost')

# The watchdog is red for an untriaged issue older than this.
$script:TriageStaleHours = 2

# Pure: label names of a gh row; entries are {name} objects or plain strings.
function Get-TriageLabelNames {
    param($Labels)
    return @(@($Labels) | ForEach-Object { if ($_ -and $_.name) { [string]$_.name } elseif ($_) { [string]$_ } } | Where-Object { $_ })
}

# Pure: whether an issue with these labels waits for the PM - no status:* and not a skipped kind.
function Test-TriageUntriaged {
    param($Labels)
    $names = @(Get-TriageLabelNames -Labels $Labels)
    # The retired label is not a status (lib/status-labels.ps1): an issue still wearing it is untriaged.
    if (@($names | Where-Object { Test-QueueStatusLabel $_ }).Count -gt 0) { return $false }
    return (@($names | Where-Object { $script:TriageSkipLabels -contains $_ }).Count -eq 0)
}

# Pure: the untriaged issues the loop's script places in status:backlog itself - no
# status:* and not a skipped kind (Test-TriageUntriaged), minus the urgent ones (they keep the urgent
# path). A main-repair issue is born with status:next, so it is never untriaged. Rows: {number, labels, body}.
function Select-TriagePlaceable {
    param([object[]]$Issues = @())
    return @(Select-TriageUntriaged -Issues $Issues | Where-Object { -not (Get-IntakeUrgentReason -Body ([string]$_.body)) })
}

# Pure: the open issues awaiting the PM. Rows: {number, labels, ...}.
function Select-TriageUntriaged {
    param([object[]]$Issues = @())
    return @(@($Issues) | Where-Object { $_ -and (Test-TriageUntriaged -Labels $_.labels) })
}

# Pure: the queued tasks (status:next) whose body or milestone a PR gate will read as a
# hole - the list is scripts/lib/issue-body-requirements.ps1, the gates' own. Rows: {number, title,
# labels, milestone, body, createdAt}; returns {Number; Title; Gaps}. The PM pass writes the missing
# part itself, or answers `not-ready` (back to status:backlog with the reason).
function Select-TriageNotReady {
    param([object[]]$Issues = @())
    $out = foreach ($i in @($Issues)) {
        if (-not $i) { continue }
        $names = @(Get-TriageLabelNames -Labels $i.labels)
        if ($names -notcontains 'status:next') { continue }
        if (@($names | Where-Object { $script:TriageSkipLabels -contains $_ }).Count -gt 0) { continue }
        $gaps = @(Get-IssueBodyGaps -Issue $i)
        if ($gaps.Count -gt 0) { [pscustomobject]@{ Number = [int]$i.number; Title = [string]$i.title; Gaps = $gaps } }
    }
    return @($out)
}

# Pure: untriaged issues older than -StaleHours, across any number of repos. Rows:
# {number, labels, createdAt}; -Repo is stamped on the result. Non-empty = red for the PM.
function Select-TriageStale {
    param(
        [object[]]$Issues = @(),
        [string]$Repo = '',
        [datetime]$NowUtc = [datetime]::UtcNow,
        [double]$StaleHours = $script:TriageStaleHours
    )
    $out = foreach ($i in @(Select-TriageUntriaged -Issues $Issues)) {
        $created = [datetime]::MinValue
        if (-not [datetime]::TryParse([string]$i.createdAt, [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal -bor [System.Globalization.DateTimeStyles]::AssumeUniversal, [ref]$created)) { continue }
        if (($NowUtc.ToUniversalTime() - $created).TotalHours -gt $StaleHours) {
            [pscustomobject]@{ Repo = $Repo; Number = [int]$i.number; Title = [string]$i.title; CreatedAt = $created }
        }
    }
    return @($out)
}

# ---------------------------------------------------------------- holds
# Two kinds of "the task exists and the work stands still", decided by the PM in every pass (the
# owner does not take part in the production loop): a stale claim (status:in-progress/review, no
# live agent, no activity for 45+ minutes) and an open PR held by its task sitting in status:backlog.
# Code builds both lists; the PM decides each, with a reason - "leave it" is not an option.

$script:TriageHoldDecisions = @('release-claim', 'pr-to-next', 'pr-close')
$script:TriageClaimStaleMinutes = 45
# Marker of the comment the plan posts when a stale claim is released: counting it gives "second time in a row".
# Written and matched in English only.
$script:TriageReleaseMarker = 'PM, stale claim'
$script:TriageReleaseMarkers = @($script:TriageReleaseMarker)
# The PM triage comment prefix and its "stays in backlog" form, English only.
$script:TriagePmMarkers = @('PM, triage')
$script:TriagePmStaysMarkers = @('PM, triage: stays in `status:backlog`')
# Comments written before 3.1 carry a parenthesised issue number after the prefix
# ("PM, triage (#<n>): stays in ..."); they are matched without it.
$script:TriagePmLegacyPrefixPattern = '^PM, triage \(#\d+\):'

# Pure: whether a text opens with any of -Prefixes (ordinal).
function Test-TriageStartsWithAny {
    param([AllowNull()][string]$Text, [string[]]$Prefixes)
    if (-not $Text) { return $false }
    return (@($Prefixes | Where-Object { $Text.StartsWith($_, [StringComparison]::Ordinal) }).Count -gt 0)
}

# Pure: whether a comment body carries the stale-claim release marker.
function Test-TriageReleaseComment {
    param([AllowNull()][string]$Body)
    $text = [string]$Body
    return (@($script:TriageReleaseMarkers | Where-Object { $text.Contains($_) }).Count -gt 0)
}

# Pure: the issue numbers a PR text closes or tranches (`Closes #N`, `part of #N`, `Fixes o/r#N`).
function Get-TriagePrIssueRefs {
    param([AllowNull()][string]$Text)
    $out = foreach ($m in [regex]::Matches([string]$Text, '(?i)\b(?:close[sd]?|fix(?:e[sd])?|resolve[sd]?|part\s+of)\s+(?:[\w.\-]+/[\w.\-]+)?#(?<n>\d+)')) { [int]$m.Groups['n'].Value }
    return @($out | Select-Object -Unique)
}

# Pure: the holder agent id of the newest holder comment ('' when none). Comments: {body}.
function Get-TriageClaimHolder {
    param([object[]]$Comments = @())
    # The claim markers of lib/claim-holder.ps1.
    $markers = @(Get-ClaimMarkers)
    $holders = @(@($Comments) | Where-Object { $b = [string]$_.body; $_ -and @($markers | Where-Object { $b.Contains($_) }).Count -gt 0 })
    if ($holders.Count -eq 0) { return '' }
    $m = [regex]::Match([string]$holders[-1].body, (Get-ClaimAgentPattern))
    if ($m.Success) { return $m.Groups[1].Value } else { return '' }
}

function ConvertTo-TriageUtc($Value) {
    $t = [datetime]::MinValue
    if ([datetime]::TryParse([string]$Value, [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal -bor [System.Globalization.DateTimeStyles]::AssumeUniversal, [ref]$t)) { return $t }
    return [datetime]::MinValue
}

# Pure: held issues with no sign of life. Issues: {number, title, labels, updatedAt, comments}; Prs:
# {number, body, headRefName, updatedAt, commits[{committedDate}]}. Last activity = the latest of the
# issue update (comments, labels), its PRs' updates and their commits. -AliveAgents: holder ids whose
# process still runs (a live agent is never stale). Rows: {Repo, Number, Title, Label, Holder,
# LastActivity, IdleMinutes, Prs, PriorReleases}.
function Select-TriageStaleClaims {
    param(
        [object[]]$Issues = @(),
        [object[]]$Prs = @(),
        [string]$Repo = '',
        [datetime]$NowUtc = [datetime]::UtcNow,
        [double]$StaleMinutes = $script:TriageClaimStaleMinutes,
        [string[]]$AliveAgents = @()
    )
    $out = foreach ($i in @($Issues)) {
        if (-not $i) { continue }
        $names = @(Get-TriageLabelNames -Labels $i.labels)
        $label = @($names | Where-Object { $_ -in 'status:in-progress', 'status:review' } | Select-Object -First 1)
        if ($label.Count -eq 0) { continue }
        $n = [int]$i.number
        $holder = Get-TriageClaimHolder -Comments @($i.comments)
        if ($holder -and $AliveAgents -contains $holder) { continue }
        $last = ConvertTo-TriageUtc $i.updatedAt
        $prNums = [System.Collections.Generic.List[int]]::new()
        foreach ($c in @($i.comments)) { if ($c) { $t = ConvertTo-TriageUtc $c.createdAt; if ($t -gt $last) { $last = $t } } }
        foreach ($p in @($Prs)) {
            if (-not $p -or (Get-TriagePrIssueRefs -Text ([string]$p.body)) -notcontains $n) { continue }
            $prNums.Add([int]$p.number)
            $t = ConvertTo-TriageUtc $p.updatedAt; if ($t -gt $last) { $last = $t }
            foreach ($c in @($p.commits)) { if ($c) { $t = ConvertTo-TriageUtc $c.committedDate; if ($t -gt $last) { $last = $t } } }
        }
        $idle = ($NowUtc.ToUniversalTime() - $last).TotalMinutes
        if ($idle -le $StaleMinutes) { continue }
        $prior = @(@($i.comments) | Where-Object { $_ -and (Test-TriageReleaseComment -Body ([string]$_.body)) }).Count
        [pscustomobject]@{ Repo = $Repo; Number = $n; Title = [string]$i.title; Label = $label[0]; Holder = $holder; LastActivity = $last
            IdleMinutes = [int][math]::Floor($idle); Prs = @($prNums); PriorReleases = $prior }
    }
    return @($out)
}

# Pure: open PRs whose task is open in status:backlog (the loop reads that as "waits for the owner" and
# leaves the PR alone). BacklogIssues: open issues carrying status:backlog {number, title, labels}.
# Rows: {Repo, Pr, PrTitle, Issue, IssueTitle, AgeHours, LastActivity}.
function Select-TriageBacklogPrs {
    param([object[]]$BacklogIssues = @(), [object[]]$Prs = @(), [string]$Repo = '', [datetime]$NowUtc = [datetime]::UtcNow)
    $byNum = @{}
    foreach ($i in @($BacklogIssues)) { if ($i -and (Get-TriageLabelNames -Labels $i.labels) -contains 'status:backlog') { $byNum[[int]$i.number] = $i } }
    $out = foreach ($p in @($Prs)) {
        if (-not $p) { continue }
        foreach ($n in @(Get-TriagePrIssueRefs -Text "$($p.title)`n$($p.body)")) {
            if (-not $byNum.ContainsKey($n)) { continue }
            $created = ConvertTo-TriageUtc $p.createdAt
            [pscustomobject]@{ Repo = $Repo; Pr = [int]$p.number; PrTitle = [string]$p.title; Issue = $n; IssueTitle = [string]$byNum[$n].title
                AgeHours = [math]::Round(($NowUtc.ToUniversalTime() - $created).TotalHours, 1); LastActivity = ConvertTo-TriageUtc $p.updatedAt }
        }
    }
    return @($out)
}

# Pure: one PM hold decision -> {Issue; Pr; Decision; Calls = gh arg arrays; Release; Error}.
# release-claim {issue, reason}: (Release = $true) status:next - or, when the
# claim already expired once before (PriorReleases >= 1), status:backlog with the reason prefixed "worker does not survive"
# and a signal comment in -LoopIssue of -LoopRepo. pr-to-next {issue, wave, reason}: the held task goes
# backlog -> next, the PR moves on. pr-close {pr, reason}: the PR is closed with the reason.
# -StaleClaims / -BacklogPrs are the rows the code listed: a decision on anything else is refused.
function ConvertTo-TriageHoldPlan {
    param(
        [Parameter(Mandatory = $true)]$Decision, [Parameter(Mandatory = $true)][string]$Repo,
        [object[]]$StaleClaims = @(), [object[]]$BacklogPrs = @(), [string[]]$Labels = @(),
        [string]$LoopRepo, [int]$LoopIssue = 1837,
        # The cycle's places, the status:next queue size now (the released task is not in it) and the task's
        # label events: the second release (-> status:backlog) goes through the shared queue guard (Places 0 = none).
        [int]$Places = 0, [int]$QueueSize = 0, [object[]]$StatusEvents = @()
    )
    $d = [string]$Decision.decision
    $n = [int]$Decision.issue
    $pr = [int]$Decision.pr
    $reason = ([string]$Decision.reason).Trim()
    $fail = { param($msg) [pscustomobject]@{ Issue = $n; Pr = $pr; Decision = $d; Calls = @(); Release = $false; Error = $msg } }
    if ($script:TriageHoldDecisions -notcontains $d) { return (& $fail "decision '$d' is not one of: $($script:TriageHoldDecisions -join ', ')") }
    if (-not $reason) { return (& $fail 'reason (one line) is required') }
    $calls = [System.Collections.Generic.List[object]]::new()
    switch ($d) {
        'release-claim' {
            $row = @($StaleClaims | Where-Object { [int]$_.Number -eq $n }) | Select-Object -First 1
            if (-not $row) { return (& $fail "#$n is not in the stale-claim list of this pass") }
            $toBacklog = ([int]$row.PriorReleases -ge 1)
            $kept = ''
            if ($toBacklog -and $Places -gt 0) {
                # The task would leave the queue path for the backlog; the guard may keep it in status:next.
                $verdict = Test-QueueRemovalAllowed -Labels $Labels -QueueSize ($QueueSize + 1) -Places $Places -StatusEvents $StatusEvents -RuleId 'pm-release-claim'
                if (-not $verdict.Allowed) { $toBacklog = $false; $kept = $verdict.Reason }
            }
            if ($toBacklog) {
                $calls.Add(@('issue', 'edit', "$n", '--repo', $Repo, '--add-label', 'status:backlog'))
                $calls.Add(@('issue', 'comment', "$n", '--repo', $Repo, '--body', "$($script:TriageReleaseMarker): second time in a row, ``status:backlog``. Reason: the worker does not survive: $reason"))
                if (-not $LoopRepo) { $LoopRepo = Get-AnwisaSupplierRepo }
                $calls.Add(@('issue', 'comment', "$LoopIssue", '--repo', $LoopRepo, '--body', "PM: $Repo#$n went stale a second time in a row, moved to ``status:backlog``. The worker does not survive: $reason"))
            }
            else {
                $calls.Add(@('issue', 'edit', "$n", '--repo', $Repo, '--add-label', 'status:next'))
                $calls.Add(@('issue', 'comment', "$n", '--repo', $Repo, '--body', "${script:TriageReleaseMarker}: claim released (no activity for $($row.IdleMinutes) min, no live agent), ``status:next``.$(if ($kept) { " Second time in a row, but it does not go to the backlog - queue guard: $kept; a PM finding." }) $reason"))
            }
            return [pscustomobject]@{ Issue = $n; Pr = 0; Decision = $d; Calls = $calls.ToArray(); Release = $true; Error = '' }
        }
        'pr-to-next' {
            $row = @($BacklogPrs | Where-Object { [int]$_.Issue -eq $n }) | Select-Object -First 1
            if (-not $row) { return (& $fail "#$n holds no open PR from the backlog-held list of this pass") }
            $calls.Add(@('issue', 'edit', "$n", '--repo', $Repo, '--add-label', 'status:next', '--remove-label', 'status:backlog'))
            $calls.Add(@('issue', 'comment', "$n", '--repo', $Repo, '--body', "PM, PR #$($row.Pr) does not wait for the owner: ``status:backlog`` -> ``status:next``, the PR moves on. $reason"))
        }
        'pr-close' {
            $row = @($BacklogPrs | Where-Object { [int]$_.Pr -eq $pr }) | Select-Object -First 1
            if (-not $row) { return (& $fail "PR #$pr is not in the backlog-held list of this pass") }
            $calls.Add(@('pr', 'close', "$pr", '--repo', $Repo, '--comment', "PM: PR closed, task #$($row.Issue) is in ``status:backlog``. Reason: $reason"))
        }
    }
    return [pscustomobject]@{ Issue = $n; Pr = $pr; Decision = $d; Calls = $calls.ToArray(); Release = $false; Error = '' }
}

# A token that appears in more open issues than this says nothing about duplicates
# (`verify.ps1`, `AGENTS.md`, `Invoke-Gh`).
$script:TriageCommonTokenLimit = 8

# Pure: the match tokens of a text - file basenames (lower case), `Verb-Noun` names, `#N` refs,
# and the intake fingerprint. Each token is a string with a kind prefix: file:, fn:, ref:, fp:.
function Get-TriageTokens {
    param([AllowNull()][string]$Text)
    $set = [System.Collections.Generic.HashSet[string]]::new()
    $t = [string]$Text
    foreach ($m in [regex]::Matches($t, '[A-Za-z0-9_.\-/\\]+\.(?:ps1|psm1|md|json|yml|yaml|lua|ts|js|py|csv)\b')) {
        $base = ($m.Value -split '[\\/]')[-1].ToLowerInvariant()
        if ($base.Length -gt 4) { [void]$set.Add("file:$base") }
    }
    foreach ($m in [regex]::Matches($t, '\b(?:Get|Set|New|Test|Invoke|Find|Add|Remove|Select|ConvertTo|ConvertFrom|Resolve|Start|Stop|Update|Write|Read|Format|Confirm|Enter|Exit|Register|Measure)-[A-Z][A-Za-z0-9]+\b')) {
        [void]$set.Add("fn:$($m.Value)")
    }
    foreach ($m in [regex]::Matches($t, '(?<![\w/])#(?<n>\d{2,6})\b')) { [void]$set.Add("ref:$($m.Groups['n'].Value)") }
    $fp = Get-IntakeFingerprint -Body $t
    if ($fp) { [void]$set.Add("fp:$fp") }
    return @($set)
}

# Pure: duplicate candidates of one triage item among open issues, issues closed recently and
# PRs (open or merged recently). Issues/PRs: {number, title, body?, files?}. Returns
# {Kind = issue|closed-issue|pr; Number; Title; Shared = tokens} ordered by shared count.
function Get-TriageDuplicateCandidates {
    param(
        [Parameter(Mandatory = $true)]$Item,
        [object[]]$OpenIssues = @(),
        [object[]]$ClosedIssues = @(),
        [object[]]$Prs = @()
    )
    $itemNumber = [int]$Item.number
    $mine = @(Get-TriageTokens -Text "$($Item.title)`n$($Item.body)")
    # Token frequency over open issues - common tokens are dropped.
    $freq = @{}
    $openTokens = @{}
    foreach ($i in @($OpenIssues)) {
        if (-not $i) { continue }
        $tk = @(Get-TriageTokens -Text "$($i.title)`n$($i.body)")
        $openTokens[[int]$i.number] = $tk
        foreach ($k in $tk) { $freq[$k] = 1 + [int]$freq[$k] }
    }
    $useful = @($mine | Where-Object { $_ -like 'fp:*' -or [int]$freq[$_] -le $script:TriageCommonTokenLimit })
    $out = [System.Collections.Generic.List[object]]::new()
    $consider = {
        param($kind, $obj, [string[]]$tokens)
        $n = [int]$obj.number
        if ($kind -ne 'pr' -and $n -eq $itemNumber) { return }
        # Shared file/function/fingerprint tokens; a common #N both mention is not a topic.
        $shared = [System.Collections.Generic.List[string]]::new()
        foreach ($k in $useful) { if ($k -notlike 'ref:*' -and $tokens -contains $k) { $shared.Add($k) } }
        # A direct reference either way counts: the item names #n, or the other names the item.
        if ($mine -contains "ref:$n") { $shared.Add("ref:$n") }
        if ($tokens -contains "ref:$itemNumber") { $shared.Add("ref:$itemNumber") }
        if ($shared.Count -eq 0) { return }
        $out.Add([pscustomobject]@{ Kind = $kind; Number = $n; Title = [string]$obj.title; Shared = @($shared | Select-Object -Unique) })
    }
    foreach ($i in @($OpenIssues)) { if ($i) { & $consider 'issue' $i $openTokens[[int]$i.number] } }
    foreach ($i in @($ClosedIssues)) { if ($i) { & $consider 'closed-issue' $i @(Get-TriageTokens -Text "$($i.title)`n$($i.body)") } }
    foreach ($p in @($Prs)) {
        if (-not $p) { continue }
        $files = @($p.files | ForEach-Object { if ($_.path) { $_.path } else { [string]$_ } })
        & $consider 'pr' $p @(Get-TriageTokens -Text "$($p.title)`n$($p.body)`n$($files -join "`n")")
    }
    return @($out | Sort-Object @{ Expression = { $_.Shared.Count }; Descending = $true }, Number)
}

# Pure: whatever the decision, an issue still wearing the retired triage label loses it,
# so the label is never read as a second status later.
function Add-RetiredTriageRemoval {
    param($Calls, [string[]]$Labels = @(), [int]$Number, [string]$Repo)
    $retired = Get-RetiredTriageLabel
    if (@($Labels) -contains $retired) { $Calls.Add(@('issue', 'edit', "$Number", '--repo', $Repo, ('--remove' + '-label'), $retired)) }
}

# Pure: one PM decision -> validated plan {Issue; Decision; Calls = gh arg arrays; Error}.
# $Labels = the issue's current label names. A decision on an issue that already has a status:*
# (or is umbrella/digest/journal/needs-owner) is refused: the PM decides untriaged items only.
# The repos in factoryLoop.pmTriageOwnerOnlyRepos (tracked gates.json; a key in the
# untracked .state/factory-loop.local.json overrides it, like the other pmTriage* keys).
function Get-TriageOwnerOnlyRepos {
    param([Parameter(Mandatory = $true)][string]$HarnessRoot)
    $list = @()
    $gates = Join-Path $HarnessRoot 'scripts/gates.json'
    if (Test-Path -LiteralPath $gates) {
        $raw = Get-Content -LiteralPath $gates -Raw -Encoding UTF8 | ConvertFrom-Json -AsHashtable
        if ($raw.ContainsKey('factoryLoop') -and $raw.factoryLoop.ContainsKey('pmTriageOwnerOnlyRepos')) { $list = @($raw.factoryLoop.pmTriageOwnerOnlyRepos) }
    }
    $local = Join-Path $HarnessRoot '.state/factory-loop.local.json'
    if (Test-Path -LiteralPath $local) {
        $over = Get-Content -LiteralPath $local -Raw -Encoding UTF8 | ConvertFrom-Json -AsHashtable
        if ($over.ContainsKey('pmTriageOwnerOnlyRepos')) { $list = @($over.pmTriageOwnerOnlyRepos) }
    }
    return @($list | Where-Object { $_ } | ForEach-Object {
        if ($_ -eq '{anwisaRepo}') { Get-AnwisaSupplierRepo -RepoRoot $HarnessRoot } else { [string]$_ }
    })
}

function Test-TriageOwnerOnly {
    param([Parameter(Mandatory = $true)][string]$Repo, [Parameter(Mandatory = $true)][string]$HarnessRoot)
    return ((Get-TriageOwnerOnlyRepos -HarnessRoot $HarnessRoot) -contains $Repo)
}

# Pure: whether the loop itself filed this issue - the `factory-incident` label (the loop's
# own incidents) or an intake fingerprint marker (agent side findings, issue-intake.ps1 -Fingerprint).
# In an owner-only repo such an issue does not wake the PM agent; it waits for the next owner issue.
function Test-TriageLoopOriginated {
    param($Issue)
    if (-not $Issue) { return $false }
    if (@(Get-TriageLabelNames -Labels $Issue.labels) -contains 'factory-incident') { return $true }
    return [bool](Get-IntakeFingerprint -Body ([string]$Issue.body))
}

function ConvertTo-TriagePlan {
    param([Parameter(Mandatory = $true)]$Decision, [Parameter(Mandatory = $true)][string]$Repo, [string[]]$Labels = @(), [string[]]$RepoLabels = @(),
        # Owner-only mode - `next` needs priority:expedite, `backlog` never demotes a status:next task.
        [switch]$OwnerOnly,
        # The issue row {labels, milestone, body, createdAt} for the `not-ready` repair; the cycle's places,
        # the status:next queue size and the task's label events for the queue guard (Places 0 = no guard).
        $Issue = $null, [string]$CurrentMilestone = '', [int]$Places = 0, [int]$QueueSize = 0, [object[]]$StatusEvents = @(),
        # The database id of the open rework issue `absorbed-by` names (0 = unknown).
        [long]$TargetId = 0,
        # The bodies of the row's comments, oldest first; a backlog row whose last PM decision equals this one writes nothing.
        [string[]]$CommentBodies = @())
    $n = [int]$Decision.issue
    $d = [string]$Decision.decision
    $reason = ([string]$Decision.reason).Trim()
    $fail = { param($msg) [pscustomobject]@{ Issue = $n; Decision = $d; Calls = @(); Error = $msg } }
    if (@($Labels) -contains 'process-cost') { return (& $fail 'process-cost is an accounting receipt, never a queue task') }
    if ($n -le 0) { return (& $fail 'issue number missing') }
    if ($script:TriageDecisions -notcontains $d) { return (& $fail "decision '$d' is not one of: $($script:TriageDecisions -join ', ')") }
    if (-not $reason) { return (& $fail 'reason (one line) is required') }
    if ($OwnerOnly) {
        $ownerNames = @(Get-TriageLabelNames -Labels $Labels)
        if ($d -eq 'next' -and $ownerNames -notcontains 'priority:expedite') { return (& $fail 'owner-only: no priority:expedite') }
        if ($d -eq 'backlog' -and $ownerNames -contains 'status:next') { return (& $fail 'owner-only: status:next is owner-set') }
    }
    if ($d -eq 'not-ready') {
        # A queued task whose body is not ready goes back to the backlog with the reason.
        if (@($Labels) -notcontains 'status:next') { return (& $fail 'not-ready applies to a status:next task only') }
        if (@($RepoLabels).Count -gt 0 -and $RepoLabels -notcontains 'status:backlog') { return (& $fail 'repo has no status:backlog label') }
        # Repair what code can repair first; a task whose every gap is repaired stays queued.
        if ($Issue) {
            $gaps = @(Get-IssueBodyGaps -Issue $Issue)
            $repair = Get-IssueBodyGapRepair -Number $n -Repo $Repo -Gaps $gaps -Body ([string]$Issue.body) -CurrentMilestone $CurrentMilestone
            # A missing milestone with no current one to put is no reason for the backlog (open milestones are several,
            # a repo's defects may carry none): it stays a note, the repairable gaps are still repaired.
            $blocking = @($repair.Left | Where-Object { $_ -ne 'milestone' })
            if (@($repair.Fixed).Count -gt 0 -and $blocking.Count -eq 0) {
                return [pscustomobject]@{ Issue = $n; Decision = $d; Calls = @($repair.Calls); Error = '' }
            }
            if (@($repair.Fixed).Count -eq 0 -and $gaps.Count -gt 0 -and $blocking.Count -eq 0) {
                return (& $fail 'the only gap is a missing milestone, which is no reason to leave status:next')
            }
        }
        # The shared guard decides whether the task may leave status:next at all.
        if ($Places -gt 0) {
            $verdict = Test-QueueRemovalAllowed -Labels $Labels -QueueSize $QueueSize -Places $Places -StatusEvents $StatusEvents -RuleId 'pm-not-ready'
            if (-not $verdict.Allowed) { return (& $fail "kept in status:next by the queue guard ($($verdict.Code)): $($verdict.Reason) - a finding for the PM") }
        }
        $moves = [System.Collections.Generic.List[object]]::new()
        $moves.Add(@('issue', 'edit', "$n", '--repo', $Repo, '--add-label', "status:backlog", '--remove-label', 'status:next'))
        $moves.Add(@('issue', 'comment', "$n", '--repo', $Repo, '--body', "PM: ``status:backlog``. Body not ready: $reason"))
        Add-RetiredTriageRemoval -Calls $moves -Labels $Labels -Number $n -Repo $Repo
        return [pscustomobject]@{ Issue = $n; Decision = $d; Calls = $moves.ToArray(); Error = '' }
    }
    # On an empty queue the packet lists the open backlog; its only status is
    # status:backlog and next / backlog / close are applicable to it.
    $names = @(Get-TriageLabelNames -Labels $Labels)
    $statuses = @($names | Where-Object { Test-QueueStatusLabel $_ })
    $backlogRow = ($statuses.Count -eq 1 -and $statuses[0] -eq 'status:backlog' -and @($names | Where-Object { $script:TriageSkipLabels -contains $_ }).Count -eq 0)
    if ($backlogRow -and $d -in 'next', 'backlog', 'close') {
        $num = "$n"
        $calls = [System.Collections.Generic.List[object]]::new()
        # "stays in backlog" with the PM's last recorded decision already that writes nothing.
        if ($d -eq 'backlog') {
            # The last PM triage comment.
            $lastPm = @($CommentBodies | Where-Object { Test-TriageStartsWithAny -Text $_ -Prefixes $script:TriagePmMarkers }) | Select-Object -Last 1
            if ($lastPm) { $lastPm = $lastPm -replace $script:TriagePmLegacyPrefixPattern, 'PM, triage:' }
            if (Test-TriageStartsWithAny -Text $lastPm -Prefixes $script:TriagePmStaysMarkers) {
                return [pscustomobject]@{ Issue = $n; Decision = $d; Calls = @(); Error = ''; Unchanged = $true }
            }
        }
        switch ($d) {
            'next' {
                if ($null -eq $Decision.wave -or "$($Decision.wave)" -notmatch '^\d$') { return (& $fail 'next needs wave 0..9') }
                # A body the claim gate refused (an open choice; an unmarked post-merge item the
                # pass marks itself) does not go back to the queue unchanged - backlog -> next -> backlog is the loop.
                if ($Issue -and @(Get-IssueBodyLoopGaps -Body ([string]$Issue.body)) -contains 'open-choice') { return (& $fail 'body not ready (open choice): fix the body first, then next') }
                $waveLabel = @('wave', [int]$Decision.wave) -join ':'
                if (@($RepoLabels).Count -gt 0) {
                    if ($RepoLabels -notcontains $waveLabel) {
                        $existing = @($RepoLabels | Where-Object { $_ -match '^wave:\d$' } | Sort-Object)
                        if ($existing.Count -eq 0) { return (& $fail "repo has no wave:* label (wanted $waveLabel)") }
                        $waveLabel = $existing[0]
                    }
                    if ($RepoLabels -notcontains 'status:next') { return (& $fail 'repo has no status:next label') }
                }
                $edit = @('issue', 'edit', $num, '--repo', $Repo, '--add-label', "status:next,$waveLabel", '--remove-label', 'status:backlog')
                foreach ($w in @($names | Where-Object { $_ -like 'wave:*' -and $_ -ne $waveLabel })) { $edit += @('--remove-label', $w) }
                $calls.Add($edit)
                $calls.Add(@('issue', 'comment', $num, '--repo', $Repo, '--body', "PM, triage: from backlog to work, ``status:next`` + ``$waveLabel``. $reason"))
            }
            'backlog' {
                $calls.Add(@('issue', 'comment', $num, '--repo', $Repo, '--body', "PM, triage: stays in ``status:backlog``. Reason and condition to return: $reason"))
            }
            'close' {
                $calls.Add(@('issue', 'comment', $num, '--repo', $Repo, '--body', "PM, triage: closed. Reason: $reason"))
                $calls.Add(@('issue', 'close', $num, '--repo', $Repo, '--reason', 'not planned'))
            }
        }
        Add-RetiredTriageRemoval -Calls $calls -Labels $Labels -Number $n -Repo $Repo
        return [pscustomobject]@{ Issue = $n; Decision = $d; Calls = $calls.ToArray(); Error = '' }
    }
    if (-not (Test-TriageUntriaged -Labels $Labels)) { return (& $fail 'issue is not awaiting triage (it has a status:* label or is umbrella/digest/journal/needs-owner)') }
    $num = "$n"
    $calls = [System.Collections.Generic.List[object]]::new()
    switch ($d) {
        'next' {
            if ($null -eq $Decision.wave -or "$($Decision.wave)" -notmatch '^\d$') { return (& $fail 'next needs wave 0..9') }
            # Joined, not interpolated: the label dictionary scan reads a quoted `wave:` + variable as
            # an undeclared literal `wave:` label; the family itself is declared (prefix "wave").
            $waveLabel = @('wave', [int]$Decision.wave) -join ':'
            if (@($RepoLabels).Count -gt 0) {
                # The target repo may not carry the requested wave (a repository may have wave:1..7, no
                # wave:0). Fall back to the smallest existing wave; refuse before touching any label.
                if ($RepoLabels -notcontains $waveLabel) {
                    $existing = @($RepoLabels | Where-Object { $_ -match '^wave:\d$' } | Sort-Object)
                    if ($existing.Count -eq 0) { return (& $fail "repo has no wave:* label (wanted $waveLabel)") }
                    $waveLabel = $existing[0]
                }
                if ($RepoLabels -notcontains 'status:next') { return (& $fail 'repo has no status:next label') }
            }
            $edit = @('issue', 'edit', $num, '--repo', $Repo, '--add-label', "status:next,$waveLabel")
            foreach ($w in @($Labels | Where-Object { $_ -like 'wave:*' -and $_ -ne $waveLabel })) { $edit += @('--remove-label', $w) }
            $calls.Add($edit)
            $calls.Add(@('issue', 'comment', $num, '--repo', $Repo, '--body', "PM, triage: to work, ``status:next`` + ``$waveLabel``. $reason"))
        }
        'backlog' {
            if (@($RepoLabels).Count -gt 0 -and $RepoLabels -notcontains 'status:backlog') { return (& $fail 'repo has no status:backlog label') }
            $calls.Add(@('issue', 'edit', $num, '--repo', $Repo, '--add-label', "status:backlog"))
            $calls.Add(@('issue', 'comment', $num, '--repo', $Repo, '--body', "PM, triage: ``status:backlog``. Reason: $reason"))
        }
        { $_ -in 'duplicate-of', 'already-fixed-by' } {
            $t = [int]$Decision.target
            if ($t -le 0 -or $t -eq $n) { return (& $fail "$d needs target (another issue/PR number)") }
            $what = if ($d -eq 'duplicate-of') { "duplicate of #$t" } else { "already done in PR #$t" }
            $calls.Add(@('issue', 'comment', $num, '--repo', $Repo, '--body', "PM, triage: $what. $reason"))
            $calls.Add(@('issue', 'close', $num, '--repo', $Repo, '--reason', $(if ($d -eq 'duplicate-of') { 'not planned' } else { 'completed' })))
        }
        'absorbed-by' {
            # A planned rework (#target) will replace the code this task fixes; the task waits in the backlog.
            $t = [int]$Decision.target
            if ($t -le 0 -or $t -eq $n) { return (& $fail 'absorbed-by needs target (the rework issue number)') }
            if ($TargetId -le 0) { return (& $fail "absorbed-by: the database id of open issue #$t is not known (target missing or closed)") }
            if (@($RepoLabels).Count -gt 0 -and $RepoLabels -notcontains 'status:backlog') { return (& $fail 'repo has no status:backlog label') }
            $body = if ($Issue) { ([string]$Issue.body).TrimEnd() } else { '' }
            $calls.Add(@('issue', 'edit', $num, '--repo', $Repo, '--add-label', 'status:backlog', '--body', "Absorbed by #${t}: the rework removes this task.`n`n$body"))
            $calls.Add(@('api', '--method', 'POST', "repos/$Repo/issues/$n/dependencies/blocked_by", '-F', "issue_id=$TargetId"))
            $calls.Add(@('issue', 'comment', $num, '--repo', $Repo, '--body', "PM, triage: absorbed by #$t, ``status:backlog`` + blocked-by #$t. When #$t closes, the task returns to PM triage. $reason"))
        }
        'close' {
            $calls.Add(@('issue', 'comment', $num, '--repo', $Repo, '--body', "PM, triage: closed. Reason: $reason"))
            $calls.Add(@('issue', 'close', $num, '--repo', $Repo, '--reason', 'not planned'))
        }
    }
    Add-RetiredTriageRemoval -Calls $calls -Labels $Labels -Number $n -Repo $Repo
    return [pscustomobject]@{ Issue = $n; Decision = $d; Calls = $calls.ToArray(); Error = '' }
}

# Pure: the open planned reworks the PM checks a task against - issues labelled `umbrella`.
# Rows: {number, title, labels}. Returns those rows, ordered by number.
function Select-TriageReworks {
    param([object[]]$Issues = @())
    return @(@($Issues) | Where-Object { $_ -and (Get-TriageLabelNames -Labels $_.labels) -contains 'umbrella' } | Sort-Object { [int]$_.number })
}

# ---------------------------------------------------------------- PM triage session schedule (items 2, 2a)

# State file `.state/factory-loop/triage-<repo>.json`: {"<repo>": {"last": <unix s>, "urgent":
# {"<issue>": <unix s>}}}. Unix seconds, not ISO text (ConvertFrom-Json turns ISO into DateTime).
# A missing or unreadable file reads as empty: a broken file never blocks triage.
function Read-TriageState {
    param([Parameter(Mandatory = $true)][string]$StatePath)
    try {
        if (Test-Path -LiteralPath $StatePath) {
            $s = Get-Content -LiteralPath $StatePath -Raw | ConvertFrom-Json -AsHashtable
            if ($s -is [System.Collections.IDictionary]) { return $s }
        }
    }
    catch { }
    return @{}
}

function ConvertTo-TriageUnix([datetime]$Utc) { return [long]($Utc.ToUniversalTime() - [datetime]::UnixEpoch).TotalSeconds }

# Pure over the state file: whether the loop starts the PM triage session now.
#   - urgent: a triage item whose body carries the intake urgent marker and for
#     which no urgent session was started yet -> due in this very pass, whatever the hour;
#   - hourly: any triage item and -IntervalMinutes since the last session -> due;
#   - otherwise wait. Items: {number, body, createdAt}.
# A second urgent request for the same issue never starts a second session (the issue stays in
# the state's urgent map); a live session is excluded by the launcher (one session per repo).
function Test-TriageDue {
    param(
        [Parameter(Mandatory = $true)][string]$StatePath,
        [Parameter(Mandatory = $true)][string]$Repo,
        [object[]]$Items = @(),
        [datetime]$NowUtc = [datetime]::UtcNow,
        [int]$IntervalMinutes = 60
    )
    $rows = @(@($Items) | Where-Object { $_ -and [int]$_.number -gt 0 } | Sort-Object { [string]$_.createdAt }, { [int]$_.number })
    $wait = [pscustomobject]@{ Due = $false; Urgent = $false; Issue = 0; UrgentIssues = @(); Count = $rows.Count }
    if ($rows.Count -eq 0) { return $wait }
    $entry = (Read-TriageState -StatePath $StatePath)[$Repo]
    $seen = if ($entry -is [System.Collections.IDictionary] -and $entry['urgent'] -is [System.Collections.IDictionary]) { $entry['urgent'] } else { @{} }
    $urgent = @($rows | Where-Object { (Get-IntakeUrgentReason -Body ([string]$_.body)) -and -not $seen.ContainsKey([string][int]$_.number) } | ForEach-Object { [int]$_.number })
    if ($urgent.Count -gt 0) {
        return [pscustomobject]@{ Due = $true; Urgent = $true; Issue = $urgent[0]; UrgentIssues = $urgent; Count = $rows.Count }
    }
    $due = $true
    if ($entry -is [System.Collections.IDictionary] -and $null -ne $entry['last']) {
        try { $due = (($NowUtc.ToUniversalTime() - [datetime]::UnixEpoch.AddSeconds([double]$entry['last'])).TotalMinutes -ge $IntervalMinutes) } catch { $due = $true }
    }
    if (-not $due) { return $wait }
    return [pscustomobject]@{ Due = $true; Urgent = $false; Issue = [int]$rows[0].number; UrgentIssues = @(); Count = $rows.Count }
}

# Pure: what makes a backlog row a new fact for the PM - its labels, body or milestone. A comment
# is never one (the observer and the owner share one account). Row: {labels, body, milestone}.
function Get-TriageRowFingerprint {
    param($Row)
    $labels = @(Get-TriageLabelNames -Labels $Row.labels | Sort-Object) -join ','
    $ms = if ($Row.milestone) { if ($Row.milestone.title) { [string]$Row.milestone.title } else { [string]$Row.milestone } } else { '' }
    $text = "$labels`n$ms`n$([string]$Row.body)"
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($text)
    return 'fp1:' + [System.BitConverter]::ToString([System.Security.Cryptography.SHA256]::HashData($bytes)).Replace('-', '').Substring(0, 24).ToLowerInvariant()
}

# Pure: the backlog rows that are PM work now - never shown to the PM, or whose
# labels, body or milestone changed since the stamp (Get-TriageRowFingerprint). Comments never select a row,
# and neither does a stamp from before fingerprints (a bare updatedAt number): it is upgraded at the next stamp.
function Select-TriageBacklogChanged {
    param([object[]]$Rows = @(), $Entry)
    $seen = if ($Entry -is [System.Collections.IDictionary] -and $Entry['backlogSeen'] -is [System.Collections.IDictionary]) { $Entry['backlogSeen'] } else { @{} }
    return @(@($Rows) | Where-Object {
            if (-not $_) { return $false }
            $key = [string][int]$_.number
            if (-not $seen.ContainsKey($key)) { return $true }
            $was = [string]$seen[$key]
            if (-not $was.StartsWith('fp1:', [StringComparison]::Ordinal)) { return $false }
            return ($was -ne (Get-TriageRowFingerprint -Row $_))
        })
}

# Pure: the backlog rows the PM was never shown (no stamp entry), whatever the queue holds.
function Select-TriageBacklogNew {
    param([object[]]$Rows = @(), $Entry)
    $seen = if ($Entry -is [System.Collections.IDictionary] -and $Entry['backlogSeen'] -is [System.Collections.IDictionary]) { $Entry['backlogSeen'] } else { @{} }
    return @(@($Rows) | Where-Object { $_ -and -not $seen.ContainsKey([string][int]$_.number) })
}

# Stamps a started session: the hour restarts, and every urgent issue it carries is recorded so
# a repeat request for it starts nothing. Urgent entries older than 7 days are dropped.
function Set-TriageRan {
    param(
        [Parameter(Mandatory = $true)][string]$StatePath,
        [Parameter(Mandatory = $true)][string]$Repo,
        [datetime]$NowUtc = [datetime]::UtcNow,
        [int[]]$UrgentIssues = @(),
        [hashtable]$BacklogSeen = @{}
    )
    $state = Read-TriageState -StatePath $StatePath
    $now = ConvertTo-TriageUnix $NowUtc
    $old = $state[$Repo]
    $urgent = @{}
    if ($old -is [System.Collections.IDictionary] -and $old['urgent'] -is [System.Collections.IDictionary]) {
        foreach ($k in $old['urgent'].Keys) { if (($now - [double]$old['urgent'][$k]) -lt 7 * 86400) { $urgent[[string]$k] = $old['urgent'][$k] } }
    }
    foreach ($n in @($UrgentIssues)) { if ($n -gt 0) { $urgent[[string]$n] = $now } }
    # Backlog rows already shown to the PM (number -> updatedAt unix s at the stamp).
    $seen = @{}
    if ($old -is [System.Collections.IDictionary] -and $old['backlogSeen'] -is [System.Collections.IDictionary]) {
        foreach ($k in $old['backlogSeen'].Keys) { $seen[[string]$k] = $old['backlogSeen'][$k] }
    }
    foreach ($k in @($BacklogSeen.Keys)) { $seen[[string]$k] = $BacklogSeen[$k] }
    $state[$Repo] = @{ last = $now; urgent = $urgent; backlogSeen = $seen }
    $dir = Split-Path -Parent $StatePath
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $state | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $StatePath -Encoding utf8
}

# The fixed brief of the PM triage session the launcher starts: the role,
# the order (urgent items first, applied before the rest), the packet triage-packet.ps1 built,
# and the only tools it acts through. Nothing model-written enters it.
function New-TriageBrief {
    param(
        [Parameter(Mandatory = $true)][string]$Repo,
        [Parameter(Mandatory = $true)][string]$Packet,
        [int[]]$UrgentIssues = @(),
        [string]$Model = '',
        # The harness checkout: the session's cwd is the target repo, which may not carry the scripts.
        [string]$HarnessRoot = '',
        # Started by the idle watchdog, not by an untriaged issue.
        [switch]$Idle,
        # Urgent incidents the loop journaled instead of filing an issue ("<reason>: <signature>; ...").
        [string]$JournalUrgent = '',
        [int]$Places = 0,
        # The title a milestone gap is repaired with (triage-apply -CurrentMilestone); '' = none.
        [string]$CurrentMilestone = ''
    )
    $pmDoc = if ($HarnessRoot) { Join-Path (Join-Path (Join-Path $HarnessRoot 'docs') 'roles') 'pm.md' } else { 'docs/roles/pm.md' }
    $apply = if ($HarnessRoot) { Join-Path (Join-Path $HarnessRoot 'scripts') 'triage-apply.ps1' } else { 'scripts/triage-apply.ps1' }
    $search = if ($HarnessRoot) { Join-Path (Join-Path $HarnessRoot 'scripts') 'issue-search.ps1' } else { 'scripts/issue-search.ps1' }
    $msArg = if ($CurrentMilestone) { ' -CurrentMilestone "' + $CurrentMilestone + '"' } else { '' }
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add("You are the PM triage session for repo $Repo.")
    $lines.Add('')
    $lines.Add('[ENVIRONMENT - loop-added facts only, not task interpretation]')
    if ($Model) { $lines.Add("model: $Model") }
    $lines.Add('')
    $lines.Add("Read $pmDoc (`"Filing and triage rules`"). Every issue in the packet below has no")
    $lines.Add('status:* label: newly filed, waiting for your decision. The packet already holds')
    $lines.Add('each item, its duplicate candidates, the open and recently closed issues and the recent PRs with')
    $lines.Add('their files - do not search on your own beyond reading a candidate you need to compare.')
    if (@($UrgentIssues).Count -gt 0) {
        $lines.Add('')
        $lines.Add("Urgent first: $((@($UrgentIssues) | ForEach-Object { "#$_" }) -join ', ') asked for immediate triage (main red, conveyor")
        $lines.Add('blocker or all agents stopped). Decide these first and apply them in their own triage-apply.ps1')
        $lines.Add('call before the rest; a genuine urgent item goes to next with wave 0 in this session.')
    }
    if ($JournalUrgent) {
        $journal = if ($HarnessRoot) { Join-Path (Join-Path (Join-Path $HarnessRoot '.state') 'factory-loop') 'incidents.jsonl' } else { '.state/factory-loop/incidents.jsonl' }
        $lines.Add('')
        $lines.Add("URGENT LOOP INCIDENTS: $JournalUrgent.")
        $lines.Add("The loop wrote these to its incident journal $journal (no issue was filed). Read their lines")
        $lines.Add('there first. If the cause is not already an open task, file one through issue-intake.ps1 and put')
        $lines.Add('it to next with wave 0 in this session; if it is, name that task in your report.')
    }
    $lines.Add('The packet may instead list open status:backlog tasks (the queue is empty and slots are free):')
    $lines.Add('decide each - next+wave, backlog with a reason and a return condition, or close. Only rows whose labels,')
    $lines.Add('body or milestone changed are listed; a backlog answer that repeats your last one writes nothing.')
    $lines.Add("To look further back than the packet's 3-day closed list, use only: pwsh -NoProfile -File `"$search`" -Repo $Repo -Query `"words`" [-State open|closed|all]")
    if ($Idle) {
        $lines.Add('')
        $lines.Add('IDLE QUEUE: free slots stood empty for 20+ minutes while status:next tasks exist. Besides')
        $lines.Add('the items, look at the open tasks taken off status:next (idle-capped, blocked by prose, held, backlog')
        $lines.Add('for a fixable reason): return each one whose reason is fixable to next in a triage-apply.ps1 call.')
        $lines.Add('"The rules are met" is not an answer while slots are empty.')
    }
    $lines.Add('The packet may also list stale claims and open PRs held by a status:backlog task: decide')
    $lines.Add('each with release-claim, pr-to-next or pr-close - "leave as is" is not an answer.')
    $lines.Add('')
    $lines.Add('For each item write one decision object (schema in the packet: next+wave, backlog, duplicate-of,')
    $lines.Add('already-fixed-by, close; a one-line reason in English) into a JSON file under the system temp')
    $lines.Add("directory, then run: pwsh -NoProfile -File `"$apply`" -Repo $Repo -DecisionFile <file>$(if ($Places -gt 0) { " -Places $Places" })$msArg")
    $lines.Add('A refused decision is printed with its reason: fix that object and apply it again. Labels, comments')
    $lines.Add('and closing are done by triage-apply.ps1 only - never relabel, comment or close by hand. Do not edit')
    $lines.Add('code, open PRs, merge, approve or launch agents. Every item ends decided; then end your turn -')
    $lines.Add('never wait on anything.')
    $lines.Add('')
    $lines.Add('---')
    $lines.Add('')
    $lines.Add($Packet.Trim())
    return ($lines -join "`n")
}
