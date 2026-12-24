# Timeout policy for scripts/tests/run-tests.ps1.
#
# The nested stress fixture below starts four concurrent run-tests.ps1 children, which in turn
# exercise crash-cleanup fixtures.  It is intentionally much wider than an ordinary test file.
# A hung copy must not keep a full verify silent until the general 3600-second per-file ceiling:
# the 900-second value is the same contention-safe ceiling already used by
# run-tests-wide-file-sequencing.tests.ps1.  Its recorded clean runs take 18-185 seconds, while
# the prior 300-second ceiling false-timed-out twice under ordinary shared-host contention.

$script:NestedStressFileName = 'verify-staged-batch-coverage-isolation.tests.ps1'
$script:NestedStressTimeoutSeconds = 900

function Get-RunTestsFileTimeoutSeconds {
    param(
        [Parameter(Mandatory = $true)][string]$FileName,
        [Parameter(Mandatory = $true)][ValidateRange(1, [int]::MaxValue)][int]$DefaultTimeoutSeconds
    )

    if ($FileName -eq $script:NestedStressFileName) {
        return $script:NestedStressTimeoutSeconds
    }

    return $DefaultTimeoutSeconds
}

# The parallel batch used to wait on each file with a bare WaitForExit(), so one hung file held the
# whole tier until verify.ps1's 3600-second watchdog killed it, with no output naming the file
# (daily verify 2026-09-30). The slowest recorded clean parallel file was the
# mirror-export test (deleted under ADR-014) at 439.43s (daily run 36302408555, throttle=2, the least-contended
# setting; its other runs are 244-369s), so 1800s is a >4x margin against that worst sample and
# still fires half the tier budget before verify.ps1's 3600-second watchdog, naming the file.
$script:ParallelFileTimeoutSeconds = 1800

function Get-RunTestsParallelFileTimeoutSeconds {
    param(
        [Parameter(Mandatory = $true)][ValidateRange(1, [int]::MaxValue)][int]$DefaultTimeoutSeconds
    )

    return [Math]::Min($DefaultTimeoutSeconds, $script:ParallelFileTimeoutSeconds)
}
