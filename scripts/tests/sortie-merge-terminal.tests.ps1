# Merge completion after keyword closure and the comment-free historical repair.
. "$PSScriptRoot\_harness.ps1"
$python = Get-Command python3 -CommandType Application -ErrorAction Stop | Select-Object -First 1
$output = & $python.Source -B (Join-Path $PSScriptRoot 'fixtures/anwisa-template/test_merge_terminal.py') $script:RepoRoot 2>&1 | Out-String
Test-Case 'closed merged handoffs reach the configured terminal labels' ($LASTEXITCODE -eq 0) $output
Complete-Tests
