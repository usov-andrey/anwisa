# Canonical Windows detached-process launcher.
#
# Problem this closes. A worker/dispatcher session on Windows sometimes needs to launch a
# long-running native command (verify.ps1, git push, ...) and keep going without blocking a
# synchronous tool call on it. The informal way to do that -
# `Start-Process ... -WindowStyle Hidden` with PowerShell's own `*>&1`/`2>&1` redirection, or
# no window-hiding at all - has two independent failure modes, both reproduced on this
# project's own history:
#
#   1. A visible interactive console can appear on the owner's desktop. A stray click puts it
#      into Quick-Edit "selection mode", which PAUSES the child's console output - a UI
#      nuisance that turns into a false "hung run" the next time anyone polls the log.
#   2. Hiding the window while still relying on PowerShell's own stream-merge redirection
#      (`*>&1`/`2>&1`) interacts badly with native stderr: under
#      `$ErrorActionPreference = "Stop"`, PowerShell 5.1 can wrap a native tool's benign
#      informational stderr into a terminating `NativeCommandError` and kill the run with no
#      visible error text (docs/roles/worker.md, Boundaries - the historical launch incident that
#      established this constraint, restated here since this file is what closes it
#      mechanically). Explicit OS-level `RedirectStandardOutput`/`RedirectStandardError` (or,
#      here, raw Win32 file handles) is the safe pattern - never PowerShell's own redirect
#      operators.
#
# The fix: one primitive. `scripts/detached-push.ps1` already proved the
# correct Win32 shape for exactly this: launch the target .exe DIRECTLY via kernel32
# `CreateProcess` with the `DETACHED_PROCESS` creation flag (0x8) - stricter than .NET
# `ProcessStartInfo.CreateNoWindow`/`Start-Process -WindowStyle Hidden`
# (`CREATE_NO_WINDOW`, 0x08000000), which still leaves the child a hidden-but-VALID console
# that a Quick-Edit click could still latch onto if anything ever un-hid it.
# `DETACHED_PROCESS` gives the child NO console at all, ever - no visible console and no
# selection-mode stall hold by construction, not by convention. stdin is left NULL, stdout/stderr point at real files via
# explicit `CreateFile` handles set on the child's own `STARTUPINFO` - no console surface, no
# PowerShell stream operator anywhere in the path.
#
# This file generalizes that Win32 launch out of detached-push.ps1 into a single shared
# primitive so a second copy of the same P/Invoke block never has to be hand-written again
# (one primitive rather than copied invocation snippets across role prose/scripts).
# detached-push.ps1 itself calls this file instead of defining its own `RfgDetachedGit` type;
# its own header keeps the git-specific auth investigation, which is scoped to git, not to the
# launch mechanism.
#
# Contract:
#   Start-DetachedProcess -FilePath <exe> -ArgumentList <string> -WorkingDirectory <dir> `
#       -StdOutPath <path> [-StdErrPath <path>]
#
#   -StdErrPath is optional. Omitted, stdout and stderr both land in -StdOutPath, same as
#   detached-push.ps1's merged-log contract (proven correct for git's own interleaved
#   stdout/stderr). Passed, stdout and stderr are captured into two
#   separate files - the "captured separately" branch, needed by a consumer (verify.ps1's
#   own native-tool-stderr hazard, see above) that wants to tell the two apart.
#
#   Returns immediately (does not wait for the child to exit) with
#   [pscustomobject]@{ Pid = <int>; StdOutPath = <path>; StdErrPath = <path> }. Same polling
#   contract as detached-push.ps1: the caller reads liveness via
#   `Get-Process -Id <pid> -ErrorAction SilentlyContinue` (there is no shell in the path to
#   append a completion marker or hand back a numeric exit code - see detached-push.ps1's own
#   header for why that shape is deliberate, not a limitation of this file) and content via
#   `Get-Content -LiteralPath <StdOutPath/StdErrPath>`.
#
# KNOWN LIMITATION (review finding F4, reproduced 2026-08-30): a PowerShell CHILD
# launched through this primitive does not work. `powershell.exe` (5.1) and a Store-packaged
# `pwsh.exe`, both launched via `Start-DetachedProcess`, produced no output, no side effects,
# and exit code 0 for a command that plainly should have written a file and printed text - the
# identical command under a plain .NET `CreateNoWindow` redirect worked normally, and every
# other child type tried against this primitive (`git.exe`, `cmd.exe`, a .NET console .exe)
# captured fine. This matches detached-push.ps1's own header note that a nested `powershell.exe`
# under a raw `DETACHED_PROCESS` "crashed immediately ... with no log file created at all" -
# apparently PowerShell's own host needs a console surface (even a hidden one) to initialize at
# all, and `DETACHED_PROCESS` gives it none. Practically: do NOT point -FilePath at
# `powershell.exe`/`pwsh.exe` through this primitive expecting it to run a `-Command`/`-File`
# payload - it will look like a fast, clean, silent success (exit 0, empty logs) instead of the
# loud failure skill dev-process 1.4 asks for, which is exactly the false-quiet-run class this
# primitive exists to prevent. A future detached `verify.ps1` consumer of this file therefore cannot
# launch `pwsh.exe -File verify.ps1` directly through Start-DetachedProcess as-is; either
# `verify.ps1` itself needs to become a native launch target, or that consumer needs its own
# investigation into why a PowerShell host fails to start here - out of scope for this file
# until a real consumer hits it (only build the fix once a reproduced gap needs it).
#
# Windows-only, and it says so instead of failing obscurely (same rule as
# detached-push.ps1). `CreateProcess`+`DETACHED_PROCESS` is a kernel32 P/Invoke
# with no POSIX equivalent - the failure mode this guards against is a DllNotFoundException
# several frames deep inside generated C#, only at the moment the process is launched, instead
# of a clear message naming the platform and the mechanism up front. A POSIX consumer of this file is never blocked by the guard:
# nothing in this repository calls Start-DetachedProcess from a POSIX code path today, and any
# future POSIX equivalent (a background launch that avoids a TTY, if that ever becomes a real
# gap - only build it once a reproduced failure asks for it) is a separate file, not
# a branch bolted onto this one.
. "$PSScriptRoot/platform.ps1"

