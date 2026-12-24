# Task card requirements: one list of what a card in `status:next` needs before the
# loop may start a worker on it, read by BOTH the PM pass (scripts/task-card-pass.ps1, which repairs (Historical: tag anwisa-2.x-final.)
# what a label repairs) and the claim step (which refuses the claim for the ClaimBlocks ones).
# Pure: no gh calls. Requires lib/branch-name.ps1 (the type:* label map) dot-sourced first.

. (Join-Path $PSScriptRoot 'status-labels.ps1')

$script:TaskCardSkipKinds =@('umbrella', 'digest', 'journal')
$script:TaskCardHeldLabels = @('status:in-progress', 'status:review')
# A game-repo or GitHub default label -> the type:* label it means.
$script:TaskCardLegacyTypes = [ordered]@{ 'bug' = 'type:defect'; 'enhancement' = 'type:task' }

# The requirement list. ClaimBlocks = the claim step refuses a claim on it (it cannot compute the
# branch name without it); the rest only the PM pass enforces.
function Get-TaskCardRequirements {
    return @(
        [pscustomobject]@{ Code = 'multi-status'; ClaimBlocks = $false; Text = 'exactly one status:* label' }
        [pscustomobject]@{ Code = 'skip-kind'; ClaimBlocks = $false; Text = 'not an umbrella, digest or journal' }
        [pscustomobject]@{ Code = 'type-missing'; ClaimBlocks = $true; Text = 'exactly one type:* label' }
        [pscustomobject]@{ Code = 'type-multiple'; ClaimBlocks = $true; Text = 'exactly one type:* label' }
        [pscustomobject]@{ Code = 'wave-missing'; ClaimBlocks = $false; Text = 'a wave:* label' }
        [pscustomobject]@{ Code = 'area-missing'; ClaimBlocks = $false; Text = 'an area:* label' }
        [pscustomobject]@{ Code = 'milestone-missing'; ClaimBlocks = $false; Text = 'a milestone' }
        [pscustomobject]@{ Code = 'body-empty'; ClaimBlocks = $false; Text = 'a non-empty body' }
        [pscustomobject]@{ Code = 'stale-ref'; ClaimBlocks = $false; Text = 'body links to open issues/PRs, not closed duplicates' }
    )
}

function Get-TaskCardTypeLabels { return @($script:TaskBranchPrefixMap.Keys) }

# Pure: label names of a gh row; entries are {name} objects or plain strings.
function Get-TaskCardLabelNames {
    param($Labels)
    return @(@($Labels) | ForEach-Object { if ($_ -is [string]) { $_ } elseif ($_ -and $_.name) { [string]$_.name } } | Where-Object { $_ })
}

# Pure: whether a worker already holds the card (a claim never strips status:next, so in-progress +
# next is normal) - the PM pass leaves such a card alone.
function Test-TaskCardHeld {
    param($Labels)
    $names = @(Get-TaskCardLabelNames -Labels $Labels)
    return (@($names | Where-Object { $script:TaskCardHeldLabels -contains $_ }).Count -gt 0)
}

