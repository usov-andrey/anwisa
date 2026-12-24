# Process parentage and hard-kill-the-tree, on Windows (Toolhelp32) and POSIX (`ps`).
#
# Split out of scripts/lib/proc.ps1: that file mixed this domain with
# gh-output encoding and TCP-port probing under one name. This file carries only the
# process-tree concern; scripts/lib/gh-encoding.ps1 and scripts/lib/ports.ps1 carry the other
# two.
#
# Why a separate file (original rationale). Review pass 4 found the SAME defect in
# three places at once - in `serve.ps1`, in the test harness, and in the fake bridge. That's
# the direct cost of duplication: you fix it in one place and forget the other two. Here
# there's a single definition, and the tests exercise exactly the code that runs in
# production.
#
# Dot-sourced: . "$PSScriptRoot/lib/process-tree.ps1"

# Test-IsWindowsPlatform (the tri-state $IsWindows check) lives in
# platform.ps1, not here - dot-sourced by this file itself rather than left to every caller to
# remember, since some callers of this file source only it, not platform.ps1 too. Idempotent: a
# caller that already sourced platform.ps1 first just redefines the same function.
. "$PSScriptRoot/platform.ps1"

# Process parentage straight from the kernel, via Toolhelp32.
#
# Review pass 5: the sandbox forbids `Get-CimInstance`, `Get-WmiObject`, AND `taskkill`.
# A tree walk built on those is blind there: three tests turn red, ports stay busy. Same
# lesson as with `Get-NetTCPConnection` - I was again asking a middleman instead of the
# source.
#
# `CreateToolhelp32Snapshot` is a plain kernel32 call: it needs neither the WMI service nor
# DCOM nor external programs. Compilation costs about a second, so it's done once and only
# when the tree is actually needed - most callers never touch it at all.
$script:toolhelpReady = $null

function Initialize-Toolhelp {
    if ($null -ne $script:toolhelpReady) { return $script:toolhelpReady }
    try {
        if (-not ("RfgProcTree" -as [type])) {
            Add-Type -ErrorAction Stop -TypeDefinition @"
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;

public static class RfgProcTree {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Auto)]
    private struct PROCESSENTRY32 {
        public uint dwSize;
        public uint cntUsage;
        public uint th32ProcessID;
        public IntPtr th32DefaultHeapID;
        public uint th32ModuleID;
        public uint cntThreads;
        public uint th32ParentProcessID;
        public int pcPriClassBase;
        public uint dwFlags;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)]
        public string szExeFile;
    }

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr CreateToolhelp32Snapshot(uint dwFlags, uint th32ProcessID);
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Auto)]
    private static extern bool Process32First(IntPtr hSnapshot, ref PROCESSENTRY32 lppe);
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Auto)]
    private static extern bool Process32Next(IntPtr hSnapshot, ref PROCESSENTRY32 lppe);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool CloseHandle(IntPtr hObject);

    public sealed class Entry {
        public int ProcessId; public int ParentId; public string Name;
    }

    // Every process with its parent and exe name, from one kernel snapshot. The window
    // observer needs the name; ParentPairs below needs only the pids.
    public static Entry[] ProcessEntries() {
        List<Entry> list = new List<Entry>();
        IntPtr snap = CreateToolhelp32Snapshot(0x00000002, 0);
        if (snap == IntPtr.Zero || snap == new IntPtr(-1)) { return list.ToArray(); }
        try {
            PROCESSENTRY32 e = new PROCESSENTRY32();
            e.dwSize = (uint)Marshal.SizeOf(typeof(PROCESSENTRY32));
            if (!Process32First(snap, ref e)) { return list.ToArray(); }
            do {
                list.Add(new Entry { ProcessId = (int)e.th32ProcessID, ParentId = (int)e.th32ParentProcessID, Name = e.szExeFile });
            } while (Process32Next(snap, ref e));
        } finally { CloseHandle(snap); }
        return list.ToArray();
    }

    // Pairs of "process, its parent". We don't interpret anything here: the decision of
    // who counts as a descendant is made by PowerShell.
    public static int[][] ParentPairs() {
        List<int[]> list = new List<int[]>();
        foreach (Entry e in ProcessEntries()) { list.Add(new int[] { e.ProcessId, e.ParentId }); }
        return list.ToArray();
    }
}
"@
        }
        $script:toolhelpReady = $true
    }
    catch { $script:toolhelpReady = $false }
    return $script:toolhelpReady
}

