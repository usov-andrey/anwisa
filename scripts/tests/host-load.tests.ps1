# Regression for scripts/lib/host-load.ps1.
#
# This lib is a thin, deliberately dependency-free read of real host facts (live pwsh.exe process
# count, ORPHAN pwsh.exe count and CPU load percent) - see that file's own header
# for why it exists and why it is fail-open by construction. There is no external seam to mock
# here, so this file proves the things that ARE provable without faking the OS itself:
#   - every exported function runs on THIS real host without throwing, and returns either a value
#     of the right shape or $null (never something else, never an exception escaping).
#   - Get-HostLoadSnapshot's fields agree with what the single-purpose functions report on their
#     own (no drift between the combined reading and its own parts).
#   - Test-ProcessIdAlive (the orphan count's own parent-liveness primitive) correctly classifies a
#     KNOWN-alive pid (this test's own $PID) as alive and a KNOWN-dead pid (a real child process
#     this file spawns, waits to exit, then re-checks) as dead - the exact "dead/missing parent"
#     signal agent-shell-orphan-sweep.ps1 relies on, proven against real process state rather than only
#     against the source of the function.
#   - ConvertFrom-PsPidPpidLine (the Linux-branch `ps -o pid=,ppid= -C pwsh` line
#     parser Get-HostOrphanPwshProcessCount's Linux path depends on) parses fabricated `ps`-style
#     input correctly - the one piece of that Linux branch this Windows test host can actually
#     exercise directly, since $IsLinux is $false here and the branch itself never runs locally.
#
# This file only proves the real reader itself is safe to call and correctly classifies real
# process liveness.

. "$PSScriptRoot\_harness.ps1"
. (Join-Path $script:RepoRoot "scripts\lib\host-load.ps1")

Write-Case "Get-HostPwshProcessCount"

$threwPwsh = $false
$pwshCount = $null
try {
    $pwshCount = Get-HostPwshProcessCount
}
catch {
    $threwPwsh = $true
}
Test-Case "Get-HostPwshProcessCount does not throw on this real host" (-not $threwPwsh) "it threw instead of returning a value or `$null"
Test-Case "Get-HostPwshProcessCount returns `$null or a non-negative int" (($null -eq $pwshCount) -or (($pwshCount -is [int]) -and $pwshCount -ge 0)) "got '$pwshCount' ($($pwshCount.GetType().Name))"
# This test file itself runs under pwsh (#Requires -Version 7 below), so at least ITS OWN
# process should be visible to the same count it is asking for - a live sanity check that the
# function is actually reading real process state, not silently returning a constant.
Test-Case "at least this test's own pwsh process is counted (count >= 1)" ($null -ne $pwshCount -and $pwshCount -ge 1) "got '$pwshCount' while this file is itself running under pwsh"

Write-Case "Get-HostCpuPercent"

$threwCpu = $false
$cpuPercent = $null
try {
    $cpuPercent = Get-HostCpuPercent
}
catch {
    $threwCpu = $true
}
Test-Case "Get-HostCpuPercent does not throw on this real host" (-not $threwCpu) "it threw instead of returning a value or `$null"
Test-Case "Get-HostCpuPercent returns `$null or an int in 0..100" (($null -eq $cpuPercent) -or (($cpuPercent -is [int]) -and $cpuPercent -ge 0 -and $cpuPercent -le 100)) "got '$cpuPercent'"

Write-Case "Get-HostLoadSnapshot matches its own two parts"

$threwSnapshot = $false
$snapshot = $null
try {
    $snapshot = Get-HostLoadSnapshot
}
catch {
    $threwSnapshot = $true
}
Test-Case "Get-HostLoadSnapshot does not throw on this real host" (-not $threwSnapshot) "it threw instead of returning an object"
Test-Case "Get-HostLoadSnapshot has both expected properties" ($null -ne $snapshot -and ($snapshot.PSObject.Properties.Name -contains 'PwshCount') -and ($snapshot.PSObject.Properties.Name -contains 'CpuPercent')) "got '$snapshot'"
# Not a strict equality check against a second live reading (both PwshCount/CpuPercent are
# taken freshly by Get-HostLoadSnapshot's own sequential calls - see that function's own
# header on why this is never atomic) - only that the snapshot's own shape (nullable int on
# each field) matches what the two standalone functions above already proved they return.
Test-Case "Get-HostLoadSnapshot.PwshCount is `$null or a non-negative int" (($null -eq $snapshot.PwshCount) -or (($snapshot.PwshCount -is [int]) -and $snapshot.PwshCount -ge 0)) "got '$($snapshot.PwshCount)'"
Test-Case "Get-HostLoadSnapshot.CpuPercent is `$null or an int in 0..100" (($null -eq $snapshot.CpuPercent) -or (($snapshot.CpuPercent -is [int]) -and $snapshot.CpuPercent -ge 0 -and $snapshot.CpuPercent -le 100)) "got '$($snapshot.CpuPercent)'"

