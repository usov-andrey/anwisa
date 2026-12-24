# The CI check queue as a resource the loop watches.
#
# 02.10 04:17Z-06:35Z the check machines were the bottleneck (7 of 7 busy, 60 runs queued) and the loop
# did not see it: it filed four symptom records on single PRs and kept starting workers on new tasks,
# each adding a PR to the same queue. Here the one `gh run list --status queued` read the pass already
# makes is turned into a state per machine lane: over a threshold (scripts/gates.json factoryLoop) the
# lane is jammed. A jam is ONE finding per lane, urgent for the PM (like main-red), the symptom findings
# of single PRs are folded into it, and no worker starts on a NEW task while it stands (fixes and
# reviews of open PRs go on).
#
# Pure functions; the caller does the gh read.

# Pure: a workflow name or path without its directory and .yml/.yaml extension.
# Moved here unchanged from the old loop library, since deleted (tag anwisa-2.x-final).
function Get-FactoryWorkflowStem {
    param([string]$Workflow)
    return ([string]$Workflow -replace '\\', '/' -replace '^.*/', '' -replace '\.ya?ml$', '')
}

# The machine lane of a queued run: the first `runsOn` label of its workflow in .anwisa/factory.json
# (`gates`, `verify`, ...), 'other' when the workflow is not in the lane table.
function Get-CheckQueueLane {
    param([string]$WorkflowName, [AllowEmptyCollection()][object[]]$WorkflowLanes = @())
    $stem = Get-FactoryWorkflowStem -Workflow $WorkflowName
    foreach ($l in @($WorkflowLanes)) {
        if (-not $l) { continue }
        if ((Get-FactoryWorkflowStem -Workflow ([string]$l.workflow)) -eq $stem) {
            $first = @(@($l.runsOn) | ForEach-Object { ([string]$_).ToLowerInvariant() } | Where-Object { $_ }) | Select-Object -First 1
            if ($first) { return [string]$first }
        }
    }
    return 'other'
}

# A queued run that will never start: the API keeps it `queued` but no runner takes it (a
# 12.09 pr-gates run of a merged PR cannot even be cancelled). It is not live load: it stays in the
# `run-queued-forever` finding but does not count toward a jam. Ghost = older than ghostMinutes
# (checkQueueGhostMinutes, else queuedForeverMinutes, else 1440) - the same limit as that finding. The
# Second sign: a run queued longer than checkQueueNoJobsMinutes (default 60) whose `jobsTotal`
# is 0 - a run without jobs is never picked by a runner. `gh run list` rows carry no jobs, so the pass
# adds `jobsTotal` with Add-CheckQueueJobCounts; a row without `jobsTotal` (not fetched) is judged by age only.
function Test-CheckQueueGhostRun {
    param($Run, [Parameter(Mandatory = $true)]$Config, [datetime]$NowUtc = [datetime]::UtcNow)
    $ghostMin = if ($null -ne $Config.checkQueueGhostMinutes) { [int]$Config.checkQueueGhostMinutes } elseif ($Config.queuedForeverMinutes) { [int]$Config.queuedForeverMinutes } else { 1440 }
    $noJobsMin = if ($null -ne $Config.checkQueueNoJobsMinutes) { [int]$Config.checkQueueNoJobsMinutes } else { 60 }
    $age = 0
    try { $age = [int][math]::Floor(($NowUtc.ToUniversalTime() - ([datetime]$Run.createdAt).ToUniversalTime()).TotalMinutes) } catch { return $false }
    if ($ghostMin -gt 0 -and $age -ge $ghostMin) { return $true }
    $jobs = $Run.PSObject.Properties['jobsTotal']
    return ($noJobsMin -gt 0 -and $age -ge $noJobsMin -and $jobs -and $null -ne $jobs.Value -and [int]$jobs.Value -eq 0)
}

