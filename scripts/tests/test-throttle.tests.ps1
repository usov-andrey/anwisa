# Regression for scripts/lib/test-throttle.ps1's Get-TestThrottleDefault:
# run-tests.ps1's own -MaxParallel default used to hand out one slot per logical core (capped
# at 8) without knowing that a *.tests.ps1 file can drive the script it tests through a SECOND,
# nested child process of its own and block on it - see that lib file's own header for the full
# measurement and reasoning (40 of 81 files do this, live-measured).
#
# This file proves the FORMULA's arithmetic only: a
# pure-function table of processor counts, no process spawning. It proves NOTHING about what
# the real OS does when run-tests.ps1 actually runs files - only that Get-TestThrottleDefault
# returns what its own design says it should.
#
# The live invariant - does a real run-tests.ps1 pass actually stay near this bound on the real
# OS process tree - is NOT an automated case in this file. Its history, corrected here after an
# earlier version of this comment recorded a false negative as settled fact ("three different
# mechanisms, never once in isolation" - both halves wrong, per review):
#
# Three attempts at wiring a live measurement into this file all shared ONE defect, not three
# different mechanisms: treating "the sampled descendant-process count stopped changing" as
# "the process tree is fully built". In fact the outer fixture processes appear almost
# immediately, while their nested children take 2.0-6.4s longer to show up (each dot-sources
# _harness.ps1, then reaches Start-Child) - so a plateau-detection loop watching for 3 equal
# 150ms samples reliably declares victory at exactly the throttle's own slot count, before a
# single nested child exists. That misread as "peak 0" under a real ~20-file batch (round 3's
# report) and, once checked directly rather than assumed batch-specific, as "peak 4" in 2 of 4
# standalone solo runs of the identical design - it was never contention-specific, just
# intermittent. The GoFlag synchronization already used here fixed the TEARDOWN race (nothing
# exits until released) and left this STARTUP race untouched.
#
# A fourth attempt replaced the heuristic with a BARRIER (each nested child touches its own
# marker file the instant it starts, so the test knows the tree is complete once N markers
# exist - a fact, not an inference from an unchanging sample) and a threshold anchored to
# [Math]::Min(8, [Environment]::ProcessorCount) rather than to the formula's own output. This
# worked cleanly every time it was checked without real machine-wide contention: 4 of 4
# standalone runs (peak 8, threshold 10, matching the formula's prediction exactly) and clean
# inside verify-incremental.ps1's own narrowed batch (18.05s). It failed twice in a row going
# through this repo's own mandatory local pre-push gate on this development machine, at a
# moment of genuine, measured contention from OTHER concurrent agent sessions sharing the same
# box (34, then 58, live pwsh/powershell processes; 76%, then 96%, total CPU already in use
# before this test's own fixtures even started) - only 1 of 4 expected markers ever appeared,
# even after widening the barrier's own deadline from 30s to 120s. A barrier only trades wait
# time for reliability, never accuracy, so this is not a second instance of the same defect;
# it is a real, current data point that this specific mandatory gate, on this specific shared
# machine, can be starved by unrelated sibling sessions badly enough that no deadline short
# enough to keep the gate useful is also long enough to be safe. A flaky gate that blocks
# unrelated pushes for reasons unrelated to an actual regression is its own defect (a defect
# class already named elsewhere in this codebase) - worse than not having an automated
# live gate at all, and this repo's own multi-agent-session model (docs/roles/worker.md,
# docs/roles/dispatcher.md) makes that contention the ordinary case, not an edge case to design
# past.
#
# What replaces it: the live invariant IS verified, with concrete numbers, recorded here rather
# than re-proven on every push. Live-measured evidence for the ORDINARY
# case (this fix's formula), barrier design, no contention: peak landed at exactly 8 against a
# throttle of 4 (2x, precisely the formula's own prediction), reproduced 4 times in isolation
# plus once more inside a real ~20-file batch (the review's own reproduction: 3 for 3, same
# batch shape, same peak). Live-measured evidence for what this
# formula does NOT cover (the two wide files, outside this formula's scope): 29 and 21
# respectively (this PR's own reproduction; reviewer's independent numbers were 30 and 20) -
# both recorded in scripts/lib/test-throttle.ps1's own header. Re-running any
# of these numbers is a one-line manual recheck (run-tests.ps1 -OnlyFiles <name>, or the same
# fixture-plus-barrier technique against a curated ordinary-file set), not a research project -
# the exact commands and fixture shape are described above and in this PR's own body and
# commit history (the barrier's own implementation is preserved there for a future attempt
# to reuse, on a machine or CI runner not sharing this box's contention), not left as
# tribal knowledge.