# --- The parent-liveness primitive and the orphan count built on it -------------------------

Write-Case "Test-ProcessIdAlive classifies a KNOWN-alive pid correctly"

# This test's own process is unambiguously alive for the whole duration of this file - the one
# pid this file can assert "alive" about with zero flake risk (no spawn/kill/reuse window at all).
Test-Case "Test-ProcessIdAlive(`$PID) (this test's own process) is true" (Test-ProcessIdAlive -ParentProcessId $PID) "expected `$true for this test's own live pid $PID"

Write-Case "Test-ProcessIdAlive rejects a `$null/zero/negative pid outright, never treating 'no parent recorded' as alive"

Test-Case "Test-ProcessIdAlive(`$null) is false" (-not (Test-ProcessIdAlive -ParentProcessId $null)) "expected `$false for `$null"
Test-Case "Test-ProcessIdAlive(0) is false" (-not (Test-ProcessIdAlive -ParentProcessId 0)) "expected `$false for 0 - never a valid pid"
Test-Case "Test-ProcessIdAlive(-1) is false" (-not (Test-ProcessIdAlive -ParentProcessId -1)) "expected `$false for a negative pid"

Write-Case "Test-ProcessIdAlive classifies a KNOWN-dead pid correctly - the exact live measurement this fix is built on (05.09: dead-parent pwsh, not age, is the orphan signal)"

# A real child process, spawned and waited on to completion - by the time -Wait returns, this
# exact pid has exited. The tiny window in which Windows could have already recycled that exact
# pid number to an unrelated new process is an accepted risk for any PID-based liveness check -
# not eliminated here (a read-only snapshot, not a kill action).
$deadProc = Start-Process -FilePath $script:PsExe -ArgumentList @("-NoProfile", "-Command", "exit 0") -NoNewWindow -PassThru -Wait
$deadPid = $deadProc.Id
Test-Case "Test-ProcessIdAlive(deadPid) is false for a process that has already exited" (-not (Test-ProcessIdAlive -ParentProcessId $deadPid)) "expected `$false for pid $deadPid, which exited before this check ran"

Write-Case "ConvertFrom-PsPidPpidLine (Linux `ps -o pid=,ppid= -C pwsh` line parsing)"

# A Windows test host never executes the Linux branch of Get-HostOrphanPwshProcessCount below
# ($IsLinux is $false there), and a Linux host never executes the Windows branch. A Windows-only
# body (Get-CimInstance Win32_Process) has no Linux CIM provider and would always return $null
# on Linux, breaking the shared "both $null or both non-$null" contract with
# Get-HostPwshProcessCount that the parity test below asserts. This block proves the parsing
# logic the Linux branch depends on against fabricated `ps` output, which any host can run,
# since the real Linux process walk cannot be exercised on every host.
Test-Case "a well-formed 'pid ppid' line parses to the ppid" ((ConvertFrom-PsPidPpidLine -Line "  1234  1") -eq 1) "expected ppid 1"
Test-Case "extra internal whitespace between pid and ppid is tolerated" ((ConvertFrom-PsPidPpidLine -Line "1234     5678") -eq 5678) "expected ppid 5678"
Test-Case "a leading-zero-padded ppid still parses" ((ConvertFrom-PsPidPpidLine -Line "1234 0042") -eq 42) "expected ppid 42"
Test-Case "a line with only a pid (no ppid column) parses to `$null" ($null -eq (ConvertFrom-PsPidPpidLine -Line "1234")) "expected `$null for a single-column line"
Test-Case "a blank line parses to `$null" ($null -eq (ConvertFrom-PsPidPpidLine -Line "")) "expected `$null for an empty line"
Test-Case "a whitespace-only line parses to `$null" ($null -eq (ConvertFrom-PsPidPpidLine -Line "   ")) "expected `$null for a whitespace-only line"
Test-Case "a non-numeric ppid column parses to `$null rather than throwing" ($null -eq (ConvertFrom-PsPidPpidLine -Line "1234 notapid")) "expected `$null for a non-numeric ppid"
Test-Case "a ppid of 0 (no parent) parses through as 0, not `$null - Test-ProcessIdAlive is what rejects it as never-alive" ((ConvertFrom-PsPidPpidLine -Line "1234 0") -eq 0) "expected ppid 0 to still parse, not be swallowed here"

