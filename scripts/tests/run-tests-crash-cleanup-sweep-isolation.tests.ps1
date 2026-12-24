# Regression for a race between concurrent test runs sharing one working directory.
#
# run-tests-crash-cleanup.tests.ps1's own top-of-file leftover sweep
# (`Get-ChildItem -Filter "$script:TransientFixturePrefix*.tests.ps1" | Remove-Item`, added for
# the crash-orphan cleanup problem) used to run unconditionally. Two `verify.ps1`/`run-tests.ps1`
# processes sharing this working directory both execute run-tests-crash-cleanup.tests.ps1 as
# one of ~60 parallel siblings; process B's sweep can delete process A's just-created,
# still-live crash fixture before A's own spawned child gets to run it - A then reports a
# false "canary file exists but is empty", not the crash it set out to test.
#
# Concurrent copies of `run-tests.ps1 -OnlyFiles run-tests-crash-cleanup.tests.ps1` against one
# repo reproduce it: with the sweep unconditional, most copies in a round fail with the
# "canary file ... exists but is empty" message from Read-CanaryLockRoot's own guard.
#
# The fix (this file's own sibling, run-tests-crash-cleanup.tests.ps1's leftover sweep):
# age-gate the sweep to LastWriteTimeUtc older than 5 minutes, instead of removing every
# match unconditionally - a genuine orphan from a killed run is always older than that; a
# live sibling's fixture never is. This file proves the fix holds under the same
# concurrency that reproduced the bug: N concurrent copies of the target test file itself,
# every one required to come back green.

. "$PSScriptRoot\_harness.ps1"

$script:CrashCleanupTestsFile = Join-Path $PSScriptRoot "run-tests-crash-cleanup.tests.ps1"
$script:RunTestsScriptForSweep = Join-Path $PSScriptRoot "run-tests.ps1"

# Rounds and concurrency. This file runs sequentially, alone, in run-tests.ps1's wide pre-pass,
# so every round is wall time nothing else overlaps. A genuine regression of the age gate fails
# most copies in a round, so 2 rounds give two independent chances for it to show. Concurrency 4
# keeps several genuinely concurrent siblings sharing the directory, the condition the race
# needs; a solitary copy (concurrency 1) cannot hit the race and would prove nothing.
$script:SweepIsolationIterations = 2
$script:SweepIsolationConcurrency = 4

# A retry must reproduce the same condition as the first attempt. Re-launching ONE copy alone,
# after `foreach ($p in $procs) { $p.WaitForExit() }` has collapsed the round to zero concurrent
# siblings, is a strictly easier experiment: the race (a sibling's unconditional sweep deleting a
# live fixture) cannot occur without a concurrent sibling, so a solitary retry would mask a real
# regression. `Invoke-SweepIsolationRound` below launches the WHOLE round of
# $script:SweepIsolationConcurrency copies together, both on the first attempt and, if any
# copy in that attempt came back non-zero, on the retry. Every retry is also recorded on the
# green path (`retried whole round` in each surviving Test-Case's detail, plus a Write-Host
# marker below), so a reader of the log can tell "clean green" from "green only after the whole
# round was retried".
function Invoke-SweepIsolationRound([int]$round, [int]$attempt) {
    $procs = @()
    $outs = @()
    $owners = @()
    for ($n = 1; $n -le $script:SweepIsolationConcurrency; $n++) {
        $out = Get-OutPath "sweep-isolation-$round-$n-attempt$attempt"
        $outs += $out
        $owner = [guid]::NewGuid().ToString('N')
        $owners += $owner
        $cmd = "`$env:ANWISA_TEST_SWEEP_COPY = '$owner'; & '$script:RunTestsScriptForSweep' -OnlyFiles 'run-tests-crash-cleanup.tests.ps1'"
        $procs += Start-Child $cmd $out
    }
    # Bounded, not a bare `.WaitForExit()` - the identical unbounded "spawn +
    # blocking wait" shape already fixed at every other Start-Child call
    # site in this suite. A hung run-tests.ps1 under test here would otherwise block this file
    # (and the whole scripts/tests tier) forever instead of failing this one round's Test-Case
    # below. 300s matches run-tests-crash-cleanup.tests.ps1's own Invoke-RunTestsChild budget
    # for the identical call shape (that file's own child IS this fixture's own
    # run-tests-crash-cleanup.tests.ps1, run $script:SweepIsolationConcurrency-way concurrently
    # here).
    for ($i = 0; $i -lt $procs.Count; $i++) {
        $p = $procs[$i]
        $wait = Wait-ChildBounded -Proc $p -TimeoutSeconds 300
        if ($wait.TimedOut) {
            Write-Host ("[timeout] $script:RunTestsScriptForSweep under test (sweep isolation round $round, attempt $attempt) did not finish within {0}s - force-stopped" -f $wait.ElapsedSeconds) -ForegroundColor Red
            # Only the stopped copy missed cleanup because of our kill. Remove its tagged
            # files; any leak from an earlier attempt or a sibling still belongs to the check.
            $ownedFilter = New-TransientFixtureName "$($owners[$i])-*.tests.ps1"
            foreach ($left in @(Get-ChildItem -LiteralPath $PSScriptRoot -Filter $ownedFilter -File)) {
                Write-Host "  [force-stopped leftover] round $round, attempt ${attempt}: $($left.Name)" -ForegroundColor Yellow
                Remove-Item -LiteralPath $left.FullName
            }
        }
        $p.Refresh()
    }

    $results = @()
    for ($n = 0; $n -lt $procs.Count; $n++) {
        $out = $outs[$n]
        $text = if (Test-Path $out) { Get-Content -LiteralPath $out -Raw -Encoding UTF8 } else { "" }
        $results += [pscustomobject]@{
            ExitCode = $procs[$n].ExitCode
            Text     = $text
        }
        Remove-Item -LiteralPath $out -ErrorAction SilentlyContinue
    }
    return $results
}

