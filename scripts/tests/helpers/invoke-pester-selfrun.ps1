# Shared preamble for every scripts/tests/*.tests.ps1 file that is built on Pester 5 instead of
# this repo's own scripts/tests/_harness.ps1 convention.
#
# Before this file existed, each of the ~58 Pester-based test files hand-rolled its own copy of
# this block. All of them shared the same defect, and the copies had already drifted into at
# least two shapes (a "multiline" one with an explicit zero-tests message, and two condensed
# one-liners with none) - proof that hand-syncing 58 independent copies does not stay in sync on
# its own. The shared defect, found by a cloud session running
# `scripts/verify.ps1` in a container without the Pester module installed:
#
#   None of the 58 copies raised $ErrorActionPreference before calling Import-Module. Under
#   `pwsh -File`'s default 'Continue' preference, a missing module turns Import-Module,
#   New-PesterConfiguration, and Invoke-Pester into three separate NON-TERMINATING errors -
#   each one prints and the script keeps going. $result (or $r/$c in the condensed copies) is
#   left $null. The zero-tests guard every copy had - "if ($result.TotalCount -eq 0) { exit 1 }"
#   or its condensed sibling - never fires either: `$null.TotalCount` is $null, and `$null -eq 0`
#   evaluates to $false in PowerShell, not $true. Every exit statement in the block is skipped,
#   the script falls through to its own Describe/It blocks below (which do not exist as commands
#   without Pester loaded and themselves fail as further non-terminating errors), and the process
#   exits 0 by falling off the end of the file - a fully silent pass that ran zero assertions.
#   Reproduced directly.
#
#   scripts/tests/run-tests.ps1 then made things worse one level up: it judges a file's
#   pass/fail purely by exit code, so it recorded this file as green with no way to tell "ran and
#   passed" apart from "never actually ran".
#
# The fix has two independent halves, closing the gap from both directions (AC-1 and
# AC-2):
#
#   AC-1 (this file): raise $ErrorActionPreference to 'Stop' before the first Pester call, so a
#   missing module becomes a single TERMINATING error caught by the try/catch below - a
#   deterministic `exit 1`, never a silent fall-through. Centralized here, not patched into each
#   of the 58 files separately, so there is exactly one copy of this logic left to keep correct.
#
#   AC-2 (scripts/tests/run-tests.ps1 + scripts/lib/verify-coverage.ps1's
#   Test-InfraTestFileReportedChecks): every *.tests.ps1 file, harness-based or Pester-based
#   alike, must print the same Russian pass/fail summary line (with a check count of at least 1)
#   before run-tests.ps1 will count an exit-0 file as passed - the same convention
#   _harness.ps1's own Complete-Tests already uses for the 75 harness-based files. This function
#   prints that same line on both the pass and fail path below, so Pester-based files carry the
#   identical evidence. This closes the gap even for a DIFFERENT bug not yet discovered that
#   manages to exit 0 without running anything - run-tests.ps1 no longer takes a bare exit code's
#   word for it, for any file.
function Invoke-PesterSelfRunOrExit {
    param(
        [Parameter(Mandatory = $true)][string]$ScriptPath,
        # -OnlyCase: substring-matched (wildcard-wrapped) against Pester's own
        # "Describe.It" FullName, narrowing a Pester-based file to one `It` block instead of
        # running the whole file - the same shape scripts/tests/_harness.ps1's own -OnlyCase
        # gives harness-based files, for the ~58 Pester-based files that dot-source this helper
        # instead. Off by default (every caller today passes only -ScriptPath; empty here means
        # "no filter", current behavior unchanged). Fail-closed for free: a substring that
        # matches nothing leaves $result.TotalCount at 0, which the existing zero-tests guard
        # below already turns into a loud exit 1, never a silent pass.
        [string]$OnlyCase = ""
    )
    if ($env:ANWISA_PESTER_SELFRUN) { return }
    $env:ANWISA_PESTER_SELFRUN = '1'
    # See this file's own header - without this, a missing Pester module fails
    # as a non-terminating error and every guard below is silently skipped.
    $ErrorActionPreference = 'Stop'
    # The pass/fail summary lines this function prints below carry Cyrillic text
    # that scripts/tests/run-tests.ps1 reads back through a REDIRECTED child process (never a
    # real console) - and [Console]::OutputEncoding, not just the reader's own decode, governs
    # how THIS process encodes Write-Host's own bytes onto that redirected stream. Left at
    # whatever the host's default console codepage is (437/866/1252 reproduced elsewhere in this
    # repo, e.g. scripts/tests/harness-codepage.tests.ps1), Cyrillic text written here comes out
    # mangled once redirected - found live while writing this file's own regression test
    # (scripts/tests/run-tests-missing-pester-report.tests.ps1): the exact same line that printed
    # correctly to an interactive terminal came back as mojibake once captured through
    # run-tests.ps1's own -RedirectStandardOutput. Every harness-based file already gets this for
    # free via _harness.ps1's own top-of-file Set-GhOutputEncoding call (scripts/lib/
    # gh-encoding.ps1) - Pester-based files never dot-source _harness.ps1, so this function needs
    # its own call, or the very evidence line AC-2 depends on would silently fail to match on any
    # host whose console codepage is not already UTF-8, turning every genuine pass on that host
    # into a false [missing-report] failure.
    . (Join-Path $PSScriptRoot "..\..\lib\gh-encoding.ps1")
    Set-GhOutputEncoding
    try {
        Import-Module Pester -MinimumVersion 5.0.0 -Force
        $config = New-PesterConfiguration
        $config.Run.Path = $ScriptPath
        $config.Run.PassThru = $true
        $config.Output.Verbosity = 'Detailed'
        if ($OnlyCase) {
            $config.Filter.FullName = @("*$OnlyCase*")
        }
        $result = Invoke-Pester -Configuration $config
        if ($result.TotalCount -eq 0) {
            Write-Host "::error::$ScriptPath ran zero tests (discovery found no It blocks) - treating as a failure, not a silent pass." -ForegroundColor Red
            Write-Host "checks: 0, failed: 0" -ForegroundColor Red
            exit 1
        }
        # -OnlyCase's own fail-closed contract, the Pester-specific half of it.
        # $result.TotalCount counts every DISCOVERED It block, filtered out or not - a
        # -Filter.FullName that matches nothing still discovers the whole file and reports
        # TotalCount = the file's real case count with NotRunCount equal to it, PassedCount and
        # FailedCount both 0 - the guard above never fires, and without this one this function
        # would print the same success summary line below (exit 0) that a real, matching run
        # reports. Measured directly against this file: a deliberately bogus
        # -OnlyCase value returned exit 0 before this check existed.
        if ($OnlyCase -and (($result.PassedCount + $result.FailedCount) -eq 0)) {
            Write-Host "::error::$ScriptPath -OnlyCase '$OnlyCase' matched no It block (Filter.FullName selected 0 of $($result.TotalCount) discovered) - a stale case name is a caller bug, not a clean no-op." -ForegroundColor Red
            Write-Host "checks: 0, failed: 0" -ForegroundColor Red
            exit 1
        }
        # A Discovery error in one block (e.g. a duplicate BeforeAll) or a failing
        # BeforeAll/AfterAll fails the container/block, not an It: FailedCount stays 0 and the
        # tests found before the error pass, so the check below would print "all green" while
        # the rest of the file never ran.
        $failedContainers = [int]$result.FailedContainersCount
        $failedBlocks = [int]$result.FailedBlocksCount
        if ($failedContainers -gt 0 -or $failedBlocks -gt 0 -or $result.Result -eq 'Failed') {
            Write-Host "::error::$ScriptPath Pester reported failed containers: $failedContainers, failed blocks: $failedBlocks, result: $($result.Result) - part of the file did not run (discovery or setup error), not a green run." -ForegroundColor Red
            Write-Host ("checks: {0}, failed: {1}" -f $result.TotalCount, [Math]::Max(1, [int]$result.FailedCount)) -ForegroundColor Red
            exit 1
        }
        if ($result.FailedCount -gt 0) {
            Write-Host ("checks: {0}, failed: {1}" -f $result.TotalCount, $result.FailedCount) -ForegroundColor Red
            exit 1
        }
        # The same summary-line shape _harness.ps1's Complete-Tests already
        # prints for every harness-based file (scripts/tests/_harness.ps1) - see this file's own
        # header for why run-tests.ps1 now requires it from every file, not only the harness-based
        # ones.
        Write-Host ("checks: {0}, all green" -f $result.TotalCount) -ForegroundColor Green
        exit 0
    }
    catch {
        # Catches the missing-module case (and any other setup failure before
        # Invoke-Pester could even run) and turns it into a loud, deterministic exit 1 - never an
        # uncaught terminating error whose own exit code is a build-specific accident
        # (scripts/lib/verify-coverage.ps1's own header measured that as 1 on this repo's Windows
        # build, but that number is undocumented PowerShell behavior, not a contract this file
        # should rely on).
        Write-Host "::error::$ScriptPath failed before Pester could produce a result: $($_.Exception.Message)" -ForegroundColor Red
        Write-Host "checks: 0, failed: 0" -ForegroundColor Red
        exit 1
    }
    finally {
        Remove-Item Env:\ANWISA_PESTER_SELFRUN -ErrorAction SilentlyContinue
    }
}