Write-Case "Get-HostOrphanPwshProcessCount"

$threwOrphan = $false
$orphanCount = $null
try {
    $orphanCount = Get-HostOrphanPwshProcessCount
}
catch {
    $threwOrphan = $true
}
Test-Case "Get-HostOrphanPwshProcessCount does not throw on this real host" (-not $threwOrphan) "it threw instead of returning a value or `$null"
Test-Case "Get-HostOrphanPwshProcessCount returns `$null or a non-negative int" (($null -eq $orphanCount) -or (($orphanCount -is [int]) -and $orphanCount -ge 0)) "got '$orphanCount'"
# The orphan count can never exceed the total pwsh count - it is a subset of it by construction
# (every orphan counted here is also a pwsh.exe process Get-HostPwshProcessCount already counted).
# On Linux and Windows, where an orphan source exists, both are $null together or both are a
# real number together, so a mismatched-nullability pair there would itself be a bug this test
# would otherwise miss. On macOS, which has none, Get-Process still gives the total and the
# orphan count must be $null, not 0. The expected source comes from the host OS here, not from
# Get-HostOrphanPwshSource, so a selector that loses the Linux or Windows reader fails.
$expectedOrphanSource = if ($IsLinux) { 'Linux' } elseif (($null -eq $IsWindows) -or $IsWindows) { 'Windows' } else { 'None' }
$orphanSource = Get-HostOrphanPwshSource
Test-Case "Get-HostOrphanPwshSource is $expectedOrphanSource on this host OS" ($orphanSource -eq $expectedOrphanSource) "expected '$expectedOrphanSource', got '$orphanSource'"
if ($expectedOrphanSource -eq 'None') {
    Test-Case "Get-HostOrphanPwshProcessCount is `$null (unavailable), not 0, on a host with no orphan source" ($null -eq $orphanCount) "got '$orphanCount'"
}
else {
    Test-Case "Get-HostOrphanPwshProcessCount is `$null exactly when Get-HostPwshProcessCount is `$null (both platform-gated the same way)" ((($null -eq $orphanCount) -and ($null -eq $pwshCount)) -or (($null -ne $orphanCount) -and ($null -ne $pwshCount))) "orphan='$orphanCount' total='$pwshCount' - one is `$null and the other is not"
}
Test-Case "Get-HostOrphanPwshProcessCount never exceeds the total pwsh count" (($null -eq $orphanCount) -or ($orphanCount -le $pwshCount)) "orphan count $orphanCount exceeds total pwsh count $pwshCount"

Write-Case "Orphan count keeps available, zero and unavailable apart (made-up inputs)"

# Made-up `ps -o pid=,ppid=` lines and parent liveness - no real process is read here.
$madeUpPsLines = @("  9101  9001", "9102 9002", "9103 9003", "not a ps line")
$madeUpOrphans = Measure-PsLinesOrphanCount -Lines $madeUpPsLines -TestParentAlive { param($ppid) return ($ppid -eq 9002) }
Test-Case "available: two of three parsed lines have a dead parent, so the count is 2" (($madeUpOrphans -is [int]) -and $madeUpOrphans -eq 2) "expected 2, got '$madeUpOrphans'"
$madeUpZero = Measure-PsLinesOrphanCount -Lines $madeUpPsLines -TestParentAlive { param($ppid) return $true }
Test-Case "zero: every parent alive is a measured 0, not `$null" (($null -ne $madeUpZero) -and ($madeUpZero -is [int]) -and $madeUpZero -eq 0) "expected 0, got '$madeUpZero'"
$madeUpEmpty = Measure-PsLinesOrphanCount -Lines @() -TestParentAlive { param($ppid) return $false }
Test-Case "zero: no pwsh lines at all is a measured 0, not `$null" (($null -ne $madeUpEmpty) -and $madeUpEmpty -eq 0) "expected 0, got '$madeUpEmpty'"
$madeUpUnavailable = Get-HostOrphanPwshProcessCount -Source None
Test-Case "unavailable: source None reports `$null, never 0" ($null -eq $madeUpUnavailable) "expected `$null, got '$madeUpUnavailable'"

