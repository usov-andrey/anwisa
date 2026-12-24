# Self-tests for scripts/hooks/deny-main-checkout-writes.ps1: the machine
# form of gate-canon.md Rule 1 item 5 ("Claude Code hooks (PreToolUse) for agent prohibitions
# currently held only as SKILL.md prose").
#
# Every case here runs the REAL production hook script, unmodified, through the EXACT contract
# Claude Code uses: JSON written to the child process's stdin, exit code + JSON-on-stdout read
# back. This is what AC-1/AC-2's "proven by attempting the action, not by reading config" asks
# for at the script level - see the PR/issue for the second, end-to-end proof (an isolated
# `claude -p` session actually issuing the tool calls).
#
# Fixtures use real, already-existing paths inside THIS repository (its own worktrees, its own
# docs/ directory) rather than a copied/faked repo: the hook derives "the main checkout" from
# its OWN location ($PSScriptRoot inside scripts/hooks/), so pointing it at a fake repo would
# test a different code path than production actually takes. Every "does this path get denied"
# fixture below names a file that does not need to exist - the hook only inspects the PARENT
# directory's git identity, it never opens the target file itself.

. "$PSScriptRoot\_harness.ps1"
. "$PSScriptRoot\helpers\invoke-hook-inproc.ps1"

$hookScript = Join-Path (Join-Path $script:RepoRoot "scripts") (Join-Path "hooks" "deny-main-checkout-writes.ps1")

# pwsh 7 specifically (the hook's own #Requires -Version 7), not whatever engine is running
# THIS test file - same reasoning as pwsh7-requires-check.tests.ps1's Resolve-Pwsh7.
function Resolve-Pwsh7 {
    $cmd = Get-Command pwsh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { return $cmd.Source }
    throw "pwsh (PowerShell 7) was not found on PATH - this hook requires it, and its own tests cannot prove anything without it (skill dev-process 1.4)."
}
$script:Pwsh7Path = Resolve-Pwsh7

# Runs a child process, feeds it stdin text, and captures stdout/stderr/exit code -
# process-level, not `2>&1` under ErrorActionPreference=Stop - the stderr-merge defect class
# on PowerShell 5.1 (per _harness.ps1's own comment on Invoke-CheckUnder).
#
# Split into its own function from what used to be the entire body of
# Invoke-HookWithStdin below, because the BOM defect this exists to dodge (full
# story just below) turned out to be Windows-PS-5.1-specific, not universal - macOS/Linux only
# ever run this file under pwsh 7, which does not have the defect and does not need the
# cmd.exe detour to avoid it. $exePath/$exeArgs (rather than the hardcoded hook path) so
# AC-3's regression case below can point this same routing logic at a tiny byte-dumping helper
# instead of the real hook, and prove the MECHANISM is clean independent of the hook's own
# JSON parsing swallowing evidence of a bad wire.
#
# --- Windows path: temp file + cmd.exe's `<` redirection ------------------------------------
#
# (a reviewer's own reproduction: with this PARENT process's active
# console codepage at 65001, this whole file went 40/40 green to 14/40 red, every failure a
# deny-asserting case, the child's stdout empty - i.e. the hook's own fail-open catch
# swallowing a JSON parse error). Root cause, confirmed by instrumenting the child to dump the
# raw bytes it actually received (`[Console]::OpenStandardInput()`, not the char-based
# `[Console]::In`): merely ACCESSING `$proc.StandardInput` - the StreamWriter .NET's Process
# class constructs around the child's stdin pipe - and then its `.BaseStream`, silently flushes
# a UTF-8 BOM (`EF BB BF`) onto the wire ahead of anything this function itself ever writes,
# regardless of which encoding is used for the actual write (raw `BaseStream.Write` of
# already-BOM-less bytes was tried first and made no difference - measured, not assumed: the
# child's raw byte dump showed `EF BB BF` glued in front of the real payload every time).
# PowerShell 5.1's ProcessStartInfo has no `StandardInputEncoding` property to override this
# (only .NET 5+ does - confirmed directly, `[System.Diagnostics.ProcessStartInfo].GetProperty(
# 'StandardInputEncoding')` returns $null on PS 5.1, non-$null for the Output/Error siblings),
# so there is no supported way to stop .NET's own StreamWriter from injecting that preamble on
# that engine. Routing stdin through a file `cmd.exe` opens and duplicates as the child's stdin
# handle avoids the StreamWriter (and therefore the BOM) entirely - confirmed by the same
# raw-byte instrumentation: byte count and content match the written file exactly, no preamble.
# The temp file itself is written with `UTF8Encoding($false)` (no BOM) and removed once the
# child exits. `cmd.exe` here is safe in a way the header of scripts/detached-push.ps1 warns it
# usually is NOT: that warning is specifically about a DETACHED, fire-and-forget
# child, where an intermediate shell's OWN `>` stdout redirection was found to silently drop
# content. This call is synchronous (`WaitForExit` below, stdout/stderr read through .NET's own
# redirection, not cmd's `>`) and only asks cmd.exe to perform the `<` stdin hookup - a much
# narrower, and separately verified, use of the same shell. This is now Windows-only:
# on macOS/Linux there is a direct, cmd.exe-free fix for the exact same defect class,
# below.
#
# --- macOS/Linux path: $psi.StandardInputEncoding set before Process.Start() ----------------
#
# The BOM bug above is specific to Windows PowerShell 5.1's .NET Framework:
# `ProcessStartInfo.StandardInputEncoding` was ADDED in .NET 5 (confirmed empirically for this
# fix with a two-file reproduction: a parent that sets
# `$psi.StandardInputEncoding = New-Object System.Text.UTF8Encoding($false)` before
# `[System.Diagnostics.Process]::Start($psi)` and writes a plain-ASCII payload through
# `$proc.StandardInput.Write(...)`, and a child that dumps the raw bytes it received via
# `[Console]::OpenStandardInput()` - result: the child's byte count matched the payload's char
# count exactly, no `EF-BB-BF` preamble). macOS/Linux never run Windows PowerShell 5.1 at all -
# pwsh 7 (built on .NET 5+, same as every other engine this project ever runs on those OSes) is
# the ONLY PowerShell that ever executes this file there, so the
# property this fix relies on is always present on the platforms that take this branch. Setting
# it before `Start()` tells .NET's own StreamWriter which encoding to use for the stdin pipe
# instead of letting it fall back to a preamble-emitting default, which is precisely the knob
# PS 5.1 lacks (per the Windows-path comment above) and the reason that engine needs the
# cmd.exe detour at all. `$psi.ArgumentList.Add(...)` (not the `.Arguments` string) for the
# same reason Get-ProgramFilesDirs/Resolve-Bash-style code elsewhere in this project avoids
# hand-quoting: .NET Core's ArgumentList passes each element through as its own argv entry, so
# there is no quoting bug class to introduce here at all - unlike the Windows branch, which
# still has to hand-quote because cmd.exe only understands a single command string. No
# intermediary shell is used or needed on this path (no `/bin/sh`): the whole point of using
# .NET 5+'s `StandardInputEncoding` is that pwsh 7 can talk to the child's stdin pipe directly
# and correctly, with nothing else in between to introduce a BOM, a quoting bug, or a dropped
# byte.
function Invoke-ProcessWithStdin([string]$exePath, [string[]]$exeArgs, [string]$stdinText) {
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)

    if (Test-IsWindowsPlatform) {
        $childCommand = '"' + $exePath + '" ' + (($exeArgs | ForEach-Object {
                    if ($_ -match '[\s"]') { '"' + ($_ -replace '"', '\"') + '"' } else { $_ }
                }) -join ' ')

        $tmpStdin = Join-Path ([System.IO.Path]::GetTempPath()) ("rfg-hook-stdin-$PID-" + [guid]::NewGuid().ToString('N').Substring(0, 8) + ".json")
        [System.IO.File]::WriteAllText($tmpStdin, $stdinText, $utf8NoBom)
        try {
            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = "cmd.exe"
            $psi.Arguments = '/c "' + $childCommand + ' < "' + $tmpStdin + '""'
            $psi.UseShellExecute = $false
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $psi.StandardOutputEncoding = $utf8NoBom
            $psi.StandardErrorEncoding = $utf8NoBom
            $psi.CreateNoWindow = $true
            $proc = [System.Diagnostics.Process]::Start($psi)
            $stdout = $proc.StandardOutput.ReadToEnd()
            $stderr = $proc.StandardError.ReadToEnd()
            $proc.WaitForExit()
            return [pscustomobject]@{ ExitCode = $proc.ExitCode; Stdout = $stdout; Stderr = $stderr }
        }
        finally {
            Remove-Item -LiteralPath $tmpStdin -Force -ErrorAction SilentlyContinue
        }
    }

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $exePath
    foreach ($a in $exeArgs) { $psi.ArgumentList.Add($a) }
    $psi.UseShellExecute = $false
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardInputEncoding = $utf8NoBom
    $psi.StandardOutputEncoding = $utf8NoBom
    $psi.StandardErrorEncoding = $utf8NoBom
    $psi.CreateNoWindow = $true
    $proc = [System.Diagnostics.Process]::Start($psi)
    $proc.StandardInput.Write($stdinText)
    $proc.StandardInput.Close()
    $stdout = $proc.StandardOutput.ReadToEnd()
    $stderr = $proc.StandardError.ReadToEnd()
    $proc.WaitForExit()
    return [pscustomobject]@{ ExitCode = $proc.ExitCode; Stdout = $stdout; Stderr = $stderr }
}

# Runs the hook as Claude Code itself would: a child process, JSON written to its stdin, exit
# code and stdout JSON read back.
# The first $script:RealProcessCases calls go through a real child pwsh (the exact stdin/stdout/
# exit-code contract, BOM included); the rest run in-process (one pwsh per case made
# this file one of the slowest infra tests). See scripts/tests/helpers/invoke-hook-inproc.ps1 for
# what the in-process runner does and does not reproduce.
$script:RealProcessCases = 3
function Invoke-HookWithStdin([string]$jsonInput) {
    if ($script:RealProcessCases -gt 0) {
        $script:RealProcessCases--
        return Invoke-ProcessWithStdin $script:Pwsh7Path @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $hookScript) $jsonInput
    }
    return Invoke-HookInProcess -HookPath $hookScript -StdinText $jsonInput
}

# --- AC-3: the stdin-routing MECHANISM itself is proven BOM-free, on both -------
# platforms, independent of the hook's own JSON parsing.
#
# Every case above proves this only indirectly, through the hook's PARSED verdict - a BOM
# ahead of the JSON would usually show up as a fail-open "allowed" (the hook's own catch
# swallowing a parse error), but a case that legitimately expects "allowed" anyway couldn't
# tell a clean wire from a corrupted one silently landing on the same verdict by accident. This
# case instead points Invoke-ProcessWithStdin (the shared routing function both the Windows
# cmd.exe branch and the macOS/Linux direct-StandardInputEncoding branch live in) at a tiny
# helper - scripts/tests/helpers/stdin-byte-dump.ps1 - whose only job is to echo back the exact
# hex of whatever bytes it received on stdin, and compares that against the hex .NET's own
# `Encoding.UTF8.GetBytes` produces for the same string, which is guaranteed BOM-less (unlike a
# StreamWriter's `GetPreamble()`-driven write, `Encoding.UTF8.GetBytes(string)` never emits a
# preamble). A single shared case rather than one Windows-only and one macOS-only: this is
# exactly the same routing function on both platforms, and the point is that BOTH branches meet
# the same bar, not that each platform is trusted to police its own.
Write-Case "Invoke-ProcessWithStdin delivers stdin bytes with no BOM (or any other extra byte) on either platform (regression for the stdin BOM defect class)"
$dumpScriptPath = Join-Path $PSScriptRoot (Join-Path "helpers" "stdin-byte-dump.ps1")
$markerText = "no-bom-marker-issue-505"
$dumpResult = Invoke-ProcessWithStdin $script:Pwsh7Path @('-NoProfile', '-File', $dumpScriptPath) $markerText
$expectedHex = [BitConverter]::ToString([System.Text.Encoding]::UTF8.GetBytes($markerText)).Replace("-", "")
Test-Case "exit 0" ($dumpResult.ExitCode -eq 0) $dumpResult.Stderr
Test-Case "stdin bytes match exactly, no BOM or other preamble" ($dumpResult.Stdout.Trim() -eq $expectedHex) ("expected " + $expectedHex + " got " + $dumpResult.Stdout)

