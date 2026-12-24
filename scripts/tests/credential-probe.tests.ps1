# Run the patched worker and real Claude adapter, replacing only the CLI transport.
. "$PSScriptRoot\_harness.ps1"
$python = Get-Command python3 -CommandType Application -ErrorAction Stop | Select-Object -First 1
$output = & $python.Source -B (Join-Path $PSScriptRoot 'fixtures/anwisa-template/test_credential_probe.py') $script:RepoRoot 2>&1 | Out-String
if ($env:SORTIE_CREDENTIAL_DIAGNOSTIC_WORKSPACE) { Write-Host $output }
Test-Case 'credential probe deadline, slot release, isolation and refusal reason' ($LASTEXITCODE -eq 0) $output
Complete-Tests
