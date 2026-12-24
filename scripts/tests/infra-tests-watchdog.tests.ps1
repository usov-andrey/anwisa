# Scripts/verify.ps1's own call into scripts/tests/run-tests.ps1 used
# to have no time limit and no way to notice its direct child disappearing - a reviewer
# hit exactly that shape twice (run-tests.ps1 gone from the process list, verify.ps1 still
# blocked with 6-7 seconds of CPU over ~50 minutes). scripts/lib/infra-tests-watchdog.ps1's
# Invoke-InfraTestsWatchdog is the fix; this file proves its three required behaviors by direct
# mutation, never by reading its source: a genuinely hung process is force-
# terminated at a short budget (AC-1), a child process killed out from under it is reported as a
# distinct, fast error (AC-2), and an ordinary fast run stays green throughout (the AC-4 control
# every mutation-proof case needs alongside the two failure modes).
. "$PSScriptRoot\_harness.ps1"
. (Join-Path (Split-Path $PSScriptRoot -Parent) "lib\infra-tests-watchdog.ps1")

function New-WatchdogFixture([string]$Body) {
    $path = Join-Path ([System.IO.Path]::GetTempPath()) "rfg-watchdog-fixture-$([guid]::NewGuid().ToString('N')).ps1"
    Set-Content -LiteralPath $path -Value $Body -Encoding UTF8
    return $path
}

# ---------------------------------------------------------------------------------------
# Case 1 (control): an ordinary, fast-exiting child - proves the watchdog is transparent on the
# path every real green verify.ps1 run actually takes, not just on the two failure paths below.
# ---------------------------------------------------------------------------------------
Write-Case "AC-4 control: an ordinary fast run reports the child's real exit code, no watchdog trip"

$fixture1 = New-WatchdogFixture 'exit 7'
$out1 = Get-OutPath "watchdog-normal-out"
$err1 = Get-OutPath "watchdog-normal-err"
try {
    $result1 = Invoke-InfraTestsWatchdog -PsExe $script:PsExe -ScriptPath $fixture1 -OutFile $out1 -ErrFile $err1 -TimeoutSeconds 30 -PollIntervalSeconds 1

    Test-Case "the child's own exit code (7) is reported, not a sentinel" ($result1.ExitCode -eq 7) "got $($result1.ExitCode)"
    Test-Case "TimedOut is false" (-not $result1.TimedOut) "n/a"
}
finally {
    Remove-Item -LiteralPath $fixture1 -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $out1 -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $err1 -ErrorAction SilentlyContinue
}

# ---------------------------------------------------------------------------------------
# Case 2 (AC-1): a genuinely hung child (sleeps far longer than the budget given here) - proves
# the watchdog terminates it AT the budget, not after its real duration, and reports it red.
# ---------------------------------------------------------------------------------------
Write-Case "AC-1: a hung run is force-terminated at the time budget and reported red"

$fixture2 = New-WatchdogFixture 'Start-Sleep -Seconds 300'
$out2 = Get-OutPath "watchdog-hang-out"
$err2 = Get-OutPath "watchdog-hang-err"
$pollState2 = [pscustomobject]@{ Count = 0 }
try {
    $sw2 = [System.Diagnostics.Stopwatch]::StartNew()
    $result2 = Invoke-InfraTestsWatchdog -PsExe $script:PsExe -ScriptPath $fixture2 -OutFile $out2 -ErrFile $err2 -TimeoutSeconds 3 -PollIntervalSeconds 1 -OnPoll { $pollState2.Count++ }
    $sw2.Stop()

    Test-Case "TimedOut is true" ($result2.TimedOut) "n/a"
    Test-Case "ExitCode is a failure sentinel, never 0" ($result2.ExitCode -ne 0) "got $($result2.ExitCode)"
    Test-Case "the watchdog gave up close to its own 3s budget, not the fixture's own 300s sleep" ($sw2.Elapsed.TotalSeconds -lt 30) "took $($sw2.Elapsed.TotalSeconds)s"
    Test-Case "the bounded foreground poll callback ran while the child was active" ($pollState2.Count -gt 0) "callback count was $($pollState2.Count)"
    # Bounded retry, not a single check (mirroring
    # scripts/tests/wait-child-bounded.tests.ps1's own Case 2): the
    # watchdog's own reap call (Invoke-InfraTestsWatchdog's WaitForExit after Stop-ProcessTreeHard)
    # already waits out the common case, but a SIGKILLed process can still sit as a zombie a
    # little longer under real CI load before `Get-Process`/`ps` stops reporting it - this only
    # tolerates that reap latency, it does not tolerate the process actually staying alive (a
    # real survivor still fails after the deadline, same as before).
    $stillAliveDeadline2 = (Get-Date).AddSeconds(10)
    $stillAlive2 = $true
    while ((Get-Date) -lt $stillAliveDeadline2) {
        if (-not (Get-Process -Id $result2.ChildPid -ErrorAction SilentlyContinue)) { $stillAlive2 = $false; break }
        Start-Sleep -Milliseconds 200
    }
    Test-Case "the killed child no longer exists" (-not $stillAlive2) "pid $($result2.ChildPid) was still alive after the watchdog gave up, even after a further 10s reap-tolerant retry"
}
finally {
    Remove-Item -LiteralPath $fixture2 -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $out2 -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $err2 -ErrorAction SilentlyContinue
}

