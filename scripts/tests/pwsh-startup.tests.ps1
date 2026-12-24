# Real runtime/profile and rendered launch boundaries, with local process-failure fixtures.
. "$PSScriptRoot\_harness.ps1"
$python = Get-Command python3 -CommandType Application -ErrorAction Stop | Select-Object -First 1
$output = & $python.Source -B (Join-Path $PSScriptRoot 'fixtures/pwsh-startup/test_startup.py') $script:RepoRoot 2>&1 | Out-String
Test-Case 'torn startup profiles, rendered environment and bounded pre-script retries' ($LASTEXITCODE -eq 0) $output
Complete-Tests
