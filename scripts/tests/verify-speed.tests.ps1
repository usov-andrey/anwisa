# Regressions for the verify.ps1/CI/pre-push speedup: skipping scripts/tests (the number of
# checks grows with scripts/tests, see scripts/timings.md, ~170 seconds) when nothing under
# scripts/** actually changed.
#
# A full verify.ps1 run does not belong here on purpose: it already takes ~170-200 seconds on
# just the source checks and the build alone, and this is exactly what we are checking here -
# what SAVES CI time. Running it twice in checks that themselves live inside its own infra
# step would be the same waste we are fixing. So the canaries are structural - following the
# pattern this suite uses elsewhere ("the fix is locked into the code"), not
# behavioral.

. "$PSScriptRoot\_harness.ps1"

Write-Case "verify.ps1: -SkipInfraTests exists and does not skip silently"
$verifyText = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot "scripts\verify.ps1"), [System.Text.Encoding]::UTF8)
Test-Case "the parameter is declared" ($verifyText -match '\[switch\]\$SkipInfraTests') "-SkipInfraTests disappeared from verify.ps1"
Test-Case "off by default" (-not ($verifyText -match '\[switch\]\$SkipInfraTests\s*=\s*\$true')) "on by default - a manual run would start silently skipping checks"
Test-Case "the infrastructure step is conditional, not unconditional" ($verifyText -match 'if \(\$SkipInfraTests\)') "the queue checks run unconditionally again - the flag has no effect"
Test-Case "the skip is visible in the output, not silent" ($verifyText -cmatch 'SKIPPED') "no visible skip message - a silent skip violates skill dev-process §1.4"

# The two CI cases that used to sit here - the canary step (the one proving verify.ps1 can go
# red at all) always passing -SkipInfraTests, and the main job deciding by diff instead of
# running everything blind - read `.github/workflows/verify.yml` at test time. GitHub Actions
# is not used and that file is deleted, so both cases lost their subject entirely;
# there is no CI job left whose shape they could guard.
#
# The "same decision made locally" case that used to sit here read `.githooks/pre-push` and
# checked its diff-scoped -SkipInfraTests logic (scripts_touched/unknown_base). That hook is
# deleted (no local pre-push hook at all any more) - the
# decision it made is not made anywhere locally now, `verify` on CI is the sole required gate,
# and `scripts/verify-incremental.ps1` (a worker's own recommended-not-blocking pre-push
# practice, `docs/roles/worker.md` Step 3) has its own -SkipInfraTests narrowing covered by
# `scripts/tests/verify-incremental.tests.ps1` instead - not duplicated here.

# A second flag used to live here, -SkipGameTests, mirroring -SkipInfraTests for a
# game tier of src/**, tests/** and the product toolchain files. Both the tier and the flag are
# gone with the product layer, so the canaries that pinned them have no subject left; the one
# invariant of that block that is NOT about the game tier is kept below, because it is a
# decision about this file's own skip surface.
Write-Case "verify.ps1: a skip exists only where a separate decision about it was made"
Test-Case "architecture-eval stays without its own skip flag (design decision)" `
    ($verifyText -notmatch '\[switch\]\$SkipArchitectureEval') "architecture-eval suddenly got its own [switch] parameter - this is a separate, previously made decision (No -SkipArchitectureEval flag exists ... by design)"

# The second tier-skip flag, -SkipLightGates, was added here as an EXPLICIT
# decision, not by inertia - it exists so pr-gates.yml's `light-gates` job on the `gates` lane
# can run the same 20 light gates via -OnlyLightGates, while verify.yml's `verify` job on the
# `verify` lane skips them via -SkipLightGates, without duplicating the work (see verify.ps1's
# own comments around the -SkipLightGates/-OnlyLightGates declaration, and
# scripts/tests/verify-scope.tests.ps1's treatment of the same decision for verify.yml). The
# invariant below names both flags explicitly - each one accounted for - and still fails if a
# THIRD, unaccounted skip flag appears: the "exactly N" counter was replaced not with "any
# number", but with a named list.
$expectedSkipFlags = @('SkipInfraTests', 'SkipLightGates')
$actualSkipFlags = ([regex]'\[switch\]\$(Skip\w+)').Matches($verifyText) | ForEach-Object { $_.Groups[1].Value }
$skipFlagsMatchExpected = (($actualSkipFlags | Sort-Object) -join ',') -eq (($expectedSkipFlags | Sort-Object) -join ',')
Test-Case "verify.ps1 has exactly the tier-skip flags accounted for here by name" `
    $skipFlagsMatchExpected `
    "the set of [switch]`$Skip* flags in verify.ps1 ($($actualSkipFlags -join ', ')) does not match the list accounted for here ($($expectedSkipFlags -join ', ')) - every new skip tier needs a separate decision, recorded both in verify.ps1 and in this list, not one that appears by inertia"