# Process parentage on POSIX.
#
# Every source above is Windows-only, and not in the soft "degrades to a fallback" sense:
# `CreateToolhelp32Snapshot` lives in kernel32.dll and `Win32_Process` is a WMI class, so on
# macOS all three fallbacks miss and `Get-ProcessParentPairs` returned an empty array. That
# is not a cosmetic gap - an empty array makes `Get-DescendantProcessIds` return nothing,
# `Stop-ProcessTreeHard` then kills only the wrapper and falls through to `taskkill.exe`,
# which does not exist here either. Measured on this machine before the fix: the tree walk
# found 0 pairs, so the helper process behind a shim survived cleanup and the port stayed busy.
#
# `ps -A -o pid=,ppid=` is the replacement, and it is the one the diagnosis
# (proposals/2026-08-13-macos-infrastructure-support.md §6.1) verified on this machine: it is
# in the base system, needs no compilation, and reports every user's processes. The trailing
# `=` on each column suppresses the header, so there is no header line to skip and no
# locale-dependent column title to match. Measured here: 774 lines, i.e. the whole machine.
#
# Two numeric columns and nothing else, deliberately - the diagnosis suggested
# `ps -o pid,ppid,comm -A`, and `comm` is dropped here on purpose. It is free text controlled by
# whatever got launched: a path with spaces in it (normal on macOS - "/Applications/My App.app/
# ...") would split into extra fields, and this list decides who gets KILLED. Nothing downstream
# needs the name, so the parser never has to be trusted with it: two fields, both must parse as
# integers, anything else is skipped rather than guessed at.
#
# The snapshot is inherently a moment in the past, and that is already handled where it matters
# rather than here. A process that dies between `ps` and the walk stays in the list, and killing
# it fails harmlessly in Stop-ProcessTreeHard's own try/catch. The dangerous half - a PID reused
# by an unrelated process - is caught by the start-time guard in Get-DescendantProcessIds below,
# and that guard is fully alive on macOS, not degraded: measured here, Process.StartTime was
# readable for 762 of 762 live processes (pid 1 is the exception and throws, which Get-Born
# already treats as "unknown").
#
# Yes, this is an external program, and on Windows the primary source deliberately is not one.
# The two are not held to the same bar because the bans differ in origin: review pass 5's
# sandbox forbids CIM, WMI and taskkill specifically, and Toolhelp32 is what gets underneath
# THAT. Nothing forbids `ps` here - it is part of the base system, and the accepted way to
# build the tree on POSIX. The assertion in proc-cleanup.tests.ps1 says "with CIM and WMI
# forbidden" rather than "with no external utility at all" for the same reason: the latter
# described the Windows mechanism as if it were the rule on every platform.
#
# --- Why an absolute path, not a PATH lookup ----------------------------
#
# `& ps ...` resolves `ps` through PATH, and scripts/tests/_harness.ps1 legitimately prepends
# its own scratch directory to PATH in more than one check (`New-TestShimFile`) so it can plant
# a stand-in program under its REAL name - that mechanism is not being touched (Do Not Change).
# The two facts together are the loaded gun: if a shim named `ps` ever landed in that directory,
# this PATH lookup would silently pick it up, and Stop-ProcessTreeHard would build its kill-list
# from whatever the shim printed instead of the kernel's own bookkeeping - no test today plants
# such a shim, so nothing fails yet: a loaded gun, not a fired one.
#
# The fix picked is a candidate list of ABSOLUTE paths, each
# existence-checked before use, in preference over a PATH lookup with the harness's directories
# stripped out: the latter would need this file to recognise the harness's scratch directories
# by convention, which is exactly the kind of coupling that breaks quietly when the convention
# changes elsewhere. An absolute path never resolves through PATH at all, so nothing prepended
# to PATH - by a test harness or anything else - can ever be reached by this call, regardless of
# name.
#
# Not a SINGLE hardcoded path, though - that shape was already rejected for native tools:
# `ps` sits at `/bin/ps` on macOS, and a distro that keeps `/usr` unmerged with `/` may only ship
# it at `/usr/bin/ps`. Both are checked, in that order (macOS - this project's only POSIX target
# today - first), and only a candidate that Test-Path confirms exists is ever invoked. Neither
# candidate existing degrades the same way the file already tolerates "ps itself is unavailable"
# for Stop-ProcessTreeHard (see its own comment below): the tree comes back empty, the top-level
# process the caller asked about is still killed, and nothing is invented from thin air.
#
# $LASTEXITCODE is saved and restored around the call for the same reason the taskkill
# fallback below does it: decisions in this project are made on $LASTEXITCODE, and a helper
# that quietly overwrites it plants a mine for the next caller.
$script:PosixPsCandidates = @("/bin/ps", "/usr/bin/ps")

