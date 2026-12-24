# Fixture for run-tests-wide-file-sequencing.tests.ps1 - NOT the real regression test of the same name.
#
# See gh-output-encoding-single-source.tests.ps1 in this same fixture directory for why this
# exists: a fast, spawn-free "normal" companion file name for
# scripts/tests/run-tests-wide-file-sequencing.tests.ps1's -OnlyFiles selection, standing in for
# platform-detection-single-source.tests.ps1.

. "$PSScriptRoot\..\..\_harness.ps1"

Write-Case "fixture stand-in for platform-detection-single-source.tests.ps1"
Test-Case "the fixture ran" $true

Complete-Tests
