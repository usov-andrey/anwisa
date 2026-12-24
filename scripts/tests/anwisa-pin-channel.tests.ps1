. "$PSScriptRoot\_harness.ps1"
$python = Get-Command python3 -CommandType Application -ErrorAction Stop | Select-Object -First 1
# Keep the fixture's own redirected log live while retaining the full failure
# transcript. Verbose unittest writes one line per case; buffering the entire
# suite hid progress long enough to trigger the worker's 15-minute hang rule.
$output = & $python.Source -u -B (Join-Path $PSScriptRoot 'fixtures/anwisa-template/test_pin_channel.py') $script:RepoRoot -v 2>&1 |
    ForEach-Object { Write-Host ([string]$_); $_ } | Out-String
Test-Case 'pin generation, supplier CI, migrations and rollback' ($LASTEXITCODE -eq 0) $output
Complete-Tests