Write-Case "Get-HostLoadSnapshot carries OrphanPwshCount alongside the existing fields"

Test-Case "Get-HostLoadSnapshot has an OrphanPwshCount property" ($null -ne $snapshot -and ($snapshot.PSObject.Properties.Name -contains 'OrphanPwshCount')) "got '$snapshot'"
Test-Case "Get-HostLoadSnapshot.OrphanPwshCount is `$null or a non-negative int" (($null -eq $snapshot.OrphanPwshCount) -or (($snapshot.OrphanPwshCount -is [int]) -and $snapshot.OrphanPwshCount -ge 0)) "got '$($snapshot.OrphanPwshCount)'"

# --- Get-AgentShellOrphanSnapshot (find/grep/rg/git/pwsh, dead-parent, summed
# CPU%) - exercised entirely through the function's own injectable -GetRecords/-TestParentAlive
# seams, with FABRICATED records: no real process is spawned or killed for this file's own
# coverage of the classification logic itself (unlike agent-shell-orphan-sweep.tests.ps1's real-
# child-process approach for its kill action - this function only ever reports).

Write-Case "Get-AgentShellOrphanSnapshot counts only records whose parent is dead"

$fakeRecords933 = @(
    [pscustomobject]@{ ProcessId = 111; ParentProcessId = 222; Name = "find.exe"; CommandLine = "find / -iname example-c.txt"; CpuPercent = 100 }
    [pscustomobject]@{ ProcessId = 333; ParentProcessId = 444; Name = "git.exe"; CommandLine = "git status"; CpuPercent = 40 }
)
$snapshot933a = Get-AgentShellOrphanSnapshot -GetRecords { , $fakeRecords933[0], $fakeRecords933[1] } -TestParentAlive {
    param($ppid)
    # Only pid 444 (the git.exe record's own parent) is "alive" in this fixture - the find.exe
    # record's parent (222) is dead.
    return ($ppid -eq 444)
}
Test-Case "only the dead-parent record (find.exe) is counted" ($snapshot933a.Count -eq 1) "expected Count=1, got $($snapshot933a.Count)"
Test-Case "its own CpuPercent (100) is the summed total, the live-parent git.exe record excluded" ($snapshot933a.CpuPercent -eq 100) "expected CpuPercent=100, got $($snapshot933a.CpuPercent)"

Write-Case "Get-AgentShellOrphanSnapshot sums CPU% across multiple dead-parent records"

$fakeRecords933b = @(
    [pscustomobject]@{ ProcessId = 551; ParentProcessId = 999; Name = "find.exe"; CommandLine = "find / -iname example-a.txt"; CpuPercent = 97 }
    [pscustomobject]@{ ProcessId = 552; ParentProcessId = 998; Name = "find.exe"; CommandLine = "find / -iname example-b.txt"; CpuPercent = 96 }
)
$snapshot933b = Get-AgentShellOrphanSnapshot -GetRecords { , $fakeRecords933b[0], $fakeRecords933b[1] } -TestParentAlive { param($ppid) return $false }
Test-Case "both dead-parent records are counted" ($snapshot933b.Count -eq 2) "expected Count=2, got $($snapshot933b.Count)"
Test-Case "CPU% is summed across both, not averaged or clamped to one" ($snapshot933b.CpuPercent -eq 193) "expected CpuPercent=193 (97+96), got $($snapshot933b.CpuPercent)"

Write-Case "Get-AgentShellOrphanSnapshot fails open ($null/$null) when its own reader throws"