if (-not ("RfgDetachedProcess" -as [type])) {
    Add-Type -Language CSharp -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
using System.Text;

public static class RfgDetachedProcess {
    [StructLayout(LayoutKind.Sequential)]
    public struct STARTUPINFO {
        public Int32 cb;
        public string lpReserved;
        public string lpDesktop;
        public string lpTitle;
        public Int32 dwX;
        public Int32 dwY;
        public Int32 dwXSize;
        public Int32 dwYSize;
        public Int32 dwXCountChars;
        public Int32 dwYCountChars;
        public Int32 dwFillAttribute;
        public Int32 dwFlags;
        public Int16 wShowWindow;
        public Int16 cbReserved2;
        public IntPtr lpReserved2;
        public IntPtr hStdInput;
        public IntPtr hStdOutput;
        public IntPtr hStdError;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct PROCESS_INFORMATION {
        public IntPtr hProcess;
        public IntPtr hThread;
        public Int32 dwProcessId;
        public Int32 dwThreadId;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct SECURITY_ATTRIBUTES {
        public Int32 nLength;
        public IntPtr lpSecurityDescriptor;
        public Int32 bInheritHandle;
    }

    // Stricter than .NET ProcessStartInfo.CreateNoWindow / Start-Process -WindowStyle Hidden
    // (CREATE_NO_WINDOW, 0x08000000), which still leaves the child a hidden-but-valid console
    // - a latent surface a Quick-Edit click could still latch onto.
    // DETACHED_PROCESS gives the child NO console at all, unless std handles are explicitly
    // supplied below (they are). This is the one and only creation-flags value this type
    // knows how to launch with - there is no parameter that lets a caller ask for
    // CREATE_NEW_CONSOLE or omit DETACHED_PROCESS, on purpose ("no visible console" is a
    // property of the primitive, not a caller's choice to get wrong).
    public const Int32 DETACHED_PROCESS = 0x00000008;
    // For children that need a console to run at all (pwsh, consul): CREATE_NO_WINDOW
    // gives them their OWN console with no window. Unlike inheriting the parent's console
    // (Start-Process -NoNewWindow) it does not attach the child to the parent's conhost, so the
    // Task Scheduler task's `conhost --headless` exits with the pass while the child keeps running.
    public const Int32 CREATE_NO_WINDOW = 0x08000000;
    public const Int32 STARTF_USESTDHANDLES = 0x00000100;
    public const UInt32 GENERIC_WRITE = 0x40000000;
    public const UInt32 FILE_SHARE_READ = 0x1;
    public const UInt32 CREATE_ALWAYS = 2;
    public const UInt32 FILE_ATTRIBUTE_NORMAL = 0x80;

    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Auto)]
    private static extern bool CreateProcess(
        string lpApplicationName,
        StringBuilder lpCommandLine,
        IntPtr lpProcessAttributes,
        IntPtr lpThreadAttributes,
        bool bInheritHandles,
        Int32 dwCreationFlags,
        IntPtr lpEnvironment,
        string lpCurrentDirectory,
        ref STARTUPINFO lpStartupInfo,
        out PROCESS_INFORMATION lpProcessInformation);

    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Auto)]
    private static extern IntPtr CreateFile(
        string lpFileName,
        UInt32 dwDesiredAccess,
        UInt32 dwShareMode,
        ref SECURITY_ATTRIBUTES lpSecurityAttributes,
        UInt32 dwCreationDisposition,
        UInt32 dwFlagsAndAttributes,
        IntPtr hTemplateFile);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool CloseHandle(IntPtr hObject);

    private static IntPtr OpenLogHandle(string path, ref SECURITY_ATTRIBUTES sa) {
        IntPtr h = CreateFile(path, GENERIC_WRITE, FILE_SHARE_READ, ref sa, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, IntPtr.Zero);
        if (h == IntPtr.Zero || h == new IntPtr(-1)) {
            throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error(), "CreateFile(" + path + ") failed");
        }
        return h;
    }

    // Launches exePath/arguments as a DETACHED_PROCESS (no console surface at all - see the
    // constant's own comment) with stdin left NULL (no console, no file - proven fine for
    // git's credential-helper flow, and stdin is never needed by any consumer this file has
    // today) and stdout/stderr pointed at real files via explicit
    // Win32 handles - never a PowerShell `*>&1`/`2>&1` operator anywhere in this path.
    // stdOutPath and stdErrPath may be the SAME path (merged capture, detached-push.ps1's
    // own contract) or two different ones (separate capture) - the caller decides by what it
    // passes; this method does not care which. Returns the new process's PID immediately; does
    // not wait for it to exit (see this file's own header for the polling contract that
    // implies).
    public static int Launch(string exePath, string arguments, string workDir, string stdOutPath, string stdErrPath) {
        return LaunchWithFlags(exePath, arguments, workDir, stdOutPath, stdErrPath, DETACHED_PROCESS);
    }

    // Same as Launch with CREATE_NO_WINDOW (own windowless console) instead of DETACHED_PROCESS.
    public static int LaunchNoWindow(string exePath, string arguments, string workDir, string stdOutPath, string stdErrPath) {
        return LaunchWithFlags(exePath, arguments, workDir, stdOutPath, stdErrPath, CREATE_NO_WINDOW);
    }

    private static int LaunchWithFlags(string exePath, string arguments, string workDir, string stdOutPath, string stdErrPath, Int32 creationFlags) {
        SECURITY_ATTRIBUTES sa = new SECURITY_ATTRIBUTES();
        sa.nLength = Marshal.SizeOf(typeof(SECURITY_ATTRIBUTES));
        sa.bInheritHandle = 1;
        sa.lpSecurityDescriptor = IntPtr.Zero;

        bool merged = string.Equals(stdOutPath, stdErrPath, StringComparison.OrdinalIgnoreCase);
        IntPtr hOut = OpenLogHandle(stdOutPath, ref sa);
        // hOut is already open at this point. If the second CreateFile (separate stderr path)
        // throws, hOut must not leak - close it before the exception propagates (finding B3:
        // reproduced with an unwritable -StdErrPath, which left the stdout log file
        // locked for the rest of the calling session).
        IntPtr hErr;
        if (merged) {
            hErr = hOut;
        } else {
            try {
                hErr = OpenLogHandle(stdErrPath, ref sa);
            } catch {
                CloseHandle(hOut);
                throw;
            }
        }

        STARTUPINFO si = new STARTUPINFO();
        si.cb = Marshal.SizeOf(typeof(STARTUPINFO));
        si.dwFlags = STARTF_USESTDHANDLES;
        si.hStdOutput = hOut;
        si.hStdError = hErr;
        si.hStdInput = IntPtr.Zero;

        PROCESS_INFORMATION pi;
        StringBuilder cmd = new StringBuilder("\"" + exePath + "\" " + arguments);

        bool ok = CreateProcess(
            null,
            cmd,
            IntPtr.Zero,
            IntPtr.Zero,
            true,
            creationFlags,
            IntPtr.Zero,
            workDir,
            ref si,
            out pi);

        int lastError = Marshal.GetLastWin32Error();
        // The child inherited its own copies of hOut/hErr via bInheritHandles; close ours once
        // CreateProcess returns, whether it succeeded or not.
        CloseHandle(hOut);
        if (!merged) { CloseHandle(hErr); }

        if (!ok) {
            throw new System.ComponentModel.Win32Exception(lastError, "CreateProcess failed");
        }

        CloseHandle(pi.hThread);
        CloseHandle(pi.hProcess); // not waited on; PID alone is the liveness signal (see header)
        return pi.dwProcessId;
    }
}
"@
}

