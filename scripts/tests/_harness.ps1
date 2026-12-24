# Shared harness for infrastructure checks. Dot-sourced: . "$PSScriptRoot\_harness.ps1"
#
# Its main job is to steer checks into their own temporary lock directory.
# A test that accidentally grabbed the production resource lock would take the resource away from a working human.

$ErrorActionPreference = "Stop"

# gh-encoding.ps1 sourced early (before anything else here that needs Set-GhOutputEncoding to
# have already run) - the harness used to define its own copy, Set-TestConsoleOutputEncoding,
# right here; it was then centralized for every *.tests.ps1 file this way. A later change
# finished the job: the function itself moved to scripts/lib/proc.ps1, the one place five
# other copies (Set-GhOutputEncoding in five other scripts) also now source from -
# same "moves, not copies" rule already applied to
# Register-LegacyCodePagesIfNeeded just below. It moved again afterwards: proc.ps1 mixed
# three unrelated domains (gh-output encoding, TCP ports, process-tree walking) under one name,
# so it split into scripts/lib/gh-encoding.ps1 / ports.ps1 / process-tree.ps1 - all three
# sourced here, since this harness (and the tests below that rely on it transitively) uses
# functions from every one of them. Full rationale (why this matters: every
# *.tests.ps1 file shells out to git/gh/bash and reads Cyrillic content back; on a non-UTF-8
# console codepage that decode step silently mangles it) lives at the shared
# definition now. Kept as a direct call, not a copy under the old name, so there is exactly one
# function to mutation-test, not two. The case that first hit this was
# pr-hygiene.tests.ps1's `git show` capture of a workflow step body - that file and the
# workflows it read are gone, and the codepage 866/437 proof it carried for
# THIS call (the one right below, not any of the five other Set-GhOutputEncoding callers) is
# restored in scripts/tests/harness-codepage.tests.ps1.
$script:RepoRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$env:ANWISA_REPOSITORY_INPUTS = Join-Path $script:RepoRoot 'examples/consumer/repository-inputs'
. (Join-Path $script:RepoRoot "scripts\lib\gh-encoding.ps1")
. (Join-Path $script:RepoRoot "scripts\lib\ports.ps1")
. (Join-Path $script:RepoRoot "scripts\lib\process-tree.ps1")
Set-GhOutputEncoding

# tracked-scan.ps1 next to it, same "one definition, used everywhere" reason:
# every *.tests.ps1 file below that asserts "exactly one file under scripts/ or contracts/
# does X" builds its candidate list from `git ls-files`, not a raw `Get-ChildItem -Recurse`
# filesystem walk - the walk cannot distinguish a tracked source file from untracked garbage
# sitting in the same working tree (another worktree's stray output, a half-finished scratch
# file), so its verdict depended on what happened to be on disk, not on what the repository
# actually contains. See that file's own header for the full rationale.
. (Join-Path $script:RepoRoot "scripts\lib\tracked-scan.ps1")

# platform.ps1 next to it, and for the same "one definition, used everywhere" reason:
# Get-TestShim below asks it which platform this is, and Resolve-Bash asks it for the
# Program Files roots. Sourced here rather than at either call site so both get the same
# answer, and so a third caller does not start a fourth copy of the tri-state $IsWindows test.
. (Join-Path $script:RepoRoot "scripts\lib\platform.ps1")

# transient-fixture.ps1 next to it, same reason: verify-staged.ps1 and every *.tests.ps1 file
# that scans scripts/tests for "real, plannable" test files must exclude the same transient-
# fixture name pattern, or reproduce the race that file records under a name this file's own
# literal would not recognize - see that file for the full history.
. (Join-Path $script:RepoRoot "scripts\lib\transient-fixture.ps1")

# .NET trims most legacy codepages (437, 866, 1252, ...) out of the default encoding table; on
# .NET Core/pwsh, GetEncoding(N) throws for them unless System.Text.CodePagesEncodingProvider is
# registered first. Windows PowerShell 5.1 (.NET Framework) already has them without a provider -
# this is a no-op there. Shared here (not copied) because constructing a legacy-codepage Encoding
# to simulate a non-UTF-8 host is needed by more than one *.tests.ps1 file: originally
# a since-deleted 437/1252 regression, and the 866/437 regression added for the
# since-deleted pr-hygiene.tests.ps1 ("moves into _harness.ps1, not copied").
function Register-LegacyCodePagesIfNeeded {
    param([int[]]$CodePages = @(437, 866, 1252))
    try {
        foreach ($cp in $CodePages) { [System.Text.Encoding]::GetEncoding($cp) | Out-Null }
        return
    }
    catch {
    }
    Add-Type -AssemblyName System.Text.Encoding.CodePages -ErrorAction Stop
    [System.Text.Encoding]::RegisterProvider([System.Text.CodePagesEncodingProvider]::Instance)
    # If this still throws, let it - a host that can't construct the exact scenario this
    # regression exists to catch must fail loudly, not silently skip it (skill 1.4).
    foreach ($cp in $CodePages) { [System.Text.Encoding]::GetEncoding($cp) | Out-Null }
}

$script:fails = 0
$script:checks = 0

# -OnlyCase: restricts a harness-based *.tests.ps1 file to exactly one Write-Case
# block, substring-matched (case-insensitive) against the case's own title - same "-OnlyFiles"
# shape run-tests.ps1 already gives whole files, one level narrower. Off by default
# (every Write-Case runs, current behavior unchanged) - opt-in only, same convention as every
# other narrowing switch in this repo.
#
# Read from $env:ANWISA_HARNESS_ONLY_CASE, not a script param, because the primary caller is
# scripts/mutation-proof-check.ps1's declared-command replay (argv form, a bare
# `pwsh -File <this file>` with no named-parameter wiring on the caller side, mutation-proof/
# manifest.json's own "command" convention) - adding a param block would still require the
# caller to pass it positionally past everything else on the argv, which is far more fragile
# than the environment variable this repo already reaches for whenever a value must cross a
# process boundary into a file that a manifest or another script launches bare (verify.ps1 ->
# run-tests.ps1's own $env:ANWISA_VERIFY_ONLY_FILES, same reasoning, that file's own header).
#
# Fail-closed, not a silent no-op (skill dev-process 1.4): a caller that names a case matching
# nothing is a caller bug (a stale mutation-proof/ manifest, a renamed Write-Case title) and
# Complete-Tests below throws instead of quietly reporting "0 checks, all green".
$script:OnlyCase = $env:ANWISA_HARNESS_ONLY_CASE
$script:CaseActive = [string]::IsNullOrEmpty($script:OnlyCase)
$script:OnlyCaseMatched = $false

