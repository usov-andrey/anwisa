# Fast local iteration loop for verify.ps1.
#
# What this is not: a replacement gate. verify.ps1 itself, called with no flags, remains the
# canonical check and the only thing the self-hosted `verify` GitHub Actions check
# (`.github/workflows/verify.yml`) trusts. This script is an
# OPTIONAL, PARALLEL path a worker can run mid-session, between edits, to get a much faster
# red/green signal on the part of verify.ps1 that its own change could plausibly have broken.
# CI's full verify.ps1 run on the PR head is the sole gate that decides mergeability (the
# local pre-push hook that used to re-run it before every push is deleted); this
# script is the recommended - not mandatory - local practice for a worker who wants a faster
# signal than waiting on CI.
#
# Why this is worth having: profiling (2026-08-16, scripts/timings.md) found
# the scripts/tests tier alone costs ~750s of a ~800s run, spread across ~60 files that all run
# unconditionally regardless of what changed - a one-file edit pays for every other file's
# test too. verify.ps1 already has -SkipInfraTests for the tier-level version of this decision
# (the now-deleted pre-push hook used to compute it, but only for what was about to be pushed,
# and only as a side effect of a git push - never something a worker could invoke on demand
# mid-session). This script exposes the same class of decision as a standalone command,
# plus a THIRD level -SkipInfraTests never had: which INDIVIDUAL scripts/tests/*.tests.ps1
# files are worth running, via scripts/lib/incremental-selection.ps1 -OnlyInfraFiles.
#
# Scope of the diff: against the merge-base with -Ref (default origin/main), compared to the
# CURRENT WORKING TREE (not HEAD) - deliberately different from the now-deleted pre-push hook,
# which diffed two commits because it was deciding about a push. A worker iterating mid-session
# has usually not committed yet; diffing only committed history would make this script blind to
# the exact edit it was just asked to check.
#
# Never silent (skill dev-process 1.4): every skip/narrow decision below prints its own
# reason before verify.ps1 ever runs, the same rule -SkipInfraTests already follows in
# verify.ps1 itself.

[CmdletBinding()]
param(
    [string]$Ref = "origin/main"
)

$ErrorActionPreference = "Stop"

# Not in a worker/reviewer session (measured ~575 s, the same as the full verify).
. (Join-Path $PSScriptRoot "lib\worker-session.ps1")
if (-not (Test-VerifyAllowedHere -ScriptName "verify-incremental.ps1")) { exit 1 }

