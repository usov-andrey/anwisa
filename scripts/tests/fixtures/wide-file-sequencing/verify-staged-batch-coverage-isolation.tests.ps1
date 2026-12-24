# Fixture for the wide-file sequencing tests - NOT the real regression test of the same name.
#
# See run-tests-crash-cleanup-sweep-isolation.tests.ps1 in this same fixture directory for the
# full rationale (the wide-file pre-pass is a pure name-based decision in
# scripts/tests/run-tests.ps1, so a cheap stand-in with the right NAME exercises the identical
# code path). This one stands in for verify-staged-batch-coverage-isolation.tests.ps1
# (live-measured peak 20-21 descendant processes, scripts/lib/test-throttle.ps1's own header) -
# the second of the two files scripts/tests/run-tests.ps1's own $script:WideFileNames names.
#
# No regression coverage of its own beyond "run-tests.ps1 ran it and it reported at least one
# check" - real assertions belong in the genuine
# verify-staged-batch-coverage-isolation.tests.ps1 under scripts/tests/, still run once, for
# real, by the ordinary tier.

. "$PSScriptRoot\..\..\_harness.ps1"

Write-Case "fixture stand-in for verify-staged-batch-coverage-isolation.tests.ps1"
Test-Case "the fixture ran" $true

Complete-Tests
