# Scripts/lib/scratch-sweep.ps1's Invoke-ScratchOrphanSweep.
#
# scripts/tests/run-tests.ps1's own per-child sweep (Remove-ChildTestScratch) only
# runs from INSIDE a live run-tests.ps1 process, immediately after one of ITS OWN children
# returns - it has no chance to run at all when run-tests.ps1 ITSELF is the one that stops
# running mid-tier (a timeout kill, scripts/lib/infra-tests-watchdog.ps1; or a plain crash). This
# file proves Invoke-ScratchOrphanSweep closes that gap by direct mutation: it fabricates the exact
# on-disk shape a real orphaned child leaves (a canary naming a dead PID, plus the lock-root
# directory and anwisa-out-*.txt files it names) and checks the sweep removes it - never by reading
# the function's source.
#
# Cases 4/5/6 extend the same proof to a second canary shape,
# anwisa-tests-churner-canary-$PID.txt: verify-staged-batch-coverage-isolation.tests.ps1's own four
# Start-Process churner children, previously tracked only by that file's own in-process $churners
# array (an untracked-external-process shape). This canary names
# live processes directly, one `PID|StartTimeTicks` line per churner, never a LockRoot,
# so it needs its own cases rather than reusing Case 1/2's assertions unchanged. Case 6 is the
# direct mutation proof for the PID-reuse fix: a first version of this fix killed on a bare "is
# anything alive at this PID number" check, which the reviewer reproduced force-killing an
# unrelated `ping.exe` that had since recycled a dead churner's old PID - Case 4's own
# freshly-minted, correctly-ticked PIDs cannot catch that regression, only a deliberately
# mismatched StartTime (Case 6) can.
#
# Case 7 extends Case 2b's live-owner proof from the canary/lock-root pair to the
# live owner's OWN loose anwisa-out-*.txt data file, alongside a second, genuinely orphaned loose
# file planted in the same case to prove the age-based net still catches real orphans.
#
# Every case below runs the sweep against a private sandbox directory (-TempPath), never the
# real, shared %TEMP%: an earlier version of this file called
# Invoke-ScratchOrphanSweep with no scoping against the REAL %TEMP%, and the function itself (at
# the time) swept a live-owner canary once it aged past -MaxAgeMinutes - a canary's own
# LastWriteTime is a one-time start stamp (scripts/tests/_harness.ps1:149), never a heartbeat, so
# "old" says nothing about whether the owner is still running. The reviewer reproduced this
# directly: an isolated probe at -MaxAgeMinutes 5 deleted a live sibling's own lock root, anwisa-out
# file and canary from the shared %TEMP% - the same class of hazard an earlier review found once
# already in run-tests.ps1's own earlier sweep attempt. Fixed in the library itself (a live
# owner is never swept, at any age) AND here (every case now runs inside its own sandbox, so even
# a future regression in the library cannot reach a real sibling's scratch from this file again).
. "$PSScriptRoot\_harness.ps1"
. (Join-Path (Split-Path $PSScriptRoot -Parent) "lib\scratch-sweep.ps1")

$sandbox = Join-Path ([System.IO.Path]::GetTempPath()) "scratch-sweep-test-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
New-Item -ItemType Directory -Force -Path $sandbox | Out-Null

# A PID guaranteed dead: spawn a trivial child, let it exit, then reuse its now-free number.
# Windows does not reuse a PID instantly, so this is "almost certainly dead", not "certainly" -
# acceptable here because a false negative (a coincidental live reuse) only makes this specific
# assertion less likely to catch a regression on a rare run, never a false pass; it has never
# been observed in practice while writing this file.
function Get-AlmostCertainlyDeadPid {
    $p = Start-Process -FilePath $script:PsExe -ArgumentList @("-NoProfile", "-Command", "exit 0") -PassThru -NoNewWindow -Wait
    return $p.Id
}

