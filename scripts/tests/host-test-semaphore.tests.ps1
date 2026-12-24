# Regression for scripts/lib/host-test-semaphore.ps1.
#
# Proves, against local file-lock slots in a private temp $env:ANWISA_HOST_SLOT_DIR (never the
# machine-wide slot directory, so two copies of this file never share slots or race each
# other's assertions):
#
#   - exactly $SlotCount concurrent Enter-HostTestSemaphore calls succeed for one $Name; the
#     next one blocks until a slot frees, not indefinitely (bounded by -WaitTimeoutSeconds).
#   - Exit-HostTestSemaphore frees a slot for the next waiter.
#   - an unusable slot directory makes Enter-HostTestSemaphore throw, never run without a slot.
#   - Get-HostTestSemaphoreSlotCount honors $env:ANWISA_TEST_SEMAPHORE_SLOTS when it is a positive
#     integer, and falls back to the default (2) otherwise, always with a printed reason
#     (skill dev-process 1.4 - never silent).
#
# What this file does NOT prove: that a real scripts/verify.ps1 run actually avoids a host
# storm end to end - that would need spawning real run-tests.ps1 trees, which is exactly the
# expensive thing this throttle exists to bound, not something a regression file should do on
# every push. The wiring itself (scripts/verify.ps1's Enter-/Exit-HostTestSemaphore call sites
# around the "infra-tests (scripts/tests)" step) is reviewed by reading that diff, the same way
# scripts/lib/test-throttle.ps1's own live-peak numbers are recorded as a one-line manual
# recheck rather than a permanent automated case (see that file's own header).

. "$PSScriptRoot\_harness.ps1"
. (Join-Path $script:RepoRoot "scripts\lib\host-test-semaphore.ps1")

# ---------------------------------------------------------------------------------------
# Side finding: the renewal-window arithmetic behind
# scripts/verify.ps1's own OnPoll fencing decision lived inline in that file, so only a full
# end-to-end verify.ps1 run ever exercised it - not testable at its actual boundaries. It now
# lives as Test-HostTestSemaphoreShouldFence, right next to the lease functions whose shape
# (.TtlSeconds) it consumes. This is pure arithmetic.
# ---------------------------------------------------------------------------------------
Write-Case "Test-HostTestSemaphoreShouldFence boundary arithmetic"

$now = [DateTime]::UtcNow
Test-Case "plenty of confirmed TTL left -> does not fence" `
    (-not (Test-HostTestSemaphoreShouldFence -LastConfirmedUtc $now -LeaseTtlSeconds 60 -NowUtc $now -RenewTimeoutSeconds 15 -RenewSafetySeconds 5).ShouldFence) `
    "expected ShouldFence false with the full 60s TTL freshly confirmed"

# Exactly at the boundary (remaining == renewTimeout + safety) fences - the check is "<=", a
# window that closes WITH room to spare, never exactly at the wire.
$atBoundaryNow = $now.AddSeconds(40)
$atBoundaryResult = Test-HostTestSemaphoreShouldFence -LastConfirmedUtc $now -LeaseTtlSeconds 60 -NowUtc $atBoundaryNow -RenewTimeoutSeconds 15 -RenewSafetySeconds 5
Test-Case "exactly renewTimeout+safety seconds remaining -> fences" $atBoundaryResult.ShouldFence "expected ShouldFence true at exactly 20s remaining (15+5)"
Test-Case "RemainingLeaseSeconds reports the exact remaining window" ([math]::Round($atBoundaryResult.RemainingLeaseSeconds, 2) -eq 20) "got $($atBoundaryResult.RemainingLeaseSeconds)"

# One second inside the safe side of the boundary -> must not fence yet.
$justSafeNow = $now.AddSeconds(39)
Test-Case "one second more than renewTimeout+safety remaining -> does not fence" `
    (-not (Test-HostTestSemaphoreShouldFence -LastConfirmedUtc $now -LeaseTtlSeconds 60 -NowUtc $justSafeNow -RenewTimeoutSeconds 15 -RenewSafetySeconds 5).ShouldFence) `
    "expected ShouldFence false at 21s remaining"

