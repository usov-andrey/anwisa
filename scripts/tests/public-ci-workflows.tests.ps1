# The public repository's CI on the real .github/workflows/ files.
# scripts/lib/hosted-runners.ps1 judges the switch's fallback branch (hosted-runner-check.tests.ps1);
# this file proves the other half: every job takes a standard hosted runner in the public
# repository, every action is pinned by commit SHA, and an outside PR is closed by a job that runs
# none of its code.

. "$PSScriptRoot\_harness.ps1"
. (Join-Path $script:RepoRoot "scripts\lib\hosted-runners.ps1")

$script:WorkflowsDir = Join-Path $script:RepoRoot ".github\workflows"
$script:Files = @(Get-ChildItem -LiteralPath $script:WorkflowsDir -File | Where-Object { $_.Extension -in '.yml', '.yaml' } | Sort-Object Name)

Write-Case "Every job uses a standard hosted runner in the public repository"
Test-Case "workflow files are found" ($script:Files.Count -gt 0) $script:WorkflowsDir
foreach ($f in $script:Files) {
    $lines = @(Get-Content -LiteralPath $f.FullName -Encoding UTF8)
    $runsOn = @(0..($lines.Count - 1) | Where-Object { $lines[$_] -match '^\s+runs-on:' })
    $jobsUses = @($lines | Where-Object { $_ -match '^    uses:' })
    Test-Case "$($f.Name): has jobs with runs-on and no reusable-workflow job" ($runsOn.Count -gt 0 -and $jobsUses.Count -eq 0) ($jobsUses -join '; ')
    foreach ($index in $runsOn) {
        $value = ($lines[$index] -replace '^\s+runs-on:\s*', '').Trim()
        $m = [regex]::Match($value, $script:PublicCiSwitch)
        $publicOnly = $value -cin @('ubuntu-latest', 'macos-latest') -and (Test-PublicOnlyJob $lines $index)
        Test-Case "$($f.Name): '$value' uses the switch or a public-only job guard" ($m.Success -or $publicOnly) $value
        if ($m.Success) {
            Test-Case "$($f.Name): the public branch uses a standard hosted runner" ($m.Groups['hosted'].Value -cin @('ubuntu-latest', 'macos-latest')) $value
            Test-Case "$($f.Name): the fallback is a self-hosted lane, not the input itself" ((ConvertTo-SelfHostedRunsOn $value) -ne $value) $value
        }
    }
}

Write-Case "A workflow with no pull_request trigger stays off the PR verify lane"
# The `verify` runners serve the required PR check; they also carry the GitHub default labels.
# A scheduled or push job on `verify` or on those defaults holds a PR check's runner.
$script:PrLaneLabels = @('verify', 'self-hosted', 'linux', 'x64')
foreach ($f in $script:Files) {
    $lines = @(Get-Content -LiteralPath $f.FullName -Encoding UTF8)
    $code = (($lines | Where-Object { $_ -notmatch '^\s*#' }) -join "`n")
    if ($code -match '(?m)^  pull_request:') { continue }
    foreach ($line in @($lines | Where-Object { $_ -match '^\s+runs-on:' })) {
        $value = ($line -replace '^\s+runs-on:\s*', '').Trim()
        if (-not [regex]::IsMatch($value, $script:PublicCiSwitch)) { continue }
        $lane = ConvertTo-SelfHostedRunsOn $value
        $labels = @(($lane.Trim('[', ']') -split ',') | ForEach-Object { $_.Trim().ToLowerInvariant() })
        $onPrLane = @($labels | Where-Object { $script:PrLaneLabels -contains $_ }).Count -gt 0
        Test-Case "$($f.Name): '$lane' is not the PR verify lane" ($lane -match '^\[[\w.\-, ]+\]$' -and -not $onPrLane) $value
    }
}

Write-Case "Every action is pinned by a full commit SHA"
foreach ($f in $script:Files) {
    $uses = @(Get-Content -LiteralPath $f.FullName -Encoding UTF8 | Where-Object { $_ -match '^\s*(-\s+)?uses:' })
    foreach ($u in $uses) {
        $ref = ($u -replace '^\s*(-\s+)?uses:\s*', '' -replace '\s+#.*$', '').Trim()
        Test-Case "$($f.Name): '$ref' is pinned by SHA" ($ref -match '^[\w.-]+/[\w./-]+@[0-9a-f]{40}$') $u
    }
}

Write-Case "The runner registration workflow for the games is gone"
Test-Case "vps-runner-register.yml does not exist" (-not (Test-Path -LiteralPath (Join-Path $script:WorkflowsDir "vps-runner-register.yml"))) ""

Write-Case "An outside PR is closed and none of its code runs"
$closePath = Join-Path $script:WorkflowsDir "outside-pr-close.yml"
Test-Case "outside-pr-close.yml exists" (Test-Path -LiteralPath $closePath) $closePath
if (Test-Path -LiteralPath $closePath) {
    $text = Get-Content -LiteralPath $closePath -Raw -Encoding UTF8
    $code = ((($text -split "`r?`n") | Where-Object { $_ -notmatch '^\s*#' }) -join "`n")
    Test-Case "triggers on pull_request_target opened and reopened only" ($code -match '(?m)^  pull_request_target:\s*\n    types: \[opened, reopened\]\s*$' -and $code -notmatch '(?m)^  pull_request:') $code
    Test-Case "the job runs only for a head outside this repository" ($code -match '(?m)^    if: github\.event\.pull_request\.head\.repo\.full_name != github\.repository\s*$') $code
    Test-Case "checks out nothing and uses no action" ($code -notmatch '(?m)^\s*(-\s+)?uses:') $code
    Test-Case "token can only write pull requests" ($code -match '(?m)^permissions:\s*\n  pull-requests: write\s*\n\S') $code
    Test-Case "no PR text reaches the shell (number and repository only)" ((@([regex]::Matches($code, '\$\{\{ github\.event\.pull_request\.[\w.]+ \}\}') | ForEach-Object Value) -join ',') -eq '${{ github.event.pull_request.number }},${{ github.event.pull_request.number }}') $code
    Test-Case "closes the PR" ($code -match 'gh pr close "\$PR" --repo "\$REPO"') $code
}

Complete-Tests
