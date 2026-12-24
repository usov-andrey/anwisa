# Runs all infrastructure checks. Called from scripts/verify.ps1, and therefore from CI too
# (and from any local run of verify.ps1, whether direct or through
# scripts/verify-incremental.ps1).
#
# Project rule: a check that proved new code works lives here, not in a session's scratch
# notes. Scratch notes disappear along with the session, and the next agent is forced to take
# it on faith - exactly what a fresh-context review does not allow.
#
# Each file runs as a separate process: the concurrency checks juggle processes and
# environment variables, and those cannot be shared with a neighboring file. Running several
# of those processes concurrently does not weaken that isolation - each
# file's process is exactly as isolated from its neighbor as it always was, whether that
# neighbor starts before, after, or (now) alongside it.
#
# -OnlyFiles: restricts the run to exactly the named *.tests.ps1 files
# (bare file names, e.g. "verify-scope.tests.ps1"), computed by the caller from
# scripts/lib/incremental-selection.ps1. Off by default (full tier, current behavior
# unchanged) - the same opt-in-only shape as verify.ps1's own -SkipInfraTests,
# so a plain `run-tests.ps1` call from anyone who has not proven a narrower scope keeps
# running everything, exactly as before this parameter existed.
#
# Also readable from $env:ANWISA_VERIFY_ONLY_FILES (newline-separated), used ONLY when -OnlyFiles
# itself is empty. Why both exist: verified by direct reproduction that a [string[]] argument
# handed to a SEPARATE process via `& $psExe -File ... -Param $array` silently keeps only the
# array's FIRST element on this pwsh build (7.6.5.0) - the rest leak into the child's own
# $args as unbound extras, no error, no warning. verify.ps1 calls this file exactly that way
# (a fresh pwsh process per infra-tests run), so it sets the environment variable instead; a
# same-process caller (a test file calling this script directly, or a future in-process
# caller) still gets a normal, correctly-bound [string[]] via -OnlyFiles - that path was
# verified to bind all elements correctly, the process boundary is what breaks it.
#
# -FileTimeoutSeconds: the SEQUENTIAL branch's own per-file wait - both the
# wide-file pre-pass and the plain one-at-a-time fallback loop, which share
# $RunFilesSequentially below - used to be a bare Process.WaitForExit() with no timeout at all.
# A review finding (N4) flagged this directly: a hung nested *.tests.ps1 child (the
# same "mechanism 2" handle-inheritance hang scripts/tests/run-tests-crash-cleanup.tests.ps1's
# own Cases 1/2 already reproduce, and the outer watchdog already fixed one process-tree level up, at
# verify.ps1's own call into this whole script) blocks this loop, and by extension whichever
# tier of verify.ps1 invoked it, forever - and, unlike that outer fix, this hang is reachable
# even when run-tests.ps1 is invoked directly (by hand, or via verify-incremental.ps1) with no
# outer watchdog wrapping it at all. Fixed by reusing that watchdog's own primitive,
# scripts/lib/infra-tests-watchdog.ps1's Invoke-InfraTestsWatchdog, one process-tree level down
# from where it already runs - same Start-Process -PassThru + polled WaitForExit(timeout) shape,
# same Stop-ProcessTreeHard cleanup on expiry, not a second mechanism to keep in sync by hand.
# Default 3600s (60 minutes): reuses the outer watchdog's own already-vetted per-tier default (see that
# file's own header for why - AC-5's "a limit that trips on a legitimate busy day is worse than
# no limit" applies here without a new measurement, since a single file's own worst case is a
# strict subset of the whole tier's already-measured 17-40-minute worst case) rather
# than inventing an unverified tighter number.
# The PARALLEL branch uses the same bound, capped at 1800s (scripts/lib/
# infra-test-timeout-policy.ps1): a hung file there used to hold the whole tier until verify.ps1's
# 3600s watchdog, with nothing naming it.
#
# -MaxParallel: this tier alone was
# 1324s of a 1393s green Actions run (32641324582) - 95% of the whole
# verify.ps1 circle, spread across ~60 files that already each pay for their own process.
# Nothing here narrows WHAT runs (AC-5: the file list and every file's own assertions are
# untouched) - only how many of those already-separate processes are in flight at once.
#
# The default no longer hands out one slot per logical core (capped at 8) directly - a live
# measurement found that promise false. This throttle only ever counted *.tests.ps1 FILES; it had no
# way to know that 40 of the 81 files here (measured LIVE - each candidate run alone, its own
# descendants counted, not grepped for the construct's presence in source text)
# drive the script they test through a SECOND, nested child process of their own
# (Start-Child in _harness.ps1, or an inline "& $psExe -File ...") and block on it. A file that
# has reached that call holds two live OS processes, not the one this throttle counted - a live
# snapshot of a real pass on the anwisa CI host (4 vCPU) caught 3 of the 4 concurrently-running
# files inside that nested call at the same instant: 7 pwsh.exe processes contending for 4
# cores, `uptime` load average 12.70, not the 4 this throttle promised. scripts/lib/test-throttle.ps1's
# Get-TestThrottleDefault (that file's own header carries the full measurement, and why a
# shared cross-process lock around every nested spawn was rejected instead - it would have
# serialized the handful of files that spawn more than one child ON PURPOSE to test real
# concurrency, trading this defect for a correctness regression in several other files)
# reserves half of the old per-core default for those nested children.
#
# What that buys, live-verified against the real process tree rather than derived from the
# formula's own arithmetic (see scripts/lib/test-throttle.ps1's own header for the exact
# technique and why it is recorded there rather than kept as a permanent automated case): for
# the ORDINARY case - a file with at most one live nested child, the great majority of the 40
# above - peak OS concurrency stays at, or one process above, the OLD default. It does NOT buy a bound on the (at least two)
# files that spawn several concurrent children on their own account, independent of this or
# any top-level throttle value - live-measured peaks of 29-30 and 20-21 descendant processes
# from a SINGLE throttle slot. That gap (no top-level slot
# count, however small, can bound a file whose own fan-out lives inside its own process tree)
# is fixed below, not by a smaller constant here - the two wide files are pulled out of this
# throttled batch entirely and run in their own sequential pre-pass (see $script:WideFileNames further
# down), so this formula never has to account for them; it still only reserves headroom for
# the ordinary one-nested-child case. Reserving headroom here narrows the ordinary case's
# ceiling; it does not, and by construction cannot, remove the wide files' own uncapped
# fan-out - the pre-pass below removes the SUM with a concurrent neighbor, not the fan-out
# itself. Unbounded parallelism was
# already rejected before this fix (profiling when the parallel branch shipped stopped showing
# further wall-time improvement past 8, and the fixture files that open real TCP listeners
# already pick their port via Get-FreePort, not a fixed number, so concurrent runs cannot
# collide on a port) - this fix narrows that same ceiling further for the ordinary case, it
# does not remove it and does not extend to the wide-file case above. An explicit -MaxParallel
# from the caller (none today - verify.ps1 always calls this with the default) bypasses this
# formula entirely, same as before. Requires
# PowerShell 7 (`ForEach-Object -Parallel`); this repo already requires pwsh 7 for at least
# one verify.ps1 step (ps1-bom-check.ps1) and CI already invokes the whole run via
# `pwsh` (.github/workflows/verify.yml). On an engine below 7 (e.g. a caller still on Windows
# PowerShell 5.1) this falls back to the original
# sequential loop - not a skip, not a narrowing, just no speedup on that host; the check set
# and its verdict stay identical either way.
# -TestsRoot: where to discover *.tests.ps1 files from - defaults to this
# script's own directory (unchanged behavior for every caller that does not pass it, verify.ps1
# included). Exists so a test file that exercises THIS script's own file-discovery/sequencing
# logic (scripts/tests/run-tests-wide-file-sequencing.tests.ps1) can point it at a small,
# checked-in fixture directory instead of the real scripts/tests/ - cheap stub files there carry
# the exact same NAMES as the two real wide files in $script:WideFileNames further down, so the
# wide-file pre-pass, its marker lines, and the ordinary-batch file count all take the identical
# code path they always did; only the two genuinely expensive real files stop being executed a
# second time per verify run just to observe those markers. $PSScriptRoot itself (used below for
# dot-sourcing this script's own lib dependencies) is untouched by this parameter - those live
# next to the real run-tests.ps1 regardless of which directory is being scanned for test files.
param(
    [string[]]$OnlyFiles = @(),
    [int]$MaxParallel = 0,
    # Unlike -MaxParallel above (where 0 means "auto"), 0 or a
    # negative value here has no such meaning - Invoke-InfraTestsWatchdog force-kills at the
    # very first poll (measured: a healthy 8s file reported as timed-out and failed with
    # -FileTimeoutSeconds 0). [ValidateRange] rejects both at bind time instead of silently
    # producing that false failure.
    [ValidateRange(1, [int]::MaxValue)]
    [int]$FileTimeoutSeconds = 3600,
    # WHY the selection below is a subset, for the coverage line only - it does
    # not change which files run (that is entirely -OnlyFiles' job) and is ignored when -OnlyFiles
    # is empty. `narrowed` = a diff-derived subset (scripts/verify-incremental.ps1,
    # Get-VerifyAutoScope); `tiered` = the `pr` layer of scripts/test-layers.json, the same set on
    # every pull request. This process cannot tell the two apart by looking at its own file list,
    # and the distinction is the whole contract docs/roles/reviewer.md rules on, so the caller
    # that made the decision states it. Also readable from $env:ANWISA_VERIFY_SELECTION_MODE for the
    # same reason -OnlyFiles is (scripts/verify.ps1 spawns this file with -File, see below).
    [ValidateSet("narrowed", "tiered")]
    [string]$SelectionMode = "narrowed",
    [string]$TestsRoot = $PSScriptRoot
)

