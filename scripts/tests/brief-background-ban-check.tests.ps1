# Pester regression for scripts/brief-background-ban-check.ps1.
#
# No `#Requires -Version 7` here, same reasoning as scripts/tests/roadmap-link-check.tests.ps1's
# own header: verify.ps1 must also run under Windows PowerShell 5.1, and a `#Requires` in a test
# file blocks every such run outright.
if (-not $env:ANWISA_PESTER_SELFRUN) {
    . (Join-Path $PSScriptRoot "helpers\invoke-pester-selfrun.ps1")
    Invoke-PesterSelfRunOrExit -ScriptPath $PSCommandPath
}

Describe "brief-background-ban-check.ps1" {

    BeforeAll {
        $script:CheckScript = Join-Path (Split-Path -Parent $PSScriptRoot) "brief-background-ban-check.ps1"

        # Dot-sourced, not invoked: the script's own bottom-of-file guard
        # ($MyInvocation.InvocationName -ne '.') only runs the top-level check when invoked as a
        # program - dot-sourcing here just defines Invoke-BriefBackgroundBanCheckMain for `It`
        # below, same shape as roadmap-link-check.tests.ps1's own BeforeAll.
        . $script:CheckScript

        $script:FixtureDir = Join-Path $TestDrive "brief-fixtures"
        New-Item -ItemType Directory -Path $script:FixtureDir -Force | Out-Null
    }

    function script:New-FixtureFile([string]$Name, [string]$Content) {
        $path = Join-Path $script:FixtureDir $Name
        Set-Content -LiteralPath $path -Value $Content -Encoding UTF8
        return $path
    }

    It "checks the current Sortie entry point through the production CLI defaults" {
        & pwsh -NoProfile -File $script:CheckScript
        $LASTEXITCODE | Should -Be 0
    }

    It "Both markers present passes" {
        $path = New-FixtureFile "both.md" @'
No tool call in this session ever uses `run_in_background`; the final report
is the end of this session - never wait on CI, a background command or any other external
event after it.
'@

        $exitCode = Invoke-BriefBackgroundBanCheckMain -TemplatePath $path

        $exitCode | Should -Be 0
    }

    It "Missing run_in_background fails, naming it" {
        $path = New-FixtureFile "missing-bg.md" @'
The final report is the end of this session - never wait on anything after it.
'@

        $out = & { Invoke-BriefBackgroundBanCheckMain -TemplatePath $path } 6>&1 | Out-String
        $exitCode = Invoke-BriefBackgroundBanCheckMain -TemplatePath $path

        $exitCode | Should -Be 1
        $out | Should -Match "run_in_background"
    }

    It "Missing the end-of-session phrase fails, naming it" {
        $path = New-FixtureFile "missing-end.md" @'
No tool call in this session ever uses `run_in_background`.
'@

        $out = & { Invoke-BriefBackgroundBanCheckMain -TemplatePath $path } 6>&1 | Out-String
        $exitCode = Invoke-BriefBackgroundBanCheckMain -TemplatePath $path

        $exitCode | Should -Be 1
        $out | Should -Match "report-is-termination"
    }

    It "A missing file is a usage error, exit 2" {
        $path = Join-Path $script:FixtureDir "does-not-exist.md"

        $exitCode = Invoke-BriefBackgroundBanCheckMain -TemplatePath $path

        $exitCode | Should -Be 2
    }
}
