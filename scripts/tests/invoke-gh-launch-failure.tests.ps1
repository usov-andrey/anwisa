# Pester regression for Invoke-Gh's $LASTEXITCODE read going stale on a native-launch
# failure, and for the review findings on top of its fix:
#
# - N2: the fix's own `if ($null -eq $code) { throw ... }` branch was added to 22 files with
#   no test proving either it, or the try/catch above it, is reachable and actually prevents a
#   stale exit code from a PREVIOUS successful call leaking into a FAILED one. This file proves
#   that concretely, against real (unmocked) Invoke-Gh implementations - not the usual
#   Mock-Invoke-Gh style every other *.tests.ps1 here uses, because the thing under test here is
#   Invoke-Gh's own body.
# - N3: measured directly (both pwsh 7.6.5 and Windows PowerShell 5.1) an invalid executable path is a TERMINATING error (CommandNotFoundException /
#   ApplicationFailedException), not the non-terminating error the issue's own repro describes.
#   The "does not silently reuse..." tests below exercise that terminating path - real on this
#   host - but a suite of ONLY that path does not discriminate the fix at all: removing
#   `$global:LASTEXITCODE = $null` and the `if ($null -eq $code)` check leaves those tests green,
#   because the try/catch above both of those lines already throws first (found in
#   independent review of this very file: 5 of 6 tests here passed unmodified on pre-fix
#   origin/main). The "produces no exit code at all" tests below close that gap: `&
#   $script:GhExe @GhArgs` only ever sets `$LASTEXITCODE` when `$GhExe` names an external
#   executable - handing it the NAME OF A PS CMDLET instead (`Write-Output`, always present, no
#   file path involved) makes `&` invoke the cmdlet in-process, which never touches
#   `$LASTEXITCODE` at all. That is a faithful, forceable stand-in for the actual stale-exit-code
#   scenario (a non-terminating native-launch failure that leaves no exit code behind) without
#   needing a launch failure this platform cannot reproduce: after the call, `$LASTEXITCODE` is
#   exactly whatever it was before Invoke-Gh ran, unless the reset-then-null-check pair is both
#   actually in place. Verified directly against a hand-reverted copy of each Invoke-Gh (no reset,
#   no null check): the "produces no exit code" tests fail (no throw, stale 0 returned instead);
#   the pre-existing "does not silently reuse" tests still pass either way, confirming they alone
#   were never discriminating.
#
# Update: label-dictionary-check.ps1 and linked-issue-check.ps1 no longer carry their
# own local Invoke-Gh copies - both now dot-source the single canonical implementation in
# scripts/lib/gh.ps1 (explicit -GhExe/-GhArgs, no `$script:GhExe` closure), the same shape
# required-checks-sync-check.ps1's own context below already exercised. The three Contexts below (Historical: tag anwisa-2.x-final.)
# therefore now prove the SAME function three times, once per dot-source site - kept rather than
# collapsed into one, because each still proves that file's own dot-source wiring actually
# reaches a working Invoke-Gh, not merely that the shared function itself works (scripts/tests/
# gh-lib.tests.ps1 already covers the function's own body in full, including this exact
# stale-exit-code/no-exit-code pair).
#
# Self-relaunch under pwsh 7 first, then the self-run bootstrap - both copied verbatim (shape,
# not text) from scripts/tests/label-dictionary-check.tests.ps1 (same reason: this file dot-
# sources #Requires-7 scripts, so it has to guarantee pwsh 7 itself before that dot-source ever
# runs, and it is not #Requires-marked itself so a #Requires'd scripts/tests/ file does not block
# every push that merely touches it).
if ($PSVersionTable.PSVersion.Major -lt 7) {
    $pwsh7 = Get-Command pwsh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $pwsh7) {
        Write-Host "::error::pwsh (PowerShell 7) was not found on PATH - this test file dot-sources #Requires-7 scripts and cannot prove anything about them without pwsh 7 to run under (skill dev-process 1.4)." -ForegroundColor Red
        exit 1
    }
    $proc = Start-Process -FilePath $pwsh7.Source -ArgumentList @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $PSCommandPath) -NoNewWindow -PassThru -Wait
    exit $proc.ExitCode
}

if (-not $env:ANWISA_PESTER_SELFRUN) {
    . (Join-Path $PSScriptRoot "helpers\invoke-pester-selfrun.ps1")
    Invoke-PesterSelfRunOrExit -ScriptPath $PSCommandPath
}