$ErrorActionPreference = "Stop"

# A test run started inside a worker session inherits that session's own ANWISA_*
# variables. Tests read them - e.g. ANWISA_GH_CALL_LOG, where a logged rate-limit answer changes
# what the code under test does - and CI has none of them. Tests are hermetic: this process (and so
# every test child) starts without the whole worker-session set. Process-local only; the caller's
# environment is untouched.
foreach ($sessionVar in @(
        'ANWISA_GH_CALL_LOG', 'ANWISA_GH_AGENT', 'ANWISA_GH_STEP', 'ANWISA_GH_PREFETCH',
        'ANWISA_RUN_ID', 'ANWISA_PR_BODY_FILE', 'ANWISA_PR_TITLE_FILE', 'ANWISA_RUN_OUTCOME_FILE', 'ANWISA_WORKER_SESSION')) {
    Remove-Item -LiteralPath "Env:$sessionVar" -ErrorAction SilentlyContinue
}

# The pure line-formatting functions this file calls below live next to
# scripts/verify.ps1's own copy of the same file, not duplicated here - see that file's own
# header for why a shared, unit-tested formatter beats two hand-written Write-Host calls that
# could drift apart.
. (Join-Path $PSScriptRoot "..\lib\verify-coverage.ps1")

# A worker who runs `run-tests.ps1 -OnlyFiles ...` directly (or
# via scripts/verify-incremental.ps1) and quotes ITS output as PR-body evidence was, before
# this, quoting a run with no head stamp at all - the same "which commit was this actually
# about" gap AC-1 already closed for the full verify.ps1 run. Same lib, same stamp shape,
# printed at this file's own tail below (Get-CurrentVerifyHeadEvidence's header carries the
# full git-invocation rationale, shared verbatim with scripts/verify.ps1).
. (Join-Path $PSScriptRoot "..\lib\verify-head-evidence.ps1")

# Computed from THIS FILE's own location, not
# $TestsRoot (a caller-overridable "where to discover *.tests.ps1 from" knob, not a promise
# about the repo root) and not $PWD (the whole bug being fixed - a worker invoking this script
# from scripts/tests, or anywhere else, must still get the real repo root git -C runs against).
# $PSScriptRoot here is scripts/tests; its grandparent is the repo root, same layout
# scripts/verify.ps1's own `$root = Split-Path -Parent $PSScriptRoot` (one level up from that
# file's own scripts/ location) relies on.
$script:runTestsRepoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)

# The same watched-Start-Process primitive the outer watchdog already uses one process-tree
# level up (verify.ps1's own call into this script) - see the -FileTimeoutSeconds comment above
# for why the SEQUENTIAL branch below needs its own copy of this bound instead of relying on
# that outer one.
. (Join-Path $PSScriptRoot "..\lib\infra-tests-watchdog.ps1")

# The nested stress fixture has a contention-safe, finite ceiling of its own so a
# stopped process tree cannot leave a full verify silent until the generic one-hour budget.
. (Join-Path $PSScriptRoot "..\lib\infra-test-timeout-policy.ps1")

# Remove-RedirectTempFile - retry-with-backoff removal for the $outFile/$errFile
# redirect temp files both branches below create, replacing a bare `Remove-Item -ErrorAction
# SilentlyContinue` that used to swallow a locked-file IOException without a trace whenever a
# detached grandchild still held the inherited handle open. See that file's own header for the
# full mechanism and why nothing else in this repo already sweeps this class of leftover.
. (Join-Path $PSScriptRoot "..\lib\redirect-temp-cleanup.ps1")

# The selection variables below are also read under their pre-3.1 names, which a
# game workflow may still set (scripts/lib/legacy-env.ps1).
. (Join-Path $PSScriptRoot "..\lib\legacy-env.ps1")

