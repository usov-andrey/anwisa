# The informally-used detached-push recipe was
# reported to fail git's credential-helper auth ("terminal prompts disabled") even
# though `gh auth status` and a manual credential-helper call succeeded in the same
# process. The investigation could not reproduce that failure across 7 structural
# variants (see scripts/detached-push.ps1's header for the full account) and instead
# found that wrapping the detached git call in an intermediate shell (cmd.exe, nested
# powershell.exe) under a raw DETACHED_PROCESS is itself unreliable. detached-push.ps1
# is the shape that worked every time: git.exe launched DIRECTLY as the DETACHED_PROCESS
# target, stdout+stderr redirected via explicit Win32 file handles, no shell wrapper.
#
# These tests exercise detached-push.ps1's actual contract -- non-blocking launch,
# correct argument passthrough, and complete stdout+stderr capture on both success and
# failure -- against a fake git.exe test double, not the real network/credential path
# (that side is proven on the issue with quoted tool output: a real, non-dry-run push
# of this branch, done with an early build of this script, authenticated and completed
# in 1109.75s -- past the 600s a synchronous tool call can hold open).
#
# CreateProcess (used by detached-push.ps1) can only launch a real PE executable, not a
# .cmd/.bat shim -- unlike the fake-gh .cmd doubles used elsewhere in this
# test suite, so the fake git here is compiled to a real .exe at setup time.
#
# Platform split. Everything below the Windows branch is unreachable on
# macOS/Linux for two independent reasons, and neither is a gap this file can close:
#   1. Building a standalone fake-git.exe at all only makes sense on Windows - reason 2
#      below is what this fixture exists to exercise, and there is no such Win32 call to
#      exercise on POSIX. Historically this file tried to build that .exe via `Add-Type
#      -OutputType ConsoleApplication`, which does not exist on ANY .NET Core-hosted pwsh -
#      not just macOS's pwsh, but Windows's pwsh 7 too (the error reads: "Both the assembly
#      types 'ConsoleApplication' and 'WindowsApplication' are not currently supported").
#      On macOS that killed this file mid-setup with no verdict at all (measured
#      2026-08-14, before this platform split existed). On Windows the fixture now
#      compiles via csc.exe instead (see Resolve-Csc below), precisely because Add-Type
#      can't do it under pwsh 7 either - but there would be nothing to compile FOR on
#      POSIX regardless of which compiler is used.
#   2. The subject itself is Windows-only: detached-push.ps1 P/Invokes kernel32's
#      CreateProcess with DETACHED_PROCESS. There is nothing to test on POSIX beyond the
#      script saying so.
# So on POSIX this file checks exactly that - the guard fires, loudly, naming the platform -
# rather than skipping. A skipped check that reports nothing is the failure mode skill
# dev-process §1.4 exists against; a check that asserts the honest answer is not one.

. "$PSScriptRoot\_harness.ps1"

if (-not (Test-IsWindowsPlatform)) {
    Write-Case "POSIX guard: on POSIX detached-push.ps1 refuses loudly instead of failing obscurely"

    $script:DetachedPush = Join-Path $script:RepoRoot "scripts\detached-push.ps1"
    $posixLog = Join-Path $script:LockRoot "detached-push-posix.log"
    $refusal = $null
    try {
        & $script:DetachedPush -GitArgs "push origin fake-branch" -LogPath $posixLog
        $refusal = ""
    }
    catch { $refusal = $_.Exception.Message }

    Test-Case "the script refuses instead of running" (-not [string]::IsNullOrEmpty($refusal)) "expected a throw on POSIX, got none - the Win32 path would have been entered"
    Test-Case "the refusal names Windows as the requirement" ($refusal -match 'Windows') "the message must say which platform this needs, got: $refusal"
    Test-Case "the refusal names the mechanism, not just the platform" ($refusal -match 'DETACHED_PROCESS') "the message must name the Win32 call it depends on, got: $refusal"
    Test-Case "nothing was launched: no log file was created" (-not (Test-Path $posixLog)) "a log appeared at $posixLog - something ran before the guard"

    Complete-Tests
    return
}

$script:ScratchRoot = Join-Path $script:LockRoot "detached-push-scratch"
New-Item -ItemType Directory -Force -Path $script:ScratchRoot | Out-Null

$script:DetachedPush = Join-Path $script:RepoRoot "scripts\detached-push.ps1"

