# Pester regression for scripts/operational-project-name-check.ps1.
if (-not $env:ANWISA_PESTER_SELFRUN) {
    . (Join-Path $PSScriptRoot 'helpers\invoke-pester-selfrun.ps1')
    Invoke-PesterSelfRunOrExit -ScriptPath $PSCommandPath
}

Describe 'operational-project-name-check.ps1' {
    BeforeAll {
        $script:CheckScript = Join-Path (Split-Path -Parent $PSScriptRoot) 'operational-project-name-check.ps1'
        . $script:CheckScript
        $script:FixtureRoot = Join-Path $TestDrive 'operational-project-name'
    }

    BeforeEach {
        if (Test-Path -LiteralPath $script:FixtureRoot) {
            Remove-Item -LiteralPath $script:FixtureRoot -Recurse -Force
        }
        foreach ($relativePath in $script:OperationalProjectNamePaths) {
            $fullPath = Join-Path $script:FixtureRoot ($relativePath -replace '/', [System.IO.Path]::DirectorySeparatorChar)
            $parent = Split-Path -Parent $fullPath
            New-Item -ItemType Directory -Path $parent -Force | Out-Null
            Set-Content -LiteralPath $fullPath -Value 'The owner supplies the project and repository in the task brief.' -Encoding UTF8
        }
    }

    It 'passes with the complete enumerated operational set free of foreign project names' {
        Invoke-OperationalProjectNameCheckMain -RepoRoot $script:FixtureRoot | Should -Be 0
    }

    It 'fails on an intentionally reintroduced project name and quotes the refusal' {
        $path = Join-Path $script:FixtureRoot 'docs/roles/worker.md'
        $forbiddenName = 'Rob' + 'lox'
        Add-Content -LiteralPath $path -Value "Example brief: Project $forbiddenName." -Encoding UTF8

        $output = & { Invoke-OperationalProjectNameCheckMain -RepoRoot $script:FixtureRoot } 6>&1 | Out-String

        $output | Should -Match 'OPERATIONAL PROJECT-NAME CHECK FAILED:'
        $output | Should -Match "docs/roles/worker\.md:\d+: forbidden project name '$forbiddenName'"
        $output | Should -Match 'Remove the foreign-project wording or cite an Anwisa issue; do not add an exception\.'
    }

    It 'fails closed when a declared operational file is missing' {
        Remove-Item -LiteralPath (Join-Path $script:FixtureRoot 'GOALS.md')

        Invoke-OperationalProjectNameCheckMain -RepoRoot $script:FixtureRoot | Should -Be 2
    }
}