$onlyFilesEnv = Get-AnwisaEnv -Name 'ANWISA_VERIFY_ONLY_FILES'
if ($OnlyFiles.Count -eq 0 -and $onlyFilesEnv) {
    $OnlyFiles = @($onlyFilesEnv -split "`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ })
}
# Same environment channel as -OnlyFiles above, and cleared in the same place below
# for the same reason. An unrecognised value is ignored rather than fatal: this variable only
# labels a selection someone else already made, so a bad label must never be able to stop a run -
# it degrades to "narrowed", the reading that claims LESS about the run, never more.
if (-not $PSBoundParameters.ContainsKey('SelectionMode') -and (Get-AnwisaEnv -Name 'ANWISA_VERIFY_SELECTION_MODE') -eq 'tiered') {
    $SelectionMode = 'tiered'
}

# Once read into $OnlyFiles above, this process no longer needs the environment
# variable itself - but every *.tests.ps1 file below runs as its own CHILD process (top of this
# file's own header), and a child inherits its parent's environment by default unless something
# clears it first. Left set, any test file (malicious, or merely careless - e.g. one that only
# misbehaves under CI load) could read $env:ANWISA_VERIFY_ONLY_FILES itself and learn whether this
# is a narrowed, likely-unattended run (the dispatcher's own incremental selection) or a full run
# more likely to be read closely by a human - a way to pick ITS OWN moment to misbehave, not a
# way to forge the coverage line itself (that's already closed by scripts/lib/verify-coverage.ps1's order + exit-code
# checks, unconditional on what any one file's stdout claims). Clearing it here, in THIS process,
# before a single child is spawned, removes the signal at its source rather than trying to filter
# it out of every spawn call below (Invoke-InfraTestsWatchdog's Start-Process, and the parallel
# branch's own ForEach-Object -Parallel, are both plain child-process/runspace launches with no
# environment allowlist of their own - clearing the variable once, up front, covers both without
# duplicating the fix into either).
Clear-AnwisaEnv -Name 'ANWISA_VERIFY_ONLY_FILES'
Clear-AnwisaEnv -Name 'ANWISA_VERIFY_SELECTION_MODE'

$psExe = (Get-Process -Id $PID).Path
$files = Get-ChildItem -LiteralPath $TestsRoot -Filter "*.tests.ps1" -File | Sort-Object Name

# A *.tests.ps1 child that hits an unhandled terminating error leaves its own
# $script:LockRoot ("anwisa-tests-<RunId>", scripts/tests/_harness.ps1) and any
# anwisa-out-<RunId>-*.txt scratch files behind. The `trap` _harness.ps1 used to register while
# being dot-sourced into that child was supposed to guarantee cleanup even on a crash, but
# did not: a `trap` set during dot-sourcing only catches an error in code lexically
# written in the file it's DEFINED in while THAT file is itself still being sourced - not an
# error later in the CALLING *.tests.ps1 file's own top-level body under `pwsh -File`
# invocation (confirmed by direct reproduction), which
# is where the overwhelming majority of real crashes happen. That trap has since been removed
# from _harness.ps1 (kept it would have meant an ever-narrower comment claiming a guarantee it
# still didn't have - see that file's own history for the full measurement). This process -
# the one that launches every child and always learns its exit, success or crash - is the one
# place that can close the gap regardless of what happened inside the child.
#
# NOT a PID-keyed wildcard (`"anwisa-tests-$ChildPid-*"`, this function's own first version):
# a review found that it deletes EVERY directory matching that PID, not only the
# one this specific child created - and PID reuse under Windows is this repo's own observed
# fact (see _harness.ps1's comment on $script:RunId), made worse by the parallel
# tier: at throttle=8 a replacement child starts the instant one exits, exactly when a
# just-freed PID becomes available for reuse. A sweep keyed only on PID can delete a live
# sibling's scratch out from under it in that window.
#
# Instead: _harness.ps1 writes its own $script:LockRoot path to a small canary file named by
# its own $PID, right after computing it. Read here immediately after THIS SPECIFIC child's
# own `Wait` returns - before any other child in this batch could plausibly reuse that exact
# PID - so the path swept is always the one this child actually created, never a guess by
# name pattern. The RunId embedded in that folder's own name (not the bare PID) is what keys
# the matching anwisa-out-*.txt sweep too, for the identical exactness reason.
#
# Cross-run PID collision: the canary file
# itself is still named only by the bare PID (`anwisa-tests-canary-$PID.txt`, _harness.ps1), a
# shared %TEMP% path - the concern raised, but left as untested reasoning, by the prior
# worker on this same PR: two INDEPENDENT full-suite runs on the same machine (not just this
# run's own siblings) could in principle assign the same PID to two different children and
# race on that one file. Tested by direct reproduction rather than left as reasoning: two full
# `run-tests.ps1` tiers (throttle=8 each, ~120 child processes total) launched at the same
# moment against this same commit. `run-tests-crash-cleanup.tests.ps1` itself (and this sweep)
# came back clean in both runs, no false "scratch survived" failure, no cross-run deletion -
# consistent with the reasoning above (the live .NET `Process` handle each run keeps open on
# its own child, from `Start-Process` until this sweep reads its canary, is what the OS uses
# to decide a PID is still in use, so a *different* process tree cannot receive that same PID
# while either handle stays open). One of the two concurrent runs did go red that pass, but in
# unrelated pre-existing files (publish.tests.ps1: contention on the real, intentionally
# machine-wide `publish` lock; a since-deleted file: a stale mutation-target string) - reported
# as new evidence, not fixed here (out of this change's scope). Not a proof for every
# possible interleaving, but the specific hazard this comment names did not reproduce under
# real concurrent load.
# A scriptblock, not a function, because the sequential branch below needs to invoke it as
# `& $RemoveChildTestScratch -ChildPid ...` from a variable (kept this way for symmetry with
# the parallel branch's own copy - see that branch for why it is a copy, not a shared
# reference). Used by the SEQUENTIAL branch only.
#
# NOT shared with the parallel branch via `$using:$RemoveChildTestScratch`: that was this
# function's first version, and it silently broke every result in that branch. PowerShell
# itself refuses a scriptblock through `$using:` inside `ForEach-Object -Parallel` - reproduced
# directly while investigating a mysterious "lost every file's result" failure (review N1's own
# missing-result guard below) that fired on every run: "A ForEach-Object -Parallel using
# variable cannot be a script block. Passed-in script block variables are not supported with
# ForEach-Object -Parallel, and can result in undefined behavior." That is PowerShell's own
# runtime error, thrown before any runspace could even start - every file in the batch lost
# its result, which is exactly what review N1's guard exists to catch, and did. The parallel
# branch below inlines the identical logic as a second copy instead - the two must be kept in
# sync by hand, which is the real cost of this limitation, not a stylistic choice.
$RemoveChildTestScratch = {
    param([int]$ChildPid)
    $tmp = [System.IO.Path]::GetTempPath()

    $canaryPath = Join-Path $tmp "anwisa-tests-canary-$ChildPid.txt"
    # No canary means _harness.ps1 never got far enough to write one - e.g. the child crashed
    # before or during the dot-source itself, or is not a real *.tests.ps1 file at all (a
    # fixture that never sources _harness.ps1). Nothing was created to sweep.
    if (Test-Path -LiteralPath $canaryPath) {
        $lockRoot = ([System.IO.File]::ReadAllText($canaryPath, [System.Text.Encoding]::UTF8)).Trim()
        Remove-Item -LiteralPath $canaryPath -Force -ErrorAction SilentlyContinue
        if ($lockRoot) {
            if (Test-Path -LiteralPath $lockRoot) {
                Remove-Item -Recurse -Force -LiteralPath $lockRoot -ErrorAction SilentlyContinue
            }
            $leaf = Split-Path -Leaf $lockRoot
            if ($leaf.StartsWith("anwisa-tests-")) {
                $runId = $leaf.Substring("anwisa-tests-".Length)
                Get-ChildItem -LiteralPath $tmp -File -Filter "anwisa-out-$runId-*" -ErrorAction SilentlyContinue |
                    Remove-Item -Force -ErrorAction SilentlyContinue
            }
        }
    }
}

# Shared by the wide-file pre-pass below and the ordinary sequential branch further
# down (used when -Parallel is unavailable, or when 0-1 files remain after pulling the wide
# files out) - both need to run a list of files one at a time, exactly the same way: launch via
# Start-Process, wait, replay its captured output, sweep its scratch, count it. Kept as ONE
# scriptblock rather than two copies (unlike $RemoveChildTestScratch above, which the parallel
# runspace's own `$using:` restriction forces into a second inlined copy) because nothing here
# runs inside `ForEach-Object -Parallel` - a plain scoping rule is what matters instead:
# dot-sourced (`. $RunFilesSequentially ...`), never invoked with a bare `&`, because `&`
# starts a CHILD scope and this block mutates $failed/$executedCount, which
# live in this script's own top-level scope - a bare `&` call would silently update copies that
# vanish when the block returns, leaving the real coverage/failure counters wrong without any
# error to say so.
$RunFilesSequentially = {
    param([Parameter(Mandatory)]$FilesToRun)
    foreach ($f in $FilesToRun) {
        Write-Host ""
        Write-Host "== $($f.Name)" -ForegroundColor Magenta
        $sw = [System.Diagnostics.Stopwatch]::StartNew()

        # `Invoke-InfraTestsWatchdog` (the outer watchdog's own primitive, reused one
        # process-tree level down): launches via `Start-Process -NoNewWindow -PassThru`, never
        # `&` or `-Wait` (both hazards are that function's own header's "mechanism 1"/"mechanism
        # 2" - `-Wait` blocks on the whole descendant TREE, not just this process, and a plain
        # `&`/`*>` capture blocks on an inherited stdout/stderr handle held by any live
        # grandchild), and polls
        # `Process.WaitForExit(pollMs)` against -FileTimeoutSeconds instead of blocking on it
        # unboundedly - the previous bare `.WaitForExit()` call here had no such bound at all,
        # which is the defect this bound closes. A timed-out child, and everything left under
        # it in the process tree, is force-killed by that function's own Stop-ProcessTreeHard
        # call before it returns.
        #
        # Carried over from the previous form of this call:
        # `-PassThru` is what hands back the child's own PID, via the returned $watchdog's own
        # `ChildPid` property below - `&` never does - so $RemoveChildTestScratch further down
        # can find THAT child's own canary file and remove ITS scratch after it exits, success
        # or crash, never a sibling's.
        #
        # Explicit -RedirectStandardOutput/-RedirectStandardError, not
        # "-NoNewWindow shares this console" - that assumption breaks the moment THIS
        # run-tests.ps1 process is itself a child spawned by _harness.ps1's own Start-Child
        # (CreateNoWindow=$true), which loses a nested file's entire Write-Host output
        # (a real incident: run-tests-crash-cleanup-sweep-isolation.tests.ps1's
        # concurrent copies). Buffered-then-replayed output is the fix, same
        # trade-off already accepted for the parallel branch - the delay here
        # is at most one file's own runtime, never the whole tier's.
        $outFile = [System.IO.Path]::GetTempFileName()
        $errFile = [System.IO.Path]::GetTempFileName()
        $timeoutSeconds = Get-RunTestsFileTimeoutSeconds -FileName $f.Name -DefaultTimeoutSeconds $FileTimeoutSeconds
        $watchdog = Invoke-InfraTestsWatchdog -PsExe $psExe -ScriptPath $f.FullName `
            -OutFile $outFile -ErrFile $errFile -TimeoutSeconds $timeoutSeconds
        $exitCode = $watchdog.ExitCode
        $sw.Stop()
        $outLines = @(Get-Content -LiteralPath $outFile -Encoding UTF8)
        $errLines = @(Get-Content -LiteralPath $errFile -Encoding UTF8)
        $outLines | ForEach-Object { Write-Host $_ }
        $errLines | ForEach-Object { Write-Host $_ }

        # Sweep this child's own scratch before removing its two redirect files
        # below. Removal is a best-effort retry (see Remove-RedirectTempFile's own header):
        # a detached descendant may still hold the inherited redirect handle.
        & $RemoveChildTestScratch -ChildPid $watchdog.ChildPid

        if (-not (Remove-RedirectTempFile -Path $outFile)) {
            Write-Host ("[warn] could not delete the temporary file {0} - some descendant process still holds it open" -f $outFile) -ForegroundColor Yellow
        }
        if (-not (Remove-RedirectTempFile -Path $errFile)) {
            Write-Host ("[warn] could not delete the temporary file {0} - some descendant process still holds it open" -f $errFile) -ForegroundColor Yellow
        }
        if ($watchdog.TimedOut) {
            # A loud, specific failure signal, not a silent hang (same "missing
            # check is a failure, not a skip" rule skill dev-process 1.4 already applies
            # elsewhere in this file) - $exitCode is already -1 here (never 0), so the
            # $failed/$executedCount bookkeeping right below still records this file as failed
            # without any extra branch.
            Write-Host ("[timeout] {0} exceeded the time limit of {1}s - the process was force-killed" -f $f.Name, $timeoutSeconds) -ForegroundColor Red
        }
        # Exit code alone is not enough - a file that exits 0 without ever
        # printing the Russian pass/fail summary line (with a check count of at least 1) is
        # treated as failed too, regardless of what its own exit code claimed. See
        # scripts/lib/verify-coverage.ps1's Test-InfraTestFileReportedChecks header for the full
        # defect this closes (a missing Pester module used to produce exactly this shape: exit 0,
        # zero checks actually run).
        if ($exitCode -eq 0 -and -not (Test-InfraTestFileReportedChecks -Lines (@($outLines) + @($errLines)))) {
            Write-Host ("[missing-report] {0} exited 0 but did not print `"checks: N`" with N>=1 - the file did not confirm it ran even one check" -f $f.Name) -ForegroundColor Red
            $exitCode = 1
        }
        if ($exitCode -ne 0) { $failed += $f.Name }
        $executedCount++

        # One number per file, not one number for the whole tier.
        Write-Host ("[timing] stage=scripts/tests/{0} seconds={1}" -f $f.Name, [math]::Round($sw.Elapsed.TotalSeconds, 2))
    }
}

