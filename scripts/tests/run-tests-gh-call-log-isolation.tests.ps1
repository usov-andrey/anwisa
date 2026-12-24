# A test run started inside a worker session inherits its ANWISA_* variables (gh call
# log, run files...), and a logged rate-limit answer changes what the code under test does, failing
# tests locally (CI has no such variables). run-tests.ps1 clears the whole set for its own process, so
# every test child starts without them. Behavior check: run a probe test file under run-tests.ps1 with
# the variables set here, and require that the probe saw none of them.
. "$PSScriptRoot\_harness.ps1"

Write-Case "run-tests.ps1 hides the inherited worker-session ANWISA_* variables from its test children"

$runTests = Join-Path $PSScriptRoot 'run-tests.ps1'
$fixtureRoot = Join-Path $PSScriptRoot 'fixtures\env-isolation'
$names = @(
    'ANWISA_GH_CALL_LOG', 'ANWISA_GH_AGENT', 'ANWISA_GH_STEP', 'ANWISA_GH_PREFETCH',
    'ANWISA_RUN_ID', 'ANWISA_PR_BODY_FILE', 'ANWISA_PR_TITLE_FILE', 'ANWISA_RUN_OUTCOME_FILE')
$cmd = ($names | ForEach-Object { "`$env:$_ = 'leaked';" }) -join ' '
$cmd += " & '$runTests' -TestsRoot '$fixtureRoot' -OnlyFiles @('session-env-probe.tests.ps1')"

$outPath = Get-OutPath "run-tests-env-isolation"
$proc = Start-Child $cmd $outPath
$wait = Wait-ChildBounded -Proc $proc -TimeoutSeconds 300
$proc.Refresh()
$exitCode = $proc.ExitCode
$text = if (Test-Path -LiteralPath $outPath) { Get-Content -LiteralPath $outPath -Raw -Encoding UTF8 } else { "" }
Remove-Item -LiteralPath $outPath -ErrorAction SilentlyContinue

$tail = if ($text.Length -gt 1200) { $text.Substring($text.Length - 1200) } else { $text }
Test-Case "the probe run finished in time" (-not $wait.TimedOut) "timed out after $($wait.ElapsedSeconds)s"
Test-Case "the probe saw none of the variables, so run-tests.ps1 exits 0" ($exitCode -eq 0) "exit=$exitCode; output tail: $tail"

Complete-Tests
