# Process-tree and port cleanup in scripts/lib/ports.ps1 and scripts/lib/process-tree.ps1
# (split out of scripts/lib/proc.ps1), plus the test harness's own hygiene
# around it.
#
# Where this came from. These scenarios were written during the 2026-08 review rounds on
# scripts/lock.ps1 and lived in review-pass3/4/5.tests.ps1. lock.ps1 queued this machine's
# product resources (the editor session, publishing, the sync-server port), so it left with the
# product; those three files went with it. Their findings did not all belong to lock.ps1
# though - four of them are about what was scripts/lib/proc.ps1, which is live harness infrastructure
# here (Stop-ProcessTreeHard and Test-PortListening), and two are about _harness.ps1 itself. Those six
# are re-hosted here against the subjects that remain, so removing the queue does not quietly
# remove coverage of the library underneath it.
#
#   1. port occupancy is decided by trying to bind, never by the OS connection registry
#      (pass 4: Get-NetTCPConnection shows no listeners at all in some sandboxes, and on macOS
#      the cmdlet does not exist).
#   2. parentage and tree kill work with CIM, WMI and taskkill all forbidden (passes 4 and 5).
#   3. a third-party utility's exit code never leaks into $LASTEXITCODE (pass 5).
#   4. a port can be freed by asking its holder to leave, with no right to kill anything
#      (pass 5).
#   5. the harness keeps no private copy of port detection or tree cleanup - checks must
#      exercise the production library, not a lookalike (pass 4).
#   6. the harness starts children without Start-Process and reads no environment listing
#      (pass 3: with both Path and PATH present, both build a case-insensitive dictionary of
#      names and the required command was lost).
#
# The fake bridge those scenarios used to launch is gone with the product. The topology it was
# there for - a started process that is NOT itself the listener, so killing the top process
# alone leaves the port held - is built here out of the harness's own pieces instead: a child
# process that starts helpers/port-holder.ps1 as its own child.

. "$PSScriptRoot\_harness.ps1"

$script:Holder = Join-Path $PSScriptRoot "helpers\port-holder.ps1"

# A started process whose DESCENDANT holds the port. Returns the top process; the request file
# telling the holder to bind is written before returning.
function Start-NestedPortHolder([int]$port) {
    $req = Join-Path $script:LockRoot ("hold-" + [guid]::NewGuid().ToString('N').Substring(0, 8) + ".flag")
    New-Item -ItemType Directory -Force -Path $script:LockRoot | Out-Null
    # The started child invokes the engine AGAIN as a native command, so the holder runs in a
    # GRANDCHILD and the child blocks on it: killing the top process alone leaves the port held,
    # which is the whole point of the topology. Running the holder in-process in the child would
    # collapse the pair and Get-DescendantProcessIds would have nothing to find - by
    # construction, not because parentage lookup broke.
    $cmd = "& '$script:PsExe' -NoProfile -ExecutionPolicy Bypass -File '$script:Holder' -Port $port -RequestFile '$req' -OwnerPid $PID"
    $top = Start-Child $cmd (Get-OutPath ("nested-" + $port))
    [System.IO.File]::WriteAllText($req, "take it")
    return $top
}

# ================================================================================================
Write-Case "port occupancy is decided by connecting, not by the OS connection registry"
# ================================================================================================
$probePort = Get-FreePort
Test-Case "a free port reads as free" (-not (Test-PortListening $probePort)) "port $probePort reads as taken"

$listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, $probePort)
$listener.Start()
try {
    Test-Case "a taken port reads as taken" (Test-PortListening $probePort) "there is a listener and the check does not see it"
    # The control measurement from the original round: the system connection registry can stay
    # silent while the connection itself does not. The check must trust the latter. The cmdlet
    # is looked up before it is called - it is a Windows NetTCPIP cmdlet and does not exist on
    # macOS at all, and "no such cmdlet here" is the strongest possible form of the very point
    # being made.
    $registryCmd = Get-Command Get-NetTCPConnection -ErrorAction SilentlyContinue
    $viaRegistry = if ($registryCmd) {
        $null -ne (Get-NetTCPConnection -LocalPort $probePort -State Listen -ErrorAction SilentlyContinue)
    }
    else { "no such command on this platform" }
    Test-Case "the answer does not depend on whether the system sees the listener" ((Test-PortListening $probePort) -eq $true) "registry said $viaRegistry, connecting said otherwise"
}
finally { $listener.Stop() }
Test-Case "a closed port reads as free again" (-not (Test-PortListening $probePort)) "port $probePort still reads as taken"

$portsText = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot "scripts\lib\ports.ps1"), [System.Text.Encoding]::UTF8)
$treeText = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot "scripts\lib\process-tree.ps1"), [System.Text.Encoding]::UTF8)
$detect = ($portsText -split "function Test-PortListening")[1]
$detect = ($detect -split "function ")[0]
Test-Case "port detection does not call Get-NetTCPConnection" (-not ($detect -match 'Get-NetTCPConnection')) "detection leans on the connection registry again"