. "$PSScriptRoot\_harness.ps1"

. (Join-Path $script:RepoRoot "scripts\lib\test-throttle.ps1")

Initialize-TestLockRoot

Write-Case "formula regression: Get-TestThrottleDefault's own arithmetic for a table of processor counts (does NOT prove the live peak - see this file's own header for why that is verified separately, not as an automated case here)"
foreach ($cores in 1, 2, 3, 4, 5, 6, 7, 8, 9, 12, 16, 32, 64) {
    $oldDefault = [Math]::Min(8, $cores)
    $new = Get-TestThrottleDefault -LogicalProcessors $cores
    $formulaPeak = $new * 2
    # Floor-division reserve means an ODD old default cannot be split exactly in half - the
    # formula's own worst-case output can land one process above the old default for those
    # inputs (e.g. cores=3: reserved=1, new=2, worst case=4). This block checks that the
    # FORMULA's output stays inside that margin of ITSELF - not that a real run does (see the
    # file header for the live evidence, recorded separately rather than re-proven here).
    Test-Case "cores=$cores : new default $new is at least 1" ($new -ge 1) "got $new"
    Test-Case "cores=$cores : formula's own worst-case output ($formulaPeak) does not exceed the old default ($oldDefault) by more than 1" ($formulaPeak -le ($oldDefault + 1)) "new=$new formulaPeak=$formulaPeak oldDefault=$oldDefault"
    Test-Case "cores=$cores : never exceeds the old default itself" ($new -le $oldDefault) "new=$new oldDefault=$oldDefault"
}

Write-Case "formula regression: known fixed points"
Test-Case "1 core -> 1 (nothing to reserve without going to zero)" ((Get-TestThrottleDefault -LogicalProcessors 1) -eq 1) "got $(Get-TestThrottleDefault -LogicalProcessors 1)"
Test-Case "4 cores -> 2 (the anwisa CI host's own vCPU count; old default was 4)" ((Get-TestThrottleDefault -LogicalProcessors 4) -eq 2) "got $(Get-TestThrottleDefault -LogicalProcessors 4)"
Test-Case "8 cores -> 4 (old default was already capped at 8)" ((Get-TestThrottleDefault -LogicalProcessors 8) -eq 4) "got $(Get-TestThrottleDefault -LogicalProcessors 8)"
Test-Case "16 cores -> 4 (old default caps at 8 regardless of core count, so does this one)" ((Get-TestThrottleDefault -LogicalProcessors 16) -eq 4) "got $(Get-TestThrottleDefault -LogicalProcessors 16)"

Write-Case "a non-positive processor count is refused loudly, not silently defaulted (skill dev-process 1.4)"
$threw = $false
try { Get-TestThrottleDefault -LogicalProcessors 0 | Out-Null } catch { $threw = $true }
Test-Case "0 cores throws" $threw "expected an exception for LogicalProcessors=0"
$threwNeg = $false
try { Get-TestThrottleDefault -LogicalProcessors -1 | Out-Null } catch { $threwNeg = $true }
Test-Case "-1 cores throws" $threwNeg "expected an exception for LogicalProcessors=-1"

Complete-Tests
