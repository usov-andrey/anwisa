# Scripts/tests/run-tests.ps1 launches every child via
# `Start-Process ... -RedirectStandardOutput/-RedirectStandardError` and waits only on the
# DIRECT child's own `.WaitForExit()` (not `-Wait`, which would instead block on the whole
# descendant tree - see run-tests.ps1's own header). That means the redirect temp file can
# still be held open by a detached grandchild for a short window after the direct child has
# already exited - a bare `Remove-Item -ErrorAction SilentlyContinue` used to swallow the
# resulting `IOException` without a trace, leaking a locked file in %TEMP% for as long as that
# grandchild kept running (reproduced directly in the issue's own body). This proves
# scripts/lib/redirect-temp-cleanup.ps1's Remove-RedirectTempFile actually behaves as the fix
# claims, by direct mutation (the precedent this file's neighbors set) rather
# than by reading its source: an unlocked file is removed immediately (the AC-4-style control),
# a file locked for a duration SHORTER than the retry budget is still removed (the actual fix -
# proves the retry, not just the control), and, on Windows, a file locked LONGER than the
# budget is reported as a clean, non-throwing failure (proves this never crashes the caller,
# matching AC-2's own "never an infinite wait or a silent throw" shape for its neighbor issue).
#
# Platform split (found on CI, review round 2 - the self-hosted Linux runner reddened 3 of 12
# assertions, each an immediate elapsed=4.9ms pass where a slow give-up was expected): the
# locking mechanism both Cases 2 and 3 below build on (`FileShare::None`) only blocks
# `Remove-Item` on Windows, where NTFS enforces share-mode locking at the handle level. POSIX
# `unlink()` removes a directory entry regardless of any open file descriptor elsewhere -
# there is no OS-level way for an unprivileged process to make a file genuinely undeletable by
# another process the way NTFS does. Each case below asserts the honest, platform-correct
# outcome on both sides rather than skipping non-Windows outright (skill dev-process 1.4: "a
# failed/missing check is a failure, not a skip" - an assertion that always passes regardless
# of the code under test would be exactly that gap in a different shape). See each case's own
# header comment for the specific split.
. "$PSScriptRoot\_harness.ps1"
. (Join-Path (Split-Path $PSScriptRoot -Parent) "lib\redirect-temp-cleanup.ps1")
. (Join-Path (Split-Path $PSScriptRoot -Parent) "lib\platform.ps1")

# Opens $Path exclusively (FileShare::None - no other handle, including Remove-Item, can touch
# it while this stays open) in a background job, signals $ReadyFlag once the lock is actually
# held, then keeps it open for $HoldMilliseconds before closing. Returns the job so the caller
# can wait on it and read any error.
function Start-FileLockJob([string]$Path, [string]$ReadyFlag, [int]$HoldMilliseconds) {
    return Start-Job -ScriptBlock {
        param($Path, $ReadyFlag, $HoldMilliseconds)
        $stream = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
        try {
            [System.IO.File]::WriteAllText($ReadyFlag, "locked")
            Start-Sleep -Milliseconds $HoldMilliseconds
        }
        finally {
            $stream.Close()
        }
    } -ArgumentList $Path, $ReadyFlag, $HoldMilliseconds
}

# ---------------------------------------------------------------------------------------
# Case 1 (control): an unlocked file - proves this is transparent on the ordinary, overwhelming
# majority path every real run-tests.ps1 pass actually takes (no descendant holding the handle
# at all), not just on the retry/failure paths below.
# ---------------------------------------------------------------------------------------
Write-Case "Redirect cleanup control: an unlocked file is removed immediately, no retry needed"

$path1 = [System.IO.Path]::GetTempFileName()
try {
    $sw1 = [System.Diagnostics.Stopwatch]::StartNew()
    $ok1 = Remove-RedirectTempFile -Path $path1
    $sw1.Stop()

    Test-Case "reports success" $ok1 "got $ok1"
    Test-Case "the file is actually gone" (-not (Test-Path -LiteralPath $path1)) "still exists"
    Test-Case "no retry delay paid on the unlocked path" ($sw1.Elapsed.TotalMilliseconds -lt 500) "took $($sw1.Elapsed.TotalMilliseconds)ms"
}
finally {
    Remove-Item -LiteralPath $path1 -ErrorAction SilentlyContinue
}

