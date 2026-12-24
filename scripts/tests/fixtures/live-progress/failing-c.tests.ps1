# Fixture for run-tests-live-progress.tests.ps1: a file that fails on purpose, with a
# distinctive marker line the live progress tail must carry.

. "$PSScriptRoot\..\..\_harness.ps1"

Write-Case "fixture failing-c"
Test-Case "the fixture fails on purpose MARKER-3419-TAIL" $false "expected failure"

Complete-Tests
