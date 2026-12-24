# Fixture - NOT a real regression test. Run by run-tests-gh-call-log-isolation.tests.ps1
# through run-tests.ps1 -TestsRoot: reports one failing check per worker-session ANWISA_* variable the
# child process still sees.

. "$PSScriptRoot\..\..\_harness.ps1"

Write-Case "no worker-session variable reaches a test child"
foreach ($name in @(
        'ANWISA_GH_CALL_LOG', 'ANWISA_GH_AGENT', 'ANWISA_GH_STEP', 'ANWISA_GH_PREFETCH',
        'ANWISA_RUN_ID', 'ANWISA_PR_BODY_FILE', 'ANWISA_PR_TITLE_FILE', 'ANWISA_RUN_OUTCOME_FILE', 'ANWISA_WORKER_SESSION')) {
    $seen = [Environment]::GetEnvironmentVariable($name)
    Test-Case "$name is empty in the child" ([string]::IsNullOrEmpty($seen)) "child saw '$seen'"
}

Complete-Tests
