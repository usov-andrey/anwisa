# Regression: in a container without the Pester module installed,
# scripts/verify.ps1's infrastructure-checks step (scripts/tests) used to report GREEN even
# though the 57 (of 132, at the time) Pester-based *.tests.ps1 files ran zero real assertions.
#
# Root cause (reproduced independently here): a Pester-based file's
# preamble called Import-Module/New-PesterConfiguration/Invoke-Pester without ever raising
# $ErrorActionPreference above its `pwsh -File` default of 'Continue' - a missing module failed
# each of those calls as a NON-TERMINATING error, so the file's own zero-tests guard never fired
# either ($null.TotalCount -eq 0 is $false, not $true), and the file fell off its own end with
# an implicit exit 0. scripts/tests/run-tests.ps1 then judged the file purely by that exit code.
#
# Two independent fixes, each proven separately below:
#   AC-1: scripts/tests/helpers/invoke-pester-selfrun.ps1 (the shared preamble every Pester-based
#         file now calls) raises $ErrorActionPreference to 'Stop' and wraps the whole body in
#         try/catch, so a missing module is now a deterministic non-zero exit - Case 1 proves
#         this against the REAL helper file (copied, only the version constraint patched to be
#         unsatisfiable - see New-MissingPesterFixture's own comment for why).
#   AC-2: scripts/tests/run-tests.ps1 no longer trusts exit code alone - it also requires the
#         file's own captured output to contain the Russian pass/fail summary line with a check
#         count of at least 1
#         (scripts/lib/verify-coverage.ps1's Test-InfraTestFileReportedChecks) before counting an
#         exit-0 file as passed. Case 2 proves this as an INDEPENDENT backstop, decoupled from
#         Case 1's fix, against a fixture file that reproduces the ORIGINAL defect shape directly
#         (exits 0, prints nothing about checks run) - the scenario a DIFFERENT, not-yet-written
#         broken file could still reach even with AC-1's fix in place for Pester specifically.
#   AC-4: Case 3 reproduces the full pipeline end to end, through the REAL run-tests.ps1 and the
#         REAL invoke-pester-selfrun.ps1 - red (exit 2) when Pester cannot be imported, green
#         (exit 0) with the real Pester module reachable - the exact two outputs AC-4
#         asks for.
. "$PSScriptRoot\_harness.ps1"
. (Join-Path $script:RepoRoot "scripts\lib\verify-coverage.ps1")