# Adds `jobsTotal` to queued rows older than checkQueueNoJobsMinutes that are not yet ghosts by age, the
# oldest first, at most checkQueueJobsFetchLimit (default 5) per pass. -FetchJobs {param($RunId)} returns
# the job count of a run; a failed fetch leaves the row without the sign. Returns the rows (same objects).
function Add-CheckQueueJobCounts {
    param(
        [AllowEmptyCollection()][object[]]$Queued = @(),
        [Parameter(Mandatory = $true)]$Config,
        [Parameter(Mandatory = $true)][scriptblock]$FetchJobs,
        [datetime]$NowUtc = [datetime]::UtcNow
    )
    $noJobsMin = if ($null -ne $Config.checkQueueNoJobsMinutes) { [int]$Config.checkQueueNoJobsMinutes } else { 60 }
    $limit = if ($null -ne $Config.checkQueueJobsFetchLimit) { [int]$Config.checkQueueJobsFetchLimit } else { 5 }
    $rows = @($Queued)
    if ($noJobsMin -le 0 -or $limit -le 0) { return $rows }
    $now = $NowUtc.ToUniversalTime()
    $todo = foreach ($r in $rows) {
        if (-not $r -or $r.PSObject.Properties['jobsTotal']) { continue }
        # An age ghost is fetched too: 0 jobs marks a run GitHub cannot cancel or delete.
        try { $age = ($now - ([datetime]$r.createdAt).ToUniversalTime()).TotalMinutes } catch { continue }
        if ($age -ge $noJobsMin) { [pscustomobject]@{ Run = $r; Age = $age } }
    }
    foreach ($t in @($todo | Sort-Object Age -Descending | Select-Object -First $limit)) {
        try { $n = & $FetchJobs $t.Run.databaseId } catch { continue }
        if ($null -ne $n) { $t.Run | Add-Member -NotePropertyName jobsTotal -NotePropertyValue ([int]$n) -Force }
    }
    return $rows
}

# Queue state per lane. Ghost runs (Test-CheckQueueGhostRun) are left out of the count and the age.
# Returns {Lanes = [{Lane, Count, OldestMinutes, Jam}], Jams = [lane rows over a
# threshold], Active, BlockNewTasks}. Thresholds: checkQueueMaxQueued (runs in a lane, default 20) and
# checkQueueMaxOldestMinutes (age of the oldest queued run, default 45); 0 switches that threshold off.
# checkQueueBlockNewTasks (default true) is the stop on new-task workers while a jam stands.
# Per-lane limits: checkQueueLaneMaxOldestMinutes {lane: minutes} overrides the age
# limit of a lane (verify: the loop review expects a wait of at most verify-queue.maxQueueMinutes);
# checkQueueMaxQueuedPerRunner x the lane's runner count (-LaneRunners {lane: count}) replaces the flat
# run count when the lane has runners. Returns @{ MaxQueued; MaxOldest }.
function Get-CheckQueueLaneLimits {
    param([string]$Lane, [Parameter(Mandatory = $true)]$Config, $LaneRunners = @{})
    $maxQueued = if ($null -ne $Config.checkQueueMaxQueued) { [int]$Config.checkQueueMaxQueued } else { 20 }
    $maxOldest = if ($null -ne $Config.checkQueueMaxOldestMinutes) { [int]$Config.checkQueueMaxOldestMinutes } else { 45 }
    # Config and the per-lane map are a hashtable or an object, depending on who loaded gates.json.
    $laneOld = $Config.checkQueueLaneMaxOldestMinutes
    if ($laneOld) {
        $v = if ($laneOld -is [System.Collections.IDictionary]) { $laneOld[$Lane] } else { $p = $laneOld.PSObject.Properties[$Lane]; if ($p) { $p.Value } }
        if ($null -ne $v) { $maxOldest = [int]$v }
    }
    $perRunner = if ($null -ne $Config.checkQueueMaxQueuedPerRunner) { [int]$Config.checkQueueMaxQueuedPerRunner } else { 0 }
    $n = if ($LaneRunners -and $LaneRunners.ContainsKey($Lane)) { [int]$LaneRunners[$Lane] } else { 0 }
    if ($perRunner -gt 0 -and $n -gt 0) { $maxQueued = $perRunner * $n }
    return @{ MaxQueued = $maxQueued; MaxOldest = $maxOldest }
}

# Runs GitHub shows as `in_progress` while a heavy job still waits for its runner: since
# verify.yml starts the light `reuse` job on the gates lane, then `verify` queues on the verify
# lane - the run is no longer `queued` and the plain queue read misses it. -InProgress are
# `gh run list --status in_progress` rows; -FetchQueuedJobs {param($RunId)} returns the count of the run's
# jobs in `queued`. At most checkQueueJobsFetchLimit runs (default 5, the oldest first) are asked per
# pass; a run with a waiting job comes back as a queued row (same createdAt), so Get-CheckQueueState
# counts it in its workflow's lane. A failed fetch skips the run.
function Get-CheckQueueWaitingJobRuns {
    param(
        [AllowEmptyCollection()][object[]]$InProgress = @(),
        [Parameter(Mandatory = $true)]$Config,
        [Parameter(Mandatory = $true)][scriptblock]$FetchQueuedJobs
    )
    $limit = if ($null -ne $Config.checkQueueJobsFetchLimit) { [int]$Config.checkQueueJobsFetchLimit } else { 5 }
    if ($limit -le 0) { return @() }
    $rows = foreach ($r in @($InProgress)) {
        if (-not $r) { continue }
        try { [pscustomobject]@{ Run = $r; Created = ([datetime]$r.createdAt).ToUniversalTime() } } catch { continue }
    }
    $out = foreach ($t in @($rows | Sort-Object Created | Select-Object -First $limit)) {
        try { $n = & $FetchQueuedJobs $t.Run.databaseId } catch { continue }
        if ($null -ne $n -and [int]$n -gt 0) { $t.Run }
    }
    return @($out)
}