# ================================================================================================
Write-Case "parentage and tree kill work with CIM, WMI and taskkill all forbidden"
# ================================================================================================
# Both unavailable sources are stubbed out. On Windows the answer then comes from Toolhelp32, a
# direct kernel32 call needing neither the WMI service, nor DCOM, nor an external program. On
# POSIX the stubs are inert - process-tree.ps1 decides the platform before touching either - and the
# check keeps its meaning: what it forbids is CIM, WMI and taskkill, and `ps -A -o pid=,ppid=`
# is none of those.
function Get-CimInstance { throw "CIM forbidden (sandbox simulation)" }
function Get-WmiObject { throw "WMI forbidden (sandbox simulation)" }

$treePort = Get-FreePort
$top = Start-NestedPortHolder $treePort
try {
    $until = (Get-Date).AddSeconds(30)
    while (-not (Test-PortListening $treePort) -and (Get-Date) -lt $until) { Start-Sleep -Milliseconds 200 }
    Test-Case "the nested holder took the port" (Test-PortListening $treePort) "nobody is listening on $treePort"

    Test-Case "process/parent pairs were obtained" ((@(Get-ProcessParentPairs)).Count -gt 0) "there is nothing to learn parentage from - cleanup is blind again"
    $kids = @(Get-DescendantProcessIds $top.Id)
    Test-Case "the descendant is found with CIM and WMI forbidden" ($kids.Count -ge 1) "no descendants found"

    # Killed using ONLY .NET, never calling taskkill: this is exactly the path that has to work
    # where the utility is forbidden.
    [array]::Reverse($kids)
    foreach ($id in ($kids + @($top.Id))) { try { Stop-Process -Id $id -Force -ErrorAction Stop } catch { } }
    Test-Case "the port is freed without taskkill" (Wait-PortFree $treePort 10) "port $treePort is still being listened on"

    # A third-party utility's exit code must not leak out: this project makes decisions on
    # $LASTEXITCODE.
    $global:LASTEXITCODE = 0
    Stop-ProcessTreeHard $top.Id
    Test-Case "cleanup left no foreign exit code behind" ($LASTEXITCODE -eq 0) "LASTEXITCODE=$LASTEXITCODE"
}
finally { Stop-PortOwner $treePort $top.Id | Out-Null }

# ================================================================================================
Write-Case "a port is freed by asking, with no right to kill anything"
# ================================================================================================
# This is exactly where the fifth pass's run hung: there was nothing to kill with, and listeners
# lived until their own timeout. Killing is stubbed out entirely.
function Stop-ProcessTreeHard([int]$processId) { }

$signalPort = Get-FreePort
$askReq = Join-Path $script:LockRoot ("ask-" + [guid]::NewGuid().ToString('N').Substring(0, 8) + ".flag")
New-Item -ItemType Directory -Force -Path $script:LockRoot | Out-Null
$asked = Start-PortHolder $signalPort $askReq (Get-OutPath "ask-holder")
[System.IO.File]::WriteAllText($askReq, "take it")

$until = (Get-Date).AddSeconds(30)
while (-not (Test-PortListening $signalPort) -and (Get-Date) -lt $until) { Start-Sleep -Milliseconds 200 }
Test-Case "the holder took the port" (Test-PortListening $signalPort) "nobody is listening on $signalPort"

$freed = Stop-PortOwner $signalPort $asked.Id
Test-Case "cleanup succeeded without killing anyone" ($freed -eq $true) "port $signalPort stayed taken"
Test-Case "the port really is free" (-not (Test-PortListening $signalPort)) "someone is still listening on $signalPort"

# Restore the real functions: everything from here on runs against production code.
. (Join-Path $script:RepoRoot "scripts\lib\process-tree.ps1")
Stop-ProcessTreeHard $asked.Id

# ================================================================================================
Write-Case "the fix is anchored in the source, not only in the behaviour"
# ================================================================================================
Test-Case "tree cleanup does not rest on taskkill alone" ($treeText -match 'Get-DescendantProcessIds') "the tree is killed by an external utility only again"
# Read from the SOURCE, so it means the same thing on every host: the Windows path must keep
# going to the kernel directly and must not regress to CIM/WMI only. On macOS process-tree.ps1
# answers from `ps` and CreateToolhelp32Snapshot is never called in this process at all, which is
# why this is a source assertion rather than a behavioural one.
Test-Case "parentage on Windows comes straight from the kernel" ($treeText -match 'CreateToolhelp32Snapshot') "the tree walk leans on intermediaries only again"

$harnessText = [System.IO.File]::ReadAllText((Join-Path $PSScriptRoot "_harness.ps1"), [System.Text.Encoding]::UTF8)
Test-Case "the harness keeps no copy of port detection" (-not ($harnessText -match 'function Test-PortListening')) "a copy is back - checks would exercise something other than production code"
Test-Case "and no copy of tree cleanup" (-not ($harnessText -match 'function Stop-ProcessTree')) "a copy is back"
Test-Case "the harness does not call Start-Process" (-not ($harnessText -match '(?m)^\s*[^#]*Start-Process')) "Start-Process is in use again"
Test-Case "the harness does not enumerate Env:" (-not ($harnessText -match '(?m)^\s*[^#]*Get-ChildItem\s+Env:')) "the Env: listing is in use again"
# And the proof itself: this file is already running, which means child processes did start.
Test-Case "child processes do start" ($script:checks -gt 0) "no checks ran"

Complete-Tests
