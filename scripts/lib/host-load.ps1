# Physical-host load snapshot (a recurring CPU-storm incident).
#
# THE GAP THIS CLOSES: a first pass added a machine-wide slot semaphore
# (scripts/lib/host-test-semaphore.ps1) around ONE stage of scripts/verify.ps1 -
# it throttles concurrent Pester runs but has no opinion on anything else running on the
# host, and it only sees callers that go through verify.ps1 at all. The old capacity check
# (deleted, tag anwisa-2.x-final) separately decides "top up the queue" purely from THIS repo's
# own GitHub tracker state (held claims plus open PRs, deduped per task) against a fixed
# -Limit - a task counter, not a host-resource reading and not an agent/process count either.
# Neither one sees a fact that breaks both of them: more than one independent fleet of agent
# sessions can share the SAME physical host, so independent processes can saturate the
# machine while a per-stage semaphore and a repository's slot counter each still show
# capacity. Neither is built to see how loaded the MACHINE itself actually is, right now,
# regardless of which fleet or which script caused it.
#
# WHAT THIS FILE ADDS: a single read-only snapshot of that machine-level fact - live pwsh.exe
# process count and CPU load percent - for a caller to gate a top-up decision on.
# Deliberately NOT a
# lock, lease, or throttle of its own: it does not hold or release anything, it only reports
# what Get-Process/Get-CimInstance already know, formatted the same fail-open way every other
# sentry in this repo already reports a fact it could not confirm.
#
# FAIL-OPEN BY CONSTRUCTION (same posture as host-test-semaphore.ps1's own header): a
# platform without Win32_Processor (Linux CI, a future macOS worker - the PM digest's own
# numbers are Windows-host observations, not portable ones) or a transient WMI/CIM hiccup
# must never make this snapshot itself the reason a healthy host stops getting queue top-ups.
# Every reading that cannot be taken comes back $null on its own field, never a thrown
# exception - the caller decides what "$null means unknown, don't gate on it" means for its
# own flow, this file only ever reports what it could actually observe.
#
# Dot-sourced: . "$PSScriptRoot/host-load.ps1" (or the equivalent Join-Path form). Depends
# only on platform.ps1 (below) for Test-IsWindowsPlatform - itself standalone - so a caller
# that only wants a host-load reading still never pulls in Consul or `gh` plumbing to get
# one.

# Test-IsWindowsPlatform (the tri-state $IsWindows check) lives in
# platform.ps1, not here - dot-sourced by this file itself rather than left to every caller
# to remember. Idempotent: a caller that already sourced platform.ps1 first just redefines
# the same function.
. "$PSScriptRoot/platform.ps1"

# --- Total pwsh count is the wrong signal, orphan (dead-parent) count is right -------------
#
# PM-session live measurement (05.09, ~08:40-10:3x UTC) found that the plain "how many pwsh.exe
# processes exist" reading above is not a measure of load or abandonment at all: of 17 pwsh
# processes older than 2 hours, 16 were children of ONE LIVE, currently-running `claude` /loop
# dispatcher session - a long-running dispatcher naturally keeps that many helper pwsh children
# alive for tens of hours as normal, healthy behavior, not garbage. Only ONE of the 17 was a
# genuine orphan: its parent process no longer existed at all, and it was also the only one of
# the 17 carrying meaningful accumulated CPU time (~230s, vs 3-13s for the rest) - the one case
# actually worth flagging. AGE WAS ALSO TRIED AND REJECTED as the discriminator (an earlier draft
# of this same issue proposed "younger than N hours"): a live /loop session's own pwsh children
# are old BY DESIGN, so any age cutoff would have misclassified 16 healthy long-lived processes
# as the abandoned ones and left the one real orphan indistinguishable from them by age alone.
#
# The correct, empirically-confirmed signal is PARENT-PROCESS LIVENESS, not age: a pwsh process
# counts as an orphan only when `Get-CimInstance Win32_Process` reports a `ParentProcessId` that
# `Get-Process -Id <that pid>` can no longer find - i.e. the parent has exited. Get-HostOrphan-
# PwshProcessCount below implements exactly that test from the Win32_Process source. The general
# "identity, not just aliveness" caveats apply to any PID-based Windows process reasoning in this
# repo.
#
# KNOWN LIMITATION (PID reuse): between reading a process's ParentProcessId and checking whether
# that parent pid is still alive, the OS could in principle recycle that exact pid and hand it to
# an unrelated new process, which would make a genuinely dead parent look alive for one snapshot.
# This rare race is not fully closed by a kill-capable sweep either; this file is a
# read-only reporting snapshot, not a kill action, so the cost of that rare miss is one snapshot
# undercounting orphans by one, not a live process wrongly terminated - not worth the extra
# StartTime-identity re-check machinery that sweep uses for its own, riskier operation.

