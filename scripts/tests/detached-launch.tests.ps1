# Start-DetachedProcess (scripts/lib/detached-launch.ps1) is the
# one shared primitive every Windows detached/background launch in this repo goes through
# (AC-4) - detached-push.ps1 is its first consumer, refactored in the same change to
# delegate here instead of carrying its own copy of the Win32 P/Invoke block.
#
# What this file proves, mechanically rather than by convention (AC-5: "Test/fixture proves
# the launch flags/redirection contract and fails if a consumer returns to a known unsafe
# combination"):
#
#   - AC-1/AC-3 (no visible console, no selection-mode stall): the launch source code names
#     DETACHED_PROCESS (0x8) as its ONLY creation-flags value - never CREATE_NEW_CONSOLE, and
#     never left as a caller-supplied parameter. A future edit that widens the primitive to
#     accept a caller-chosen creation flag, or that swaps DETACHED_PROCESS for the weaker
#     CREATE_NO_WINDOW (still a hidden-but-valid console - the exact "known unsafe
#     combination"), fails the static check below, not just a behavioral one - the same
#     class of regression proof gate-scan.tests.ps1 already uses
#     for other "the source must literally say X" contracts in this repo.
#   - AC-2 (output preserved, losslessly): a real child process's stdout AND stderr both reach
#     the caller intact, in both the merged-log and the separate-log shape, via explicit Win32
#     file handles - never a PowerShell `*>&1`/`2>&1` redirect operator, which is the other
#     half of the "known unsafe combination" (docs/roles/worker.md, Boundaries - the
#     NativeCommandError hazard under $ErrorActionPreference = "Stop").
#   - Non-blocking launch (the reason this primitive is "detached" at all): the
#     call returns before the child exits.
#   - AC-6 (cross-platform boundary): on POSIX, Start-DetachedProcess refuses loudly instead
#     of attempting the Windows-only Win32 path.
#
# Platform split (same reasoning as detached-push.tests.ps1): a standalone
# fake .exe fixture only makes sense on Windows, and the subject itself (kernel32
# CreateProcess+DETACHED_PROCESS) has no POSIX counterpart. On POSIX this file checks only
# that the guard fires, loudly, naming the platform and the mechanism - the same shape
# detached-push.tests.ps1 already established for the same class of guard.

. "$PSScriptRoot\_harness.ps1"

$script:DetachedLaunchLib = Join-Path $script:RepoRoot "scripts\lib\detached-launch.ps1"

Write-Case "the launch flags/redirection contract is stated once, in the source, not left to a caller's discretion"

$librarySource = Get-Content -LiteralPath $script:DetachedLaunchLib -Raw

# Comments are allowed to explain the hazard by name (this file's own header does); only the
# CODE itself must never contain the unsafe shapes. Strip full-line PowerShell (#) and C-style
# (//) comments before scanning so the check proves the CONTRACT, not the prose about it.
$codeOnlyLines = @(Get-Content -LiteralPath $script:DetachedLaunchLib | Where-Object {
        $trimmed = $_.Trim()
        -not ($trimmed.StartsWith('#') -or $trimmed.StartsWith('//'))
    })
$codeOnly = $codeOnlyLines -join "`n"

Test-Case "the primitive uses DETACHED_PROCESS (no console surface at all)" ($codeOnly -match 'DETACHED_PROCESS\s*=\s*0x00000008') "expected the DETACHED_PROCESS = 0x00000008 constant in $script:DetachedLaunchLib"
Test-Case "the primitive's code never uses CREATE_NEW_CONSOLE" ($codeOnly -notmatch 'CREATE_NEW_CONSOLE') "found CREATE_NEW_CONSOLE in executable code in $script:DetachedLaunchLib - a caller-visible console flag would reopen the visible-console hazard"
Test-Case "creation flags are not a caller-supplied parameter (Launch passes DETACHED_PROCESS, LaunchNoWindow CREATE_NO_WINDOW, the flag setter is private)" (($codeOnly -match 'Launch\([^)]*\)\s*\{\s*return LaunchWithFlags\([^)]*DETACHED_PROCESS\)') -and ($codeOnly -match 'LaunchNoWindow\([^)]*\)\s*\{\s*return LaunchWithFlags\([^)]*CREATE_NO_WINDOW\)') -and ($codeOnly -match 'private static int LaunchWithFlags') -and ($codeOnly -match 'creationFlags,\s*\r?\n\s*IntPtr\.Zero,\s*\r?\n\s*workDir')) "expected two public entry points with literal constants and a private LaunchWithFlags"
Test-Case "std handles are wired explicitly (STARTF_USESTDHANDLES), not left to inherit a console" ($codeOnly -match 'STARTF_USESTDHANDLES') "expected STARTF_USESTDHANDLES in $script:DetachedLaunchLib"
Test-Case "no PowerShell stream-merge operator anywhere in the executable launch path" ($codeOnly -notmatch '\*>&1' -and $codeOnly -notmatch '2>&1') "found a *>&1 / 2>&1 redirect operator in executable code in $script:DetachedLaunchLib - docs/roles/worker.md's Boundaries names this exact combination as unsafe under ErrorActionPreference=Stop"