if ($files.Count -eq 0) {
    throw "$TestsRoot has no *.tests.ps1 at all - there are no checks, and that must not pass silently"
}

$totalFiles = $files.Count
$coverageMode = "full"

if ($OnlyFiles.Count -gt 0) {
    $wanted = [System.Collections.Generic.HashSet[string]]::new([string[]]$OnlyFiles, [System.StringComparer]::OrdinalIgnoreCase)
    $narrowed = @($files | Where-Object { $wanted.Contains($_.Name) })

    # A name in -OnlyFiles that matches nothing on disk is a caller bug (a stale selection,
    # a typo, a file since renamed) - failing loudly here is the same "missing tool is a
    # failure, not a skip" rule applied to a missing test file instead of a missing binary.
    $missing = @($OnlyFiles | Where-Object { -not ($files.Name -contains $_) })
    if ($missing.Count -gt 0) {
        throw "-OnlyFiles names file(s) that do not exist in ${TestsRoot}: $($missing -join ', ')"
    }

    $selectionLabel = if ($SelectionMode -eq 'tiered') { "pr layer" } else { "incremental selection" }
    Write-Host ("== {0}: {1} of {2} files" -f $selectionLabel, $narrowed.Count, $files.Count) -ForegroundColor DarkCyan
    $files = $narrowed
    $coverageMode = $SelectionMode
}