# Live pwsh.exe process count on THIS host, or $null if it could not be read (no Get-Process
# cmdlet, e.g. a non-PowerShell host reusing this file some other way, or an unexpected
# provider error). Counts only the process NAME "pwsh" (PowerShell 7+) - the same process
# family scripts/lib/test-throttle.ps1 and every verify.ps1/Pester child in this repo already
# runs under; Windows PowerShell 5.1's own "powershell.exe" is a separate, much rarer case in
# this repo's own tooling (#Requires -Version 7 everywhere test/verify scripts live) and
# deliberately not counted here to keep this number comparable to the PM digest's own readings,
# which were themselves pwsh-only counts.
function Get-HostPwshProcessCount {
    [CmdletBinding()]
    param()
    try {
        return @(Get-Process -Name "pwsh" -ErrorAction SilentlyContinue).Count
    }
    catch {
        Write-Host "host-load: could not read pwsh process count ($($_.Exception.Message)) - reporting unknown." -ForegroundColor DarkGray
        return $null
    }
}

# Current CPU load percent (0-100) on THIS host, or $null if it could not be read
# (Win32_Processor's LoadPercentage is Windows-only and itself sometimes absent/null on a
# host with no performance counters registered - both read as "unknown", not "0% load").
function Get-HostCpuPercent {
    [CmdletBinding()]
    param()
    try {
        $cpu = Get-CimInstance -ClassName Win32_Processor -ErrorAction Stop
        $readings = @($cpu | ForEach-Object { $_.LoadPercentage } | Where-Object { $null -ne $_ })
        if (@($readings).Count -eq 0) { return $null }
        # Multi-socket hosts return one LoadPercentage per Win32_Processor row - averaged, not
        # summed (each row is already a 0-100 percent of ITS OWN socket, not a share of a
        # combined total); a single-socket host (every host this repo has actually run on so
        # far) reduces to that one row's own value untouched.
        $sum = 0
        foreach ($r in $readings) { $sum += [double]$r }
        return [int][Math]::Round($sum / @($readings).Count)
    }
    catch {
        Write-Host "host-load: could not read CPU load percent ($($_.Exception.Message)) - reporting unknown." -ForegroundColor DarkGray
        return $null
    }
}

# True when a process id names a currently-live process, false otherwise (including when
# $ParentProcessId is $null/0/negative - never a valid pid, never "alive" by default). Never
# throws: Get-Process -ErrorAction SilentlyContinue already reports "not found" as $null rather
# than an exception, and this wrapper's own try/catch covers any other provider error the same
# way every other reader in this file already does.
function Test-ProcessIdAlive {
    [CmdletBinding()]
    param([Nullable[int]]$ParentProcessId)
    if (-not $ParentProcessId -or $ParentProcessId -le 0) { return $false }
    try {
        $p = Get-Process -Id $ParentProcessId -ErrorAction SilentlyContinue
        return $null -ne $p
    }
    catch {
        return $false
    }
}

