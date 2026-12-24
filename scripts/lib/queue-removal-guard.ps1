# One check every automatic rule asks before it takes a task out of `status:next`.
# Each rule (task card, stale claims, empty runs, PM triage) is right on
# one task and blind to the queue; together they emptied it on the night of 03->04.10. Pure: no gh calls.
#
#   Test-QueueRemovalAllowed -> {Allowed; Observe; Code; Reason}
#     AC-3  a `conveyor-blocker` task is never taken out                      (Code conveyor-blocker)
#     AC-4  two next<->backlog changes within an hour freeze it for 30 min    (Code frozen)
#     AC-2  the queue after the removal must still hold >= the cycle's places (Code queue-below-places)
#     AC-5  a rule younger than 24 h only reports "would remove"              (Observe = $true, Allowed = $false)

$script:QueueFlipWindowMinutes = 60
$script:QueueFlipLimit = 2
$script:QueueFreezeMinutes = 30
$script:QueueObserveHours = 24
# AC-5: rule id -> UTC time it started moving the queue. A NEW rule that removes from `status:next`
# registers here first; the rules that predate this guard are not listed and enforce at once.
$script:QueueRuleStarts = @{}

# The one place that reads a task's label events. `gh api --paginate --jq` runs the filter per page, so the
# filter prints ONE object per line (a per-page array would give several documents that no single
# ConvertFrom-Json parses) and the reader parses line by line.
function Get-QueueEventsGhArgs {
    param([Parameter(Mandatory = $true)][string]$Repo, [Parameter(Mandatory = $true)][int]$Issue)
    return @('api', "repos/$Repo/issues/$Issue/events", '--paginate', '--jq', '.[] | select(.event=="labeled" or .event=="unlabeled") | {event, label: {name: .label.name}, created_at}')
}

# Pure: gh output of Get-QueueEventsGhArgs (any number of pages) -> event objects. A bad line is skipped.
function ConvertFrom-QueueEventsOutput {
    param([AllowNull()][string]$Output)
    $out = [System.Collections.Generic.List[object]]::new()
    foreach ($line in @(([string]$Output) -split "`r?`n")) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        try { $out.Add(($line | ConvertFrom-Json)) } catch { }
    }
    return @($out)
}

# Pure: the times (UTC) a task's status flipped between next and backlog, from issue events
# {event = labeled|unlabeled; label = {name}; created_at}. Each `labeled` of either label is one flip.
function Get-QueueStatusFlips {
    param([AllowEmptyCollection()][object[]]$Events = @())
    $out = [System.Collections.Generic.List[datetime]]::new()
    foreach ($e in @($Events)) {
        if (-not $e -or [string]$e.event -ne 'labeled') { continue }
        $name = if ($e.label -and $e.label.name) { [string]$e.label.name } else { [string]$e.label }
        if ($name -ne 'status:next' -and $name -ne 'status:backlog') { continue }
        $at = [datetime]::MinValue
        if ([datetime]::TryParse([string]$e.created_at, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$at)) { $out.Add($at) }
    }
    return @($out | Sort-Object)
}

# Pure: $true while the freeze (QueueFreezeMinutes after the latest flip) runs, once the flips within
# the window reach the limit.
function Test-QueueFrozen {
    param([AllowEmptyCollection()][datetime[]]$Flips = @(), [datetime]$NowUtc = [datetime]::UtcNow)
    $recent = @($Flips | Where-Object { ($NowUtc - $_).TotalMinutes -le $script:QueueFlipWindowMinutes })
    if ($recent.Count -lt $script:QueueFlipLimit) { return $false }
    $last = ($recent | Sort-Object | Select-Object -Last 1)
    return (($NowUtc - $last).TotalMinutes -lt $script:QueueFreezeMinutes)
}

# Pure: $true while a registered rule is inside its first QueueObserveHours.
function Test-QueueRuleObserving {
    param([string]$RuleId, [datetime]$NowUtc = [datetime]::UtcNow)
    if (-not $RuleId -or -not $script:QueueRuleStarts.ContainsKey($RuleId)) { return $false }
    return ((($NowUtc - [datetime]$script:QueueRuleStarts[$RuleId]).TotalHours) -lt $script:QueueObserveHours)
}

# -QueueSize: tasks in status:next now, this one included. -Places: the cycle's places (wipLimit).
# -StatusEvents: the task's issue events (see Get-QueueStatusFlips); $null = unknown, no freeze.
function Test-QueueRemovalAllowed {
    param(
        $Labels,
        [Parameter(Mandatory = $true)][int]$QueueSize,
        [Parameter(Mandatory = $true)][int]$Places,
        [AllowNull()][object[]]$StatusEvents = @(),
        [string]$RuleId = '',
        [datetime]$NowUtc = [datetime]::UtcNow
    )
    $names = @(@($Labels) | ForEach-Object { if ($_ -is [string]) { $_ } elseif ($_ -and $_.name) { [string]$_.name } } | Where-Object { $_ })
    $deny = { param($code, $why) [pscustomobject]@{ Allowed = $false; Observe = $false; Code = $code; Reason = $why } }
    if ($names -contains 'conveyor-blocker') { return (& $deny 'conveyor-blocker' 'a task with `conveyor-blocker` is never removed automatically') }
    if (Test-QueueFrozen -Flips @(Get-QueueStatusFlips -Events $StatusEvents) -NowUtc $NowUtc) {
        return (& $deny 'frozen' "status flipped next<->backlog $($script:QueueFlipLimit) times within an hour: the task is frozen in `status:next` for $($script:QueueFreezeMinutes) min, the PM gets a finding")
    }
    if (($QueueSize - 1) -lt $Places) {
        return (& $deny 'queue-below-places' "after the removal the queue would hold $($QueueSize - 1), the cycle has $Places places")
    }
    if (Test-QueueRuleObserving -RuleId $RuleId -NowUtc $NowUtc) {
        return [pscustomobject]@{ Allowed = $false; Observe = $true; Code = 'observe'; Reason = "rule $RuleId is in observation mode (first $($script:QueueObserveHours) h): would remove, but does not" }
    }
    return [pscustomobject]@{ Allowed = $true; Observe = $false; Code = ''; Reason = '' }
}