# Own directory per RUN, not merely per process: $PID alone was the scratch root's
# whole identity here until this fix, and Windows recycles PIDs fast enough - dozens of
# short-lived child processes spawn during one ~13-15 minute verify.ps1 pass, and Bootstrap
# Mode made two such passes overlap on the same machine routinely (pre-push hook +
# verify-witness-sweep) - that a LATER process can land on a PID a crashed/uncleaned EARLIER
# run already used, silently inheriting its leftover state directory instead of starting from
# empty. Observed exactly this way once: auto-merge-sweep.tests.ps1's own invoke log
# carried "201 202 203 204 201 202 203 204" - the same file written by two runs that never
# should have shared a path. A GUID suffix makes that collision structurally impossible
# (probability effectively zero) regardless of whether the crash-cleanup gap below is ever hit
# again, rather than relying on cleanup discipline alone to prevent it.
$script:RunId = "$PID-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
$script:LockRoot = Join-Path ([System.IO.Path]::GetTempPath()) "anwisa-tests-$script:RunId"
$env:ANWISA_LOCK_ROOT = $script:LockRoot
$env:ANWISA_AGENT = "test-main"
# Nested verify fixtures must not queue for a slot held by their own outer verify.
# Keep the real local limiter, but isolate its namespace like the other test locks. The
# parent runner's canary sweep also reclaims this directory after a crashed test process.
$env:ANWISA_HOST_SLOT_DIR = Join-Path $script:LockRoot 'host-heavy-slots'

# Extra per-file scratch roots that live OUTSIDE $script:LockRoot (a test file that needs its
# own throwaway root unrelated to the lock-file protocol) register here so Complete-Tests
# knows to remove them too, instead of each such file reinventing its own happy-path cleanup.
#
# NOT crash-safe: a `trap` registered here used to be the mechanism that also
# covered a crash mid-file, but that trap did not actually catch the crashes it was meant to
# (see Complete-Tests below for the reproduction) and has been removed. run-tests.ps1's own
# canary-based sweep - the mechanism that now DOES survive a crash - only knows the path
# written to $script:LockRootCanaryPath, i.e. $script:LockRoot itself; it has no way to learn
# about a path registered here. A crash in a file that called Register-ExtraCleanupPath
# still leaves that root on disk - one throwaway
# directory per crash, not swept by anything, unlike $script:LockRoot which run-tests.ps1 now
# always reclaims.
$script:ExtraCleanupRoots = [System.Collections.Generic.List[string]]::new()
function Register-ExtraCleanupPath([string]$path) {
    $script:ExtraCleanupRoots.Add($path)
}

function Reset-ExtraCleanupPaths {
    foreach ($p in $script:ExtraCleanupRoots) {
        for ($i = 0; $i -lt 25; $i++) {
            if (-not (Test-Path -LiteralPath $p)) { break }
            try {
                Remove-Item -Recurse -Force -LiteralPath $p -ErrorAction Stop
                break
            }
            catch { Start-Sleep -Milliseconds 80 }
        }
    }
}

# Cleanup must also run when a test file hits an uncaught terminating error midway, not only
# at the happy-path end (Complete-Tests, at the very bottom) - a file that never reaches that
# line under $ErrorActionPreference = "Stop" would otherwise leave its $script:LockRoot (and
# any $script:ExtraCleanupRoots) on disk forever: the accumulation to avoid, and the same
# accumulation that made the PID-reuse collision above possible in the first place. The first
# fix shipped a `trap` registered here, on the (wrong)
# assumption that trap scoping follows the scope it's defined in and would therefore catch a
# terminating error anywhere later in the calling *.tests.ps1 file too.
#
# A later fix found that assumption false by direct reproduction, twice over (once by the
# author and once in the reviewer's own reproduction):
#   - a `trap` registered during dot-sourcing does NOT catch an error that happens later in
#     the CALLING file's own top-level body under `pwsh -File` invocation - the overwhelming
#     majority of real crashes, since that is where a *.tests.ps1 file's own assertions live.
#   - it does not even catch the one case that looked plausible on paper: a call FROM the
#     caller into a FUNCTION defined inside this file (e.g. Complete-Tests calling
#     Reset-Locks, from the caller's own top level) - reproduced directly, the trap did not
#     fire for that either.
#   - the only case it actually DOES cover - an error in this file's OWN remaining top-level
#     statements, while THIS file is itself still being dot-sourced - does not even make its
#     own `exit 1` stop the calling script: the reviewer's reproduction showed the caller's
#     next line still ran afterward.
# A mechanism that narrow is not a layer worth keeping under a `trap` block that reads like a
# guarantee - the exact shape this cleanup rule exists to close, one level up from where it was
# first found (a false promise of coverage, not merely an incomplete one). Removed rather than kept
# behind an ever-narrower comment.
#
# The actual guarantee now lives entirely in scripts/tests/run-tests.ps1
# (Remove-ChildTestScratch): that process launches every *.tests.ps1 file as its
# own child and always learns its exit, success or crash, regardless of dot-source scoping -
# the only place this kind of guarantee can actually be made from. For it to find the EXACT
# directory THIS run created - not a PID-keyed wildcard, which review found can delete a live
# sibling's scratch under PID reuse (observed on this repo - see the comment above) - this run writes its own $script:LockRoot path to a small canary file
# named by its own $PID, the same pattern the fix's own regression test
# (run-tests-crash-cleanup.tests.ps1) already uses to avoid the identical hazard. Read and
# deleted by run-tests.ps1 immediately after this process exits, success or crash.
$script:LockRootCanaryPath = Join-Path ([System.IO.Path]::GetTempPath()) "anwisa-tests-canary-$PID.txt"
[System.IO.File]::WriteAllText($script:LockRootCanaryPath, $script:LockRoot, [System.Text.Encoding]::UTF8)

