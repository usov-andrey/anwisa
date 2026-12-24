# Successor-run seam for a cancelled/timed_out Actions run.
#
# THE PROBLEM (three incidents, 2026-09-13). A cancelled pr-gates run
# leaves its required context permanently red unless something reruns the same job afterward.
# Exhaustive grep across scripts/ (every scripts/pr-*-unstick-check.ps1, the former merge lane
# and the former dispatcher tick script) found NOT ONE call to `gh run cancel`/the Actions cancel REST API
# anywhere in this repository - the cancellations in those incidents came from a manual `gh run
# cancel` or an as-yet-uncodified dispatcher action, never from scripts/ code. This
# file is therefore not a fix to an existing buggy caller; it is the missing seam:
#
#   - a FUTURE cancel path (manual or scripted) is required to call
#     `Invoke-GhRunCancelWithSuccessor` instead of the bare cancel API, so a cancellation can
#     never land without a rerun already requested in the same breath;
#   - `Test-RunHasNewerSuccessor` is the read-only half, used by the former PR route
#     to tell a genuinely-stuck cancelled run (no
#     later run of the same workflow for this head exists at all) apart from one that has
#     already been retried (a newer run exists, whether or not statusCheckRollup has caught up
#     with it yet).
#
# Dot-sourced: . "$PSScriptRoot/lib/gh-run-cancel-successor.ps1" (after lib/gh.ps1)

# Every run of $WorkflowFile (e.g. "verify.yml", "pr-gates.yml") triggered by a `pull_request`
# event for $HeadSha - the same "workflow file, not job name" granularity
# scripts/required-checks-manifest.json's own `source` field already records per required
# context, so a caller never needs its own workflow-file map.
function Get-GhWorkflowRunsForHead {
    param(
        [Parameter(Mandatory = $true)]$GhExe,
        [Parameter(Mandatory = $true)][string]$Repo,
        [Parameter(Mandatory = $true)][string]$WorkflowFile,
        [Parameter(Mandatory = $true)][string]$HeadSha
    )

    $result = Invoke-Gh -GhExe $GhExe -GhArgs @("api", "repos/$Repo/actions/workflows/$WorkflowFile/runs?event=pull_request&head_sha=$HeadSha")
    if ($result.ExitCode -ne 0) {
        throw "gh api repos/$Repo/actions/workflows/$WorkflowFile/runs (head=$HeadSha) failed: $($result.Output) $($result.StdErr)"
    }
    $response = ($result.Output | Out-String) | ConvertFrom-Json
    return @(if ($response.workflow_runs) { $response.workflow_runs } else { @() })
}

# True when some run of $WorkflowFile for $HeadSha was CREATED strictly after $CancelledAt (the
# cancelled/timed_out entry's own Get-RollupEntryTimestamp) - i.e. the cancellation was already
# superseded by a later attempt, whether or not that attempt has finished or even started. A run
# whose id equals $CancelledRunId (the cancelled run itself, when known) never counts as its own
# successor.
function Test-RunHasNewerSuccessor {
    param(
        [Parameter(Mandatory = $true)]$GhExe,
        [Parameter(Mandatory = $true)][string]$Repo,
        [Parameter(Mandatory = $true)][string]$WorkflowFile,
        [Parameter(Mandatory = $true)][string]$HeadSha,
        [Parameter(Mandatory = $true)][datetime]$CancelledAt,
        [Nullable[long]]$CancelledRunId = $null
    )

    # No `continue`/`break` here - Pester v6 can
    # misattribute a loop-control statement inside a Mocked call chain to the wrong enclosing
    # scope and abort the whole run; a plain guarded condition sidesteps it.
    #
    # `.ToUniversalTime()` on BOTH sides before comparing is load-bearing, not decoration:
    # `ConvertFrom-Json` parses a "...Z" JSON string into a `[datetime]` with `Kind=Utc`,
    # leaving the wall-clock digits unchanged, while a caller's own `[datetime]$someZString`
    # cast (e.g. scripts/lib/rollup-status.ps1's `Get-RollupEntryTimestamp`, this function's own
    # former caller in the PR route) produces `Kind=Local`, WITH the
    # wall-clock digits converted to the host's local zone. .NET's `-gt`/`-lt` on `[datetime]`
    # compares raw ticks and ignores `Kind` entirely - two DateTimes representing the exact same
    # instant but tagged with different Kinds compare unequal by however many hours the host's
    # zone is offset from UTC. Reproduced directly while writing this file's own test on a
    # UTC+7 host: a run created 10 minutes after $CancelledAt compared as EARLIER. Normalizing
    # both to UTC first removes the host-timezone dependency altogether.
    $cancelledAtUtc = $CancelledAt.ToUniversalTime()
    $runs = @(Get-GhWorkflowRunsForHead -GhExe $GhExe -Repo $Repo -WorkflowFile $WorkflowFile -HeadSha $HeadSha)
    foreach ($run in $runs) {
        $isCancelledRunItself = ($null -ne $CancelledRunId) -and ($run.PSObject.Properties.Name -contains 'id') -and ([long]$run.id -eq $CancelledRunId)
        $hasCreatedAt = ($run.PSObject.Properties.Name -contains 'created_at') -and $run.created_at
        if ((-not $isCancelledRunItself) -and $hasCreatedAt) {
            $createdAtUtc = ([datetime]$run.created_at).ToUniversalTime()
            if ($createdAtUtc -gt $cancelledAtUtc) { return $true }
        }
    }
    return $false
}

# The one seam a cancel path is required to use (see header): cancels $RunId, then immediately
# requests a rerun of the SAME run, so a successor exists by construction the instant the
# cancellation lands - never a bare cancel with no rerun follow-through. `gh api
# .../runs/{id}/rerun` reruns every failed job of that run, matching how a cancelled run's jobs
# are all reported failed/cancelled.
function Invoke-GhRunCancelWithSuccessor {
    param(
        [Parameter(Mandatory = $true)]$GhExe,
        [Parameter(Mandatory = $true)][string]$Repo,
        [Parameter(Mandatory = $true)][long]$RunId
    )

    $cancelResult = Invoke-Gh -GhExe $GhExe -GhArgs @("api", "-X", "POST", "repos/$Repo/actions/runs/$RunId/cancel")
    if ($cancelResult.ExitCode -ne 0) {
        throw "gh api POST repos/$Repo/actions/runs/$RunId/cancel failed: $($cancelResult.Output) $($cancelResult.StdErr)"
    }
    $rerunResult = Invoke-Gh -GhExe $GhExe -GhArgs @("api", "-X", "POST", "repos/$Repo/actions/runs/$RunId/rerun")
    if ($rerunResult.ExitCode -ne 0) {
        throw "gh api POST repos/$Repo/actions/runs/$RunId/rerun failed: $($rerunResult.Output) $($rerunResult.StdErr)"
    }
    return [pscustomobject]@{ Cancelled = $true; Rerun = $true; RunId = $RunId }
}

# One digest line naming a cancelled-no-successor context still waiting on a rerun - a plain
# string so a caller appends it to scripts/lib/digest-tick.ps1's (Historical: tag anwisa-2.x-final.)
# `New-DigestTickBody -ExtraLines` (or prints it directly) without this file depending on that
# script's own body-assembly shape.
function Format-CancelDigestLine {
    param([Parameter(Mandatory = $true)][int]$PRNumber, [Parameter(Mandatory = $true)][string]$ContextName)

    return "PR#${PRNumber}: required check '$ContextName' was cancelled with no successor run - needs a rerun"
}
