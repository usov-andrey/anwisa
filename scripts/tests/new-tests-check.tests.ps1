# Pester fixtures for scripts/new-tests-check.ps1 and the one rule it shares with
# scripts/pr-body-check.ps1 through scripts/lib/new-tests-rule.ps1.

if (-not $env:ANWISA_PESTER_SELFRUN) {
    . (Join-Path $PSScriptRoot "helpers\invoke-pester-selfrun.ps1")
    Invoke-PesterSelfRunOrExit -ScriptPath $PSCommandPath
}

Describe "new-tests-check.ps1" {

    BeforeAll {
        . (Join-Path (Split-Path -Parent $PSScriptRoot) "new-tests-check.ps1") -PRNumber 0

        function script:F([string]$Name, [string]$Status = "modified") { [pscustomobject]@{ filename = $Name; status = $Status } }
    }

    BeforeEach {
        $script:PrBody = $null
        $script:PrFiles = @()
        Mock Invoke-Gh {
            param([string[]]$GhArgs)
            if ($GhArgs[0] -eq 'pr') {
                return [pscustomobject]@{ ExitCode = 0; Output = ([pscustomobject]@{ body = $script:PrBody } | ConvertTo-Json -Compress) }
            }
            $json = if (@($script:PrFiles).Count -eq 0) { "[]" } else { (@($script:PrFiles) | ConvertTo-Json -Compress) }
            return [pscustomobject]@{ ExitCode = 0; Output = $json }
        }
    }

    It "passes when no test file changed, even with no section" {
        $script:PrBody = "nothing"
        $script:PrFiles = @(F "scripts/x.ps1")
        Invoke-NewTestsCheckMain -PRNumber 1 -Repo o/r | Should -Be 0
    }

    It "passes when only a test file is removed" {
        $script:PrBody = "nothing"
        $script:PrFiles = @(F "scripts/tests/foo.tests.ps1" "removed")
        Invoke-NewTestsCheckMain -PRNumber 1 -Repo o/r | Should -Be 0
    }

    It "fails when the section holds only the template comment" {
        $script:PrBody = "## New tests`n<!-- 1. 2. 3. 4. foo.tests.ps1 -->`n`n## Provenance`n"
        $script:PrFiles = @(F "scripts/tests/foo.tests.ps1")
        Invoke-NewTestsCheckMain -PRNumber 1 -Repo o/r | Should -Be 1
    }

    It "fails on 'no tests added' when the diff changes a test file" {
        $script:PrBody = "## New tests`nno tests added`n"
        $script:PrFiles = @(F "scripts/tests/foo.tests.ps1")
        Invoke-NewTestsCheckMain -PRNumber 1 -Repo o/r | Should -Be 1
    }

    It "fails when a second changed test file is not named" {
        $script:PrBody = "## New tests`nfoo.tests.ps1`n1. Protects the gate contract.`n"
        $script:PrFiles = @((F "scripts/tests/foo.tests.ps1"), (F "scripts/tests/bar.tests.ps1"))
        Invoke-NewTestsCheckMain -PRNumber 1 -Repo o/r | Should -Be 1
    }

    It "fails on a gh read error with exit 2, not a pass" {
        Mock Invoke-Gh { [pscustomobject]@{ ExitCode = 1; Output = ''; StdErr = 'offline' } }
        Invoke-NewTestsCheckMain -PRNumber 1 -Repo o/r | Should -Be 2
    }
}

