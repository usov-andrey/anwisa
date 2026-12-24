# Scripts/lib/agent-shell-orphan-sweep.ps1's own
# Stop-AgentShellOrphanProcesses.
#
# Real, independently-killable child processes stand in for a leaked find.exe/grep.exe/rg.exe/git.exe/pwsh.exe, and every
# case below injects -GetRecords/-TestParentAlive/-ReCheckProcess so the decision logic
# (dead-parent + CPU% threshold + min-alive-seconds threshold + PID-reuse identity re-check) is
# proven on this CI runner regardless of platform, never by reading the function's source.
. "$PSScriptRoot\_harness.ps1"
. (Join-Path (Split-Path $PSScriptRoot -Parent) "lib\host-load.ps1")
. (Join-Path (Split-Path $PSScriptRoot -Parent) "lib\agent-shell-orphan-sweep.ps1")

function New-FakeShellCandidateProcess {
    return (Start-Process -FilePath $script:PsExe -ArgumentList @("-NoProfile", "-Command", "Start-Sleep -Seconds 60") -PassThru -NoNewWindow)
}

function New-FakeShellRecord {
    param(
        [Parameter(Mandatory = $true)][int]$ProcessId,
        [Parameter(Mandatory = $true)][datetime]$StartTimeUtc,
        [string]$Name = "find.exe",
        [string]$CommandLine = "find / -iname pids",
        [int]$CpuPercent = 100,
        [double]$AliveSeconds = 600
    )
    [pscustomobject]@{
        ProcessId       = $ProcessId
        ParentProcessId = 999999
        Name            = $Name
        CommandLine     = $CommandLine
        StartTimeUtc    = $StartTimeUtc
        AliveSeconds    = $AliveSeconds
        CpuPercent      = $CpuPercent
    }
}

$deadParentAlways = { param($ppid) return $false }
$liveParentAlways = { param($ppid) return $true }

