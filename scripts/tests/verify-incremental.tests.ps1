# Regressions for scripts/verify-incremental.ps1 / the -OnlyInfraFiles wiring. Two
# halves:
#
#   1. Structural canaries (the pattern already accepted in verify-speed.tests.ps1 - matching
#      real source text, not re-running a full verify.ps1) proving the wiring exists and is
#      opt-in only.
#   2. A genuine RED/GREEN mutation proof (a check that cannot actually go red proves
#      nothing): a small synthetic scripts/ + scripts/tests/
#      fixture, a real defect introduced by TEXTUAL MUTATION of the fixture script, and the
#      selected test file actually EXECUTED (not just named) against both the mutated and the
#      unmutated version. Same shape as architecture-eval.tests.ps1's own AC-4 canaries and
#      verify-speed.tests.ps1's Strip-PsLineComments guard - this project's established way of
#      proving a check is not vacuous.

. "$PSScriptRoot\_harness.ps1"
. (Join-Path $script:RepoRoot "scripts\lib\incremental-selection.ps1")

function Strip-PsLineComments([string]$text) {
    $lines = $text -split "`r`n|`n"
    $codeLines = $lines | Where-Object { $_.TrimStart() -notmatch '^#' }
    return ($codeLines -join "`n")
}

# ---------------------------------------------------------------------------------------
# Part 1: structural canaries
# ---------------------------------------------------------------------------------------

Write-Case "verify.ps1: -OnlyInfraFiles exists, off by default, narrows the infra-tests step"
$verifyText = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot "scripts\verify.ps1"), [System.Text.Encoding]::UTF8)
$verifyCode = Strip-PsLineComments $verifyText
Test-Case "parameter declared" ($verifyCode -match '\[string\[\]\]\$OnlyInfraFiles') "-OnlyInfraFiles missing from verify.ps1's param block"
Test-Case "default is empty (full tier unless a caller opts in)" ($verifyCode -match '\$OnlyInfraFiles\s*=\s*@\(\)') "default is not an empty array - a plain verify.ps1 call could start narrowing silently"
Test-Case "the infra-tests call site checks it" ($verifyCode -match '\$OnlyInfraFiles\.Count\s*-gt\s*0') "verify.ps1 never branches on -OnlyInfraFiles - the parameter is accepted but does nothing"
Test-Case "the selection crosses to run-tests.ps1 via the environment, not a CLI array argument" ($verifyCode -match '\$env:ANWISA_VERIFY_ONLY_FILES\s*=\s*\(\$OnlyInfraFiles') "verify.ps1 no longer sets ANWISA_VERIFY_ONLY_FILES - the cross-process array-argument bug this exists to route around would be back"

Write-Case "run-tests.ps1: -OnlyFiles exists, off by default, also readable from the environment"
$runTestsText = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot "scripts\tests\run-tests.ps1"), [System.Text.Encoding]::UTF8)
$runTestsCode = Strip-PsLineComments $runTestsText
Test-Case "parameter declared" ($runTestsCode -match '\[string\[\]\]\$OnlyFiles') "-OnlyFiles missing from run-tests.ps1's param block"
Test-Case "default is empty (full tier unless narrowed)" ($runTestsCode -match '\$OnlyFiles\s*=\s*@\(\)') "default is not an empty array"
Test-Case "falls back to `$env:ANWISA_VERIFY_ONLY_FILES when -OnlyFiles is empty" ($runTestsCode -match "Get-AnwisaEnv -Name 'ANWISA_VERIFY_ONLY_FILES'") "run-tests.ps1 no longer reads the environment fallback - verify.ps1's cross-process call would silently stop narrowing anything"
Test-Case "an unmapped name in the selection is a hard failure, not a silent skip" ($runTestsCode -match 'throw.*OnlyFiles') "a stale/typo'd selected file name no longer throws - skill dev-process 1.4"