# Parses one line of `ps -o pid=,ppid= -C pwsh` output into its parent process id, or $null if
# the line is not shaped like two whitespace-separated integers. Pulled out of
# Get-HostOrphanPwshProcessCount's own Linux branch below as its own function specifically so
# scripts/tests/host-load.tests.ps1 can prove this parsing correct against fabricated `ps`-style
# input on a Windows test host - the Linux branch it belongs to can only actually run on Linux
# CI, so without this split none of its own parsing logic gets any coverage on this repo's
# Windows dev/CI machine at all. `ps -o pid=,ppid=` fixed-format output is two integers
# separated by run(s) of whitespace, in that column order - no comm/name field to worry about
# splitting around (unlike raw /proc/<pid>/stat, which is why this file shells out to `ps`
# rather than parsing that file directly - see Get-HostOrphanPwshProcessCount's own header).
function ConvertFrom-PsPidPpidLine {
    [CmdletBinding()]
    param([string]$Line)
    if ([string]::IsNullOrWhiteSpace($Line)) { return $null }
    $parts = @($Line.Trim() -split '\s+')
    if ($parts.Count -lt 2) { return $null }
    $ppid = 0
    if (-not [int]::TryParse($parts[1], [ref]$ppid)) { return $null }
    return $ppid
}

# Orphan pwsh.exe process count - the corrected replacement for a plain
# total-count threshold, per this file's own header addition above. A pwsh process counts here
# only when its own parent process id no longer names a live process. $null only when this host
# genuinely cannot answer (a transient CIM/`ps` error) - same "unknown, don't gate on it"
# contract as every other field here, never a thrown exception escaping to the caller.
#
# --- Platform parity with Get-HostPwshProcessCount above ----------------------------------
#
# Get-HostPwshProcessCount (above) reads via `Get-Process -Name pwsh`, a cross-platform
# cmdlet that works on Linux the same as on Windows.
# A Windows-only body (Get-CimInstance Win32_Process) has no Linux CIM provider at all, so on
# Linux it would always fall into its own catch and return $null - while
# Get-HostPwshProcessCount kept returning a real number. The test's parity assertion ("both
# $null or both non-$null") treats that mismatch as a genuine contract violation, not a false
# positive: fail-open on THIS field alone (while the sibling field answers normally) is
# not the "host cannot answer" case the $null contract exists for - it is a platform gap that
# needs a real Linux reader, added below, not a wider $null.
#
# The Linux reader shells out to `ps -o pid=,ppid= -C pwsh` rather than parsing /proc/<pid>/stat
# by hand: `ps -C pwsh` already resolves the same "pwsh" process name Get-HostPwshProcessCount
# filters on (so the two readings stay comparable the same way the Windows Win32_Process filter
# `Name='pwsh.exe'` was already kept comparable to the Windows `Get-Process -Name pwsh` call),
# and its `pid=,ppid=` columns hand back exactly the (pid, parent pid) pair this function needs
# without this file taking on hand-rolled parsing of the comm-in-parens field of
# /proc/<pid>/stat (that field can itself contain spaces or parens, which is precisely the class
# of bug a hand-rolled parser risks reintroducing - `ps` already gets this right upstream).
# Parent liveness re-uses Test-ProcessIdAlive above unchanged: `Get-Process -Id` is itself a
# cross-platform cmdlet (works the same way on Linux as it does for the Windows branch below),
# so the "is this pid alive" primitive does not need a second, Linux-specific implementation.
# `ps -C pwsh` exits 1 (no output) when there are zero pwsh processes on the host at all - a
# real, confirmed answer of "zero orphans", not "could not read", so that case returns 0 rather
# than falling through to $null.
#
# macOS has neither source: pwsh there has no Get-CimInstance, and BSD `ps -C` is a CPU-accounting
# flag, not a name filter. Get-Process still gives the total there, so the total is a number and
# the orphan count is $null (unavailable) - never 0, which would read as "measured, none found".
# Get-HostOrphanPwshSource names the source once, for this function and its tests.
function Get-HostOrphanPwshSource {
    if ($IsLinux) { return 'Linux' }
    if (Test-IsWindowsPlatform) { return 'Windows' }
    return 'None'
}

