# Run the public onboarding and receipt commands, with only GitHub and the binary substituted.
. "$PSScriptRoot\_harness.ps1"
$python = Get-Command python3 -CommandType Application -ErrorAction Stop | Select-Object -First 1
$fixture = Join-Path $PSScriptRoot 'fixtures/anwisa-onboard'
$output = & $python.Source -B (Join-Path $fixture 'test_onboard.py') $script:RepoRoot 2>&1 | Out-String
Test-Case 'receipt renders, reviewer access and a clean pinned install through the public CLIs' ($LASTEXITCODE -eq 0) $output
if ($env:SORTIE_README_SMOKE -eq '1') {
    $output = & $python.Source -B (Join-Path $fixture 'rehearse.py') $script:RepoRoot 2>&1 | Out-String
    Test-Case 'every README command builds and validates a real Sortie in scratch' ($LASTEXITCODE -eq 0) $output
}
Complete-Tests
