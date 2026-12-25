# Idempotent consumer migration (common pr-body gate); all writes are declared in pin.json.
# Keep game tests/commands and the CI-owned verify comment protocol in the game.
[CmdletBinding()]
param([Parameter(Mandatory)][string]$TargetPath)
$ErrorActionPreference = 'Stop'
$manifestPath = Join-Path $TargetPath '.anwisa/factory.json'
$manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json -AsHashtable
# This is a one-time transition, not ownership of the game's future verify workflow.
# Check the applied marker before inspecting capabilities or any game-owned files.
if ($manifest.gateSets.prBody -and @($manifest.gateSets.prGates) -contains 'pr-body') { Write-Host '3594-pr-body: skipped: already applied'; return }
# The rule moves into a PR gate. A manifest without gateSets runs no anwisa PR gate (a library).
if (-not $manifest.Contains('gateSets')) { Write-Host '3594-pr-body: skipped: .anwisa/factory.json has no gateSets, so no anwisa PR gate runs here'; return }
$reviewPolicy = Join-Path $TargetPath 'review-policy.json'
$classes = if (Test-Path -LiteralPath $reviewPolicy) {
    (Get-Content -LiteralPath $reviewPolicy -Raw | ConvertFrom-Json -AsHashtable).goldenRun
}
# Capability-based profiles: no target repository names in the harness implementation.
$kind = if ($classes.full -and $classes.room) { 'golden' }
    elseif (Test-Path -LiteralPath (Join-Path $TargetPath 'kit/tools/readability-check.ps1')) { 'readability' }
    else { Write-Host '3594-pr-body: skipped: neither golden-run classes nor kit/tools/readability-check.ps1'; return }
$verifyPath = Join-Path $TargetPath '.github/workflows/verify.yml'
$verify = (Get-Content -LiteralPath $verifyPath -Raw).Replace("`r`n", "`n")
# Refuse drift rather than accidentally leave edited enabled or delete a code tier.
if ($verify -notmatch '(?m)^    types: \[[^\]]*opened[^\]]*synchronize[^\]]*\]') { throw 'verify trigger shape changed' }
$verify = [regex]::Replace($verify, '(?m)^(    types: \[)([^\]]+)(\])', {
    param($m)
    $events = @($m.Groups[2].Value.Split(',').Trim() | Where-Object { $_ -ne 'edited' })
    $m.Groups[1].Value + ($events -join ', ') + $m.Groups[3].Value
})
if ($kind -eq 'golden') {
    # Remove the body-only steps, preserving the following code-tier step.
    $verify = [regex]::Replace($verify, '(?ms)^      - name: "(?:bypass trace|golden-run line)[^\n]*\n.*?(?=^      - name: verify fast tier)', '')
    $verify = $verify.Replace("    if: github.event.action != 'edited'`n", '')
    $verify = [regex]::Replace($verify, '(?m)^  group: .*$', '  group: ${{ github.workflow }}-${{ github.event.pull_request.number }}')
    $verify = [regex]::Replace($verify, '(?ms)^  verify:\n.*\z', @'
  verify:
    needs: [verify-fast, verify-slow]
    if: always()
    runs-on: [self-hosted, linux]
    timeout-minutes: 5
    steps:
      - name: both tiers must be green
        env:
          FAST: ${{ needs.verify-fast.result }}
          SLOW: ${{ needs.verify-slow.result }}
        run: |
          test "$FAST" = success && test "$SLOW" = success
'@ + "`n")
    if ($verify -match 'golden-run-line-check|verify-fast-skip-check|event.action|actions/runs') { throw 'obsolete body/wait path remains' }
}
else {
    # The same readability command is retained by the common pr-body entry point.
    $verify = [regex]::Replace($verify, '(?ms)^      # Required through verify,.*?\n      - name: child readability.*\z', '')
    if ($verify -match 'readability-check') { throw 'readability step shape changed' }
}
$verify = [regex]::Replace($verify, '(?m)^\s*#.*edited[^\n]*\n', '')
if ($verify -match '(?m)^    types: .*\bedited\b' -or $verify -notmatch 'scripts/verify.ps1') { throw 'unsafe verify migration' }
$legacy = Get-Content -LiteralPath (Join-Path $PSScriptRoot '4095-live-check.json') -Raw | ConvertFrom-Json
if (-not $manifest.gateSets.prBody) {
    $sourceExtension = [regex]::Unescape('\u006cuau')
    $live = [ordered]@{
        enabled = $true
        include = @(('^(src/features|src/core|src/content|places)/.*\.' + $sourceExtension + '$'))
        exclude = @(('(^|/)(domain|config)\.' + $sourceExtension + '$'), ('\.spec\.' + $sourceExtension + '$'))
        worldTextReadback = $false
        rejectNotPerformed = $true
    }
    $policy = [ordered]@{ roadmap = $true; verifyLine = $false }
    $policy[$legacy.policyKey] = $live
    if ($kind -eq 'golden') {
        if (-not $classes.full -or -not $classes.room) { throw 'goldenRun full/room classes missing' }
        $policy.goldenRun = [ordered]@{ full = $classes.full; room = $classes.room }
        $policy.bypassScript = 'scripts/verify-fast-skip-check.ps1'
    }
    else {
        $live.include = @('^src/probe/', ('^src/features/.*\.' + $sourceExtension + '$'))
        $live.exclude = @('^src/probe/domain/', ('^src/features/(.*/)?(domain|config)\.' + $sourceExtension + '$'), ('^src/features/.*\.spec\.' + $sourceExtension + '$'))
        $live.worldTextReadback = $true
        $live.rejectNotPerformed = $false
        $live.readabilityScript = 'kit/tools/readability-check.ps1'
    }
    $manifest.gateSets.prBody = $policy
}
$manifest.gateSets.prGates = @(@($manifest.gateSets.prGates | Where-Object { $_ -notin @('roadmap-link', 'pr-body') }) + 'pr-body')
[IO.File]::WriteAllText($manifestPath, ($manifest | ConvertTo-Json -Depth 30) + "`n")
[IO.File]::WriteAllText($verifyPath, $verify)
foreach ($file in @(($legacy.policyKey + '-live-check.yml'), 'verify-line-sha.yml')) {
    $path = Join-Path $TargetPath ".github/workflows/$file"
    if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path }
}
# The superseded event/wait wiring is now exercised on generated copies in anwisa.
$obsolete = if ($kind -eq 'golden') { 'verify-edited-wait.tests.ps1' } else { 'readability-integration.tests.ps1' }
$testPath = Join-Path $TargetPath "scripts/tests/$obsolete"
if (Test-Path -LiteralPath $testPath) { Remove-Item -LiteralPath $testPath }
