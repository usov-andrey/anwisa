# The port listener that serve.ps1 CANNOT kill: it's a grandchild of the check, not of the bridge.
#
# What this is for. Fourth review pass: a helper process comes in through a .cmd shim, the port is held
# by the grandchild, and cleanup kills the parent. Where `taskkill /T` is forbidden, the grandchild survives cleanup —
# and serve.ps1 still released the lock. What needs reproducing is not "taskkill forbidden"
# (that's the reviewer's environment) but the CONSEQUENCE: the listener survived cleanup. A process outside the bridge's tree
# produces this consequence deterministically and on any machine.
#
# The port is taken not immediately, but on signal: until the bridge is up, the port must be free,
# otherwise serve.ps1 will refuse to start already at the entry probe.

param(
    [Parameter(Mandatory = $true)][int]$Port,
    [Parameter(Mandatory = $true)][string]$RequestFile,
    # PID of the check process that owns this check: the "go away" signal
    # is addressed to it, not just by port number - see Get-PortStopFlag in _harness.ps1
    # for the reason (under load, the OS reuses port numbers across different sessions).
    [Parameter(Mandatory = $true)][int]$OwnerPid,
    [int]$MaxSeconds = 90
)

$ErrorActionPreference = "Stop"

# A separate deadline for phase 1 (waiting for the request file) - not to be confused with the hold deadline below.
# It used to be the SAME $deadline from process start: under load, phase 1
# (serve.ps1 still starting, the shim not yet up) could
# stretch to tens of seconds, and that time was silently deducted from the HOLD
# budget for the port, not just from the wait budget. The holder could release the port
# on its own in the middle of a check, long before its actual end - exactly this was reproduced by a run
# outside the repository (proof attached to the PR, not a retelling): the worst case in the
# worst measured case - 30s (waiting for the listener) +
# 60s (:81, WaitForExit) = 90s, exactly the holder's ceiling (:19), and that's BEFORE deducting the phase 1
# time from that same ceiling.
$requestDeadline = (Get-Date).AddSeconds($MaxSeconds)
while (-not (Test-Path $RequestFile)) {
    if ((Get-Date) -ge $requestDeadline) { exit 3 }
    Start-Sleep -Milliseconds 100
}

$listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, $Port)
$listener.Start()
[System.IO.File]::WriteAllText("$RequestFile.done", "held")
Write-Host "HOLDER listening at localhost:$Port"

# The same signal file as the fake bridge uses: check cleanup must work where
# there's nothing to kill processes with (fifth review pass).
$stopFile = Join-Path ([System.IO.Path]::GetTempPath()) "rfg-stop-$OwnerPid-$Port.flag"

# The hold deadline is computed AFRESH, from the moment the listener actually starts
# ($listener.Start() above), not from process start. This is the fix for finding 3: no matter
# how long phase 1 takes, the holder must keep holding the port for exactly $MaxSeconds after it
# started listening - the wait phase no longer eats into someone else's budget.
$holdDeadline = (Get-Date).AddSeconds($MaxSeconds)

try {
    # Stay alive until the check turns us off. The ceiling is in case it crashed and there's no one to clean up.
    while ((Get-Date) -lt $holdDeadline -and -not (Test-Path $stopFile)) { Start-Sleep -Milliseconds 100 }
}
finally { $listener.Stop() }