function Get-CheckQueueState {
    param(
        [AllowEmptyCollection()][object[]]$Queued = @(),
        [AllowEmptyCollection()][object[]]$WorkflowLanes = @(),
        [Parameter(Mandatory = $true)]$Config,
        [datetime]$NowUtc = [datetime]::UtcNow,
        $LaneRunners = @{}
    )
    $block = if ($null -ne $Config.checkQueueBlockNewTasks) { [bool]$Config.checkQueueBlockNewTasks } else { $true }
    $now = $NowUtc.ToUniversalTime()
    $byLane = @{}
    foreach ($r in @($Queued)) {
        if (-not $r) { continue }
        if (Test-CheckQueueGhostRun -Run $r -Config $Config -NowUtc $now) { continue }
        $lane = Get-CheckQueueLane -WorkflowName ([string]$r.workflowName) -WorkflowLanes $WorkflowLanes
        $age = 0
        try { $age = [int][math]::Floor(($now - ([datetime]$r.createdAt).ToUniversalTime()).TotalMinutes) } catch { $age = 0 }
        if (-not $byLane.ContainsKey($lane)) { $byLane[$lane] = @{ Count = 0; Oldest = 0 } }
        $byLane[$lane].Count++
        if ($age -gt $byLane[$lane].Oldest) { $byLane[$lane].Oldest = $age }
    }
    $rows = foreach ($lane in @($byLane.Keys | Sort-Object)) {
        $c = [int]$byLane[$lane].Count; $o = [int]$byLane[$lane].Oldest
        $lim = Get-CheckQueueLaneLimits -Lane ([string]$lane) -Config $Config -LaneRunners $LaneRunners
        $maxQueued = $lim.MaxQueued; $maxOldest = $lim.MaxOldest
        $jam = (($maxQueued -gt 0 -and $c -gt $maxQueued) -or ($maxOldest -gt 0 -and $o -gt $maxOldest))
        [pscustomobject]@{ Lane = [string]$lane; Count = $c; OldestMinutes = $o; Jam = [bool]$jam; MaxQueued = $maxQueued; MaxOldest = $maxOldest }
    }
    $rows = @($rows)
    $jams = @($rows | Where-Object { $_.Jam })
    return [pscustomobject]@{ Lanes = $rows; Jams = $jams; Active = ($jams.Count -gt 0); BlockNewTasks = ($block -and $jams.Count -gt 0) }
}

# One finding per jammed lane (one signature per machine lane, so the open incident of that signature
# is the one record of the jam), urgent for the PM. FactsKey carries no counters: a growing queue
# alone does not repost it.
function Get-CheckQueueFindings {
    param([Parameter(Mandatory = $true)]$State, [Parameter(Mandatory = $true)]$Config)
    return @(foreach ($j in @($State.Jams)) {
            $maxQueued = $j.MaxQueued; $maxOldest = $j.MaxOldest
            [pscustomobject]@{
                Signature    = "check-queue-jam-$($j.Lane)|factory-loop|ci-lane"
                Facts        = "Check queue of lane '$($j.Lane)' is jammed: $($j.Count) run(s) queued, the oldest for $($j.OldestMinutes) min (thresholds: more than $maxQueued runs or older than $maxOldest min; gates.json factoryLoop). No worker starts on a NEW task while it stands; symptom findings of single PRs are folded into this one."
                FactsKey     = "Check queue of lane '$($j.Lane)' is over the threshold of $maxQueued runs or $maxOldest min."
                UrgentReason = 'conveyor-blocker'
            }
        })
}

# While a jam stands, the per-PR symptoms of it (checks not started / not finished, approved PR not
# merging) are not separate findings: the jam finding is the record.
function Remove-CheckQueueSymptomFindings {
    param([AllowEmptyCollection()][object[]]$Findings = @(), [bool]$JamActive = $false)
    if (-not $JamActive) { return @($Findings) }
    return @(@($Findings) | Where-Object { [string]$_.Signature -notmatch '^(ci-not-started|ci-not-finished|no-merge-90min)\|' })
}