# Orphan count over `ps -o pid=,ppid=` lines: a line counts when its parent pid is not alive;
# a line that does not parse is skipped. An empty line set is a measured 0. -TestParentAlive is
# the test seam for made-up pids.
function Measure-PsLinesOrphanCount {
    [CmdletBinding()]
    param(
        [AllowEmptyCollection()][string[]]$Lines = @(),
        [scriptblock]$TestParentAlive = { param($ppid) Test-ProcessIdAlive -ParentProcessId $ppid }
    )
    $orphanCount = 0
    foreach ($line in $Lines) {
        $ppid = ConvertFrom-PsPidPpidLine -Line "$line"
        if ($null -eq $ppid) { continue }
        if (-not (& $TestParentAlive $ppid)) {
            $orphanCount++
        }
    }
    return $orphanCount
}

function Get-HostOrphanPwshProcessCount {
    [CmdletBinding()]
    param(
        # Test seam: 'Linux', 'Windows' or 'None'; empty means this host's own source.
        [string]$Source = ''
    )
    if (-not $Source) { $Source = Get-HostOrphanPwshSource }
    if ($Source -eq 'None') {
        Write-Host "host-load: no orphan pwsh process source on this platform - reporting unknown." -ForegroundColor DarkGray
        return $null
    }
    if ($Source -eq 'Linux') {
        try {
            $psOutput = @(& ps -o 'pid=,ppid=' -C pwsh 2>$null)
            if ($LASTEXITCODE -ne 0 -or $psOutput.Count -eq 0) {
                # No pwsh process matched at all (including this function's own `ps` call
                # racing past before its caller's process table settles) - zero orphans is a
                # real, confirmed answer here, not "could not read".
                return 0
            }
            return Measure-PsLinesOrphanCount -Lines $psOutput
        }
        catch {
            Write-Host "host-load: could not read orphan pwsh process count on Linux ($($_.Exception.Message)) - reporting unknown." -ForegroundColor DarkGray
            return $null
        }
    }
    try {
        $rows = @(Get-CimInstance -ClassName Win32_Process -Filter "Name='pwsh.exe'" -ErrorAction Stop)
        $orphanCount = 0
        foreach ($row in $rows) {
            $ppid = $null
            try { $ppid = [int]$row.ParentProcessId } catch { $ppid = $null }
            if (-not (Test-ProcessIdAlive -ParentProcessId $ppid)) {
                $orphanCount++
            }
        }
        return $orphanCount
    }
    catch {
        Write-Host "host-load: could not read orphan pwsh process count ($($_.Exception.Message)) - reporting unknown." -ForegroundColor DarkGray
        return $null
    }
}

# --- Orphan (dead-parent) AGENT-SHELL CHILDREN beyond pwsh.exe itself -----------------------
#
# Why: an orphan pwsh.exe count alone misses the load an agent session leaves behind. When a
# session exits, the shell children it started (a whole-disk `find`, a long `grep` or `rg`, a
# `git` call) can keep running with a dead parent and pin a core each for hours. Such a process
# is not pwsh.exe, so Get-HostOrphanPwshProcessCount above reads near-zero while
# Get-HostCpuPercent's LoadPercentage sees the CPU burned; nothing in this file's
# threshold-facing vocabulary could name WHICH processes were responsible. The dispatcher
# tick's capacity gate reasoned only about `pwsh-orphan`, never about a `find`, `grep`, `rg`
# or `git` child with a dead parent, even though those are the process families this repo's
# scripts and skills shell out to on every worker/reviewer tick.
#
# WHAT THIS ADDS: a read-only snapshot of orphaned agent-shell children across the process-name
# set (find.exe, grep.exe, rg.exe, git.exe, pwsh.exe) - count and
# summed CPU load, same fail-open "$null means unknown, never zero" contract as every other
# reader in this file. This is deliberately a SEPARATE counter from Get-HostOrphanPwshProcessCount
# above, not a replacement or a merge: that counter answers "is any pwsh.exe orphaned at all"
# and pwsh.exe is also one of the five names tracked here, so the two overlap on that one name
# by design - they answer different questions (existence vs. summed load across a wider family)
# and the ActivePwshCount gate on the narrower one stays untouched.
#
# WHY A "PER-PROCESS CPU%" RATIO, NOT A RAW CPU-SECONDS TOTAL: a single snapshot has no second
# sample to diff against (unlike a manual "CPU seconds over N seconds of wall-clock" reading
# on the host), so this file computes the same idea from data available in ONE sample: each
# process's own total accumulated CPU time (TotalProcessorTime) divided by its own wall-clock age
# (Now - StartTime) approximates "how much of a core has this process been consuming, on average,
# since it started" - the exact quantity AC-2's own "CPU > 50% of a core for longer than 5
# minutes" threshold is stated in terms of, and the same ratio Stop-AgentShellOrphanProcesses in
# scripts/lib/agent-shell-orphan-sweep.ps1 gates the actual stop action on. A process that has
# just started (age near zero) is skipped rather than divided-by-zero into a meaningless spike.
$script:AgentShellOrphanProcessNames = @('find.exe', 'grep.exe', 'rg.exe', 'git.exe', 'pwsh.exe')