# ---------------------------------------------------------------------------------------
# Fixture: a throwaway tree mirroring the real scripts/tests + scripts/lib sibling layout,
# carrying the REAL run-tests.ps1, its lib dependencies, and the REAL
# helpers/invoke-pester-selfrun.ps1 - copied, never re-typed, so these cases prove something
# about the actual shipped fix rather than a hand-written stand-in that could silently drift
# from it. Same shape scripts/tests/verify-coverage.tests.ps1's own
# New-RunTestsCoverageFixture uses for the identical reason (never point run-tests.ps1 at the
# real ~130-file suite just to observe one file's own behavior).
#
# $Unimportable, when set, makes Pester genuinely unloadable for THIS fixture's copy of the
# helper only - by raising the -MinimumVersion it asks for to '999.0.0' (a version no real
# install will ever satisfy), not by hiding/renaming the host's actual Pester module.
# Overriding $env:PSModulePath was tried first and found unreliable on this build: pwsh
# recomputes and RE-APPENDS its own default module paths (e.g. the user's own
# Documents\PowerShell\Modules) at startup whenever the inherited value does not already contain
# them - confirmed directly, a child launched with $env:PSModulePath emptied still found and
# imported the real Pester from that default path. An unsatisfiable -MinimumVersion produces the
# IDENTICAL failure class Import-Module raises for a module that is not installed at all ("no
# valid module file was found in any module directory" - the exact message of the original
# report), through the exact same code path this fixture exists to test, without depending on
# where Pester happens to be installed on whatever host this file runs on - a more portable
# reproduction than an environment-variable trick that this repo's own CI host (a container with
# no Pester at all) would not even need.
function New-MissingPesterFixture {
    param([switch]$Unimportable)

    $root = Join-Path ([System.IO.Path]::GetTempPath()) "rfg-runtests-pester-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
    $testsDir = Join-Path $root "scripts\tests"
    $helpersDir = Join-Path $testsDir "helpers"
    $libDir = Join-Path $root "scripts\lib"
    New-Item -ItemType Directory -Force -Path $helpersDir | Out-Null
    New-Item -ItemType Directory -Force -Path $libDir | Out-Null
    Copy-Item -LiteralPath (Join-Path $script:RepoRoot "scripts\tests\run-tests.ps1") -Destination (Join-Path $testsDir "run-tests.ps1")
    $helperDest = Join-Path $helpersDir "invoke-pester-selfrun.ps1"
    Copy-Item -LiteralPath (Join-Path $script:RepoRoot "scripts\tests\helpers\invoke-pester-selfrun.ps1") -Destination $helperDest
    foreach ($libFile in @(
            "verify-coverage.ps1", "test-throttle.ps1", "infra-tests-watchdog.ps1",
            "process-tree.ps1", "platform.ps1", "infra-test-timeout-policy.ps1",
            "redirect-temp-cleanup.ps1",
            # run-tests.ps1 reads its selection variables through this one.
            "legacy-env.ps1",
            # invoke-pester-selfrun.ps1 itself dot-sources this one (AC-2's own
            # output-encoding fix) - copied here for the same sibling-layout reason as the rest.
            "gh-encoding.ps1",
            # run-tests.ps1 unconditionally dot-sources this one (the verify-head stamp's
            # -RepoRoot fix) at its own scripts/tests/../lib
            # path - without a copy here the fixture's run-tests.ps1 crashes at that dot-source
            # before any of the rest of this fixture's logic ever runs.
            "verify-head-evidence.ps1"
        )) {
        Copy-Item -LiteralPath (Join-Path $script:RepoRoot "scripts\lib\$libFile") -Destination (Join-Path $libDir $libFile)
    }
    if ($Unimportable) {
        # The ONLY change from the real, shipped file: '5.0.0' -> '999.0.0', so Import-Module
        # fails the same way it would if Pester were not installed at all. Every other line -
        # $ErrorActionPreference = 'Stop', the try/catch, the exit codes, the Russian pass/fail
        # summary lines - is the real production logic, unmodified.
        $helperText = [System.IO.File]::ReadAllText($helperDest, [System.Text.Encoding]::UTF8)
        $patched = $helperText -replace [regex]::Escape('-MinimumVersion 5.0.0'), '-MinimumVersion 999.0.0'
        if ($patched -eq $helperText) {
            throw "New-MissingPesterFixture: expected '-MinimumVersion 5.0.0' in $helperDest - the real file's own text has drifted from what this fixture patches, fix this fixture to match"
        }
        [System.IO.File]::WriteAllText($helperDest, $patched, [System.Text.UTF8Encoding]::new($true))
    }
    # The REAL preamble shape every one of the ~58 Pester-based files uses today (AC-1) - a
    # trivial single-assertion Describe/It block underneath it, since what this fixture
    # tests is whether the PREAMBLE reports honestly, not the assertion itself.
    [System.IO.File]::WriteAllText((Join-Path $testsDir "pester-fixture.tests.ps1"), @'
if (-not $env:ANWISA_PESTER_SELFRUN) {
    . (Join-Path $PSScriptRoot "helpers\invoke-pester-selfrun.ps1")
    Invoke-PesterSelfRunOrExit -ScriptPath $PSCommandPath
}
Describe 'fixture' {
    It 'passes' { $true | Should -Be $true }
}
'@, [System.Text.UTF8Encoding]::new($true))
    return $root
}

function Invoke-FixtureChild([string]$ScriptPath) {
    $outFile = [System.IO.Path]::GetTempFileName()
    try {
        $cmd = "& '$ScriptPath'"
        $proc = Start-Child $cmd $outFile
        $wait = Wait-ChildBounded -Proc $proc -TimeoutSeconds 120
        if ($wait.TimedOut) {
            Write-Host ("[timeout] $ScriptPath did not finish in time (run-tests-missing-pester-report fixture)") -ForegroundColor Red
        }
        $proc.Refresh()
        $exit = $proc.ExitCode
        $output = Get-Content -LiteralPath $outFile -Encoding UTF8
        return [pscustomobject]@{ Exit = $exit; Output = $output }
    }
    finally {
        Remove-Item -LiteralPath $outFile -Force -ErrorAction SilentlyContinue
    }
}

function Invoke-FixtureRunTests([string]$Root, [string[]]$ExtraArgs) {
    $script_ = Join-Path $Root "scripts\tests\run-tests.ps1"
    $outFile = [System.IO.Path]::GetTempFileName()
    try {
        $cmd = "& '$script_' $(ConvertTo-RunTestsArgString $ExtraArgs)"
        $proc = Start-Child $cmd $outFile
        $wait = Wait-ChildBounded -Proc $proc -TimeoutSeconds 300
        if ($wait.TimedOut) {
            Write-Host ("[timeout] $script_ did not finish in time (run-tests-missing-pester-report fixture)") -ForegroundColor Red
        }
        $proc.Refresh()
        $exit = $proc.ExitCode
        $output = Get-Content -LiteralPath $outFile -Encoding UTF8
        return [pscustomobject]@{ Exit = $exit; Output = $output }
    }
    finally {
        Remove-Item -LiteralPath $outFile -Force -ErrorAction SilentlyContinue
    }
}

$fixtureRootUnavailable = New-MissingPesterFixture -Unimportable
$fixtureRootAvailable = New-MissingPesterFixture

try {
    # -----------------------------------------------------------------------------------
    # Case 1 (AC-1): the real invoke-pester-selfrun.ps1 preamble, run directly (not through
    # run-tests.ps1), against a Pester requirement it cannot satisfy.
    # -----------------------------------------------------------------------------------
    Write-Case "AC-1: the real invoke-pester-selfrun.ps1 preamble exits non-zero when Pester cannot be imported"
    $fixtureFile = Join-Path $fixtureRootUnavailable "scripts\tests\pester-fixture.tests.ps1"
    $case1 = Invoke-FixtureChild -ScriptPath $fixtureFile
    Test-Case "the file exits non-zero, not the old silent 0" ($case1.Exit -ne 0) "exit was $($case1.Exit); output: $($case1.Output -join ' | ')"
    Test-Case "the file's own output says zero checks, not silence" (($case1.Output -join "`n") -cmatch '\bchecks:\s*0') "no 'checks: 0' line in output: $($case1.Output -join ' | ')"

    # -----------------------------------------------------------------------------------
    # Case 2 (AC-2, unit-level): Test-InfraTestFileReportedChecks itself, and run-tests.ps1's
    # independent backstop against a fixture that reproduces the ORIGINAL defect shape
    # directly (exits 0, prints nothing about checks run) - decoupled from Case 1's own fix,
    # proving run-tests.ps1 does not merely delegate trust to a file's exit code.
    # -----------------------------------------------------------------------------------
    Write-Case "AC-2: Test-InfraTestFileReportedChecks requires an N>=1 'checks:' line, not just any output"
    Test-Case "output with no matching line at all is rejected" (-not (Test-InfraTestFileReportedChecks -Lines @("some other line", "Tests completed"))) "expected `$false"
    Test-Case "a genuine 'checks: N, all green' line with N>=1 is accepted" (Test-InfraTestFileReportedChecks -Lines @("checks: 5, all green")) "expected `$true"
    Test-Case "a genuine 'checks: N, failed: M' line with N>=1 is also accepted (this function only asks 'did it report', not 'did it pass')" (Test-InfraTestFileReportedChecks -Lines @("checks: 3, failed: 1")) "expected `$true"
    Test-Case "a 'checks: 0' line is rejected - zero checks is not evidence" (-not (Test-InfraTestFileReportedChecks -Lines @("checks: 0, failed: 0"))) "expected `$false"
    Test-Case "'checks' glued to a longer word is not the summary line" (-not (Test-InfraTestFileReportedChecks -Lines @("prechecks: 4"))) "expected `$false"
    Test-Case "empty output is rejected" (-not (Test-InfraTestFileReportedChecks -Lines @())) "expected `$false"
    Test-Case "`$null lines array is rejected, not a bind-time error" (-not (Test-InfraTestFileReportedChecks -Lines $null)) "expected `$false"

    # -----------------------------------------------------------------------------------
    # A *.tests.ps1 file that calls Invoke-Pester itself instead of going through
    # invoke-pester-selfrun.ps1's shared preamble (scripts/tests/model-regression-report.tests.ps1, (Historical: tag anwisa-2.x-final.)
    # is the observed case) never prints the Russian check-count line - only
    # Pester's own unconditional "Tests Passed: N, Failed: M..." summary line. That line must be accepted as
    # evidence too, without requiring a code change to the test file itself.
    # -----------------------------------------------------------------------------------
    Write-Case "Test-InfraTestFileReportedChecks also accepts Pester's own native summary line"
    Test-Case "a genuine Pester 'Tests Passed: N, Failed: 0' line with N>=1 is accepted" (Test-InfraTestFileReportedChecks -Lines @("Tests Passed: 12, Failed: 0, Skipped: 0 NotRun: 0")) "expected `$true"
    Test-Case "a Pester line where every test failed (Passed: 0, Failed: N) is still accepted - reported, not passed, is the question" (Test-InfraTestFileReportedChecks -Lines @("Tests Passed: 0, Failed: 3, Skipped: 0 NotRun: 0")) "expected `$true"
    Test-Case "'Tests Passed: 0, Failed: 0' (zero checks either way) is rejected - zero is not evidence" (-not (Test-InfraTestFileReportedChecks -Lines @("Tests Passed: 0, Failed: 0, Skipped: 0 NotRun: 0"))) "expected `$false"
    Test-Case "the Pester summary line is found among unrelated multi-line output, same as the Russian line" (Test-InfraTestFileReportedChecks -Lines @("Discovery found 6 tests", "Tests completed in 120ms", "Tests Passed: 6, Failed: 0, Skipped: 0 NotRun: 0")) "expected `$true"
    Test-Case "Pester's bare 'Tests completed' line alone (no Passed/Failed counts) is still rejected" (-not (Test-InfraTestFileReportedChecks -Lines @("Tests completed in 120ms"))) "expected `$false"

    # ---------------------------------------------------------------------------------------
    # Review finding (blocking): the plain-text samples above never matched
    # what Pester actually prints once its console output is captured on Windows - real output
    # carries ANSI SGR color escapes between the two counters, which the summary pattern's
    # `\s*` does not tolerate. Reproduces the reviewer's own captured line verbatim (log offsets
    # 2936-2954 of their `verify.ps1 -SkipInfraTests:$false` run) so this fixture proves the fix
    # against the real defect shape, not the sanitized one the cases above construct by hand.
    # ---------------------------------------------------------------------------------------
    Write-Case "Test-InfraTestFileReportedChecks tolerates ANSI escapes inside Pester's real colored summary line"
    $ansiPesterLine = "`e[32mTests Passed: 12, `e[0m`e[90mFailed: 0, `e[0m`e[90mSkipped: 0, `e[0m`e[90mInconclusive: 0, `e[0m`e[90mNotRun: 0`e[0m"
    Test-Case "the reviewer's own captured ANSI-colored line (N>=1) is accepted" (Test-InfraTestFileReportedChecks -Lines @($ansiPesterLine)) "expected `$true - line: $ansiPesterLine"
    $ansiPesterAllFailedLine = "`e[31mTests Passed: 0, `e[0m`e[31mFailed: 3, `e[0m`e[90mSkipped: 0, `e[0m`e[90mInconclusive: 0, `e[0m`e[90mNotRun: 0`e[0m"
    Test-Case "an ANSI-colored line where every test failed is still accepted - reported, not passed, is the question" (Test-InfraTestFileReportedChecks -Lines @($ansiPesterAllFailedLine)) "expected `$true - line: $ansiPesterAllFailedLine"
    $ansiPesterZeroLine = "`e[32mTests Passed: 0, `e[0m`e[90mFailed: 0, `e[0m`e[90mSkipped: 0, `e[0m`e[90mInconclusive: 0, `e[0m`e[90mNotRun: 0`e[0m"
    Test-Case "an ANSI-colored 'Tests Passed: 0, Failed: 0' line is still rejected - zero is not evidence, color does not change that" (-not (Test-InfraTestFileReportedChecks -Lines @($ansiPesterZeroLine))) "expected `$false - line: $ansiPesterZeroLine"

    Write-Case "AC-2: run-tests.ps1 fails a file that exits 0 but never reports 'checks: N' - the original defect's exact shape, independent of the Pester fix"
    $silentPassDir = Join-Path ([System.IO.Path]::GetTempPath()) "rfg-runtests-silentpass-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
    $silentTestsDir = Join-Path $silentPassDir "scripts\tests"
    $silentLibDir = Join-Path $silentPassDir "scripts\lib"
    New-Item -ItemType Directory -Force -Path $silentTestsDir | Out-Null
    New-Item -ItemType Directory -Force -Path $silentLibDir | Out-Null
    Copy-Item -LiteralPath (Join-Path $script:RepoRoot "scripts\tests\run-tests.ps1") -Destination (Join-Path $silentTestsDir "run-tests.ps1")
    foreach ($libFile in @(
            "verify-coverage.ps1", "test-throttle.ps1", "infra-tests-watchdog.ps1",
            "process-tree.ps1", "platform.ps1", "infra-test-timeout-policy.ps1",
            "redirect-temp-cleanup.ps1",
            # run-tests.ps1 reads its selection variables through this one.
            "legacy-env.ps1",
            # Same reason as the pester fixture above: run-tests.ps1's own dot-source of this
            # file is unconditional.
            "verify-head-evidence.ps1"
        )) {
        Copy-Item -LiteralPath (Join-Path $script:RepoRoot "scripts\lib\$libFile") -Destination (Join-Path $silentLibDir $libFile)
    }
    # Exactly the original defect shape: exits 0, says nothing about checks run. Neither
    # a harness-based nor a (fixed) Pester-based file can produce this any more on its own - this
    # fixture exists to prove run-tests.ps1 ALSO refuses to trust it, as a backstop against
    # whatever future file shape reaches the same accidental exit-0.
    # [Console]::OutputEncoding = UTF8 up front - same reason invoke-pester-selfrun.ps1 now
    # needs it (see that file's own AC-2 comment): Write-Host's Cyrillic bytes come out mangled
    # once redirected through run-tests.ps1's own -RedirectStandardOutput unless this process
    # sets its own output encoding first.
    [System.IO.File]::WriteAllText((Join-Path $silentTestsDir "silent-pass.tests.ps1"), "[Console]::OutputEncoding = [System.Text.Encoding]::UTF8`r`nWrite-Host 'nothing was actually checked here'`r`nexit 0`r`n", [System.Text.UTF8Encoding]::new($true))
    [System.IO.File]::WriteAllText((Join-Path $silentTestsDir "honest-pass.tests.ps1"), "[Console]::OutputEncoding = [System.Text.Encoding]::UTF8`r`nWrite-Host 'checks: 2, all green'`r`nexit 0`r`n", [System.Text.UTF8Encoding]::new($true))
    try {
        $silentRun = Invoke-FixtureRunTests -Root $silentPassDir -ExtraArgs @('-OnlyFiles', 'silent-pass.tests.ps1')
        Test-Case "run-tests.ps1 exits 2 (tier ran, at least one file failed) - not 0" ($silentRun.Exit -eq 2) "exit was $($silentRun.Exit); output: $($silentRun.Output -join ' | ')"
        Test-Case "the new missing-report guard is what caught it, not a non-zero exit from the file itself" (($silentRun.Output -join "`n") -match '\[missing-report\]') "no '[missing-report]' line in output: $($silentRun.Output -join ' | ')"
        Test-Case "the file is named in the final failure list" (($silentRun.Output -join "`n") -match 'silent-pass\.tests\.ps1') "silent-pass.tests.ps1 not named in output: $($silentRun.Output -join ' | ')"

        $honestRun = Invoke-FixtureRunTests -Root $silentPassDir -ExtraArgs @('-OnlyFiles', 'honest-pass.tests.ps1')
        Test-Case "a file that DOES report 'checks: N>=1' and exits 0 is NOT flagged (no false positive)" ($honestRun.Exit -eq 0) "exit was $($honestRun.Exit); output: $($honestRun.Output -join ' | ')"
        Test-Case "the honest-pass run never prints the missing-report guard" (-not (($honestRun.Output -join "`n") -match '\[missing-report\]')) "unexpected '[missing-report]' line in output: $($honestRun.Output -join ' | ')"

        # -------------------------------------------------------------------------------
        # Review finding (blocking): every case above passes a SINGLE file to
        # -OnlyFiles, and run-tests.ps1 gates parallelism on `$files.Count -gt 1`
        # (run-tests.ps1's own $canParallel line) - so all of them take the SEQUENTIAL branch,
        # leaving the identical guard in the PARALLEL branch (the one a real verify.ps1 run
        # actually uses) with zero automated coverage. A guard whose job is to stop a silent
        # green can itself regress to silent green on that branch without any test turning red.
        #
        # Same two fixtures, one invocation, so $files.Count is 2 and the parallel branch runs.
        # Neither fixture name is in run-tests.ps1's fixed $WideFileNames list, so neither is
        # pulled out into the sequential wide-file pre-pass - both stay in $files.
        # The first assertion below is not incidental: it reads back the parallel branch's own
        # "parallel run: N files" banner (comments stay English; the line itself is
        # owner-facing Russian output), which ONLY that branch prints, so this case
        # fails loudly if it ever silently degrades to sequential (PowerShell 5.1 host, a future
        # change to the $canParallel condition, or either fixture becoming a "wide" file) instead
        # of passing for the wrong reason and re-opening exactly the coverage hole it closes.
        #
        # $env:ANWISA_VERIFY_ONLY_FILES, NOT `-OnlyFiles a b`: run-tests.ps1's own header documents
        # (and run-tests-crash-cleanup.tests.ps1's Case 2 hit and recorded the same trap) that a
        # [string[]] handed to a SEPARATE process keeps only the array's FIRST element - the
        # second silently leaks into the next positional parameter (-MaxParallel), which then
        # fails to parse as an int so no child ever starts. That failure mode is especially
        # dangerous for THIS case: one surviving name means $files.Count is 1, the run quietly
        # takes the sequential branch, and the case would "pass" while testing nothing - the
        # exact coverage hole it was written to close. The banner assertion below is the
        # independent catch for that, but using the documented cross-process path (the same one
        # verify.ps1 itself uses) avoids the trap in the first place.
        # -------------------------------------------------------------------------------
        Write-Case "AC-2: the missing-report guard also fires on run-tests.ps1's PARALLEL branch, and names only the silent file"
        $savedOnlyFiles = $env:ANWISA_VERIFY_ONLY_FILES
        try {
            $env:ANWISA_VERIFY_ONLY_FILES = "silent-pass.tests.ps1`nhonest-pass.tests.ps1"
            $parallelRun = Invoke-FixtureRunTests -Root $silentPassDir -ExtraArgs @()
        }
        finally {
            $env:ANWISA_VERIFY_ONLY_FILES = $savedOnlyFiles
        }
        $parallelText = $parallelRun.Output -join "`n"
        Test-Case "the run really took the parallel branch (its banner names 2 files) - not a sequential fallback passing for the wrong reason" ($parallelText -match 'parallel run:\s*2\s+files') "no 'parallel run: 2 files' banner - this case did NOT exercise the parallel branch; output: $($parallelRun.Output -join ' | ')"
        Test-Case "run-tests.ps1 exits 2 (tier ran, at least one file failed) - not 0" ($parallelRun.Exit -eq 2) "exit was $($parallelRun.Exit); output: $($parallelRun.Output -join ' | ')"
        $missingReportLines = @($parallelRun.Output | Where-Object { $_ -match '\[missing-report\]' })
        Test-Case "the parallel branch's own missing-report guard fired exactly once" ($missingReportLines.Count -eq 1) "expected 1 '[missing-report]' line, got $($missingReportLines.Count): $($parallelRun.Output -join ' | ')"
        Test-Case "that guard line names the silent file" (($missingReportLines -join "`n") -match 'silent-pass\.tests\.ps1') "silent-pass.tests.ps1 not named on the guard line: $($missingReportLines -join ' | ')"
        Test-Case "that guard line does NOT name the honest file (the guard discriminates per file, it does not fail the whole batch)" (-not (($missingReportLines -join "`n") -match 'honest-pass\.tests\.ps1')) "honest-pass.tests.ps1 wrongly named on the guard line: $($missingReportLines -join ' | ')"
        Test-Case "the honest file's own reported check count survived the parallel replay" ($parallelText -match 'checks:\s*2,\s*all green') "honest-pass.tests.ps1's own 'checks: 2' line missing from the replayed output: $($parallelRun.Output -join ' | ')"
    }
    finally {
        Remove-Item -Recurse -Force -LiteralPath $silentPassDir -ErrorAction SilentlyContinue
    }

    # -----------------------------------------------------------------------------------
    # Case 3 (AC-4): the full pipeline end to end, through the REAL run-tests.ps1 and the REAL
    # invoke-pester-selfrun.ps1 - red without a usable Pester, green with one. This is the
    # original reproduction, automated.
    # -----------------------------------------------------------------------------------
    Write-Case "AC-4: run-tests.ps1 against the real Pester-based fixture is RED when Pester cannot be imported"
    $redRun = Invoke-FixtureRunTests -Root $fixtureRootUnavailable -ExtraArgs @('-OnlyFiles', 'pester-fixture.tests.ps1')
    Test-Case "run-tests.ps1 itself exits 2 (ran, at least one failure) - the container-without-Pester scenario is caught, not silently green" ($redRun.Exit -eq 2) "exit was $($redRun.Exit); output: $($redRun.Output -join ' | ')"
    Test-Case "the failure summary names the fixture file" (($redRun.Output -join "`n") -cmatch 'INFRA TESTS FAILED:') "no failure summary in output: $($redRun.Output -join ' | ')"
    Test-Case "the fixture file itself is listed as failed" (($redRun.Output -join "`n") -match 'pester-fixture\.tests\.ps1') "pester-fixture.tests.ps1 not named in output: $($redRun.Output -join ' | ')"

    Write-Case "AC-4: the same fixture, with a real satisfiable Pester requirement, is GREEN"
    $greenRun = Invoke-FixtureRunTests -Root $fixtureRootAvailable -ExtraArgs @('-OnlyFiles', 'pester-fixture.tests.ps1')
    Test-Case "run-tests.ps1 exits 0 (every selected file green)" ($greenRun.Exit -eq 0) "exit was $($greenRun.Exit); output: $($greenRun.Output -join ' | ')"
    Test-Case "the tier's own closing line confirms all-green" (($greenRun.Output -join "`n") -cmatch 'infra tests: all files green') "no all-green closing line in output: $($greenRun.Output -join ' | ')"
}
finally {
    Remove-Item -Recurse -Force -LiteralPath $fixtureRootUnavailable -ErrorAction SilentlyContinue
    Remove-Item -Recurse -Force -LiteralPath $fixtureRootAvailable -ErrorAction SilentlyContinue
}

Complete-Tests