# ---------------------------------------------------------------------------------------
# Case 3 (AC-2): the child process is killed OUT FROM UNDER the watchdog by an independent
# process, mid-run - the literal mutation the task asks for (an "artificially killed
# child"). A background job polls for the fixture's own PID file, then force-kills that PID
# while Invoke-InfraTestsWatchdog is still in its own wait loop. A generous 60s budget on the
# call itself means a correct, fast detection and an incorrect 60s TimedOut both have room to
# happen, so this case can actually tell them apart instead of both looking the same under a
# tight budget - proving AC-2's own wording directly: the parent NOTICES the kill (a real,
# non-fabricated exit code comes back), it is an EXPLICIT error (TimedOut stays false - this
# is not the generic timeout net, Invoke-Step still sees a nonzero exit), and it is FAST (well
# under the 60s budget, not an infinite wait).
# ---------------------------------------------------------------------------------------
Write-Case "AC-2: a child killed from outside is noticed fast, as an explicit non-zero exit, never an infinite wait"

$pidFile3 = [System.IO.Path]::GetTempFileName()
$fixture3 = New-WatchdogFixture @"
[System.IO.File]::WriteAllText('$pidFile3', `$PID.ToString())
Start-Sleep -Seconds 300
"@
$out3 = Get-OutPath "watchdog-vanish-out"
$err3 = Get-OutPath "watchdog-vanish-err"
$killerJob = $null
try {
    $killerJob = Start-Job -ScriptBlock {
        param($PidFile)
        $deadline = (Get-Date).AddSeconds(20)
        while ((Get-Date) -lt $deadline) {
            if (Test-Path -LiteralPath $PidFile) {
                $raw = (Get-Content -LiteralPath $PidFile -Raw -ErrorAction SilentlyContinue)
                if ($raw -and $raw.Trim()) {
                    $childPid = [int]$raw.Trim()
                    Start-Sleep -Milliseconds 500
                    Stop-Process -Id $childPid -Force -ErrorAction SilentlyContinue
                    return
                }
            }
            Start-Sleep -Milliseconds 100
        }
    } -ArgumentList $pidFile3

    $sw3 = [System.Diagnostics.Stopwatch]::StartNew()
    $result3 = Invoke-InfraTestsWatchdog -PsExe $script:PsExe -ScriptPath $fixture3 -OutFile $out3 -ErrFile $err3 -TimeoutSeconds 60 -PollIntervalSeconds 1
    $sw3.Stop()

    Test-Case "the parent is not left waiting forever - a real exit code comes back" ($result3.ExitCode -ne 0) "got $($result3.ExitCode)"
    Test-Case "TimedOut is false (this is not AC-1's generic timeout net - the kill was noticed directly)" (-not $result3.TimedOut) "n/a"
    Test-Case "detected well before the 60s time budget (fast, not an infinite wait)" ($sw3.Elapsed.TotalSeconds -lt 30) "took $($sw3.Elapsed.TotalSeconds)s"
}
finally {
    if ($killerJob) { Remove-Job -Job $killerJob -Force -ErrorAction SilentlyContinue }
    Remove-Item -LiteralPath $fixture3 -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $pidFile3 -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $out3 -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $err3 -ErrorAction SilentlyContinue
}

# ---------------------------------------------------------------------------------------
# Case 4: a caller that loses a lease while its child is running must fence that child before
# another session can use the released resource. The semaphore wiring returns literal $false
# from its renewal callback, so this mutation proves the watchdog kills the entire protected
# tree instead of letting the caller continue outside the coordination boundary.
# ---------------------------------------------------------------------------------------
Write-Case "a failed maintenance renewal fences the protected child before another holder can proceed"

$fixture4 = New-WatchdogFixture 'Start-Sleep -Seconds 300'
$out4 = Get-OutPath "watchdog-fence-out"
$err4 = Get-OutPath "watchdog-fence-err"
try {
    $result4 = Invoke-InfraTestsWatchdog -PsExe $script:PsExe -ScriptPath $fixture4 -OutFile $out4 -ErrFile $err4 -TimeoutSeconds 60 -PollIntervalSeconds 1 -OnPoll { return $false }

    Test-Case "a literal false maintenance result marks the child as fenced" $result4.StoppedByPoll "StoppedByPoll was false"
    Test-Case "fencing is distinct from the normal timeout budget" (-not $result4.TimedOut) "TimedOut was true"
    Test-Case "a fenced child reports a failing exit code" ($result4.ExitCode -ne 0) "got $($result4.ExitCode)"
    $stillAliveDeadline4 = (Get-Date).AddSeconds(10)
    $stillAlive4 = $true
    while ((Get-Date) -lt $stillAliveDeadline4) {
        if (-not (Get-Process -Id $result4.ChildPid -ErrorAction SilentlyContinue)) { $stillAlive4 = $false; break }
        Start-Sleep -Milliseconds 200
    }
    Test-Case "the fenced child no longer exists before the caller returns" (-not $stillAlive4) "pid $($result4.ChildPid) was still alive after fencing"
}
finally {
    Remove-Item -LiteralPath $fixture4 -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $out4 -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $err4 -ErrorAction SilentlyContinue
}

# ---------------------------------------------------------------------------------------
# Case 5: a maintenance request can time out after the server has accepted it. The semaphore
# caller therefore retries transient renewal errors while its last confirmed TTL remains safe;
# the watchdog must not treat ordinary callback diagnostics as the literal fencing signal.
# ---------------------------------------------------------------------------------------
Write-Case "a transient maintenance failure does not fence a child that a later poll can maintain"

$fixture5 = New-WatchdogFixture 'Start-Sleep -Seconds 3; exit 0'
$out5 = Get-OutPath "watchdog-transient-renewal-out"
$err5 = Get-OutPath "watchdog-transient-renewal-err"
try {
    $result5 = Invoke-InfraTestsWatchdog -PsExe $script:PsExe -ScriptPath $fixture5 -OutFile $out5 -ErrFile $err5 -TimeoutSeconds 30 -PollIntervalSeconds 0.5 -OnPoll {
        Write-Output "transient renewal timeout; retrying"
    }

    Test-Case "a non-fencing transient callback lets the child complete" ($result5.ExitCode -eq 0) "got $($result5.ExitCode)"
    Test-Case "a transient callback does not set StoppedByPoll" (-not $result5.StoppedByPoll) "StoppedByPoll was true"
}
finally {
    Remove-Item -LiteralPath $fixture5 -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $out5 -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $err5 -ErrorAction SilentlyContinue
}

# ---------------------------------------------------------------------------------------
# Case 6: a poll callback whose output happens to include an int 0 - the exact
# `-contains $false` type-coercion trap the issue names (an accidentally-unsuppressed
# $proc.ExitCode, a counter, ...). `-contains` compares via `-eq`, which converts the RIGHT
# operand to the type of each LEFT (element) - `0 -eq $false` is true under that conversion even
# though 0 is never actually a [bool]. Only a literal [bool]$false may fence; ordinary output of
# any other type, whatever its value, must not.
# ---------------------------------------------------------------------------------------
Write-Case "an int 0 in the poll callback's output does not fence (only a literal `$false` does)"

$fixture6 = New-WatchdogFixture 'Start-Sleep -Seconds 3; exit 0'
$out6 = Get-OutPath "watchdog-int-zero-out"
$err6 = Get-OutPath "watchdog-int-zero-err"
try {
    $result6 = Invoke-InfraTestsWatchdog -PsExe $script:PsExe -ScriptPath $fixture6 -OutFile $out6 -ErrFile $err6 -TimeoutSeconds 30 -PollIntervalSeconds 0.5 -OnPoll {
        # Deliberately returns an int 0, not a bool - the shape a caller's own diagnostics
        # (an exit code, a counter) could produce by accident.
        0
    }

    Test-Case "an int 0 poll result lets the child complete, never fenced" ($result6.ExitCode -eq 0) "got $($result6.ExitCode)"
    Test-Case "StoppedByPoll stays false for a non-bool 0" (-not $result6.StoppedByPoll) "StoppedByPoll was true"
}
finally {
    Remove-Item -LiteralPath $fixture6 -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $out6 -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $err6 -ErrorAction SilentlyContinue
}

Write-Case 'outer verify relays sequential and parallel progress before the child exits'
# The bounds below leave room for two pwsh start-ups on an oversubscribed host (issue 4058: at a
# mean 1-min load of 32 on 4 CPUs both observer checks failed with the earlier 12 s deadline).
# They do not soften the check: the child waits for the release file the observer writes only
# after it has seen the progress, so a start line that is not relayed live is never seen before
# the observer's deadline (60 s), which stays below the child's own give-up time (90 s).
$release7 = Get-OutPath 'watchdog-live-release'
$fixture7 = New-WatchdogFixture @'
param([string]$Release)
Write-Host '== sequential.tests.ps1'
Write-Host '[verify-coverage] status=complete scope=full files=999/999'
Write-Host 'ordinary child output stays buffered'
[Console]::Write('[verify-pro')
Start-Sleep -Milliseconds 300
[Console]::WriteLine('gress] start parallel.tests.ps1 at 00:00:00Z')
$until = [datetime]::UtcNow.AddSeconds(90)
while (-not (Test-Path -LiteralPath $Release)) {
    if ([datetime]::UtcNow -gt $until) { exit 9 }
    Start-Sleep -Milliseconds 100
}
Write-Host '[verify-progress] finish parallel.tests.ps1 exit=0'
'@
$driver7 = New-WatchdogFixture @'
param([string]$Lib, [string]$Fixture, [string]$Release, [string]$Out, [string]$Err)
. $Lib
$r = Invoke-InfraTestsWatchdog -PsExe (Get-Process -Id $PID).Path -ScriptPath $Fixture -ScriptArgs @('-Release', $Release) -OutFile $Out -ErrFile $Err -TimeoutSeconds 120 -PollIntervalSeconds 0.2 -ForwardProgress
exit $r.ExitCode
'@
$out7 = Get-OutPath 'watchdog-live-out'
$err7 = Get-OutPath 'watchdog-live-err'
$driverOut7 = Get-OutPath 'watchdog-live-driver-out'
$driverErr7 = Get-OutPath 'watchdog-live-driver-err'
$driverProc7 = $null
try {
    $driverProc7 = Start-Process -FilePath $script:PsExe -ArgumentList @('-NoProfile', '-File', $driver7,
        '-Lib', (Join-Path $script:RepoRoot 'scripts/lib/infra-tests-watchdog.ps1'),
        '-Fixture', $fixture7, '-Release', $release7, '-Out', $out7, '-Err', $err7) `
        -NoNewWindow -PassThru -RedirectStandardOutput $driverOut7 -RedirectStandardError $driverErr7
    $deadline7 = [datetime]::UtcNow.AddSeconds(60)
    $live7 = ''
    do {
        $live7 = [IO.File]::ReadAllText($driverOut7)
        if ($live7 -match '\[infra-live\] \[verify-progress\] start parallel.tests.ps1') { break }
        Start-Sleep -Milliseconds 100
    } while ([datetime]::UtcNow -lt $deadline7 -and -not $driverProc7.HasExited)
    Test-Case 'parallel start reaches the observer while the child is still waiting' ($live7 -match '\[infra-live\] \[verify-progress\] start parallel.tests.ps1' -and -not $driverProc7.HasExited) $live7
    Test-Case 'sequential file name also survives a cancellation' ($live7 -match '\[infra-live\] == sequential.tests.ps1') $live7
    Set-Content -LiteralPath $release7 -Value 'release'
    $wait7 = Wait-ChildBounded -Proc $driverProc7 -TimeoutSeconds 150
    $live7 = [IO.File]::ReadAllText($driverOut7)
    Test-Case 'child retains its successful exit code' (-not $wait7.TimedOut -and $driverProc7.ExitCode -eq 0) "$live7 $([IO.File]::ReadAllText($driverErr7))"
    Test-Case 'final progress is drained on exit without duplication' ([regex]::Matches($live7, '\[infra-live\] \[verify-progress\] finish').Count -eq 1 -and [regex]::Matches($live7, '\[infra-live\] \[verify-progress\] start').Count -eq 1) $live7
    Test-Case 'coverage and ordinary output are never relayed as live diagnostics' ($live7 -notmatch '999/999|ordinary child output') $live7
    Test-Case 'complete buffered output is still available for the caller' ([IO.File]::ReadAllText($out7) -match '999/999') 'buffered output was consumed or overwritten'
}
finally {
    if ($driverProc7 -and -not $driverProc7.HasExited) {
        Stop-ProcessTreeHard $driverProc7.Id
        $driverProc7.WaitForExit(10000) | Out-Null
    }
    foreach ($file7 in @($fixture7, $driver7, $release7, $out7, $err7, $driverOut7, $driverErr7)) {
        Remove-Item -LiteralPath $file7 -Force -ErrorAction SilentlyContinue
    }
}

Complete-Tests