Write-Case "verify-incremental.ps1: exists, computes its diff surface, includes untracked files"
$incPath = Join-Path $script:RepoRoot "scripts\verify-incremental.ps1"
Test-Case "the file exists" (Test-Path -LiteralPath $incPath) "scripts/verify-incremental.ps1 is missing"
$incText = [System.IO.File]::ReadAllText($incPath, [System.Text.Encoding]::UTF8)
$incCode = Strip-PsLineComments $incText
Test-Case "diffs against a merge-base, not just HEAD..working-tree blindly" ($incCode -match 'merge-base') "no merge-base computation - the diff scope is undefined"
Test-Case "includes untracked (never-staged) new files, not only `git diff`'s tracked output" ($incCode -match 'ls-files.*--others') "a brand-new, unstaged file under scripts/ would be silently invisible to this script's own diff (verified by direct reproduction while writing it - see the comment above Get-ChangedPaths)"
Test-Case "an unknown base runs everything, unnarrowed - never guesses" ($incCode -match 'unknownBase') "no unknown-base fallback - a shallow/fresh clone could silently narrow off of nothing"
Test-Case "calls the real selection function, not a re-implementation" ($incCode -match 'Get-IncrementalTestSelection') "verify-incremental.ps1 does not call scripts/lib/incremental-selection.ps1's function - two selection logics could drift apart"
Test-Case "an empty selection (scripts/ touched, nothing connects) falls back to the FULL infra tier, not a skip" ($incCode -match 'selection\.Count\s*-eq\s*0') "no empty-selection fallback branch - an unmapped scripts/ change could silently run zero tests"
Test-Case "params to verify.ps1 are splatted from a hashtable, not a plain array" ($incCode -match '\$verifyParams\s*=\s*@\{\}') "reverted to array splatting - verified by direct reproduction that `@(\"-SkipInfraTests\")` splatted at a [switch] parameter does not set it (array splatting binds by position, not by -Name text)"

# This script's own Get-ChangedPaths used a bare `git diff --name-only`, which - reproduced
# live on a real repo, see scripts/tests/git-diff-paths.tests.ps1 - reports ONLY the new name
# of a renamed file, the same defect class already fixed once in scripts/lib/verify-scope.ps1.
# These canaries pin the fix and the shared parser, so a future edit cannot silently revert
# either half.
Test-Case "diffs with --name-status -M, not a bare --name-only" ($incCode -match 'diff.*--name-status.*-M' -or $incCode -match '"--name-status",\s*"-M"') "verify-incremental.ps1 no longer requests --name-status -M - a rename of a guarded scripts/ path would again silently drop its old name from the diff"
Test-Case "does not fall back to a bare '--name-only' diff for the scoped scripts/ pathspec" ($incCode -notmatch '"diff",\s*"--name-only"') "a literal --name-only diff call is back in Get-ChangedPaths - this is the exact shape of the rename-drops-old-name defect"
Test-Case "dot-sources the shared rename-aware parser (scripts/lib/git-diff-paths.ps1)" ($incCode -match 'lib\\git-diff-paths\.ps1') "verify-incremental.ps1 no longer dot-sources scripts/lib/git-diff-paths.ps1 - it would have no way to parse a rename/copy line without re-deriving its own copy (the two-implementations problem the shared parser removed)"
Test-Case "calls the shared parser, not a re-implementation" ($incCode -match 'Get-RenameAwareChangedPaths') "verify-incremental.ps1 does not call Get-RenameAwareChangedPaths - a second, independent rename-line parser could drift from scripts/lib/verify-scope.ps1's own copy again"

# An earlier version pinned three numbers in scripts/timings.md - a 600s full-run budget, a 120s
# incremental budget, and infra-tests at 93.9% of TOTAL. That file was a profile of a run that
# included the game tier, so it left with the product; the numbers in it describe a pipeline
# that no longer exists here, and re-asserting them against a file that is gone would be a
# check with no subject. The measurement itself is not gone - verify.ps1 still prints
# `[timing] stage=... seconds=...` for every stage and a TOTAL (pinned by
# verify-speed.tests.ps1) - but nothing writes this repository's own budget down yet. Filed as
# a follow-up in the stage-2 report rather than reinvented here from numbers nobody measured.

# ---------------------------------------------------------------------------------------
# Part 2: RED/GREEN mutation proof
# ---------------------------------------------------------------------------------------
#
# A synthetic scripts/ + scripts/tests/ pair, small enough to execute directly rather than
# only reasoned about. widget.ps1 has one seam (a "+" that a mutation flips to "-");
# widget.tests.ps1 is a real, standalone executable check of that seam - no dependency on
# this repo's _harness.ps1 machinery inside the fixture itself, so it can run as a plain
# child process exactly the way run-tests.ps1 would run it.

