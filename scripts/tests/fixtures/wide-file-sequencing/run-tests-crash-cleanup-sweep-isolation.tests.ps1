# Fixture - NOT the real regression test of the same name.
#
# scripts/tests/run-tests-wide-file-sequencing.tests.ps1 checks that
# scripts/tests/run-tests.ps1's own wide-file pre-pass correctly pulls files named in
# $script:WideFileNames out of the ordinary parallel batch and runs them one at a time, first -
# a decision run-tests.ps1 makes purely from a FILE'S NAME, never from what the file actually
# does. Before this fixture existed, that check ran the two real wide files
# (run-tests-crash-cleanup-sweep-isolation.tests.ps1 and
# verify-staged-batch-coverage-isolation.tests.ps1, both under scripts/tests/ proper) a SECOND
# time per verify run - their real, expensive fan-out (live-measured peak 29-30 descendant
# processes for this one, scripts/lib/test-throttle.ps1's own header) paid for twice just to
# observe two marker lines in run-tests.ps1's own console output. This fixture carries the exact
# same file NAME (matched against scripts/tests/run-tests.ps1's own $script:WideFileNames) but
# does none of that work - it exercises the identical code path in run-tests.ps1 (name-based
# selection, sequential pre-pass, its "== <name>" / sequential-pre-pass marker lines) at a
# fraction of the cost, with the real file's own coverage left entirely to the ordinary tier
# that still runs it once, for real, under scripts/tests/.
#
# This file has no regression coverage of its own beyond "run-tests.ps1 ran it and it reported
# at least one check" (run-tests.ps1's own missing-report check) - do not add real assertions here
# instead of to the genuine run-tests-crash-cleanup-sweep-isolation.tests.ps1.

. "$PSScriptRoot\..\..\_harness.ps1"

Write-Case "fixture stand-in for run-tests-crash-cleanup-sweep-isolation.tests.ps1"
Test-Case "the fixture ran" $true

Complete-Tests
