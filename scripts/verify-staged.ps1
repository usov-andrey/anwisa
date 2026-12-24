# Splits scripts/verify.ps1 into a small, discoverable list of stages, each of which stays
# well under a synchronous tool call's ceiling.
#
# Why: a full verify.ps1 run can take longer than a synchronous tool call's ceiling on the
# timeout it accepts, so one call cannot wait it out. A worker that hits that ceiling is pushed
# toward a BACKGROUND launch (a Monitor task, or "I'll wait for the notification") and then
# ends its turn waiting for it - the pattern this project's canon forbids (docs/roles/worker.md,
# "never end a turn with 'I'll wait for the run to finish'"). Telling workers not to does not
# remove the fork: a background launch is still the only way to get a completed result longer
# than the ceiling out of one tool call, UNLESS the work is cut into pieces that individually
# fit.
#
# What this script does instead: it does not run verify.ps1 as one call. It runs it as N
# separate calls, each covering one stage, each a single ordinary synchronous invocation that
# returns PASS/FAIL for that stage before the tool's own ceiling is anywhere close. A worker
# calls this script -Stage 1, reads the result, calls -Stage 2, and so on, in the SAME turn -
# no waiting, no notification, because every call already has its answer by the time it
# returns. The background/foreground fork verify.ps1 alone creates (the root cause above)
# does not exist for this script: there is nothing to background, because nothing here runs
# long enough to need it.
#
# This is a PARALLEL, OPTIONAL path, same relationship to verify.ps1 that
# scripts/verify-incremental.ps1 already has (see that script's own header): verify.ps1 itself,
# called with no flags, remains the one gate the self-hosted `verify` GitHub Actions check
# (`.github/workflows/verify.yml`) trusts as the sole merge verdict (the local
# pre-push hook that used to re-run it before every push is deleted). Nothing
# here changes verify.ps1 - every stage below calls it unmodified, through the
# -SkipInfraTests/-OnlyInfraFiles surface it already exposes for exactly this
# kind of caller.
#
# Stage layout:
#   Stage 1            - everything outside scripts/tests: verify.ps1 -SkipInfraTests (the
#                         structural and canon checks).
#   Stage 2..N          - the scripts/tests tier (most of a full run's time,
#                         spread over many files), cut into fixed-size batches of -BatchSize
#                         *.tests.ps1 files apiece, run via verify.ps1 -OnlyInfraFiles
#                         <batch>. -BatchSize defaults to 10: at the measured
#                         per-file average (scripts/timings.md), that keeps each
#                         batch at roughly a tenth of the full infra-tests tier - under the
#                         tool call's ceiling even for a batch drawing the slower files.
#
# Every stage still fails the way verify.ps1 always has: this script's own exit code is the
# LAST stage's exit code (a caller driving all stages in a loop and checking
# each one sees every failure - nothing here swallows a red result).
#
# Usage:
#   scripts/verify-staged.ps1 -ListStages          # fast, runs nothing - prints the plan
#   scripts/verify-staged.ps1 -Stage 1              # game tier
#   scripts/verify-staged.ps1 -Stage 2              # first infra-tests batch
#   scripts/verify-staged.ps1 -Stage 3              # second infra-tests batch
#   ...
#
# A driver loop (still one worker turn, still every call synchronous):
#   $total = (scripts/verify-staged.ps1 -ListStages) # prints "STAGES=<n>" as its last line
#   for ($s = 1; $s -le $n; $s++) { scripts/verify-staged.ps1 -Stage $s }  # each call: pwsh,
#   -Stage $s, timeout comfortably below 600000ms - never backgrounded, never a Monitor task.

[CmdletBinding(DefaultParameterSetName = 'Stage')]
param(
    [Parameter(ParameterSetName = 'List')]
    [switch]$ListStages,

    [Parameter(ParameterSetName = 'Stage', Mandatory = $true)]
    [ValidateRange(1, [int]::MaxValue)]
    [int]$Stage,

    [ValidateRange(1, [int]::MaxValue)]
    [int]$BatchSize = 10
)

$ErrorActionPreference = "Stop"

