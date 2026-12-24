# Pester regression for scripts/lib/legacy-env.ps1 (plan 3.1, O6): variables renamed to
# the ANWISA_ prefix are still read under their pre-3.1 names during the transition, the new
# name wins, and setting or clearing a variable covers both names. The last cases drive the
# real readers (run-tests.ps1 as a child process, host-test-semaphore.ps1 in-process) with only
# the old name set, so a reader that bypasses the library goes red here.
if (-not $env:ANWISA_PESTER_SELFRUN) {
    . (Join-Path $PSScriptRoot 'helpers\invoke-pester-selfrun.ps1')
    Invoke-PesterSelfRunOrExit -ScriptPath $PSCommandPath
}

Describe 'legacy-env.ps1' {
    BeforeAll {
        . (Join-Path (Split-Path -Parent $PSScriptRoot) 'lib/legacy-env.ps1')
        $script:Names = @('ANWISA_VERIFY_ONLY_FILES', 'RFG_VERIFY_ONLY_FILES', 'ANWISA_PESTER_SELFRUN_PROBE',
            'RFG_PESTER_SELFRUN_PROBE', 'ANWISA_HOST_SLOT_DIR', 'RFG_HOST_SLOT_DIR')
        $script:Saved = @{}
        foreach ($n in $script:Names) { $script:Saved[$n] = [Environment]::GetEnvironmentVariable($n) }
    }

    BeforeEach {
        foreach ($n in $script:Names) { [Environment]::SetEnvironmentVariable($n, $null) }
    }

    AfterAll {
        foreach ($n in $script:Names) { [Environment]::SetEnvironmentVariable($n, $script:Saved[$n]) }
    }

    It 'reads the ANWISA_ name' {
        $env:ANWISA_VERIFY_ONLY_FILES = 'new.tests.ps1'
        Get-AnwisaEnv -Name 'ANWISA_VERIFY_ONLY_FILES' | Should -Be 'new.tests.ps1'
    }

    It 'falls back to the pre-3.1 name when the ANWISA_ name is unset' {
        $env:RFG_VERIFY_ONLY_FILES = 'old.tests.ps1'
        Get-AnwisaEnv -Name 'ANWISA_VERIFY_ONLY_FILES' | Should -Be 'old.tests.ps1'
    }

    It 'prefers the ANWISA_ name when both are set' {
        $env:ANWISA_VERIFY_ONLY_FILES = 'new.tests.ps1'
        $env:RFG_VERIFY_ONLY_FILES = 'old.tests.ps1'
        Get-AnwisaEnv -Name 'ANWISA_VERIFY_ONLY_FILES' | Should -Be 'new.tests.ps1'
    }

    It 'returns null when neither name is set' {
        Get-AnwisaEnv -Name 'ANWISA_VERIFY_ONLY_FILES' | Should -BeNullOrEmpty
    }

    It 'does not fall back for a variable outside the transition list' {
        $env:RFG_PESTER_SELFRUN_PROBE = '1'
        Get-AnwisaLegacyEnvName -Name 'ANWISA_PESTER_SELFRUN_PROBE' | Should -BeNullOrEmpty
        Get-AnwisaEnv -Name 'ANWISA_PESTER_SELFRUN_PROBE' | Should -BeNullOrEmpty
    }

    It 'refuses a name without the ANWISA_ prefix' {
        { Get-AnwisaEnv -Name 'VERIFY_ONLY_FILES' } | Should -Throw '*not an ANWISA_ variable name*'
    }

    It 'clears both names' {
        $env:ANWISA_VERIFY_ONLY_FILES = 'new.tests.ps1'
        $env:RFG_VERIFY_ONLY_FILES = 'old.tests.ps1'
        Clear-AnwisaEnv -Name 'ANWISA_VERIFY_ONLY_FILES'
        [Environment]::GetEnvironmentVariable('ANWISA_VERIFY_ONLY_FILES') | Should -BeNullOrEmpty
        [Environment]::GetEnvironmentVariable('RFG_VERIFY_ONLY_FILES') | Should -BeNullOrEmpty
    }

    It 'sets both names for a child that may still read the pre-3.1 one' {
        Set-AnwisaEnv -Name 'ANWISA_VERIFY_ONLY_FILES' -Value 'both.tests.ps1'
        [Environment]::GetEnvironmentVariable('ANWISA_VERIFY_ONLY_FILES') | Should -Be 'both.tests.ps1'
        [Environment]::GetEnvironmentVariable('RFG_VERIFY_ONLY_FILES') | Should -Be 'both.tests.ps1'
    }

    It 'sets only the ANWISA_ name for a variable outside the transition list' {
        Set-AnwisaEnv -Name 'ANWISA_PESTER_SELFRUN_PROBE' -Value '1'
        [Environment]::GetEnvironmentVariable('ANWISA_PESTER_SELFRUN_PROBE') | Should -Be '1'
        [Environment]::GetEnvironmentVariable('RFG_PESTER_SELFRUN_PROBE') | Should -BeNullOrEmpty
    }

    It 'run-tests.ps1 takes its selection from the pre-3.1 name' {
        # A selected file that does not exist is a hard failure that names it, so the message
        # proves the runner read the old name. The -TestsRoot with one trivial file keeps a runner
        # that ignores the selection from running the real suite.
        $missing = 'legacy-env-probe-' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.tests.ps1'
        $probeRoot = Join-Path $TestDrive 'one-test'
        New-Item -ItemType Directory -Path $probeRoot -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $probeRoot 'present.tests.ps1') -Value 'exit 0' -Encoding UTF8
        $env:RFG_VERIFY_ONLY_FILES = $missing
        $runTests = Join-Path $PSScriptRoot 'run-tests.ps1'
        $psExe = (Get-Process -Id $PID).Path
        $output = & $psExe -NoProfile -File $runTests -TestsRoot $probeRoot 2>&1 | Out-String
        $LASTEXITCODE | Should -Not -Be 0
        $output | Should -Match ([regex]::Escape($missing))
    }

    It 'host-test-semaphore.ps1 takes its slot directory from the pre-3.1 name' {
        . (Join-Path (Split-Path -Parent $PSScriptRoot) 'lib/host-test-semaphore.ps1')
        $env:RFG_HOST_SLOT_DIR = Join-Path $TestDrive 'old-slots'
        Get-LocalHostSlotDir | Should -Be (Join-Path $TestDrive 'old-slots')
    }
}