# A real .exe test double: prints its args, then either a fixed success line or a
# `fatal:` failure line (both interleaving stdout/stderr, same as real git), sleeping
# first so the launch-is-non-blocking assertion below has something to catch it doing.
# `Console.Error.Write` and `Console.Out.Write` both end up in the same log file: the
# script under test points hStdOutput and hStdError at the same handle, exactly like
# the real recipe.
$script:FakeGitExe = Join-Path $script:ScratchRoot "fake-git.exe"
$fakeGitSource = @"
using System;
using System.Threading;

public class FakeGit {
    public static int Main(string[] args) {
        string joined = string.Join("|", args);
        Console.Out.WriteLine("ARGS:" + joined);
        Thread.Sleep(2500);
        if (args.Length > 0 && args[0] == "fail") {
            Console.Error.WriteLine("fatal: could not read Username for 'https://github.com': terminal prompts disabled");
            return 128;
        }
        Console.Out.WriteLine("To https://github.com/usov-andrey/anwisa.git");
        Console.Out.WriteLine(" * [new branch]      fake-branch -> fake-branch");
        return 0;
    }
}
"@

# Locates the legacy .NET Framework C# compiler, needed only to build the fixture below.
# csc.exe is a separate PROCESS, not a PowerShell API, so which Add-Type
# backend pwsh happens to carry is irrelevant to it - and unlike Add-Type on pwsh 7 (Roslyn,
# -OutputType Library only), csc.exe still emits a genuine standalone console .exe, the
# CodeDom-era behaviour Add-Type -OutputType ConsoleApplication used to reach on Windows
# PowerShell 5.1. Not `dotnet build`: this machine carries only the .NET runtime, no SDK -
# `dotnet --list-sdks` here returns nothing, so there is no `dotnet build` to shell out to
# (no GitHub Actions Windows image to worry about matching either - Actions runs again,
# but on a self-hosted Linux runner, not Windows, so this fixture's
# Windows-only csc.exe path has nothing to match there regardless). `Framework64` first
# (matches an x64 host, the common case);
# `Framework` (32-bit) as a fallback. The runtime folder name
# "v4.0.30319" has not changed since .NET Framework 4.0 even as in-place updates advanced
# the framework to 4.8.1 - Microsoft never renamed it, so this is not a version-fragile
# guess.
function Resolve-Csc {
    foreach ($sub in @("Framework64", "Framework")) {
        $candidate = Join-Path $env:windir "Microsoft.NET\$sub\v4.0.30319\csc.exe"
        if (Test-Path -LiteralPath $candidate) { return $candidate }
    }
    $cmd = Get-Command csc.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { return $cmd.Source }
    throw "csc.exe not found (checked Microsoft.NET\Framework64\v4.0.30319, Microsoft.NET\Framework\v4.0.30319, and PATH) - without a C# compiler this file cannot build the fake-git.exe fixture detached-push.ps1's CreateProcess call needs (a real PE, not a .cmd/.bat shim - see file header). Missing tool is a failure here, not a skip (skill dev-process 1.4)."
}

# Same defect shape already fixed for every `& $gh ... 2>&1` call in this
# repo (see stale-review-check.ps1's Invoke-Gh for the canonical writeup): under this
# file's own $ErrorActionPreference = "Stop" (_harness.ps1), a bare `& $csc ... 2>&1`
# would turn ANY stderr line from an otherwise-successful (exit 0) csc.exe run - a
# compiler note, not a failure - into a terminating exception right at the `2>&1` line,
# before $LASTEXITCODE is ever read. Harmless today only because this specific legacy
# csc.exe writes its diagnostics to stdout, not stderr (checked directly against a
# deliberately broken .cs source); the PATH fallback in Resolve-Csc could still hand back
# a different csc.exe (e.g. a Roslyn one from a developer tools install) that behaves
# differently. A function-scoped $ErrorActionPreference = "Continue" stops the throw;
# splitting the merged output by type (stdout lines are [string], stderr lines come back
# as [System.Management.Automation.ErrorRecord]) keeps a harmless note out of the way
# without discarding a genuine failure's stderr text.
function Invoke-Csc([string]$CscPath, [string[]]$CscArgs) {
    $ErrorActionPreference = "Continue"
    $out = & $CscPath @CscArgs 2>&1
    $code = $LASTEXITCODE
    $stdoutLines = @($out | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] })
    $stderrLines = @($out | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] })
    return [pscustomobject]@{
        ExitCode = $code
        Output   = ($stdoutLines -join "`n")
        StdErr   = ($stderrLines -join "`n")
    }
}

