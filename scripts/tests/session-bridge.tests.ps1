. "$PSScriptRoot\_harness.ps1"
$python = Get-Command python3 -CommandType Application -ErrorAction Stop | Select-Object -First 1
# One run of the whole fixture, so a test class added later cannot be left out.
$output = & $python.Source -B (Join-Path $PSScriptRoot 'fixtures/session-bridge/test_bridge.py') 2>&1 | Out-String
Test-Case 'session bridge: two machines exchange messages, only the owner and administrator bots are trusted, setup keeps other hooks' ($LASTEXITCODE -eq 0) $output
Complete-Tests
