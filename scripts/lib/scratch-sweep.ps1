# ~1800 protuhshikh (stale) anwisa-out-*.txt files were found accumulated in
# %TEMP%. scripts/tests/run-tests.ps1 already sweeps its OWN children's scratch the moment each
# one exits (Remove-ChildTestScratch) - but that sweep only ever runs from INSIDE a
# live run-tests.ps1 process, right after one of ITS OWN *.tests.ps1 children returns. It has no
# chance to run at all when run-tests.ps1 ITSELF is the one that stops running mid-tier - exactly
# what scripts/lib/infra-tests-watchdog.ps1 now does on a timeout or a
# vanished child: every *.tests.ps1 process still in flight at that moment loses the one process
# that would otherwise have read its canary and cleaned up after it.
#
# This file is the same read-canary-then-delete logic scripts/tests/run-tests.ps1 and
# scripts/tests/_harness.ps1 already use, keyed differently: not "this specific child's own Wait
# just returned" (unavailable here - nothing local witnessed these children exit), but "the PID
# this canary file names is no longer alive". _harness.ps1's own header already names this exact
# generalization as missing ("not swept by anything", of $script:ExtraCleanupRoots; "the
# accumulation AC-3 asked not to happen") without providing it - this is that piece, one layer
# further out.
#
# A dead-PID sweep alone cannot close the full ~1800-file backlog on its own: some leftovers
# have no canary at all any more (predates this mechanism, or was removed some other way) - a
# loose anwisa-out-*.txt path old enough that no real run is still using it gets removed regardless.
# -MaxAgeMinutes is that second, age-based net, but it applies ONLY to canary-less loose files,
# never to a canary that still names a LIVE owner PID - see the fix note on
# Invoke-ScratchOrphanSweep below for why age was briefly (and wrongly) applied to live-owner
# canaries too, and for the direct reproduction that caught it. The default (120 minutes) sits
# well above AC-1's own 3600s/60-minute timeout budget (scripts/lib/infra-tests-watchdog.ps1)
# plus this repo's observed 40-minute worst-case run.
#
# A second canary shape, anwisa-tests-churner-canary-$PID.txt, added alongside the plain
# canary above. scripts/tests/verify-staged-batch-coverage-isolation.tests.ps1 spawns
# four Start-Process churner children of its own (plain run-tests.ps1 copies, never children of
# THIS run-tests.ps1's own per-child tracking, so run-tests.ps1's canary-based sweep for ITS OWN
# children cannot see them either) and used to track them only in its own in-process $churners
# array - an untracked-external-process shape a reviewer reported and left out of scope. That
# file's own `finally` block still cleans them up on every path that reaches it; this canary only
# matters for the one path it cannot cover, a kill of that file's own process. Unlike the plain
# shape, its content is not a single path but one `PID|StartTimeTicks` line per churner (there are
# four to name, not one LockRoot) - handled as its own branch below, never removing a LockRoot, since
# a churner canary names no directory of its own to clean up.
#
# PID reuse (reproduced live: a 3-day-old dead-owner canary naming a since-recycled PID got this
# sweep to force-kill a same-numbered `ping.exe` that was never a churner at all): a
# bare "does a process still answer to this PID number" check is not identity, it is a number
# that any unrelated process the OS later hands the same PID to will also answer to - the disk
# canary holds no live handle the way run-tests.ps1's in-process `Process` object does for this
# repo's OTHER PID-keyed sweeps (see run-tests.ps1's own cross-run PID collision comment for why
# a held handle prevents reuse there and nothing here holds one). Each churner line therefore
# carries its own `StartTime.Ticks` alongside its PID, recorded the instant that process was
# started; a name is only ever killed here if a process currently answering to that PID has the
# EXACT SAME StartTime the canary recorded - a PID that has been recycled by the time this sweep
# runs is left alone, definitionally not a match, exactly like the live-owner check above never
# tries to interpret a merely-similar-looking PID as proof of anything.
#
# The live-owner fix above protects the canary and its lock root from the age-based net,
# but the loose-file catch-all itself still only asked "how old is this file" - a live owner's
# OWN loose anwisa-out-*.txt data file (as opposed to its canary or lock root) could still be swept
# once it crossed -MaxAgeMinutes, reproduced directly: a live owner's canary, lock root and
# anwisa-out-* file all aged to 600 minutes, swept at -MaxAgeMinutes 5 - canary and lock root
# survived, the loose data file did not. Fixed by collecting the run id named by every still-live
# plain canary ($liveRunIds, built in the same pass that already reads each canary) and skipping
# any loose file whose name matches "anwisa-out-<runId>-*" for a protected run id, same protection
# the canary and lock root already get, applied to the data file too.

