# Release A readers run against both pin locations, including an installed updater.
. "$PSScriptRoot\_harness.ps1"
$python = Get-Command python3 -CommandType Application -ErrorAction Stop | Select-Object -First 1
$output = & $python.Source -B (Join-Path $PSScriptRoot 'fixtures/anwisa-template/test_repository_paths.py') $script:RepoRoot 2>&1 | Out-String
Test-Case 'repository path bridge: installed upgrade, rollback, binary holds, onboarding and history' ($LASTEXITCODE -eq 0) $output
Complete-Tests