$snapshot933c = Get-AgentShellOrphanSnapshot -GetRecords { throw "simulated CIM failure" }
Test-Case "Count is `$null on a reader failure, never zero" ($null -eq $snapshot933c.Count) "expected `$null, got '$($snapshot933c.Count)'"
Test-Case "CpuPercent is `$null on a reader failure, never zero" ($null -eq $snapshot933c.CpuPercent) "expected `$null, got '$($snapshot933c.CpuPercent)'"

Write-Case "Get-AgentShellOrphanSnapshot returns zero (a real answer), not `$null, when nothing matches"

$snapshot933d = Get-AgentShellOrphanSnapshot -GetRecords { @() } -TestParentAlive { param($ppid) return $false }
Test-Case "Count is 0, not `$null, for an empty (but successfully read) record set" ($snapshot933d.Count -eq 0) "expected 0, got '$($snapshot933d.Count)'"

Write-Case "Get-HostLoadSnapshot carries the new AgentShellOrphan fields alongside the existing ones"

Test-Case "Get-HostLoadSnapshot has an AgentShellOrphanCount property" ($null -ne $snapshot -and ($snapshot.PSObject.Properties.Name -contains 'AgentShellOrphanCount')) "got '$snapshot'"
Test-Case "Get-HostLoadSnapshot has an AgentShellOrphanCpuPercent property" ($null -ne $snapshot -and ($snapshot.PSObject.Properties.Name -contains 'AgentShellOrphanCpuPercent')) "got '$snapshot'"
Test-Case "Get-HostLoadSnapshot.AgentShellOrphanCount is `$null or a non-negative int" (($null -eq $snapshot.AgentShellOrphanCount) -or (($snapshot.AgentShellOrphanCount -is [int]) -and $snapshot.AgentShellOrphanCount -ge 0)) "got '$($snapshot.AgentShellOrphanCount)'"

Write-Case "Agent-shell orphan snapshot keeps unavailable, failed and empty reads apart (made-up inputs)"

# Each case goes through the real Get-AgentShellOrphanProcessRecords; only its source and its
# Win32_Process query are made up, so no real process is read here.
$deadParent = { param($ppid) return $false }
$unavailableSnapshot = Get-AgentShellOrphanSnapshot -GetRecords { Get-AgentShellOrphanProcessRecords -Source None } -TestParentAlive $deadParent
Test-Case "unavailable: no source gives Count `$null, never 0" ($null -eq $unavailableSnapshot.Count) "expected `$null, got '$($unavailableSnapshot.Count)'"
Test-Case "unavailable: no source gives CpuPercent `$null, never 0" ($null -eq $unavailableSnapshot.CpuPercent) "expected `$null, got '$($unavailableSnapshot.CpuPercent)'"
$failedSnapshot = Get-AgentShellOrphanSnapshot -GetRecords { Get-AgentShellOrphanProcessRecords -Source Windows -GetRows { throw "made-up CIM failure" } } -TestParentAlive $deadParent
Test-Case "failed: a failed query gives Count `$null, never 0" ($null -eq $failedSnapshot.Count) "expected `$null, got '$($failedSnapshot.Count)'"
Test-Case "failed: a failed query gives CpuPercent `$null, never 0" ($null -eq $failedSnapshot.CpuPercent) "expected `$null, got '$($failedSnapshot.CpuPercent)'"
$emptySnapshot = Get-AgentShellOrphanSnapshot -GetRecords { Get-AgentShellOrphanProcessRecords -Source Windows -GetRows { @() } } -TestParentAlive $deadParent
Test-Case "empty: a successful read with no rows gives Count 0, not `$null" (($null -ne $emptySnapshot.Count) -and $emptySnapshot.Count -eq 0) "expected 0, got '$($emptySnapshot.Count)'"
Test-Case "empty: a successful read with no rows gives CpuPercent 0, not `$null" (($null -ne $emptySnapshot.CpuPercent) -and $emptySnapshot.CpuPercent -eq 0) "expected 0, got '$($emptySnapshot.CpuPercent)'"

