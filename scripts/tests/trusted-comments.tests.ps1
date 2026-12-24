# Both discussion and evidence modes through the rendered public shell entry point.
. "$PSScriptRoot\_harness.ps1"
$python = Get-Command python3 -CommandType Application -ErrorAction Stop | Select-Object -First 1
$output = & $python.Source -B (Join-Path $PSScriptRoot 'fixtures/trusted-comments/test_evidence.py') $script:RepoRoot 2>&1 | Out-String
Test-Case 'trusted discussion and structured bot evidence stay separate and fail closed' ($LASTEXITCODE -eq 0) $output
Complete-Tests
