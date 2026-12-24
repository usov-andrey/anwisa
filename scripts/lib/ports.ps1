# TCP-port probing: "is the port listening" and "wait until it frees up".
#
# Split out of scripts/lib/proc.ps1: that file mixed this domain with
# gh-output encoding and process-tree walking under one name. This file carries only the port
# concern; scripts/lib/gh-encoding.ps1 and scripts/lib/process-tree.ps1 carry the other two.
#
# Dot-sourced: . "$PSScriptRoot/lib/ports.ps1"

# Is the port busy — we ask the NETWORK, not the system's connection registry.
#
# `Get-NetTCPConnection` doesn't show listeners at all in the sandbox (review pass 4):
# a live bridge was reported as nonexistent. An established TCP connection is a fact,
# the same everywhere.
function Test-PortListening {
    param([int]$Port, [int]$TimeoutMs = 400)

    if ($Port -le 0) { return $false }
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $async = $client.BeginConnect([System.Net.IPAddress]::Loopback, $Port, $null, $null)
        if (-not $async.AsyncWaitHandle.WaitOne($TimeoutMs)) { return $false }
        $client.EndConnect($async)
        return $true
    }
    catch { return $false }
    finally { $client.Close() }
}

# Wait until the port actually frees up. The socket doesn't close instantly after the
# process dies, so a single probe right after the kill proves nothing.
function Wait-PortFree {
    param([int]$Port, [int]$Seconds = 10)

    $until = (Get-Date).AddSeconds($Seconds)
    while ($true) {
        if (-not (Test-PortListening $Port)) { return $true }
        if ((Get-Date) -ge $until) { return $false }
        Start-Sleep -Milliseconds 200
    }
}