function New-ToolUseJson([string]$toolName, [hashtable]$toolInput, [string]$cwd = $script:RepoRoot) {
    $payload = [ordered]@{
        session_id      = "test-session"
        transcript_path  = "test-transcript"
        cwd              = $cwd
        hook_event_name  = "PreToolUse"
        tool_name        = $toolName
        tool_input       = $toolInput
        tool_use_id      = "toolu_test"
    }
    return ($payload | ConvertTo-Json -Depth 6 -Compress)
}

function Test-IsDenied($result) {
    if ($result.ExitCode -ne 0) { return $false }
    if ([string]::IsNullOrWhiteSpace($result.Stdout)) { return $false }
    try {
        $parsed = $result.Stdout | ConvertFrom-Json
        return $parsed.hookSpecificOutput.permissionDecision -eq "deny"
    }
    catch { return $false }
}

function Test-IsAllowed($result) {
    if ($result.ExitCode -ne 0) { return $false }
    if ([string]::IsNullOrWhiteSpace($result.Stdout)) { return $true }
    try {
        $parsed = $result.Stdout | ConvertFrom-Json
        return $parsed.hookSpecificOutput.permissionDecision -ne "deny"
    }
    catch { return $true }
}

# --- orphan reaping --------------------------------------------------------------
#
# This file creates a REAL worktree in the shared main checkout on every run (see the fixture
# comment further down for why that has to be real, not faked). A run that gets killed - not an
# uncaught exception inside THIS process, an external kill: session death, a stalled/hung host
# reaped by an outside watchdog, Ctrl-C - never executes another line of its own code, so nothing
# this file's own error handling could do would ever run for that case (the same finding
# run-tests-crash-cleanup.tests.ps1 documents for a `trap`: code cannot save you from not
# running at all). The only place a fix for THAT case can live is a LATER run's own startup,
# reaping what an earlier, now-dead run left behind - the same shape run-tests.ps1's scratch sweep
# already uses (age-gated there; PID-liveness-gated here, because the name
# itself carries a PID that is directly checkable, so there is no need to guess at an age
# cutoff: orphan status is computed, not assumed.
#
# Orphan identity: this file's own worktree name is `deny-main-checkout-writes-test-<PID>-
# <guid8>` ($script:TestWorktreeName further below - PID first, so an orphan is identifiable
# without also needing to remember which run created it). A worktree matching that shape whose
# embedded PID is not a currently-running process was left behind by a run that never reached
# its own cleanup - by construction, since this file always removes its OWN worktree before
# exiting normally (see the try/finally around the fixture body below).

# Is the given PID a live, running process right now? PID reuse by an unrelated process after
# the original one exited is the one failure mode this can never fully rule out (same caveat
# scripts/lib/proc.ps1's own Get-DescendantProcessIds documents for the identical class of
# check) - accepted here for the same reason: the window between "a test run's process exits"
# and "the OS hands that exact PID to something else" is short relative to how long an orphan
# worktree actually sits around before some run reaps it, and the cost of getting it wrong once
# in a rare race is a single skipped reap, not a wrong deletion (a live, unrelated process never
# gets touched - only the WORKTREE ENTRY is removed, never any process).
# `git worktree list --porcelain` prints paths with forward slashes even on Windows, while
# every path this file builds itself uses `Join-Path` (backslash-separated on Windows) - a
# byte-for-byte `-eq` between the two would never match, even for the exact same directory.
# Normalizing both sides through this before any comparison (never for filesystem calls, which
# accept either separator on Windows and need the native one on POSIX) is cheaper and more
# obviously correct than teaching every call site to compare paths some other way.
function Get-ComparablePath([string]$Path) {
    return $Path.Replace('\', '/').TrimEnd('/')
}

function Test-PidAlive([int]$ProcessId) {
    if ($ProcessId -le 0) { return $false }
    try {
        Get-Process -Id $ProcessId -ErrorAction Stop | Out-Null
        return $true
    }
    catch { return $false }
}

# Every worktree directly under the main checkout's .claude/worktrees whose name matches this
# file's own naming scheme, with its embedded PID parsed out. `git worktree list --porcelain`
# (not plain `git worktree list`) because the plain form's column widths depend on the longest
# path currently listed - not safe to parse positionally, and porcelain is the format this
# repo's own scripts already standardize on for exactly that reason.
function Get-DenyTestWorktreeEntries {
    param([Parameter(Mandatory)][string]$MainCheckoutRoot)

    $lines = @(& git -C $MainCheckoutRoot worktree list --porcelain 2>$null)
    $entries = @()
    $currentPath = $null
    foreach ($line in $lines) {
        if ($line -match '^worktree (.+)$') {
            $currentPath = $Matches[1]
            continue
        }
        if ($line -eq '') {
            if ($currentPath) {
                $name = Split-Path -Leaf $currentPath
                if ($name -match '^deny-main-checkout-writes-test-(\d+)-[0-9a-fA-F]{8}$') {
                    $entries += [pscustomobject]@{ Path = $currentPath; ProcessId = [int]$Matches[1] }
                }
            }
            $currentPath = $null
        }
    }
    # `git worktree list --porcelain` does not guarantee a trailing blank line after the LAST
    # entry - handle one still pending when the output ends.
    if ($currentPath) {
        $name = Split-Path -Leaf $currentPath
        if ($name -match '^deny-main-checkout-writes-test-(\d+)-[0-9a-fA-F]{8}$') {
            $entries += [pscustomobject]@{ Path = $currentPath; ProcessId = [int]$Matches[1] }
        }
    }
    return $entries
}

# Removes exactly one such worktree entry, best-effort. `$ErrorActionPreference = "Continue"`
# for the two native git calls - same reason as the pre-existing same-PID defensive block below:
# both subcommands write an informational line to stderr, which PS 5.1 with EAP=Stop would
# otherwise turn into a terminating NativeCommandError before the `2>$null` redirect gets a
# chance to discard it.
function Remove-DenyTestWorktree {
    param([Parameter(Mandatory)][string]$MainCheckoutRoot, [Parameter(Mandatory)][string]$Path)

    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        & git -C $MainCheckoutRoot worktree remove --force $Path 2>$null | Out-Null
        if (Test-Path -LiteralPath $Path) {
            Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
    finally { $ErrorActionPreference = $prevEap }
}

# The actual reap: every matching worktree entry whose embedded PID is not alive right now gets
# removed, regardless of which earlier run created it - "the next run cleans up", not "a run
# cleans up after itself". Returns the list of paths actually reaped,
# so a caller can assert on what happened rather than just on the absence of a specific one
# (AC-3/AC-4 below use this).
function Remove-OrphanedDenyTestWorktrees {
    param([Parameter(Mandatory)][string]$MainCheckoutRoot)

    $reaped = @()
    foreach ($entry in (Get-DenyTestWorktreeEntries -MainCheckoutRoot $MainCheckoutRoot)) {
        if (-not (Test-PidAlive $entry.ProcessId)) {
            Remove-DenyTestWorktree -MainCheckoutRoot $MainCheckoutRoot -Path $entry.Path
            $reaped += $entry.Path
        }
    }
    if ($reaped.Count -gt 0) {
        $prevEap = $ErrorActionPreference
        $ErrorActionPreference = "Continue"
        try { & git -C $MainCheckoutRoot worktree prune 2>$null | Out-Null }
        finally { $ErrorActionPreference = $prevEap }
    }
    return $reaped
}

# --- fixtures --------------------------------------------------------------------------------

$script:FixtureRoot = Join-Path $script:LockRoot "deny-main-checkout-writes-scratch"
New-Item -ItemType Directory -Force -Path $script:FixtureRoot | Out-Null

# $script:RepoRoot (from _harness.ps1) is THIS test file's own worktree root when the suite
# runs from a worktree (e.g. during this very task's own worker cycle) - NOT the physical main
# checkout. The hook under test resolves "the main checkout" independently, via
# `git rev-parse --git-common-dir` from its own script location, which is correct from ANY
# worktree since they all share one physical .git inside the main checkout. Fixtures below
# must resolve the SAME way, or a run from inside a worktree would silently test the wrong
# path (this was caught empirically: run from worker-418's own worktree, the naive
# `Join-Path $script:RepoRoot "docs\..."` pointed inside the worktree, not the main checkout).
$script:GitCommonDir = (& git -C $script:RepoRoot rev-parse --path-format=absolute --git-common-dir).Trim()
$script:MainCheckoutRoot = Split-Path -Parent $script:GitCommonDir

# Reap whatever an earlier, killed run of THIS file left behind, before doing
# anything else that touches the main checkout's worktree list. Runs on every invocation, not
# just when something is actually found - the whole point is that a clean run costs one cheap
# `git worktree list --porcelain` and reaps nothing, while a run that follows a killed one reaps
# without needing to know it followed one.
$script:ReapedOrphanWorktrees = @(Remove-OrphanedDenyTestWorktrees -MainCheckoutRoot $script:MainCheckoutRoot)
if ($script:ReapedOrphanWorktrees.Count -gt 0) {
    Write-Host ("[deny-main-checkout-writes] reaped " + $script:ReapedOrphanWorktrees.Count + " orphaned test worktree(s) left by a previous killed run: " + ($script:ReapedOrphanWorktrees -join ", "))
}

# A path that resolves inside THIS repo's main checkout, outside any worktree. Parent (docs/)
# already exists in the real repo; the target file itself is never touched by the hook. Built
# through nested Join-Path calls, not a literal backslash: on POSIX, Join-Path
# does not treat `\` as a separator, so a baked-in `"docs\name.md"` becomes one filename
# containing a literal backslash rather than a path - this file's own hook-under-test avoids
# exactly this (`Join-Path (Join-Path $mainRoot ".claude") "worktrees"` in
# deny-main-checkout-writes.ps1), which the fixture that is supposed to exercise it did not.
$script:MainCheckoutTarget = Join-Path (Join-Path $script:MainCheckoutRoot "docs") "hook-test-fixture-does-not-exist.md"

# A path inside a REAL worktree of this same repo - proving the worktree carve-out is exercised
# through the hook's actual logic (git-common-dir match, then the .claude/worktrees prefix
# check), not through the "target directory doesn't exist at all" fail-open branch of
# Get-GitCommonDir. The previous fixture pointed at worker-418's own worktree,
# reasoning "this very task's own worktree - proves the worktree carve-out, not a fabricated
# one" - true only for the run that wrote it. Every worker's cleanup deletes its own worktree
# as a routine last step (worker.md step 7), worker-418 included; once gone,
# Get-GitCommonDir's `Test-Path -LiteralPath $anchorDir` guard returns $null before `git
# rev-parse` is ever called, Test-PathInsideMainCheckout returns $false, and the case reads
# "allowed" for a reason that has nothing to do with the worktree carve-out - it would read
# the same for ANY nonexistent directory, worktree-shaped or not. A worktree this file creates
# and destroys itself, per-PID like $script:UnrelatedRepoDir/$script:NoGitDir just below, can't
# go stale between the run that wrote the fixture and the run that reads it - there is no other
# run in between. Detached HEAD, no branch, so it never collides with a real feature branch.
# $script:RunId (PID + GUID), not bare $PID: the defensive same-name cleanup just
# below only protects against THIS run's own PID being reused by a later, unrelated run - it
# does nothing for two runs whose lifetimes might overlap in the brief window between one
# process exiting and its PID being freed. A GUID suffix removes the shared name entirely.
$script:TestWorktreeName = "deny-main-checkout-writes-test-$script:RunId"
$script:TestWorktreeDir = Join-Path (Join-Path $script:MainCheckoutRoot ".claude") (Join-Path "worktrees" $script:TestWorktreeName)
$script:TestWorktreeCreated = $false

# Defensive: a same-PID leftover from a previous run of this file that crashed before its own
# cleanup (see the bottom of this file) ran would make `git worktree add` refuse to reuse the
# path - clear it first. `2>$null` (redirect only, not `2>&1`/`*>` merge into the success
# stream) - the same distinction _harness.ps1 documents at its own `git init -q 2>$null` call
# just below, and the one that matters under
# $ErrorActionPreference = "Stop" on PowerShell 5.1.
#
# `2>$null` alone is not enough here: both `git worktree` subcommands below print
# an informational line to stderr ("Preparing worktree ..." / worktree removal notices), and
# under PowerShell 5.1 with $ErrorActionPreference = "Stop" (set at script scope), a native
# command's stderr write is wrapped into a terminating NativeCommandError at the moment it is
# written - before the `2>$null` redirect gets a chance to discard it. pwsh 7 does not do this,
# which is why this file was green under pwsh 7 and red (14/40, no diagnostic beyond the crash)
# under PowerShell 5.1. The fix: lower
# $ErrorActionPreference to "Continue" for just these two native calls, then restore it.
$script:PrevEap = $ErrorActionPreference
$ErrorActionPreference = "Continue"
try {
    if (Test-Path -LiteralPath $script:TestWorktreeDir) {
        & git -C $script:MainCheckoutRoot worktree remove --force $script:TestWorktreeDir 2>$null | Out-Null
        Remove-Item -LiteralPath $script:TestWorktreeDir -Recurse -Force -ErrorAction SilentlyContinue
    }
    # --no-checkout: under sandbox.enabled (mac), a full checkout here fails, because
    # it would materialize every tracked file into the new worktree - including this repo's own
    # root .mcp.json - and Claude Code's sandbox denies any write to a path NAMED .mcp.json,
    # regardless of location, not specifically writes into .claude/worktrees or the main checkout.
    # --no-checkout skips populating any tracked file at all, which this fixture never needed
    # anyway (the comment at the top of this file already establishes the hook never opens the
    # target file, only inspects the parent directory's git identity).
    & git -C $script:MainCheckoutRoot worktree add --no-checkout --detach $script:TestWorktreeDir HEAD 2>$null | Out-Null
}
finally {
    $ErrorActionPreference = $script:PrevEap
}
if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $script:TestWorktreeDir)) {
    throw ("failed to create the temporary worktree fixture for the worktree " +
        "carve-out case - without it, nothing proves that writes into a real worktree are " +
        "allowed (skill dev-process 1.4).")
}
$script:TestWorktreeCreated = $true