# Owner of the "go away" signal files for port-holder.ps1: previously
# the signal was named only by the port number, in the shared system temp. Under several
# parallel sessions, each running these same checks, the OS reuses ephemeral port numbers
# often enough that one session's cleanup could kill another session's fake listener/port
# holder that happened to land on the same number - the same file is picked up by both
# sessions, because the name doesn't know whose port it is. This variable is passed to child
# fake processes (via inherited environment, same as ANWISA_TEST_REQUEST_FILE)
# and makes the signal addressed: see Get-PortStopFlag below.
$env:ANWISA_TEST_STOP_OWNER_PID = $PID


# Path to a stand-in program in helpers/, picked for the platform running the checks.
#
# Each stand-in is three files, not two. `<name>.ps1` holds the whole behaviour and is never
# selected here; `<name>.cmd` is the Windows launcher (cmd.exe -> powershell.exe), `<name>`
# with no extension is the POSIX launcher (/bin/sh -> pwsh). Launchers exist because the
# scripts under test run their tools as PROGRAMS (`& $GhPath ...`, Process.Start, or a plain
# PATH lookup), and neither platform can start a .ps1 that way. Every check used to hardcode
# the `.cmd` name.
#
# On macOS that hardcode did not fail loudly, it failed absurdly: pwsh hands an unrecognised
# extension to the OS launcher, and the check's output filled with "No application knows how to
# open URL file:///.../fake-gh-merge-pr.cmd (kLSApplicationNotFoundErr)" while every assertion
# about what the fake was supposed to return went red. Measured 2026-08-14: merge-pr,
# gh-reviewer and 17 other files.
#
# --- Why a launcher on POSIX and not a shebang on the .ps1 itself ---------------------------
#
# The obvious fix - `#!/usr/bin/env pwsh` plus +x on `<name>.ps1`, and select that - is wrong,
# and wrong in a way that only shows up as someone else's bug. PowerShell decides HOW to run
# `& $path` from the EXTENSION, not from the +x bit: a path ending in .ps1 is dot-run in the
# CALLER's process however the file starts. Two consequences, both measured on one identical
# body under two names (2026-08-14):
#   - the stand-in's own `$ErrorActionPreference = "Stop"` (fake-gh-reviewer.ps1:29 and
#     others) turns its Write-Error into a terminating error inside
#     the SCRIPT UNDER TEST, jumping straight over that script's own function-scoped
#     "Continue" - the exact stderr trap those scripts have comments about;
#   - its `exit` never becomes the caller's $LASTEXITCODE.
#     .ps1 form: THREW "simulated failure from the stand-in", no exit code.
#     launcher form: LASTEXITCODE = 1, the message captured as ordinary output.
#   That is what left gh-reviewer 5 red of 97 ("refusal text correct, exit code not 1") and
#   another script 1 red of 49 ("guidance never printed, stdout empty"). Fixing those two PRODUCTION
#   scripts instead would have been bending real code around a broken double - the false green
#   their own comments warn about.
#
# --- Why /bin/sh, and why no `exec` ---------------------------------------------------------
#
# The launcher must leave TWO processes, sh -> pwsh, the same topology cmd -> powershell has on
# Windows. proc-cleanup.tests.ps1 asserts that a descendant of a started process exists
# (Get-DescendantProcessIds); one process means no descendant by construction, no matter how
# well the parentage lookup works. Direct children of the started process, measured with a
# long-lived body:
#     <name>.ps1 with a pwsh shebang .... 0
#     <name>    with a pwsh shebang .... 0
#     <name>    with #!/bin/sh, no exec . 1   <- this one
#     <name>    with #!/bin/sh + exec ... 0   (exec replaces sh, collapsing the pair)
#
# A third property comes free and matters: `pwsh -File` passes every argument on as flat text,
# exactly like `%*` in the .cmd. Run in-process instead, PowerShell's argument mode would be in
# charge and a bare `a,b,c` would arrive as a three-element array, not the string "a,b,c".
#
# Windows keeps selecting the `.cmd` byte-for-byte as before; the wrappers are deliberately not
# deleted or rewritten. The `.ps1` bodies are likewise byte-identical to before this branch -
# no shebang, no +x - so nothing invites anyone to run one directly again.
function Get-TestShim([string]$baseName) {
    $dir = Join-Path $PSScriptRoot "helpers"
    if (Test-IsWindowsPlatform) { return (Join-Path $dir "$baseName.cmd") }
    return (Join-Path $dir $baseName)
}