# The scratch prefix was renamed from the legacy "rfg" to "anwisa". Producers
# (scripts/tests/_harness.ps1, run-tests.ps1) write only the new prefix, but canaries, lock roots
# and loose files a run wrote before the rename are still on disk; a sweep that knew only the new
# prefix would leave them forever, silently. Every name below is therefore matched under both
# prefixes.
$script:ScratchPrefixes = @('anwisa', 'rfg')
$script:ScratchPrefixPattern = '(?:' + (($script:ScratchPrefixes | ForEach-Object { [regex]::Escape($_) }) -join '|') + ')'

function Get-ScratchCanaryCandidates {
    param([Parameter(Mandatory = $true)][string]$TempPath)
    foreach ($prefix in $script:ScratchPrefixes) {
        @(Get-ChildItem -LiteralPath $TempPath -File -Filter "$prefix-tests-canary-*.txt" -ErrorAction SilentlyContinue)
        @(Get-ChildItem -LiteralPath $TempPath -File -Filter "$prefix-tests-churner-canary-*.txt" -ErrorAction SilentlyContinue)
    }
}

# The run id of a lock root named "<prefix>-tests-<runId>", or $null for any other name.
function Get-ScratchRunId {
    param([Parameter(Mandatory = $true)][string]$Leaf)
    if ($Leaf -match "^$($script:ScratchPrefixPattern)-tests-(?<runId>.+)$") { return $Matches['runId'] }
    return $null
}

