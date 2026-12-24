# Scripts/verify.ps1's own call into scripts/tests/run-tests.ps1 (the "scripts/tests"
# tier) used to be a plain native invocation - `& $psExe ... *> $outFile` - with no time limit
# and no way to notice its direct child disappearing. A reviewer hit exactly that shape
# twice: run-tests.ps1 itself gone from the process list, verify.ps1 still blocked with 6-7
# seconds of CPU over ~50 minutes - indistinguishable, from outside, from a run that is merely
# slow (this project's own legitimate runs already take 17-40 minutes under load).
#
# Why the native form hangs like this - not a new mechanism, the SAME one
# scripts/tests/run-tests.ps1's own header already measured and named "mechanism 2" for its own
# nested Start-Process calls: an outer `& pwsh -File L2.ps1 *> $out` blocks on inherited stdout/
# stderr handles all the way down the process tree, not merely on L2 itself - reproduced there
# with L2 already exited while a grandchild L3 (started by L2, no different structurally from a
# throwaway helper process) still held an inherited handle open. verify.ps1's own call into
# run-tests.ps1 is exactly one more level of the same shape, one layer up from where run-tests.ps1
# already fixed it for ITS OWN children.
#
# The fix is the same one run-tests.ps1 already applies to its own child processes:
# Start-Process -PassThru (never `&`, never -Wait - see run-tests.ps1's own header for why -Wait
# separately fails by waiting on the whole descendant tree) plus Process.WaitForExit(), which
# waits only on the ONE process actually launched. Wrapped here in a poll loop so this file can
# also enforce AC-1 (an overall time budget - exceeding it kills the whole process
# tree and reports a loud, specific failure, never silence) without touching run-tests.ps1 itself
# (a concurrent worker session owned that file at the time). AC-2 (the child vanishing must not cause an infinite wait)
# needs no extra branch here at all - see Invoke-InfraTestsWatchdog's own header below for why.
#
# Dot-sources scripts/lib/process-tree.ps1 for Stop-ProcessTreeHard (split out
# of proc.ps1, the process-tree domain's cohesive home now): a timed-out or vanished-child run
# can still have live grandchildren (a nested run-tests.ps1 -Parallel child) that
# nothing else is left to stop once this function gives up waiting - the same tree-kill primitive
# scripts/serve.ps1 and the test harness already rely on, not a new mechanism.
. (Join-Path $PSScriptRoot "process-tree.ps1")
. (Join-Path $PSScriptRoot "verify-coverage.ps1")

# Only progress is relayed; the buffered output remains the sole coverage/exit-code input.
# Keep incomplete lines until the next poll, and a fixed prefix prevents child output from
# becoming a coverage line or an Actions workflow command.
function Write-InfraTestsLiveProgress {
    param([IO.StreamReader]$Reader, $State)
    $parts = ($State.Pending + $Reader.ReadToEnd()) -split "`n"
    $State.Pending = $parts[-1]
    for ($i = 0; $i -lt $parts.Count - 1; $i++) {
        $line = Protect-UntrustedOutputLine -Line $parts[$i]
        if ($line -match '^(\[verify-progress\] |== [\w.-]+\.tests\.ps1$)') {
            Write-Host "[infra-live] $line"
        }
    }
    # A broken child writing an unbounded unterminated line must not grow the observer.
    if ($State.Pending.Length -gt 4096) { $State.Pending = $State.Pending.Substring($State.Pending.Length - 4096) }
}