function Resolve-PosixPs {
    foreach ($candidate in $script:PosixPsCandidates) {
        if (Test-Path -LiteralPath $candidate -PathType Leaf) { return $candidate }
    }
    return $null
}

# Processes whose command line contains a given substring marker, on Windows only.
#
# Lives here, not in scripts/tests/, on purpose: scripts/windows-only-calls-check.ps1 reds
# on a literal Windows-only call anywhere under scripts/tests/, guarded or not - it does no
# control-flow analysis, so an `if (Test-IsWindowsPlatform)` guard around the call does not
# satisfy it. Every other Windows-only primitive in this project already lives
# behind a helper out here (Get-ProcessParentPairs above); this one follows the same shape
# instead of adding a second exception to it.
#
# One CIM query for the whole pass, not one per candidate process (review round 2): the caller
# matches every live process carrying the marker in a single round-trip instead of probing each
# already-known pid in turn, and this call is never wrapped in a swallowing try/catch - an
# exception here (e.g. a host where CIM is genuinely blocked) propagates to the caller so it can
# fail loudly instead of reporting a false "0 found" on top of a live recursion (dev-process §1.4).
function Get-ProcessesByCommandLineMarker {
    param([Parameter(Mandatory)][string]$Marker)
    $escapedMarker = $Marker.Replace("'", "''")
    # Named $hits, not $matches (review round 4/5, non-blocking note): $matches is
    # PowerShell's automatic variable for the last -match/-cmatch/-imatch regex result, the
    # same class of shadowing issue as the former $args rename (N3/round 1).
    $hits = Get-CimInstance -ClassName Win32_Process -Filter "CommandLine LIKE '%$escapedMarker%'" -ErrorAction Stop
    return @($hits | ForEach-Object { [pscustomobject]@{ Id = [int]$_.ProcessId; CommandLine = $_.CommandLine } })
}

function Get-ProcessParentPairsPosix {
    $saved = $global:LASTEXITCODE
    $lines = @()
    $psPath = Resolve-PosixPs
    if ($psPath) {
        try { $lines = @(& $psPath -A -o pid=,ppid= 2>$null) }
        catch { $lines = @() }
        finally { $global:LASTEXITCODE = $saved }
    }
    else {
        $global:LASTEXITCODE = $saved
    }

    $pairs = @()
    foreach ($line in $lines) {
        # Both columns are right-aligned and padded, so the split has to tolerate runs of
        # spaces and a leading one. Anything that is not two plain numbers is skipped rather
        # than guessed at: a wrong pair invents a parent-child link that does not exist, and
        # this list decides who gets killed.
        $fields = @(($line -split '\s+') | Where-Object { $_ -ne '' })
        if ($fields.Count -lt 2) { continue }
        $childId = 0
        $parentId = 0
        if (-not [int]::TryParse($fields[0], [ref]$childId)) { continue }
        if (-not [int]::TryParse($fields[1], [ref]$parentId)) { continue }
        $pairs += , @($childId, $parentId)
    }
    return $pairs
}