# Same platform split as Get-TestShim, for the two checks that BUILD a stand-in program at run
# time instead of picking one out of helpers/: publish-ci-status's
# always-failing `gh`, and publish-independent-approve-check's `gh` planted on PATH.
#
# $Name must stay extensionless here whenever the caller puts $Directory on PATH: the script
# under test looks the tool up by its real name (`gh`, `git`), and a "gh.ps1" would simply not
# be found. On Windows the .cmd extension is required for the opposite reason - PATHEXT is what
# makes a file executable there, which is also why the extensionless POSIX twin is invisible to
# a Windows PATH lookup and the two can share a directory safely.
#
# $ShBody, not a PowerShell body: these are launchers/one-liners in the same shape as the
# committed ones above, so the two platforms stay symmetrical - a .cmd is interpreted by
# cmd.exe, its twin by /bin/sh, and neither is a PowerShell script that a caller could
# accidentally dot-run in its own process (see Get-TestShim for what that costs).
function New-TestShimFile([string]$Directory, [string]$Name, [string]$BatchBody, [string]$ShBody) {
    New-Item -ItemType Directory -Force -Path $Directory | Out-Null
    if (Test-IsWindowsPlatform) {
        $path = Join-Path $Directory "$Name.cmd"
        Set-Content -LiteralPath $path -Value $BatchBody -Encoding ASCII
        return $path
    }
    $path = Join-Path $Directory $Name
    # UTF-8 without BOM: a BOM sits in front of the `#!` and the kernel then does not see a
    # shebang at all (measured on macOS 15: "No such file or directory", exit 127).
    [System.IO.File]::WriteAllText($path, ("#!/bin/sh`n" + $ShBody + "`n"), (New-Object System.Text.UTF8Encoding($false)))
    & chmod +x $path
    if ($LASTEXITCODE -ne 0) { throw "could not make the stub program $path executable - without the +x bit it will not start, and the check would test the wrong thing (skill dev-process 1.4)." }
    return $path
}

# A directory holding a `git` stand-in that refuses `git worktree remove` the way an OS-level
# failure does (exit 128, "Permission denied" - neither "modified or untracked files" nor
# "locked") and hands every other call to the real git; prepend it to PATH of the child under
# test. Same behaviour on every OS, unlike an open file handle.
function New-RefuseWorktreeRemoveGitShim {
    $real = (Get-Command git -CommandType Application | Select-Object -First 1).Source
    $dir = Join-Path ([System.IO.Path]::GetTempPath()) "rfg-gitshim-$script:RunId-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
    $bat = "@echo off`r`necho %* | findstr /c:`"worktree remove`" >nul && (echo error: failed to delete 'worktree': Permission denied 1>&2 & exit /b 128)`r`n`"$real`" %*"
    $sh = "case `" `$* `" in *`" worktree remove `"*) echo `"error: failed to delete 'worktree': Permission denied`" >&2; exit 128;; esac`nexec '$real' `"`$@`""
    New-TestShimFile $dir 'git' $bat $sh | Out-Null
    return $dir
}

# Separator between PATH entries on this platform: ';' on Windows, ':' on POSIX. Spelled out
# because the two checks that prepend a fake bin directory to PATH had the Windows ';' baked
# into a string; on macOS that turned "<fakedir>;<real PATH>" into one nonsense entry and the
# planted fake was never found.
$script:PathSep = [System.IO.Path]::PathSeparator

# Uses the same host we ourselves are running under: locally that's powershell.exe, in CI - pwsh.
$script:PsExe = (Get-Process -Id $PID).Path

# $ok is intentionally untyped: the check harness must not itself throw if the expression
# returned something other than expected. Such a failure would hide the real cause.
function Test-Case([string]$name, $ok, [string]$detail) {
    # Outside the one Write-Case an -OnlyCase filter selected, an assertion is
    # skipped entirely - not counted, not printed as a failure - so a narrowed run's exit code
    # reflects only the case the caller asked to replay, exactly like the rest of the file never
    # ran (which, for every real cost that mattered - a fixture spun up, a real child process
    # spawned - it did not).
    if (-not $script:CaseActive) { return }
    $script:checks++
    if ($ok) {
        Write-Host "  OK   $name" -ForegroundColor Green
    }
    else {
        Write-Host "  FAIL $name -- $detail" -ForegroundColor Red
        $script:fails++
    }
}

function Write-Case([string]$title) {
    if ($script:OnlyCase) {
        $script:CaseActive = $title.IndexOf($script:OnlyCase, [System.StringComparison]::OrdinalIgnoreCase) -ge 0
        if ($script:CaseActive) { $script:OnlyCaseMatched = $true }
    }
    if (-not $script:CaseActive) { return }
    Write-Host ""
    Write-Host "-- $title" -ForegroundColor Cyan
}

# `New-Item -ItemType Directory -Force -Path <...under $script:LockRoot...>` has
# been observed to throw "Could not find a part of the path" under extremely heavy parallel
# load on this machine (an independent review: a full verify.ps1 -SkipInfraTests:$false
# run alongside roughly 85 concurrent pwsh.exe processes, `swept-dead-pid=26` in the same run) -
# both local-ci-run.tests.ps1 and main-checkout-drift-check.tests.ps1 failed this way, and both (Historical: tag anwisa-2.x-final.)
# re-ran fully green in isolation seconds later. `-Force` already walks and creates the whole
# parent chain in one call, so a throw here means some directory on that chain was transiently
# unavailable at the exact instant of the call (heavy contemporaneous filesystem churn from
# dozens of sibling test runs sharing the same OS temp root), not that the target path is wrong -
# the same class of transient contention Reset-Locks below and Get-FreePort already retry
# around, applied to directory CREATION instead of removal
# or port binding. A bounded retry with a short pause is the correct response, not a special
# case: no test assertion changes, only the false failure this issue reports goes away.
#
# -Action is an injection point for scripts/tests/harness-directory-retry.tests.ps1 only - real
# callers never pass it and get the real New-Item behaviour. A real transient "Could not find a
# part of the path" cannot be reproduced on demand from inside a test file (it needs genuine
# heavy concurrent filesystem contention, the exact thing this issue is about) without either
# flaking the regression itself or reaching for fragile OS-level tricks (drive-letter remapping,
# exclusive locks) that prove the OS's behaviour, not this function's. Injecting a fake failing-
# then-succeeding action proves the retry LOOP itself deterministically instead.
function New-DirectoryWithRetry {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [int]$MaxAttempts = 10,
        [int]$DelayMilliseconds = 200,
        [scriptblock]$Action = { param($p) New-Item -ItemType Directory -Force -Path $p -ErrorAction Stop | Out-Null }
    )
    $lastError = $null
    for ($i = 0; $i -lt $MaxAttempts; $i++) {
        try {
            & $Action $Path
            return
        }
        catch {
            $lastError = $_
            Start-Sleep -Milliseconds $DelayMilliseconds
        }
    }
    throw "New-DirectoryWithRetry: could not create directory '$Path' after $MaxAttempts attempts - last error: $($lastError.Exception.Message)"
}

