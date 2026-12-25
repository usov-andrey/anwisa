. "$PSScriptRoot\_harness.ps1"
$python = Get-Command python3 -CommandType Application -ErrorAction Stop | Select-Object -First 1
$fixture = Join-Path $PSScriptRoot 'fixtures/anwisa-template/test_send_to_work.py'
$output = & $python.Source -B $fixture $script:RepoRoot Handoff 2>&1 | Out-String
Test-Case 'rendered send-to-work CLI failure aggregation, isolated label write and session routing' ($LASTEXITCODE -eq 0) $output
$output = & $python.Source -B $fixture $script:RepoRoot FollowUp 2>&1 | Out-String
Test-Case 'a send prints the 6-hour check of the issue PR until it merges into the default branch; a failure prints none' ($LASTEXITCODE -eq 0) $output
$output = & $python.Source -B (Join-Path $PSScriptRoot 'fixtures/anwisa-template/test_install_drift.py') $script:RepoRoot 2>&1 | Out-String
Test-Case 'new command and instruction survive install drift comparison' ($LASTEXITCODE -eq 0) $output
Complete-Tests