$root = Split-Path -Parent $PSScriptRoot
Push-Location $root
try {
    . (Join-Path $PSScriptRoot "lib\incremental-selection.ps1")
    . (Join-Path $PSScriptRoot "lib\git-diff-paths.ps1")

    . (Join-Path $PSScriptRoot "lib\git-output.ps1")

    # An unknown base (no origin/main locally, no common ancestor - a shallow or brand-new
    # clone) means this script cannot prove anything was NOT touched. Same fail-safe direction
    # the now-deleted pre-push hook's own unknown_base=1 used: nothing is skipped, nothing is
    # narrowed.
    $baseResult = Get-GitOutput @("merge-base", "HEAD", $Ref)
    $unknownBase = ($baseResult.ExitCode -ne 0) -or ($baseResult.Lines.Count -eq 0) -or (-not $baseResult.Lines[0])
    $base = if ($unknownBase) { $null } else { $baseResult.Lines[0].Trim() }

    Write-Host ""
    Write-Host "== verify-incremental: scope" -ForegroundColor Cyan

    if ($unknownBase) {
        Write-Host "  base ref: UNKNOWN (merge-base HEAD $Ref failed) - running everything, unnarrowed" -ForegroundColor Yellow
        & (Join-Path $PSScriptRoot "verify.ps1")
        exit $LASTEXITCODE
    }

    Write-Host "  base ref: $Ref ($base)"

    # `git diff <base> -- <pathspec>` alone misses a brand-new file that has never been
    # staged: verified by direct reproduction against this script's own worktree while
    # writing it - two genuinely new files (this script and
    # scripts/lib/incremental-selection.ps1) were silently absent from `git diff --name-only`
    # output until `git add`, while a third, already-staged new file showed up fine. A worker
    # mid-edit routinely has unstaged new files, so `git diff` alone would silently under-
    # report the scripts/ change set - exactly the false-negative
    # direction this whole mechanism is built to avoid. `git ls-files --others
    # --exclude-standard` (untracked, not gitignored) closes that gap; the two lists are
    # unioned below.
    #
    # --name-status -M, not --name-only: with rename detection on (this repository's git
    # default - reproduced live with a `git mv` inside scripts/), `git diff --name-only`,
    # even with `-M` alongside it, reports ONLY the new name of a renamed file - the exact
    # defect class already fixed once in
    # scripts/lib/verify-scope.ps1's own diff parsing. Losing the old name here means a rename
    # of a guarded scripts/ path drops out of $scriptsChanged, so Get-IncrementalTestSelection's
    # content-reference match (a guard names the file it protects literally in its own test
    # text) never sees the very diff that renamed its target - narrowed to the wrong set, or
    # skipped outright. `Get-RenameAwareChangedPaths` (scripts/lib/git-diff-paths.ps1) is the
    # SAME parsing, behind one function for both this script and
    # scripts/lib/verify-scope.ps1, so the two callers cannot drift apart on this again.
    function Get-ChangedPaths([string]$BaseRef, [string[]]$Pathspecs) {
        $diff = Get-GitOutput (@("diff", "--name-status", "-M", $BaseRef, "--") + $Pathspecs)
        $untracked = Get-GitOutput (@("ls-files", "--others", "--exclude-standard", "--") + $Pathspecs)
        $paths = @()
        if ($diff.ExitCode -eq 0) { $paths += @(Get-RenameAwareChangedPaths -NameStatusLines $diff.Lines) }
        if ($untracked.ExitCode -eq 0) { $paths += @($untracked.Lines | Where-Object { $_ }) }
        return @($paths | Select-Object -Unique)
    }

    $scriptsChanged = Get-ChangedPaths $base @("scripts/")

    # A hashtable, not a plain array: array splatting binds purely by POSITION (verified by
    # direct reproduction - `@("-SkipInfraTests")` splatted at a `[switch]$SkipInfraTests`
    # parameter does NOT set it; PowerShell does not re-parse splatted array elements as
    # `-Name`-shaped tokens the way it parses literal command-line text). A hashtable splat
    # binds by NAME instead, which is what every branch below actually needs - the skip flag
    # and -OnlyInfraFiles must each land on the right parameter regardless of which
    # combination is present this run.
    $verifyParams = @{}

    if ($scriptsChanged.Count -eq 0) {
        Write-Host "  scripts/: untouched - skipping the whole infra-tests tier (-SkipInfraTests)"
        $verifyParams["SkipInfraTests"] = $true
    }
    else {
        Write-Host ("  scripts/: {0} changed path(s)" -f $scriptsChanged.Count)
        $selection = Get-IncrementalTestSelection -ChangedScriptsPaths $scriptsChanged -TestsDir (Join-Path $PSScriptRoot "tests")

        if ($null -eq $selection -or $selection.Count -eq 0) {
            Write-Host "  no scripts/tests/*.tests.ps1 file could be connected to that change - running the FULL infra-tests tier (safe fallback, not a skip)" -ForegroundColor Yellow
        }
        else {
            Write-Host ("  narrowed infra-tests to {0} of the tier's file(s): {1}" -f $selection.Count, ($selection -join ", "))
            $verifyParams["OnlyInfraFiles"] = $selection
        }
    }

    Write-Host ""
    Write-Host "  This is a local convenience run, not a substitute for a full verify.ps1 - the self-hosted verify workflow in CI still runs the unnarrowed gate on the PR head, and is the sole merge verdict." -ForegroundColor DarkGray
    Write-Host ""

    & (Join-Path $PSScriptRoot "verify.ps1") @verifyParams
    exit $LASTEXITCODE
}
finally {
    Pop-Location
}
