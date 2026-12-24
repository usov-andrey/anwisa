# Pester regression for model class -> exact id and model-mismatch detection.

if ($PSVersionTable.PSVersion.Major -lt 7) {
    $pwsh7 = Get-Command pwsh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $pwsh7) {
        Write-Host "::error::pwsh (PowerShell 7) was not found on PATH - scripts/lib/model-resolve.ps1 requires it." -ForegroundColor Red
        exit 1
    }
    $proc = Start-Process -FilePath $pwsh7.Source -ArgumentList @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $PSCommandPath) -NoNewWindow -PassThru -Wait
    exit $proc.ExitCode
}

if (-not $env:ANWISA_PESTER_SELFRUN) {
    . (Join-Path $PSScriptRoot "helpers\invoke-pester-selfrun.ps1")
    Invoke-PesterSelfRunOrExit -ScriptPath $PSCommandPath
}

Describe "model class -> exact id" {
    BeforeAll {
        $scripts = Split-Path -Parent $PSScriptRoot
        . (Join-Path $scripts "lib\model-resolve.ps1")
        $script:Gates = Join-Path $scripts "gates.json"
    }

    It "resolves a class to the exact id in gates.json models" {
        $real = (Get-Content -Raw $script:Gates | ConvertFrom-Json).models
        Resolve-ModelId -Model 'opus' | Should -Be ([string]$real.opus)
        Resolve-ModelId -Model 'Sonnet' | Should -Be ([string]$real.sonnet)
        Resolve-ModelId -Model 'opus' -Table @{ opus = 'claude-opus-9' } | Should -Be 'claude-opus-9'
    }

    It "passes an exact id through and rejects a short or unknown alias" {
        Resolve-ModelId -Model 'claude-opus-5-5' | Should -Be 'claude-opus-5-5'
        { Resolve-ModelId -Model 'haiku' } | Should -Throw '*neither a class*'
        { Resolve-ModelId -Model 'opus' -Table @{ opus = 'opus' } } | Should -Throw '*not an exact model id*'
    }

    It "the models table itself holds only exact ids" {
        $t = Get-ModelTable -GatesPath $script:Gates
        foreach ($k in @($t.Keys | Where-Object { -not $_.StartsWith('_') })) { Test-ExactModelId $t[$k] | Should -BeTrue }
    }

    Context "model-mismatch" {
        It "claude-opus-5 does not match a set claude-opus-5-5" {
            Test-ModelMatches -Expected 'claude-opus-5-5' -Actual 'claude-opus-5' | Should -BeFalse
            Test-ModelMatches -Expected 'claude-opus-5-5' -Actual 'claude-opus-5-5' | Should -BeTrue
            Test-ModelMatches -Expected 'claude-opus-5-5' -Actual 'claude-opus-5-5[1m]' | Should -BeTrue
            Test-ModelMatches -Expected 'claude-opus-5-5' -Actual 'claude-opus-5-5-20260901' | Should -BeTrue
        }

        It "reads the actual model from the log (init line, else modelUsage)" {
            $log = Join-Path $TestDrive 'a.log'
            Set-Content -LiteralPath $log -Value @('{"type":"system","subtype":"init","model":"claude-opus-5","session_id":"s"}', '{"type":"result","modelUsage":{"claude-opus-5":{}}}')
            Get-ClaudeActualModel -LogPath $log | Should -Be 'claude-opus-5'
            $log2 = Join-Path $TestDrive 'b.log'
            Set-Content -LiteralPath $log2 -Value @('{"type":"result","modelUsage":{"claude-sonnet-5-5":{}}}')
            Get-ClaudeActualModel -LogPath $log2 | Should -Be 'claude-sonnet-5-5'
            Get-ClaudeActualModel -LogPath (Join-Path $TestDrive 'none.log') | Should -BeNullOrEmpty
        }
    }
}