# Process -> parent pairs via three fallbacks in a row. First comes the one that needs
# nothing from the system beyond the kernel itself; CIM and WMI stay as backups in case
# even compilation is forbidden. An empty result is an honest sign there's no way to learn
# the parentage.
#
# The platform is decided first and the two paths never mix. On Windows
# nothing changed: same three sources, same order, same output shape - a list of two-element
# [int] arrays @(pid, parentPid). On POSIX the Windows sources are not "tried and failed",
# they are not tried at all: `Initialize-Toolhelp` would spend ~1 s compiling a type whose
# every method is a kernel32 P/Invoke that cannot resolve here, on every single call.
# Test-IsWindowsPlatform (scripts/lib/platform.ps1 - was an inlined copy of
# the same tri-state check here) is the one place that knows the $IsWindows tri-state rule.
function Get-ProcessParentPairs {
    if (-not (Test-IsWindowsPlatform)) {
        return Get-ProcessParentPairsPosix
    }

    if (Initialize-Toolhelp) {
        try {
            $pairs = [RfgProcTree]::ParentPairs()
            if ($pairs -and $pairs.Length -gt 0) { return $pairs }
        }
        catch { }
    }

    foreach ($source in @({ Get-CimInstance Win32_Process -Property ProcessId, ParentProcessId -ErrorAction Stop }, { Get-WmiObject Win32_Process -ErrorAction Stop })) {
        try {
            $all = @(& $source)
            if ($all.Count -gt 0) {
                return @($all | ForEach-Object { , @([int]$_.ProcessId, [int]$_.ParentProcessId) })
            }
        }
        catch { }
    }
    return @()
}

# Reports whether a pid is genuinely gone after a kill was issued for it -
# either fully exited/reaped, or reduced to a POSIX zombie holding no resources.
#
# `Stop-Process -Force` (used by Stop-ProcessTreeHard below) is a fire-and-forget signal, not
# a synchronous "wait until dead": it returns as soon as the termination request is issued,
# before the OS has necessarily finished tearing the process down. On POSIX this gap has a
# name - the killed process becomes a zombie (`man proc(5)`, state 'Z') until ITS PARENT calls
# wait()/waitpid() to reap it. A process this project starts as a racer's child is
# reparented once that racer exits - normally to the
# nearest subreaper, or PID 1 if there is none. A minimal container's PID 1 (a raw shell, or
# no init at all) often never calls wait() on reparented orphans, so the zombie can persist
# indefinitely - not a transient race that a short retry alone would clear. Reproduced
# indirectly, not directly (no access to the failing cloud sandbox's own process table):
# a recorded failure shows THIS check red while the immediately preceding
# "no orphaned process is left holding the port after -Stop" check (Wait-PortFree, the
# actual resource-leak signal the port check exists to catch) passed in the same run - a
# zombie holds no port, no memory, no CPU, so "port freed" passing alongside "pid still
# present" failing is consistent with a zombie, and a zombie is the most likely of the
# candidates - but not the only one (a live-but-hung process that closed its listener, or a
# SIGSTOPped one in state 'T', produces the same two observations). The fix does not rest on
# that diagnosis being right: only the literal state 'Z' is accepted below, so a hung-alive
# or stopped process still fails this check, exactly as the untracked-live-process leak this
# test file exists to rule out should.
#
# A zombie is therefore treated as equivalent to "gone" here: what the leak check actually cares
# about (a live, resource-holding orphan) is unaffected, since that is the sibling
# port-freed check's job, not this function's. Windows has no zombie concept - a terminated
# process's Get-Process entry disappears once its last handle closes, normally promptly - so
# the POSIX-only zombie read is skipped there and only the bounded retry (below) absorbs an
# ordinary terminate-but-not-yet-removed race under host load.
# The state character out of one raw `/proc/<pid>/stat` line, or $null if the line does not
# have the documented shape. Its own function so a regression can call it over a literal line
# on any platform, procfs or not - the read side below is what needs a
# real Linux, the parse is pure string work.
#
# Fields are "pid (comm) state ..." (`man proc(5)`). comm is parenthesized and may itself
# contain spaces or parens, so the state field is found from the LAST ')' in the line, not by
# naively splitting the whole line on whitespace.
function Get-ProcStatState {
    param([string]$StatLine)

    if ([string]::IsNullOrEmpty($StatLine)) { return $null }
    $closeParen = $StatLine.LastIndexOf(')')
    if ($closeParen -lt 0 -or ($closeParen + 2) -ge $StatLine.Length) { return $null }
    return $StatLine.Substring($closeParen + 2, 1)
}