$fakeGitCsPath = Join-Path $script:ScratchRoot "fake-git.cs"
Set-Content -LiteralPath $fakeGitCsPath -Value $fakeGitSource -Encoding UTF8
$csc = Resolve-Csc
$cscResult = Invoke-Csc $csc @("/nologo", "/target:exe", "/out:$script:FakeGitExe", $fakeGitCsPath)
if ($cscResult.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $script:FakeGitExe)) {
    throw "csc.exe ($csc) failed to compile the fake-git.exe fixture, exit $($cscResult.ExitCode) - stdout: $($cscResult.Output) - stderr: $($cscResult.StdErr)"
}

function Invoke-DetachedPush([string]$gitArgs, [string]$logName) {
    $logPath = Join-Path $script:ScratchRoot $logName
    if (Test-Path $logPath) { Remove-Item $logPath -Force }
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $result = & $script:DetachedPush -GitArgs $gitArgs -LogPath $logPath -RepoDir $script:ScratchRoot -GitExe $script:FakeGitExe
    $sw.Stop()
    return [pscustomobject]@{
        LaunchMs = $sw.ElapsedMilliseconds
        Pid      = $result.Pid
        LogPath  = $logPath
    }
}

function Wait-DetachedExit([int]$processId, [int]$timeoutSeconds = 15) {
    return Wait-Condition { -not (Get-Process -Id $processId -ErrorAction SilentlyContinue) } $timeoutSeconds 100
}

Write-Case "launch returns without waiting for git to finish (the whole point of detaching)"

$r = Invoke-DetachedPush "succeed" "success.log"
# This used to also assert LaunchMs against an absolute wall-clock threshold
# ("returns in well under the fake git's 2.5s sleep"). Under machine load that threshold
# flaked red on a passing commit (4 false reds across 3 commits, one measured at
# 1819ms against a 1500ms threshold) while the same commit was green on an idle machine.
# Do not re-add an absolute-ms threshold here: the check below already proves the
# non-blocking property without touching a clock -- if launch waited for the fake git's
# Thread.Sleep(2500) to finish, no live process would be observable immediately after it
# returns.
Test-Case "child process is actually alive right after launch returns" ($null -ne (Get-Process -Id $r.Pid -ErrorAction SilentlyContinue)) "no process found for pid $($r.Pid) immediately after launch"

$exited = Wait-DetachedExit $r.Pid
Test-Case "child process exits on its own within the timeout" $exited "fake git (pid $($r.Pid)) never exited"

Write-Case "log captures full stdout+stderr, matching the real recipe's stdout/stderr-same-handle setup"

$content = if (Test-Path $r.LogPath) { Get-Content -LiteralPath $r.LogPath -Raw } else { "" }
Test-Case "success case: log contains the push summary line" ($content -match '\[new branch\]') "log did not contain the expected success text: $content"
Test-Case "success case: no fatal: line leaked in" ($content -notmatch 'fatal:') "unexpected fatal: text in a success-case log: $content"

Write-Case "argument passthrough (no shell in between -- nothing to mangle quoting)"

$content2 = if (Test-Path $r.LogPath) { Get-Content -LiteralPath $r.LogPath -Raw } else { "" }
Test-Case "GitArgs reached the child unmodified" ($content2 -match 'ARGS:succeed') "expected ARGS:succeed in the log, got: $content2"

Write-Case "failure case: git's own fatal: text (the reported auth symptom) is captured, not swallowed"

$rf = Invoke-DetachedPush "fail" "failure.log"
Wait-DetachedExit $rf.Pid | Out-Null
$failContent = if (Test-Path $rf.LogPath) { Get-Content -LiteralPath $rf.LogPath -Raw } else { "" }
Test-Case "failure case: log contains the fatal: line" ($failContent -match 'fatal: could not read Username') "expected the fatal: line, got: $failContent"

Write-Case "branch names / arguments with special characters survive (no shell wrapper to break quoting)"

$rq = Invoke-DetachedPush 'succeed "quoted arg" fix/issue-253-detached-push-auth' "quoting.log"
Wait-DetachedExit $rq.Pid | Out-Null
$quotedContent = if (Test-Path $rq.LogPath) { Get-Content -LiteralPath $rq.LogPath -Raw } else { "" }
Test-Case "branch-like argument with a slash reached the child intact" ($quotedContent -match 'fix/issue-253-detached-push-auth') "expected the branch name in ARGS:, got: $quotedContent"

Complete-Tests
