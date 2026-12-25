# The first-run scan and queue commands, with only Claude Code and GitHub substituted.
. "$PSScriptRoot\_harness.ps1"
$python = Get-Command python3 -CommandType Application -ErrorAction Stop | Select-Object -First 1
$output = & $python.Source -B (Join-Path $PSScriptRoot 'fixtures/anwisa-first-run/test_first_run.py') $script:RepoRoot 2>&1 | Out-String
Test-Case 'scan limit, proven plan, consent, and one ordered queue issue per recommendation' ($LASTEXITCODE -eq 0) $output
Complete-Tests
