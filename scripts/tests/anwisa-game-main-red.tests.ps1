# Drive shared pin generation and the generated main-red workflow in each game shape.
# Its own file: with four game profiles the case pushed anwisa-pin-channel.tests.ps1
# past the parallel runner's 1800 s per-file cap (verify run 42253053855).
. "$PSScriptRoot\_harness.ps1"
$python = Get-Command python3 -CommandType Application -ErrorAction Stop | Select-Object -First 1
$output = & $python.Source -u -B (Join-Path $PSScriptRoot 'fixtures/anwisa-template/test_pin_channel.py') $script:RepoRoot -v `
    'PinChannel.test_game_main_red_through_generated_workflow' 2>&1 |
    ForEach-Object { Write-Host ([string]$_); $_ } | Out-String
Test-Case 'game main-red through the generated workflow, retry and flaky tasks' ($LASTEXITCODE -eq 0 -and $output -match '(?m)^Ran 1 test') $output
Complete-Tests
