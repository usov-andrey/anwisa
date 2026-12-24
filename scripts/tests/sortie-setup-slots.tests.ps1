# Real setup exit, admission, dispatch and event-loop wake-up boundaries.
. "$PSScriptRoot\_harness.ps1"
$python = Get-Command python3 -CommandType Application -ErrorAction Stop | Select-Object -First 1
$output = & $python.Source -B (Join-Path $PSScriptRoot 'fixtures/anwisa-template/test_setup_slots.py') $script:RepoRoot 2>&1 | Out-String
Test-Case 'deferred reviews release slots for admitted work' ($LASTEXITCODE -eq 0) $output
Complete-Tests
