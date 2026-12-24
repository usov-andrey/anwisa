# Pester regression for scripts/step-timeout-trace.ps1: both directions.
# A step killed by its limit (no exit file) names the timeout; an ordinary failure (exit file
# present) does not. Also pins verify.yml and verify-main.yml to the step-limit mechanism.

if ($PSVersionTable.PSVersion.Major -lt 7) {
    $pwsh7 = Get-Command pwsh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $pwsh7) {
        Write-Host "::error::pwsh (PowerShell 7) was not found on PATH."
        exit 1
    }
    $proc = Start-Process -FilePath $pwsh7.Source -ArgumentList @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $PSCommandPath) -NoNewWindow -PassThru -Wait
    exit $proc.ExitCode
}

if (-not $env:ANWISA_PESTER_SELFRUN) {
    . (Join-Path $PSScriptRoot "helpers\invoke-pester-selfrun.ps1")
    Invoke-PesterSelfRunOrExit -ScriptPath $PSCommandPath
}

Describe "step-timeout-trace.ps1" {

    BeforeAll {
        $script:ScriptsDir = Split-Path -Parent $PSScriptRoot
        $script:RepoRoot = Split-Path -Parent $script:ScriptsDir
        $script:Trace = Join-Path $script:ScriptsDir "step-timeout-trace.ps1"
        $script:Scratch = Join-Path ([System.IO.Path]::GetTempPath()) ("step-timeout-trace-" + [Guid]::NewGuid().ToString("N"))
        New-Item -ItemType Directory -Force -Path $script:Scratch | Out-Null
    }

    AfterAll {
        Remove-Item -Recurse -Force -LiteralPath $script:Scratch -ErrorAction SilentlyContinue
    }

    It "names the timeout and the duration when verify never wrote its exit code" {
        $out = (& $script:Trace -Name verify -ExitFile (Join-Path $script:Scratch "absent.exit") -StartEpoch 1000 -LimitMinutes 85 -NowEpoch (1000 + 85 * 60) 6>&1 | Out-String)
        $out | Should -Match 'timeout: verify hit timeout-minutes \(85 min\) after 85 min'
        $out | Should -Match '::error::'
    }

    It "does not claim a timeout for an ordinary failure" {
        $exit = Join-Path $script:Scratch "verify.exit"
        Set-Content -LiteralPath $exit -Value "1"
        $out = (& $script:Trace -Name verify -ExitFile $exit -StartEpoch 1000 -LimitMinutes 85 -NowEpoch (1000 + 12 * 60) 6>&1 | Out-String)
        $out | Should -Match 'not-timeout: verify ended with exit code 1 after 12 min'
        $out | Should -Not -Match 'hit timeout-minutes'
    }

    It "verify.yml and verify-main.yml bound the verify step below the job limit and call the trace" {
        $verify = Get-Content -LiteralPath (Join-Path $script:RepoRoot ".github/workflows/verify.yml") -Raw
        $verify | Should -Match 'timeout-minutes: 85'
        $verify | Should -Match 'step-timeout-trace\.ps1'
        $main = Get-Content -LiteralPath (Join-Path $script:RepoRoot ".github/workflows/verify-main.yml") -Raw
        # Read active step blocks, not comments or unrelated step/job limits.
        $prStep = [regex]::Match($verify, '(?ms)^      - name: verify\r?\n(?<step>.*?)(?=^      - name: |\z)').Groups['step'].Value
        $mainStep = [regex]::Match($main, '(?ms)^      - name: verify\r?\n(?<step>.*?)(?=^      - name: |\z)').Groups['step'].Value
        $prLimit = [int][regex]::Match($prStep, '(?m)^        timeout-minutes: (\d+)').Groups[1].Value
        $mainLimit = [int][regex]::Match($mainStep, '(?m)^        timeout-minutes: (\d+)').Groups[1].Value
        # Issue 3947: healthy tests exceeded main's former 60-minute step cap.
        $prLimit | Should -BeGreaterThan 0
        $mainLimit | Should -BeGreaterOrEqual $prLimit
        $main | Should -Match "did not finish within its $mainLimit-min step limit"
    }

    It "verify-daily.yml and pr-gates.yml light-gates bound their step below the job limit and call the trace" {
        $daily = Get-Content -LiteralPath (Join-Path $script:RepoRoot ".github/workflows/verify-daily.yml") -Raw
        $daily | Should -Match 'timeout-minutes: 115'
        # One trace call per lane job, each named by its shard (issue 4058).
        $daily | Should -Match 'step-timeout-trace\.ps1 -Name "verify-daily \(\$\{\{ matrix\.shard \}\}/\d+\)"'
        $daily | Should -Match 'step-timeout-trace\.ps1 -Name "verify-daily-template \(\$\{\{ matrix\.shard \}\}/\d+\)"'
        $gates = Get-Content -LiteralPath (Join-Path $script:RepoRoot ".github/workflows/pr-gates.yml") -Raw
        $gates | Should -Match 'timeout-minutes: 18'
        $gates | Should -Match 'step-timeout-trace\.ps1 -Name light-gates'
    }
}
