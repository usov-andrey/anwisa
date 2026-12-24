# Exercise the installed launcher and real reviewer against fake GitHub/gh boundaries.
. "$PSScriptRoot/_harness.ps1"
$python = Get-Command python3 -CommandType Application -ErrorAction Stop | Select-Object -First 1
$output = & $python.Source -B (Join-Path $PSScriptRoot 'fixtures/anwisa-template/test_reviewer_app.py') $script:RepoRoot 2>&1 | Out-String
Test-Case 'reviewer App: scoped one-hour mint, journal, SHA-bound review and required check, input-driven App requirement and legacy reviewer' ($LASTEXITCODE -eq 0) $output
Complete-Tests
