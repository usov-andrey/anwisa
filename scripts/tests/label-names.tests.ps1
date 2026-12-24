if ($PSVersionTable.PSVersion.Major -lt 7) {
    $pwsh7 = Get-Command pwsh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $pwsh7) { Write-Host "::error::pwsh (PowerShell 7) was not found on PATH." -ForegroundColor Red; exit 1 }
    $proc = Start-Process -FilePath $pwsh7.Source -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $PSCommandPath) -NoNewWindow -PassThru -Wait
    exit $proc.ExitCode
}

if (-not $env:ANWISA_PESTER_SELFRUN) {
    . (Join-Path $PSScriptRoot "helpers\invoke-pester-selfrun.ps1")
    Invoke-PesterSelfRunOrExit -ScriptPath $PSCommandPath
}

# 3.1 label rename, release A: one map, both names read, the old name written.

Describe '3.1 label rename map' {
    BeforeAll {
        $script:Root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
        . (Join-Path $script:Root 'scripts\lib\gh.ps1')
        . (Join-Path $script:Root 'scripts\lib\label-names.ps1')
        . (Join-Path $script:Root 'scripts\lib\queue-eligibility.ps1')
        $script:Map = Get-Content -LiteralPath (Join-Path $script:Root 'scripts/anwisa/mac/label-names.json') -Raw | ConvertFrom-Json
    }

    It 'maps the nine labels of the plan both ways' {
        $expected = [ordered]@{
            'anwisa:sortie' = 'anwisa:active'; 'anwisa:sortie-review' = 'anwisa:review'
            'anwisa:sortie-done' = 'anwisa:done'; 'anwisa:sortie-stuck' = 'anwisa:stuck'
            'probe:sortie' = 'probe:anwisa'; 'probe:sortie-review' = 'probe:anwisa-review'
            'probe:sortie-done' = 'probe:anwisa-done'; 'probe:sortie-stuck' = 'probe:anwisa-stuck'
            'sortie:review' = 'anwisa:review-request'
        }
        $script:Map.default | Should -Be 'legacy'
        @($script:Map.labels).Count | Should -Be $expected.Count
        foreach ($legacy in $expected.Keys) {
            Get-AnwisaLabelCounterpart -Name $legacy | Should -Be $expected[$legacy]
            Get-AnwisaLabelCounterpart -Name $expected[$legacy] | Should -Be $legacy
        }
        Get-AnwisaLabelCounterpart -Name 'anwisa:stage-review' | Should -BeNullOrEmpty
    }

    It 'the label dictionary names the same replacement for each legacy entry' {
        $dictionary = Get-Content -LiteralPath (Join-Path $script:Root 'scripts/label-dictionary.json') -Raw | ConvertFrom-Json
        $renamed = @($dictionary.labels | Where-Object { $_.PSObject.Properties['renameTo'] })
        $renamed.label | Should -Be @('anwisa:sortie', 'probe:sortie', 'probe:sortie-review', 'probe:sortie-done')
        foreach ($entry in $renamed) { $entry.renameTo | Should -Be (Get-AnwisaLabelCounterpart -Name $entry.label) }
    }

    It 'holds an issue carrying a renamed probe label out of the queue: <Label>' -TestCases @(
        @{ Label = 'probe:sortie' }, @{ Label = 'probe:anwisa' }, @{ Label = 'probe:anwisa-review' }, @{ Label = 'probe:anwisa-done' }
    ) {
        param($Label)
        $issues = @(
            [pscustomobject]@{ number = 1; title = 'probe'; labels = @(@{ name = 'status:next' }, @{ name = $Label }) }
            [pscustomobject]@{ number = 2; title = 'free'; labels = @(@{ name = 'status:next' }) }
        )
        @(Get-EligibleQueueIssues $issues).Number | Should -Be @(2)
    }

    It 'writes the configured name unless the repository has only its counterpart' -TestCases @(
        @{ Present = @('anwisa:sortie'); Name = 'anwisa:sortie'; Expected = 'anwisa:sortie' }
        @{ Present = @('Anwisa:Active'); Name = 'anwisa:sortie'; Expected = 'anwisa:active' }
        @{ Present = @('anwisa:sortie', 'anwisa:active'); Name = 'anwisa:active'; Expected = 'anwisa:active' }
        @{ Present = @(); Name = 'anwisa:sortie'; Expected = 'anwisa:sortie' }
    ) {
        param($Present, $Name, $Expected)
        Mock Invoke-Gh { [pscustomobject]@{ ExitCode = 0; Output = ($Present -join "`n"); StdErr = '' } }
        Resolve-AnwisaWriteLabel -GhExe 'gh' -Repo 'o/r' -Name $Name | Should -Be $Expected
    }

    It 'reads no labels for a name outside the map' {
        Mock Invoke-Gh { throw 'no call expected' }
        Resolve-AnwisaWriteLabel -GhExe 'gh' -Repo 'o/r' -Name 'mac:sortie' | Should -Be 'mac:sortie'
    }
}
