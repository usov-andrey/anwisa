# Regression for _harness.ps1's own Wait-ChildBounded: added to
# give the test cases a bounded timeout by wrapping an
# already-started Start-Child process in the same poll-loop + Stop-ProcessTreeHard shape
# scripts/lib/infra-tests-watchdog.ps1's Invoke-InfraTestsWatchdog already uses one level up
# (see that file's own regression coverage, scripts/tests/infra-tests-watchdog.tests.ps1, for
# the sibling proof against the primitive THAT function wraps). Three real call sites
# (scripts/tests/run-tests-crash-cleanup.tests.ps1's Invoke-RunTestsChild and Case 3, and
# scripts/tests/run-tests-wide-file-sequencing.tests.ps1) now depend on Wait-ChildBounded
# actually bounding the wait and actually killing a hung process tree - this file proves both
# directly against the shared helper itself, not only indirectly through those callers' own
# behavioral assertions.
. "$PSScriptRoot\_harness.ps1"

function New-BoundedWaitFixtureCommand([string]$Body) {
    $path = Join-Path ([System.IO.Path]::GetTempPath()) "rfg-wait-bounded-fixture-$([guid]::NewGuid().ToString('N')).ps1"
    Set-Content -LiteralPath $path -Value $Body -Encoding UTF8
    return $path
}

# ---------------------------------------------------------------------------------------
# Case 1 (control): an ordinary, fast-exiting child - proves Wait-ChildBounded is transparent
# on the path every real call actually takes, not just the timeout path below.
# ---------------------------------------------------------------------------------------
Write-Case "Wait-ChildBounded control: an ordinary fast child is reported without tripping the timeout"

$fixture1 = New-BoundedWaitFixtureCommand 'exit 5'
$out1 = Get-OutPath "wait-bounded-normal"
try {
    $proc1 = Start-Child "& '$fixture1'" $out1
    $wait1 = Wait-ChildBounded -Proc $proc1 -TimeoutSeconds 30 -PollIntervalSeconds 1
    $proc1.Refresh()

    Test-Case "TimedOut is false" (-not $wait1.TimedOut) "n/a"
    Test-Case "the child's own exit code (5) is reported, not a sentinel" ($proc1.ExitCode -eq 5) "got $($proc1.ExitCode)"
    Test-Case "elapsed time is small, not the full 30s budget" ($wait1.ElapsedSeconds -lt 15) "took $($wait1.ElapsedSeconds)s"
}
finally {
    Remove-Item -LiteralPath $fixture1 -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $out1 -ErrorAction SilentlyContinue
}

# ---------------------------------------------------------------------------------------
# Case 2 (the actual bound): a genuinely hung child (sleeps far longer than the budget given
# here) - proves Wait-ChildBounded terminates it AT the budget, not after its real duration,
# marks it TimedOut, and leaves no live process behind.
# ---------------------------------------------------------------------------------------
Write-Case "Wait-ChildBounded: a hung child is force-terminated at the budget, not waited on forever"

$fixture2 = New-BoundedWaitFixtureCommand 'Start-Sleep -Seconds 300'
$out2 = Get-OutPath "wait-bounded-hang"
try {
    $proc2 = Start-Child "& '$fixture2'" $out2
    $childPid2 = $proc2.Id
    $sw2 = [System.Diagnostics.Stopwatch]::StartNew()
    $wait2 = Wait-ChildBounded -Proc $proc2 -TimeoutSeconds 3 -PollIntervalSeconds 1
    $sw2.Stop()

    Test-Case "TimedOut is true" ($wait2.TimedOut) "n/a"
    Test-Case "gave up close to its own 3s budget, not the fixture's own 300s sleep" ($sw2.Elapsed.TotalSeconds -lt 30) "took $($sw2.Elapsed.TotalSeconds)s"
    Test-Case "ElapsedSeconds it reports matches what was actually observed" ([math]::Abs($wait2.ElapsedSeconds - $sw2.Elapsed.TotalSeconds) -lt 5) "reported $($wait2.ElapsedSeconds)s, observed $($sw2.Elapsed.TotalSeconds)s"
    # Bounded retry, not a single check (third-round review finding, on the self-hosted
    # Linux runner): Wait-ChildBounded's own reap call already waits out the common case, but
    # a SIGKILLed process can still sit as a zombie a little longer under real CI load before
    # `Get-Process`/`ps` stops reporting it - this only tolerates that reap latency, it does
    # not tolerate the process actually staying alive (a real survivor still fails after the
    # deadline, same as before).
    $stillAliveDeadline = (Get-Date).AddSeconds(10)
    $stillAlive = $true
    while ((Get-Date) -lt $stillAliveDeadline) {
        if (-not (Get-Process -Id $childPid2 -ErrorAction SilentlyContinue)) { $stillAlive = $false; break }
        Start-Sleep -Milliseconds 200
    }
    Test-Case "the killed child no longer exists" (-not $stillAlive) "pid $childPid2 was still alive after Wait-ChildBounded gave up, even after a further 10s reap-tolerant retry"
}
finally {
    Remove-Item -LiteralPath $fixture2 -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $out2 -ErrorAction SilentlyContinue
}

Complete-Tests