# The single-letter state of a live POSIX pid, or $null when it cannot be learned.
#
# Two readers, procfs first. `/proc/<pid>/stat` is a plain file read with no subprocess, so it
# stays the fast path where it exists - but procfs is a Linux facility, and this project's
# only POSIX target today is macOS, which has no /proc at all. Absence of /proc must therefore
# never be read as information about the process: it is information about
# the PLATFORM. `ps -o state= -p <pid>` reports the same state letters on both Linux and
# macOS, resolved through Resolve-PosixPs so the absolute-path rule above still holds,
# so it covers the non-procfs host without a second piece of platform knowledge in this file.
#
# $null means "unknown", never "gone": every caller must degrade on it rather than conclude
# anything, the same way Get-ProcessParentPairsPosix returns an empty tree when `ps` is
# missing instead of inventing one. $LASTEXITCODE is saved and restored for the reason stated
# above Resolve-PosixPs.
function Get-PosixProcessState {
    param([int]$ProcessId)

    if (Test-Path -LiteralPath "/proc" -PathType Container) {
        $statPath = "/proc/$ProcessId/stat"
        if (Test-Path -LiteralPath $statPath) {
            try {
                return Get-ProcStatState -StatLine (Get-Content -LiteralPath $statPath -Raw -ErrorAction Stop)
            }
            catch { return $null }
        }
        # procfs exists and this pid has no entry in it: really gone, as far as procfs knows.
        # Still reported as unknown rather than as a state, because "no entry" is not a state;
        # the caller's own Get-Process check is what decides existence.
        return $null
    }

    $psPath = Resolve-PosixPs
    if (-not $psPath) { return $null }

    $saved = $global:LASTEXITCODE
    $out = $null
    try { $out = @(& $psPath -o state= -p $ProcessId 2>$null) }
    catch { $out = $null }
    finally { $global:LASTEXITCODE = $saved }

    foreach ($line in @($out)) {
        $trimmed = "$line".Trim()
        # macOS appends flag characters to the state ("S+", "Ss"); only the first letter is
        # the state proper on both platforms.
        if ($trimmed.Length -gt 0) { return $trimmed.Substring(0, 1) }
    }
    return $null
}

function Test-ProcessGoneOrZombie {
    param([int]$ProcessId, [int]$TimeoutSeconds = 5)

    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ($true) {
        $proc = Get-Process -Id $ProcessId -ErrorAction SilentlyContinue
        if (-not $proc) { return $true }

        if (-not (Test-IsWindowsPlatform)) {
            # Only the literal 'Z' is accepted. An unreadable state ($null) leaves the pid
            # counted as present, so a host where neither reader works degrades to the bounded
            # retry alone - never to a vacuous "gone" for a demonstrably alive process.
            if ((Get-PosixProcessState -ProcessId $ProcessId) -eq 'Z') { return $true }
        }

        if ((Get-Date) -ge $deadline) { return $false }
        Start-Sleep -Milliseconds 200
    }
}