# Sweeps orphaned scripts/tests scratch left behind by a killed or crashed run-tests.ps1 tier.
# Returns a [pscustomobject] with the counts AC-3 asks to make observable - printed by every
# caller (scripts/scratch-sweep.ps1, and scripts/verify.ps1's own infra-tests step), never
# swallowed silently.
#
# -TempPath (default the real machine-wide %TEMP%, via [System.IO.Path]::GetTempPath()) exists
# so tests can point this at a private sandbox directory instead: a canary with a LIVE owner PID
# used to still be swept once its file's own LastWriteTime (set ONCE, at the child's start -
# scripts/tests/_harness.ps1:149 - never a heartbeat) crossed -MaxAgeMinutes, which is exactly
# backwards (a live owner is definitive proof the run is still going, however old its canary is)
# and, worse, was reachable against the REAL shared %TEMP% from a regression
# test using a short -MaxAgeMinutes for speed - directly reproduced by the reviewer: an isolated
# probe run at -MaxAgeMinutes 5 deleted a live sibling's own lock root, anwisa-out file and canary,
# the same class of hazard an earlier review already found and fixed once in run-tests.ps1's own
# sweep. Fixed two ways at once: (1) a live-owner canary is now NEVER swept, at any age - age
# only ever governs the canary-less loose-file catch-all below; (2) this parameter lets the
# regression tests run against a private directory instead of the shared, machine-wide %TEMP%,
# so even a wrong assumption in a future change cannot touch a real sibling's scratch again.
function Invoke-ScratchOrphanSweep {
    param(
        [int]$MaxAgeMinutes = 120,
        [string]$TempPath = ([System.IO.Path]::GetTempPath())
    )

    $tmp = $TempPath
    $cutoffUtc = (Get-Date).ToUniversalTime().AddMinutes(-$MaxAgeMinutes)
    $sweptDeadPid = 0
    $sweptStale = 0
    # A distinct counter from $sweptDeadPid above - a churner canary names zero or
    # more live PIDs directly (not one LockRoot), so "how many canaries had a dead owner"
    # and "how many orphaned churner processes were actually killed" are different numbers here,
    # unlike the plain canary shape, which names no process to kill.
    $sweptChurnerPids = 0

    # The age-based loose-file catch-all below only ever asked "how old is this
    # file", never "does a live owner's canary still name this run" - so a live owner's OWN
    # anwisa-out-*.txt data file could still be swept once it crossed -MaxAgeMinutes, even though
    # its canary (and lock root) are protected above by the $ownerAlive check regardless of age.
    # $liveRunIds collects the run id embedded in every still-live PLAIN canary's target path
    # (Split-Leaf "anwisa-tests-<runId>" -> "<runId>", same substring op the dead-owner branch below
    # already does to find ITS matching anwisa-out-$runId-* files) - populated here, in the same
    # pass that already reads each canary, so the catch-all only needs a Contains() lookup.
    $liveRunIds = New-Object 'System.Collections.Generic.HashSet[string]'

    foreach ($canary in @(Get-ScratchCanaryCandidates -TempPath $tmp)) {
        $isChurner = $false
        $ownerPid = 0
        if ($canary.Name -match "^$($script:ScratchPrefixPattern)-tests-churner-canary-(?<pid>\d+)\.txt$") {
            $isChurner = $true
            $ownerPid = [int]$Matches['pid']
        }
        elseif ($canary.Name -match "^$($script:ScratchPrefixPattern)-tests-canary-(?<pid>\d+)\.txt$") {
            $ownerPid = [int]$Matches['pid']
        }
        else {
            continue
        }

        # A live owner is the definitive signal - see this function's own header (B1). Age is
        # irrelevant here: the canary's timestamp is a start time, not a heartbeat, so an old
        # canary with a live owner is exactly a long-running (or merely slow, AC-5) real run,
        # never evidence of an orphan.
        $ownerAlive = [bool](Get-Process -Id $ownerPid -ErrorAction SilentlyContinue)
        if ($ownerAlive) {
            # Protect this live owner's OWN loose anwisa-out-*.txt file(s) too, the
            # same way the canary and lock root are already protected - read-only, the canary
            # itself is left untouched (it is still in active use by its live owner).
            $liveTarget = $null
            try { $liveTarget = ([System.IO.File]::ReadAllText($canary.FullName, [System.Text.Encoding]::UTF8)).Trim() } catch { }
            if ($liveTarget) {
                $liveRunId = Get-ScratchRunId -Leaf (Split-Path -Leaf $liveTarget)
                if ($liveRunId) {
                    [void]$liveRunIds.Add($liveRunId)
                }
            }
            continue
        }

        $target = $null
        try { $target = ([System.IO.File]::ReadAllText($canary.FullName, [System.Text.Encoding]::UTF8)).Trim() } catch { }
        Remove-Item -LiteralPath $canary.FullName -Force -ErrorAction SilentlyContinue

        # A churner canary's own content is one `PID|StartTimeTicks` line per
        # process, not a single LockRoot path - handled entirely separately from the
        # shared "$target is a path" branch below, which that shape would not survive (Test-Path
        # on it, Remove-Item -Recurse on it, would either no-op or throw, neither of which is
        # what a leaked churner process needs). No LockRoot to remove for this shape
        # either - verify-staged-batch-coverage-isolation.tests.ps1 owns no scratch of its own
        # worth sweeping here, only the four process handles this canary exists to name.
        if ($isChurner) {
            if ($target) {
                foreach ($churnerLine in ($target -split "`r?`n")) {
                    $churnerLine = $churnerLine.Trim()
                    if (-not $churnerLine) { continue }
                    $parts = $churnerLine.Split('|')
                    if ($parts.Count -ne 2) { continue }
                    $churnerPid = 0
                    $churnerStartTicks = 0L
                    if (-not [int]::TryParse($parts[0], [ref]$churnerPid)) { continue }
                    if (-not [long]::TryParse($parts[1], [ref]$churnerStartTicks)) { continue }
                    if ($churnerPid -le 0) { continue }

                    # Identity, not just aliveness - a process currently
                    # holding this PID number is only the same process the canary named if its
                    # OWN StartTime matches exactly. A PID the OS has since recycled for an
                    # unrelated process (the reviewer's own reproduction: a killed churner's PID
                    # later answered by ping.exe) fails this comparison and is left alone.
                    $candidate = Get-Process -Id $churnerPid -ErrorAction SilentlyContinue
                    if (-not $candidate) { continue }
                    $candidateTicks = $null
                    try { $candidateTicks = $candidate.StartTime.Ticks } catch { continue }
                    if ($candidateTicks -ne $churnerStartTicks) { continue }

                    Stop-Process -Id $churnerPid -Force -ErrorAction SilentlyContinue
                    $sweptChurnerPids++
                }
            }
            $sweptDeadPid++
            continue
        }

        if ($target) {
            if (Test-Path -LiteralPath $target) {
                Remove-Item -Recurse -Force -LiteralPath $target -ErrorAction SilentlyContinue
            }
            $runId = Get-ScratchRunId -Leaf (Split-Path -Leaf $target)
            if ($runId) {
                foreach ($prefix in $script:ScratchPrefixes) {
                    Get-ChildItem -LiteralPath $tmp -File -Filter "$prefix-out-$runId-*" -ErrorAction SilentlyContinue |
                        Remove-Item -Force -ErrorAction SilentlyContinue
                }
            }
        }

        # Always a dead-PID sweep here now - the live-owner case already `continue`d above (B1).
        $sweptDeadPid++
    }

    # Catch-all for a loose anwisa-out-*.txt file with no canary left to explain it at all (canary
    # already gone some other way, or predates this mechanism - the ~1800 files found in
    # %TEMP%). Age-gated only, same cutoff as above.
    #
    # Age alone is not enough here - a live owner's OWN loose anwisa-out-*.txt file can
    # be old (a long-running or merely slow run, same AC-5 reasoning the canary/lock-root check
    # above already applies) even though its canary survives regardless of age. Skip a file named
    # "anwisa-out-<runId>-*" whose <runId> was collected into $liveRunIds above - the same
    # protection the canary and lock root already get, applied to the data file too.
    $staleLoose = @(foreach ($prefix in $script:ScratchPrefixes) {
            Get-ChildItem -LiteralPath $tmp -File -Filter "$prefix-out-*" -ErrorAction SilentlyContinue |
                Where-Object { $_.LastWriteTimeUtc -lt $cutoffUtc }
        })
    foreach ($f in $staleLoose) {
        $protectedByLiveOwner = $false
        foreach ($runId in $liveRunIds) {
            if ($f.Name -match "^$($script:ScratchPrefixPattern)-out-$([regex]::Escape($runId))-") {
                $protectedByLiveOwner = $true
                break
            }
        }
        if ($protectedByLiveOwner) { continue }

        Remove-Item -LiteralPath $f.FullName -Force -ErrorAction SilentlyContinue
        $sweptStale++
    }

    $remaining = @(foreach ($prefix in $script:ScratchPrefixes) {
            Get-ChildItem -LiteralPath $tmp -File -Filter "$prefix-out-*" -ErrorAction SilentlyContinue
        }).Count

    [pscustomobject]@{
        SweptDeadPid     = $sweptDeadPid
        SweptStale       = $sweptStale
        SweptChurnerPids = $sweptChurnerPids
        Remaining        = $remaining
    }
}