# ---------------------------------------------------------------------------------------
# Case 2 (the actual fix): a file locked by another process for a duration SHORTER than the
# retry budget - the exact shape described above (a grandchild that still holds the
# inherited handle for a little while after the direct child it belonged to has already
# exited). Proves the retry itself, not just that this function exists.
#
# Platform split (found on CI, review round 2 - the self-hosted Linux runner reddened here
# with elapsed=4.9ms, an immediate pass, not a slow one): `FileShare::None` only makes
# `Remove-Item`/`File.Delete` THROW on Windows, where NTFS enforces share-mode locking at the
# handle level. POSIX has no such thing - `unlink()` removes the directory entry regardless of
# any open file descriptor elsewhere (the inode's storage is reclaimed once every descriptor
# closes, but the NAME is gone immediately, which is exactly what a caller checking
# `Test-Path`/directory listings observes). So on Linux this job's own exclusive lock never
# blocks removal at all - `Remove-RedirectTempFile` succeeds on its very first attempt,
# correctly, with no retry needed or possible. This is not a weaker guarantee: the %TEMP% leak
# this fixes is itself an NTFS share-mode phenomenon (`run-tests.ps1`'s own header,
# "mechanism 2") that this exact scenario cannot reproduce on Linux in the first place - the
# retry-cycle assertion only has something real to prove where the underlying OS can actually
# produce a locked-and-undeletable file.
# ---------------------------------------------------------------------------------------
Write-Case "Redirect cleanup AC: a file locked briefly by another process is still removed, via retry"

$path2 = [System.IO.Path]::GetTempFileName()
$readyFlag2 = Join-Path ([System.IO.Path]::GetTempPath()) "rfg-redirect-cleanup-ready-$([guid]::NewGuid().ToString('N')).txt"
$job2 = $null
try {
    $job2 = Start-FileLockJob -Path $path2 -ReadyFlag $readyFlag2 -HoldMilliseconds 300
    $locked2 = Wait-Condition { Test-Path -LiteralPath $readyFlag2 } -timeoutSeconds 30 -intervalMs 50
    Test-Case "the lock job actually took the exclusive handle before this case proceeds" $locked2 "ready flag never appeared"

    $sw2 = [System.Diagnostics.Stopwatch]::StartNew()
    $ok2 = Remove-RedirectTempFile -Path $path2
    $sw2.Stop()

    Test-Case "reports success once the lock is released" $ok2 "got $ok2"
    Test-Case "the file is actually gone" (-not (Test-Path -LiteralPath $path2)) "still exists"
    if (Test-IsWindowsPlatform) {
        Test-Case "took at least one retry cycle (proves the retry ran, not a lucky immediate pass)" ($sw2.Elapsed.TotalMilliseconds -ge 50) "took $($sw2.Elapsed.TotalMilliseconds)ms"
    }
    else {
        # POSIX unlink is unconditional (see header comment above) - the removal is expected to
        # succeed on the FIRST attempt here, not after a retry. A generous 2s bound, not a tight
        # one: this is a sanity check against a future regression that made the success path
        # sleep for some unrelated reason, not a precise timing assertion - the exact flavor of
        # tight timing threshold that broke this file on CI once already (review round 2, a
        # >=50ms Windows-shaped bound applied where no wait was possible at all). The structural
        # checks just above (success + file gone) already carry this case's real assertion.
        Test-Case "succeeded well within one retry cycle's worth of time - POSIX unlink does not block on another process's open handle" ($sw2.Elapsed.TotalMilliseconds -lt 2000) "took $($sw2.Elapsed.TotalMilliseconds)ms"
    }
}
finally {
    if ($job2) { Wait-Job -Job $job2 -Timeout 15 | Out-Null; Remove-Job -Job $job2 -Force -ErrorAction SilentlyContinue }
    Remove-Item -LiteralPath $readyFlag2 -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $path2 -ErrorAction SilentlyContinue
}

