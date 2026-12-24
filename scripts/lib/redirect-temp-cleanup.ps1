# Scripts/tests/run-tests.ps1 launches every *.tests.ps1 CHILD via
# `Start-Process -NoNewWindow -PassThru -RedirectStandardOutput/-RedirectStandardError`, never
# `-Wait` (see run-tests.ps1's own header, "mechanism 1"/"mechanism 2"). `.WaitForExit()` on the
# returned Process object - the deliberate replacement for `-Wait` - returns the instant the
# DIRECT child exits, which is exactly its point: it does not block on the whole descendant tree.
# But that is also exactly why it does not guarantee the redirect temp file is free to delete the
# moment it returns - a detached grandchild the direct child spawned (an orphaned helper process that
# inherited the same STD_OUTPUT_HANDLE/STD_ERROR_HANDLE, or any other descendant that outlives its
# parent) can still hold that inherited handle open. `Remove-Item -ErrorAction SilentlyContinue`
# on that path used to throw `IOException` ("used by another process") and swallow it without a
# trace - reproduced directly (see this issue's own body): both temp files survived, unremoved,
# for as long as the grandchild kept running. Nothing else in this repo sweeps that class of
# leftover either - scripts/lib/scratch-sweep.ps1 only ever recognizes its own "anwisa-out-*"-prefixed
# scratch, never a plain `[System.IO.Path]::GetTempFileName()` name (`tmpXXXX.tmp`), which is what
# these redirect files are named - so a locked one stayed in %TEMP% indefinitely, not merely until
# the next sweep pass.
#
# Scope, narrowed on review: the SAME mechanism also reaches one
# process-tree level up, where scripts/lib/infra-tests-watchdog.ps1 launches run-tests.ps1 itself
# (scripts/verify.ps1's own infra-tests step) - that call site still does the bare
# `Remove-Item -ErrorAction SilentlyContinue` pair this file replaces here, reproduced red by the
# reviewer against this PR's own head. NOT fixed in this PR: scripts/verify.ps1 is currently held
# by an open PR touching the exact same lines this fix would need to change (its own
# `[scratch-sweep]` Write-Host, immediately above the two Remove-Item calls) - editing it here
# would create the file-ownership overlap docs/roles/worker.md's Step 2 exists to avoid, for a
# fix that has nothing to do with that PR's own change. Tracked separately, with the reviewer's
# own reproduction cited.
#
# Fix (this PR's own scope: run-tests.ps1's CHILD level only): retry with a short backoff before
# giving up - the window this needs to cover is the gap between a caller's own scratch sweep
# (run-tests.ps1's $RemoveChildTestScratch)
# actually issuing that kill and the OS actually releasing the handle, not an unbounded wait for
# an arbitrary process's own natural lifetime. A caller that still cannot remove the file after
# every retry gets a clear `$false` back, never a swallowed exception - loud, not silent, matching
# skill dev-process 1.4's "a failed/missing check is a failure, not a skip" applied to a leaked
# file instead of a missing tool. This function never throws: a genuinely stuck file is a leak to
# report, not a reason to fail the whole test tier (the tier's own pass/fail already comes from
# each child's real exit code, never from this).
function Remove-RedirectTempFile {
    param(
        [Parameter(Mandatory = $true)][string]$Path,

        # 5 attempts, doubling from 50ms: only the FIRST 4 failures sleep (the 5th, once
        # $attempt reaches $MaxAttempts, returns $false immediately with no further sleep) - so
        # the worst-case sleep is 50+100+200+400 = 750ms, not a 5-term sum (first-round
        # review finding: an earlier version of this comment claimed ~1.55s, which double-counts a
        # sleep after the attempt that never sleeps; the reviewer's own end-to-end measurement
        # against a permanently-locked file, 952ms, matches 750ms of sleep plus the five
        # Remove-Item/Test-Path calls' own overhead, not the wrong 1.55s figure). Comfortably
        # above the OS-level handle-release latency this is meant to cover (a kill-then-release
        # gap, not a real workload), while staying small enough that even a full-tier run paying
        # it on every locked file (the rare case, not the common one) does not meaningfully add
        # to the 17-40 minute worst case already measured for this tier.
        [int]$MaxAttempts = 5,
        [int]$InitialDelayMilliseconds = 50
    )

    if (-not (Test-Path -LiteralPath $Path)) {
        # Nothing to remove - not a failure. A caller that already had this file removed out from
        # under it (or never created it) should not be told the removal "failed".
        return $true
    }

    $delayMs = $InitialDelayMilliseconds
    for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
        try {
            Remove-Item -LiteralPath $Path -Force -ErrorAction Stop
            return $true
        }
        catch {
            if ($attempt -ge $MaxAttempts) {
                return $false
            }
            Start-Sleep -Milliseconds $delayMs
            $delayMs *= 2
        }
    }

    # Unreachable (the loop above always returns), kept only so a future edit that changes the
    # loop shape fails loudly (a missing return) rather than falling through to an implicit $null.
    return $false
}