function Test-IsPowerShellHostPath {
    param([string]$Path)
    $leaf = [System.IO.Path]::GetFileName(($Path -replace '[\\/]+$', ''))
    return ($leaf -match '^(pwsh|powershell)(\.exe)?$')
}

# The launch PowerShell children need: own windowless console via
# CREATE_NO_WINDOW (Start-NoWindowProcess below; `-WindowStyle Hidden` flashes a window and
# `-NoNewWindow` pins the parent's console); stdout/stderr go to files through OS-level redirection (no *>&1 operator).
# Returns the same shape as Start-DetachedProcess.
function Start-HiddenPowerShell {
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$ArgumentList,
        [Parameter(Mandatory = $true)][string]$WorkingDirectory,
        [Parameter(Mandatory = $true)][string]$StdOutPath,
        [Parameter(Mandatory = $true)][string]$StdErrPath
    )
    if (-not (Test-IsPowerShellHostPath -Path $FilePath)) {
        throw "Start-HiddenPowerShell launches only pwsh/powershell, got '$FilePath'; use Start-DetachedProcess for native executables."
    }
    Start-NoWindowProcess -FilePath $FilePath -ArgumentList $ArgumentList -WorkingDirectory $WorkingDirectory -StdOutPath $StdOutPath -StdErrPath $StdErrPath
}

