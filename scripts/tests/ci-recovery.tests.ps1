# Exercise the rendered watchdog command against a local GitHub API fixture.
. "$PSScriptRoot\_harness.ps1"
$python = Get-Command python3 -CommandType Application -ErrorAction Stop | Select-Object -First 1
$output = & $python.Source -B (Join-Path $PSScriptRoot 'fixtures/ci-recovery/test_recovery.py') $script:RepoRoot 2>&1 | Out-String
Test-Case 'cancelled required workflows recover once for cancelled checks and failed verify verdicts, with eligibility guards' ($LASTEXITCODE -eq 0) $output
Complete-Tests