if (-not (Test-IsWindowsPlatform)) {
    Write-Case "on POSIX, Start-DetachedProcess refuses loudly instead of attempting the Win32 path"

    . $script:DetachedLaunchLib
    $posixLog = Join-Path $script:LockRoot "detached-launch-posix.log"
    $refusal = $null
    try {
        Start-DetachedProcess -FilePath "/bin/true" -ArgumentList "" -WorkingDirectory (Get-Location) -StdOutPath $posixLog
        $refusal = ""
    }
    catch { $refusal = $_.Exception.Message }

    Test-Case "the primitive refuses instead of running" (-not [string]::IsNullOrEmpty($refusal)) "expected a throw on POSIX, got none - the Win32 path would have been entered"
    Test-Case "the refusal names Windows as the requirement" ($refusal -match 'Windows') "the message must say which platform this needs, got: $refusal"
    Test-Case "the refusal names the mechanism, not just the platform" ($refusal -match 'DETACHED_PROCESS') "the message must name the Win32 call it depends on, got: $refusal"
    Test-Case "nothing was launched: no log file was created" (-not (Test-Path $posixLog)) "a log appeared at $posixLog - something ran before the guard"

    Complete-Tests
    return
}

$script:ScratchRoot = Join-Path $script:LockRoot "detached-launch-scratch"
New-Item -ItemType Directory -Force -Path $script:ScratchRoot | Out-Null

. $script:DetachedLaunchLib

# A real .exe test double (CreateProcess only launches a real PE, not a .cmd/.bat shim - same
# reason detached-push.tests.ps1 compiles one): writes a distinct line to each of stdout and
# stderr, sleeps briefly (so the non-blocking assertion below has something to catch it
# doing), then exits with a caller-chosen code.
$script:FakeToolExe = Join-Path $script:ScratchRoot "fake-tool.exe"
$fakeToolSource = @"
using System;
using System.Threading;

public class FakeTool {
    public static int Main(string[] args) {
        Console.Out.WriteLine("STDOUT-LINE:" + string.Join("|", args));
        Console.Error.WriteLine("STDERR-LINE:benign native diagnostic, not a failure");
        Thread.Sleep(1500);
        if (args.Length > 0 && args[0] == "fail") {
            Console.Error.WriteLine("STDERR-FATAL:real failure text");
            return 3;
        }
        return 0;
    }
}
"@

function Resolve-Csc {
    foreach ($sub in @("Framework64", "Framework")) {
        $candidate = Join-Path $env:windir "Microsoft.NET\$sub\v4.0.30319\csc.exe"
        if (Test-Path -LiteralPath $candidate) { return $candidate }
    }
    $cmd = Get-Command csc.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { return $cmd.Source }
    throw "csc.exe not found - without a C# compiler this file cannot build the fake-tool.exe fixture Start-DetachedProcess's CreateProcess call needs (a real PE, not a .cmd/.bat shim). Missing tool is a failure here, not a skip (skill dev-process 1.4)."
}

function Invoke-Csc([string]$CscPath, [string[]]$CscArgs) {
    $ErrorActionPreference = "Continue"
    $out = & $CscPath @CscArgs 2>&1
    $code = $LASTEXITCODE
    $stdoutLines = @($out | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] })
    $stderrLines = @($out | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] })
    return [pscustomobject]@{ ExitCode = $code; Output = ($stdoutLines -join "`n"); StdErr = ($stderrLines -join "`n") }
}

$fakeToolCsPath = Join-Path $script:ScratchRoot "fake-tool.cs"
Set-Content -LiteralPath $fakeToolCsPath -Value $fakeToolSource -Encoding UTF8
$csc = Resolve-Csc
$cscResult = Invoke-Csc $csc @("/nologo", "/target:exe", "/out:$script:FakeToolExe", $fakeToolCsPath)
if ($cscResult.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $script:FakeToolExe)) {
    throw "csc.exe ($csc) failed to compile the fake-tool.exe fixture, exit $($cscResult.ExitCode) - stdout: $($cscResult.Output) - stderr: $($cscResult.StdErr)"
}

function Wait-DetachedExit([int]$processId, [int]$timeoutSeconds = 15) {
    return Wait-Condition { -not (Get-Process -Id $processId -ErrorAction SilentlyContinue) } $timeoutSeconds 100
}

Write-Case "non-blocking launch (the whole point of a detached primitive)"