# Any console child that must run with no window, on its OWN console. On Windows:
# CreateProcess with CREATE_NO_WINDOW (RfgDetachedProcess.LaunchNoWindow), file-handle redirection.
# Not Start-Process -NoNewWindow: that inherits the caller's console, which under the Task
# Scheduler action `conhost --headless` keeps the task running while any child lives. Non-Windows
# has no console window, so Start-Process is enough there.
function Start-NoWindowProcess {
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$ArgumentList,
        [Parameter(Mandatory = $true)][string]$WorkingDirectory,
        [Parameter(Mandatory = $true)][string]$StdOutPath,
        [Parameter(Mandatory = $true)][string]$StdErrPath
    )
    if (Test-IsWindowsPlatform) {
        $childPid = [RfgDetachedProcess]::LaunchNoWindow($FilePath, $ArgumentList, $WorkingDirectory, $StdOutPath, $StdErrPath)
    }
    else {
        $p = Start-Process -FilePath $FilePath -ArgumentList $ArgumentList -WorkingDirectory $WorkingDirectory `
            -NoNewWindow -RedirectStandardOutput $StdOutPath -RedirectStandardError $StdErrPath -PassThru
        $childPid = $p.Id
    }
    [pscustomobject]@{ Pid = $childPid; StdOutPath = $StdOutPath; StdErrPath = $StdErrPath }
}

function Start-DetachedProcess {
    param(
        [Parameter(Mandatory = $true)]
        [string]$FilePath,

        # Mandatory but explicitly allowed to be "": the primitive
        # must be able to launch an executable that takes no arguments at all (e.g. a bare probe
        # .exe) - a plain [string] Mandatory parameter rejects an empty string at BINDING time,
        # before this function's body (and its platform guard) ever runs. [AllowEmptyString()]
        # is what makes that call shape actually reach the guard on POSIX, which is also what
        # B1's regression test depends on.
        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$ArgumentList,

        [Parameter(Mandatory = $true)]
        [string]$WorkingDirectory,

        [Parameter(Mandatory = $true)]
        [string]$StdOutPath,

        # Optional: when omitted, stdout and stderr merge into -StdOutPath (matches
        # detached-push.ps1's proven contract). When given, they are captured separately.
        [string]$StdErrPath
    )

    # A throw, not a silent no-op: a caller that asked for a detached launch and got nothing
    # must not read that as success (skill dev-process 1.4). Test-IsWindowsPlatform is the
    # one definition of the tri-state $IsWindows rule (scripts/lib/platform.ps1) rather than a
    # fourth inline copy.
    if (-not (Test-IsWindowsPlatform)) {
        throw "Start-DetachedProcess is Windows-only: it launches the target process through kernel32!CreateProcess with the DETACHED_PROCESS flag, and that call does not exist outside Windows. A POSIX equivalent for a background launch that avoids a TTY is a separate mechanism, built only once a reproduced failure asks for it, not a branch bolted onto this Windows-specific primitive."
    }

    # KNOWN LIMITATION above, enforced instead of documented: a PowerShell child under
    # DETACHED_PROCESS exits 0 with no output and no side effects. The old loop hit exactly
    # that on its first real pass (30.09: two launches, empty logs, nothing ran).
    if (Test-IsPowerShellHostPath -Path $FilePath) {
        throw "Start-DetachedProcess refuses a PowerShell child ('$FilePath'): under DETACHED_PROCESS it exits 0 without running anything (KNOWN LIMITATION in scripts/lib/detached-launch.ps1). Launch PowerShell with Start-HiddenPowerShell instead."
    }

    $resolvedExe = if (Test-Path -LiteralPath $FilePath) { (Resolve-Path -LiteralPath $FilePath).Path } else { $FilePath }
    $resolvedWorkDir = (Resolve-Path -LiteralPath $WorkingDirectory).Path
    $resolvedStdOut = if ([System.IO.Path]::IsPathRooted($StdOutPath)) { $StdOutPath } else { Join-Path (Get-Location) $StdOutPath }
    $resolvedStdErr = if ($StdErrPath) {
        if ([System.IO.Path]::IsPathRooted($StdErrPath)) { $StdErrPath } else { Join-Path (Get-Location) $StdErrPath }
    }
    else {
        $resolvedStdOut
    }

    $launchedPid = [RfgDetachedProcess]::Launch($resolvedExe, $ArgumentList, $resolvedWorkDir, $resolvedStdOut, $resolvedStdErr)

    [pscustomobject]@{
        Pid        = $launchedPid
        StdOutPath = $resolvedStdOut
        StdErrPath = $resolvedStdErr
    }
}