# Pure: the cards' problems as {Code; Detail}. -RefState: scriptblock taking an issue/PR number and
# returning 'open' | 'closed' | '' (unknown); a null block skips the reference check.
function Get-TaskCardProblems {
    param(
        $Labels,
        [AllowNull()][string]$Milestone = '',
        [AllowNull()][string]$Body = '',
        [scriptblock]$RefState = $null,
        # A repo with no current milestone configured has no milestone rule to check.
        [switch]$SkipMilestone
    )
    $names = @(Get-TaskCardLabelNames -Labels $Labels)
    $out =[System.Collections.Generic.List[object]]::new()
    $add = { param($c, $d) $out.Add([pscustomobject]@{ Code = $c; Detail = $d }) }
    $status = @($names | Where-Object { (Test-QueueStatusLabel $_) -and $script:TaskCardHeldLabels -notcontains $_ })
    if ($status.Count -gt 1) { & $add 'multi-status' ($status -join ', ') }
    $skip = @($names | Where-Object { $script:TaskCardSkipKinds -contains $_ })
    if ($skip.Count -gt 0) { & $add 'skip-kind' ($skip -join ', ') }
    $types = @($names | Where-Object { (Get-TaskCardTypeLabels) -contains $_ })
    if ($types.Count -eq 0) { & $add 'type-missing' ("labels: " + ($names -join ', ')) }
    elseif ($types.Count -gt 1) { & $add 'type-multiple' ($types -join ', ') }
    if (@($names | Where-Object { $_ -match '^wave:\d$' }).Count -eq 0) { & $add 'wave-missing' '' }
    if (@($names | Where-Object { $_ -like 'area:*' }).Count -eq 0) { & $add 'area-missing' '' }
    if (-not $SkipMilestone -and [string]::IsNullOrWhiteSpace($Milestone)) { & $add 'milestone-missing' '' }
    if ([string]::IsNullOrWhiteSpace($Body)) { & $add 'body-empty' '' }
    elseif ($RefState) {
        # Only references that name a dependency or a duplicate: a bare "#N" in prose is history.
        $stale = [System.Collections.Generic.List[string]]::new()
        # "PR duplicates; #N" (a fingerprint note) is no duplicate link: a `PR-` prefix or a `;`/`.` between keyword and number rules it out.
        # English keywords only (issue bodies come from anwisa's English templates).
        # A dependency (the `dep` group) on a ref the state callback reports 'closed-met' (issue closed
        # as completed, merged PR) is the condition met, no stale-ref; a duplicate keyword, or 'closed' (not_planned,
        # unmerged PR), stays stale.
        # `<repo>#N` / `owner/repo#N` names another repository: RefState reads this one's issues, so it is skipped.
        foreach ($m in [regex]::Matches($Body, '(?i)(?<!PR[- ])(?:(?<dup>duplicate of)|(?<dep>blocked[- ]by|depends on))[^#\r\n;.]{0,20}(?<![\w/])#(?<n>\d{2,6})\b')) {
            $n = [int]$m.Groups['n'].Value
            $state = & $RefState $n
            $isStale = ($state -eq 'closed') -or ($state -eq 'closed-met' -and $m.Groups['dup'].Success)
            if ($isStale -and -not $stale.Contains("#$n")) { $stale.Add("#$n") }
        }
        if ($stale.Count -gt 0) { & $add 'stale-ref' ($stale -join ', ') }
    }
    return @($out)
}

# Pure: the problems that refuse a claim - the ClaimBlocks subset of the same list.
function Get-TaskCardClaimBlockers {
    param($Labels, [AllowNull()][string]$Milestone = '', [AllowNull()][string]$Body = '')
    $blocking = @(Get-TaskCardRequirements | Where-Object { $_.ClaimBlocks } | ForEach-Object { $_.Code })
    return @(Get-TaskCardProblems -Labels $Labels -Milestone $Milestone -Body $Body | Where-Object { $blocking -contains $_.Code })
}

# Pure: one card -> the repair {Issue; Calls = gh arg arrays; Summary; Unfixed}. Labels/comments only
# by code, with the reason in the comment. -OpenMilestones: titles of the repo's open milestones;
# -CurrentMilestone: the title a card is born in (factoryLoop.currentMilestone), '' when unknown.
# What a label cannot repair (no wave/area/body, stale refs, an ambiguous milestone) moves the card to
# status:backlog with the reason; an umbrella/digest/journal loses its status.
# Pure: the most common label of a family ("area:", "wave:") among the other queued cards, or ''.
function Get-TaskCardNeighborLabel {
    param([Parameter(Mandatory = $true)][string]$Prefix, [AllowEmptyCollection()][object[]]$CardLabels = @())
    $all = @(@($CardLabels) | ForEach-Object { @(Get-TaskCardLabelNames -Labels $_) | Where-Object { $_ -like "$Prefix*" } })
    if ($all.Count -eq 0) { return '' }
    return [string](@($all | Group-Object | Sort-Object @{ Expression = 'Count'; Descending = $true }, Name | Select-Object -First 1).Name)
}

# Pure: short stable hash of a card body, written into the backlog comment.
function Get-TaskCardBodyHash {
    param([AllowNull()][string]$Body = '')
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $bytes = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes(([string]$Body).Replace("`r`n", "`n")))
    return (($bytes[0..5] | ForEach-Object { $_.ToString('x2') }) -join '')
}