# One second past the boundary -> fences.
$justPastNow = $now.AddSeconds(41)
Test-Case "one second less than renewTimeout+safety remaining -> fences" `
    (Test-HostTestSemaphoreShouldFence -LastConfirmedUtc $now -LeaseTtlSeconds 60 -NowUtc $justPastNow -RenewTimeoutSeconds 15 -RenewSafetySeconds 5).ShouldFence `
    "expected ShouldFence true at 19s remaining"

# The lease's own TTL already expired (no renewal confirmed in time at all) -> fences, negative
# remaining included, never a crash or a false "still safe".
$expiredNow = $now.AddSeconds(90)
$expiredResult = Test-HostTestSemaphoreShouldFence -LastConfirmedUtc $now -LeaseTtlSeconds 60 -NowUtc $expiredNow -RenewTimeoutSeconds 15 -RenewSafetySeconds 5
Test-Case "TTL already elapsed (negative remaining) -> fences" $expiredResult.ShouldFence "expected ShouldFence true once the confirmed TTL itself has elapsed"
Test-Case "RemainingLeaseSeconds can report negative, not clamped" ($expiredResult.RemainingLeaseSeconds -lt 0) "got $($expiredResult.RemainingLeaseSeconds)"

# Get-HostSlotPolicy (expedite lane skips the wait; CI wait cap fails visibly).
$prevLane = $env:ANWISA_HOST_SLOT_LANE
$prevWait = $env:ANWISA_HOST_SLOT_WAIT_SECONDS
try {
    $env:ANWISA_HOST_SLOT_LANE = $null
    $env:ANWISA_HOST_SLOT_WAIT_SECONDS = $null
    $policyLocal = Get-HostSlotPolicy
    Test-Case "no env -> ordinary lane waits 4h and may run on timeout (local default)" `
        ((-not $policyLocal.SkipWait) -and $policyLocal.WaitSeconds -eq 14400 -and -not $policyLocal.FailOnTimeout) "got $($policyLocal | ConvertTo-Json -Compress)"
    $env:ANWISA_HOST_SLOT_LANE = 'expedite'
    Test-Case "expedite lane skips the slot wait" ((Get-HostSlotPolicy).SkipWait) "expected SkipWait"
    $env:ANWISA_HOST_SLOT_LANE = $null
    $env:ANWISA_HOST_SLOT_WAIT_SECONDS = '2400'
    $policyCi = Get-HostSlotPolicy
    Test-Case "CI wait cap -> bounded wait that fails visibly on timeout" `
        ($policyCi.WaitSeconds -eq 2400 -and $policyCi.FailOnTimeout -and -not $policyCi.SkipWait) "got $($policyCi | ConvertTo-Json -Compress)"
    $env:ANWISA_HOST_SLOT_WAIT_SECONDS = 'abc'
    Test-Case "garbage wait cap is ignored" ((Get-HostSlotPolicy).WaitSeconds -eq 14400) "expected default"
}
finally {
    $env:ANWISA_HOST_SLOT_LANE = $prevLane
    $env:ANWISA_HOST_SLOT_WAIT_SECONDS = $prevWait
}

Write-Case "Get-HostTestSemaphoreSlotCount: env override and default"
$prevSlotsEnv = $env:ANWISA_TEST_SEMAPHORE_SLOTS
try {
    $env:ANWISA_TEST_SEMAPHORE_SLOTS = $null
    Test-Case "no env override -> default 2" ((Get-HostTestSemaphoreSlotCount) -eq 2) "got $(Get-HostTestSemaphoreSlotCount)"
    $env:ANWISA_TEST_SEMAPHORE_SLOTS = "5"
    Test-Case "positive integer override honored" ((Get-HostTestSemaphoreSlotCount) -eq 5) "got $(Get-HostTestSemaphoreSlotCount)"
    $env:ANWISA_TEST_SEMAPHORE_SLOTS = "not-a-number"
    Test-Case "non-numeric override falls back to the default, not a throw" ((Get-HostTestSemaphoreSlotCount) -eq 2) "got $(Get-HostTestSemaphoreSlotCount)"
    $env:ANWISA_TEST_SEMAPHORE_SLOTS = "0"
    Test-Case "non-positive override falls back to the default, not a throw" ((Get-HostTestSemaphoreSlotCount) -eq 2) "got $(Get-HostTestSemaphoreSlotCount)"
}
finally {
    $env:ANWISA_TEST_SEMAPHORE_SLOTS = $prevSlotsEnv
}