# Everything from here to Complete-Tests runs inside try/finally so that an
# uncaught exception ANYWHERE in this file's own body (a bad assertion helper, a command that
# throws under $ErrorActionPreference = "Stop") still removes this run's OWN worktree before the
# process unwinds - "abnormal completion" in the sense of an in-process error, not an external
# kill (nothing in-process can run after that; AC-1's reap above is the defense for THAT case,
# proven separately by mutation in the AC-3 case near the end of this file). Deliberately NOT
# reindented (every line below keeps its pre-existing column) to keep this change reviewable as
# a diff, not a whole-file reformat.
try {

$script:WorktreeTarget = Join-Path $script:TestWorktreeDir "hook-test-fixture-does-not-exist.md"

# An unrelated repo, freshly initialized under the per-PID scratch root - proves this hook
# never reaches outside the ONE repo it lives in.
$script:UnrelatedRepoDir = Join-Path $script:FixtureRoot "unrelated-repo"
New-Item -ItemType Directory -Force -Path $script:UnrelatedRepoDir | Out-Null
& git -C $script:UnrelatedRepoDir init -q 2>$null | Out-Null
$script:UnrelatedRepoTarget = Join-Path $script:UnrelatedRepoDir "somefile.md"

# No git ancestry at all - proves the fail-open path for a target with no repo.
$script:NoGitDir = Join-Path $script:FixtureRoot "no-git"
New-Item -ItemType Directory -Force -Path $script:NoGitDir | Out-Null
$script:NoGitTarget = Join-Path $script:NoGitDir "somefile.md"

# --- Edit/Write: main checkout is denied, worktree/elsewhere is allowed --------------------

Write-Case "Edit into the main checkout (outside any worktree) is denied"
$r1 = Invoke-HookWithStdin (New-ToolUseJson "Edit" @{ file_path = $script:MainCheckoutTarget; old_str = "a"; new_str = "b" })
Test-Case "denied" (Test-IsDenied $r1) $r1.Stdout
Test-Case "reason names the incident" ($r1.Stdout -match 'several minutes on 2026-08-15') $r1.Stdout

Write-Case "Write into the main checkout (outside any worktree) is denied"
$r2 = Invoke-HookWithStdin (New-ToolUseJson "Write" @{ file_path = $script:MainCheckoutTarget; content = "x" })
Test-Case "denied" (Test-IsDenied $r2) $r2.Stdout

$stateRuns = Join-Path (Join-Path $script:MainCheckoutRoot ".state") "runs"
$docsDir = Join-Path $script:MainCheckoutRoot "docs"
# The hook fails open when the target's parent does not exist (no git ancestry), so these
# directories must exist on every host, CI included.
New-Item -ItemType Directory -Force -Path $stateRuns, $docsDir | Out-Null
Write-Case "Write of the run's PR body / title file under <main>/.state/runs is allowed"
$rBody = Invoke-HookWithStdin (New-ToolUseJson "Write" @{ file_path = (Join-Path $stateRuns "loop-claude-w1-1.pr-body.md"); content = "x" })
Test-Case "pr-body allowed" (Test-IsAllowed $rBody) $rBody.Stdout
$rTitle = Invoke-HookWithStdin (New-ToolUseJson "Write" @{ file_path = (Join-Path $stateRuns "loop-claude-w1-1.pr-title.txt"); content = "x" })
Test-Case "pr-title allowed" (Test-IsAllowed $rTitle) $rTitle.Stdout

Write-Case "Any other file under .state/runs, or a pr-body name elsewhere in the main checkout, stays denied"
$rOther = Invoke-HookWithStdin (New-ToolUseJson "Write" @{ file_path = (Join-Path $stateRuns "loop-claude-w1-1.outcome.json"); content = "x" })
Test-Case "outcome.json denied" (Test-IsDenied $rOther) $rOther.Stdout
$rElsewhere = Invoke-HookWithStdin (New-ToolUseJson "Write" @{ file_path = (Join-Path $docsDir "x.pr-body.md"); content = "x" })
Test-Case "pr-body outside .state/runs denied" (Test-IsDenied $rElsewhere) $rElsewhere.Stdout

Write-Case "Edit into an existing worktree of this same repo is allowed"
$r3 = Invoke-HookWithStdin (New-ToolUseJson "Edit" @{ file_path = $script:WorktreeTarget; old_str = "a"; new_str = "b" })
Test-Case "allowed" (Test-IsAllowed $r3) $r3.Stdout

Write-Case "Codex apply_patch from the main checkout is denied"
$rCodexMain = Invoke-HookWithStdin (New-ToolUseJson "apply_patch" @{ command = "*** Begin Patch`n*** Update File: fixture.txt" } -cwd $script:MainCheckoutRoot)
Test-Case "denied" (Test-IsDenied $rCodexMain) $rCodexMain.Stdout
Test-Case "reason names apply_patch" ($rCodexMain.Stdout -match 'apply_patch') $rCodexMain.Stdout

Write-Case "the same Codex apply_patch payload from an isolated worktree is allowed"
$rCodexWorktree = Invoke-HookWithStdin (New-ToolUseJson "apply_patch" @{ command = "*** Begin Patch`n*** Update File: fixture.txt" } -cwd $script:TestWorktreeDir)
Test-Case "allowed" (Test-IsAllowed $rCodexWorktree) $rCodexWorktree.Stdout

Write-Case "Write into an unrelated repo entirely is allowed (out of this hook's scope)"
$r4 = Invoke-HookWithStdin (New-ToolUseJson "Write" @{ file_path = $script:UnrelatedRepoTarget; content = "x" })
Test-Case "allowed" (Test-IsAllowed $r4) $r4.Stdout

Write-Case "Write into a path with no git ancestry at all is allowed (fail-open)"
$r5 = Invoke-HookWithStdin (New-ToolUseJson "Write" @{ file_path = $script:NoGitTarget; content = "x" })
Test-Case "allowed" (Test-IsAllowed $r5) $r5.Stdout

Write-Case "A tool this hook does not cover (Read) is never denied, even for a main-checkout path"
$r6 = Invoke-HookWithStdin (New-ToolUseJson "Read" @{ file_path = $script:MainCheckoutTarget })
Test-Case "allowed" (Test-IsAllowed $r6) $r6.Stdout

# --- Bash: relative-literal .NET File I/O is denied, everything else is allowed -------------

Write-Case "Bash command with a bare relative literal in [System.IO.File]::ReadAllText is denied"
$cmd1 = "pwsh -Command `"[System.IO.File]::ReadAllText('.githooks/pre-push')`""
$r7 = Invoke-HookWithStdin (New-ToolUseJson "Bash" @{ command = $cmd1 })
Test-Case "denied" (Test-IsDenied $r7) $r7.Stdout
Test-Case "reason names the method" ($r7.Stdout -match 'ReadAllText') $r7.Stdout

Write-Case "Bash command with [IO.File] (no System. prefix) and a relative literal is denied"
$cmd2 = "pwsh -Command `"[IO.File]::WriteAllText('relative/path.txt', 'x')`""
$r8 = Invoke-HookWithStdin (New-ToolUseJson "Bash" @{ command = $cmd2 })
Test-Case "denied" (Test-IsDenied $r8) $r8.Stdout

Write-Case "Bash command with a Windows drive-absolute literal path is allowed"
$cmd3 = "pwsh -Command `"[System.IO.File]::ReadAllText('D:\work\anwisa\.githooks\pre-push')`""
$r9 = Invoke-HookWithStdin (New-ToolUseJson "Bash" @{ command = $cmd3 })
Test-Case "allowed" (Test-IsAllowed $r9) $r9.Stdout

Write-Case "Bash command with a POSIX-absolute literal path is allowed"
$cmd4 = "pwsh -Command `"[System.IO.File]::ReadAllText('/Users/user/repo/.githooks/pre-push')`""
$r10 = Invoke-HookWithStdin (New-ToolUseJson "Bash" @{ command = $cmd4 })
Test-Case "allowed" (Test-IsAllowed $r10) $r10.Stdout

Write-Case "Bash command using a variable (this repo's own real style) is allowed"
$cmd5 = "pwsh -Command `"`$tmp = Join-Path `$root 'x.txt'; [System.IO.File]::WriteAllText(`$tmp, 'x')`""
$r11 = Invoke-HookWithStdin (New-ToolUseJson "Bash" @{ command = $cmd5 })
Test-Case "allowed" (Test-IsAllowed $r11) $r11.Stdout

Write-Case "Ordinary git commands (incl. the sanctioned way to create a worktree) are never blocked"
$r12 = Invoke-HookWithStdin (New-ToolUseJson "Bash" @{ command = "git fetch origin" })
Test-Case "allowed: git fetch" (Test-IsAllowed $r12) $r12.Stdout
$r13 = Invoke-HookWithStdin (New-ToolUseJson "Bash" @{ command = "git worktree add .claude/worktrees/worker-999 -b feature/x origin/main" })
Test-Case "allowed: git worktree add" (Test-IsAllowed $r13) $r13.Stdout

# --- shape (c): git/write ops with the session's OWN cwd already inside the main -----------------
# checkout - the mechanism the dispatcher found by hand on 2026-08-25 (two BOM-only empty
# files where the PR had 170/141-line real ones, plus a stale tracked test file, silently
# invisible to shapes (a)/(b) above, which never look at `cwd` at all). Every case below sets
# `cwd` explicitly to $script:MainCheckoutRoot - the real payload contract (New-ToolUseJson's
# default cwd is this test file's own worktree, which is why the "ordinary git" cases just
# above stay allowed even though they run `git fetch`/`git worktree add`, both still allowed
# under shape (c) too, proven again below at main-checkout cwd specifically).

Write-Case "git checkout of a path, run with cwd already the main checkout, is denied (matches the stale-tracked-file symptom)"
$r36 = Invoke-HookWithStdin (New-ToolUseJson "Bash" @{ command = "git checkout HEAD~5 -- scripts/tests/blocked-triage-check.tests.ps1" } -cwd $script:MainCheckoutRoot)
Test-Case "denied" (Test-IsDenied $r36) $r36.Stdout
Test-Case "reason cites the worker.md step 2 rule" ($r36.Stdout -match 'worker\.md step 2') $r36.Stdout

Write-Case "git stash pop, run with cwd already the main checkout, is denied"
$r37 = Invoke-HookWithStdin (New-ToolUseJson "PowerShell" @{ command = "git stash pop" } -cwd $script:MainCheckoutRoot)
Test-Case "denied" (Test-IsDenied $r37) $r37.Stdout

Write-Case "git reset --hard, run with cwd already the main checkout, is denied"
$r38 = Invoke-HookWithStdin (New-ToolUseJson "Bash" @{ command = "git reset --hard origin/main" } -cwd $script:MainCheckoutRoot)
Test-Case "denied" (Test-IsDenied $r38) $r38.Stdout

Write-Case "Set-Content with a bare relative path, run with cwd already the main checkout, is denied (matches the 4-byte-BOM-only-file symptom)"
$r39 = Invoke-HookWithStdin (New-ToolUseJson "PowerShell" @{ command = "Set-Content -Path 'scripts/lib/verify-scope.ps1' -Value ''" } -cwd $script:MainCheckoutRoot)
Test-Case "denied" (Test-IsDenied $r39) $r39.Stdout

Write-Case "New-Item -ItemType File, run with cwd already the main checkout, is denied"
$r40 = Invoke-HookWithStdin (New-ToolUseJson "PowerShell" @{ command = "New-Item -ItemType File -Path 'scripts/tests/verify-scope.tests.ps1' -Force" } -cwd $script:MainCheckoutRoot)
Test-Case "denied" (Test-IsDenied $r40) $r40.Stdout

Write-Case "Out-File, run with cwd already the main checkout, is denied"
$r41 = Invoke-HookWithStdin (New-ToolUseJson "PowerShell" @{ command = "'' | Out-File -FilePath scripts/lib/verify-scope.ps1" } -cwd $script:MainCheckoutRoot)
Test-Case "denied" (Test-IsDenied $r41) $r41.Stdout

# --- shape (c) extension: shell output redirection, cwd-scoped -----------------------------
#
# The recorded incident: cwd already the main checkout, a redirect (`cmd > path`) whose
# `path` was assembled with the wrong platform's separators, landing a zero-length garbled file
# straight in the main checkout - shapes (a)/(b) never saw it (neither reads `cwd`, and it was
# never an absolute-looking `[System.IO.File]::...` literal), only found after the fact by
# main-checkout-drift-check.ps1. Baseline proof (AC-1, run against the hook BEFORE this fix, (Historical: tag anwisa-2.x-final.)
# recorded in the PR/issue, not repeated as a test case here since the fix below makes the
# pre-fix behavior unreproducible against the current script): the exact payload in the first
# case just below used to come back allowed (no deny JSON at all).

Write-Case "a bare stdout redirect ('>') to a real-looking target, run with cwd already the main checkout, is denied (first recorded hit of the redirection gap)"
$r49 = Invoke-HookWithStdin (New-ToolUseJson "Bash" @{ command = "echo test > .issue36-repro.txt" } -cwd $script:MainCheckoutRoot)
Test-Case "denied" (Test-IsDenied $r49) $r49.Stdout
Test-Case "reason states the no-redirect rule" ($r49.Stdout -match 'redirect output in the main') $r49.Stdout

Write-Case "an append redirect ('>>') to a real-looking target, run with cwd already the main checkout, is denied"
$r50 = Invoke-HookWithStdin (New-ToolUseJson "PowerShell" @{ command = "'x' >> notes.log" } -cwd $script:MainCheckoutRoot)
Test-Case "denied" (Test-IsDenied $r50) $r50.Stdout

Write-Case "the fd-numbered stderr-discard idiom (2>`$null), run with cwd already the main checkout, stays allowed - this project's own routine idiom (_harness.ps1 and nearly every gate script)"
$r51 = Invoke-HookWithStdin (New-ToolUseJson "Bash" @{ command = 'git worktree list --porcelain 2>$null' } -cwd $script:MainCheckoutRoot)
Test-Case "allowed" (Test-IsAllowed $r51) $r51.Stdout

Write-Case "2>&1 (merge stderr into stdout, no file target at all), run with cwd already the main checkout, stays allowed"
$r52 = Invoke-HookWithStdin (New-ToolUseJson "Bash" @{ command = "git fetch origin 2>&1" } -cwd $script:MainCheckoutRoot)
Test-Case "allowed" (Test-IsAllowed $r52) $r52.Stdout

Write-Case "an explicit redirect to the null device ('> `$null'), run with cwd already the main checkout, stays allowed - not a real write target"
$r53 = Invoke-HookWithStdin (New-ToolUseJson "PowerShell" @{ command = 'echo x > $null' } -cwd $script:MainCheckoutRoot)
Test-Case "allowed" (Test-IsAllowed $r53) $r53.Stdout

# --- an absolute redirect target outside the repo is resolved before the cwd deny ----------------
# 13.10.2026: `cat > /tmp/... <<'EOF'`; 14.10.2026: the same into the session scratchpad under
# %LOCALAPPDATA%\Temp\claude\... - both denied only because the shell's cwd was the main checkout.

Write-Case "13.10 incident: a heredoc redirect into /tmp, cwd the main checkout, is allowed - the target is outside the repo"
$cmd3310a = "cat > /tmp/loop-2-0-review-notes.md <<'EOF'`n# notes`n> quoted line with a > in the body`nEOF"
$r3310a = Invoke-HookWithStdin (New-ToolUseJson "Bash" @{ command = $cmd3310a } -cwd $script:MainCheckoutRoot)
Test-Case "allowed" (Test-IsAllowed $r3310a) $r3310a.Stdout

Write-Case "14.10 incident: a heredoc redirect into the Windows scratchpad directory under %LOCALAPPDATA%\Temp\claude, cwd the main checkout, is allowed"
$cmd3310b = "cat > 'C:\Users\user\AppData\Local\Temp\claude\D--work-anwisa\5f1c\scratchpad\spec.md' <<'EOF'`ntext`nEOF"
$r3310b = Invoke-HookWithStdin (New-ToolUseJson "Bash" @{ command = $cmd3310b } -cwd $script:MainCheckoutRoot)
Test-Case "allowed" (Test-IsAllowed $r3310b) $r3310b.Stdout

Write-Case "a heredoc operator inside quotes opens no heredoc - the real redirect lines after it are still denied"
foreach ($c in @(
        "echo `"<<'EOF'`"`necho x > docs/a.md`nEOF",
        "echo '<<`"EOF`"'`necho x > docs/a.md`nEOF",
        "echo `" -m <<'EOF'`"`necho x > docs/a.md`nEOF",
        "gh issue comment 1 --body `"`$(date) <<'EOF'`"`necho x > docs/a.md`nEOF")) {
    $rr = Invoke-HookWithStdin (New-ToolUseJson "Bash" @{ command = $c } -cwd $script:MainCheckoutRoot)
    Test-Case ("denied: " + ($c -replace '\r?\n', ' | ')) (Test-IsDenied $rr) $rr.Stdout
}

Write-Case "an apostrophe in an earlier heredoc body does not unmask a later real heredoc body"
$cmd3391c = "cat > /tmp/a.md <<'EOF'`ndon't`nEOF`ncat > /tmp/b.md <<'EOF'`n> quoted line`nEOF"
$r3391c = Invoke-HookWithStdin (New-ToolUseJson "Bash" @{ command = $cmd3391c } -cwd $script:MainCheckoutRoot)
Test-Case "allowed" (Test-IsAllowed $r3391c) $r3391c.Stdout

Write-Case "'>>' and a PowerShell redirect into an absolute path outside the repo, and into %TEMP% / `$env:TEMP / `$TMPDIR, are allowed"
foreach ($c in @(
        @{ t = 'Bash'; c = 'echo x >> /tmp/scratch.log' },
        @{ t = 'PowerShell'; c = 'echo x > $env:TEMP\scratch.log' },
        @{ t = 'Bash'; c = 'echo x > "$TMPDIR/scratch.log"' },
        @{ t = 'Bash'; c = 'echo x | tee /tmp/scratch.log' })) {
    $rr = Invoke-HookWithStdin (New-ToolUseJson $c.t @{ command = $c.c } -cwd $script:MainCheckoutRoot)
    Test-Case ("allowed: " + $c.c) (Test-IsAllowed $rr) $rr.Stdout
}

Write-Case "a target under the main checkout, a relative one, and a '..' one are still denied"
foreach ($c in @(
        ('echo x > ' + $script:MainCheckoutRoot + '/docs/x.md'),
        ('echo x > ' + $script:MainCheckoutRoot + '/../x.md/../' + (Split-Path -Leaf $script:MainCheckoutRoot) + '/y.md'),
        'echo x > ../x.md',
        'echo x > out.md')) {
    $rr = Invoke-HookWithStdin (New-ToolUseJson "Bash" @{ command = $c } -cwd $script:MainCheckoutRoot)
    Test-Case ("denied: " + $c) (Test-IsDenied $rr) $rr.Stdout
}

# Review B1: Git Bash / Cygwin / WSL spell a Windows drive as /d/..., /cygdrive/d/..., /mnt/d/...
if ([System.IO.Path]::DirectorySeparatorChar -eq '\' -and $script:MainCheckoutRoot -match '^(?<d>[A-Za-z]):[\\/](?<rest>.*)$') {
    $restFwd = $Matches['rest'] -replace '\\', '/'
    $dl = $Matches['d'].ToLowerInvariant()
    Write-Case "MSYS-style drive forms of a path under the main checkout are still denied"
    foreach ($prefix in @("/$dl", "/cygdrive/$dl", "/mnt/$dl")) {
        $c = "echo x > $prefix/$restFwd/docs/x.md"
        $rr = Invoke-HookWithStdin (New-ToolUseJson "Bash" @{ command = $c } -cwd $script:MainCheckoutRoot)
        Test-Case ("denied: " + $c) (Test-IsDenied $rr) $rr.Stdout
    }
}

Write-Case "a redirect target given through a variable stays denied and the reason says 'unresolvable target'"
$rv = Invoke-HookWithStdin (New-ToolUseJson "PowerShell" @{ command = 'echo x > $out' } -cwd $script:MainCheckoutRoot)
Test-Case "denied" (Test-IsDenied $rv) $rv.Stdout
Test-Case "reason names the unresolvable target" ($rv.Stdout -match '(?i)unresolvable target') $rv.Stdout

Write-Case "a redirect on a command targeted at a DIFFERENT directory via -C, run while cwd is the main checkout, is STILL DENIED - finding B2: -C changes where git operates, never where the shell's own redirect lands (`> out.txt` resolves against this session's own cwd, the main checkout, regardless of -C)"
$r54 = Invoke-HookWithStdin (New-ToolUseJson "Bash" @{ command = "git -C .claude/worktrees/worker-999 checkout -- somefile.md > out.txt" } -cwd $script:MainCheckoutRoot)
Test-Case "denied" (Test-IsDenied $r54) $r54.Stdout

Write-Case "the SAME -C command with NO redirect at all stays allowed - proves B2's fix narrows the redirect check specifically, without reopening the git/cmdlet -C exemption itself"
$r54b = Invoke-HookWithStdin (New-ToolUseJson "Bash" @{ command = "git -C .claude/worktrees/worker-999 checkout -- somefile.md" } -cwd $script:MainCheckoutRoot)
Test-Case "allowed" (Test-IsAllowed $r54b) $r54b.Stdout

Write-Case "gh pr list -C x > out.txt, run with cwd already the main checkout, is denied - -C is not git-specific in the flag match, so the redirect check must not special-case it for any program"
$r54c = Invoke-HookWithStdin (New-ToolUseJson "Bash" @{ command = "gh pr list -C x > out.txt" } -cwd $script:MainCheckoutRoot)
Test-Case "denied" (Test-IsDenied $r54c) $r54c.Stdout

# --- shape (c) redirect check, review round 1 hardening ------------------------------------
#
# Finding B1 (blocking): the pre-hardening version scanned RAW command text for '>', so a '>'
# that was only ever a literal character INSIDE a quoted argument - never a shell redirect at
# all - was misread as one. Measured regressions on the pre-hardening code (allow on base,
# false DENY on the unhardened head): every case below used to deny; each must now allow.

Write-Case "a '>' inside a single-quoted jq/gh filter argument is allowed - not a real redirect"
$r56 = Invoke-HookWithStdin (New-ToolUseJson "Bash" @{ command = "gh issue list --json number -q '.[] | select(.number > 100)'" } -cwd $script:MainCheckoutRoot)
Test-Case "allowed" (Test-IsAllowed $r56) $r56.Stdout

Write-Case "a '>' inside a single-quoted --search value is allowed - not a real redirect (the exact command a dispatcher runs from the main checkout every tick)"
$r57 = Invoke-HookWithStdin (New-ToolUseJson "Bash" @{ command = "gh pr list --search 'created:>2026-08-01'" } -cwd $script:MainCheckoutRoot)
Test-Case "allowed" (Test-IsAllowed $r57) $r57.Stdout

Write-Case "a '>' inside a double-quoted --pretty=format value is allowed - not a real redirect"
$r58 = Invoke-HookWithStdin (New-ToolUseJson "Bash" @{ command = 'git log --pretty=format:"%h > %s"' } -cwd $script:MainCheckoutRoot)
Test-Case "allowed" (Test-IsAllowed $r58) $r58.Stdout

Write-Case "a '>' inside a double-quoted awk condition is allowed - not a real redirect"
$r59 = Invoke-HookWithStdin (New-ToolUseJson "Bash" @{ command = 'awk "{ if (NF > 2) print }" f.txt' } -cwd $script:MainCheckoutRoot)
Test-Case "allowed" (Test-IsAllowed $r59) $r59.Stdout

Write-Case "a '>' inside a plain double-quoted echo argument is allowed - not a real redirect"
$r60 = Invoke-HookWithStdin (New-ToolUseJson "Bash" @{ command = 'echo "a > b"' } -cwd $script:MainCheckoutRoot)
Test-Case "allowed" (Test-IsAllowed $r60) $r60.Stdout

Write-Case "a REAL redirect elsewhere on the same line as a quoted '>' is still denied - quote-masking must not blind the check to a genuine write next to masked text"
$r61 = Invoke-HookWithStdin (New-ToolUseJson "Bash" @{ command = "gh pr list --search 'created:>2026-08-01' > results.txt" } -cwd $script:MainCheckoutRoot)
Test-Case "denied" (Test-IsDenied $r61) $r61.Stdout

# --- the redirect check must scan the flag-masked $scanTarget, not raw $command ---------------
#
# Find-UnsafeRedirect used to tokenize the RAW $command directly, reasoning that
# ConvertTo-ShellTokens' own quote/escape state tracking already did everything
# Remove-TextArgumentNoise's masking did for this purpose. That held for ordinary
# quoted/escaped text, but ConvertTo-ShellTokens has no concept of a PowerShell here-string
# (`@'...'@`) or a Bash heredoc (`<<'EOF' ... EOF`) as a MULTI-CHARACTER delimiter - it only
# ever toggles single-quote state on a bare `'`. So a here-string body containing an English
# apostrophe (`It's ...`) closes the tokenizer's single-quote state early, mid-body, and any
# `>` later in that same body - e.g. inside prose, or a markdown blockquote marker - then
# reads as a live redirect operator, denying free text that never executes anything. The same
# happens for a `>` inside a Bash heredoc body: heredocs are not quoted at all from the
# tokenizer's point of view, so its contents are scanned as ordinary command text.
# Remove-TextArgumentNoise's own patterns 2/3 ARE here-string/heredoc-aware (they match the
# real `@'...'@`/`<<'EOF'...EOF` delimiters, not bare quote characters), so scanning the
# already-masked $scanTarget instead removes the false-operator source at its root. These
# cases reproduce the false DENY the raw-$command version produced, and confirm a real
# redirect elsewhere on the line is still caught.

Write-Case "an apostrophe inside a PowerShell here-string -m body, with a later '>' in the same prose, is allowed - the apostrophe must not be misread as closing the outer quote early"
$cmd179a = 'git commit -m @''
It''s a note with > inside the prose, not a redirect
''@'
$r179a = Invoke-HookWithStdin (New-ToolUseJson "PowerShell" @{ command = $cmd179a } -cwd $script:MainCheckoutRoot)
Test-Case "allowed" (Test-IsAllowed $r179a) $r179a.Stdout

Write-Case "a markdown blockquote '>' inside a Bash heredoc body fed to --body-file is allowed - heredoc prose is not a live redirect"
$cmd179b = @'
gh pr create --body-file - <<'EOF'
> a quoted markdown blockquote line
EOF
'@
$r179b = Invoke-HookWithStdin (New-ToolUseJson "Bash" @{ command = $cmd179b } -cwd $script:MainCheckoutRoot)
Test-Case "allowed" (Test-IsAllowed $r179b) $r179b.Stdout

Write-Case "control: a REAL redirect on the line AFTER a heredoc whose body contains a markdown blockquote '>' is still denied - the fix must not blind the check to a genuine write next to masked heredoc text"
$cmd179c = @'
gh pr create --body-file - <<'EOF'
> a quoted markdown blockquote line
EOF
echo x > real-file.txt
'@
$r179c = Invoke-HookWithStdin (New-ToolUseJson "Bash" @{ command = $cmd179c } -cwd $script:MainCheckoutRoot)
Test-Case "denied" (Test-IsDenied $r179c) $r179c.Stdout

# Finding B3 (non-blocking, closed anyway): the pre-hardening version exempted ANY digit
# immediately before '>', not just the fd-duplication/null-device idiom, so a genuine
# stderr-to-a-real-file redirect slipped through unflagged.

Write-Case "a real fd-2 (stderr) redirect to an actual file, run with cwd already the main checkout, is denied - not the 2>`$null/2>&1 idiom"
$r62 = Invoke-HookWithStdin (New-ToolUseJson "Bash" @{ command = "echo test 2> .issue36-err.txt" } -cwd $script:MainCheckoutRoot)
Test-Case "denied" (Test-IsDenied $r62) $r62.Stdout

Write-Case "1>&2 (duplicate stdout onto stderr, no file target), run with cwd already the main checkout, stays allowed"
$r63 = Invoke-HookWithStdin (New-ToolUseJson "PowerShell" @{ command = "1>&2 echo warn" } -cwd $script:MainCheckoutRoot)
Test-Case "allowed" (Test-IsAllowed $r63) $r63.Stdout

Write-Case "*>`$null (merge all streams into the null device), run with cwd already the main checkout, stays allowed"
$r64 = Invoke-HookWithStdin (New-ToolUseJson "PowerShell" @{ command = 'pwsh -Command "x" *>$null' } -cwd $script:MainCheckoutRoot)
Test-Case "allowed" (Test-IsAllowed $r64) $r64.Stdout

# --- shape (c) redirect check, review round 2 hardening ------------------------------------
#
# Finding B4 (blocking): round 1's own fix (masking a quoted span to a single SPACE) reopened
# the hole whenever the redirect's own TARGET was itself quoted - the target regex group
# cannot capture across a space, so a quoted target collapsed to nothing and fell into the
# check's own "no target -> fail open" branch. Measured regressions (deny on round-1 head
# d8ccfdf -> false ALLOW on d441d5a): every case below used to allow; each must now deny.

Write-Case "a double-quoted redirect target, run with cwd already the main checkout, is denied"
$r65 = Invoke-HookWithStdin (New-ToolUseJson "Bash" @{ command = 'echo x > "out.txt"' } -cwd $script:MainCheckoutRoot)
Test-Case "denied" (Test-IsDenied $r65) $r65.Stdout

Write-Case "a single-quoted redirect target, run with cwd already the main checkout, is denied"
$r66 = Invoke-HookWithStdin (New-ToolUseJson "Bash" @{ command = "echo x > 'out.txt'" } -cwd $script:MainCheckoutRoot)
Test-Case "denied" (Test-IsDenied $r66) $r66.Stdout

Write-Case "a quoted redirect target with an embedded space, run with cwd already the main checkout, is denied (finding B4 - the exact 'path assembled wrong' family the original redirect incident came from)"
$r67 = Invoke-HookWithStdin (New-ToolUseJson "Bash" @{ command = 'echo x > "my file.txt"' } -cwd $script:MainCheckoutRoot)
Test-Case "denied" (Test-IsDenied $r67) $r67.Stdout

Write-Case "a quoted append-redirect target, run with cwd already the main checkout, is denied"
$r68 = Invoke-HookWithStdin (New-ToolUseJson "Bash" @{ command = 'echo x >> "out.txt"' } -cwd $script:MainCheckoutRoot)
Test-Case "denied" (Test-IsDenied $r68) $r68.Stdout

Write-Case "a quoted absolute-drive-path redirect target, run with cwd already the main checkout, is denied"
$r69 = Invoke-HookWithStdin (New-ToolUseJson "Bash" @{ command = 'echo x > "D:\work\anwisa\.probe.txt"' } -cwd $script:MainCheckoutRoot)
Test-Case "denied" (Test-IsDenied $r69) $r69.Stdout

Write-Case "a quoted filter argument NEXT TO a quoted redirect target, run with cwd already the main checkout, is denied - proves masking a non-target quoted span does not also blind the check to a real quoted target later on the line"
$r70 = Invoke-HookWithStdin (New-ToolUseJson "Bash" @{ command = "gh pr list -q '.[]>1' > 'res.txt'" } -cwd $script:MainCheckoutRoot)
Test-Case "denied" (Test-IsDenied $r70) $r70.Stdout

Write-Case "a real fd-2 (stderr) redirect to a QUOTED file target, run with cwd already the main checkout, is denied - the B3 fix and the B4 fix must compose, not just each pass alone"
$r71 = Invoke-HookWithStdin (New-ToolUseJson "Bash" @{ command = 'echo test 2> "err.txt"' } -cwd $script:MainCheckoutRoot)
Test-Case "denied" (Test-IsDenied $r71) $r71.Stdout

# --- shape (c) redirect check, review round 3 hardening (tokenizer rewrite) ----------------
#
# Round 3's independent review found the regex-based approach kept opening a new hole with
# every fix to the last one, and recommended replacing it with a real tokenizer instead of a
# fourth patch - ConvertTo-ShellTokens/Find-UnsafeRedirect above is that rewrite. These cases
# reproduce the round-3 findings directly against the new design.

Write-Case "finding B5: a real second redirect right after an fd-duplication ('2>&1 > real.txt') is denied - the dup suffix must not swallow the following operator's own target"
$r72 = Invoke-HookWithStdin (New-ToolUseJson "Bash" @{ command = "git fetch 2>&1 > real.txt" } -cwd $script:MainCheckoutRoot)
Test-Case "denied" (Test-IsDenied $r72) $r72.Stdout

Write-Case "finding B5: the append form ('2>&1 >> real.txt') is denied too"
$r73 = Invoke-HookWithStdin (New-ToolUseJson "Bash" @{ command = "git fetch 2>&1 >> real.txt" } -cwd $script:MainCheckoutRoot)
Test-Case "denied" (Test-IsDenied $r73) $r73.Stdout

Write-Case "finding B5 control: dup BEFORE the real target with no whitespace ('2>&1 >file') is still denied"
$r74 = Invoke-HookWithStdin (New-ToolUseJson "Bash" @{ command = "git fetch 2>&1 >file" } -cwd $script:MainCheckoutRoot)
Test-Case "denied" (Test-IsDenied $r74) $r74.Stdout

Write-Case "finding B5 control (already correct pre-fix, reconfirmed): the real target BEFORE the dup ('> file 2>&1') is denied"
$r75 = Invoke-HookWithStdin (New-ToolUseJson "Bash" @{ command = "> file 2>&1" } -cwd $script:MainCheckoutRoot)
Test-Case "denied" (Test-IsDenied $r75) $r75.Stdout

Write-Case "finding B6: bash noclobber-override ('>|') to a real target is denied"
$r76 = Invoke-HookWithStdin (New-ToolUseJson "Bash" @{ command = "echo x >| out.txt" } -cwd $script:MainCheckoutRoot)
Test-Case "denied" (Test-IsDenied $r76) $r76.Stdout

Write-Case "finding B6: the append+noclobber form ('>>|') to a real target is denied"
$r77 = Invoke-HookWithStdin (New-ToolUseJson "Bash" @{ command = "echo x >>| out.txt" } -cwd $script:MainCheckoutRoot)
Test-Case "denied" (Test-IsDenied $r77) $r77.Stdout

Write-Case "finding B7: a PowerShell subexpression redirect target ('> (Join-Path . f.txt)') is denied"
$r78 = Invoke-HookWithStdin (New-ToolUseJson "PowerShell" @{ command = "echo x > (Join-Path . f.txt)" } -cwd $script:MainCheckoutRoot)
Test-Case "denied" (Test-IsDenied $r78) $r78.Stdout

Write-Case "finding B7: an unquoted '&'-prefixed redirect target ('> &file') is denied - no recognizable word target follows the operator, now fail-closed"
$r79 = Invoke-HookWithStdin (New-ToolUseJson "Bash" @{ command = "echo x > &file" } -cwd $script:MainCheckoutRoot)
Test-Case "denied" (Test-IsDenied $r79) $r79.Stdout

Write-Case "finding B8: a backslash-escaped quote before the real command must not mask the redirect that follows it"
$r80 = Invoke-HookWithStdin (New-ToolUseJson "Bash" @{ command = 'echo \"a\" > out.txt' } -cwd $script:MainCheckoutRoot)
Test-Case "denied" (Test-IsDenied $r80) $r80.Stdout

# --- fd-dup suffix must not fold when digits run into more text, no boundary ---------------
#
# ConvertTo-ShellTokens's `&<digits>` fd-dup-suffix consumption used to fold the digit run into
# the operator token whenever it ran right up against the operator, with no check for what came
# after the digits - so `>&1real.txt` folded the ENTIRE `&1real.txt` into the operator as if it
# were a bare `>&1` fd-dup, leaving no target token for the decision loop to inspect and letting
# a real write through. The fix requires the digit run to end at a token boundary (whitespace,
# another operator-starting character, or end of command) before folding it.

Write-Case "'>&1real.txt' with no space - digits run into more text, not a token boundary - is denied, not exempted as a bare fd-dup"
$r81 = Invoke-HookWithStdin (New-ToolUseJson "Bash" @{ command = "echo x >&1real.txt" } -cwd $script:MainCheckoutRoot)
Test-Case "denied" (Test-IsDenied $r81) $r81.Stdout

Write-Case "control: the genuine fd-dup idiom '>&1' followed by whitespace and a bareword ('>&1 real.txt') still folds the dup suffix - a WORD after a whitespace-separated bare fd-dup is a separate command argument in real shell grammar, not a redirect target, so this stays allowed exactly like the no-target '>&1' case above"
$r82 = Invoke-HookWithStdin (New-ToolUseJson "Bash" @{ command = "echo x >&1 real.txt" } -cwd $script:MainCheckoutRoot)
Test-Case "allowed" (Test-IsAllowed $r82) $r82.Stdout

Write-Case "control: a bare '>&1' fd-dup at end of command, no trailing text at all, stays exempt (allowed)"
$r83 = Invoke-HookWithStdin (New-ToolUseJson "Bash" @{ command = "echo x >&1" } -cwd $script:MainCheckoutRoot)
Test-Case "allowed" (Test-IsAllowed $r83) $r83.Stdout

Write-Case "the SAME redirect is allowed when cwd is a worktree, not the main checkout - proves the redirect check is cwd-scoped too, not a blanket ban"
$r55 = Invoke-HookWithStdin (New-ToolUseJson "Bash" @{ command = "echo test > .issue36-repro.txt" } -cwd $script:TestWorktreeDir)
Test-Case "allowed" (Test-IsAllowed $r55) $r55.Stdout

Write-Case "the SAME git checkout command is allowed when cwd is a worktree, not the main checkout - proves this is a cwd-scoped rule, not a blanket git-verb ban"
$r42 = Invoke-HookWithStdin (New-ToolUseJson "Bash" @{ command = "git checkout HEAD~5 -- scripts/tests/blocked-triage-check.tests.ps1" } -cwd $script:TestWorktreeDir)
Test-Case "allowed" (Test-IsAllowed $r42) $r42.Stdout

Write-Case "git fetch / git worktree add / git status, run with cwd already the main checkout, stay allowed - read-only or elsewhere-scoped, never in the write-verb list"
$r43 = Invoke-HookWithStdin (New-ToolUseJson "Bash" @{ command = "git fetch origin" } -cwd $script:MainCheckoutRoot)
Test-Case "allowed: git fetch" (Test-IsAllowed $r43) $r43.Stdout
$r44 = Invoke-HookWithStdin (New-ToolUseJson "Bash" @{ command = "git worktree add .claude/worktrees/worker-999 -b feature/x origin/main" } -cwd $script:MainCheckoutRoot)
Test-Case "allowed: git worktree add" (Test-IsAllowed $r44) $r44.Stdout
$r45 = Invoke-HookWithStdin (New-ToolUseJson "Bash" @{ command = "git status" } -cwd $script:MainCheckoutRoot)
Test-Case "allowed: git status" (Test-IsAllowed $r45) $r45.Stdout

Write-Case "a git write verb targeted at a DIFFERENT directory via -C, run while cwd is the main checkout, is allowed - the sanctioned way to operate on a worktree from a main-checkout session"
$r46 = Invoke-HookWithStdin (New-ToolUseJson "Bash" @{ command = "git -C .claude/worktrees/worker-999 checkout -- somefile.md" } -cwd $script:MainCheckoutRoot)
Test-Case "allowed" (Test-IsAllowed $r46) $r46.Stdout

Write-Case "a git write verb run with cwd inside an unrelated repo entirely is allowed - shape (c) is scoped to THIS repo's own main checkout, same as (a)/(b)"
$r47 = Invoke-HookWithStdin (New-ToolUseJson "Bash" @{ command = "git checkout -- somefile.md" } -cwd $script:UnrelatedRepoDir)
Test-Case "allowed" (Test-IsAllowed $r47) $r47.Stdout

Write-Case "a command with no cwd field at all in the payload is allowed - fail open on a missing/older payload shape"
$r48Json = '{"session_id":"t","hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"git checkout HEAD~1 -- somefile.md"}}'
$r48 = Invoke-HookWithStdin $r48Json
Test-Case "allowed" (Test-IsAllowed $r48) $r48.Stdout

# --- PowerShell tool: same shape-(b) coverage as Bash -------------
#
# Round 1 review found the matcher/tool-name check only covered the "Bash" tool, leaving the
# "PowerShell" tool - this project's own primary shell (see the top-level env description and
# .claude/settings.json's pre-existing "PowerShell(Get-Content .env*)" deny entries, which
# already prove the project treats it as a distinct, real tool) completely unguarded for the
# exact [System.IO.File] relative-literal mechanism. These cases repeat the Bash deny/allow
# matrix one-for-one against tool_name "PowerShell" to prove the fix, not just assert it.

Write-Case "PowerShell tool command with a bare relative literal in [System.IO.File]::WriteAllText is denied"
$cmdPs1 = "[System.IO.File]::WriteAllText('.githooks/pre-push', 'mutated')"
$r16 = Invoke-HookWithStdin (New-ToolUseJson "PowerShell" @{ command = $cmdPs1 })
Test-Case "denied" (Test-IsDenied $r16) $r16.Stdout
Test-Case "reason names the tool" ($r16.Stdout -match 'PowerShell') $r16.Stdout

Write-Case "PowerShell tool command with an absolute literal path is allowed"
$cmdPs2 = "[System.IO.File]::ReadAllText('D:\work\anwisa\.githooks\pre-push')"
$r17 = Invoke-HookWithStdin (New-ToolUseJson "PowerShell" @{ command = $cmdPs2 })
Test-Case "allowed" (Test-IsAllowed $r17) $r17.Stdout

Write-Case "PowerShell tool running an ordinary git command is never blocked"
$r18 = Invoke-HookWithStdin (New-ToolUseJson "PowerShell" @{ command = "git push origin feature/x" })
Test-Case "allowed" (Test-IsAllowed $r18) $r18.Stdout

# --- AC-4 false-positive regressions: quoting the pattern as TEXT must never deny -----------
#
# Round 1 review triggered this for real: reviewing this hook's PR meant posting review text
# that quotes the incident's own root-cause line almost verbatim, through gh-reviewer.ps1's own
# -Body parameter - exactly the shape these cases pin down, so this hook can never again deny
# the act of reviewing (or documenting) itself.

Write-Case "git commit -m text that merely QUOTES the pattern (not executing it) is allowed"
$cmdText1 = 'git commit -m "fix: closes the [System.IO.File]::ReadAllText(''relative/path'') mechanism"'
$r19 = Invoke-HookWithStdin (New-ToolUseJson "Bash" @{ command = $cmdText1 })
Test-Case "allowed" (Test-IsAllowed $r19) $r19.Stdout

Write-Case "gh pr create --body text that quotes the pattern is allowed"
$cmdText2 = 'gh pr create --title "x" --body "root cause: [System.IO.File]::ReadAllText(''relative/path'') resolves against CurrentDirectory"'
$r20 = Invoke-HookWithStdin (New-ToolUseJson "Bash" @{ command = $cmdText2 })
Test-Case "allowed" (Test-IsAllowed $r20) $r20.Stdout

Write-Case "scripts/gh-reviewer.ps1 -Body quoting the pattern (the exact round-1 near-miss) is allowed, via PowerShell tool"
$cmdText3 = '.\scripts\gh-reviewer.ps1 -Action request-changes -Repo usov-andrey/anwisa -PR 428 -Body "the mechanism is [System.IO.File]::ReadAllText(''relative/path'')"'
$r21 = Invoke-HookWithStdin (New-ToolUseJson "PowerShell" @{ command = $cmdText3 })
Test-Case "allowed" (Test-IsAllowed $r21) $r21.Stdout

Write-Case "gh issue comment --body quoting the pattern is allowed"
$cmdText4 = 'gh issue comment 418 --body "see [System.IO.File]::ReadAllText(''relative/path'')"'
$r22 = Invoke-HookWithStdin (New-ToolUseJson "Bash" @{ command = $cmdText4 })
Test-Case "allowed" (Test-IsAllowed $r22) $r22.Stdout

Write-Case "masking a -m argument does not blind the hook to a REAL invocation elsewhere in the same command"
$cmdText5 = 'git commit -m "unrelated message"; pwsh -Command "[System.IO.File]::ReadAllText(''relative/path'')"'
$r23 = Invoke-HookWithStdin (New-ToolUseJson "Bash" @{ command = $cmdText5 })
Test-Case "still denied" (Test-IsDenied $r23) $r23.Stdout

Write-Case 'a double-quoted, interpolated variable argument (as in "$var.suffix") is allowed - already variable-driven, not a bare literal'
$cmdText6 = 'pwsh -Command "[System.IO.File]::WriteAllText(`"$RequestFile.done`", 1)"'
$r24 = Invoke-HookWithStdin (New-ToolUseJson "Bash" @{ command = $cmdText6 })
Test-Case "allowed" (Test-IsAllowed $r24) $r24.Stdout

Write-Case "a SINGLE-quoted arg that happens to start with a literal '$' character is still denied (no interpolation in single quotes)"
$cmdText7 = "pwsh -Command `"[System.IO.File]::ReadAllText('`$literal-not-a-variable/path')`""
$r25 = Invoke-HookWithStdin (New-ToolUseJson "Bash" @{ command = $cmdText7 })
Test-Case "denied" (Test-IsDenied $r25) $r25.Stdout

# --- Round 2: multi-line text-flag values, and the live-substitution guard -----------------
#
# Round 2 review found the round-1 masking incomplete: it used `.` (never matches `\n` in
# .NET), so a MULTI-line `-m "..."` argument - the actual common case for this project (37 of
# this branch's own last 40 commits carry a multi-line message) - matched nothing and stayed
# fully unmasked, still tripping a deny on text that merely quotes the pattern. It also found a
# real false NEGATIVE the masking introduced: PowerShell evaluates `$(...)`/backticks even
# inside a double-quoted argument to another program, so masking a value containing one could
# turn a genuinely live [System.IO.File]-literal invocation into a silent allow.

Write-Case "a multi-line git commit -m value that merely quotes the pattern is allowed (round-2 fix: [\s\S] spans lines, not just . )"
$cmdText8 = 'git commit -m "fix: multi-line
mentions [System.IO.File]::ReadAllText(''relative/path'') for context"'
$r26 = Invoke-HookWithStdin (New-ToolUseJson "Bash" @{ command = $cmdText8 })
Test-Case "allowed" (Test-IsAllowed $r26) $r26.Stdout

Write-Case "a PowerShell here-string -m value (this repo's own multi-line-message style) that quotes the pattern is allowed"
$cmdText9 = 'git commit -m @''
mentions [System.IO.File]::ReadAllText(''relative/path'') across lines
''@'
$r27 = Invoke-HookWithStdin (New-ToolUseJson "PowerShell" @{ command = $cmdText9 })
Test-Case "allowed" (Test-IsAllowed $r27) $r27.Stdout

Write-Case "a Bash heredoc feeding --body-file - that quotes the pattern is allowed"
$cmdText10 = 'gh pr create --body-file - <<''EOF''
mentions [System.IO.File]::ReadAllText(''relative/path'') via heredoc
EOF'
$r28 = Invoke-HookWithStdin (New-ToolUseJson "Bash" @{ command = $cmdText10 })
Test-Case "allowed" (Test-IsAllowed $r28) $r28.Stdout

Write-Case "--body-file (hyphenated long form) quoting the pattern as text is allowed, same as -BodyFile"
$cmdText11 = 'gh pr comment 428 --body-file "see [System.IO.File]::ReadAllText(''relative/path'')"'
$r29 = Invoke-HookWithStdin (New-ToolUseJson "Bash" @{ command = $cmdText11 })
Test-Case "allowed" (Test-IsAllowed $r29) $r29.Stdout

Write-Case "a `$(...) command substitution INSIDE a -m value that actually invokes the dangerous call is still denied - never masked away"
$cmdText12 = 'git commit -m "note: $([System.IO.File]::WriteAllText(''.githooks/pre-push'',''mutated''))"'
$r30 = Invoke-HookWithStdin (New-ToolUseJson "PowerShell" @{ command = $cmdText12 })
Test-Case "still denied" (Test-IsDenied $r30) $r30.Stdout

Write-Case "a backtick inside a Bash --body value (double-quoted) is enough to keep that value visible - genuine Bash command-substitution risk, still denied"
$cmdText13 = 'gh pr create --body "note: `[System.IO.File]::WriteAllText(''.githooks/pre-push'',''mutated'')`"'
$r31 = Invoke-HookWithStdin (New-ToolUseJson "Bash" @{ command = $cmdText13 })
Test-Case "still denied" (Test-IsDenied $r31) $r31.Stdout

# --- Round 3: backtick danger is quote- and shell-scoped, not "any backtick anywhere" ------
#
# Round 3 review found the round-2 fix over-broad: a bare backtick anywhere in a masked value
# was treated as live, regardless of tool or quoting. But a markdown code span - exactly how
# this hook's own PR and issue bodies and this project's own commit messages quote the
# [System.IO.File] relative-literal mechanism to explain it - is a backtick PAIR with no
# execution risk at all outside a Bash double-quoted context: PowerShell's backtick is an escape character, not command
# substitution, and neither shell expands anything inside a single-quoted value. These cases
# pin the narrower, quote/tool-aware rule down.

Write-Case "a backtick-wrapped MENTION of the pattern via the PowerShell tool is allowed - PowerShell's backtick is an escape char, not command substitution"
$cmdText14 = 'gh pr create --body "the mechanism: `[System.IO.File]::ReadAllText(''relative/path'')`"'
$r32 = Invoke-HookWithStdin (New-ToolUseJson "PowerShell" @{ command = $cmdText14 })
Test-Case "allowed" (Test-IsAllowed $r32) $r32.Stdout

Write-Case "a backtick-wrapped mention inside a SINGLE-quoted Bash value is allowed - single quotes never expand anything in Bash"
$cmdText15 = 'git commit -m ''note: `[System.IO.File]::ReadAllText(''relative/path'')`'''
$r33 = Invoke-HookWithStdin (New-ToolUseJson "Bash" @{ command = $cmdText15 })
Test-Case "allowed" (Test-IsAllowed $r33) $r33.Stdout

# --- Round 3: the text-flag anchor needs a left boundary, or it can hide a REAL invocation --

Write-Case "an -m-shaped substring embedded in an unrelated filename does not anchor a heredoc mask - a real heredoc-fed invocation later on the line stays visible and denied"
$cmdText16 = @"
cat notes-m.txt; pwsh -Command - <<'PS'
[System.IO.File]::WriteAllText('.githooks/pre-push','x')
PS
"@
$r34 = Invoke-HookWithStdin (New-ToolUseJson "Bash" @{ command = $cmdText16 })
Test-Case "still denied" (Test-IsDenied $r34) $r34.Stdout

Write-Case "an -m-shaped substring embedded in an unrelated flag name (--custom-m) does not anchor a here-string mask on a real invocation"
$cmdText17 = 'mytool --custom-m @''
[System.IO.File]::WriteAllText(''.githooks/pre-push'',''x'')
''@'
$r35 = Invoke-HookWithStdin (New-ToolUseJson "PowerShell" @{ command = $cmdText17 })
Test-Case "still denied" (Test-IsDenied $r35) $r35.Stdout

# --- stdin decoded through [Console]::InputEncoding, same defect class as ------------------
# proc.ps1's Set-GhOutputEncoding (output side) and already fixed
# on the input side for scripts/hooks/stop-guard.ps1.
#
# CORRECTED after review round 1 (finding B1, mutation-proven by the
# reviewer): the FIRST version of these cases only asserted the ALLOW/DENY decision, and the
# reviewer's own mutation run (removing the [Console]::InputEncoding fix line from the hook,
# then running this whole file inside a console switched to codepage 866 via `chcp`) came back
# 98/98 green regardless - not because the fix does nothing, but because the decision is
# structurally invariant to correct-vs-mojibake decoding: every UTF-8 continuation byte for
# Cyrillic is >= 0x80, a single-byte codepage maps those to SOME non-ASCII character but never
# to a quote/backslash/`;`/`&`/`>`, so ConvertTo-ShellTokens' quote/operator state machine (the
# redirect tokenizer) reaches the identical decision either way. The reviewer's own recommendation,
# implemented here: (a) actually reproduce the ambient non-UTF-8-codepage condition the hook is
# meant to survive, not just round-trip clean UTF-8 through a codepage-agnostic pipe, and
# (b) assert something that DOES change under mojibake - the decoded Cyrillic bytes as they
# appear inside the hook's own DENY reason text (Exit-Deny interpolates the parsed argument
# value into its message: $argVal at deny-main-checkout-writes.ps1's shape-(b) call site,
# $hitText at shape-(c)'s), not the decision alone.
#
# Built from Unicode code points, not a literal Cyrillic string, so this source file itself
# stays ASCII (project canon: code is English, AGENTS.md; a literal non-ASCII string in a
# BOM-less .ps1 also trips scripts/ps1-bom-check.ps1).
function New-TextFromCodePoints([int[]]$CodePoints) {
    -join ($CodePoints | ForEach-Object { [char]$_ })
}
# Cyrillic spelling of "test" (U+0442 U+0435 U+0441 U+0442, four code points - the exact decimal
# code points 1090/1077/1089/1090 the reviewer's verdict names).
$cyrWord = New-TextFromCodePoints @(0x0442, 0x0435, 0x0441, 0x0442)

function Test-ReasonHasCyrillicWord([string]$reasonText) {
    if ([string]::IsNullOrEmpty($reasonText)) { return $false }
    return $reasonText.Contains($cyrWord)
}

# Windows-only: forces the CHILD pwsh process to inherit a non-UTF-8 ACTIVE CONSOLE CODEPAGE
# (866, DOS Cyrillic) before the hook ever runs - the actual condition the encoding fix is about (a
# host whose console codepage is not UTF-8), which the plain UTF-8 round-trip everywhere else in
# this file cannot exercise. `CreateNoWindow` below does not detach the child from a console: it
# inherits the SAME real console handle this test-runner process has, so a codepage switch made
# immediately ahead of it, in the SAME cmd.exe invocation, is what the child's own
# [Console]::InputEncoding default resolves against before the hook's fix line overrides it.
# codepage 866 is itself a Cyrillic-capable single-byte encoding (unlike, say, 437), so a
# correctly-decoded Cyrillic string can round-trip through it on the OUTPUT side too - this is
# what makes asserting the DECODED reason text (not just the decision) meaningful here rather
# than just replacing one encoding mismatch with another.
function Invoke-HookWithStdinForcedCyrillicCodepage([string]$jsonInput) {
    if (-not (Test-IsWindowsPlatform)) {
        # No OS console-codepage concept to force the same way on POSIX - pwsh Core there
        # already defaults Console encoding to UTF-8 regardless of locale, so there is no
        # non-UTF-8 ambient state this hook's fix could ever need to override. Run the plain
        # round-trip instead of silently skipping (skill dev-process 1.4: an honest assertion of
        # what this platform actually does, not a skip that reports nothing).
        return Invoke-HookWithStdin $jsonInput
    }
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    # This hook's INPUT decoding is what the encoding fix addresses and what this case proves -
    # its OUTPUT encoding is a separate, out-of-scope concern (the write-side twin of this same defect
    # class, already fixed elsewhere for proc.ps1's Set-GhOutputEncoding, but
    # not touched by THIS fix). Left alone, the child's own [Console]::Out.Write(...)
    # inherits the SAME forced console codepage (866) for its OUTPUT too - confirmed empirically
    # while writing this case: with `$psi.StandardOutputEncoding` fixed at UTF-8, the reason text
    # decoded as mojibake even with the encoding fix correctly applied and unmutated, because
    # the child wrote genuinely cp866-encoded bytes that a UTF-8 reader can never decode
    # correctly - a false failure this case must not produce. Reading this side back with the
    # SAME codepage (866, itself a Cyrillic-capable single-byte encoding, unlike e.g. 437) is
    # therefore the correct match for what the child actually emits, and isolates the assertion
    # below to the INPUT-decoding fix this issue is actually about.
    $cp866 = [System.Text.Encoding]::GetEncoding(866)
    $childCommand = 'chcp 866 >nul & "' + $script:Pwsh7Path + '" -NoProfile -ExecutionPolicy Bypass -File "' + $hookScript + '"'
    $tmpStdin = Join-Path ([System.IO.Path]::GetTempPath()) ("rfg-hook-stdin-cyr-$PID-" + [guid]::NewGuid().ToString('N').Substring(0, 8) + ".json")
    [System.IO.File]::WriteAllText($tmpStdin, $jsonInput, $utf8NoBom)
    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = "cmd.exe"
        $psi.Arguments = '/c "' + $childCommand + ' < "' + $tmpStdin + '""'
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.StandardOutputEncoding = $cp866
        $psi.StandardErrorEncoding = $cp866
        $psi.CreateNoWindow = $true
        $proc = [System.Diagnostics.Process]::Start($psi)
        $stdout = $proc.StandardOutput.ReadToEnd()
        $stderr = $proc.StandardError.ReadToEnd()
        $proc.WaitForExit()
        return [pscustomobject]@{ ExitCode = $proc.ExitCode; Stdout = $stdout; Stderr = $stderr }
    }
    finally {
        Remove-Item -LiteralPath $tmpStdin -Force -ErrorAction SilentlyContinue
    }
}

Write-Case "stdin decoding control: chcp 866 actually changes the active console codepage this harness's child processes inherit - without this, the two cases below would prove nothing"
if (Test-IsWindowsPlatform) {
    $ctrlPsi = New-Object System.Diagnostics.ProcessStartInfo
    $ctrlPsi.FileName = "cmd.exe"
    $ctrlPsi.Arguments = '/c "chcp 866 >nul & chcp"'
    $ctrlPsi.UseShellExecute = $false
    $ctrlPsi.RedirectStandardOutput = $true
    $ctrlPsi.CreateNoWindow = $true
    $ctrlProc = [System.Diagnostics.Process]::Start($ctrlPsi)
    $ctrlOut = $ctrlProc.StandardOutput.ReadToEnd()
    $ctrlProc.WaitForExit()
    Test-Case "control: 'chcp' reports 866 active after the switch" ($ctrlOut -match '866') "chcp output: $ctrlOut"
}
else {
    Test-Case "control: not applicable on POSIX - no OS console-codepage concept to switch (see Invoke-HookWithStdinForcedCyrillicCodepage's own comment)" $true "n/a"
}

Write-Case "stdin decoding: shape-(b) deny reason correctly decodes a Cyrillic relative-path literal under a forced non-UTF-8 console codepage (Windows) - asserts the DECODED TEXT, not just the decision"
$cmdTextCyr1 = "[System.IO.File]::WriteAllText('" + $cyrWord + "/relative/path', 'x')"
$r81 = Invoke-HookWithStdinForcedCyrillicCodepage (New-ToolUseJson "PowerShell" @{ command = $cmdTextCyr1 })
Test-Case "still denied" (Test-IsDenied $r81) $r81.Stdout
$r81Reason = ($r81.Stdout | ConvertFrom-Json -ErrorAction SilentlyContinue).hookSpecificOutput.permissionDecisionReason
Test-Case "deny reason contains the CORRECTLY DECODED Cyrillic word from `$argVal, not mojibake" (Test-ReasonHasCyrillicWord $r81Reason) "reason: $r81Reason"

Write-Case "stdin decoding: shape-(c) deny reason correctly decodes a Cyrillic redirect-target filename under a forced non-UTF-8 console codepage (Windows) - asserts `$hitText's decoded text"
$cmdTextCyr2 = "echo test > " + $cyrWord + ".txt"
$r82 = Invoke-HookWithStdinForcedCyrillicCodepage (New-ToolUseJson "Bash" @{ command = $cmdTextCyr2 } -cwd $script:MainCheckoutRoot)
Test-Case "still denied" (Test-IsDenied $r82) $r82.Stdout
$r82Reason = ($r82.Stdout | ConvertFrom-Json -ErrorAction SilentlyContinue).hookSpecificOutput.permissionDecisionReason
Test-Case "deny reason contains the CORRECTLY DECODED Cyrillic word from `$hitText, not mojibake" (Test-ReasonHasCyrillicWord $r82Reason) "reason: $r82Reason"

# --- degenerate inputs: fail open, never crash, never deny --------------------------------

Write-Case "Malformed JSON on stdin fails open (allowed), does not crash"
$r14 = Invoke-HookWithStdin "{ not valid json"
Test-Case "exit 0" ($r14.ExitCode -eq 0) $r14.Stderr
Test-Case "allowed" (Test-IsAllowed $r14) $r14.Stdout

Write-Case "Empty stdin fails open (allowed), does not crash"
$r15 = Invoke-HookWithStdin ""
Test-Case "exit 0" ($r15.ExitCode -eq 0) $r15.Stderr
Test-Case "allowed" (Test-IsAllowed $r15) $r15.Stdout

# --- AC-1/AC-3/AC-4: a killed run's orphan worktree is reaped by the NEXT run, ----------------
# proven by mutation ---------------------------------------------------------------------------
#
# This does not re-run this whole FILE to prove "the next run reaps" (that would need a spawned
# child process and a second real test-worktree lifecycle just to observe one boolean) - it
# calls Remove-OrphanedDenyTestWorktrees a SECOND time, directly, against a hand-built orphan
# that has every property a genuinely killed run's leftover has: a real worktree, in the real
# main checkout, named exactly like this file's own ($script:TestWorktreeName's shape), whose
# embedded PID is confirmed NOT running. That is precisely what "the next run's startup reap"
# (the call earlier in this file, before $script:MainCheckoutTarget was even computed) does to
# whatever it finds - this case proves the same function does the job again, on demand, with
# numbers before/after rather than an assumption.
Write-Case "AC-1/AC-3: an orphaned test worktree with a dead-PID owner is reaped by Remove-OrphanedDenyTestWorktrees, mutation-proven"

# A genuinely freed PID, not a guessed-improbable number: spawn a trivial child, wait for it to
# exit, then confirm it is actually gone before using its (now former) PID. -NoNewWindow keeps the
# child in this console (no window on the owner's desktop) and works on Linux too.
$deadProc = Start-Process -FilePath $script:Pwsh7Path -ArgumentList @('-NoProfile', '-Command', 'exit 0') -NoNewWindow -PassThru
$deadProc.WaitForExit()
$deadPid = $deadProc.Id
Test-Case "control: the simulated dead PID is confirmed not running before the fixture is built" (-not (Test-PidAlive $deadPid)) "pid $deadPid unexpectedly still alive - this fixture cannot prove anything against a live pid"

$orphanName = "deny-main-checkout-writes-test-$deadPid-" + [guid]::NewGuid().ToString('N').Substring(0, 8)
$orphanDir = Join-Path (Join-Path $script:MainCheckoutRoot ".claude") (Join-Path "worktrees" $orphanName)
$prevEapOrphan = $ErrorActionPreference
$ErrorActionPreference = "Continue"
try {
    & git -C $script:MainCheckoutRoot worktree add --no-checkout --detach $orphanDir HEAD 2>$null | Out-Null
}
finally { $ErrorActionPreference = $prevEapOrphan }
$orphanCreated = ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $orphanDir))
Test-Case "control: the simulated killed-run orphan worktree was actually created" $orphanCreated "failed to create the mutation fixture at $orphanDir - nothing below proves anything without it"