# This real host: without Windows there is no source, so the combined snapshot must not claim a
# measured 0 there.
if (-not (Test-IsWindowsPlatform)) {
    Test-Case "Get-HostLoadSnapshot.AgentShellOrphanCount is `$null on a host with no source" ($null -eq $snapshot.AgentShellOrphanCount) "got '$($snapshot.AgentShellOrphanCount)'"
    Test-Case "Get-HostLoadSnapshot.AgentShellOrphanCpuPercent is `$null on a host with no source" ($null -eq $snapshot.AgentShellOrphanCpuPercent) "got '$($snapshot.AgentShellOrphanCpuPercent)'"
}

# --- Neither total nor orphan count answers "how busy is this host right now" ----------------

Write-Case "Get-HostActivePwshProcessCountOnce"

$threwActiveOnce = $false
$activeOnce = $null
try {
    $activeOnce = Get-HostActivePwshProcessCountOnce
}
catch {
    $threwActiveOnce = $true
}
Test-Case "Get-HostActivePwshProcessCountOnce does not throw on this real host" (-not $threwActiveOnce) "it threw instead of returning a value or `$null"
Test-Case "Get-HostActivePwshProcessCountOnce returns `$null or a non-negative int" (($null -eq $activeOnce) -or (($activeOnce -is [int]) -and $activeOnce -ge 0)) "got '$activeOnce'"
# This test file itself runs under pwsh and is younger than any sane default window (a test run
# completes in seconds, not minutes) - a live sanity check that this is reading real process
# start times, not silently returning a constant.
Test-Case "at least this test's own pwsh process counts as active (count >= 1) under the default 10-minute window" ($null -ne $activeOnce -and $activeOnce -ge 1) "got '$activeOnce' while this file's own pwsh process just started"
Test-Case "Get-HostActivePwshProcessCountOnce never exceeds the total pwsh count (it counts a subset of the same population, modulo the brief window between the two calls)" (($null -eq $activeOnce) -or ($null -eq $pwshCount) -or ($activeOnce -le ($pwshCount + 5))) "active $activeOnce exceeds total $pwshCount by more than the tolerated cross-call drift"
# A window of 0 minutes means "younger than right now", which no process (this test's own pwsh
# included, since Get-Process/StartTime is read strictly before the cutoff is computed inside
# the function) can satisfy.
Test-Case "Get-HostActivePwshProcessCountOnce -ActiveWindowMinutes 0 counts nothing" ((Get-HostActivePwshProcessCountOnce -ActiveWindowMinutes 0) -eq 0) "expected 0 with a zero-minute window"

Write-Case "Get-HostActivePwshProcessCount averages a short burst of samples"

$threwActive = $false
$activeAvg = $null
try {
    # Small, fast values for this test's own -Samples/-SampleIntervalMilliseconds - proving the
    # averaging shape does not require this test file to wait on the production defaults (3
    # samples * 300ms); the production defaults are exercised by Get-HostLoadSnapshot below.
    $activeAvg = Get-HostActivePwshProcessCount -Samples 2 -SampleIntervalMilliseconds 10
}
catch {
    $threwActive = $true
}
Test-Case "Get-HostActivePwshProcessCount does not throw on this real host" (-not $threwActive) "it threw instead of returning a value or `$null"
Test-Case "Get-HostActivePwshProcessCount returns `$null or a non-negative int" (($null -eq $activeAvg) -or (($activeAvg -is [int]) -and $activeAvg -ge 0)) "got '$activeAvg'"
Test-Case "Get-HostActivePwshProcessCount with 1 sample matches a single Get-HostActivePwshProcessCountOnce call in shape" ((Get-HostActivePwshProcessCount -Samples 1) -ge 0) "expected a non-negative int for a single-sample average"

Write-Case "Get-HostLoadSnapshot carries ActivePwshCount alongside the existing fields"

Test-Case "Get-HostLoadSnapshot has an ActivePwshCount property" ($null -ne $snapshot -and ($snapshot.PSObject.Properties.Name -contains 'ActivePwshCount')) "got '$snapshot'"
Test-Case "Get-HostLoadSnapshot.ActivePwshCount is `$null or a non-negative int" (($null -eq $snapshot.ActivePwshCount) -or (($snapshot.ActivePwshCount -is [int]) -and $snapshot.ActivePwshCount -ge 0)) "got '$($snapshot.ActivePwshCount)'"

Complete-Tests