for ($round = 1; $round -le $script:SweepIsolationIterations; $round++) {
    Write-Case "$script:SweepIsolationConcurrency concurrent copies of run-tests-crash-cleanup.tests.ps1's own -OnlyFiles run, same directory, round $round of $script:SweepIsolationIterations"

    # A genuine regression (the sweep's age gate removed or broken) fails most copies in a round,
    # so retrying the whole round under the same concurrency draws from the same distribution as
    # the first attempt, not from the near-certain-green solitary case. A round that fails both
    # attempts still fails every copy's Test-Case below.
    $firstAttempt = Invoke-SweepIsolationRound $round 1
    $failedFirst = @($firstAttempt | Where-Object { $_.ExitCode -ne 0 })
    $retried = $failedFirst.Count -gt 0
    $final = $firstAttempt
    if ($retried) {
        Write-Host "  [retry] round ${round}: $($failedFirst.Count)/$($script:SweepIsolationConcurrency) copies failed the first attempt; retrying the whole round under the same $($script:SweepIsolationConcurrency)-way concurrency" -ForegroundColor Yellow
        $final = Invoke-SweepIsolationRound $round 2
    }

    for ($n = 0; $n -lt $final.Count; $n++) {
        $exitCode = $final[$n].ExitCode
        $text = $final[$n].Text

        # The failure output must preserve the child's diagnostic: a short tail can carry only
        # "exit code: 1" and drop the nested FAIL line. 4000 chars leaves headroom for a long
        # nested transcript.
        $tailChars = 4000
        $tail = $text.Substring([Math]::Max(0, $text.Length - $tailChars))
        $detail = "exit code: $exitCode, tail: $tail"
        if ($retried) {
            $firstExitCode = $firstAttempt[$n].ExitCode
            $detail += " | retried whole round (attempt 2 of 2); this copy's first-attempt exit code: $firstExitCode"
        }
        Test-Case "round $round, copy $($n + 1): run-tests.ps1 -OnlyFiles run-tests-crash-cleanup.tests.ps1 exits 0, first attempt or whole-round retry, while $($script:SweepIsolationConcurrency - 1) siblings run the same file concurrently in the same directory" (
            $exitCode -eq 0
        ) $detail
    }
}

# STALE leftover fixture files should not survive a clean set of rounds above - every fixture
# created by THIS test's own child processes was created and consumed within seconds, so none
# of those should still be on disk. A FRESH transient fixture file is deliberately NOT
# flagged: a real two-full-verify.ps1 AC-4 run shares this directory with a totally separate
# process's own unrelated run-tests-crash-cleanup.tests.ps1, which can legitimately have a
# live fixture in flight at the exact instant this check runs - flagging that would be
# exactly the "shared directory read as a private one" mistake this file's own sibling
# already warns against. 60s sits comfortably above this test's own per-round
# runtime (single-digit seconds per fixture) and comfortably below the production sweep's
# 5-minute age gate, so it only catches something that actually leaked from a round above.
$script:StaleLeftoverCutoffUtc = [DateTime]::UtcNow.AddSeconds(-60)
$leftover = @(Get-ChildItem -LiteralPath $PSScriptRoot -Filter (Get-TransientFixtureFilter) -File -ErrorAction SilentlyContinue |
    Where-Object { $_.LastWriteTimeUtc -lt $script:StaleLeftoverCutoffUtc })
Test-Case "no STALE (60s+) transient fixture files remain in scripts/tests after $script:SweepIsolationIterations concurrent rounds" (
    $leftover.Count -eq 0
) "leftover: $($leftover.Name -join ', ')"

Complete-Tests
