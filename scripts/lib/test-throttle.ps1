# Shared by scripts/tests/run-tests.ps1 and its own regression
# (scripts/tests/test-throttle.tests.ps1), so the default-throttle formula is exercised
# directly as a pure function - no process spawning needed to test it.
#
# The defect this fixes: run-tests.ps1's own -MaxParallel throttles how many *.tests.ps1
# FILES run at once (ForEach-Object -Parallel -ThrottleLimit). It has never bounded the real
# OS process count peak - a *.tests.ps1 file commonly drives the script it tests through its
# OWN further child process, for isolation (Start-Child in _harness.ps1, or an inline
# "& $psExe -File ..."). Measured LIVE (each candidate file run alone via -OnlyFiles, its own
# descendant processes counted directly - not grepped for the construct's presence in source
# text): 40 of the 81 files under scripts/tests/*.tests.ps1 do this (corrected from an earlier
# 36/80 grep-based count that both undercounted the numerator, by missing files, and used a
# stale denominator; the raw pattern search finds ~50 files but 10+ of those matches sit
# dead inside a `PSVersionTable.PSVersion.Major -lt 7` self-relaunch guard, never reached
# under pwsh 7).
# Every one of the 40 blocks synchronously on its own nested child, so at any instant a file
# that has reached that call holds TWO live OS processes, not one, and the throttle above
# never counted the second. A live snapshot of a real run-tests.ps1 pass on the anwisa CI host
# (4 vCPU) caught 3 of the 4 concurrently-running *.tests.ps1 files inside that nested call at
# once - 7 pwsh.exe processes contending for 4 cores, `uptime` load average 12.70.
#
# Deliberately NOT fixed by making every nested spawn wait on one shared cross-process
# semaphore instead: a handful of *.tests.ps1 files spawn MORE THAN ONE child ON PURPOSE, to
# exercise real concurrent behavior of the script under test -
# run-tests-crash-cleanup-sweep-isolation.tests.ps1, verify-staged-batch-coverage-isolation.tests.ps1
# and proc-cleanup.tests.ps1. A shared lock around every Start-Child call would serialize exactly the
# concurrent execution those files exist to prove, trading this load-average defect for a
# correctness regression in several other files - worse than the problem it would fix.
# Reserving headroom in the TOP-LEVEL throttle instead needs no change to any *.tests.ps1
# file's own logic and cannot regress a single one of them.
#
# The formula below reserves HALF of the old default for nested children. What it
# DOES bound, live-measured: for the ORDINARY case - a file with at
# most one live nested child, which covers the great majority of the 40 above - peak OS
# concurrency stays at, or (for an odd old default, whose reserve cannot split exactly evenly)
# one process above, the OLD default itself. Verified against the real process tree - a
# synthetic batch of fixtures, each with one live nested child held open on a synchronization
# flag, counted via Get-DescendantProcessIds filtered to pwsh-named processes, sampled once a
# BARRIER confirms every nested child has actually started (not once a sampled count merely
# stops changing - see scripts/tests/test-throttle.tests.ps1's own header for what that
# plateau-detection heuristic got wrong and why the barrier replaces it) - peak landed at
# exactly 8 against a throttle of 4 (2x, the formula's own prediction precisely), reproduced 4
# times in isolation plus once more inside a real ~20-file batch. NOT kept as a permanent
# automated case in that file: the same barrier design, on this repo's own shared development
# machine, failed twice through the mandatory local pre-push gate under genuine contention from
# other concurrent agent sessions (34-58 live pwsh/powershell processes, 76-96% CPU already in
# use) even at a widened 120s deadline - a live measurement is reliable once its barrier is
# reached, but nothing bounds how long reaching it can take when unrelated sessions are also
# saturating the same box, and this repo's own multi-agent-session model makes that the
# ordinary case here, not an edge case. The live number is a one-line manual recheck instead
# (that file's header names the exact technique and preserves the barrier implementation in
# its own commit history), not a permanent per-push cost paid for a gate that can be starved by
# work this diff does not control.
#
# What it does NOT bound, and cannot: at least two files spawn far more than one concurrent
# child on their own account, entirely independent of this (or any) top-level throttle value -
# run-tests-crash-cleanup-sweep-isolation.tests.ps1 (6 concurrent nested run-tests.ps1 copies
# per round, each itself nesting further - live-measured peak 29-30 descendant processes from
# a SINGLE throttle slot) and verify-staged-batch-coverage-isolation.tests.ps1 (4 concurrent
# churner copies the same way - live-measured peak 20-21). Halving, or any other rescaling of
# the top-level slot count, cannot touch this: one throttle slot already unfolds into ~20-30 OS
# processes by itself, even at -MaxParallel 1, because the fan-out lives INSIDE that one file,
# not in how many sibling files run alongside it. Bounding these two requires knowing the
# WIDTH of the specific file about to run, not a single number applied to every file alike -
# deliberately left out of this fix rather than folded in unreviewed (a PR does not grow
# its own scope without coordination). Everything here narrows the
# ordinary case only; it does not claim, and must not be read as claiming, a bound on the two
# wide files above. **Fixed separately, not here**: scripts/tests/run-tests.ps1 itself now
# pulls those exact two files out of the throttled batch this formula sizes, and runs them in
# their own sequential pre-pass before the ordinary batch starts - see that script's own
# $script:WideFileNames comments. This formula's own scope is unchanged by that fix: it still only ever
# has to reserve headroom for the ordinary one-nested-child case, because the two wide files
# never reach `Get-TestThrottleDefault`'s batch at all any more.
function Get-TestThrottleDefault {
    param(
        [Parameter(Mandatory)][int]$LogicalProcessors
    )
    if ($LogicalProcessors -le 0) {
        throw "Get-TestThrottleDefault: LogicalProcessors must be positive, got $LogicalProcessors"
    }
    $oldDefault = [Math]::Min(8, $LogicalProcessors)
    $reserved = [Math]::Floor($oldDefault / 2)
    return [Math]::Max(1, $oldDefault - $reserved)
}