try {
    # ---------------------------------------------------------------------------------------
    # Case 1 (AC-2 core case): dead parent, CPU% at/above threshold (>=50), alive
    # at/above 5 minutes - the exact shape of the two `find.exe` incidents in the issue's own
    # provenance. Must be stopped.
    # ---------------------------------------------------------------------------------------
    Write-Case "AC-2: a dead-parent record over both thresholds is stopped"

    $proc1 = New-FakeShellCandidateProcess
    try {
        $rec1 = New-FakeShellRecord -ProcessId $proc1.Id -StartTimeUtc $proc1.StartTime.ToUniversalTime() -CpuPercent 97 -AliveSeconds 600

        Test-Case "the fake candidate is alive before the sweep" (-not $proc1.HasExited) "setup broken: pid $($proc1.Id) already dead before the sweep ran"

        $stopped1 = Stop-AgentShellOrphanProcesses -GetRecords { , $rec1 } -TestParentAlive $deadParentAlways

        Test-Case "the sweep reports exactly one stopped row" (@($stopped1).Count -eq 1) "expected 1, got $(@($stopped1).Count)"
        Test-Case "the stopped row carries PID, command and start time (AC-2's own triple)" ($stopped1[0].ProcessId -eq $proc1.Id -and $stopped1[0].CommandLine -eq $rec1.CommandLine -and $stopped1[0].StartTimeUtc -eq $rec1.StartTimeUtc) "row=$($stopped1[0] | Out-String)"
        Start-Sleep -Milliseconds 300
        $proc1.Refresh()
        Test-Case "the process is actually dead after the sweep" ($proc1.HasExited) "pid $($proc1.Id) is still alive after Stop-AgentShellOrphanProcesses reported it as stopped"
    }
    finally {
        if (-not $proc1.HasExited) { Stop-Process -Id $proc1.Id -Force -ErrorAction SilentlyContinue }
    }

    # ---------------------------------------------------------------------------------------
    # Case 2: dead parent, alive long enough, but CPU% below the 50% threshold - a normal,
    # lightweight orphan (e.g. a `git status` that already finished most of its work) must be
    # left alone; this threshold exists precisely so a merely-existing orphan is not stopped,
    # only one actually burning a core.
    # ---------------------------------------------------------------------------------------
    Write-Case "AC-2 control: a dead-parent record UNDER the CPU% threshold is left alone"

    $proc2 = New-FakeShellCandidateProcess
    try {
        $rec2 = New-FakeShellRecord -ProcessId $proc2.Id -StartTimeUtc $proc2.StartTime.ToUniversalTime() -CpuPercent 12 -AliveSeconds 600

        $stopped2 = Stop-AgentShellOrphanProcesses -GetRecords { , $rec2 } -TestParentAlive $deadParentAlways

        Test-Case "nothing is reported as stopped" (@($stopped2).Count -eq 0) "expected 0, got $(@($stopped2).Count)"
        Start-Sleep -Milliseconds 300
        $proc2.Refresh()
        Test-Case "the low-CPU process is still alive" (-not $proc2.HasExited) "pid $($proc2.Id) was stopped despite being under the CPU% threshold"
    }
    finally {
        if (-not $proc2.HasExited) { Stop-Process -Id $proc2.Id -Force -ErrorAction SilentlyContinue }
    }

    # ---------------------------------------------------------------------------------------
    # Case 3: dead parent, high CPU%, but younger than the 5-minute floor - AC-2's own "longer
    # than 5 min" clause; a process that just started burning CPU has not yet proven itself an
    # abandoned storm, only a normal (possibly legitimate) spike.
    # ---------------------------------------------------------------------------------------
    Write-Case "AC-2 control: a dead-parent record UNDER the min-alive-seconds threshold is left alone"

    $proc3 = New-FakeShellCandidateProcess
    try {
        $rec3 = New-FakeShellRecord -ProcessId $proc3.Id -StartTimeUtc $proc3.StartTime.ToUniversalTime() -CpuPercent 97 -AliveSeconds 30

        $stopped3 = Stop-AgentShellOrphanProcesses -GetRecords { , $rec3 } -TestParentAlive $deadParentAlways

        Test-Case "nothing is reported as stopped" (@($stopped3).Count -eq 0) "expected 0, got $(@($stopped3).Count)"
        Start-Sleep -Milliseconds 300
        $proc3.Refresh()
        Test-Case "the too-young process is still alive" (-not $proc3.HasExited) "pid $($proc3.Id) was stopped despite being under the 5-minute floor"
    }
    finally {
        if (-not $proc3.HasExited) { Stop-Process -Id $proc3.Id -Force -ErrorAction SilentlyContinue }
    }

    # ---------------------------------------------------------------------------------------
    # Case 4: over both thresholds, but the parent is reported ALIVE - worker.md's own "never
    # enumerate pwsh by name to kill it" boundary depends on this: a live parent means this is
    # someone's own working session's child, not an orphan, however high its CPU reads.
    # ---------------------------------------------------------------------------------------
    Write-Case "AC-2 control: a record with a LIVE parent is never stopped regardless of CPU/age"

    $proc4 = New-FakeShellCandidateProcess
    try {
        $rec4 = New-FakeShellRecord -ProcessId $proc4.Id -StartTimeUtc $proc4.StartTime.ToUniversalTime() -CpuPercent 100 -AliveSeconds 1200

        $stopped4 = Stop-AgentShellOrphanProcesses -GetRecords { , $rec4 } -TestParentAlive $liveParentAlways

        Test-Case "nothing is reported as stopped" (@($stopped4).Count -eq 0) "expected 0, got $(@($stopped4).Count)"
        Start-Sleep -Milliseconds 300
        $proc4.Refresh()
        Test-Case "the live-parent process is still alive" (-not $proc4.HasExited) "pid $($proc4.Id) was stopped despite its parent being reported alive"
    }
    finally {
        if (-not $proc4.HasExited) { Stop-Process -Id $proc4.Id -Force -ErrorAction SilentlyContinue }
    }

    # ---------------------------------------------------------------------------------------
    # Case 5 (PID-reuse identity guard, same class as an earlier review finding): over
    # both thresholds and dead parent, but the record's own StartTimeUtc does not match the
    # real process's current StartTime - the simulated shape of PID reuse. Must be left alone.
    # ---------------------------------------------------------------------------------------
    Write-Case "AC-2 / PID-reuse class: a StartTime mismatch (simulated PID reuse) is never stopped"

    $proc5 = New-FakeShellCandidateProcess
    try {
        $wrongStart5 = $proc5.StartTime.ToUniversalTime().AddDays(1)
        $rec5 = New-FakeShellRecord -ProcessId $proc5.Id -StartTimeUtc $wrongStart5 -CpuPercent 97 -AliveSeconds 600

        $stopped5 = Stop-AgentShellOrphanProcesses -GetRecords { , $rec5 } -TestParentAlive $deadParentAlways

        Test-Case "nothing is reported as stopped" (@($stopped5).Count -eq 0) "expected 0, got $(@($stopped5).Count)"
        Start-Sleep -Milliseconds 300
        $proc5.Refresh()
        Test-Case "the bystander process (StartTime never matched) is still alive" (-not $proc5.HasExited) "pid $($proc5.Id) was stopped even though its StartTime never matched the record"
    }
    finally {
        if (-not $proc5.HasExited) { Stop-Process -Id $proc5.Id -Force -ErrorAction SilentlyContinue }
    }

    # ---------------------------------------------------------------------------------------
    # Case 6: this sweep's own process (matched by $PID) is never a candidate, however it got
    # enumerated - proven directly: were the guard not applied, this very test process would
    # stop itself.
    # ---------------------------------------------------------------------------------------
    Write-Case "AC-2: this sweep never targets its own process"

    $rec6 = New-FakeShellRecord -ProcessId $PID -StartTimeUtc (Get-Process -Id $PID).StartTime.ToUniversalTime() -CpuPercent 100 -AliveSeconds 99999
    $stopped6 = Stop-AgentShellOrphanProcesses -GetRecords { , $rec6 } -TestParentAlive $deadParentAlways
    Test-Case "this test's own process is never reported as stopped" (@($stopped6).Count -eq 0) "expected 0, got $(@($stopped6).Count) - this sweep tried to stop its own process"

    # ---------------------------------------------------------------------------------------
    # Case 7: -WhatIf reports what would be stopped without actually stopping anything - the
    # dry-run seam a caller (or a future test) can use to preview the effect.
    # ---------------------------------------------------------------------------------------
    Write-Case "AC-2: -WhatIf reports the candidate without stopping it"

    $proc7 = New-FakeShellCandidateProcess
    try {
        $rec7 = New-FakeShellRecord -ProcessId $proc7.Id -StartTimeUtc $proc7.StartTime.ToUniversalTime() -CpuPercent 97 -AliveSeconds 600

        $stopped7 = Stop-AgentShellOrphanProcesses -GetRecords { , $rec7 } -TestParentAlive $deadParentAlways -WhatIf

        Test-Case "the candidate is reported under -WhatIf" (@($stopped7).Count -eq 1) "expected 1, got $(@($stopped7).Count)"
        Start-Sleep -Milliseconds 300
        $proc7.Refresh()
        Test-Case "the process is NOT actually stopped under -WhatIf" (-not $proc7.HasExited) "pid $($proc7.Id) was stopped despite -WhatIf"
    }
    finally {
        if (-not $proc7.HasExited) { Stop-Process -Id $proc7.Id -Force -ErrorAction SilentlyContinue }
    }

    # ---------------------------------------------------------------------------------------
    # Case 8: the real reader throws when its records are unavailable (no source on
    # this host, or a failed query). The sweep must stop nothing and must not throw. Source
    # and query are made up; no process is enumerated.
    # ---------------------------------------------------------------------------------------
    Write-Case "Unavailable or failed orphan records stop nothing"

    foreach ($unavailableCase in @(
            @{ Name = "no source"; GetRecords = { Get-AgentShellOrphanProcessRecords -Source None } }
            @{ Name = "failed query"; GetRecords = { Get-AgentShellOrphanProcessRecords -Source Windows -GetRows { throw "made-up CIM failure" } } }
        )) {
        $threw8 = $null
        $stopped8 = @()
        try {
            $stopped8 = Stop-AgentShellOrphanProcesses -GetRecords $unavailableCase.GetRecords -TestParentAlive $deadParentAlways
        }
        catch {
            $threw8 = $_.Exception.Message
        }
        Test-Case "$($unavailableCase.Name): the sweep does not throw" ($null -eq $threw8) "it threw: $threw8"
        Test-Case "$($unavailableCase.Name): nothing is reported as stopped" (@($stopped8).Count -eq 0) "expected 0, got $(@($stopped8).Count)"
    }
}
finally {
}

Complete-Tests
