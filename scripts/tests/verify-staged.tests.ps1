# Regressions for scripts/verify-staged.ps1.
#
# What needs proving, not just documenting: a worker driving verify.ps1 through this
# wrapper never needs a background launch, because every single stage call already returns a
# finished result well inside a synchronous tool call's ceiling. This file checks the two
# things that could quietly break that guarantee:
#
#   1. Batch coverage is exact - every scripts/tests/*.tests.ps1 file on disk is covered by
#      exactly one stage, none dropped, none duplicated. A silent gap here would mean some
#      infra-tests file never runs under the staged path at all (a coverage hole, same class
#      of defect this project's own "missing tool is a failure, not a skip" rule targets), and
#      a duplicate would double a stage's runtime without saying so.
#   2. Stage 1 calls verify.ps1 with -SkipInfraTests and stage >= 2 calls it with
#      -OnlyInfraFiles <batch> - i.e. the wrapper actually narrows each call the
#      way its own header claims, not just in comments.
#
# What this file deliberately does NOT do: re-run verify.ps1 for real. -ListStages is the only
# path exercised live (it plans without running anything and returns in well under a second) -
# a real -Stage run costs 70-200s measured live (real runs of stage 1/2/3, wall-clock
# 78s/203s/176s) and does not belong in the tier this test file
# itself is part of (same reasoning verify-incremental.tests.ps1 already gives for staying
# structural rather than re-running full tiers).

. "$PSScriptRoot\_harness.ps1"

$stagedPath = Join-Path $script:RepoRoot "scripts\verify-staged.ps1"

Write-Case "verify-staged.ps1: exists and -ListStages runs live, fast, without touching verify.ps1"
Test-Case "the file exists" (Test-Path -LiteralPath $stagedPath) "scripts/verify-staged.ps1 is missing"

$sw = [System.Diagnostics.Stopwatch]::StartNew()
$listOutput = & $script:PsExe -NoProfile -ExecutionPolicy Bypass -File $stagedPath -ListStages 2>&1
$listExit = $LASTEXITCODE
$sw.Stop()

Test-Case "-ListStages exits 0" ($listExit -eq 0) "exit code was $listExit, output: $($listOutput -join ' | ')"
# A generous ceiling (30s) for a planning-only pass that must not run verify.ps1: real -Stage
# runs measured 70-200s+ (see header), so anything near that here would mean -ListStages
# silently started running a stage instead of just planning one.
Test-Case "-ListStages finishes in well under a real stage's runtime (< 30s)" ($sw.Elapsed.TotalSeconds -lt 30) "-ListStages took $($sw.Elapsed.TotalSeconds)s - that's stage-run territory, not planning territory"

$stagesLine = $listOutput | Where-Object { $_ -match '^STAGES=(\d+)$' } | Select-Object -Last 1
Test-Case "prints a machine-readable STAGES=<n> line" ($null -ne $stagesLine) "no 'STAGES=<n>' line in -ListStages output - a driver loop has nothing to loop over"
$stageCount = if ($stagesLine -match '^STAGES=(\d+)$') { [int]$Matches[1] } else { 0 }
Test-Case "stage count is more than just the game tier (infra-tests actually got split)" ($stageCount -gt 1) "STAGES=$stageCount - only the game tier stage exists, scripts/tests never got batched"

Write-Case "batch coverage: every scripts/tests/*.tests.ps1 file appears in exactly one batch"
# Excludes transient fixture names (scripts/lib/transient-fixture.ps1): those
# are run-tests-crash-cleanup.tests.ps1's own transient crash-fixture scratch files, created
# and deleted within one of ITS OWN test cases - not real, plannable *.tests.ps1 files.
# verify-staged.ps1 excludes the same names from its own plan (see that script's comment on
# the same filter) precisely so a sibling process creating/deleting them mid-scan can never
# desync this file's disk listing from that plan; this side has to apply the identical filter
# (via the same shared function, sourced by _harness.ps1 above) or the two scans (this one and
# the subprocess's) would disagree about what "every real file" even means.
$realFiles = @(
    Get-ChildItem -LiteralPath (Join-Path $script:RepoRoot "scripts\tests") -Filter "*.tests.ps1" -File |
        Where-Object { -not (Test-TransientFixtureName $_.Name) } |
        Sort-Object Name | ForEach-Object { $_.Name }
)

# Parse the plan's own "stage N: infra-tests batch ..." lines back into file lists - this is
# reading the tool's actual output, not re-deriving the split independently (a second
# implementation of the same math could drift from the real one and pass anyway).
$planFiles = [System.Collections.Generic.List[string]]::new()
foreach ($line in $listOutput) {
    if ($line -match '^\s*stage\s+\d+:\s+infra-tests batch \d+/\d+ \(\d+ file\(s\)\):\s+(?<files>.+)$') {
        foreach ($f in ($Matches['files'] -split ',\s*')) { [void]$planFiles.Add($f.Trim()) }
    }
}

$missing = @($realFiles | Where-Object { $planFiles -notcontains $_ })
$extra = @($planFiles | Where-Object { $realFiles -notcontains $_ })
$dupCounts = $planFiles | Group-Object | Where-Object { $_.Count -gt 1 }

Test-Case "no file on disk is missing from the plan" ($missing.Count -eq 0) "missing from every batch: $($missing -join ', ')"
Test-Case "no batch names a file that does not exist on disk" ($extra.Count -eq 0) "phantom file name(s) in the plan: $($extra -join ', ')"
Test-Case "no file is double-counted across batches" ($dupCounts.Count -eq 0) "duplicated across batches: $(($dupCounts | ForEach-Object { $_.Name }) -join ', ')"
Test-Case "plan covers exactly the real file count ($($realFiles.Count))" ($planFiles.Count -eq $realFiles.Count) "plan lists $($planFiles.Count) file slots, disk has $($realFiles.Count)"

Write-Case "stage wiring: stage 1 is everything outside scripts/tests, stage >=2 is a scoped infra-tests batch"
$codeText = [System.IO.File]::ReadAllText($stagedPath, [System.Text.Encoding]::UTF8)
Test-Case "stage 1 calls verify.ps1 -SkipInfraTests" ($codeText -match '\$Stage\s+-eq\s+1[\s\S]{0,200}?-SkipInfraTests') "stage 1 branch does not call verify.ps1 -SkipInfraTests - it would run the whole infra-tests tier every time, defeating the split"
Test-Case "stage >=2 calls verify.ps1 -OnlyInfraFiles <batch>" ($codeText -match '-OnlyInfraFiles\s+\$batch') "an infra-tests stage does not call verify.ps1 -OnlyInfraFiles <batch> - it would run the full infra-tests tier instead of just its own batch"
Test-Case "this script's own exit code is the stage's exit code, not swallowed" ($codeText -match 'exit\s+\$exitCode') "no 'exit `$exitCode' - a red stage could report green to whatever calls this script"

Write-Case "nothing here changes verify.ps1 itself"
$verifyText = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot "scripts\verify.ps1"), [System.Text.Encoding]::UTF8)
Test-Case "verify.ps1 still exposes -SkipInfraTests / -OnlyInfraFiles unmodified (this wrapper only calls the existing surface)" ($verifyText -match '\[switch\]\$SkipInfraTests' -and $verifyText -match '\[string\[\]\]\$OnlyInfraFiles') "verify.ps1's existing skip/narrow parameters are missing - verify-staged.ps1 has nothing left to call"

Complete-Tests