Describe "Invoke-Gh stale exit code (real implementations, not Mock-Invoke-Gh)" {

    BeforeAll {
        $script:ScriptsRoot = Split-Path -Parent $PSScriptRoot
        # This session's own pwsh.exe - a real, always-present executable used as a stand-in
        # `gh` that actually launches and exits 0, so the "stale success" regression has a real
        # prior success to go stale FROM. Using the live gh binary here would make this test
        # depend on network/auth; a self-relaunch of pwsh needs neither.
        $script:RealPsExe = (Get-Process -Id $PID).Path
        $script:BadExePath = Join-Path ([System.IO.Path]::GetTempPath()) ("rfg-fake-gh-124-" + [guid]::NewGuid().ToString("N") + ".exe")
    }

    Context "label-dictionary-check.ps1's Invoke-Gh (now the canonical scripts/lib/gh.ps1 shape, dot-sourced through this file - was its own single-line ExitCode/Output copy)" {
        BeforeAll {
            # Dot-sourced with only its own defaulted params - same as that file's own tests.ps1
            # BeforeAll. Nothing below this dot-source runs Invoke-LabelDictionaryCheckMain: the
            # bottom-of-file `$MyInvocation.InvocationName -ne '.'` guard only fires on direct
            # invocation.
            . (Join-Path $script:ScriptsRoot "label-dictionary-check.ps1")
        }

        It "a call that actually runs and exits 0 is read correctly (sets up the 'stale' baseline)" {
            $r = Invoke-Gh -GhExe $script:RealPsExe -GhArgs @("-NoProfile", "-Command", "exit 0")
            $r.ExitCode | Should -Be 0
        }

        It "a SECOND call, to a path that cannot launch at all, does not silently reuse the FIRST call's exit code 0" {
            Invoke-Gh -GhExe $script:RealPsExe -GhArgs @("-NoProfile", "-Command", "exit 0") | Out-Null # leaves $LASTEXITCODE = 0 behind

            { Invoke-Gh -GhExe $script:BadExePath -GhArgs @("pr", "view", "1") } | Should -Throw
        }

        It "the thrown error names the executable that failed to launch, not a bare native engine message" {
            { Invoke-Gh -GhExe $script:BadExePath -GhArgs @("pr", "view", "1") } | Should -Throw "*$script:BadExePath*"
        }

        It "a launch that produces NO exit code at all (not a terminating error) does not silently inherit a stale PREVIOUS exit code" {
            Invoke-Gh -GhExe $script:RealPsExe -GhArgs @("-NoProfile", "-Command", "exit 0") | Out-Null # leaves $LASTEXITCODE = 0 behind

            # "Write-Output" names a PowerShell cmdlet, not an external executable - `&` invokes
            # it in-process, which never sets $LASTEXITCODE (only a native process launch does).
            # This forces exactly the non-terminating, no-exit-code path of the original defect,
            # without depending on a launch failure this platform's own native errors are all
            # terminating and so cannot reproduce (see file header N3).
            { Invoke-Gh -GhExe "Write-Output" -GhArgs @("probe") } | Should -Throw "*produced no exit code*"
        }
    }

    Context "linked-issue-check.ps1's Invoke-Gh (now the canonical scripts/lib/gh.ps1 shape, dot-sourced through this file - was its own Continue + StdErr-split copy)" {
        BeforeAll {
            # -PRNumber is Mandatory for this script's own top-level param block; the value is
            # only there to satisfy dot-sourcing (same reason label-dictionary-check.tests.ps1
            # gives its own -RepoRoot/-DictionaryPath) - nothing below calls this script's Main.
            . (Join-Path $script:ScriptsRoot "linked-issue-check.ps1") -PRNumber 1
        }

        It "a SECOND call, to a path that cannot launch at all, does not silently reuse a prior successful exit code" {
            Invoke-Gh -GhExe $script:RealPsExe -GhArgs @("-NoProfile", "-Command", "exit 0") | Out-Null

            { Invoke-Gh -GhExe $script:BadExePath -GhArgs @("pr", "view", "1") } | Should -Throw
        }

        It "a launch that produces NO exit code at all does not silently inherit a stale PREVIOUS exit code" {
            Invoke-Gh -GhExe $script:RealPsExe -GhArgs @("-NoProfile", "-Command", "exit 0") | Out-Null

            { Invoke-Gh -GhExe "Write-Output" -GhArgs @("probe") } | Should -Throw "*produced no exit code*"
        }
    }

    Context "N1: the error message does not overclaim a specific cause" {
        BeforeAll {
            . (Join-Path $script:ScriptsRoot "label-dictionary-check.ps1")
        }

        It "does not assert 'failed to launch' as a confirmed fact - only that gh raised a terminating error" {
            # The catch wraps the whole native-invocation statement, not only a launch failure
            # specifically - the message says a terminating error was
            # raised, not that the cause is confirmed to be a launch failure.
            { Invoke-Gh -GhExe $script:BadExePath -GhArgs @("pr", "view", "1") } | Should -Throw "*terminating error*"
        }
    }
}
