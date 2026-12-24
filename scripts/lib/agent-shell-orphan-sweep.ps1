# Stops an orphaned (dead-parent) agent-shell child - find.exe, grep.exe,
# rg.exe, git.exe, pwsh.exe - once it has been consuming more than half a core for more than
# five minutes. See scripts/lib/host-load.ps1's own section ("Orphan (dead-parent)
# AGENT-SHELL CHILDREN...") for the incident this closes and why the read-only snapshot lives
# there while the actual stop action lives here instead - read-only enumeration apart from the
# kill action: a snapshot a
# capacity gate reads every tick must never itself be the thing that kills a process as a side
# effect of being asked "how loaded is the host".
#
# ADR-009 D1 (reversible actions need no owner approval): stopping a process with a dead parent
# is reversible in the sense that matters here - nothing legitimate is still waiting on that
# process's own output (its parent, the only thing that could have been waiting, is already
# gone), and worker.md's own safety boundary already lists "process kills" among the actions a
# session may do on its own judgement and record, never escalate. The rule this file does NOT
# override: worker.md's "Never enumerate pwsh/powershell by name or command line in order to
# kill it" - that rule is about a session hunting a LIVE sibling agent's own shell process by
# name; this file only ever acts on a process whose PARENT has already exited, confirmed the
# same way Get-HostOrphanPwshProcessCount already confirms it for the narrower pwsh-only case
# the capacity gate already used.
#
# --- Identity re-check before acting (PID-reuse guard, an earlier review's lesson) -----------
#
# The PID-reuse hazard applies here: a PID enumerated as an orphan-shaped candidate could, by the time this file gets around
# to calling Stop-Process, have already exited and had its number handed to an unrelated new
# process by the OS. Stop-AgentShellOrphanProcesses re-reads the SAME pid's live StartTime
# immediately before acting and refuses to stop anything whose StartTime no longer matches the
# value recorded at enumeration time - identical mitigation, reused rather than reinvented.

. "$PSScriptRoot/host-load.ps1"

# The default threshold pair AC-2 states in prose: dead parent, CPU >= 50% of one core (the
# same TotalProcessorTime/age ratio Get-AgentShellOrphanProcessRecords already computes per
# record), alive >= 5 minutes. Both are named parameters, not hardcoded, so a test can tighten
# either one to exercise the boundary without waiting five real minutes.
$script:AgentShellOrphanCpuPercentThreshold = 50
$script:AgentShellOrphanMinAliveSeconds = 300

# Finds every orphaned agent-shell child that crosses BOTH thresholds and
# stops it (or, under -WhatIf, only reports what would be stopped). Returns an array of
# [pscustomobject] rows - ProcessId, Name, CommandLine, StartTimeUtc, AliveSeconds, CpuPercent -
# one per process actually stopped (or that would have been, under -WhatIf); this is exactly
# the "PID, command, start time" triple the issue's own AC-2 asks the calling tick to write into
# the digest. An empty array is the normal, expected result on almost every tick - this
# function finding candidates at all is the rare case the issue exists to catch.
#
# -GetRecords/-TestParentAlive: the same injectable seams Get-AgentShellOrphanSnapshot uses,
# defaulting to the real reader/checker; -ReCheckProcess is a THIRD seam specific to this
# function's own identity re-check (default: a real Get-Process call), so a test can simulate a
# PID-reuse mismatch or a since-exited process without needing the OS to actually recycle a PID
# inside the test's own runtime.
function Stop-AgentShellOrphanProcesses {
    [CmdletBinding()]
    param(
        [string[]]$ProcessNames = $script:AgentShellOrphanProcessNames,
        [scriptblock]$GetRecords,
        [scriptblock]$TestParentAlive,
        [scriptblock]$ReCheckProcess,
        [int]$CpuPercentThreshold = $script:AgentShellOrphanCpuPercentThreshold,
        [int]$MinAliveSeconds = $script:AgentShellOrphanMinAliveSeconds,
        [switch]$WhatIf
    )
    if (-not $GetRecords) { $GetRecords = { Get-AgentShellOrphanProcessRecords -ProcessNames $ProcessNames } }
    if (-not $TestParentAlive) { $TestParentAlive = { param($ppid) Test-ProcessIdAlive -ParentProcessId $ppid } }
    if (-not $ReCheckProcess) {
        $ReCheckProcess = {
            param($processId)
            try { return (Get-Process -Id $processId -ErrorAction Stop) } catch { return $null }
        }
    }

    $stopped = @()
    $ownPid = $PID

    # Records unavailable (no source on this host, or the read failed - the real reader throws
    # then) means no process is known to be an orphan: stop nothing.
    try {
        $records = @(& $GetRecords)
    }
    catch {
        Write-Host "agent-shell-orphan-sweep: orphan records unavailable ($($_.Exception.Message)) - stopping nothing."
        return @()
    }
    foreach ($rec in $records) {
        if (-not $rec) { continue }

        # Never this session's own process, however it got enumerated - a cheap guard first.
        if ([int]$rec.ProcessId -eq $ownPid) { continue }

        $parentAlive = & $TestParentAlive $rec.ParentProcessId
        if ($parentAlive) { continue }

        if ($null -eq $rec.CpuPercent -or [int]$rec.CpuPercent -lt $CpuPercentThreshold) { continue }
        if ($null -eq $rec.AliveSeconds -or [double]$rec.AliveSeconds -lt $MinAliveSeconds) { continue }

        # Identity re-check (an earlier review's lesson, reused verbatim): the process
        # currently answering to this pid must still be the SAME process this record described
        # at enumeration time, not one the OS has since recycled the pid to.
        $fresh = & $ReCheckProcess $rec.ProcessId
        if (-not $fresh) { continue }
        $freshStartUtc = $null
        try { $freshStartUtc = $fresh.StartTime.ToUniversalTime() } catch { }
        if ($null -eq $rec.StartTimeUtc -or $null -eq $freshStartUtc -or $freshStartUtc -ne $rec.StartTimeUtc) {
            Write-Host "SKIPPED-IDENTITY-MISMATCH pid=$($rec.ProcessId) ($($rec.Name)) - the process currently at this pid does not have the StartTime this sweep recorded for it; a PID reuse, never stopped."
            continue
        }

        if ($WhatIf) {
            $stopped += $rec
            Write-Host "WOULD-STOP pid=$($rec.ProcessId) ($($rec.Name)) cpu%=$($rec.CpuPercent) alive-sec=$([int]$rec.AliveSeconds) cmd=$($rec.CommandLine)"
            continue
        }

        try {
            Stop-Process -Id ([int]$rec.ProcessId) -Force -ErrorAction Stop
            $stopped += $rec
            Write-Host "STOPPED pid=$($rec.ProcessId) ($($rec.Name)) cpu%=$($rec.CpuPercent) alive-sec=$([int]$rec.AliveSeconds) start=$($rec.StartTimeUtc.ToString('o')) cmd=$($rec.CommandLine)"
        }
        catch {
            Write-Host "ERROR stopping pid=$($rec.ProcessId): $($_.Exception.Message)"
        }
    }

    return $stopped
}
