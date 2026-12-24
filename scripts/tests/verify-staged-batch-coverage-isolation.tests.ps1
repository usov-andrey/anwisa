# Scripts/verify-staged.ps1's batch plan (and this repo's own
# batch-coverage check of it, scripts/tests/verify-staged.tests.ps1) must not desync from disk
# while a concurrently running run-tests-crash-cleanup.tests.ps1 creates and deletes its own
# transient crash fixtures (scripts/lib/transient-fixture.ps1's name pattern) in the very same
# scripts/tests directory.
#
# Mechanism found while running two full verify.ps1 runs in a shared working
# directory: verify-staged.ps1 (and, separately, this repo's own
# verify-staged.tests.ps1 "batch coverage" case) scans scripts/tests for every *.tests.ps1 file
# to build/verify its plan. When two independent verify.ps1 processes share that directory,
# each running its own copy of run-tests-crash-cleanup.tests.ps1, that file's OWN transient
# crash fixtures get created and deleted by one process while the other process's directory
# scan is in flight - a stale-snapshot-vs-reality mismatch, not a delete-collision (already
# fixed) or a write-collision (already fixed). Exactly the same class of bug
# run-tests-crash-cleanup.tests.ps1's own header already had to solve for itself
# ("never trust a whole-directory listing while a sibling may be mutating it") - this file
# proves verify-staged.ps1 learned the same lesson, not just that it reads that way in the
# source.
#
# Fix under test (see scripts/verify-staged.ps1 and scripts/tests/verify-staged.tests.ps1,
# both sourcing scripts/lib/transient-fixture.ps1): both of that pair's directory scans now
# exclude the shared transient-fixture name pattern outright - those names are never real,
# plannable files (a file that can vanish before its own batch runs does not belong in any
# plan), so a sibling process's create/delete churn on them can no longer desync anything,
# regardless of timing. This used to be a hardcoded zzz-issue616-* literal,
# repeated across six places instead of shared from one.
#
# The churner processes spawned below (Start-Process -PassThru, no -Wait; four of
# them at the time this fix landed, three since the 2026-09-04 churn cut - see $script:ChurnerCount below) used
# to be tracked ONLY by the in-process $churners array below - an untracked-external-process
# shape, reported by the round-3 reviewer as not fixed here (out of scope
# for that PR). The `finally` block only runs if THIS file's own process
# reaches it (an ordinary throw, or the sampling loop completing) - it does not run if THIS
# file's own process is itself killed mid-round (a watchdog timeout, Stop-Process, Ctrl-C), the
# same gap already found for a bare PowerShell `trap`/`finally` in this exact harness. Fixed
# with a canary file again, but via the general-purpose sweep rather than run-tests.ps1's own
# per-child one (that mechanism only ever covers a process run-tests.ps1 itself launched as a
# direct child and tracks by $ChildPid; these four churners are grandchildren of run-tests.ps1,
# started by THIS file, so nothing there ever sees them): a canary file
# (anwisa-tests-churner-canary-$PID.txt, keyed by THIS file's own $PID, the same naming convention
# anwisa-tests-canary-$PID.txt already uses) names every
# currently-live churner, one `PID|StartTimeTicks` line per process, appended the moment each
# Start-Process call hands its PID back (never all four written in one shot after the loop -
# a review finding: that left a 1-4-churner window, from the first Start-Process to the last,
# where a kill of THIS file's own process left the not-yet-written ones with no canary at all).
# The StartTime half of each line exists for the same reason a bare PID is never enough to
# identify a process across a disk-based canary: the OS is free to recycle a
# churner's PID the moment it exits, and the sweep on the reading side runs an unbounded time
# later against a dead-owner canary it did not just write itself - unlike the live in-process
# handle that keeps this repo's OTHER PID-keyed sweeps safe from reuse
# (run-tests.ps1's own comment on that investigation), nothing here holds such a handle across a
# crash. scripts/lib/scratch-sweep.ps1's Invoke-ScratchOrphanSweep - already wired into
# scripts/verify.ps1's own infra-tests `finally` block and callable standalone via
# scripts/scratch-sweep.ps1 - reads it once THIS file's own owning PID is no longer alive, and
# kills a named PID only if a still-running process at that number has the exact same StartTime
# it recorded - never a bare "does anything answer to this PID number" check, which the reviewer
# reproduced live-killing an unrelated `ping.exe` that had since inherited a churner's old PID.
# The `finally` block below still removes the canary itself on every path that reaches it
# (nothing left to sweep once the churners have already been waited on/killed in-process) - the
# canary only matters for the one path `finally` cannot cover.
#
# What this file proves, behaviorally, not by reading source text: launch REAL concurrent
# copies of run-tests.ps1 -OnlyFiles run-tests-crash-cleanup.tests.ps1 (the actual code that
# creates/deletes transient crash fixtures on a real cadence - the same shape
# run-tests-crash-cleanup-sweep-isolation.tests.ps1 uses to reproduce the sweep race) against
# this same scripts/tests directory, WHILE repeatedly calling verify-staged.ps1 -ListStages and
# checking its plan against a live disk scan - the exact comparison
# scripts/tests/verify-staged.tests.ps1 itself performs. Several rounds, several samples per
# round: a real desync is a timing race, not deterministic, so one clean sample proves nothing.