function New-MutationFixture {
    $root = Join-Path ([System.IO.Path]::GetTempPath()) "rfg-incmut-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
    $testsDir = Join-Path $root "scripts\tests"
    New-Item -ItemType Directory -Force -Path $testsDir | Out-Null

    $widgetPath = Join-Path $root "scripts\widget.ps1"
    $widgetBody = @'
function Add-Numbers([int]$a, [int]$b) {
    return $a + $b
}
'@
    Set-Content -LiteralPath $widgetPath -Value $widgetBody -Encoding UTF8

    $widgetTestPath = Join-Path $testsDir "widget.tests.ps1"
    $widgetTestBody = @'
. (Join-Path $PSScriptRoot "..\widget.ps1")
$result = Add-Numbers 2 3
if ($result -ne 5) {
    Write-Host "FAIL: Add-Numbers 2 3 = $result, expected 5"
    exit 1
}
Write-Host "OK: Add-Numbers 2 3 = 5"
exit 0
'@
    Set-Content -LiteralPath $widgetTestPath -Value $widgetTestBody -Encoding UTF8

    $unrelatedPath = Join-Path $root "scripts\unrelated.ps1"
    Set-Content -LiteralPath $unrelatedPath -Value "function Get-Unrelated { return 1 }" -Encoding UTF8
    $unrelatedTestPath = Join-Path $testsDir "unrelated.tests.ps1"
    Set-Content -LiteralPath $unrelatedTestPath -Value ". (Join-Path `$PSScriptRoot `"..\unrelated.ps1`")`nif ((Get-Unrelated) -ne 1) { exit 1 }`nexit 0" -Encoding UTF8

    return [pscustomobject]@{
        Root           = $root
        TestsDir       = $testsDir
        WidgetPath     = $widgetPath
        WidgetTestPath = $widgetTestPath
    }
}

$fx = New-MutationFixture
try {
    Write-Case "AC-2 mutation proof: selection picks the right file"
    $selection = Get-IncrementalTestSelection -ChangedScriptsPaths @("scripts/widget.ps1") -TestsDir $fx.TestsDir
    Test-Case "selects widget.tests.ps1" ($selection -contains "widget.tests.ps1") "selection was: $($selection -join ', ')"
    Test-Case "does NOT select unrelated.tests.ps1 (named boundary, not hidden - see below)" (-not ($selection -contains "unrelated.tests.ps1")) "selection was: $($selection -join ', ')"

    Write-Case "AC-2 mutation proof: GREEN on the real (unmutated) widget.ps1"
    $greenResult = & $script:PsExe -NoProfile -ExecutionPolicy Bypass -File $fx.WidgetTestPath
    Test-Case "the selected test exits 0 against unmutated code" ($LASTEXITCODE -eq 0) "expected exit 0, got $LASTEXITCODE. Output: $greenResult"

    Write-Case "AC-2 mutation proof: RED once a real defect is mutated in"
    $originalBody = [System.IO.File]::ReadAllText($fx.WidgetPath, [System.Text.Encoding]::UTF8)
    $mutatedBody = $originalBody -replace '\$a \+ \$b', '$a - $b'
    Test-Case "the mutation anchor was found exactly once (the canary itself is well-formed)" (([regex]::Matches($originalBody, [regex]::Escape('$a + $b'))).Count -eq 1) "mutation anchor '`$a + `$b' not found exactly once in the fixture - the canary itself is broken"
    [System.IO.File]::WriteAllText($fx.WidgetPath, $mutatedBody, [System.Text.Encoding]::UTF8)
    try {
        $redResult = & $script:PsExe -NoProfile -ExecutionPolicy Bypass -File $fx.WidgetTestPath
        Test-Case "the SAME selected test now exits non-zero (the mutation was caught)" ($LASTEXITCODE -ne 0) "expected a non-zero exit after mutating '+' to '-', got $LASTEXITCODE - the incrementally-selected test did NOT catch a real defect in the file it was selected for"
    }
    finally {
        [System.IO.File]::WriteAllText($fx.WidgetPath, $originalBody, [System.Text.Encoding]::UTF8)
    }

    Write-Case "AC-2 named boundary: a defect OUTSIDE the selected set is not caught by incremental mode (expected - full run is the safety net, not hidden)"
    $unrelatedOriginal = [System.IO.File]::ReadAllText((Join-Path $fx.Root "scripts\unrelated.ps1"), [System.Text.Encoding]::UTF8)
    $unrelatedMutated = $unrelatedOriginal -replace 'return 1', 'return 2'
    [System.IO.File]::WriteAllText((Join-Path $fx.Root "scripts\unrelated.ps1"), $unrelatedMutated, [System.Text.Encoding]::UTF8)
    try {
        # The selection above (changed = widget.ps1 only) does not include unrelated.tests.ps1 -
        # so a defect planted only in unrelated.ps1 is, by construction, outside what this run
        # would check. Proving that explicitly (not merely by omission) is the point of this
        # case: an incremental run over a widget.ps1-only diff has no way to see this defect,
        # and that is the documented, accepted boundary (AC-4: the full run remains the
        # canonical gate; incremental mode was never claimed as a full-run substitute).
        Test-Case "the widget.ps1-only selection still excludes unrelated.tests.ps1 even with a live defect sitting there" (-not ($selection -contains "unrelated.tests.ps1")) "selection was: $($selection -join ', ')"
    }
    finally {
        [System.IO.File]::WriteAllText((Join-Path $fx.Root "scripts\unrelated.ps1"), $unrelatedOriginal, [System.Text.Encoding]::UTF8)
    }

    Complete-Tests
}
finally {
    Remove-Item -Recurse -Force -LiteralPath $fx.Root -ErrorAction SilentlyContinue
}