Describe "one New tests rule: new-tests-check and pr-body give the same verdict" {

    BeforeAll {
        $script:Scripts = Split-Path -Parent $PSScriptRoot
        . (Join-Path $script:Scripts "new-tests-check.ps1") -PRNumber 0
        . (Join-Path $script:Scripts "pr-body-check.ps1") -BodyFile unused
        $script:OpenTask = [pscustomobject]@{ number = 1; state = 'open'; labels = @(@{ name = 'no-roadmap' }) }

        # Both production entry points read the same PR through their own gh calls; only the
        # transport is replaced. Returns @(new-tests-check exit, pr-body exit).
        function script:Get-Verdicts($Body, $Files, $Issues = @{ '1' = $script:OpenTask }, $Labels = @(), $RepoRoot = $TestDrive) {
            $script:PrBody = [string]$Body
            $script:PrFiles = @($Files | ForEach-Object { if ($_ -is [string]) { [pscustomobject]@{ filename = $_; status = 'modified' } } else { $_ } })
            $script:PrIssues = $Issues
            $script:PrLabels = @($Labels)
            return @((Invoke-NewTestsCheckMain -PRNumber 42 -Repo 'owner/repo'),
                (Invoke-PrBodyCheckMain -PRNumber 42 -Repo 'owner/repo' -RepoRoot $RepoRoot))
        }
    }

    BeforeEach {
        Mock Invoke-Gh {
            param([string[]]$GhArgs)
            $data = if ($GhArgs[0] -eq 'pr') { @{ body = $script:PrBody } }
                elseif ($GhArgs[1] -like '*/files') { @($script:PrFiles) }
                elseif ($GhArgs[1] -match '/issues/(\d+)$') { if ($script:PrIssues.Contains($Matches[1])) { $script:PrIssues[$Matches[1]] } else { $script:PrIssues['*'] } }
                else { @{ body = $script:PrBody; labels = $script:PrLabels; head = @{ sha = ('a' * 40) } } }
            if ($null -eq $data) { return [pscustomobject]@{ ExitCode = 1; Output = ''; StdErr = "no fixture for $($GhArgs -join ' ')" } }
            return [pscustomobject]@{ ExitCode = 0; Output = (ConvertTo-Json -InputObject $data -Depth 12 -Compress); StdErr = '' }
        }
    }

    It "needs no answers for sample trees, helpers and runners in either script" {
        $support = @('tests/gates/arch-require-tree/tree/src/features/loot/client.lua',
            'scripts/tests/_architecture-check.ps1', 'tests/lib/testkit.lua',
            'scripts/tests/fixtures/example/data.json')
        foreach ($file in $support) {
            Get-Verdicts 'Closes #1' @($file) | Should -Be @(0, 0) -Because "$file is support code or data"
        }
    }

    It "requires answers for test files in both scripts, also under fixtures" {
        foreach ($file in @('tests/preview/RespawnAcceptance.lua', 'src/x.spec.lua',
            'scripts/tests/fixtures/anwisa-template/test_template.py')) {
            Get-Verdicts 'Closes #1' @($file) | Should -Be @(1, 1) -Because "$file is a test file"
            $name = [IO.Path]::GetFileName($file)
            Get-Verdicts "Closes #1`n## New tests`n$name" @($file) | Should -Be @(1, 1) -Because "a bare name is no answer"
            Get-Verdicts "Closes #1`n## New tests`n$name protects the respawn contract." @($file) | Should -Be @(0, 0)
        }
    }

    It "refuses a body without the section in both scripts" {
        Get-Verdicts "Closes #1`n## Validation`nfoo.tests.ps1 passed." @('scripts/tests/foo.tests.ps1') | Should -Be @(1, 1)
    }

    It "refuses the removed legacy Russian heading in both scripts" {
        # "New tests" in Russian, built from code points; the same answer under "## New tests" passes below.
        $legacy = [regex]::Unescape('\u041d\u043e\u0432\u044b\u0435 \u0442\u0435\u0441\u0442\u044b')
        $body = "Closes #1`n## $legacy`nfoo.tests.ps1 guards the refusal; dropping the call turns it red, the" +
            " existing cases only read files, and it runs through the real entry point."
        Get-Verdicts $body @('scripts/tests/foo.tests.ps1') | Should -Be @(1, 1)
    }

    It "accepts prose instead of numbered answers in both scripts" {
        $body = "Closes #1`n## New tests`nfoo.tests.ps1 guards the refusal; dropping the call turns it red, the" +
            " existing cases only read files, and it runs through the real entry point."
        Get-Verdicts $body @('scripts/tests/foo.tests.ps1') | Should -Be @(0, 0)
    }

    It "gives the same verdict under a consumer policy: refuses the legacy heading and accepts New tests" {
        $consumer = Join-Path $TestDrive 'consumer-policy'
        [void](New-Item -ItemType Directory -Force (Join-Path $consumer '.anwisa'))
        @{
            gateSets = @{
                prGates = @('pr-body')
                prBody  = @{
                    verifyLine = $false
                    liveCheck  = @{ enabled = $false }
                }
            }
        } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $consumer '.anwisa/factory.json')
        Get-ConsumerPrBodyPolicy -RepoRoot $consumer | Should -Not -BeNullOrEmpty

        $legacy = [regex]::Unescape('\u041d\u043e\u0432\u044b\u0435 \u0442\u0435\u0441\u0442\u044b')
        $answers = 'foo.tests.ps1 guards the refusal; dropping the call turns it red, the existing cases only read files, and it runs through the real entry point.'
        Get-Verdicts "Closes #1`n## $legacy`n$answers" @('scripts/tests/foo.tests.ps1') -RepoRoot $consumer | Should -Be @(1, 1)
        Get-Verdicts "Closes #1`n## New tests`n$answers" @('scripts/tests/foo.tests.ps1') -RepoRoot $consumer | Should -Be @(0, 0)
    }
}