# Real enumeration source: every currently-running process (Windows-only, Get-CimInstance is
# the only cross-checkable source of ParentProcessId here) whose name is in -ProcessNames, with
# the fields Get-AgentShellOrphanSnapshot/Stop-AgentShellOrphanProcesses need to decide - never
# itself the decision. An empty array is a successful read that found nothing. A host with no
# source (not Windows: no CIM provider there) or a failed CIM query THROWS instead: an empty
# array there would read as "measured, none found". Get-AgentShellOrphanSnapshot turns
# the throw into $null; Stop-AgentShellOrphanProcesses turns it into "stop nothing".
# -Source ('Windows' or 'None'; empty means this host's own) and -GetRows (the Win32_Process
# query) are test seams for made-up inputs.
function Get-AgentShellOrphanProcessRecords {
    [CmdletBinding()]
    param(
        [string[]]$ProcessNames = $script:AgentShellOrphanProcessNames,
        [Nullable[datetime]]$NowUtc,
        [string]$Source = '',
        [scriptblock]$GetRows
    )
    if (-not $Source) { $Source = if (Test-IsWindowsPlatform) { 'Windows' } else { 'None' } }
    if ($Source -eq 'None') { throw "no agent-shell orphan process source on this platform" }
    if (-not $GetRows) {
        $GetRows = {
            param([string]$Filter)
            Get-CimInstance -ClassName Win32_Process -Filter $Filter -ErrorAction Stop
        }
    }

    $now = if ($NowUtc) { $NowUtc.ToUniversalTime() } else { [datetime]::UtcNow }
    $records = @()
    try {
        $filter = ($ProcessNames | ForEach-Object { "Name='$_'" }) -join ' OR '
        $rows = @(& $GetRows $filter)
    }
    catch {
        throw "could not read agent-shell orphan process records ($($_.Exception.Message))"
    }

    foreach ($row in $rows) {
        $ppid = $null
        try { $ppid = [int]$row.ParentProcessId } catch { $ppid = $null }

        $startTimeUtc = $null
        $cpuSeconds = $null
        try {
            $live = Get-Process -Id ([int]$row.ProcessId) -ErrorAction Stop
            $startTimeUtc = $live.StartTime.ToUniversalTime()
            $cpuSeconds = $live.TotalProcessorTime.TotalSeconds
        }
        catch {
            # Already gone between the CIM read and this Get-Process call - not a candidate,
            # skip rather than fabricate age/CPU for a process that no longer exists.
            continue
        }

        $aliveSeconds = ($now - $startTimeUtc).TotalSeconds
        $cpuPercent = $null
        if ($aliveSeconds -gt 0 -and $null -ne $cpuSeconds) {
            $cpuPercent = [int][Math]::Round(($cpuSeconds / $aliveSeconds) * 100)
        }

        $records += [pscustomobject]@{
            ProcessId       = [int]$row.ProcessId
            ParentProcessId = $ppid
            Name            = [string]$row.Name
            CommandLine     = [string]$row.CommandLine
            StartTimeUtc    = $startTimeUtc
            AliveSeconds    = $aliveSeconds
            CpuPercent      = $cpuPercent
        }
    }
    return $records
}