. "$PSScriptRoot\_harness.ps1"

$stagedPath = Join-Path $script:RepoRoot "scripts\verify-staged.ps1"
$runTestsPath = Join-Path $script:RepoRoot "scripts\tests\run-tests.ps1"
$testsDir = Join-Path $script:RepoRoot "scripts\tests"

Write-Case "verify-staged.ps1's plan matches disk while a concurrent process churns transient fixtures"

# Mirrors verify-staged.tests.ps1's own comparison exactly (including the same shared
# transient-fixture filter), so this file is checking the real production comparison, not a
# second implementation of it that could drift and pass on its own.
function Get-BatchCoverageMismatch {
    $listOutput = & $script:PsExe -NoProfile -ExecutionPolicy Bypass -File $stagedPath -ListStages 2>&1
    $listExit = $LASTEXITCODE

    $realFiles = @(
        Get-ChildItem -LiteralPath $testsDir -Filter "*.tests.ps1" -File -ErrorAction SilentlyContinue |
            Where-Object { -not (Test-TransientFixtureName $_.Name) } |
            Sort-Object Name | ForEach-Object { $_.Name }
    )

    $planFiles = [System.Collections.Generic.List[string]]::new()
    foreach ($line in $listOutput) {
        if ($line -match '^\s*stage\s+\d+:\s+infra-tests batch \d+/\d+ \(\d+ file\(s\)\):\s+(?<files>.+)$') {
            foreach ($f in ($Matches['files'] -split ',\s*')) { [void]$planFiles.Add($f.Trim()) }
        }
    }

    $missing = @($realFiles | Where-Object { $planFiles -notcontains $_ })
    $extra = @($planFiles | Where-Object { $realFiles -notcontains $_ })
    $dupCounts = $planFiles | Group-Object | Where-Object { $_.Count -gt 1 }

    return [pscustomobject]@{
        Exit           = $listExit
        MissingCount   = $missing.Count
        ExtraCount     = $extra.Count
        DupCount       = $dupCounts.Count
        RealCount      = $realFiles.Count
        PlanCount      = $planFiles.Count
        Missing        = $missing
        Extra          = $extra
    }
}

# Per the verify-duration audit (docs/process/verify-duration-audit-728.md "Reduce
# wide pre-pass churn"): 3 rounds -> 2. Same rationale as this file's sibling in the wide
# pre-pass, run-tests-crash-cleanup-sweep-isolation.tests.ps1 (see that file's own round-count comment):
# this file also runs sequentially, alone, before the throttled batch, so every round is pure
# added wall time. What is lost: one fewer independent sampling window for the plan-vs-disk desync
# race (4 churners x 4 samples per round, 150ms apart) - 2 rounds still samples the plan-vs-disk
# comparison 8 times total while fixtures churn concurrently, which is still "several rounds,
# several samples per round" (this file's own header), just fewer of each than before. Churners
# also drop 4 -> 3 (still several concurrent siblings actually churning fixtures, the condition
# this race needs - a single churner would not exercise "a sibling process" at all).
$rounds = 2
$samplesPerRound = 4
$script:ChurnerCount = 3
$totalMismatches = 0
$totalSamples = 0

# Keyed by THIS file's own $PID, same naming convention as
# anwisa-tests-canary-$PID.txt (_harness.ps1) - the one
# scripts/lib/scratch-sweep.ps1's Invoke-ScratchOrphanSweep already knows how to find once this
# process is no longer alive (see the header comment above for why the in-process $churners
# array/finally alone cannot cover a kill of this file's own process, and for why each line is
# `PID|StartTimeTicks`, not a bare PID).
$script:ChurnerCanaryPath = Join-Path ([System.IO.Path]::GetTempPath()) "anwisa-tests-churner-canary-$PID.txt"

# One line per churner, `PID|StartTimeTicks`, appended the
# instant each Start-Process call below returns - never assembled in memory and written once
# after the whole loop, which used to leave already-started churners from earlier iterations of
# THIS round with no canary at all until the last one had also started.
function Add-ChurnerCanaryLine([System.Diagnostics.Process]$Proc) {
    $line = "$($Proc.Id)|$($Proc.StartTime.Ticks)" + [Environment]::NewLine
    [System.IO.File]::AppendAllText($script:ChurnerCanaryPath, $line, [System.Text.Encoding]::UTF8)
}