# All descendants of a process, recursively. Collect the list BEFORE killing: a killed
# parent takes with it the ability to find its children.
function Get-DescendantProcessIds([int]$processId) {
    if ($processId -le 0) { return @() }

    $pairs = @(Get-ProcessParentPairs)
    if ($pairs.Count -eq 0) { return @() }

    $byParent = @{}
    foreach ($p in $pairs) {
        $parent = [int]$p[1]
        if (-not $byParent.ContainsKey($parent)) { $byParent[$parent] = @() }
        $byParent[$parent] += [int]$p[0]
    }

    # PIDs get reused: a fresh unrelated process may be listed as the child of a long-dead
    # one with the same number. So we only accept as descendants those started NO EARLIER
    # than the ancestor. We query the start time selectively, only for candidates: there's
    # no need to scan the whole machine for it.
    $born = @{}
    function Get-Born([int]$id) {
        if ($born.ContainsKey($id)) { return $born[$id] }
        $t = $null
        try { $t = (Get-Process -Id $id -ErrorAction Stop).StartTime } catch { }
        $born[$id] = $t
        return $t
    }

    $result = @()
    $queue = New-Object System.Collections.Queue
    $queue.Enqueue($processId)
    $seen = @{ $processId = $true }
    while ($queue.Count -gt 0) {
        $current = [int]$queue.Dequeue()
        foreach ($child in @($byParent[$current])) {
            if (-not $child -or $seen.ContainsKey($child)) { continue }
            $bornParent = Get-Born $current
            $bornChild = Get-Born $child
            if ($bornParent -and $bornChild -and $bornChild -lt $bornParent) { continue }
            $seen[$child] = $true
            $result += $child
            $queue.Enqueue($child)
        }
    }
    return $result
}

# Kill the process along with its descendants.
#
# As a tree, not a single process: PATH may contain a .cmd shim, in which case the port is
# held not by the process that was launched but by its child. Killing only the wrapper
# would leave the bridge alive, the port busy, and the queue thinking it's free (review
# pass 4, P1).
#
# `taskkill /T` is not the primary method but a last-resort BLIND attempt: we call it only
# when there's no way to learn the parentage. Where it's forbidden, the tree is killed by
# hand via Toolhelp32 and .NET, and ordinary permissions on your own children are enough
# for that.
function Stop-ProcessTreeHard([int]$processId) {
    if ($processId -le 0) { return }

    $targets = @(Get-DescendantProcessIds $processId)
    # Descendants first, then the process itself: otherwise a dead parent can take the
    # relationships with it.
    [array]::Reverse($targets)
    foreach ($id in ($targets + @($processId))) {
        try { Stop-Process -Id $id -Force -ErrorAction Stop } catch { }
    }

    if ($targets.Count -gt 0) { return }

    # The blind last resort is Windows-only. `taskkill.exe` does not exist
    # on macOS, so calling it here would only raise a CommandNotFoundException for the empty
    # catch below to swallow - a fallback that cannot ever help, dressed up as one that might.
    # There is no POSIX equivalent worth putting in its place: `pkill -P` sees only direct
    # children (no better than the walk that just came back empty), and killing the process
    # GROUP would take the caller down with it, since a child started by this script normally
    # shares its group. On POSIX the walk coming back empty means `ps` itself is unavailable,
    # which is a broken machine, not a sandbox policy - the Windows case this branch was
    # written for (review pass 5: CIM, WMI and taskkill all forbidden) has no counterpart here.
    if (-not (Test-IsWindowsPlatform)) { return }

    # Parentage unknown - it can't get any worse. We make sure to restore the exit code
    # afterward: in this project decisions are made based on $LASTEXITCODE, and leaving
    # taskkill's 128 there would plant a mine for the next call.
    $saved = $global:LASTEXITCODE
    try { & taskkill.exe /PID $processId /T /F 2>&1 | Out-Null } catch { }
    $global:LASTEXITCODE = $saved
}