# Printed UNCONDITIONALLY - full and narrowed alike, not only when
# narrowing happened - and computed from $files.Count AFTER the narrowing above has already run
# (or not run at all), never from a plan a caller merely asked for. This is run-tests.ps1's own
# affirmative statement of what it is ABOUT to do, written before a single test file starts;
# scripts/verify.ps1 does not trust this line's mere presence in a captured buffer either - it
# reads the actual text back out of what this process printed, matched with `-First 1` (review
# B1: this line is genuinely earliest in the buffer, always, since it prints before any child
# starts - so `-First 1` cannot be fooled by a child forging the same shape later), and reports
# its OWN run as "incomplete" if this line, or this file's own closing execution line further
# down, never made it there at all, or if this process's own exit code (scripts/lib/
# verify-coverage.ps1's Test-InfraTestsProcessCompleted) says it did not reach its own end -
# which is what actually happens if this process dies before reaching either point. Review
# round 2 tied this line to the execution line with a per-run nonce meant to be
# unreadable outside this process; round 3 proved that false (any child can read it back out of
# the temp file scripts/verify.ps1 streams this process's own live output into) - removed, see
# scripts/lib/verify-coverage.ps1's own header for what replaces it (ordering plus this
# process's exit code, neither of which a child can forge).
Write-Host (Get-InfraTestsCoverageLine -Mode $coverageMode -SelectedCount $files.Count -TotalCount $totalFiles) -ForegroundColor DarkCyan

# These 2 of the ~81 files above launch several concurrent children ON THEIR OWN
# ACCOUNT - run-tests-crash-cleanup-sweep-isolation.tests.ps1 (6 concurrent nested
# run-tests.ps1 copies per round, each nesting further - live-measured peak 29-30 descendant
# processes from a SINGLE throttle slot) and verify-staged-batch-coverage-isolation.tests.ps1
# (4 concurrent churner copies the same way - live-measured peak 20-21, see
# scripts/lib/test-throttle.ps1's own header for both numbers' provenance). No top-level
# -MaxParallel value can bound that: the fan-out lives inside ONE file's own process tree, not
# in how many sibling files run next to it - even -MaxParallel 1 does not touch it, because the
# 20-30 processes appear the moment this one file runs, whether or not anything else in the
# batch is running alongside it. What top-level throttle CAN prevent is the SUM of that peak
# with a concurrently-running neighbor - the actual mechanism behind the CI host's observed
# `uptime` load average 12.70 - by never letting one of these two run
# inside the same parallel batch as anything else. Pulled out here and run one at a time, in
# their own pre-pass, before the ordinary batch below: this does not shrink either file's own
# peak (still 20-30 processes when IT runs, alone), it removes the summation. The list is
# fixed, not derived: adding a third wide file here needs a live process-tree measurement
# first (same technique scripts/lib/test-throttle.ps1's header names), not a guess from
# reading a file's source for spawn-looking constructs.
$script:WideFileNames = @(
    "run-tests-crash-cleanup-sweep-isolation.tests.ps1"
    "verify-staged-batch-coverage-isolation.tests.ps1"
)
$wideFiles = @($files | Where-Object { $script:WideFileNames -contains $_.Name })
$files = @($files | Where-Object { $script:WideFileNames -notcontains $_.Name })

# The batch is name-ordered, so a 90-124 s file late in the alphabet starts after
# the pool is already busy and becomes the tail of the whole tier (longest-processing-time-first
# is the cheap fix: same files, same assertions, only the start order). Measured by
# ci-load-report 2026-10-04; results are re-sorted by name for output below, so nothing else
# depends on this order. Not derived from history: a stale entry only costs the ordering gain.
$script:SlowFirstFileNames = @(
    "canon-gates.tests.ps1"
)
$files = @(
    @($files | Where-Object { $script:SlowFirstFileNames -contains $_.Name })
    @($files | Where-Object { $script:SlowFirstFileNames -notcontains $_.Name })
)

$failed = @()

# review round 3 (N5): a REAL count of files that actually finished running, incremented once
# per file as its own result is processed below - never $files.Count re-emitted after the fact,
# which the round-2 version did and review N5 caught: that constant can never disagree with the
# plan it came from, so it silently stops meaning "executed" the moment any future change adds an
# early-exit/`continue`/skip path through either branch below. Both branches increment this
# exactly once per file whose outcome (pass or fail) was actually observed.
$executedCount = 0

