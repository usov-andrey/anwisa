# The real rendered watchdog and check entry points after hourly delivery retirement.
. "$PSScriptRoot/_harness.ps1"
$python = Get-Command python3 -CommandType Application -ErrorAction Stop | Select-Object -First 1
$output = & $python.Source -B (Join-Path $PSScriptRoot 'fixtures/anwisa-template/test_update_switch.py') $script:RepoRoot 2>&1 | Out-String
Test-Case 'three rendered profiles ignore stale hourly pin delivery and review state' ($LASTEXITCODE -eq 0) $output
Complete-Tests
