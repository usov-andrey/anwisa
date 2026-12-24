# Exercise the production PR-to-comment path with only external I/O replaced.
. "$PSScriptRoot\_harness.ps1"
$python = Get-Command python3 -CommandType Application -ErrorAction Stop | Select-Object -First 1
New-Item -ItemType Directory -Path $script:LockRoot -Force | Out-Null
$fixture = Join-Path $script:LockRoot 'producer-output.json'
$output = & $python.Source -B (Join-Path $PSScriptRoot 'fixtures/blind-read/test_read.py') $script:RepoRoot $fixture 2>&1 | Out-String
Test-Case 'blind reader isolates context, refuses kit frame-list mismatches before reading and publishes head-bound results' ($LASTEXITCODE -eq 0) $output

Complete-Tests