function Reset-Locks {
    # With retries: a reader may be running alongside the checks, holding the file open -
    # then removal doesn't succeed on the first try, but does on the second.
    for ($i = 0; $i -lt 25; $i++) {
        if (-not (Test-Path $script:LockRoot)) { return }
        try {
            Remove-Item -Recurse -Force $script:LockRoot -ErrorAction Stop
            return
        }
        catch { Start-Sleep -Milliseconds 80 }
    }
    throw "could not clean the check lock directory: $script:LockRoot"
}

# Starts a child process WITHOUT Start-Process.
#
# `Start-Process` in Windows PowerShell collects environment variables into a case-insensitive
# dictionary and throws "Item has already been added" if the environment has both `Path` and
# `PATH` at the same time. That's how the Codex sandbox is set up: for the reviewer, the
# required checks command ran zero checks (third review pass). `Get-ChildItem Env:` fails
# there for the same reason, so fixing the environment via enumeration isn't possible either.
#
# A .NET-level start doesn't build that dictionary as long as StartInfo.Environment is left
# untouched: the child process inherits the parent's environment block as-is. Output
# redirection is done by the child itself - the parent doesn't need to read streams or touch
# the environment.
function Start-Child([string]$command, [string]$outFile, [string]$ExePath) {
    # The whole command is wrapped in a block: without this, `*>` would redirect only the last
    # statement, and the rest of the child process's output would be lost. The exit code is
    # surfaced separately, so the commands themselves must NOT end with `exit`.
    #
    # Considered and NOT applied here: local-ci-run.ps1:
    # 164's reset-`$LASTEXITCODE`-to-`$null`-then-check idiom was tried here and reverted: unlike
    # local-ci-run.ps1's own children (always a "gate" ending in an explicit `exit 0/1/2`, skill
    # dev-process 1.4's own convention), $command here wraps ARBITRARY test-under-test scripts,
    # several of which (measured live: scripts/context-size.ps1, invoked from
    # context-size.tests.ps1) succeed by falling through to end-of-script with no explicit `exit`
    # at all - the exact "residual, accepted ambiguity" local-ci-run.ps1's own Start-ChildCommand
    # comment names for ITS callers, but not accepted here: applying the same idiom made
    # context-size.tests.ps1 report the real gate's own "ok" run as a hard failure (8 of its 46
    # checks), because whatever native command last touched $LASTEXITCODE inside that script's
    # own body (unrelated to its actual success/failure) got exit-coded instead of the intended
    # 0. This helper cannot tell "the command never started" apart from "the command finished
    # normally without ever setting $LASTEXITCODE" the way local-ci-run.ps1's callers can be
    # relied on to - so the bare `exit $LASTEXITCODE` below stays; the real fix is each *.tests.
    # ps1 wrapper (ps1-bom-check.tests.ps1, windows-only-calls-check.tests.ps1 already fixed) or
    # gate script following the explicit-`exit`-always convention, not this shared helper.
    $full = "& { $command } *> '$outFile'; exit `$LASTEXITCODE"
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    # $ExePath lets a caller whose command-under-test itself requires a specific engine (e.g.
    # a `#Requires -Version 7` script) launch that engine explicitly, instead of inheriting
    # whichever engine is running THIS test file: under Windows PowerShell 5.1,
    # a child launched via $script:PsExe would refuse a pwsh-7-only script before any check
    # logic runs (ScriptRequiresUnmatchedPSVersion), the same way it does for a real user
    # invoking .githooks/pre-push. Optional, default unchanged, so every existing caller keeps
    # running under the same engine as the test file itself.
    $exe = if ($ExePath) { $ExePath } else { $script:PsExe }
    $psi.FileName = $exe
    $psi.Arguments = '-NoProfile -ExecutionPolicy Bypass -Command "' + ($full -replace '"', '\"') + '"'
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    # Do NOT touch StartInfo.EnvironmentVariables: a single access and .NET builds exactly the
    # dictionary that all this was rewritten to avoid.
    return [System.Diagnostics.Process]::Start($psi)
}

