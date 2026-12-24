# Fixture for run-tests-live-progress.tests.ps1: a fast file that reports one passing check.

. "$PSScriptRoot\..\..\_harness.ps1"

Write-Case "fixture passing-a"
Test-Case "the fixture ran" $true

Complete-Tests
