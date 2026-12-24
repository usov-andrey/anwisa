# Pure decisions of the expedite lane: which runner label a PR's `verify` job
# goes to, and which in-flight run is freed when the reserved runner is already taken by
# another urgent PR. No `gh` call lives here - scripts/expedite.ps1 reads GitHub and acts,
# this file only decides, so the decisions are testable without a network
# (scripts/tests/expedite.tests.ps1).
#
# Urgent = the PR or one of the issues it closes carries one of $script:ExpediteTriggerLabels.
# The same list is spelled out in .github/workflows/verify.yml's `runs-on` expression (an
# Actions expression cannot read a PowerShell file); the parity test in expedite.tests.ps1
# fails if the two lists drift.

$script:ExpediteLabel = 'priority:expedite'
$script:ExpediteTriggerLabels = @('priority:expedite', 'conveyor-blocker')
$script:ExpediteRunnerLabel = 'expedite'
$script:RegularVerifyRunnerLabel = 'verify'

function Test-ExpediteUrgent {
    param([string[]]$PrLabels = @(), [string[]]$IssueLabels = @())
    foreach ($name in @($PrLabels) + @($IssueLabels)) {
        if ($script:ExpediteTriggerLabels -contains [string]$name) { return $true }
    }
    return $false
}

# The runs-on choice: `expedite` for an urgent PR, `verify` for every other PR (AC-2).
function Get-ExpediteRunnerLabel {
    param([string[]]$PrLabels = @(), [string[]]$IssueLabels = @())
    if (Test-ExpediteUrgent -PrLabels $PrLabels -IssueLabels $IssueLabels) { return $script:ExpediteRunnerLabel }
    return $script:RegularVerifyRunnerLabel
}

# Fallback plan when the reserved runner is busy with another urgent PR.
#
# Candidates are in-flight `verify` jobs on the regular lane, one object each:
#   RunId, PrNumber, Status ('in_progress' | 'queued'), HeadSha (the run's), PrHeadSha (the
#   PR's current head), ReviewDecision, IsDraft, Urgent (bool), StartedAt / CreatedAt.
#
# Returns @{ Running = <one victim or $null>; QueuedAhead = @(...); Reason = <string> }.
# - Running: frees one regular runner. Order: a run whose head is already superseded, then a
#   run of a CHANGES_REQUESTED / draft (rework) PR, then the run that started LAST (the least
#   work lost). An urgent PR's run is never a victim.
# - QueuedAhead: every non-urgent QUEUED regular-lane run. Runners take queued jobs FIFO, so a
#   freed runner would go to the oldest queued job, not to the expedited one, unless those are
#   moved behind it. Cancelling a queued run loses no work; each one is re-queued right after.
# - No running victim is chosen when NeedsRunner is false (a regular runner is idle).
# - A running job is never a victim once it has run ProtectAfterMinutes or longer
#   (scripts/expedite-config.json) - with more urgent PRs than reserved runners, cancelling a
#   1-2 h check near its end and re-queueing it made full checks never finish. A running job of
#   an APPROVED PR is never a victim either: its check is the last step before the merge.
function Get-ExpeditePreemptPlan {
    param([object[]]$Candidates = @(), [bool]$NeedsRunner = $true, [int]$ProtectAfterMinutes = 0, [datetime]$Now = [datetime]::UtcNow)

    $pool = @($Candidates | Where-Object { $_ -and -not $_.Urgent })
    $queued = @($pool | Where-Object { $_.Status -eq 'queued' })
    $running = @($pool | Where-Object {
            $_.Status -eq 'in_progress' -and $_.ReviewDecision -ne 'APPROVED' -and
            ($ProtectAfterMinutes -le 0 -or -not $_.StartedAt -or
            ($Now.ToUniversalTime() - ([datetime]$_.StartedAt).ToUniversalTime()).TotalMinutes -lt $ProtectAfterMinutes)
        })

    $victim = $null
    $reason = 'no-victim-needed'
    if ($NeedsRunner) {
        $superseded = @($running | Where-Object { $_.HeadSha -and $_.PrHeadSha -and $_.HeadSha -ne $_.PrHeadSha })
        $rework = @($running | Where-Object { $_.ReviewDecision -eq 'CHANGES_REQUESTED' -or $_.IsDraft })
        if ($superseded.Count -gt 0) {
            $victim = $superseded | Sort-Object { [datetime]$_.StartedAt } -Descending | Select-Object -First 1
            $reason = 'superseded-head'
        }
        elseif ($rework.Count -gt 0) {
            $victim = $rework | Sort-Object { [datetime]$_.StartedAt } -Descending | Select-Object -First 1
            $reason = 'pr-in-rework'
        }
        elseif ($running.Count -gt 0) {
            $victim = $running | Sort-Object { [datetime]$_.StartedAt } -Descending | Select-Object -First 1
            $reason = 'least-sunk-work'
        }
        else {
            $reason = 'no-eligible-victim'
        }
    }

    return [pscustomobject]@{
        Running     = $victim
        QueuedAhead = @($queued | Sort-Object { [datetime]$_.CreatedAt })
        Reason      = $reason
    }
}

# ConvertFrom-Json turns an API timestamp into a UTC DateTime, and a plain [string]
# cast of it drops the zone ("10/02/2026 05:58:00"), which a later [datetime] reads as LOCAL time -
# on a UTC+7 host every run would look 7 h older than it is. Keep timestamps as round-trip UTC text.
function ConvertTo-ExpediteUtcText($Value) {
    if ($Value -is [datetime]) { return $Value.ToUniversalTime().ToString('o') }
    return [string]$Value
}

# The preemption threshold lives in scripts/expedite-config.json, not in code.
# A missing file or key is an error - a silent default would hide a broken config.
function Get-ExpeditePreemptProtectMinutes {
    param([string]$ConfigPath = (Join-Path (Split-Path -Parent $PSScriptRoot) 'expedite-config.json'))
    $cfg = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
    $value = $cfg.preemptProtectRunningAfterMinutes
    if ($null -eq $value -or [int]$value -lt 1) { throw "expedite-config.json: preemptProtectRunningAfterMinutes must be a positive integer" }
    return [int]$value
}
