# On-demand game pin delivery and the existing installed admission/drain boundary.
. "$PSScriptRoot\_harness.ps1"
$python = Get-Command python3 -CommandType Application -ErrorAction Stop | Select-Object -First 1
$output = & $python.Source -u -B (Join-Path $PSScriptRoot 'fixtures/anwisa-template/test_anwisa_update.py') $script:RepoRoot -v 2>&1 |
    ForEach-Object { Write-Host ([string]$_); $_ } | Out-String
Test-Case 'one green version, reusable generated pin PRs, dry run and natural session drain' ($LASTEXITCODE -eq 0) $output
Complete-Tests
