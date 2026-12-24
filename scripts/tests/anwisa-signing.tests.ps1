# Portable signing/wiring contracts; opt-in native mode rebuilds the real pinned Sortie twice.
. "$PSScriptRoot\_harness.ps1"
$python = Get-Command python3 -CommandType Application -ErrorAction Stop | Select-Object -First 1
$output = & $python.Source -B (Join-Path $PSScriptRoot 'fixtures/anwisa-template/test_sortie_signing.py') $script:RepoRoot 2>&1 | Out-String
$result = $LASTEXITCODE
if ($env:SORTIE_SIGNING_NATIVE -eq '1') { Write-Host $output }
Test-Case 'persistent Sortie signing, cache, rollback, install and health entry points' ($result -eq 0) $output
Complete-Tests
