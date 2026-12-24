# Pester regression for scripts/anwisa-checkout.ps1 (ADR-012): directory choice,
# cache reuse and the "no network / no pin" errors. The "anwisa" remote is a local git repository,
# so no network call is made.
if ($PSVersionTable.PSVersion.Major -lt 7) {
    $pwsh7 = Get-Command pwsh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $pwsh7) {
        Write-Host "::error::pwsh (PowerShell 7) was not found on PATH - scripts/anwisa-checkout.ps1 requires it." -ForegroundColor Red
        exit 1
    }
    $proc = Start-Process -FilePath $pwsh7.Source -ArgumentList @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $PSCommandPath) -NoNewWindow -PassThru -Wait
    exit $proc.ExitCode
}

if (-not $env:ANWISA_PESTER_SELFRUN) {
    . (Join-Path $PSScriptRoot "helpers\invoke-pester-selfrun.ps1")
    Invoke-PesterSelfRunOrExit -ScriptPath $PSCommandPath
}

Describe "anwisa-checkout.ps1" {

    BeforeAll {
        $script:Script = Join-Path (Split-Path -Parent $PSScriptRoot) "anwisa-checkout.ps1"
        . $script:Script

        $base = Join-Path ([IO.Path]::GetTempPath()) ("anwisa-checkout-test-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
        $script:Base = $base
        $script:Source = Join-Path $base 'source'
        $script:Game = Join-Path $base 'game'
        New-Item -ItemType Directory -Force -Path (Join-Path $script:Source 'scripts/lib') | Out-Null
        New-Item -ItemType Directory -Force -Path (Join-Path $script:Game '.anwisa') | Out-Null
        Set-Content -LiteralPath (Join-Path $script:Source 'scripts/lib/platform.ps1') -Value '# lib'
        & git -C $script:Source init --quiet
        & git -C $script:Source add -A
        & git -C $script:Source -c user.name=t -c user.email=t@example.com commit --quiet -m init
        $script:Pin = (& git -C $script:Source rev-parse HEAD).Trim()
        $json = @{ pin = $script:Pin; anwisaRepo = $script:Source; mainCheck = 'verify-main.yml' } | ConvertTo-Json
        Set-Content -LiteralPath (Join-Path $script:Game '.anwisa/factory.json') -Value $json
    }

    AfterAll {
        if ($script:Base -and (Test-Path -LiteralPath $script:Base)) {
            Get-ChildItem -LiteralPath $script:Base -Recurse -Force | ForEach-Object { if (-not $_.PSIsContainer) { $_.Attributes = 'Normal' } }
            Remove-Item -LiteralPath $script:Base -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It "keys the directory by the first 12 characters of the pin under .anwisa/checkout" {
        $dir = Get-AnwisaCheckoutDir -RepoRoot $script:Game -Pin $script:Pin
        $dir | Should -Be (Join-Path (Join-Path (Join-Path $script:Game '.anwisa') 'checkout') $script:Pin.Substring(0, 12))
    }

    It "refuses a pin that is not a sha" {
        { Get-AnwisaCheckoutDir -RepoRoot $script:Game -Pin 'main' } | Should -Throw '*not a commit sha*'
    }

    It "materialises the pin once and reuses the cache" {
        $dir = Resolve-AnwisaRoot -RepoRoot $script:Game
        Test-Path -LiteralPath (Join-Path $dir 'scripts/lib/platform.ps1') | Should -BeTrue
        Set-Content -LiteralPath (Join-Path $dir 'marker.txt') -Value 'x'
        $again = Resolve-AnwisaRoot -RepoRoot $script:Game
        $again | Should -Be $dir
        Test-Path -LiteralPath (Join-Path $dir 'marker.txt') | Should -BeTrue
    }

    It "rebuilds a directory that is not a checkout of the pin" {
        $dir = Get-AnwisaCheckoutDir -RepoRoot $script:Game -Pin $script:Pin
        Get-ChildItem -LiteralPath $dir -Force | Where-Object Name -eq '.git' | ForEach-Object { Remove-Item -LiteralPath $_.FullName -Recurse -Force }
        Resolve-AnwisaRoot -RepoRoot $script:Game | Should -Be $dir
        Test-AnwisaCheckoutAtPin -Dir $dir -Pin $script:Pin | Should -BeTrue
    }

    It "fails with a message, not an empty path, when the source is unreachable and no cache exists" {
        $other = Join-Path $script:Base 'game2'
        New-Item -ItemType Directory -Force -Path (Join-Path $other '.anwisa') | Out-Null
        $missing = Join-Path $script:Base 'nowhere'
        { Resolve-AnwisaRoot -RepoRoot $other -Pin $script:Pin -AnwisaRepo $missing } | Should -Throw '*cannot clone*'
        Test-Path -LiteralPath (Get-AnwisaCheckoutDir -RepoRoot $other -Pin $script:Pin) | Should -BeFalse
    }

    It "fails when factory.json is absent or has no pin" {
        $empty = Join-Path $script:Base 'game3'
        New-Item -ItemType Directory -Force -Path $empty | Out-Null
        { Resolve-AnwisaRoot -RepoRoot $empty } | Should -Throw '*no .anwisa/factory.json*'
        New-Item -ItemType Directory -Force -Path (Join-Path $empty '.anwisa') | Out-Null
        Set-Content -LiteralPath (Join-Path $empty '.anwisa/factory.json') -Value '{ "mainCheck": "verify-main.yml" }'
        { Resolve-AnwisaRoot -RepoRoot $empty } | Should -Throw "*no 'pin'*"
    }

    It "turns owner/repo into a GitHub URL and leaves a path alone" {
        Get-AnwisaCloneUrl -AnwisaRepo 'usov-andrey/anwisa' | Should -Be 'https://github.com/usov-andrey/anwisa.git'
        Get-AnwisaCloneUrl -AnwisaRepo $script:Source | Should -Be $script:Source
    }
}
