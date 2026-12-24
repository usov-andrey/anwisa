# Installed scripts/anwisa/mac/trust-report.py on authored gh answers and synthetic profile events, with and without an external profile.
. "$PSScriptRoot\_harness.ps1"
$python = Get-Command python3 -CommandType Application -ErrorAction Stop | Select-Object -First 1
$output = & $python.Source -B (Join-Path $PSScriptRoot 'fixtures/trust-report/test_trust_report.py') $script:RepoRoot 2>&1 | Out-String
Test-Case 'trust numbers: labelled regressions, owner share, red form at review time, an external profile count per merged issue, none without it' ($LASTEXITCODE -eq 0) $output
Complete-Tests