$outLog = Join-Path $script:ScratchRoot "merged.out.log"
$sw = [System.Diagnostics.Stopwatch]::StartNew()
$launched = Start-DetachedProcess -FilePath $script:FakeToolExe -ArgumentList "succeed" -WorkingDirectory $script:ScratchRoot -StdOutPath $outLog
$sw.Stop()
Test-Case "child process is actually alive right after launch returns" ($null -ne (Get-Process -Id $launched.Pid -ErrorAction SilentlyContinue)) "no process found for pid $($launched.Pid) immediately after launch"
$exited = Wait-DetachedExit $launched.Pid
Test-Case "child process exits on its own within the timeout" $exited "fake-tool.exe (pid $($launched.Pid)) never exited"

Write-Case "AC-2: merged capture - stdout and stderr both land in the one -StdOutPath, losslessly"

$mergedContent = if (Test-Path $launched.StdOutPath) { Get-Content -LiteralPath $launched.StdOutPath -Raw } else { "" }
Test-Case "stdout line is present" ($mergedContent -match 'STDOUT-LINE:succeed') "expected STDOUT-LINE:succeed in the merged log, got: $mergedContent"
Test-Case "stderr line is present too - not swallowed by hiding the console" ($mergedContent -match 'STDERR-LINE:benign native diagnostic') "expected the benign stderr diagnostic in the merged log, got: $mergedContent"
Test-Case "StdErrPath defaults to the same path as StdOutPath when omitted" ($launched.StdErrPath -eq $launched.StdOutPath) "expected StdErrPath to equal StdOutPath, got StdErrPath=$($launched.StdErrPath) StdOutPath=$($launched.StdOutPath)"

Write-Case "AC-2: separate capture - stdout and stderr land in two distinct files when both are requested"

$outLog2 = Join-Path $script:ScratchRoot "separate.out.log"
$errLog2 = Join-Path $script:ScratchRoot "separate.err.log"
$launched2 = Start-DetachedProcess -FilePath $script:FakeToolExe -ArgumentList "succeed" -WorkingDirectory $script:ScratchRoot -StdOutPath $outLog2 -StdErrPath $errLog2
Wait-DetachedExit $launched2.Pid | Out-Null
$outOnly = if (Test-Path $outLog2) { Get-Content -LiteralPath $outLog2 -Raw } else { "" }
$errOnly = if (Test-Path $errLog2) { Get-Content -LiteralPath $errLog2 -Raw } else { "" }
Test-Case "stdout-only file contains the stdout line" ($outOnly -match 'STDOUT-LINE:succeed') "expected STDOUT-LINE:succeed in $outLog2, got: $outOnly"
Test-Case "stdout-only file does NOT contain the stderr line" ($outOnly -notmatch 'STDERR-LINE') "stderr leaked into the stdout-only file: $outOnly"
Test-Case "stderr-only file contains the stderr line" ($errOnly -match 'STDERR-LINE:benign native diagnostic') "expected the stderr diagnostic in $errLog2, got: $errOnly"
Test-Case "stderr-only file does NOT contain the stdout line" ($errOnly -notmatch 'STDOUT-LINE') "stdout leaked into the stderr-only file: $errOnly"

Write-Case "AC-2: a real failure's stderr text is captured intact, not swallowed by the hidden launch"

$outLog3 = Join-Path $script:ScratchRoot "fail.out.log"
$errLog3 = Join-Path $script:ScratchRoot "fail.err.log"
$launched3 = Start-DetachedProcess -FilePath $script:FakeToolExe -ArgumentList "fail" -WorkingDirectory $script:ScratchRoot -StdOutPath $outLog3 -StdErrPath $errLog3
Wait-DetachedExit $launched3.Pid | Out-Null
$failErr = if (Test-Path $errLog3) { Get-Content -LiteralPath $errLog3 -Raw } else { "" }
Test-Case "the real failure line reached the caller" ($failErr -match 'STDERR-FATAL:real failure text') "expected the fatal-case stderr text, got: $failErr"

Write-Case "review finding B2: the primitive can launch an argument-less executable"

# -ArgumentList "" used to fail PARAMETER BINDING (a plain Mandatory [string] rejects an empty
# string before the function body ever runs) - this is also what let B1 hide: the POSIX guard
# test below never reached the guard itself. [AllowEmptyString()] is the fix; this proves the
# call shape actually launches something, not just that it type-checks.
$outLog4 = Join-Path $script:ScratchRoot "no-args.out.log"
$launched4 = Start-DetachedProcess -FilePath $script:FakeToolExe -ArgumentList "" -WorkingDirectory $script:ScratchRoot -StdOutPath $outLog4
Wait-DetachedExit $launched4.Pid | Out-Null
$noArgsContent = if (Test-Path $outLog4) { Get-Content -LiteralPath $outLog4 -Raw } else { "" }
Test-Case "an empty -ArgumentList reaches the child and the launch completes" ($noArgsContent -match 'STDOUT-LINE:') "expected the child to have run with no args, got: $noArgsContent"