# Verify.ps1 did not measure itself - the runtime doubled in a week (258-287s
# 05-07.08 -> 519-580s 11-12.08 per CI history, scripts/timings.md last updated 08.08) and was
# noticed only from a direct question by the owner, not from observation. The regressions
# below are structural (following the canary pattern above): a full verify.ps1 run does not
# belong here on purpose - that is exactly the time AC-1/AC-2 make visible, not something
# these checks are supposed to spend a second time themselves.
#
# Matching happens against the code WITHOUT comment lines (Strip-PsLineComments), not against
# the file's raw text: the timing work describes itself in comments using
# words like "Stopwatch", "[timing] stage=", etc. - a canary matching raw text would stay green
# even if someone stripped out the entire timing code, because the comment about that code
# would still contain the same substring (round-2 review: three of the four
# canaries in this block did not go red when Stopwatch/Add-Timing/parsing were fully removed -
# verified by removing that code and running the checks).
function Strip-PsLineComments([string]$text) {
    $lines = $text -split "`r`n|`n"
    $codeLines = $lines | Where-Object { $_.TrimStart() -notmatch '^#' }
    return ($codeLines -join "`n")
}

$verifyText = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot "scripts\verify.ps1"), [System.Text.Encoding]::UTF8)
$verifyCode = Strip-PsLineComments $verifyText

Write-Case "verify.ps1: prints the duration of every stage and the total"
Test-Case "steps are timed with a stopwatch" ($verifyCode -match 'Stopwatch') "no Stopwatch around the steps - verify.ps1 still does not time itself"
Test-Case "the output format is machine-readable: [timing] stage=... seconds=..." ($verifyCode -match '\[timing\]\s+stage=') "no line of the form '[timing] stage=<name> seconds=<number>' - the next step (history collection) would have to parse free text"
Test-Case "a total for the whole run is printed" ($verifyCode -match 'stage=TOTAL') "no TOTAL line for the whole verify.ps1 run"

Write-Case "run-tests.ps1: timing is printed per file, not as one line for the whole tier"
$runTestsText = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot "scripts\tests\run-tests.ps1"), [System.Text.Encoding]::UTF8)
$runTestsCode = Strip-PsLineComments $runTestsText
Test-Case "every file is timed with a stopwatch" ($runTestsCode -match 'Stopwatch') "run-tests.ps1 does not time the call of each *.tests.ps1 file"
Test-Case "timing is printed per file, not as one line per tier" ($runTestsCode -match '\[timing\]\s+stage=scripts/tests/') "no '[timing] stage=scripts/tests/<file> ...' - the main blind spot of the old timing (23 files under one number) is not closed"

Write-Case "verify.ps1: per-file scripts/tests timings reach the final summary even on a green run"
Test-Case "the captured infra-tests output is parsed into [timing] lines" ($verifyCode -match '\[timing\]') "verify.ps1 never looks for '[timing]' in the run-tests.ps1 output - on a green run the log is collapsed (TASK-004 AC-6), and the per-file numbers would be lost silently"

Complete-Tests