# The wide files pulled out above run here, one at a time, BEFORE the ordinary
# batch further down starts - never inside it, never alongside each other either (both go
# through the same one-at-a-time loop). This is what actually bounds the SUM this issue is
# about: whichever of these runs, it runs alone, so the worst case for the whole tier becomes
# max(one wide file's own peak, the ordinary batch's own peak) instead of their sum. Runs
# unconditionally, on every engine - not gated behind $canParallel below, since a wide file's
# own fan-out is what this pre-pass exists to isolate regardless of whether the REST of the
# batch can run in parallel this session.
if ($wideFiles.Count -gt 0) {
    Write-Host ("== sequential pass of wide files: {0}" -f ($wideFiles.Name -join ', ')) -ForegroundColor DarkCyan
    . $RunFilesSequentially -FilesToRun $wideFiles
}

# -Parallel needs PowerShell 7+; below that, or with 0-1 files selected, the original
# sequential loop runs unchanged (see the -MaxParallel comment above for why a downgrade here
# is safe rather than a silent weakening: same files, same assertions, just one at a time).
$canParallel = $PSVersionTable.PSVersion.Major -ge 7 -and $files.Count -gt 1

if ($canParallel) {
    # The factory loop gives each agent its share of the cores through this variable.
    $maxParallelEnv = Get-AnwisaEnv -Name 'ANWISA_TESTS_MAX_PARALLEL'
    if ($MaxParallel -le 0 -and $maxParallelEnv -match '^\d+$' -and [int]$maxParallelEnv -gt 0) {
        $MaxParallel = [int]$maxParallelEnv
    }
    if ($MaxParallel -le 0) {
        # See the comment above for why this is no longer a flat per-core default.
        . (Join-Path (Split-Path $PSScriptRoot -Parent) "lib\test-throttle.ps1")
        $MaxParallel = Get-TestThrottleDefault -LogicalProcessors ([Environment]::ProcessorCount)
    }
    Write-Host ("== parallel run: {0} files, throttle={1}" -f $files.Count, $MaxParallel) -ForegroundColor DarkCyan

    # This path buffers ALL output until the whole tier finishes - each
    # runspace writes to its own temp file (below), printed back only in the `foreach` loop
    # further down, after `ForEach-Object -Parallel` itself returns. On a full run that is
    # several minutes of silence, including on a run that will end up red, unlike the
    # sequential loop's live per-file streaming. Not a correctness gap - the same
    # `[timing]`/pass-fail shape lands either way (see the comment above) - just a real
    # behavior change worth knowing about before waiting on it.

    # Each iteration owns private temp files for its child process's output. Previously a
    # single combined-stream redirect (`*>`, same shape verify.ps1's own infra-tests wrapper
    # uses one level up); switched to `Start-Process -PassThru` because `&`
    # never hands back the child's PID, and the PID is what names that child's own canary file
    # (`$RemoveChildTestScratch` above) - the one thing that lets that scriptblock find and
    # remove exactly this child's leftover scratch after it exits, success or crash, never a
    # sibling's - the earlier `*>` form had no way to do that at all. stdout/stderr are now two
    # files instead of one merged stream (Start-Process has no combined-redirect option);
    # printed stdout-then-stderr below, which does not change what verify.ps1 parses out
    # downstream (the "== name" / "[timing] ..." lines are written by THIS script, not
    # captured from the child). $ErrorActionPreference is reset to 'Continue' inside the
    # parallel runspace on purpose: a fresh -Parallel runspace does not inherit the caller's
    # Stop setting automatically, but setting it explicitly here documents that this block
    # relies on Continue.
    $watchdogLib = Join-Path $PSScriptRoot "..\lib\infra-tests-watchdog.ps1"
    $parallelTimeoutSeconds = Get-RunTestsParallelFileTimeoutSeconds -DefaultTimeoutSeconds $FileTimeoutSeconds
    $results = $files | ForEach-Object -ThrottleLimit $MaxParallel -Parallel {
        $ErrorActionPreference = 'Continue'
        $f = $_
        $psExe = $using:psExe
        $outFile = [System.IO.Path]::GetTempFileName()
        $errFile = [System.IO.Path]::GetTempFileName()
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        # NOT `-Wait`. Corrected 2026-08-27 after a review (independent
        # reproduction, both directions): TWO mechanisms cause this hang, not one, and this
        # comment used to claim the second was ruled out when it was not.
        #
        # Mechanism 1 - Start-Process -Wait waits for the descendant TREE, not just the process
        # it launched. PowerShell's own help for `-Wait` says so directly ("waits for the
        # specified process and its descendants to complete"), and it was reproduced directly:
        # a process B launched via `Start-Process -Wait` that itself starts an unrelated,
        # undetached long-running child C (no different, structurally, from a *.tests.ps1 file
        # starting its own long-lived background helper) does not return B's
        # own exit until C ALSO exits - even though B's own process already exited in under a
        # second. Measured: `-Wait` 41.6s vs `.WaitForExit()` 1.3s against the identical fixture.
        #
        # Mechanism 2 - handle inheritance ALSO blocks the outer capture, independently of
        # `-Wait`. Reproduced with NO `-Wait` anywhere in the chain: an outer `& pwsh -File
        # L2.ps1 *> $out` (the same form verify.ps1's own infra-tests wrapper uses one level up)
        # around an L2 that launches L3 via `-NoNewWindow -PassThru -RedirectStandardOutput
        # <file>` + `.WaitForExit()` - exactly this loop's own shape - with L3 then spawning a
        # grandchild with its own redirects plus `-WindowStyle Hidden` and exiting. The outer
        # capture blocked over 30 seconds until the grandchild died, purely from an inherited
        # pipe/stdout handle propagating down the process chain. This issue's own body first tried to rule this out by
        # stripping the calling process's own STD_OUTPUT_HANDLE/STD_ERROR_HANDLE inheritance
        # before the grandchild spawn - that attempt did NOT clear the hang, but that is a
        # failed METHOD, not proof the mechanism is absent. One conjecture for WHY the method
        # failed (not measured by either review round, marked here as conjecture rather than
        # fact): pwsh may hold more than one handle to its own
        # stdout, so clearing `HANDLE_FLAG_INHERIT` on `STD_OUTPUT_HANDLE` alone could leave
        # duplicate handles still inheritable. The conclusion that matters does not depend on
        # this conjecture being right: a failed method is not proof an absent mechanism, and the
        # positive reproduction above already establishes mechanism 2 is real on its own.
        # Mechanism 2 is real and unaffected by the `-Wait` removal below.
        #
        # Which one actually unblocks a real hang here: a recorded incident had the child
        # `run-tests.ps1` process itself DISAPPEARING while the parent stayed blocked with
        # 6-7 seconds of CPU over ~50 minutes. Mechanism 1 cannot produce that shape - under
        # `-Wait`, the process holding things up *is* run-tests.ps1 itself, which would still be
        # alive and visible as a direct child of the blocked parent. A vanished child with a
        # still-blocked parent is mechanism 2's signature, not mechanism 1's. The grandchild in
        # that incident was an orphaned throwaway agent, since removed (the per-child kill
        # sweep for it is at the tag anwisa-2.x-final).
        #
        # `.WaitForExit()` on the returned .NET Process object waits only for THIS process,
        # exactly the same information `-Wait`'s own exit-code/ExitCode contract needs, without
        # adopting its descendant-tree promise - this satisfies AC-2's "does not block the
        # parent from finishing" branch for mechanism 1. It does nothing for mechanism 2 by
        # itself: the explicit redirect files leave no inherited pipe for this process to block
        # on, and the bounded wait below caps the rest.
        #
        # The wait is bounded. A bare `.WaitForExit()` here let one hung file hold
        # the whole tier until verify.ps1's 3600s watchdog killed it, and because this branch
        # replays output only after every file is done, the kill left nothing naming the file.
        # Invoke-InfraTestsWatchdog (the primitive the sequential branch already uses) is the same
        # Start-Process -PassThru + WaitForExit(timeout) shape, refreshes ExitCode, and on expiry
        # kills the child's tree and reports TimedOut.
        $watchdogLibPath = $using:watchdogLib
        . $watchdogLibPath
        # Live progress: the buffered replay below says nothing
        # until the whole tier is done, so a hung or slow file was invisible in a cancelled CI
        # log. Start and finish lines are written the moment they happen; a name with a start
        # line and no finish line is the culprit. Prefixed "[verify-progress]" so no line can
        # match the anchored coverage patterns of scripts/lib/verify-coverage.ps1.
        Write-Host ("[verify-progress] start {0} at {1:HH:mm:ss}Z" -f $f.Name, [DateTime]::UtcNow)
        $watchdog = Invoke-InfraTestsWatchdog -PsExe $psExe -ScriptPath $f.FullName `
            -OutFile $outFile -ErrFile $errFile -TimeoutSeconds $using:parallelTimeoutSeconds
        $proc = [pscustomobject]@{ Id = $watchdog.ChildPid }
        $exitCode = $watchdog.ExitCode
        $sw.Stop()
        # The replay below never runs on a cancelled job: a failing or killed file prints the tail
        # of its own output now, so the log shows where it hung or why it failed.
        if ($watchdog.TimedOut -or $exitCode -ne 0) {
            Write-Host ("[verify-progress] {0} exit={1} timedOut={2}: last output follows" -f $f.Name, $exitCode, $watchdog.TimedOut)
            foreach ($tailFile in @($outFile, $errFile)) {
                Get-Content -LiteralPath $tailFile -Tail 60 -Encoding UTF8 -ErrorAction SilentlyContinue | ForEach-Object { Write-Host ("[verify-progress] {0}| {1}" -f $f.Name, $_) }
            }
        }
        Write-Host ("[verify-progress] finish {0} exit={1} seconds={2} timedOut={3} at {4:HH:mm:ss}Z" -f $f.Name, $exitCode, [math]::Round($sw.Elapsed.TotalSeconds, 1), $watchdog.TimedOut, [DateTime]::UtcNow)

        # Inlined copy of $RemoveChildTestScratch above, NOT `& $using:RemoveChildTestScratch`
        # - PowerShell itself refuses that: "A ForEach-Object -Parallel using variable cannot
        # be a script block. Passed-in script block variables are not supported with
        # ForEach-Object -Parallel, and can result in undefined behavior." Reproduced directly
        # in a review: with a scriptblock behind `$using:`, THIS RUNSPACE THROWS
        # before ever starting, which means the child process is never launched, no
        # `[pscustomobject]` is ever emitted, and review N1's own missing-result guard below
        # fires (its "lost N of M files without a trace" message) - the scratch sweep silently
        # took down the whole parallel branch instead of running in it. Runs unconditionally
        # right after THIS child's own Wait completes, reading ITS OWN canary - not deferred to
        # the foreach loop below, so a crashed child's scratch never has to wait for every other in-flight file
        # in this batch to finish first. Keep this block and $RemoveChildTestScratch's own body
        # in sync by hand if either changes - the PowerShell limitation above is why they
        # cannot be the same definition.
        $tmp = [System.IO.Path]::GetTempPath()

        $canaryPath = Join-Path $tmp "anwisa-tests-canary-$($proc.Id).txt"
        if (Test-Path -LiteralPath $canaryPath) {
            $lockRoot = ([System.IO.File]::ReadAllText($canaryPath, [System.Text.Encoding]::UTF8)).Trim()
            Remove-Item -LiteralPath $canaryPath -Force -ErrorAction SilentlyContinue
            if ($lockRoot) {
                if (Test-Path -LiteralPath $lockRoot) {
                    Remove-Item -Recurse -Force -LiteralPath $lockRoot -ErrorAction SilentlyContinue
                }
                $leaf = Split-Path -Leaf $lockRoot
                if ($leaf.StartsWith("anwisa-tests-")) {
                    $runId = $leaf.Substring("anwisa-tests-".Length)
                    Get-ChildItem -LiteralPath $tmp -File -Filter "anwisa-out-$runId-*" -ErrorAction SilentlyContinue |
                        Remove-Item -Force -ErrorAction SilentlyContinue
                }
            }
        }
        # No canary means _harness.ps1 never got far enough to write one (e.g. the child
        # crashed before or during the dot-source itself) - nothing was created to sweep.

        [pscustomobject]@{
            Name            = $f.Name
            Exit            = $exitCode
            TimedOut        = $watchdog.TimedOut
            Seconds         = [math]::Round($sw.Elapsed.TotalSeconds, 2)
            OutFile         = $outFile
            ErrFile         = $errFile
        }
    }

    # Nothing previously checked that every file actually produced a
    # result. If a runspace throws BEFORE emitting its `[pscustomobject]` (e.g.
    # `GetTempFileName()` fails, or the runspace is torn down early), that file silently
    # vanishes from both the printed report AND `$failed` - the tier still exits 0 with fewer
    # files than it started with. The sequential loop under `$ErrorActionPreference = "Stop"`
    # could not do this (a thrown error there propagates out of the whole script, never
    # disappears quietly). A missing result is exactly skill dev-process 1.4's "a
    # failed/missing check is a failure, not a skip" applied to a runspace instead of a tool -
    # loud, not silently green.
    if (@($results).Count -ne $files.Count) {
        $resultNames = [System.Collections.Generic.HashSet[string]]::new([string[]]@($results | ForEach-Object { $_.Name }), [System.StringComparer]::OrdinalIgnoreCase)
        $missingNames = @($files.Name | Where-Object { -not $resultNames.Contains($_) })
        throw ("the parallel run lost {0} of {1} files without a verdict: {2} - a runspace aborted BEFORE it returned its result, and that must not silently stay green (skill dev-process 1.4)" -f $missingNames.Count, $files.Count, ($missingNames -join ', '))
    }

    foreach ($r in ($results | Sort-Object Name)) {
        Write-Host ""
        Write-Host "== $($r.Name)" -ForegroundColor Magenta
        $outLines = @(Get-Content -LiteralPath $r.OutFile -Encoding UTF8)
        $errLines = @(Get-Content -LiteralPath $r.ErrFile -Encoding UTF8)
        $outLines | ForEach-Object { Write-Host $_ }
        $errLines | ForEach-Object { Write-Host $_ }

        # Retry-with-backoff removal, same as the sequential branch above - this
        # runspace's own scratch sweep (inside the `-Parallel` block, before it returned $r)
        # already ran, so by the time we get here the common case needs no retry at all; a
        # bare `-ErrorAction SilentlyContinue` used to swallow the remaining, rarer case (some
        # other detached descendant still holding the handle) without a trace.
        if (-not (Remove-RedirectTempFile -Path $r.OutFile)) {
            Write-Host ("[warn] could not delete the temporary file {0} - some descendant process still holds it open" -f $r.OutFile) -ForegroundColor Yellow
        }
        if (-not (Remove-RedirectTempFile -Path $r.ErrFile)) {
            Write-Host ("[warn] could not delete the temporary file {0} - some descendant process still holds it open" -f $r.ErrFile) -ForegroundColor Yellow
        }

        # Same per-file evidence requirement as the sequential branch above -
        # see that branch's own comment, and scripts/lib/verify-coverage.ps1's
        # Test-InfraTestFileReportedChecks header, for the full defect this closes.
        $exitCode = $r.Exit
        if ($r.TimedOut) {
            Write-Host ("[timeout] {0} exceeded the time limit of {1}s - the process was force-killed" -f $r.Name, $parallelTimeoutSeconds) -ForegroundColor Red
        }
        if ($exitCode -eq 0 -and -not (Test-InfraTestFileReportedChecks -Lines (@($outLines) + @($errLines)))) {
            Write-Host ("[missing-report] {0} exited 0 but did not print `"checks: N`" with N>=1 - the file did not confirm it ran even one check" -f $r.Name) -ForegroundColor Red
            $exitCode = 1
        }
        if ($exitCode -ne 0) { $failed += $r.Name }
        $executedCount++

        # One number per file, not one number for the whole tier - see the sequential loop below
        # for the full rationale, unchanged here.
        Write-Host ("[timing] stage=scripts/tests/{0} seconds={1}" -f $r.Name, $r.Seconds)
    }
}
else {
    # Same $RunFilesSequentially the wide-file pre-pass above uses - see that
    # scriptblock's own definition (above `if ($files.Count -eq 0)`) for the full rationale
    # behind the watchdog-based launch and redirect-and-replay (no
    # `-Wait` anywhere in this path any more, see that scriptblock's own header), and
    # $RemoveChildTestScratch's own comment for why this no longer relies on the _harness.ps1
    # `trap` (removed) or a PID-keyed wildcard (replaced after a review found it
    # unsafe under PID reuse).
    # verify.ps1 greps the "[timing] stage=..." shape this prints per file back out of its own
    # capture, which is why it stays one line per file, not one for the tier.
    . $RunFilesSequentially -FilesToRun $files
}