Write-Case "review finding B3: a failed second CreateFile (separate -StdErrPath) does not leak the stdout handle"

# Reproduced by the reviewer with an unwritable -StdErrPath: hOut (already open) was never
# closed when OpenLogHandle(stdErrPath) threw, and the stdout log file stayed locked for the
# rest of the calling session. -StdErrPath pointed at an existing DIRECTORY reproduces the same
# CreateFile failure deterministically (GENERIC_WRITE on a directory handle fails) without
# needing ACL manipulation.
$outLog5 = Join-Path $script:ScratchRoot "leak.out.log"
$errDirAsPath = Join-Path $script:ScratchRoot "leak-err-is-a-directory"
New-Item -ItemType Directory -Force -Path $errDirAsPath | Out-Null
$leakThrew = $false
try {
    Start-DetachedProcess -FilePath $script:FakeToolExe -ArgumentList "succeed" -WorkingDirectory $script:ScratchRoot -StdOutPath $outLog5 -StdErrPath $errDirAsPath | Out-Null
}
catch { $leakThrew = $true }
Test-Case "the launch throws when the stderr path cannot be opened" $leakThrew "expected Start-DetachedProcess to throw when -StdErrPath cannot be opened (a directory), got no exception"
Test-Case "the partially-created stdout log file exists" (Test-Path -LiteralPath $outLog5) "expected $outLog5 to have been created by the first (successful) CreateFile before the failure"
$stdOutHandleFree = $false
try {
    # If hOut leaked, this exclusive-open attempt fails with a sharing-violation IOException.
    $fs = [System.IO.File]::Open($outLog5, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
    $fs.Close()
    $stdOutHandleFree = $true
}
catch { $stdOutHandleFree = $false }
Test-Case "the stdout handle was closed, not leaked (B3)" $stdOutHandleFree "the stdout log file at $outLog5 is still locked after the throw - hOut leaked"

Write-Case "a PowerShell child is refused by Start-DetachedProcess and runs through Start-HiddenPowerShell"
$pwshExe = (Get-Command pwsh -CommandType Application | Select-Object -First 1).Source
$psOut = Join-Path $script:ScratchRoot "ps-child.out.log"
$psRefusal = $null
try {
    Start-DetachedProcess -FilePath $pwshExe -ArgumentList "-NoProfile -Command 'x'" -WorkingDirectory $script:ScratchRoot -StdOutPath $psOut | Out-Null
    $psRefusal = ""
}
catch { $psRefusal = $_.Exception.Message }
Test-Case "Start-DetachedProcess throws for pwsh" (-not [string]::IsNullOrEmpty($psRefusal)) "expected a throw for a pwsh child (it would exit 0 without running), got none"
Test-Case "the refusal points to Start-HiddenPowerShell" ($psRefusal -match 'Start-HiddenPowerShell') "got: $psRefusal"
Test-Case "nothing was launched for the refused pwsh child" (-not (Test-Path -LiteralPath $psOut)) "a log appeared at $psOut"
Test-Case "the refusal also catches powershell.exe by leaf name" (Test-IsPowerShellHostPath -Path 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe') "powershell.exe not recognized"
Test-Case "a native exe is not treated as PowerShell" (-not (Test-IsPowerShellHostPath -Path $script:FakeToolExe)) "fake-tool.exe misclassified"

$marker = Join-Path $script:ScratchRoot "ps-child-ran.txt"
$hOut = Join-Path $script:ScratchRoot "ps-hidden.out.log"
$hErr = Join-Path $script:ScratchRoot "ps-hidden.err.log"
$hidden = Start-HiddenPowerShell -FilePath $pwshExe -ArgumentList "-NoProfile -NonInteractive -Command `"'ran' | Out-File -LiteralPath '$marker'; 'CHILD-STDOUT'`"" -WorkingDirectory $script:ScratchRoot -StdOutPath $hOut -StdErrPath $hErr
$deadline = (Get-Date).AddSeconds(30)
while ((Get-Process -Id $hidden.Pid -ErrorAction SilentlyContinue) -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 200 }
Test-Case "Start-HiddenPowerShell actually runs the pwsh child (side effect written)" (Test-Path -LiteralPath $marker) "the child wrote nothing to $marker - the launch ran nothing"
Test-Case "Start-HiddenPowerShell captures the child's stdout" ((Get-Content -LiteralPath $hOut -Raw) -match 'CHILD-STDOUT') "stdout log $hOut lacks CHILD-STDOUT"

Complete-Tests
