# Worker-session marker.
#
# A launcher sets $env:ANWISA_WORKER_SESSION=1 for the worker and reviewer processes it starts
# (the old launcher did; nothing in this repository sets it any more). In such a session the
# full verify is not run locally: CI `verify` is the sole required gate, and the worker runs only
# the tests of the files it changed (scripts/test-changed.ps1). scripts/verify.ps1 and
# scripts/verify-incremental.ps1 call Assert-NotWorkerSession first. The owner and CI have no
# marker and behave as before.
#
# Dot-sourced: . "$PSScriptRoot\lib\worker-session.ps1"

$script:WorkerSessionVariable = 'ANWISA_WORKER_SESSION'

function Get-WorkerSessionVariable { return $script:WorkerSessionVariable }

function Test-WorkerSession {
    $value = [Environment]::GetEnvironmentVariable($script:WorkerSessionVariable)
    return (-not [string]::IsNullOrEmpty($value))
}

# Prints the refusal and returns $false in a worker/reviewer session; $true otherwise. The caller
# exits non-zero on $false (a function cannot end the caller's script).
function Test-VerifyAllowedHere {
    param([Parameter(Mandatory = $true)][string]$ScriptName)
    if (-not (Test-WorkerSession)) { return $true }
    Write-Host "$ScriptName refused: verify runs in CI; run scripts/test-changed.ps1." -ForegroundColor Red
    return $false
}
