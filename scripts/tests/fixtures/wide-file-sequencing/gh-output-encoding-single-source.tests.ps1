# Fixture for run-tests-wide-file-sequencing.tests.ps1 - NOT the real regression test of the same name.
#
# scripts/tests/run-tests-wide-file-sequencing.tests.ps1 selects 4 files to feed
# scripts/tests/run-tests.ps1 via -OnlyFiles: the 2 wide files (see the sibling fixtures in this
# directory) plus 2 fast, spawn-free "normal" companions whose only job is to give the ordinary
# parallel batch something to report a non-zero file count for. This fixture stands in for
# gh-output-encoding-single-source.tests.ps1 for that purpose - it need not be a real source-scan
# check itself, only a fast file that reports at least one check so run-tests.ps1's own
# missing-report check does not flag it.

. "$PSScriptRoot\..\..\_harness.ps1"

Write-Case "fixture stand-in for gh-output-encoding-single-source.tests.ps1"
Test-Case "the fixture ran" $true

Complete-Tests