try {
    # ---------------------------------------------------------------------------------------
    # Case 1: a dead-PID canary naming a real lock-root directory and matching anwisa-out-*.txt
    # files - proves the exact gap this issue closes: nothing but THIS sweep ever reads a canary
    # whose owner already died outside of run-tests.ps1's own in-process loop.
    # ---------------------------------------------------------------------------------------
    Write-Case "a dead-PID canary's lock root and matching anwisa-out-* files are swept"

    $deadPid1 = Get-AlmostCertainlyDeadPid
    $runId1 = "orphantest-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
    $lockRoot1 = Join-Path $sandbox "anwisa-tests-$runId1"
    $canary1 = Join-Path $sandbox "anwisa-tests-canary-$deadPid1.txt"
    $outA1 = Join-Path $sandbox "anwisa-out-$runId1-a.txt"
    $outB1 = Join-Path $sandbox "anwisa-out-$runId1-b.txt"

    New-Item -ItemType Directory -Force -Path $lockRoot1 | Out-Null
    Set-Content -LiteralPath (Join-Path $lockRoot1 "marker.txt") -Value "orphan" -Encoding UTF8
    [System.IO.File]::WriteAllText($canary1, $lockRoot1, [System.Text.Encoding]::UTF8)
    Set-Content -LiteralPath $outA1 -Value "a" -Encoding UTF8
    Set-Content -LiteralPath $outB1 -Value "b" -Encoding UTF8

    $result1 = Invoke-ScratchOrphanSweep -MaxAgeMinutes 120 -TempPath $sandbox

    Test-Case "the canary file itself is removed" (-not (Test-Path -LiteralPath $canary1)) "canary still present: $canary1"
    Test-Case "the lock-root directory it named is removed" (-not (Test-Path -LiteralPath $lockRoot1)) "lock root still present: $lockRoot1"
    Test-Case "the matching anwisa-out-*.txt files are removed" ((-not (Test-Path -LiteralPath $outA1)) -and (-not (Test-Path -LiteralPath $outB1))) "loose files survived the sweep"
    Test-Case "the sweep counts this as a dead-PID sweep" ($result1.SweptDeadPid -ge 1) "SweptDeadPid=$($result1.SweptDeadPid)"

    # ---------------------------------------------------------------------------------------
    # Case 2: a canary naming a LIVE, recent PID (this test process itself) must NOT be swept -
    # the control every mutation-proof case needs, and the direct proof that the sweep cannot
    # delete a real sibling's still-in-flight scratch (the exact hazard an earlier review found in
    # run-tests.ps1's own earlier PID-keyed sweep attempt).
    # ---------------------------------------------------------------------------------------
    Write-Case "control: a canary naming a live, recent owner is left alone"

    $runId2 = "orphantest-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
    $lockRoot2 = Join-Path $sandbox "anwisa-tests-$runId2"
    $canary2 = Join-Path $sandbox "anwisa-tests-canary-$PID.txt"

    New-Item -ItemType Directory -Force -Path $lockRoot2 | Out-Null
    [System.IO.File]::WriteAllText($canary2, $lockRoot2, [System.Text.Encoding]::UTF8)

    Invoke-ScratchOrphanSweep -MaxAgeMinutes 120 -TempPath $sandbox | Out-Null

    Test-Case "a live owner's lock root survives" (Test-Path -LiteralPath $lockRoot2) "lock root was removed even though its owner (this process, pid=$PID) is alive"

    # ---------------------------------------------------------------------------------------
    # Case 2b: the SAME live-owner canary as Case 2, but its own
    # LastWriteTime is back-dated well past a short -MaxAgeMinutes - the literal mutation that
    # caught the bug: a live owner must survive regardless of how old its canary is, because
    # that timestamp is a one-time start stamp, never a heartbeat (a long-running or merely slow
    # real run, AC-5, looks identical to an old orphan by age alone).
    # ---------------------------------------------------------------------------------------
    Write-Case "a live owner's OLD canary still survives a short -MaxAgeMinutes"

    (Get-Item -LiteralPath $canary2).LastWriteTime = (Get-Date).AddMinutes(-10)

    $result2b = Invoke-ScratchOrphanSweep -MaxAgeMinutes 5 -TempPath $sandbox

    Test-Case "a live owner's lock root survives even with an old canary and a short age limit" (Test-Path -LiteralPath $lockRoot2) "lock root was removed - age was applied to a live-owner canary again"
    Test-Case "the sweep does not count the live owner's old canary as swept" ($result2b.SweptDeadPid -eq 0) "SweptDeadPid=$($result2b.SweptDeadPid), expected 0"

    # ---------------------------------------------------------------------------------------
    # Case 3: a loose anwisa-out-*.txt file with NO canary at all, old enough to be stale - the
    # catch-all safety net for the ~1800-file backlog found in %TEMP% (most of which
    # predate the canary mechanism entirely or already lost their canary some other way).
    # ---------------------------------------------------------------------------------------
    Write-Case "a stale, canary-less anwisa-out-*.txt file is swept by the age-based net"

    $loose3 = Join-Path $sandbox "anwisa-out-orphantest-$([guid]::NewGuid().ToString('N').Substring(0, 8))-x.txt"
    Set-Content -LiteralPath $loose3 -Value "stale" -Encoding UTF8
    # Back-date it well past the sweep's own cutoff (MaxAgeMinutes below) - a freshly created
    # file would otherwise legitimately survive as "might still be in use", the same reasoning
    # this sweep itself applies to a real in-flight run.
    (Get-Item -LiteralPath $loose3).LastWriteTime = (Get-Date).AddMinutes(-10)

    $result3 = Invoke-ScratchOrphanSweep -MaxAgeMinutes 5 -TempPath $sandbox

    Test-Case "the stale loose file is removed" (-not (Test-Path -LiteralPath $loose3)) "file survived: $loose3"
    Test-Case "the sweep counts this as a stale sweep" ($result3.SweptStale -ge 1) "SweptStale=$($result3.SweptStale)"

    # ---------------------------------------------------------------------------------------
    # Case 4: a dead-PID churner canary naming two real, independently-killable
    # processes, each with its OWN correct `PID|StartTimeTicks` line - the untracked-external-
    # process shape of verify-staged-batch-coverage-isolation.tests.ps1's own four
    # Start-Process churner children. Unlike Case 1's plain canary,
    # this shape names PIDs directly, one per line, never a LockRoot - proves the sweep
    # kills every named live process whose identity actually matches and does not try to
    # Test-Path/Remove-Item -Recurse a bare PID number as if it were a path.
    # ---------------------------------------------------------------------------------------
    Write-Case "a dead-PID churner canary's named live processes are killed"

    function New-FakeChurner {
        $startArgs = @{
            FilePath     = $script:PsExe
            ArgumentList = @("-NoProfile", "-Command", "Start-Sleep -Seconds 300")
            PassThru     = $true
        }
        $startArgs["NoNewWindow"] = $true
        return (Start-Process @startArgs)
    }

    $deadPid4 = Get-AlmostCertainlyDeadPid
    $churner4a = New-FakeChurner
    $churner4b = New-FakeChurner
    $churnerCanary4 = Join-Path $sandbox "anwisa-tests-churner-canary-$deadPid4.txt"
    try {
        Test-Case "both fake churners are alive before the sweep" ((-not $churner4a.HasExited) -and (-not $churner4b.HasExited)) "setup broken: a fake churner ($($churner4a.Id) / $($churner4b.Id)) is already dead before the sweep even ran"

        [System.IO.File]::WriteAllText($churnerCanary4, "$($churner4a.Id)|$($churner4a.StartTime.Ticks)`n$($churner4b.Id)|$($churner4b.StartTime.Ticks)", [System.Text.Encoding]::UTF8)

        $result4 = Invoke-ScratchOrphanSweep -MaxAgeMinutes 120 -TempPath $sandbox

        Test-Case "the churner canary file itself is removed" (-not (Test-Path -LiteralPath $churnerCanary4)) "canary still present: $churnerCanary4"
        Test-Case "the sweep counts SweptChurnerPids for both named processes" ($result4.SweptChurnerPids -ge 2) "SweptChurnerPids=$($result4.SweptChurnerPids), expected >=2"

        Start-Sleep -Milliseconds 500
        $churner4a.Refresh()
        $churner4b.Refresh()
        Test-Case "both named churner processes are actually dead after the sweep (not merely counted)" `
            ($churner4a.HasExited -and $churner4b.HasExited) `
            "process $($churner4a.Id)/$($churner4b.Id) still alive (HasExited=$($churner4a.HasExited)/$($churner4b.HasExited)) - the sweep counted a kill it did not perform"
    }
    finally {
        if (-not $churner4a.HasExited) { Stop-Process -Id $churner4a.Id -Force -ErrorAction SilentlyContinue }
        if (-not $churner4b.HasExited) { Stop-Process -Id $churner4b.Id -Force -ErrorAction SilentlyContinue }
        Remove-Item -LiteralPath $churnerCanary4 -Force -ErrorAction SilentlyContinue
    }

    # ---------------------------------------------------------------------------------------
    # Case 5 (control): a churner canary naming a LIVE, recent owner PID (this test
    # process) must NOT be swept - the same live-owner control Case 2 already applies to the
    # plain shape, extended to the new one. Names this test process's OWN pid+StartTime
    # (guaranteed alive and correct) as one of the "churner" lines to prove a live-owner canary is
    # never even opened for its named PIDs, not merely that killing them would be wrong.
    # ---------------------------------------------------------------------------------------
    Write-Case "control: a churner canary naming a live, recent owner is left alone"

    $thisProc = Get-Process -Id $PID
    $churnerCanary5 = Join-Path $sandbox "anwisa-tests-churner-canary-$PID.txt"
    [System.IO.File]::WriteAllText($churnerCanary5, "$PID|$($thisProc.StartTime.Ticks)", [System.Text.Encoding]::UTF8)

    $result5 = Invoke-ScratchOrphanSweep -MaxAgeMinutes 120 -TempPath $sandbox

    Test-Case "a live owner's churner canary survives" (Test-Path -LiteralPath $churnerCanary5) "churner canary was removed even though its owner (this process, pid=$PID) is alive"
    Test-Case "the sweep does not count the live owner's churner canary as swept" ($result5.SweptChurnerPids -eq 0) "SweptChurnerPids=$($result5.SweptChurnerPids), expected 0"
    Remove-Item -LiteralPath $churnerCanary5 -Force -ErrorAction SilentlyContinue

    # ---------------------------------------------------------------------------------------
    # Case 6 (the direct mutation proof for the PID-reuse fix a review demanded):
    # a dead-owner churner canary names a PID that IS currently alive and answering, but belongs
    # to a process that is NOT the churner the canary was written for (simulated PID reuse - the
    # canary's recorded StartTimeTicks deliberately does NOT match the live process's real
    # StartTime). Case 4 above cannot catch a regression here: its PIDs are freshly created by
    # this very test with correct ticks, so a version of the sweep that killed on PID alone would
    # still pass it. This case is the one that goes red if that identity check is ever removed
    # or bypassed - the reviewer's own reproduction used a real ping.exe in this exact role.
    # ---------------------------------------------------------------------------------------
    Write-Case "a churner canary naming a live PID with a MISMATCHED StartTime is not killed (simulated PID reuse)"

    $deadPid6 = Get-AlmostCertainlyDeadPid
    $bystander6 = New-FakeChurner
    $churnerCanary6 = Join-Path $sandbox "anwisa-tests-churner-canary-$deadPid6.txt"
    try {
        Test-Case "the bystander process is alive before the sweep" (-not $bystander6.HasExited) "setup broken: the bystander process ($($bystander6.Id)) is already dead before the sweep even ran"

        # A StartTime that cannot possibly be the bystander's real one (its own StartTime plus a
        # full day) - stands in for "the canary was written for a DIFFERENT, now-exited process
        # that used to hold this same PID number", the exact shape a real PID recycle produces.
        $wrongTicks = $bystander6.StartTime.AddDays(1).Ticks
        [System.IO.File]::WriteAllText($churnerCanary6, "$($bystander6.Id)|$wrongTicks", [System.Text.Encoding]::UTF8)

        $result6 = Invoke-ScratchOrphanSweep -MaxAgeMinutes 120 -TempPath $sandbox

        Test-Case "the stale churner canary is still removed (its dead owner is real, only the named PID's identity doesn't match)" (-not (Test-Path -LiteralPath $churnerCanary6)) "canary still present: $churnerCanary6"
        Test-Case "the sweep does not count a StartTime mismatch as a kill" ($result6.SweptChurnerPids -eq 0) "SweptChurnerPids=$($result6.SweptChurnerPids), expected 0 - a PID-reuse bystander was counted as swept"

        Start-Sleep -Milliseconds 500
        $bystander6.Refresh()
        Test-Case "the bystander process (never named correctly) is still alive after the sweep" (-not $bystander6.HasExited) "process $($bystander6.Id) was killed even though its StartTime never matched the canary's - PID-reuse identity check regressed"
    }
    finally {
        if (-not $bystander6.HasExited) { Stop-Process -Id $bystander6.Id -Force -ErrorAction SilentlyContinue }
        Remove-Item -LiteralPath $churnerCanary6 -Force -ErrorAction SilentlyContinue
    }

    # ---------------------------------------------------------------------------------------
    # Case 7: a live owner's canary, lock root AND loose anwisa-out-*.txt data file are
    # all aged well past a short -MaxAgeMinutes - the exact reproduction of the bug: the library
    # already protects the canary and lock root from the age-based net regardless of age (Case
    # 2b above), but the age-based loose-file catch-all never knew about a live canary at all, so
    # a live owner's OWN data file was still swept once it crossed -MaxAgeMinutes even though its
    # canary survived. A second, genuinely orphaned loose file (no canary naming its run id at
    # all) is planted alongside it to prove the age-based net still works for real orphans - this
    # fix must not turn into "nothing loose is ever swept again".
    # ---------------------------------------------------------------------------------------
    Write-Case "a live owner's loose anwisa-out-*.txt data file survives the age-based catch-all"

    $runId7 = "orphantest-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
    $lockRoot7 = Join-Path $sandbox "anwisa-tests-$runId7"
    $canary7 = Join-Path $sandbox "anwisa-tests-canary-$PID.txt"
    $liveOut7 = Join-Path $sandbox "anwisa-out-$runId7-a.txt"
    $unrelatedOrphanOut7 = Join-Path $sandbox "anwisa-out-orphantest-$([guid]::NewGuid().ToString('N').Substring(0, 8))-x.txt"

    New-Item -ItemType Directory -Force -Path $lockRoot7 | Out-Null
    [System.IO.File]::WriteAllText($canary7, $lockRoot7, [System.Text.Encoding]::UTF8)
    Set-Content -LiteralPath $liveOut7 -Value "live" -Encoding UTF8
    Set-Content -LiteralPath $unrelatedOrphanOut7 -Value "orphan" -Encoding UTF8

    # Back-date the canary, lock root and live owner's own data file to 600 minutes old - the
    # issue's own repro numbers - then sweep at -MaxAgeMinutes 5, well below all of them.
    (Get-Item -LiteralPath $canary7).LastWriteTime = (Get-Date).AddMinutes(-600)
    (Get-Item -LiteralPath $lockRoot7).LastWriteTime = (Get-Date).AddMinutes(-600)
    (Get-Item -LiteralPath $liveOut7).LastWriteTime = (Get-Date).AddMinutes(-600)
    (Get-Item -LiteralPath $unrelatedOrphanOut7).LastWriteTime = (Get-Date).AddMinutes(-600)

    $result7 = Invoke-ScratchOrphanSweep -MaxAgeMinutes 5 -TempPath $sandbox

    Test-Case "the live owner's canary survives" (Test-Path -LiteralPath $canary7) "canary was removed even though its owner (this process, pid=$PID) is alive"
    Test-Case "the live owner's lock root survives" (Test-Path -LiteralPath $lockRoot7) "lock root was removed even though its owner is alive"
    Test-Case "the live owner's own loose anwisa-out-*.txt data file survives" (Test-Path -LiteralPath $liveOut7) "data file was swept by the age-based catch-all even though its owning canary is still live"
    Test-Case "an unrelated, genuinely orphaned loose file with no live canary is still swept" (-not (Test-Path -LiteralPath $unrelatedOrphanOut7)) "unrelated orphan file survived: $unrelatedOrphanOut7 - the age-based net must still catch real orphans"
    Test-Case "the sweep still counts the unrelated orphan as a stale sweep" ($result7.SweptStale -ge 1) "SweptStale=$($result7.SweptStale), expected >=1"

    Remove-Item -LiteralPath $canary7 -Force -ErrorAction SilentlyContinue
    Remove-Item -Recurse -Force -LiteralPath $lockRoot7 -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $liveOut7 -Force -ErrorAction SilentlyContinue

    # ---------------------------------------------------------------------------------------
    # Cases 8-10: the scratch prefix was renamed from "rfg" to
    # "anwisa". Scratch a run left under the old prefix before the rename must still be swept,
    # and still protected while its owner lives - a sweep that knew only the new prefix would
    # leave it on disk forever without a trace.
    # ---------------------------------------------------------------------------------------
    Write-Case "a dead-PID canary under the old rfg prefix is swept with its lock root and files"

    $deadPid8 = Get-AlmostCertainlyDeadPid
    $runId8 = "orphantest-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
    $lockRoot8 = Join-Path $sandbox "rfg-tests-$runId8"
    $canary8 = Join-Path $sandbox "rfg-tests-canary-$deadPid8.txt"
    $out8 = Join-Path $sandbox "rfg-out-$runId8-a.txt"
    New-Item -ItemType Directory -Force -Path $lockRoot8 | Out-Null
    [System.IO.File]::WriteAllText($canary8, $lockRoot8, [System.Text.Encoding]::UTF8)
    Set-Content -LiteralPath $out8 -Value "a" -Encoding UTF8

    $result8 = Invoke-ScratchOrphanSweep -MaxAgeMinutes 120 -TempPath $sandbox

    Test-Case "the old-prefix canary is removed" (-not (Test-Path -LiteralPath $canary8)) "canary still present: $canary8"
    Test-Case "the old-prefix lock root is removed" (-not (Test-Path -LiteralPath $lockRoot8)) "lock root still present: $lockRoot8"
    Test-Case "the old-prefix rfg-out file of that run is removed" (-not (Test-Path -LiteralPath $out8)) "file still present: $out8"
    Test-Case "the sweep counts the old-prefix canary as a dead-PID sweep" ($result8.SweptDeadPid -ge 1) "SweptDeadPid=$($result8.SweptDeadPid)"

    Write-Case "a stale, canary-less rfg-out-*.txt file is swept and counted"

    $loose9 = Join-Path $sandbox "rfg-out-orphantest-$([guid]::NewGuid().ToString('N').Substring(0, 8))-x.txt"
    Set-Content -LiteralPath $loose9 -Value "stale" -Encoding UTF8
    (Get-Item -LiteralPath $loose9).LastWriteTime = (Get-Date).AddMinutes(-10)
    $fresh9 = Join-Path $sandbox "rfg-out-orphantest-$([guid]::NewGuid().ToString('N').Substring(0, 8))-y.txt"
    Set-Content -LiteralPath $fresh9 -Value "fresh" -Encoding UTF8

    $result9 = Invoke-ScratchOrphanSweep -MaxAgeMinutes 5 -TempPath $sandbox

    Test-Case "the stale old-prefix file is removed" (-not (Test-Path -LiteralPath $loose9)) "file survived: $loose9"
    Test-Case "the sweep counts it as a stale sweep" ($result9.SweptStale -ge 1) "SweptStale=$($result9.SweptStale)"
    Test-Case "a fresh old-prefix file is reported as remaining" ($result9.Remaining -ge 1) "Remaining=$($result9.Remaining), expected the fresh file to be counted"
    Remove-Item -LiteralPath $fresh9 -Force -ErrorAction SilentlyContinue

    Write-Case "a live owner's old-prefix data file survives the age-based catch-all"

    $runId10 = "livetest-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
    $lockRoot10 = Join-Path $sandbox "rfg-tests-$runId10"
    $canary10 = Join-Path $sandbox "rfg-tests-canary-$PID.txt"
    $liveOut10 = Join-Path $sandbox "rfg-out-$runId10-a.txt"
    New-Item -ItemType Directory -Force -Path $lockRoot10 | Out-Null
    [System.IO.File]::WriteAllText($canary10, $lockRoot10, [System.Text.Encoding]::UTF8)
    Set-Content -LiteralPath $liveOut10 -Value "live" -Encoding UTF8
    (Get-Item -LiteralPath $liveOut10).LastWriteTime = (Get-Date).AddMinutes(-600)

    Invoke-ScratchOrphanSweep -MaxAgeMinutes 5 -TempPath $sandbox | Out-Null

    Test-Case "the live owner's old-prefix lock root survives" (Test-Path -LiteralPath $lockRoot10) "lock root was removed even though its owner (pid=$PID) is alive"
    Test-Case "the live owner's old-prefix data file survives" (Test-Path -LiteralPath $liveOut10) "data file was swept even though its old-prefix canary is still live"

    # Case 11: the producer side. The names this very process got from
    # _harness.ps1 carry the new prefix; cases 8-10 cover only scratch left under the old one.
    Write-Case "the harness writes its own scratch under the anwisa- prefix"

    $ownLockLeaf = Split-Path -Leaf $script:LockRoot
    $ownCanaryLeaf = Split-Path -Leaf $script:LockRootCanaryPath
    $ownOutLeaf = Split-Path -Leaf (Get-OutPath "probe")
    Test-Case "the lock root is anwisa-tests-<runId>" ($ownLockLeaf -eq "anwisa-tests-$script:RunId") "lock root leaf: $ownLockLeaf"
    Test-Case "the canary is anwisa-tests-canary-<pid>.txt" ($ownCanaryLeaf -eq "anwisa-tests-canary-$PID.txt") "canary leaf: $ownCanaryLeaf"
    Test-Case "the out file is anwisa-out-<runId>-<name>.txt" ($ownOutLeaf -eq "anwisa-out-$script:RunId-probe.txt") "out file leaf: $ownOutLeaf"
}
finally {
    Remove-Item -Recurse -Force -LiteralPath $sandbox -ErrorAction SilentlyContinue
}

Complete-Tests