# Test-harness half of the bounded-wait rule: the wait must be a bounded WaitForExit() "in the
# test cases", not only in run-tests.ps1 itself:
# every *.tests.ps1 file that launches run-tests.ps1 via Start-Child above and then waits on it
# with a bare `.WaitForExit()` has the identical unbounded-wait shape production run-tests.ps1
# already had before its own fix - a hung run-tests.ps1 UNDER TEST blocks the file
# testing it forever, same "mechanism 2" handle-inheritance hazard as everywhere else in this
# suite (run-tests.ps1's own header names it; scripts/lib/infra-tests-watchdog.ps1 already
# fixes it one process-tree level up). Shared here instead of duplicated per call site, same
# reasoning $RemoveChildTestScratch's own comment in run-tests.ps1 gives for keeping one
# definition where PowerShell's own scoping allows it (it does here - no ForEach-Object
# -Parallel `$using:` restriction applies to this file).
#
# Wraps the identical poll-loop shape Invoke-InfraTestsWatchdog uses around its own
# Start-Process call - `Process.WaitForExit(pollMs)` against a wall-clock budget, never a bare
# unbounded `.WaitForExit()` - but around a $Proc the CALLER already started (via Start-Child
# above), not a ScriptPath this function launches itself: Start-Child's own .NET-level start
# (see its own header) is what sidesteps the Codex-sandbox environment-dictionary crash
# Invoke-InfraTestsWatchdog's Start-Process-based launch does not need to avoid in production,
# so this does not call that function directly.
function Wait-ChildBounded([System.Diagnostics.Process]$Proc, [int]$TimeoutSeconds = 300, [double]$PollIntervalSeconds = 1) {
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $pollMs = [int]([math]::Max(200, $PollIntervalSeconds * 1000))
    $timedOut = $false
    while ($true) {
        if ($Proc.WaitForExit($pollMs)) { break }
        if ($sw.Elapsed.TotalSeconds -ge $TimeoutSeconds) {
            $timedOut = $true
            break
        }
    }
    if ($timedOut) {
        # Same reason Invoke-InfraTestsWatchdog's own timeout branch does this: a timed-out
        # run-tests.ps1 under test can still have live descendants (its own nested *.tests.ps1
        # children and their descendants) that nothing else is left to stop once this loop
        # gives up waiting on the top process. Stop-ProcessTreeHard comes from
        # scripts/lib/process-tree.ps1, already dot-sourced near the top of this file.
        try { Stop-ProcessTreeHard $Proc.Id } catch { }
        # Reap it (found on the self-hosted Linux runner): a
        # SIGKILLed process sits as a zombie until its parent - this .NET process, via $Proc -
        # collects the exit status; on Linux, `Get-Process`/`ps` still report a zombie as
        # present until then, which made a caller's own "the killed child no longer exists"
        # assertion race against reaping instead of the actual kill. `WaitForExit()` with no
        # further timeout is safe here: Stop-Process just above already delivered SIGKILL, so
        # this only waits out the kernel's own reap latency, never the fixture's real runtime.
        try { $Proc.WaitForExit(10000) | Out-Null } catch { }
    }
    return [pscustomobject]@{
        TimedOut       = $timedOut
        ElapsedSeconds = [math]::Round($sw.Elapsed.TotalSeconds, 2)
    }
}

# A caller building the command string
# Start-Child runs (see its own header above) needs to leave `run-tests.ps1`'s own named
# parameters (`-OnlyFiles`, `-MaxParallel`, `-FileTimeoutSeconds`) unquoted so they still bind
# by name on the far side - a quoted `'-OnlyFiles'` is read as a positional string instead, not
# a parameter name, PowerShell's own command-line parsing, not a Start-Child quirk. The two
# call sites that needed this (run-tests-crash-cleanup.tests.ps1's Invoke-RunTestsChild,
# verify-coverage.tests.ps1's Invoke-FixtureRunTests) each grew their own `if ($_ -like '-*')`
# check for it - which is wrong on its own terms, not only duplicated: it treats ANY element
# starting with '-' as a parameter name, including a positional value (an -OnlyFiles fixture
# filename, say) that happens to start with a dash. Centralized here as a real whitelist
# against run-tests.ps1's own three parameter names instead of a shape heuristic, matched
# case-insensitively (`-contains` uses `-eq`'s own default string comparison, which is
# case-insensitive - the same case-insensitivity PowerShell's own parameter binder uses to
# match `-OnlyFiles` against `-onlyfiles`), so a value argument that happens to start with '-'
# gets quoted like every other value instead of silently binding as a parameter.
$script:RunTestsParamNames = @('-OnlyFiles', '-MaxParallel', '-FileTimeoutSeconds')

