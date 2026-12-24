# Regression for the retired goals gate: exercise its real CLI entry point.
if (-not $env:ANWISA_PESTER_SELFRUN) {
    . (Join-Path $PSScriptRoot "helpers/invoke-pester-selfrun.ps1")
    Invoke-PesterSelfRunOrExit -ScriptPath $PSCommandPath
}

Describe 'suspended goals and KR' {
    BeforeAll {
        $script:Root = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
        $script:CheckScript = Join-Path $script:Root 'scripts/goals-check.ps1'
        $script:Pwsh = (Get-Process -Id $PID).Path
    }

    It 'does not require a file, measurement date, source or movers in <Mode> mode' -ForEach @(
        @{ Mode = 'default'; Flags = @() }
        @{ Mode = 'offline'; Flags = @('-SkipMovers') }
        @{ Mode = 'structural'; Flags = @('-SkipMovers', '-SkipFreshness') }
        @{ Mode = 'freshness'; Flags = @('-SkipMovers', '-FreshnessOnly') }
    ) {
        # A nonexistent file and unusable gh cover callers with no current goals infrastructure.
        $missing = Join-Path $TestDrive 'missing-GOALS.md'
        $output = & $script:Pwsh -NoProfile -File $script:CheckScript -Path $missing `
            -Repo 'usov-andrey/anwisa' -GhPath (Join-Path $TestDrive 'missing-gh') @Flags 2>&1 | Out-String
        $LASTEXITCODE | Should -Be 0
        $output | Should -Match 'SKIPPED: goals and KR are suspended; a redesign is pending\.'
        $output | Should -Not -Match 'FAIL:|NONCODE-FINDING:'
    }

    It 'accepts the actual historical GOALS.md in freshness mode without a current CSV measurement' {
        $output = & $script:Pwsh -NoProfile -File $script:CheckScript -SkipMovers -FreshnessOnly `
            -NowUtc '2026-10-26T00:00:00Z' 2>&1 | Out-String
        $LASTEXITCODE | Should -Be 0
        $output | Should -Match 'SKIPPED: goals and KR are suspended'
        $output | Should -Not -Match 'FAIL:|NONCODE-FINDING:|day\(s\) old'
    }

    It 'does not treat undated numeric historical prose as a measured KR claim' {
        $path = Join-Path $TestDrive 'historical-GOALS.md'
        Set-Content -LiteralPath $path -Value 'Historical KR-1: merged_prs=999; no measured source or date.'
        $output = & $script:Pwsh -NoProfile -File $script:CheckScript -Path $path -SkipMovers `
            -DefaultCadenceDays 2 -FreshnessGraceDays 2 -StartDir $TestDrive 2>&1 | Out-String
        $LASTEXITCODE | Should -Be 0
        $output | Should -Match 'SKIPPED: goals and KR are suspended'
        $output | Should -Not -Match 'FAIL:|NONCODE-FINDING:'
    }

    It 'removes both goals checks from the live gate inventory' {
        $manifest = Get-Content (Join-Path $script:Root 'scripts/gates.json') -Raw | ConvertFrom-Json
        @($manifest.gates | Where-Object { $_.id -in @('goals-check', 'goals-freshness-check') -or
            $_.path -eq 'scripts/goals-check.ps1' }) | Should -BeNullOrEmpty
    }
}