# Pure: the stale-ref reason ConvertTo-TaskCardPlan writes; Test-TaskCardStaleRefSeen looks it up.
function Get-TaskCardStaleRefNote {
    param([string]$Detail, [AllowNull()][string]$Body = '')
    return "closed tasks: $Detail (body: $(Get-TaskCardBodyHash -Body $Body))"
}

# Pure: whether an earlier card comment already moved this body to backlog for this stale-ref.
# The comment is written and matched in English only.
function Test-TaskCardStaleRefSeen {
    param([object[]]$Comments = @(), [string]$Detail, [AllowNull()][string]$Body = '')
    $needles = @((Get-TaskCardStaleRefNote -Detail $Detail -Body $Body))
    return (@(@($Comments) | Where-Object { $c = [string]$_; @($needles | Where-Object { $c.Contains($_) }).Count -gt 0 }).Count -gt 0)
}

function ConvertTo-TaskCardPlan {
    param(
        [Parameter(Mandatory = $true)][int]$Issue,
        [Parameter(Mandatory = $true)][string]$Repo,
        [Parameter(Mandatory = $true)]$Labels,
        [AllowNull()][string]$Milestone = '',
        [AllowNull()][string]$Body = '',
        [string[]]$OpenMilestones = @(),
        [string]$CurrentMilestone = '',
        [string]$NeighborWave = '',
        [string]$NeighborArea = '',
        [scriptblock]$RefState = $null,
        # Returns the card's earlier comment bodies; called only when a stale-ref is found.
        [scriptblock]$CardComments = $null,
        [switch]$SkipMilestone
    )
    $names = @(Get-TaskCardLabelNames -Labels $Labels)
    $none =[pscustomobject]@{ Issue = $Issue; Calls = @(); Summary = ''; Unfixed = @() }
    if ($names -notcontains 'status:next' -or (Test-TaskCardHeld -Labels $names)) { return $none }
    $problems = @(Get-TaskCardProblems -Labels $names -Milestone $Milestone -Body $Body -RefState $RefState -SkipMilestone:$SkipMilestone)
    $num = "$Issue"
    # The retired triage label is dropped from every card the pass touches, never read as a status.
    $retired = @($names | Where-Object { $_ -eq (Get-RetiredTriageLabel) })
    if ($problems.Count -eq 0) {
        if ($retired.Count -eq 0) { return $none }
        $calls = @(, @('issue', 'edit', $num, '--repo', $Repo, ('--remove' + '-label'), $retired[0]))
        return [pscustomobject]@{ Issue = $Issue; Calls = $calls; Summary = 'retired-triage-label'; Unfixed = @() }
    }
    $codes = @($problems | ForEach-Object { $_.Code })
    $add = [System.Collections.Generic.List[string]]::new()
    $remove = [System.Collections.Generic.List[string]]::new()
    $notes = [System.Collections.Generic.List[string]]::new()
    $edit = [System.Collections.Generic.List[string]]::new()
    $unfixed = [System.Collections.Generic.List[string]]::new()

    if ($codes -contains 'skip-kind') {
        $kinds = ($problems | Where-Object { $_.Code -eq 'skip-kind' }).Detail
        $calls = @(
            , @('issue', 'edit', $num, '--repo', $Repo, '--remove-label', (@(@($names | Where-Object { (Test-QueueStatusLabel $_) -and $script:TaskCardHeldLabels -notcontains $_ }) + $retired) -join ','))
            , @('issue', 'comment', $num, '--repo', $Repo, '--body', "PM, task card: ($kinds) is not taken into work, status removed.")
        )
        return [pscustomobject]@{ Issue = $Issue; Calls = $calls; Summary = "skip-kind($kinds)"; Unfixed = @() }
    }
    if ($codes -contains 'multi-status') {
        # More than one queue status: the less eager one wins, so the loop never starts it by mistake.
        $others = @($names | Where-Object { (Test-QueueStatusLabel $_) -and $_ -ne 'status:next' -and $script:TaskCardHeldLabels -notcontains $_ })
        $remove.Add('status:next')
        $notes.Add("several status labels (``$($others -join ', ')`` + ``status:next``): kept ``$($others[0])``")
    }
    if ($codes -contains 'type-missing') {
        $legacy = @($script:TaskCardLegacyTypes.Keys | Where-Object { $names -contains $_ })
        if ($legacy.Count -eq 1) {
            $t = $script:TaskCardLegacyTypes[$legacy[0]]
            $add.Add($t); $remove.Add($legacy[0])
            $notes.Add("label ``$($legacy[0])`` replaced with ``$t``")
        }
        else { $unfixed.Add('no type:* (the type does not follow from the labels)') }
    }
    if ($codes -contains 'type-multiple') { $unfixed.Add('several type:*') }
    # A missing wave / area is taken from the neighbors in the queue (or the caller's default) before the card is given up.
    if ($codes -contains 'wave-missing') {
        if ($NeighborWave) { $add.Add($NeighborWave); $notes.Add("set ``$NeighborWave`` (from the neighbouring tasks)") } else { $unfixed.Add('no wave:*') }
    }
    if ($codes -contains 'area-missing') {
        if ($NeighborArea) { $add.Add($NeighborArea); $notes.Add("set ``$NeighborArea`` (from the neighbouring tasks)") } else { $unfixed.Add('no area:*') }
    }
    if ($codes -contains 'body-empty') { $unfixed.Add('empty body') }
    if ($codes -contains 'stale-ref') {
        $staleDetail = ($problems | Where-Object { $_.Code -eq 'stale-ref' }).Detail
        # The same reason on an unchanged body was already given once and the PM returned the card: not repeated.
        $seen = $CardComments -and (Test-TaskCardStaleRefSeen -Comments @(& $CardComments) -Detail $staleDetail -Body $Body)
        if (-not $seen) { $unfixed.Add("body refers to $(Get-TaskCardStaleRefNote -Detail $staleDetail -Body $Body)") }
    }
    if ($codes -contains 'milestone-missing') {
        $ms = if ($CurrentMilestone) { $CurrentMilestone } elseif (@($OpenMilestones).Count -eq 1) { @($OpenMilestones)[0] } else { '' }
        if ($ms) { $edit.Add('--milestone'); $edit.Add($ms); $notes.Add("set milestone ""$ms""") }
        else { $unfixed.Add('no milestone (the labels cannot tell which open one)') }
    }

    if ($unfixed.Count -gt 0) {
        # Not repairable by a label: status:backlog with the reason; nothing half-fixed is kept.
        $calls = @(
            , @('issue', 'edit', $num, '--repo', $Repo, '--add-label', 'status:backlog', '--remove-label', ((@('status:next') + $retired) -join ','))
            , @('issue', 'comment', $num, '--repo', $Repo, '--body', "PM, task card: ``status:backlog``, not fit to start. Reason: $($unfixed -join '; ').")
        )
        return [pscustomobject]@{ Issue = $Issue; Calls = $calls; Summary = "backlog($($codes -join ','))"; Unfixed = @($unfixed) }
    }
    foreach ($r in $retired) { $remove.Add($r) }
    # Nothing to repair (a repeated stale-ref was skipped): no empty "fixed" comment.
    if ($add.Count -eq 0 -and $remove.Count -eq 0 -and $edit.Count -eq 0 -and $notes.Count -eq 0) { return $none }
    $args1 = @('issue', 'edit', $num, '--repo', $Repo)
    $flagAdd = '--add' + '-label'; $flagRemove = '--remove' + '-label'
    $addCsv = $add -join ','; $removeCsv = $remove -join ','
    if ($add.Count -gt 0) { $args1 += ($flagAdd, $addCsv) }
    if ($remove.Count -gt 0) { $args1 += ($flagRemove, $removeCsv) }
    $args1 += @($edit)
    $calls = @(
        , $args1
        , @('issue', 'comment', $num, '--repo', $Repo, '--body', "PM, task card: fixed before start: $($notes -join '; ').")
    )
    return [pscustomobject]@{ Issue = $Issue; Calls = $calls; Summary = "fixed($($codes -join ','))"; Unfixed = @() }
}
