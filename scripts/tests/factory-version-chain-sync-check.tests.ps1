# Pester regression for scripts/factory-version-chain-sync-check.ps1.
if (-not $env:ANWISA_PESTER_SELFRUN) {
    . (Join-Path $PSScriptRoot 'helpers\invoke-pester-selfrun.ps1')
    Invoke-PesterSelfRunOrExit -ScriptPath $PSCommandPath
}

Describe 'factory-version-chain-sync-check.ps1' {
    BeforeAll {
        $script:CheckScript = Join-Path (Split-Path -Parent $PSScriptRoot) 'factory-version-chain-sync-check.ps1'
        . $script:CheckScript
        $script:FixtureRoot = Join-Path $TestDrive 'factory-version-chain-sync'

        $script:FactoryContent = @'
# Factory Architecture - Compatibility Entry

**Status:** compatibility path.

---

## Version chain (short)

```text
NOW: split / stabilize + restore hard context budget
v1.7 Native Autonomy: #305 benchmark, #306 thin semantic contracts
v2.0 Durable Multi-Runtime Factory: #320 forced provider-withdrawal / fresh reconstruction proof
```

Not a mandatory ladder - #305 and real evidence decide which layers are needed.

`../ARCHITECTURE.md`'s model, short: Git/GitHub/CI state, historical detail elsewhere.
'@

        $script:ChainContent = @'
# Factory version chain (short)

Dispatcher's copy of factory.md's "Version chain (short)" section; kept in sync via
scripts/factory-version-chain-sync-check.ps1.

```text
NOW: split / stabilize + restore hard context budget
v1.7 Native Autonomy: #305 benchmark, #306 thin semantic contracts
v2.0 Durable Multi-Runtime Factory: #320 forced provider-withdrawal / fresh reconstruction proof
```

Not a mandatory ladder - #305 and real evidence decide which layers are needed.
'@
    }

    BeforeEach {
        if (Test-Path -LiteralPath $script:FixtureRoot) {
            Remove-Item -LiteralPath $script:FixtureRoot -Recurse -Force
        }
        New-Item -ItemType Directory -Path (Join-Path $script:FixtureRoot 'docs') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $script:FixtureRoot 'docs/factory.md') -Value $script:FactoryContent -Encoding UTF8
        Set-Content -LiteralPath (Join-Path $script:FixtureRoot 'docs/factory-version-chain.md') -Value $script:ChainContent -Encoding UTF8
    }

    It 'passes when the version-chain payload matches in both files' {
        Invoke-FactoryVersionChainSyncCheckMain -RepoRoot $script:FixtureRoot -FactoryPath 'docs/factory.md' -ChainPath 'docs/factory-version-chain.md' | Should -Be 0
    }

    It 'fails and names both sides when the code block in docs/factory.md is edited without the copy' {
        $factoryPath = Join-Path $script:FixtureRoot 'docs/factory.md'
        (Get-Content -LiteralPath $factoryPath -Raw) -replace 'v2\.0 Durable Multi-Runtime Factory.*', 'v2.0 Durable Multi-Runtime Factory: #999 a new milestone' |
            Set-Content -LiteralPath $factoryPath -Encoding UTF8

        $output = & { Invoke-FactoryVersionChainSyncCheckMain -RepoRoot $script:FixtureRoot -FactoryPath 'docs/factory.md' -ChainPath 'docs/factory-version-chain.md' } 6>&1 | Out-String
        $exitCode = Invoke-FactoryVersionChainSyncCheckMain -RepoRoot $script:FixtureRoot -FactoryPath 'docs/factory.md' -ChainPath 'docs/factory-version-chain.md'

        $exitCode | Should -Be 1
        $output | Should -Match 'FACTORY VERSION-CHAIN SYNC CHECK FAILED:'
        $output | Should -Match 'docs/factory\.md:\d+ version-chain code block does not match docs/factory-version-chain\.md:\d+'
    }

    It 'fails when the copy in docs/factory-version-chain.md is edited without docs/factory.md' {
        $chainPath = Join-Path $script:FixtureRoot 'docs/factory-version-chain.md'
        (Get-Content -LiteralPath $chainPath -Raw) -replace 'Not a mandatory ladder.*', 'Not a mandatory ladder at all, ever.' |
            Set-Content -LiteralPath $chainPath -Encoding UTF8

        $exitCode = Invoke-FactoryVersionChainSyncCheckMain -RepoRoot $script:FixtureRoot -FactoryPath 'docs/factory.md' -ChainPath 'docs/factory-version-chain.md'

        $exitCode | Should -Be 1
    }

    It 'fails closed when docs/factory-version-chain.md is missing' {
        Remove-Item -LiteralPath (Join-Path $script:FixtureRoot 'docs/factory-version-chain.md')

        Invoke-FactoryVersionChainSyncCheckMain -RepoRoot $script:FixtureRoot -FactoryPath 'docs/factory.md' -ChainPath 'docs/factory-version-chain.md' | Should -Be 2
    }

    It 'fails closed when docs/factory.md has no "Version chain (short)" heading' {
        $factoryPath = Join-Path $script:FixtureRoot 'docs/factory.md'
        Set-Content -LiteralPath $factoryPath -Value "# Factory Architecture`n`nNo version chain here." -Encoding UTF8

        Invoke-FactoryVersionChainSyncCheckMain -RepoRoot $script:FixtureRoot -FactoryPath 'docs/factory.md' -ChainPath 'docs/factory-version-chain.md' | Should -Be 2
    }

    It 'passes against the real repository copies' {
        $repoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
        Invoke-FactoryVersionChainSyncCheckMain -RepoRoot $repoRoot -FactoryPath 'docs/factory.md' -ChainPath 'docs/factory-version-chain.md' | Should -Be 0
    }
}
