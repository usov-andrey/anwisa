# Fixture for scripts/tests/verify-budget.tests.ps1 (the AC-2 CPU-time regression case).
#
# A standalone child script, invoked exactly the way a real gate is (Invoke-
# VerifyBudgetedGateProcess starting it as a SEPARATE pwsh -File process) - not an in-process
# scriptblock. The first version of the AC-2 regression test ran a busy loop inline in the test
# runner's own process; that measured the TEST RUNNER's CPU, which the reviewed
# Invoke-VerifyBudgetedStage also happened to read (it measured its own, current, process too),
# so the test passed for the wrong reason - it never exercised the actual bug (the real gates
# all run as a CHILD process, whose CPU time the current-process read cannot see at all, so the
# budget was effectively off). Routing the regression case through a real child process, same as
# production, is what makes the test catch that bug (scripts/verify-budget.md, "CPU is measured
# on the stage's CHILD process").
#
# -Iterations controls how much CPU work this burns; the test file measures a "baseline" and a
# "regressed" (3x) iteration count LIVE, on whatever machine runs the test, instead of hard-
# coding a seconds value tuned to one machine's speed - see that file's own
# comment for why a ratio over a live-measured baseline is the machine-speed-independent form of
# the "artificially slowed 3x baseline" check AC-2 itself asks for.
[CmdletBinding()]
param(
    [int]$Iterations = 1000000
)

$sum = 0.0
for ($i = 0; $i -lt $Iterations; $i++) {
    $sum += [Math]::Sqrt($i)
}

# Exit 0 unconditionally - this fixture's only job is to burn a controlled amount of real CPU
# time as a child process; it is never meant to represent a failing gate.
exit 0
