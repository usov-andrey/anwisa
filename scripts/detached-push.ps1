# Launches `git <GitArgs>` (typically a push) as a truly detached Windows process that
# survives past the calling tool's ~600s synchronous timeout (verify.ps1,
# re-run by the pre-push hook, took 606-692s, longer than the timeout an agent's
# tool call can hold open — the original reason this script exists). **Amended 2026-08-28:**
# that hook is deleted; a plain `git push` no longer re-runs `verify.ps1` locally at
# all (measured 2.6s on a PR head), so the timeout this script was built for no longer
# applies to an ordinary push. It stays useful for whatever else can still make a push slow
# for reasons unrelated to the old hook (network conditions, a very large object) - that is a
# narrower and rarer case than the one this script was written for, not a case that stopped
# existing. This script only launches; it returns in milliseconds and
# does not wait for git to finish. The caller polls -LogPath and the returned PID in
# short synchronous calls (see "Polling" below) — never block a single tool call on it.
#
# Root-cause note. It was reported that the informally-used detached-push
# pattern ([System.Diagnostics.Process]::Start with CreateNoWindow=$true) sometimes
# fails authentication ("could not read Username ... terminal prompts disabled") even
# though `gh auth status` and a manual call to gh's credential helper succeed in the
# same process. Reproduction attempts, with tool output quoted in full on the
# issue (not left in an ephemeral scratchpad), could NOT
# reproduce that failure across 7 structural variants — including .NET CreateNoWindow
# with various redirection combinations, two levels of nesting, and a raw Win32
# CreateProcess call with the DETACHED_PROCESS flag (0x8, stricter than .NET's
# CreateNoWindow: the child gets NO console at all, not even a hidden one) with a
# genuinely NULL stdin handle, run both singly and 6-way concurrent. All of those
# authenticated successfully via the `gh.exe` credential helper
# (`credential.https://github.com.helper = !'...gh.exe' auth git-credential`). The
# strongest of these variants was this very branch's own push, done for real with an
# early build of this script: 1109.75s total (pre-push hook re-ran the full
# verify.ps1, infra-tests alone took 1062.54s) — well past the 600s a synchronous tool
# call can hold open, and it still authenticated and completed cleanly.
#
# What DID break during that investigation: wrapping the detached git invocation in an
# intermediate shell (cmd.exe, or a nested powershell.exe) under the raw DETACHED_PROCESS
# flag is fragile and reproduces every time (3/3 fresh runs quoted on the issue) —
# cmd.exe's own `>` redirection silently produced a log containing nothing but the
# completion marker, despite git actually running and exiting 0 (confirmed by re-running
# the identical wrapper file non-detached as a control: full expected output). A nested
# powershell.exe wrapper crashed immediately instead, with no log file created at all.
# Only launching git.exe DIRECTLY as the DETACHED_PROCESS target, with its stdout/stderr
# redirected via explicit Win32 file handles set on its own STARTUPINFO, was reliable
# every time. That is what this script does — no intermediate shell, and (as a direct
# consequence) no shell available to hand back a numeric exit code either — see Polling
# below for what the caller reads instead.
#
# Because git.exe is launched directly (no wrapper), there is no shell available to
# append a "done" marker after it exits, and the launcher's own process handle to the
# child does not survive the launcher returning (Windows closes it with the launcher).
# The completion signal is therefore PID liveness, not a marker line: poll with
# `Get-Process -Id <pid> -ErrorAction SilentlyContinue` — once it returns nothing, git
# has finished and -LogPath holds its full stdout+stderr already (see -LogPath below).
#
# Usage:
#   scripts/detached-push.ps1 -GitArgs "push origin <branch>" -LogPath <path>
#
# Polling (from the caller, short synchronous calls, never a single blocking wait):
#   Get-Process -Id <pid> -ErrorAction SilentlyContinue   # $null once git has finished
#   Get-Content -LiteralPath <LogPath> -Raw               # git's captured stdout+stderr
#
# A log with no `fatal:`/`error:` line and a `To <url>` / `[new branch]` /
# `<sha>..<sha>` summary is success; `fatal: could not read Username ...` (or any other
# `fatal:`) is the failure this issue investigated.

param(
    [Parameter(Mandatory = $true)]
    [string]$GitArgs,

    [Parameter(Mandatory = $true)]
    [string]$LogPath,

    [string]$RepoDir = (Split-Path -Parent $PSScriptRoot),

    # Test seam: point at a stand-in for git.exe instead of resolving through PATH.
    [string]$GitExe = "git.exe"
)

# Windows-only, and it says so instead of failing obscurely. Everything
# below runs through the shared kernel32 CreateProcess/DETACHED_PROCESS primitive - there is
# no such call outside Windows, and the mechanism is not a portable detail of this script but
# its whole subject (see the header). Without this guard the failure on macOS is a
# DllNotFoundException from inside generated C#, several frames away from the cause, and only
# at the moment the process is launched - a known class of confusing platform failure.
#
# A throw, not a silent no-op: a caller that asked for a detached push and got nothing must not
# read that as success (skill dev-process §1.4). Test-IsWindowsPlatform is the one
# definition of the tri-state $IsWindows rule (scripts/lib/platform.ps1) rather
# than a fourth inline copy.
#
# **Amended.** The raw kernel32 P/Invoke block that used to live here directly
# (`RfgDetachedGit`) is generalized into `scripts/lib/detached-launch.ps1`'s
# `Start-DetachedProcess` - a single shared primitive, so the exact same
# Win32 shape this file's own investigation proved correct does not have to be
# hand-copied into a second script (verify.ps1's own detached-run path, or any future
# consumer) as a third P/Invoke block. This file keeps its own git-specific header (the auth
# investigation above is scoped to git, not to the launch mechanism) and delegates the actual
# launch.
. "$PSScriptRoot/lib/platform.ps1"
if (-not (Test-IsWindowsPlatform)) {
    throw "detached-push.ps1 is Windows-only: it launches git through kernel32!CreateProcess with the DETACHED_PROCESS flag, and that call does not exist outside Windows. The reason this script was built (a push must survive the 600-second synchronous tool-call timeout) no longer applies to an ordinary push - the pre-push hook that used to re-run verify.ps1 on every push (measured 2026-08-14: 517-570s on the Mac, right at that boundary) is deleted, and a plain git push now takes single-digit seconds on any platform. A push can still be slow for reasons unrelated to that old hook (network, a very large object); a POSIX mechanism for that narrower case is a separate task, not this file."
}

. "$PSScriptRoot/lib/detached-launch.ps1"

$resolvedGit = if (Test-Path -LiteralPath $GitExe) { (Resolve-Path -LiteralPath $GitExe).Path } else { $GitExe }
$resolvedRepoDir = (Resolve-Path -LiteralPath $RepoDir).Path
$resolvedLogPath = if ([System.IO.Path]::IsPathRooted($LogPath)) { $LogPath } else { Join-Path (Get-Location) $LogPath }

# Merged stdout+stderr into the one -LogPath, matching this script's own proven contract
# (git interleaves both onto the same stream in practice, and the polling contract
# below has always read a single combined log).
$launched = Start-DetachedProcess -FilePath $resolvedGit -ArgumentList $GitArgs `
    -WorkingDirectory $resolvedRepoDir -StdOutPath $resolvedLogPath

[pscustomobject]@{
    Pid     = $launched.Pid
    LogPath = $launched.StdOutPath
}
