# Standalone entry point for scripts/lib/scratch-sweep.ps1's orphan sweep.
# Callable on its own - a manual run after a killed verify.ps1, a dispatcher tick - as well as
# from inside scripts/verify.ps1's own infra-tests step, which calls the same library function
# directly rather than shelling out to this file.
#
# Advisory only, like scripts/canon-probe-sweep.ps1: prints the swept/remaining counts (AC-3's own
# observable accumulation signal) and always exits 0. A sweep that finds nothing to sweep is
# not a verify.ps1 failure, and nothing about this script changes any pass/fail verdict - it does
# not belong on the gate-canon list.
[CmdletBinding()]
param(
    [int]$MaxAgeMinutes = 120
)

$ErrorActionPreference = "Stop"

. (Join-Path $PSScriptRoot "lib/scratch-sweep.ps1")

$result = Invoke-ScratchOrphanSweep -MaxAgeMinutes $MaxAgeMinutes
Write-Host ("[scratch-sweep] swept-dead-pid={0} swept-stale={1} swept-churner-pids={2} remaining={3}" -f $result.SweptDeadPid, $result.SweptStale, $result.SweptChurnerPids, $result.Remaining) -ForegroundColor DarkCyan
exit 0