for ($round = 1; $round -le $rounds; $round++) {
    # Real churn source: several concurrent copies of the exact code path that creates and
    # deletes transient fixtures on its own real cadence (run-tests.ps1 running just
    # run-tests-crash-cleanup.tests.ps1) - not a synthetic stand-in, the actual mechanism named
    # in this file's header.
    # -WindowStyle is a Windows-only Start-Process parameter (CI finding,
    # 2026-08-25): this repo's CI runner is Linux (vps-linux-01), where passing it at all -
    # even the value "Hidden" - is a hard parameter-binding error, not a no-op, so this file
    # never even reached its own concurrent-churn logic there. Splatted in only on Windows;
    # Start-Process's own default (no -Wait) is what actually gives the concurrency this test
    # depends on, on every platform - -WindowStyle only ever controlled whether a console
    # window flashed on screen, nothing about how synchronous the launch was.
    # Test-IsWindowsPlatform (scripts/lib/platform.ps1, sourced via _harness.ps1) is the one
    # shared tri-state $IsWindows check this repo uses everywhere - not reinvented here.
    $startProcessExtra = @{}
    $startProcessExtra["NoNewWindow"] = $true  # no console window on the owner's desktop

    # Truncated at the start of every round, before the first
    # Start-Process below - a stale line from a PREVIOUS round's already-cleaned-up churner must
    # never survive into this round's canary, which Add-ChurnerCanaryLine only ever appends to.
    [System.IO.File]::WriteAllText($script:ChurnerCanaryPath, "", [System.Text.Encoding]::UTF8)

    $churners = @()
    for ($c = 0; $c -lt $script:ChurnerCount; $c++) {
        # Appended to the canary the instant THIS churner's own PID/StartTime are
        # known, before the loop moves on to start the next one - see Add-ChurnerCanaryLine's own
        # comment above for why and the file header for why StartTime rides
        # along with the PID.
        $proc = Start-Process -FilePath $script:PsExe -ArgumentList @(
            "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $runTestsPath,
            "-OnlyFiles", "run-tests-crash-cleanup.tests.ps1"
        ) -PassThru @startProcessExtra
        Add-ChurnerCanaryLine $proc
        $churners += $proc
    }

    try {
        # Sample the plan-vs-disk comparison repeatedly WHILE the churners are alive - this is
        # the exact window this file's header names: a scan landing mid-mutation by a sibling process.
        for ($s = 0; $s -lt $samplesPerRound; $s++) {
            $result = Get-BatchCoverageMismatch
            $totalSamples++
            $mismatched = ($result.Exit -ne 0) -or ($result.MissingCount -gt 0) -or ($result.ExtraCount -gt 0) -or ($result.DupCount -gt 0) -or ($result.RealCount -ne $result.PlanCount)
            if ($mismatched) {
                $totalMismatches++
                Write-Host ("    round {0} sample {1}: exit={2} missing=[{3}] extra=[{4}] dup={5} real={6} plan={7}" -f `
                    $round, $s, $result.Exit, ($result.Missing -join ", "), ($result.Extra -join ", "), $result.DupCount, $result.RealCount, $result.PlanCount) -ForegroundColor Yellow
            }
            Start-Sleep -Milliseconds 150
        }
    }
    finally {
        # Do not leave a churner process (or its own fixtures) behind if a sample threw.
        foreach ($p in $churners) {
            if (-not $p.HasExited) {
                try { $p.WaitForExit(15000) | Out-Null } catch { }
            }
            if (-not $p.HasExited) {
                try { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue } catch { }
            }
        }
        # Every churner from this round is accounted for by the point this block
        # finishes (waited on or force-stopped above) - nothing left for Invoke-ScratchOrphanSweep
        # to find, so the canary naming them is removed here too, same as the plain canary's own
        # happy-path removal (Complete-Tests). Only a kill of THIS file's own process, which skips
        # this `finally` entirely, is expected to leave the canary behind for that sweep to read.
        Remove-Item -LiteralPath $script:ChurnerCanaryPath -Force -ErrorAction SilentlyContinue
    }
}

Test-Case "$totalSamples samples across $rounds rounds, 0 batch-coverage mismatches while transient fixtures churned concurrently" ($totalMismatches -eq 0) "$totalMismatches/$totalSamples samples mismatched - see FAIL detail lines above for the exact missing/extra/dup breakdown"

# Leftover safety net: an interrupted churner (killed above rather than exiting cleanly) can
# leave its own transient fixture on disk. Age-gated the same way
# run-tests-crash-cleanup-sweep-isolation.tests.ps1 sweeps up after itself - a fixture younger
# than this is plausibly still a live sibling's (a real, unrelated concurrent verify.ps1 on
# this same machine), not this file's own leftover.
# Filter comes from Get-TransientFixtureFilter, not a bare "$script:TransientFixturePrefix*"
# interpolation: an empty/unset prefix used to silently collapse that string to "*.tests.ps1",
# matching (and then deleting) every real test file in this directory. The function throws
# instead of returning a degraded filter.
Get-ChildItem -LiteralPath $testsDir -Filter (Get-TransientFixtureFilter) -File -ErrorAction SilentlyContinue |
    Where-Object { ((Get-Date).ToUniversalTime() - $_.LastWriteTimeUtc).TotalSeconds -gt 60 } |
    Remove-Item -Force -ErrorAction SilentlyContinue

Complete-Tests