function ConvertTo-RunTestsArgString([string[]]$ExtraArgs) {
    $quoted = $ExtraArgs | ForEach-Object {
        if ($script:RunTestsParamNames -contains $_) { $_ } else { "'$($_ -replace "'", "''")'" }
    }
    return ($quoted -join ' ')
}

function Get-OutPath([string]$name) {
    Join-Path ([System.IO.Path]::GetTempPath()) "anwisa-out-$script:RunId-$name.txt"
}

# Runs a gate script in this same process: a separate pwsh start costs ~8 s on macOS (measured
# in a game repository; moved here from its copy). All streams are collected into text;
# the exit code is the script's own `exit`.
function Invoke-ScriptInProcess([string]$Path, [hashtable]$Params = @{}) {
    $global:LASTEXITCODE = 0
    $saved = $ErrorActionPreference
    try {
        $lines = @(& $Path @Params *>&1 | ForEach-Object { "$_" })
        $code = $global:LASTEXITCODE
    }
    catch {
        $lines = @("$_")
        $code = 1
    }
    finally { $ErrorActionPreference = $saved }
    return [pscustomobject]@{ ExitCode = $code; Output = ($lines -join "`n") }
}

# The "go away" signal file for port-holder.ps1, addressed to a specific owner: previously the path was built only from the port number
# (Join-Path temp "rfg-stop-$port.flag"), and it was written and read by ANY process that
# landed on that number - including one from an ENTIRELY UNRELATED session, if its
# Get-FreePort returned the same number at the same time (ephemeral ports are reused by the
# OS, and under several parallel `verify.ps1` runs that's not rare). One shared path means
# one session's cleanup COULD kill another session's fake listener - a real danger on a shared
# machine with several local sessions, but not confirmed by CI logs (review): the symptom
# previously attributed to this mechanism on CI run 31506744777 (a port that a cleanup path declared free was still being listened on,
# even though the check's port holder should still have been holding the port), is explained
# by the holder's deadline running out (helpers/port-holder.ps1) -
# confirmed by reproduction, not by CI logs. Keying by the check process's PID makes the file
# addressed: another session physically cannot write to OUR path, even if it lands on the
# same port number.
#
# This fix cannot fully remove the risk of port-number collisions (AC-4): "grab a port,
# release it immediately, and reuse the number later" remains an OS-level race - closing it
# completely would require keeping the socket open until actual use, which is a separate
# redesign of every caller (Do Not Change: the resource queue protocol is not being
# revisited). That class of collision is statistically rare (the ephemeral port range is
# wide) and has never been confirmed by logs - same as the "go away" signal collision by port
# number: it remains a real danger on a shared machine with several local sessions (see the
# comment above), but not the mechanism that explains the observed CI failures. Stated plainly, not hidden in a comment only someone reading this
# function would see.
function Get-PortStopFlag([int]$port, [int]$ownerPid) {
    return Join-Path ([System.IO.Path]::GetTempPath()) "rfg-stop-$ownerPid-$port.flag"
}

# A free port for each run: a fixed number meant that two agents running verify.ps1 at the
# same time would interfere with each other - and this same PR introduces parallel work
# (review P2-3).
#
# This used to ask ONLY a TcpListener bound to port 0 (OS auto-assign) and hand
# that number straight back. Windows reserves dynamic port ranges per PROTOCOL for
# Hyper-V/WSL2 (`netsh interface ipv4 show excludedportrange protocol=udp`/`protocol=tcp` -
# 11 UDP ranges and 12 TCP ranges measured on the machine that found this, ~1000 and ~900
# ports respectively, in blocks up to 200 wide, and NOT the same ranges for the two
# protocols); a port the OS just handed out as free for one protocol can still be inside the
# OTHER protocol's excluded ranges, and an explicit bind on that exact number for the other
# protocol then fails with a permissions-style error. That is exactly what a caller binding
# both protocols on one number hit: reproduced 8/8 in a row with the TCP-only check.
#
# Two narrower fixes were tried and measurably failed before this one, both worth recording
# so a future reader does not retry them:
#
#   1. Ask TCP for its auto-assigned port (as before), then explicitly bind UDP on that same
#      number, retrying on failure. Windows' ephemeral-port allocator hands out ports
#      SEQUENTIALLY within one process's short burst of calls (confirmed here: 5 calls in a
#      row returned 51510-51514), so landing anywhere inside a 200-wide UDP-excluded block
#      meant the next 24 sequential candidates were also inside it - 25 retries was not
#      enough to escape a block that wide, and this "fix" reproduced the exact bug it meant
#      to remove.
#   2. Flip the order - ask UDP for its own auto-assigned port (which the allocator itself
#      keeps out of UDP's excluded ranges), then explicitly bind TCP on that number. This
#      measured clean on its own (500/500 solo draws, 320/320 under a synthetic 8-way
#      parallel stress, 200/200 under a synthetic 8-way stress that also holds each port with
#      a real listener) - but failed live under verify.ps1's real up-to-8-way infra tier,
#      because the UDP-assigned candidate can just as easily land inside a TCP-excluded
#      range instead, which is a DIFFERENT set of blocks the UDP allocator never checks.
#      Same sequential-clustering problem, one protocol swapped for the other, not removed.
#
# The actual fix: stop asking either allocator to auto-assign at all, since BOTH kinds of
# auto-assign are clustered/sequential and neither one's exclusion table protects the other
# protocol. Instead pick a candidate port by ordinary randomness across the dynamic/private
# range (49152-65535, the same range Windows carves its exclusions out of) and bind BOTH
# protocols to that one EXACT number explicitly, retrying with a fresh random candidate - not
# the next sequential one - whenever either bind fails. A uniformly random draw cannot get
# stuck walking through one contiguous excluded block the way a sequential allocator does:
# each attempt is an independent roll against the (typically small, single-digit-percent)
# fraction of the range either table excludes, so the odds of several bad draws in a row
# collapse fast (measured after this change: 1000/1000 clean, including under the same
# synthetic 8-way parallel stresses above).
function Get-FreePort {
    $lastError = $null
    for ($attempt = 1; $attempt -le 50; $attempt++) {
        $port = Get-Random -Minimum 49152 -Maximum 65536

        $udp = New-Object System.Net.Sockets.Socket(
            [System.Net.Sockets.AddressFamily]::InterNetwork,
            [System.Net.Sockets.SocketType]::Dgram,
            [System.Net.Sockets.ProtocolType]::Udp)
        try {
            $udp.Bind([System.Net.IPEndPoint]::new([System.Net.IPAddress]::Loopback, $port))
        }
        catch {
            $lastError = $_
            continue
        }
        finally {
            $udp.Close()
        }

        try {
            $l = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, $port)
            $l.Start()
            $l.Stop()
        }
        catch {
            $lastError = $_
            continue
        }

        # A leftover from a previous run of THIS SAME process (same PID) on the same number
        # would kill the fake listener right after start, and the check would fail inexplicably.
        Remove-Item -LiteralPath (Get-PortStopFlag $port $PID) -Force -ErrorAction SilentlyContinue
        return $port
    }
    $detail = if ($lastError) { $lastError.Exception.Message } else { "no error recorded" }
    throw "Get-FreePort: no port free for both UDP and TCP after 50 random attempts. Last error: $detail"
}

# Checks no longer have their own definitions of "is the port listening" and "kill the tree":
# both functions are taken from scripts/lib/ports.ps1 and scripts/lib/process-tree.ps1 - the
# same code that runs in production.
# The fourth review pass found one defect present in three copies at once; a separate copy in
# the harness would mean the checks aren't testing what actually ships to the user.

# Removes exactly whoever is listening on OUR port, not every similar process on the machine.
# Order matters: first what works everywhere (PID from the lock and processes we know about),
# and only then - a system-level lookup of the port owner, which may not exist in the sandbox.
# Returns whether the port ACTUALLY FREED UP, not "whether cleanup pretended to remove it".
# Cleanup that doesn't check the result is exactly the bug that let the fourth review pass get
# green checks with a live listener still running.
#
# First we ASK it to leave, and only then kill it. Fifth review pass: the sandbox has neither
# taskkill, nor CIM, nor WMI - cleanup couldn't kill anything, ports stayed occupied, and the
# run hung until the fake listeners' own timeout. Our fakes know how to leave on their own,
# and check cleanup must not depend on permissions unrelated to what's being tested. A real
# third-party server can't do that - everything below exists for it.
function Stop-PortOwner([int]$port, [int]$knownPid = 0) {
    $stopFile = Get-PortStopFlag $port $PID
    try { [System.IO.File]::WriteAllText($stopFile, "stop") } catch { }
    try {
        if (Wait-PortFree $port 6) { return $true }
    }
    finally { Remove-Item -LiteralPath $stopFile -Force -ErrorAction SilentlyContinue }

    Stop-ProcessTreeHard $knownPid

    if (Wait-PortFree $port 8) { return $true }

    # Didn't help - only now do we ask the system who's holding the port. It doesn't answer
    # everywhere, so this is a fallback path, not the primary one.
    $c = Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue
    foreach ($conn in @($c)) {
        if ($conn.OwningProcess) { Stop-ProcessTreeHard ([int]$conn.OwningProcess) }
    }
    return (Wait-PortFree $port 8)
}

