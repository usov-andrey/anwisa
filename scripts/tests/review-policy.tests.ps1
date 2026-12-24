# Rendered controller readiness, immutable policy, required CI and App publication.
. "$PSScriptRoot/_harness.ps1"
$python = Get-Command python3 -CommandType Application -ErrorAction Stop | Select-Object -First 1
$output = & $python.Source -B (Join-Path $PSScriptRoot 'fixtures/anwisa-template/test_review_policy.py') $script:RepoRoot 2>&1 | Out-String
Test-Case 'review policy: strictest scope, fail-closed CI and App-only automatic check without a review session' ($LASTEXITCODE -eq 0) $output
Complete-Tests
