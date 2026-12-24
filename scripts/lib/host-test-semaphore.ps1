# Machine-wide slot semaphore for the heavy scripts/tests tier.
#
# The defect this fixes: multiple worker/reviewer sessions on the SAME machine each run
# scripts/verify.ps1 (or scripts/verify-incremental.ps1, which calls it) independently, and
# every one of them spawns scripts/tests/run-tests.ps1 as its own child process, which in turn
# fans out into scripts/lib/test-throttle.ps1's own -ThrottleLimit worth of PARALLEL pwsh
# children. scripts/lib/test-throttle.ps1 already bounds the process count WITHIN one
# run-tests.ps1 call; it has no way to see, and cannot bound, how many OTHER run-tests.ps1
# trees are doing the exact same thing at the exact same time from sibling sessions - that is
# a cross-process fact, invisible to a single PowerShell process's own -ThrottleLimit. Three
# saturations recorded in one calendar day on this host: 18-20,
# then 36, then 51 live pwsh processes at 97-100% CPU, each time traced to two or three
# concurrent worker verify/Pester runs, not to any single run-tests.ps1 call exceeding its own
# throttle.
#
# The fix: a small fixed number of numbered machine-wide slots, each an OS exclusive file lock
# (see Enter-LocalHostSlot below). A caller that cannot get any of the $SlotCount slots within
# $WaitTimeoutSeconds is NOT blocked forever: it gets $null and prints why (skill dev-process
# 1.4: a skip is always a printed line, never bare silence); scripts/verify.ps1 decides whether
# that is a failure (Get-HostSlotPolicy). Earlier the slots were Consul leases with this
# local lock as the fallback; Sortie runs one process per repository, so Consul is gone (the
# old code is at the tag anwisa-2.x-final).
#
# Deliberately NOT a fix for the two wide-fanout *.tests.ps1 files scripts/lib/test-throttle.ps1
# already documents as out of its own scope (run-tests-crash-cleanup-sweep-isolation.tests.ps1,
# verify-staged-batch-coverage-isolation.tests.ps1 - tracked separately): those
# spawn ~20-30 descendant processes from inside ONE throttle slot, on ONE machine, regardless of
# how many sibling verify.ps1 runs exist. A machine-wide semaphore over verify.ps1 CALLS cannot
# see inside a single call's own process tree any more than test-throttle.ps1's own
# -ThrottleLimit can - narrowing that requires knowing the width of the specific file about to
# run, which is separate work, not this one.
#
# Dot-sourced: . "$PSScriptRoot/host-test-semaphore.ps1" (or the equivalent Join-Path form).

# Default slot count, overridable via $env:ANWISA_TEST_SEMAPHORE_SLOTS (an env var, not a
# parameter default alone, so a dispatcher/CI job can retune it for one run without editing
# any caller - same convention ANWISA_AGENT/ANWISA_LOCK_ROOT already use in this repo). 2, not
# [Environment]::ProcessorCount or anything CPU-derived: the observed host storms
# were caused by 2-3 CONCURRENT SESSIONS, each already internally throttled by
# scripts/lib/test-throttle.ps1's own per-core formula - the number that needs bounding here
# is "how many sessions may run their own already-throttled batch at once", not "how many
# cores exist". A conservative fixed default is deliberately simple to reason about; a caller
# that knows its host is bigger or smaller can override it.
# Both variables below are also read under their pre-3.1 names, which a runner or a
# game repository sharing these slots may still set (scripts/lib/legacy-env.ps1).
. (Join-Path $PSScriptRoot 'legacy-env.ps1')

function Get-HostTestSemaphoreSlotCount {
    param()
    $slotsEnv = Get-AnwisaEnv -Name 'ANWISA_TEST_SEMAPHORE_SLOTS'
    if ($slotsEnv) {
        $parsed = 0
        if ([int]::TryParse($slotsEnv, [ref]$parsed) -and $parsed -ge 1) {
            return $parsed
        }
        Write-Host "host-test-semaphore: ANWISA_TEST_SEMAPHORE_SLOTS='$slotsEnv' is not a positive integer - ignoring it, using the default (2)." -ForegroundColor Yellow
    }
    return 2
}

