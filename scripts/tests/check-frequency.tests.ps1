# Regression tests for the check-frequency ladder (the shared tests that cover the library
# itself, moved up). The shared tests that drive its own run-tests.ps1 / verify.ps1 wiring
# stay in the game, with the adapter.

. "$PSScriptRoot\_harness.ps1"
. (Join-Path $script:RepoRoot "scripts\lib\check-frequency.ps1")

function Set-LevelEnv([string]$Event, [string]$Level = '') {
    [Environment]::SetEnvironmentVariable('GITHUB_EVENT_NAME', $Event)
    [Environment]::SetEnvironmentVariable('ANWISA_VERIFY_LEVEL', $Level)
}

Write-Case "level is derived from the event; a local run is release"
$savedEvent = $env:GITHUB_EVENT_NAME; $savedLevel = $env:ANWISA_VERIFY_LEVEL
try {
    Set-LevelEnv 'pull_request'; Test-Case "pull_request -> pr" ((Get-VerifyLevel) -eq 'pr')
    Set-LevelEnv 'push'; Test-Case "push -> main" ((Get-VerifyLevel) -eq 'main')
    Set-LevelEnv 'schedule'; Test-Case "schedule -> nightly" ((Get-VerifyLevel) -eq 'nightly')
    Set-LevelEnv ''; Test-Case "local -> release" ((Get-VerifyLevel) -eq 'release')
    Set-LevelEnv 'pull_request' 'weekly'; Test-Case "explicit ANWISA_VERIFY_LEVEL wins" ((Get-VerifyLevel) -eq 'weekly')
    Set-LevelEnv 'pull_request' 'every-pr'; Test-Case "every-pr is an alias of pr" ((Get-VerifyLevel) -eq 'pr')
    Set-LevelEnv 'pull_request' 'bogus'; Test-Case "unknown level fails closed to release" ((Get-VerifyLevel) -eq 'release')
}
finally { Set-LevelEnv $savedEvent $savedLevel }

Write-Case "Test-CheckDue honours the class ladder"
$table = @{
    'a-main'    = @{ class = 'main'; rationale = 'r' }
    'a-nightly' = @{ class = 'nightly'; rationale = 'r' }
    'a-weekly'  = @{ class = 'weekly'; rationale = 'r' }
}
Test-Case "unlisted check is always due" (Test-CheckDue -Name 'other' -Table $table -Level 'pr')
Test-Case "main class: skipped on pr" (-not (Test-CheckDue -Name 'a-main' -Table $table -Level 'pr'))
Test-Case "main class: due on main" (Test-CheckDue -Name 'a-main' -Table $table -Level 'main')
Test-Case "nightly class: skipped on main" (-not (Test-CheckDue -Name 'a-nightly' -Table $table -Level 'main'))
Test-Case "nightly class: due on nightly" (Test-CheckDue -Name 'a-nightly' -Table $table -Level 'nightly')
Test-Case "weekly class: skipped on nightly" (-not (Test-CheckDue -Name 'a-weekly' -Table $table -Level 'nightly'))
Test-Case "weekly class: due on release" (Test-CheckDue -Name 'a-weekly' -Table $table -Level 'release')
Test-Case "skip line carries the fixed wording and the check name" ((Get-SkipLine -Name 'a-main' -Table $table -Level 'pr') -like 'skipped by frequency class: a-main*')

Write-Case "the exact call shape callers use (no -Level, level from the event)"
$stepTable = @{ 'a-step' = @{ class = 'main'; rationale = 'r' } }
try {
    Set-LevelEnv 'pull_request'
    Test-Case "step on a PR is not due" (-not (Test-CheckDue -Name 'a-step' -Table $stepTable))
    Test-Case "step skip line names the step" ((Get-SkipLine -Name 'a-step' -Table $stepTable) -like 'skipped by frequency class: a-step*')
    Test-Case "unlisted step is due on a PR" (Test-CheckDue -Name 'other-step' -Table $stepTable)
    Set-LevelEnv 'push'
    Test-Case "step on main is due" (Test-CheckDue -Name 'a-step' -Table $stepTable)
}
finally { Set-LevelEnv $savedEvent $savedLevel }

Write-Case "the settings file is strict"
$dir = Join-Path ([IO.Path]::GetTempPath()) ("check-frequency-" + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $dir | Out-Null
try {
    $bad = Join-Path $dir 'bad-class.json'
    Set-Content -LiteralPath $bad -Value '{"checks":{"x":{"class":"sometimes","rationale":"r"}}}'
    $threw = $false; try { Get-CheckFrequencyTable -Path $bad | Out-Null } catch { $threw = $true }
    Test-Case "unknown class throws" $threw
    $norat = Join-Path $dir 'no-rationale.json'
    Set-Content -LiteralPath $norat -Value '{"checks":{"x":{"class":"nightly"}}}'
    $threw = $false; try { Get-CheckFrequencyTable -Path $norat | Out-Null } catch { $threw = $true }
    Test-Case "lowering without a rationale throws" $threw
    $good = Join-Path $dir 'good.json'
    Set-Content -LiteralPath $good -Value '{"checks":{"x":{"class":"main","rationale":"r"},"y":{"class":"every-pr"}}}'
    $t = Get-CheckFrequencyTable -Path $good
    Test-Case "valid file parses to the table" ($t.Count -eq 2 -and $t['x'].class -eq 'main' -and $t['y'].class -eq 'every-pr')
    $missing = Get-CheckFrequencyTable -Path (Join-Path $dir 'absent.json')
    Test-Case "missing file yields an empty table (every check runs)" ($missing.Count -eq 0)
}
finally { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue }

Complete-Tests