# A port listener that a cleanup path cannot reach through its own process tree: it is a child
# of the CHECK, not of whatever is being cleaned up, so it survives cleanup no matter the
# permissions - which is the consequence the fourth review pass found and the reason this
# exists. It doesn't take the port immediately, only when the signal file appears, so a check
# can require the port to be free first.
function Start-PortHolder([int]$port, [string]$requestFile, [string]$outFile) {
    $holder = Join-Path $PSScriptRoot "helpers\port-holder.ps1"
    # -OwnerPid $PID: PID of THIS (test) process, not the holder - it must listen for the
    # same addressed "go away" signal that Stop-PortOwner writes from this same process (see
    # Get-PortStopFlag).
    return Start-Child "& '$holder' -Port $port -RequestFile '$requestFile' -OwnerPid $PID" $outFile
}

# Git for Windows first, explicit path, not PATH-first: on a lot of dev machines `bash` on
# PATH resolves to the WSL launcher shim at System32\bash.exe, which needs a WSL distro
# installed and treats arguments as Linux paths, not Windows ones - the wrong tool even when
# "found". GitHub's windows-latest runner ships Git for Windows at this same path, so this
# also matches CI, not just this machine. Missing tool = failure, not skip (skill
# dev-process 1.4) - a bash-driven check that silently no-ops proves nothing.
#
# The Program Files roots come from Get-ProgramFilesDirs instead of
# $env:ProgramFiles / $env:ProgramW6432 read inline. Those two variables are Windows-only, so
# on macOS Join-Path was handed $null and threw before the loop even started - which is why
# pr-hygiene.tests.ps1 and pre-push-nothing-to-push.tests.ps1 died without printing a verdict
# at all (measured 2026-08-14: 0 checks reported by either file). On POSIX the helper returns
# an empty array and the loop is simply skipped: there is no Program Files there, and no WSL
# shim to dodge either, so the PATH lookup below is the correct - not the degraded - answer.
# The System32 exclusion stays as written; it cannot match a POSIX path, so it costs nothing.
# The throw stays a throw on every platform: on macOS bash ships at /bin/bash and is always on
# PATH, so "not found" there means the host is broken, not that the check may be skipped.
function Resolve-Bash {
    foreach ($root in (Get-ProgramFilesDirs)) {
        $candidate = Join-Path $root "Git\bin\bash.exe"
        if (Test-Path $candidate) { return $candidate }
    }
    $cmd = Get-Command bash -CommandType Application -ErrorAction SilentlyContinue |
        Where-Object { $_.Source -notmatch '\\System32\\' } |
        Select-Object -First 1
    if ($cmd) { return $cmd.Source }
    throw "bash not found in Program Files\Git\bin or in PATH - without it the bash fixtures (for example deny-main-checkout-writes.tests.ps1) cannot run (skill dev-process 1.4)."
}

# Waits until a condition becomes true, instead of guessing with a fixed pause how long,
# under load, starting a child process or handing a resource to the next one in the queue
# will take. A fixed pause before checking paints the gate red exactly
# when the machine is busier than usual - polling the actual state doesn't do that: it waits
# for the REAL event, not for how long it's supposed to take. Returns the result of the last
# check (true - the condition was met, false - it timed out); the calling code decides what
# to do with that.
function Wait-Condition([scriptblock]$condition, [int]$timeoutSeconds = 30, [int]$intervalMs = 150) {
    $until = (Get-Date).AddSeconds($timeoutSeconds)
    while ($true) {
        if (& $condition) { return $true }
        if ((Get-Date) -ge $until) { return $false }
        Start-Sleep -Milliseconds $intervalMs
    }
}

function Initialize-TestLockRoot {
    New-Item -ItemType Directory -Force -Path $script:LockRoot | Out-Null
}

function Complete-Tests {
    Reset-Locks
    Reset-ExtraCleanupPaths
    Get-ChildItem ([System.IO.Path]::GetTempPath()) -Filter "anwisa-out-$script:RunId-*" -File -ErrorAction SilentlyContinue |
        Remove-Item -Force -ErrorAction SilentlyContinue
    # The happy path never needs run-tests.ps1's canary-reading sweep - this
    # process is about to exit 0/N on its own - but leaving the canary behind would mean a
    # test file run standalone (not through run-tests.ps1) litters %TEMP% with one small file
    # per run forever, so it's removed here too.
    Remove-Item -LiteralPath $script:LockRootCanaryPath -Force -ErrorAction SilentlyContinue
    # An -OnlyCase filter that matched no Write-Case title at all is a caller bug
    # (the same "-OnlyFiles names file(s) that do not exist" contract run-tests.ps1 already
    # enforces) - throwing here turns a stale/typo'd mutation-proof/ manifest command
    # into a loud failure instead of a silent "0 checks, all green" exit 0.
    if ($script:OnlyCase -and -not $script:OnlyCaseMatched) {
        throw "-OnlyCase '$script:OnlyCase' (`$env:ANWISA_HARNESS_ONLY_CASE) matched no Write-Case title in this file - a stale case name is a caller bug, not a clean no-op."
    }
    Write-Host ""
    if ($script:fails -eq 0) {
        Write-Host "checks: $($script:checks), all green" -ForegroundColor Green
    }
    else {
        Write-Host "checks: $($script:checks), failed: $($script:fails)" -ForegroundColor Red
    }
    exit $script:fails
}