# A machine-wide slot made of OS exclusive file locks in one fixed directory: no
# TTL (the OS frees a lock when its process dies), and any repo that uses the same directory and name shares
# the same slots, so both repos on one server are counted together. Override the directory with
# $env:ANWISA_HOST_SLOT_DIR (tests do; production uses the default so repos agree).
function Get-LocalHostSlotDir {
    param()
    $slotDirEnv = Get-AnwisaEnv -Name 'ANWISA_HOST_SLOT_DIR'
    if ($slotDirEnv) { return $slotDirEnv }
    $base = if ($env:ProgramData) { $env:ProgramData } else { '/tmp' }
    return (Join-Path $base 'anwisa-host-heavy-slots')
}

# Returns a lease (Kind='local') or $null after the wait budget; THROWS when the slot directory
# cannot be used at all - an unusable limiter is a failure, never a silent pass.
function Enter-LocalHostSlot {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][int]$SlotCount,
        [int]$WaitTimeoutSeconds = 900,
        [int]$PollIntervalSeconds = 5
    )
    $dir = Get-LocalHostSlotDir
    try {
        New-Item -ItemType Directory -Force -Path $dir -ErrorAction Stop | Out-Null
        if (-not (Test-Path -LiteralPath $dir -PathType Container)) { throw "not a directory" }
    }
    catch {
        throw "host-test-semaphore: the local slot directory '$dir' is not usable ($($_.Exception.Message)) - refusing to run heavy checks with no limiter. Fix the directory permissions or set `$env:ANWISA_HOST_SLOT_DIR."
    }
    $deadline = [DateTime]::UtcNow.AddSeconds($WaitTimeoutSeconds)
    $waited = 0
    while ($true) {
        for ($i = 1; $i -le $SlotCount; $i++) {
            $path = Join-Path $dir ("{0}-slot-{1}.lock" -f $Name, $i)
            try {
                $stream = [System.IO.FileStream]::new($path, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
            }
            catch [System.IO.IOException] {
                continue
            }
            catch {
                throw "host-test-semaphore: cannot open local slot file '$path' ($($_.Exception.Message)) - refusing to run heavy checks with no limiter."
            }
            Write-Host ("host-test-semaphore: got local slot {0}/{1} after waiting ~{2}s ({3})" -f $i, $SlotCount, $waited, $path) -ForegroundColor DarkCyan
            return [pscustomobject]@{ Kind = 'local'; Stream = $stream; Path = $path; TtlSeconds = 60 }
        }
        if ([DateTime]::UtcNow -ge $deadline) {
            Write-Host ("host-test-semaphore: all {0} local slot(s) stayed busy for {1}s - proceeding WITHOUT a slot (bounded wait; this line is the finding)." -f $SlotCount, $WaitTimeoutSeconds) -ForegroundColor Yellow
            return $null
        }
        Start-Sleep -Seconds $PollIntervalSeconds
        $waited += $PollIntervalSeconds
    }
}

# What verify.ps1 does about the slot on this run. The expedite lane
# ($env:ANWISA_HOST_SLOT_LANE='expedite', set by verify.yml on the reserved runner) never waits behind
# ordinary verify runs (a printed skip, not silence). $env:ANWISA_HOST_SLOT_WAIT_SECONDS (CI sets it
# well under the job's timeout-minutes) bounds the wait, and running out of it is a failure
# (FailOnTimeout), never an unthrottled run or a runner-side `cancelled`.
function Get-HostSlotPolicy {
    param()
    $wait = 14400
    $capped = $false
    $parsed = 0
    if ($env:ANWISA_HOST_SLOT_WAIT_SECONDS -and [int]::TryParse($env:ANWISA_HOST_SLOT_WAIT_SECONDS, [ref]$parsed) -and $parsed -ge 1) {
        $wait = $parsed
        $capped = $true
    }
    [pscustomobject]@{
        SkipWait      = ($env:ANWISA_HOST_SLOT_LANE -eq 'expedite')
        WaitSeconds   = $wait
        FailOnTimeout = $capped
    }
}

# A local lock needs no renewal: the OS holds it until the stream is disposed or the process
# dies. Kept so scripts/verify.ps1's watchdog renewal loop stays one call.
function Update-HostTestSemaphore {
    param([Parameter(Mandatory = $true)]$Lease, [int]$TimeoutSec = 15)
}