# ---------------------------------------------------------------------------------------
# Case 3: a file locked LONGER than the (deliberately shortened, for test speed) retry budget -
# on Windows, proves giving up is a clean, reported $false, never a thrown exception that would
# take down the caller (run-tests.ps1's own $ErrorActionPreference = "Stop" would otherwise turn
# a locked temp file into a whole-tier crash, exactly the regression this guards against).
#
# Platform split, same underlying reason as Case 2 above (found on CI, review round 2: the
# Linux runner reddened all three assertions below, elapsed=4.9ms - an immediate, correct
# success, not the slow give-up this case was written to expect). `FileShare::None` never
# blocks `Remove-Item` on POSIX, so this scenario's own Windows premise - a file that STAYS
# locked, undeletable, for the whole retry budget - cannot be produced there at all: the job's
# lock is irrelevant, and `Remove-RedirectTempFile` correctly succeeds on its first attempt
# regardless of -MaxAttempts/-InitialDelayMilliseconds. Rather than skip (skill dev-process
# 1.4's "a failed/missing check is a failure, not a skip" - a skip that asserts nothing is the
# same class of gap as a check nobody runs), the non-Windows branch asserts the platform's own
# honest, opposite-shaped outcome: no throw, a true success, and the file actually gone - still
# real coverage of the shortened -MaxAttempts/-InitialDelayMilliseconds parameters and of "never
# throws" (trivially true here, but still asserted rather than assumed), even though the
# "gives up after exhausting retries" branch itself has nothing to exercise on this platform.
# ---------------------------------------------------------------------------------------
Write-Case "Redirect cleanup: a file locked past the retry budget is reported false, never thrown"

$path3 = [System.IO.Path]::GetTempFileName()
$readyFlag3 = Join-Path ([System.IO.Path]::GetTempPath()) "rfg-redirect-cleanup-ready-$([guid]::NewGuid().ToString('N')).txt"
$job3 = $null
try {
    $job3 = Start-FileLockJob -Path $path3 -ReadyFlag $readyFlag3 -HoldMilliseconds 3000
    $locked3 = Wait-Condition { Test-Path -LiteralPath $readyFlag3 } -timeoutSeconds 30 -intervalMs 50
    Test-Case "the lock job actually took the exclusive handle before this case proceeds" $locked3 "ready flag never appeared"

    $threw3 = $false
    $ok3 = $true
    try {
        # A short budget on purpose (well under the 3000ms hold above) - this case is about
        # "gives up cleanly" on Windows, not about waiting out a real lock, so it stays fast.
        $ok3 = Remove-RedirectTempFile -Path $path3 -MaxAttempts 3 -InitialDelayMilliseconds 20
    }
    catch {
        $threw3 = $true
    }

    Test-Case "never throws" (-not $threw3) "threw an exception"
    if (Test-IsWindowsPlatform) {
        Test-Case "reports failure honestly rather than a false success" (-not $ok3) "got $ok3"
        Test-Case "the file is still there (nothing silently lost track of it)" (Test-Path -LiteralPath $path3) "file unexpectedly gone"
    }
    else {
        # POSIX unlink is unconditional (see header comment above): there is no lock this
        # platform's own Remove-Item respects, so the honest outcome here is success, not the
        # Windows case's "gave up" - asserting the Windows-shaped failure here would fail for a
        # reason that has nothing to do with a real regression (exactly what happened on CI).
        Test-Case "succeeded on the first attempt - POSIX unlink does not block on another process's open handle" $ok3 "got $ok3"
        Test-Case "the file is actually gone" (-not (Test-Path -LiteralPath $path3)) "still exists"
    }
}
finally {
    if ($job3) { Wait-Job -Job $job3 -Timeout 15 | Out-Null; Remove-Job -Job $job3 -Force -ErrorAction SilentlyContinue }
    Remove-Item -LiteralPath $readyFlag3 -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $path3 -ErrorAction SilentlyContinue
}

# ---------------------------------------------------------------------------------------
# Case 4: a path that does not exist at all - a caller should never be told removal "failed"
# for a file that was never there (or already removed by something else) to begin with.
# ---------------------------------------------------------------------------------------
Write-Case "Redirect cleanup: a already-missing path is reported success, not failure"

$path4 = Join-Path ([System.IO.Path]::GetTempPath()) "rfg-redirect-cleanup-missing-$([guid]::NewGuid().ToString('N')).txt"
$ok4 = Remove-RedirectTempFile -Path $path4
Test-Case "a missing path is not a failure" $ok4 "got $ok4"

Complete-Tests