# The count + summed CPU% of orphaned (dead-parent) agent-shell children across -ProcessNames -
# the reading the old capacity check printed as `orphan-other=<n>/<cpu%>`.
# -GetRecords/-TestParentAlive are injectable seams (default: the real reader above / the real
# Test-ProcessIdAlive) precisely so scripts/tests/host-load.tests.ps1 can prove the dead-parent
# classification with FABRICATED records - no real process spawn/kill needed here; this function only ever reports, so a fabricated record is sufficient to exercise it.
# Fail-open: any exception, or a -GetRecords that itself signals "could not read" by throwing
# (the real reader does on a host with no source or a failed query), comes back as $null on
# both fields, never a false zero.
function Get-AgentShellOrphanSnapshot {
    [CmdletBinding()]
    param(
        [string[]]$ProcessNames = $script:AgentShellOrphanProcessNames,
        [scriptblock]$GetRecords,
        [scriptblock]$TestParentAlive
    )
    if (-not $GetRecords) { $GetRecords = { Get-AgentShellOrphanProcessRecords -ProcessNames $ProcessNames } }
    if (-not $TestParentAlive) { $TestParentAlive = { param($ppid) Test-ProcessIdAlive -ParentProcessId $ppid } }

    try {
        $records = @(& $GetRecords)
        $count = 0
        $cpuPercentSum = 0
        foreach ($rec in $records) {
            if (-not $rec) { continue }
            $parentAlive = & $TestParentAlive $rec.ParentProcessId
            if ($parentAlive) { continue }
            $count++
            if ($null -ne $rec.CpuPercent) { $cpuPercentSum += [int]$rec.CpuPercent }
        }
        return [pscustomobject]@{ Count = $count; CpuPercent = [int]$cpuPercentSum }
    }
    catch {
        Write-Host "host-load: could not read agent-shell orphan snapshot ($($_.Exception.Message)) - reporting unknown." -ForegroundColor DarkGray
        return [pscustomobject]@{ Count = $null; CpuPercent = $null }
    }
}

# --- Neither total nor orphan count answers "how busy is this host right now" ---------------
#
# The orphan count replaced one wrong gating signal (TOTAL pwsh count) with another that turned out to
# be a different wrong signal for the same purpose: OrphanPwshCount (dead-parent) answers "how
# much garbage needs cleanup", not "how much of this host's pwsh population is doing real work
# right now". A pwsh process with a perfectly live parent that has simply sat idle for hours is
# neither an orphan nor active work, and a threshold built on OrphanPwshCount alone lets exactly
# that case through uncounted - it was never the fact the CPU-storm incidents actually had in
# common either.
#
# PM's own live measurement (05.09, restated after PM's own follow-up correction):
# of 56 total pwsh processes, 39 were younger than 10 minutes (the actual current wave of work)
# and 17 were older than 2 hours (idle remainder/long-lived helpers), with only a handful of
# orphans anywhere in that set. A threshold should react to the 39, not to the 56 and not to the
# orphan count - so AGE (younger than a short window, "activity"), not population and not
# parent-liveness, is the signal Get-HostActivePwshProcessCount below reports. Age was already
# tried and rejected once as a discriminator for the ORPHAN question (the orphan section's own
# header, "AGE WAS ALSO TRIED AND REJECTED") - that rejection is specific to detecting a dead
# parent, where a long-lived healthy child is common and correctly not garbage; it does not
# apply here, because this function answers a different question ("is this process new/active
# right now"), not "is this process abandoned".
#
# Get-HostActivePwshProcessCountOnce takes exactly one instantaneous snapshot; the public
# Get-HostActivePwshProcessCount wraps it in a short burst of samples and averages them, because a
# single instantaneous reading is provably unstable at the timescale a capacity gate operates on -
# the same measurement recorded 19 vs 39 pwsh-younger-than-10-minutes twice within two minutes
# on the same host (PM's own reading vs the dispatcher's independent one), a wave of work rising
# and falling faster than two checks a few minutes apart can agree on. Averaging a short burst of
# samples inside this one function call is cheaper and more deterministic than asking every caller
# to implement that loop itself.
function Get-HostActivePwshProcessCountOnce {
    [CmdletBinding()]
    param(
        # How young (minutes) a pwsh process must be, right now, to count as "currently active" -
        # default 10, the same window size the live measurement above used (39 younger than
        # 10 min, out of 56 total).
        [int]$ActiveWindowMinutes = 10
    )
    try {
        $cutoff = (Get-Date).AddMinutes(-$ActiveWindowMinutes)
        $procs = @(Get-Process -Name "pwsh" -ErrorAction SilentlyContinue)
        $active = 0
        foreach ($p in $procs) {
            try {
                if ($p.StartTime -ge $cutoff) { $active++ }
            }
            catch {
                # StartTime can throw for a process this session lacks permission to inspect
                # fully (rare cross-user/elevated-process edge case, or one that exited between
                # the Get-Process call above and this read) - skip counting that one process as
                # active rather than let it abort the whole reading, the same per-item tolerance
                # Get-HostOrphanPwshProcessCount's own per-row try/catch already uses below.
            }
        }
        return $active
    }
    catch {
        Write-Host "host-load: could not read active pwsh process count ($($_.Exception.Message)) - reporting unknown." -ForegroundColor DarkGray
        return $null
    }
}