# Runs $ScriptPath under $PsExe as a plain PowerShell -File child, watched for AC-1's hard
# wall-clock ceiling. Returns a [pscustomobject] rather than throwing on timeout - the CALLER
# (scripts/verify.ps1) is the one that knows how to fold a watchdog failure into its own coverage
# report and Invoke-Step convention; this function's only job is to observe and, on timeout, make
# sure nothing keeps running afterward.
#
# AC-2 ("the child vanishing is noticed and produces an explicit error, not an infinite wait")
# needs no separate detection branch here, by construction rather than by an extra check: the
# whole point of Process.WaitForExit() over the old native `& ... *>` capture is that it waits
# ONLY on the process it launched, never on an inherited handle held open by some descendant
# further down the tree (run-tests.ps1's own header calls this "mechanism 2" - see this file's
# own header above). A child that exits for ANY reason - a normal finish, a crash, or being
# killed by something else entirely - makes WaitForExit() return immediately; there is no
# OS-level state where the process is gone from Get-Process yet WaitForExit() still blocks, so a
# dedicated check for that contradiction has nothing real to detect. Verified by direct
# reproduction, not left as reasoning (scripts/tests/infra-tests-watchdog.tests.ps1's own AC-2
# case): externally force-killing the watched child mid-run is picked up within about a second,
# vastly faster than any realistic AC-1 budget, and surfaces through the plain ExitCode path
# below - exactly "noticed" + "explicit error" + "fast", with nothing further to add. What
# reaches scripts/verify.ps1 in that case is a killed process's own exit code (never 0), which
# the EXISTING ground-truth parsing already reports as an incomplete run (no genuine execution
# line was ever printed) - the same path a plain mid-tier crash already took before this issue.
function Invoke-InfraTestsWatchdog {
    param(
        [Parameter(Mandatory = $true)][string]$PsExe,
        [Parameter(Mandatory = $true)][string]$ScriptPath,
        [Parameter(Mandatory = $true)][string]$OutFile,
        [Parameter(Mandatory = $true)][string]$ErrFile,
        [string[]]$ScriptArgs = @(),

        # 3600s (60 minutes) default: comfortably above the 40-minute worst case this repo has
        # actually observed under load - AC-5 asks explicitly that this limit not
        # false-positive on a legitimate busy-day run, and a limit that does that is worse than
        # having none at all (AC-5: a limit that trips on a legitimate busy day
        # gets disabled the first time that happens, which is worse than no limit). Callers
        # needing a short budget for a test (this file's own regression coverage) pass it
        # explicitly rather than relying on this default.
        [int]$TimeoutSeconds = 3600,

        # How often the poll loop re-checks the timeout. 5s by default: fine-grained enough to
        # keep the overhead negligible against a 3600s AC-1 budget, coarse enough not to spin.
        [double]$PollIntervalSeconds = 5,

        # Outer verify opts in: file start/finish diagnostics must survive a step cancellation.
        # Per-file watchdogs leave this off, avoiding duplicate relays from nested runs.
        [switch]$ForwardProgress,

        # Optional foreground maintenance callback. It runs after each bounded WaitForExit
        # interval, so callers can renew a lease without starting a background loop or adding a
        # second timer. Returning literal $false fences the protected child: the watchdog kills
        # its whole tree before another owner can take over the resource. Other output is
        # ignored so ordinary maintenance callbacks can report diagnostics normally.
        [scriptblock]$OnPoll
    )

    $argList = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $ScriptPath) + $ScriptArgs
    $sw = [System.Diagnostics.Stopwatch]::StartNew()

    # -NoNewWindow -PassThru -RedirectStandardOutput/-RedirectStandardError, NOT `&` and NOT
    # -Wait: the identical shape (and the identical reasoning) as run-tests.ps1's own two loops -
    # see that file's own header comment above its `Start-Process` calls for the full mechanism-1/
    # mechanism-2 reproduction this mirrors one process-tree level up.
    $proc = Start-Process -FilePath $PsExe -ArgumentList $argList `
        -NoNewWindow -PassThru -RedirectStandardOutput $OutFile -RedirectStandardError $ErrFile

    $timedOut = $false
    $stoppedByPoll = $false
    $pollMs = [int]([math]::Max(200, $PollIntervalSeconds * 1000))

    $progressReader = $null
    $progressState = [pscustomobject]@{ Pending = '' }
    try {
        if ($ForwardProgress) {
            $stream = [IO.File]::Open($OutFile, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete)
            $progressReader = [IO.StreamReader]::new($stream, [Text.Encoding]::UTF8)
        }
        while ($true) {
            $exited = $proc.WaitForExit($pollMs)
            if ($progressReader) { Write-InfraTestsLiveProgress -Reader $progressReader -State $progressState }
            if ($exited) { break }

            if ($OnPoll) {
                $pollResult = @(& $OnPoll)
                # `-contains $false` compares each element via `-eq`, which converts the
                # RIGHT operand ($false) to the type of the LEFT operand (the element) rather than the
                # reverse - an element that is an int/string/etc, not a [bool], still gets compared as
                # if it were one. A callback whose output happens to include a literal 0 (an
                # accidentally-unsuppressed exit code, a counter, ...) would satisfy `0 -eq $false`
                # (0 -> $false under that conversion) and trip fencing on a callback that never
                # actually asked for it. Only an element that IS a [bool] and is $false counts -
                # ordinary diagnostic output of any other type is never mistaken for the fencing
                # signal, no matter what value it happens to hold.
                $fenceRequested = @($pollResult | Where-Object { $_ -is [bool] -and $_ -eq $false })
                if ($fenceRequested.Count -gt 0) {
                    $stoppedByPoll = $true
                    break
                }
            }

            if ($sw.Elapsed.TotalSeconds -ge $TimeoutSeconds) {
                $timedOut = $true
                break
            }
        }
    }
    finally { if ($progressReader) { $progressReader.Dispose() } }

    $exitCode = -1
    if (-not $timedOut -and -not $stoppedByPoll) {
        # PowerShell 5.1 can leave the Process wrapper's ExitCode stale after WaitForExit -
        # refresh before reading it (same fix already applied throughout run-tests.ps1).
        # Covers every real exit, AC-2's included (see this function's own header): a normal
        # finish, a crash, or the child being killed by something else entirely all reach here
        # with a real, non-fabricated exit code, never the -1 sentinel below.
        $proc.Refresh()
        $exitCode = [int]$proc.ExitCode
    }
    else {
        # AC-3's own concern applied here directly: a timed-out run can still have live
        # descendants (a nested run-tests.ps1 -Parallel child) - nothing
        # else is left to stop them once this loop gives up waiting on the top process.
        try { Stop-ProcessTreeHard $proc.Id } catch { }
        # Reap it (the same zombie race already fixed in
        # scripts/tests/_harness.ps1's Wait-ChildBounded, applied here to this production
        # function): Stop-ProcessTreeHard sends SIGKILL and returns immediately, but on the
        # self-hosted Linux runner a SIGKILLed process sits as a zombie until its parent - this
        # .NET process, via $proc - collects the exit status via WaitForExit()/Refresh(). Until
        # then, Get-Process/`ps` still report the zombie as present, which makes a caller's own
        # "the killed child no longer exists" assertion race against reaping instead of against
        # the actual kill (scripts/tests/infra-tests-watchdog.tests.ps1's own AC-3 case).
        # WaitForExit() with no further timeout risk here: Stop-ProcessTreeHard just above
        # already delivered SIGKILL, so this only waits out the kernel's own reap latency, never
        # the caller's real run budget.
        try { $proc.WaitForExit(10000) | Out-Null } catch { }
    }

    [pscustomobject]@{
        ExitCode       = $exitCode
        TimedOut       = $timedOut
        StoppedByPoll  = $stoppedByPoll
        ElapsedSeconds = [math]::Round($sw.Elapsed.TotalSeconds, 2)
        ChildPid       = $proc.Id
    }
}