# Blocks (politely, with a bounded wait) until one of $SlotCount numbered local slots is free,
# or gives up and returns $null - never throws for the ordinary "everything is busy" case, only
# ever printing why (skill dev-process 1.4). Pass the returned lease straight to
# Exit-HostTestSemaphore when the heavy stage finishes, success or failure alike.
function Enter-HostTestSemaphore {
    param(
        # Distinguishes this semaphore's slot files from any other set in the same directory.
        [string]$Name = "verify-infra-tests",
        [int]$SlotCount = (Get-HostTestSemaphoreSlotCount),
        [int]$WaitTimeoutSeconds = 900,
        [int]$PollIntervalSeconds = 5
    )
    if ($SlotCount -lt 1) {
        throw "Enter-HostTestSemaphore: SlotCount must be positive, got $SlotCount"
    }
    return Enter-LocalHostSlot -Name $Name -SlotCount $SlotCount -WaitTimeoutSeconds $WaitTimeoutSeconds -PollIntervalSeconds $PollIntervalSeconds
}

# Boundary arithmetic behind the OnPoll fencing decision scripts/verify.ps1's own "infra-tests"
# step makes on every watchdog poll tick (side finding from review):
# whether too little of the lease's LAST CONFIRMED TTL remains to safely risk one more bounded
# renewal request before fencing the protected process tree. This is exactly the arithmetic that
# separates "survive a transient renewal timeout" (a regression found in review: fencing
# on the very first hiccup instead of retrying) from "red on a genuinely dead lease" and from
# "release the slot before the protected tree is actually killed" - previously inline inside
# verify.ps1's own -OnPoll scriptblock (scripts/verify.ps1:777-801 at the time), where only a
# full end-to-end verify.ps1 run ever exercised it. Extracted here, next to Enter-/Exit-
# HostTestSemaphore whose lease shape it consumes, so scripts/tests/host-test-semaphore.tests.ps1
# can exercise the window's boundaries directly instead of only through the much heavier watchdog
# integration test.
function Test-HostTestSemaphoreShouldFence {
    param(
        # The last time this caller confirmed (successfully renewed, or first acquired) the lease
        # - not "now minus TTL": a caller that is still retrying a slow-but-eventually-successful
        # renewal has NOT confirmed anything new since its last success, so the window has to be
        # measured from that last confirmation, never reset just because a retry was attempted.
        [Parameter(Mandatory = $true)][DateTime]$LastConfirmedUtc,
        # The lease's own TTL in seconds (Enter-HostTestSemaphore's returned lease exposes this as
        # .TtlSeconds) - how long the LAST confirmed renewal is good for before the slot could be
        # reassigned to someone else.
        [Parameter(Mandatory = $true)][double]$LeaseTtlSeconds,
        [DateTime]$NowUtc = [DateTime]::UtcNow,
        # How long one more renewal attempt is allowed to take before it, itself, would blow past
        # the deadline - the same bound the caller passes to its own renewal call (verify.ps1's
        # $renewTimeoutSeconds).
        [double]$RenewTimeoutSeconds = 15,
        # Extra margin so fencing happens with room to spare, not exactly at the wire.
        [double]$RenewSafetySeconds = 5
    )
    $elapsedSinceConfirmed = ($NowUtc - $LastConfirmedUtc).TotalSeconds
    $remainingLeaseSeconds = $LeaseTtlSeconds - $elapsedSinceConfirmed
    [pscustomobject]@{
        ShouldFence           = ($remainingLeaseSeconds -le ($RenewTimeoutSeconds + $RenewSafetySeconds))
        RemainingLeaseSeconds = $remainingLeaseSeconds
    }
}

# Releases a lease Enter-HostTestSemaphore returned. A $null lease (fail-open case, or a
# caller that never tried) is a no-op, not an error - every call site is expected to call this
# unconditionally in a `finally`, whether or not a slot was actually held.
function Exit-HostTestSemaphore {
    param($Lease)
    if (-not $Lease) { return }
    try { $Lease.Stream.Dispose() } catch { }
}