# Review B2, hardened round 3 (B3): printed exactly ONCE, exactly HERE - after both the
# parallel and the sequential branch above have returned from their own loop over every selected
# file, whichever ran, and - in BOTH branches (true of the sequential branch only
# since its redirect-and-replay fix; before that it streamed live and had nothing to
# replay, see scripts/lib/verify-coverage.ps1's header for the history) - after every child's own
# captured stdout has already been replayed above. This is the one line a killed tier (a hang
# someone `Stop-Process -Force`s, Ctrl-C, an OOM, a crash recurring inside a file instead of
# on entry to the tier) can never reach: there is no code path that prints it before the loop is
# done, and no code path that skips straight here without the loop having returned normally. No
# nonce (round 2 had one; round 3 proved it readable by any child - see this file's own comment
# above the selection line, and scripts/lib/verify-coverage.ps1's header) - scripts/verify.ps1
# (Get-InfraTestsGroundTruth) instead takes this line with `-Last 1`, which a forged copy from a
# child cannot beat because the genuine one is always printed after every child's own output has
# already been replayed into the same buffer.
Write-Host (Get-InfraTestsExecutedLine -ExecutedCount $executedCount -TotalCount $totalFiles) -ForegroundColor DarkCyan

Write-Host ""

# Printed unconditionally, on BOTH the red and green exit paths
# below, same "the stamp survives a failure" intent AC-1/AC-3 already apply to scripts/verify.ps1
# itself - a red run is exactly when a worker most needs to know which head this output was
# about.
$runTestsHeadEvidence = Get-CurrentVerifyHeadEvidence -RepoRoot $script:runTestsRepoRoot
$runTestsHeadLine = New-VerifyHeadStamp -Sha $runTestsHeadEvidence.Sha -Dirty $runTestsHeadEvidence.Dirty
$runTestsHeadColor = if ($runTestsHeadEvidence.Dirty -eq "yes") { "Yellow" } else { "DarkCyan" }
Write-Host $runTestsHeadLine -ForegroundColor $runTestsHeadColor
foreach ($warningLine in @(Get-VerifyHeadDirtyWarningLines -Dirty $runTestsHeadEvidence.Dirty)) {
    Write-Host $warningLine -ForegroundColor Yellow
}

if ($failed.Count -gt 0) {
    Write-Host "INFRA TESTS FAILED:" -ForegroundColor Red
    $failed | ForEach-Object { Write-Host "  - $_" -ForegroundColor Red }
    # round 3 review (B3): exit 2, deliberately NOT exit 1 - scripts/lib/verify-coverage.ps1's
    # Test-InfraTestsProcessCompleted treats 0 and 2 alike as "reached its own end", and needs a
    # value that can never collide with an uncaught PowerShell error under `pwsh -File` (which
    # exits 1 on this build, measured directly) or a `Stop-Process -Force` kill (-1, also
    # measured directly) - both of those have to keep meaning "did not finish", not "finished
    # with failures". A red run is still a fully COVERED run: it ran every selected file and
    # knows the outcome of each one - see Get-VerifyCoverageStatus's own header, and
    # docs/roles/reviewer.md, for why "complete" and "passed" are different questions.
    exit 2
}

Write-Host "infra tests: all files green" -ForegroundColor Green
exit 0
