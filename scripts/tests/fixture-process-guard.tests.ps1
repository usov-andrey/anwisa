# Regression for scripts/lib/fixture-process-guard.ps1: a process a fixture leaves running
# from its run's temp directory is named and stopped; a cleaned-up or ending one is not a leak; an
# unreadable process list fails instead of passing as "nothing found".
. "$PSScriptRoot\_harness.ps1"
. (Join-Path $script:RepoRoot 'scripts/lib/fixture-process-guard.ps1')

$python = (Get-Command python3 -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source

# Runs a Python "fixture" with TMPDIR set to a fresh directory, as anwisa-template.tests.ps1 does,
# and returns that directory. The fixture starts detached children that name a mkdtemp() path.
function Invoke-GuardedFixture([string]$name, [string]$body) {
    $dir = Join-Path $script:LockRoot $name
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    $code = @"
import os, subprocess, sys, tempfile
scratch = tempfile.mkdtemp()
def start(seconds, path=scratch):
    return subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(%d)' % seconds, path],
                            start_new_session=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
$body
"@
    $saved = $env:TMPDIR
    $env:TMPDIR = $dir
    try { & $python -c $code } finally { $env:TMPDIR = $saved }
    return $dir
}

$dir = Invoke-GuardedFixture 'leaks' @"
left = start(120)
physical = start(120, os.path.realpath(scratch))
print(left.pid, physical.pid)
"@
# The fixture prints its children's pids before the function returns the directory.
$pids = @($dir[0] -split ' ' | ForEach-Object { [int]$_ })
$leaked = @(Stop-ProcessesUnderPath -Path $dir[-1] -GraceSeconds 1)
Test-Case 'a process left running from the run temp directory is named, by either form of its path' `
    ($leaked.Count -eq 2 -and @($leaked | Where-Object { $_ -like "$($pids[0]) *" }).Count -eq 1 -and
    @($leaked | Where-Object { $_ -like "$($pids[1]) *" }).Count -eq 1) ($leaked -join "`n")
Test-Case 'the guard stops what it named' (@(Get-ProcessesUnderPath -Path $dir[-1]).Count -eq 0) ''

$dir = Invoke-GuardedFixture 'clean' @"
child = start(120)
child.kill()
child.wait()
start(1)
"@
$leaked = @(Stop-ProcessesUnderPath -Path $dir -GraceSeconds 8)
Test-Case 'a stopped child and one that ends within the grace period are no leak' ($leaked.Count -eq 0) ($leaked -join "`n")

$savedPs = $script:PosixPsCandidates
$fakePs = Join-Path $script:LockRoot 'ps'
[IO.File]::WriteAllText($fakePs, "#!/bin/sh`necho 'ps: Operation not permitted' >&2`nexit 1`n")
& chmod +x $fakePs
$script:PosixPsCandidates = @($fakePs)
$message = ''
try { Get-ProcessesUnderPath -Path $dir | Out-Null } catch { $message = $_.Exception.Message }
$script:PosixPsCandidates = $savedPs
Test-Case 'an unreadable process list fails instead of reporting no leak' ($message -like '*process list cannot be read*') $message

Complete-Tests
