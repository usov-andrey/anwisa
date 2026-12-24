# Fixture for run-tests-live-progress.tests.ps1: a second fast passing file, so the
# parallel branch is taken (it needs at least two files).

. "$PSScriptRoot\..\..\_harness.ps1"

Write-Case "fixture passing-b"
Test-Case "the fixture ran" $true

Complete-Tests