# Averaged, multi-sample wrapper around Get-HostActivePwshProcessCountOnce above - see that
# function's own header for why a single instantaneous reading is not reliable enough on its own. A
# sample that came back $null (a transient per-call read failure) is dropped from the average rather
# than poisoning it; $null is returned only when EVERY sample failed, the same "genuinely could not
# read at all" contract every other field in this file already uses.
function Get-HostActivePwshProcessCount {
    [CmdletBinding()]
    param(
        [int]$ActiveWindowMinutes = 10,
        # 3 samples, 300ms apart by default: short enough to add well under a second to a
        # capacity tick, long enough to catch a fast-changing wave rather than freeze one
        # instant - see this function's own header for the 19-vs-39-within-two-minutes measurement
        # that motivated averaging instead of a single read.
        [int]$Samples = 3,
        [int]$SampleIntervalMilliseconds = 300
    )
    $readings = New-Object System.Collections.Generic.List[int]
    for ($i = 0; $i -lt $Samples; $i++) {
        $reading = Get-HostActivePwshProcessCountOnce -ActiveWindowMinutes $ActiveWindowMinutes
        if ($null -ne $reading) { $readings.Add($reading) }
        if ($i -lt ($Samples - 1)) { Start-Sleep -Milliseconds $SampleIntervalMilliseconds }
    }
    if (@($readings).Count -eq 0) { return $null }
    $sum = 0
    foreach ($r in $readings) { $sum += $r }
    return [int][Math]::Round($sum / @($readings).Count)
}

# The combined snapshot a caller actually wants - all readings together, taken as close in
# time to each other as this file can manage (sequential calls; no attempt at a single atomic
# sample, since neither Get-Process nor Get-CimInstance offers one and the PM digest's own
# manual readings were never atomic either). PwshCount (total) and OrphanPwshCount (dead-parent)
# are kept for diagnostic/reporting use; ActivePwshCount (pwsh processes
# younger than a short window, averaged over a few samples) is the field a top-up threshold
# decision should actually gate on.
# AgentShellOrphanCount/AgentShellOrphanCpuPercent are informational-only additions
# - see Get-AgentShellOrphanSnapshot's own header for why neither one is folded into any existing
# gate.
function Get-HostLoadSnapshot {
    [CmdletBinding()]
    param(
        [int]$ActiveWindowMinutes = 10
    )
    $agentShellOrphan = Get-AgentShellOrphanSnapshot
    return [pscustomobject]@{
        PwshCount                  = Get-HostPwshProcessCount
        OrphanPwshCount            = Get-HostOrphanPwshProcessCount
        ActivePwshCount            = Get-HostActivePwshProcessCount -ActiveWindowMinutes $ActiveWindowMinutes
        CpuPercent                 = Get-HostCpuPercent
        AgentShellOrphanCount      = $agentShellOrphan.Count
        AgentShellOrphanCpuPercent = $agentShellOrphan.CpuPercent
    }
}