$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot "lib\transient-fixture.ps1")
Push-Location $root
try {
    $testsDir = Join-Path $PSScriptRoot "tests"
    $verifyScript = Join-Path $PSScriptRoot "verify.ps1"

    # Sorted, not enumeration order: batch membership must be stable across calls in the same
    # driver loop (and reproducible across machines) - Get-ChildItem's own order is not
    # guaranteed to be, sorting here is what makes -Stage 3 mean the same file set every time.
    #
    # Excludes transient fixture names (scripts/lib/transient-fixture.ps1):
    # those names are never real, plannable files - they are scratch files a test (e.g.
    # run-tests-crash-cleanup.tests.ps1) creates and deletes within a single test case's own
    # lifetime (see that file's header). A file that can vanish between this scan and the
    # batch that was supposed to run it does not belong in any stage's plan in the first
    # place - even set aside from the concurrency angle, scheduling one into a real batch
    # would just make that batch fail with "file not found" the moment the fixture that
    # created it already cleaned up. Filtering them out here is the same lesson
    # already taught run-tests-crash-cleanup.tests.ps1 about itself: never trust a
    # whole-directory listing of scripts/tests to be stable while a sibling process may be
    # mutating it.
    $allTestFiles = @(
        Get-ChildItem -LiteralPath $testsDir -Filter "*.tests.ps1" -File -ErrorAction SilentlyContinue |
            Where-Object { -not (Test-TransientFixtureName $_.Name) } |
            Sort-Object Name |
            ForEach-Object { $_.Name }
    )

    if ($allTestFiles.Count -eq 0) {
        throw "no *.tests.ps1 files found under $testsDir - same 'missing tool is a failure, not a skip' rule run-tests.ps1 already enforces (skill dev-process 1.4)"
    }

    $batches = [System.Collections.Generic.List[object]]::new()
    for ($i = 0; $i -lt $allTestFiles.Count; $i += $BatchSize) {
        $end = [Math]::Min($i + $BatchSize, $allTestFiles.Count) - 1
        [void]$batches.Add(@($allTestFiles[$i..$end]))
    }

    # Stage 1 is the game tier; stages 2..N+1 are the infra-tests batches above.
    $stageCount = 1 + $batches.Count

    if ($ListStages) {
        Write-Host ""
        Write-Host "== verify-staged: plan" -ForegroundColor Cyan
        Write-Host ("  stage 1: game tier (verify.ps1 -SkipInfraTests)")
        for ($b = 0; $b -lt $batches.Count; $b++) {
            $stageNum = $b + 2
            Write-Host ("  stage {0}: infra-tests batch {1}/{2} ({3} file(s)): {4}" -f $stageNum, ($b + 1), $batches.Count, $batches[$b].Count, ($batches[$b] -join ", "))
        }
        Write-Host ""
        Write-Host ("  total infra-tests files covered: {0} (matches scripts/tests/*.tests.ps1 on disk: {1})" -f (($batches | ForEach-Object { $_.Count } | Measure-Object -Sum).Sum), $allTestFiles.Count)
        Write-Host ""
        Write-Host "STAGES=$stageCount"
        exit 0
    }

    if ($Stage -gt $stageCount) {
        throw "no such stage: -Stage $Stage (only 1..$stageCount exist - run -ListStages first)"
    }

    $sw = [System.Diagnostics.Stopwatch]::StartNew()

    if ($Stage -eq 1) {
        Write-Host "== verify-staged: stage 1/$stageCount - game tier" -ForegroundColor Cyan
        & $verifyScript -SkipInfraTests
        $exitCode = $LASTEXITCODE
    }
    else {
        $batchIndex = $Stage - 2
        $batch = $batches[$batchIndex]
        Write-Host ("== verify-staged: stage {0}/{1} - infra-tests batch {2}/{3} ({4} file(s))" -f $Stage, $stageCount, ($batchIndex + 1), $batches.Count, $batch.Count) -ForegroundColor Cyan
        & $verifyScript -OnlyInfraFiles $batch
        $exitCode = $LASTEXITCODE
    }

    $sw.Stop()
    # PowerShell 5.1's `if` is a statement, not an expression - it cannot be inlined as a
    # -ForegroundColor argument the way a real ternary could; hence the local variable.
    $statusColor = "Green"
    if ($exitCode -ne 0) { $statusColor = "Red" }
    Write-Host ("== verify-staged: stage {0}/{1} finished in {2:N1}s, exit={3}" -f $Stage, $stageCount, $sw.Elapsed.TotalSeconds, $exitCode) -ForegroundColor $statusColor

    exit $exitCode
}
finally {
    Pop-Location
}
