# Regression for scripts/lib/process-tree.ps1's POSIX process-tree resolution.
#
# Background: scripts/tests/_harness.ps1 legitimately prepends its own scratch directory to
# PATH in more than one check (New-TestShimFile) so it can plant a stand-in program under its
# REAL name - that mechanism is correct and is not touched here.
# Before this fix, Get-ProcessParentPairsPosix resolved `ps` through a plain PATH lookup
# (`& ps ...`), so a shim named `ps` landing in one of those harness directories would have
# been picked up silently, and Stop-ProcessTreeHard would then decide who to kill based on
# whatever that shim printed. No test planted such a shim before this fix, so nothing failed
# - a loaded gun, not a fired one.
#
# The fix resolves `ps` from a short list of absolute, existence-checked candidate paths
# (Resolve-PosixPs in scripts/lib/process-tree.ps1) instead of a PATH lookup, so nothing prepended to
# PATH - by a test harness or anything else - can ever be reached by this call. This file
# proves that directly: it plants a fake `ps` ahead of the real one on PATH and shows the
# result is unaffected, then proves the fake shim itself is real (a plain PATH lookup for `ps`
# under the same PATH DOES find it) so the first assertion is not vacuous.

. "$PSScriptRoot\_harness.ps1"

# --- Test-ProcessGoneOrZombie ------------------------------------------------------------
#
# Placed ABOVE the Windows early-return on purpose: unlike the ps-resolution cases, every
# case below runs and asserts on all platforms, following this file's own precedent of
# asserting a POSIX-only helper loudly rather than skipping (skill dev-process 1.4).
#
# The regression being pinned is a review blocker: the first cut equated "not Windows"
# with "has procfs", so on a POSIX host without /proc - macOS, this project's only POSIX
# target - a demonstrably ALIVE pid was reported gone. The no-procfs reader is what the third
# block below pins, on Windows too, since Windows is likewise a host with neither /proc nor
# /bin/ps: the contract is that an unlearnable state comes back as $null ("unknown"), which
# Test-ProcessGoneOrZombie must never treat as 'Z'.

Write-Case "Test-ProcessGoneOrZombie on a pid that is certainly alive"

Test-Case "this very process (`$PID=$PID) is not reported gone" (
    -not (Test-ProcessGoneOrZombie -ProcessId $PID -TimeoutSeconds 0)
) "Test-ProcessGoneOrZombie said the running test process itself is gone"

Write-Case "Test-ProcessGoneOrZombie on a pid that is certainly gone"

# A process started and awaited here: its pid provably existed and provably exited, which a
# never-allocated high number could not demonstrate.
$script:DeadProc = Start-Process -FilePath (Get-Process -Id $PID).Path -ArgumentList @("-NoProfile", "-Command", "exit 0") -PassThru -NoNewWindow
$script:DeadProc.WaitForExit()
$script:DeadPid = $script:DeadProc.Id

Test-Case "an exited child's pid is reported gone promptly" (
    Test-ProcessGoneOrZombie -ProcessId $script:DeadPid -TimeoutSeconds 2
) "Test-ProcessGoneOrZombie still reports pid $script:DeadPid present after it exited and was awaited"

Write-Case "state reading degrades to 'unknown', never to 'gone', without procfs"

# Get-ProcStatState is pure string work, so the zombie state extraction - including the
# LastIndexOf(')') rule that survives a comm containing spaces and parens - is asserted
# directly here rather than needing a real zombie to exist.
Test-Case "a zombie stat line with spaces and parens in comm yields 'Z'" (
    (Get-ProcStatState -StatLine "1234 (my (weird) proc) Z 1 1234 0 0 -1 4194560") -eq 'Z'
) "got '$(Get-ProcStatState -StatLine "1234 (my (weird) proc) Z 1 1234 0 0 -1 4194560")' instead of 'Z' - the state field was not located from the LAST ')'"

Test-Case "a sleeping stat line with the same awkward comm yields 'S', not 'Z'" (
    (Get-ProcStatState -StatLine "1234 (my (weird) proc) S 1 1234 0 0 -1 4194560") -eq 'S'
) "got '$(Get-ProcStatState -StatLine "1234 (my (weird) proc) S 1 1234 0 0 -1 4194560")' instead of 'S'"

Test-Case "a malformed stat line yields `$null (unknown), not a guessed state" (
    ($null -eq (Get-ProcStatState -StatLine "no parens here")) -and ($null -eq (Get-ProcStatState -StatLine ""))
) "a line with no ')' produced a state instead of `$null"