if ($orphanCreated) {
    $orphanComparable = Get-ComparablePath $orphanDir
    $beforeMatch = @(Get-DenyTestWorktreeEntries -MainCheckoutRoot $script:MainCheckoutRoot | Where-Object { (Get-ComparablePath $_.Path) -eq $orphanComparable })
    Test-Case "control: the orphan shows up in 'git worktree list' before any reap runs" ($beforeMatch.Count -eq 1) ("expected exactly 1 match for $orphanDir before reap, found " + $beforeMatch.Count)

    # The same call a NEXT run's own startup makes (see the top of this file) - not a
    # reimplementation of the mechanism under test.
    $reapedNow = @(Remove-OrphanedDenyTestWorktrees -MainCheckoutRoot $script:MainCheckoutRoot)
    $reapedNowComparable = @($reapedNow | ForEach-Object { Get-ComparablePath $_ })

    $afterMatch = @(Get-DenyTestWorktreeEntries -MainCheckoutRoot $script:MainCheckoutRoot | Where-Object { (Get-ComparablePath $_.Path) -eq $orphanComparable })
    Test-Case "AC-1/AC-3: the dead-PID orphan is gone from 'git worktree list' after the reap (before: 1 match, after: 0)" ($afterMatch.Count -eq 0) ("expected 0 matches for $orphanDir after reap, found " + $afterMatch.Count)
    Test-Case "AC-4: the reap actually reports removing this exact orphan (a regression here means a future real leak would go undetected again)" ($reapedNowComparable -contains $orphanComparable) ("Remove-OrphanedDenyTestWorktrees returned [" + ($reapedNow -join ", ") + "], expected it to include $orphanDir")

    if (Test-Path -LiteralPath $orphanDir) {
        # Only reached if the assertions above already failed (the reap did not remove it) -
        # defensive, so a genuine regression here does not ALSO leak into the next run.
        Remove-DenyTestWorktree -MainCheckoutRoot $script:MainCheckoutRoot -Path $orphanDir
    }
}
elseif (Test-Path -LiteralPath $orphanDir) {
    Remove-DenyTestWorktree -MainCheckoutRoot $script:MainCheckoutRoot -Path $orphanDir
}

}
finally {
    # --- cleanup: remove the temporary worktree created above for $script:WorktreeTarget -------
    #
    # `finally`, not a plain trailing statement - this now runs whether the try
    # block above completed normally OR an uncaught exception unwound through it, which a bare
    # sequential block below Complete-Tests never would (an uncaught error under
    # $ErrorActionPreference = "Stop" skips every remaining top-level statement, this one
    # included). Not covered by Complete-Tests/Reset-Locks: that only clears $script:LockRoot (a
    # temp directory), and this worktree deliberately lives under
    # $script:MainCheckoutRoot\.claude\worktrees\ instead, alongside every real worker/reviewer
    # worktree - the whole point of the fixture is to be a genuine worktree of THIS
    # repo, not a scratch directory.
    if ($script:TestWorktreeCreated) {
        Remove-DenyTestWorktree -MainCheckoutRoot $script:MainCheckoutRoot -Path $script:TestWorktreeDir
    }
}

Complete-Tests
