# The nested stress path must have a finite, diagnostics-producing
# timeout that is meaningfully below the generic 3600-second per-file ceiling.  This is a pure
# policy test; the integration path remains run-tests.ps1's existing watchdog invocation.

. "$PSScriptRoot\_harness.ps1"
. (Join-Path (Split-Path $PSScriptRoot -Parent) 'lib\infra-test-timeout-policy.ps1')

Write-Case 'nested stress uses the documented 900-second ceiling'

$nested = Get-RunTestsFileTimeoutSeconds -FileName 'verify-staged-batch-coverage-isolation.tests.ps1' -DefaultTimeoutSeconds 3600
Test-Case 'nested stress does not inherit the silent 3600-second ceiling' ($nested -eq 900) "got $nested"

$ordinary = Get-RunTestsFileTimeoutSeconds -FileName 'claim-holder.tests.ps1' -DefaultTimeoutSeconds 3600
Test-Case 'ordinary files keep the caller-provided per-file ceiling' ($ordinary -eq 3600) "got $ordinary"


Write-Case 'the parallel batch has a finite per-file ceiling below the 3600-second tier watchdog'

$parallelDefault = Get-RunTestsParallelFileTimeoutSeconds -DefaultTimeoutSeconds 3600
Test-Case 'parallel files are capped at 1800 seconds when the caller keeps the 3600 default' ($parallelDefault -eq 1800) "got $parallelDefault"

$parallelShort = Get-RunTestsParallelFileTimeoutSeconds -DefaultTimeoutSeconds 8
Test-Case 'a caller-supplied shorter ceiling is kept' ($parallelShort -eq 8) "got $parallelShort"

Complete-Tests
