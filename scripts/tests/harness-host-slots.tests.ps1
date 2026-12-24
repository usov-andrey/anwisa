# A test's nested verify must not contend with production host slots.
. "$PSScriptRoot\_harness.ps1"
. (Join-Path $script:RepoRoot 'scripts/lib/host-test-semaphore.ps1')
Initialize-TestLockRoot

Write-Case 'nested test processes isolate real local slots from a saturated parent namespace'
$parentDir = Join-Path $script:LockRoot 'parent-slots'
$childScript = Join-Path $script:LockRoot 'child.ps1'
$leases = @()
$savedDir = $env:ANWISA_HOST_SLOT_DIR
try {
    $env:ANWISA_HOST_SLOT_DIR = $parentDir
    foreach ($i in 1..2) {
        $leases += Enter-HostTestSemaphore -SlotCount 2 -WaitTimeoutSeconds 1 -PollIntervalSeconds 0.1
    }
    Test-Case 'parent holds both local slots' (@($leases | Where-Object { $_ -and $_.Kind -eq 'local' }).Count -eq 2) 'setup did not saturate the local limiter'

    # The child inherits the occupied directory, just like run-tests under a real verify.
    # Source the actual harness, then acquire through the actual production semaphore.
    $body = @'
param([string]$Root)
. (Join-Path $Root 'scripts/tests/_harness.ps1')
. (Join-Path $Root 'scripts/lib/host-test-semaphore.ps1')
Initialize-TestLockRoot
$lease = $null
try {
    $lease = Enter-HostTestSemaphore -SlotCount 2 -WaitTimeoutSeconds 1 -PollIntervalSeconds 0.1
    Write-Host "child-slot-dir=$env:ANWISA_HOST_SLOT_DIR"
    Test-Case 'real local slot acquired' ($lease -and $lease.Kind -eq 'local') 'nested test waited on parent slots or bypassed the limiter'
}
finally { Exit-HostTestSemaphore -Lease $lease }
Complete-Tests
'@
    Set-Content -LiteralPath $childScript -Value $body -Encoding utf8
    $childDirs = @()
    foreach ($i in 1..2) {
        $out = Join-Path $script:LockRoot "child-$i.out"
        $err = Join-Path $script:LockRoot "child-$i.err"
        $proc = Start-Process -FilePath $script:PsExe -ArgumentList @('-NoProfile', '-File', $childScript, '-Root', $script:RepoRoot) `
            -PassThru -NoNewWindow -RedirectStandardOutput $out -RedirectStandardError $err
        $wait = Wait-ChildBounded -Proc $proc -TimeoutSeconds 20
        $text = Get-Content -LiteralPath $out -Raw
        Test-Case "child $i completes with the real limiter while parent slots stay occupied" (-not $wait.TimedOut -and $proc.ExitCode -eq 0) "$text $(Get-Content -LiteralPath $err -Raw)"
        $match = [regex]::Match($text, '(?m)^child-slot-dir=(.+)\r?$')
        Test-Case "child $i reports an isolated directory" ($match.Success -and $match.Groups[1].Value.Trim() -ne $parentDir) $text
        if ($match.Success) {
            $childDirs += $match.Groups[1].Value.Trim()
            Test-Case "child $i cleans its slot directory with its scratch root" (-not (Test-Path -LiteralPath $childDirs[-1])) 'slot files survived Complete-Tests'
        }
    }
    Test-Case 'separate test runs get separate namespaces' ($childDirs.Count -eq 2 -and $childDirs[0] -ne $childDirs[1]) ($childDirs -join ', ')
    $third = Enter-HostTestSemaphore -SlotCount 2 -WaitTimeoutSeconds 1 -PollIntervalSeconds 0.1
    try { Test-Case 'children did not release or bypass the parent limiter' ($null -eq $third) 'parent cap was lost' }
    finally { Exit-HostTestSemaphore -Lease $third }
}
finally {
    foreach ($lease in $leases) { Exit-HostTestSemaphore -Lease $lease }
    $env:ANWISA_HOST_SLOT_DIR = $savedDir
}
Complete-Tests