$semName = "test-semaphore-$script:RunId"
$prevSlotDir = $env:ANWISA_HOST_SLOT_DIR
$slotDir = Join-Path ([IO.Path]::GetTempPath()) ("host-slot-test-" + [guid]::NewGuid().ToString('N'))
$badDir = Join-Path ([IO.Path]::GetTempPath()) ("host-slot-bad-" + [guid]::NewGuid().ToString('N'))
$heldLeases = @()
try {
    $env:ANWISA_HOST_SLOT_DIR = $slotDir

    Write-Case "exactly SlotCount concurrent callers get a slot; the next one waits, then times out"
    $leaseA = Enter-HostTestSemaphore -Name $semName -SlotCount 2 -WaitTimeoutSeconds 5 -PollIntervalSeconds 1
    $leaseB = Enter-HostTestSemaphore -Name $semName -SlotCount 2 -WaitTimeoutSeconds 5 -PollIntervalSeconds 1
    $heldLeases = @($leaseA, $leaseB)
    Test-Case "first caller got a local slot" (($null -ne $leaseA) -and $leaseA.Kind -eq 'local') "Enter-HostTestSemaphore returned no local lease for the first (uncontested) caller"
    Test-Case "second caller got the other slot" (($null -ne $leaseB) -and $leaseB.Path -ne $leaseA.Path) "Enter-HostTestSemaphore returned no distinct lease for the second caller with a free slot still available"
    Test-Case "a returned slot exposes its renewal TTL to the watchdog caller" ($leaseA.TtlSeconds -eq 60) "expected default TTL 60, got $($leaseA.TtlSeconds)"
    $renewThrew = $false
    try { Update-HostTestSemaphore -Lease $leaseA } catch { $renewThrew = $true }
    Test-Case "Update-HostTestSemaphore on a held local slot is a no-op, not a throw" (-not $renewThrew) "Update-HostTestSemaphore threw"

    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $leaseC = Enter-HostTestSemaphore -Name $semName -SlotCount 2 -WaitTimeoutSeconds 5 -PollIntervalSeconds 1
    $sw.Stop()
    if ($leaseC) { $heldLeases += $leaseC }
    Test-Case "third caller (both slots busy) returns null instead of throwing or hanging" ($null -eq $leaseC) "expected null; got a lease instead - the cap did not hold"
    Test-Case "third caller actually waited close to its own timeout, not zero" ($sw.Elapsed.TotalSeconds -ge 4) "waited only $($sw.Elapsed.TotalSeconds)s before giving up, expected close to 5s"

    Write-Case "Exit-HostTestSemaphore frees a slot for the next waiter"
    Exit-HostTestSemaphore -Lease $leaseA
    $leaseD = Enter-HostTestSemaphore -Name $semName -SlotCount 2 -WaitTimeoutSeconds 5 -PollIntervalSeconds 1
    if ($leaseD) { $heldLeases += $leaseD }
    Test-Case "a slot freed by Exit-HostTestSemaphore is acquirable again" ($null -ne $leaseD) "Enter-HostTestSemaphore returned null even though A's slot was just released"

    try {
        Exit-HostTestSemaphore -Lease $null
        $noopThrew = $false
    }
    catch {
        $noopThrew = $true
    }
    Test-Case "Exit-HostTestSemaphore -Lease `$null does not throw" (-not $noopThrew) "it threw: expected a silent no-op"

    Write-Case "an unusable slot directory throws, never a silent pass"
    # A file where the directory should be.
    Set-Content -LiteralPath $badDir -Value 'x'
    $env:ANWISA_HOST_SLOT_DIR = $badDir
    $threw = $false
    try { Enter-HostTestSemaphore -Name $semName -SlotCount 1 -WaitTimeoutSeconds 1 -PollIntervalSeconds 1 | Out-Null } catch { $threw = $true }
    Test-Case "an unusable local slot dir throws instead of running without a slot" $threw "expected a throw"
}
finally {
    foreach ($l in $heldLeases) { Exit-HostTestSemaphore -Lease $l }
    $env:ANWISA_HOST_SLOT_DIR = $prevSlotDir
    Remove-Item -LiteralPath $slotDir -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $badDir -Force -ErrorAction SilentlyContinue
}

Complete-Tests
