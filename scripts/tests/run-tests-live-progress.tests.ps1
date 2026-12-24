# The parallel branch of run-tests.ps1 prints a start and a finish
# line per file the moment it happens, and a failing file's output tail right away, because the
# buffered replay says nothing until the whole tier is done. Runs the real script against three
# tiny fixtures (two green, one red) through -TestsRoot.

. "$PSScriptRoot\_harness.ps1"

$script:RunTestsScript = Join-Path $PSScriptRoot "run-tests.ps1"
$script:FixtureRoot = Join-Path $PSScriptRoot "fixtures\live-progress"

Write-Case "live progress lines in the parallel branch"

$outPath = Get-OutPath "live-progress"
$proc = Start-Child "& '$script:RunTestsScript' -TestsRoot '$script:FixtureRoot'" $outPath
$wait = Wait-ChildBounded -Proc $proc -TimeoutSeconds 300
if ($wait.TimedOut) {
    Write-Host ("[timeout] $script:RunTestsScript under test did not finish within {0}s - force-stopped" -f $wait.ElapsedSeconds) -ForegroundColor Red
}
$proc.Refresh()
$exitCode = $proc.ExitCode
$text = if (Test-Path -LiteralPath $outPath) { Get-Content -LiteralPath $outPath -Raw -Encoding UTF8 } else { "" }
Remove-Item -LiteralPath $outPath -ErrorAction SilentlyContinue
$tail = if ($text.Length -gt 1500) { $text.Substring($text.Length - 1500) } else { $text }

Test-Case "the run is red because of the failing fixture" ($exitCode -ne 0) "exit=$exitCode; output tail: $tail"

foreach ($name in @("passing-a", "passing-b", "failing-c")) {
    $file = "$name.tests.ps1"
    Test-Case "'$file' has a start line" ($text -match "(?m)^\[verify-progress\] start $([regex]::Escape($file)) at \d\d:\d\d:\d\dZ") "no start line; output tail: $tail"
    Test-Case "'$file' has a finish line" ($text -match "(?m)^\[verify-progress\] finish $([regex]::Escape($file)) exit=-?\d+ seconds=") "no finish line; output tail: $tail"
}

Test-Case "a green file finishes with exit=0" ($text -match "(?m)^\[verify-progress\] finish passing-a\.tests\.ps1 exit=0 ") "output tail: $tail"
Test-Case "the red file finishes with a non-zero exit" ($text -match "(?m)^\[verify-progress\] finish failing-c\.tests\.ps1 exit=[1-9-]") "output tail: $tail"
Test-Case "the red file prints its output tail with the marker line" (
    $text -match "(?m)^\[verify-progress\] failing-c\.tests\.ps1\| .*MARKER-3419-TAIL"
) "output tail: $tail"
Test-Case "a green file prints no output tail" (
    $text -notmatch "(?m)^\[verify-progress\] passing-a\.tests\.ps1 exit="
) "output tail: $tail"

Complete-Tests
