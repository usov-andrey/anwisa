# anwisa-template runs Sortie's Go tests only for a PR that can change Sortie's Go code.
. "$PSScriptRoot\_harness.ps1"
$python = Get-Command python3 -CommandType Application -ErrorAction Stop | Select-Object -First 1
$output = & $python.Source -B (Join-Path $PSScriptRoot 'fixtures/anwisa-template/test_go_scope.py') $script:RepoRoot 2>&1 | Out-String
Test-Case 'template-only PRs build without Go tests; Go changes keep all of them' ($LASTEXITCODE -eq 0) $output
Complete-Tests