if (-not (Test-Path -LiteralPath "/proc" -PathType Container)) {
    # Windows reaches this too, and that is the point: a host with no procfs must yield
    # "unknown", which is exactly what the pre-fix code turned into "gone".
    Test-Case "on a host without /proc, a live pid's state is never read as 'Z'" (
        (Get-PosixProcessState -ProcessId $PID) -ne 'Z'
    ) "Get-PosixProcessState called a live pid a zombie on a host with no procfs - the macOS false-negative is back"
}

if (Test-IsWindowsPlatform) {
    # Nothing here touches the Windows branch of process-tree.ps1, which must not change.
    # Asserting that loudly, rather than silently skipping the
    # file (skill dev-process 1.4): Get-ProcessParentPairs branches on $IsWindows
    # BEFORE ever calling Resolve-PosixPs, so the new helper is unreachable in production here
    # - and even called directly, it resolves nothing, since neither of its POSIX candidate
    # paths exists on this platform.
    Write-Case "ps resolution is POSIX-only (the Windows branch of process-tree.ps1 must not change) - nothing here applies on Windows"

    Test-Case "Resolve-PosixPs (new, POSIX-only helper) finds neither candidate on Windows" (
        $null -eq (Resolve-PosixPs)
    ) "Resolve-PosixPs returned '$(Resolve-PosixPs)' on Windows - it should never find /bin/ps or /usr/bin/ps here"

    Complete-Tests
    return
}

Write-Case "Resolve-PosixPs picks a real, existence-checked absolute path"

$resolved = Resolve-PosixPs
Test-Case "a candidate was found" (-not [string]::IsNullOrEmpty($resolved)) "Resolve-PosixPs returned nothing - no known ps candidate exists on this host"
Test-Case "the resolved path is one of the known absolute candidates" (
    @("/bin/ps", "/usr/bin/ps") -contains $resolved
) "resolved to '$resolved', not one of the documented candidates"
Test-Case "the resolved path actually exists on disk" (Test-Path -LiteralPath $resolved -PathType Leaf) "Resolve-PosixPs returned '$resolved' but Test-Path disagrees"

Write-Case "regression: a ps shim placed ahead of the real one on PATH is never used"

$script:ShimDir = Join-Path $script:LockRoot "proc-ps-shim"
New-Item -ItemType Directory -Force -Path $script:ShimDir | Out-Null

# The fake prints exactly one line with an unmistakable sentinel pid/ppid pair. If
# Get-ProcessParentPairsPosix ever resolved `ps` through PATH again, the result would be
# exactly this one pair and nothing else - a real machine's process table never looks like this
# (single digit-free pair, tiny count).
New-TestShimFile -Directory $script:ShimDir -Name "ps" -BatchBody @"
@echo off
echo 999999 1
"@ -ShBody @"
echo "999999 1"
"@ | Out-Null

$originalPath = $env:PATH
try {
    $env:PATH = "$script:ShimDir$($script:PathSep)$originalPath"

    # Sanity check first: prove the fake is actually reachable via a plain PATH lookup under
    # this exact PATH, the same way the pre-fix code looked `ps` up. If this failed, the
    # regression assertion below would pass for the wrong reason - the shim never being found
    # at all, not the fix correctly bypassing it.
    $shimOnPath = Get-Command ps -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1
    Test-Case "sanity: a plain PATH lookup for 'ps' now resolves to the planted shim, not the real one" (
        $shimOnPath -and ($shimOnPath.Source -eq (Join-Path $script:ShimDir "ps"))
    ) "PATH lookup resolved to '$($shimOnPath.Source)', expected the shim at $(Join-Path $script:ShimDir 'ps') - the shim is not actually ahead on PATH, so the regression check below would prove nothing"

    $pairs = @(Get-ProcessParentPairsPosix)

    Test-Case "the result is NOT the fake's single sentinel pair (shim was not used)" (
        -not (($pairs.Count -eq 1) -and ([int]$pairs[0][0] -eq 999999) -and ([int]$pairs[0][1] -eq 1))
    ) "got exactly the fake's output - Get-ProcessParentPairsPosix resolved ps through PATH and picked up the planted shim"

    Test-Case "the sentinel pair (999999, 1) is absent from the result" (
        (($pairs | Where-Object { [int]$_[0] -eq 999999 -and [int]$_[1] -eq 1 }) | Measure-Object).Count -eq 0
    ) "the sentinel pair was found in the result - the shim leaked into a real run"

    Test-Case "the result reflects the real process table (many pairs, not the fake's one line)" (
        $pairs.Count -gt 10
    ) "only $($pairs.Count) pairs returned - too few to be the real machine, suggests the fake (or something else broken) was used instead"
}
finally {
    $env:PATH = $originalPath
}

Complete-Tests
