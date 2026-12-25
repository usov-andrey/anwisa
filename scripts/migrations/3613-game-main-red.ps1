# One-time game verify-main wiring, delivered and reproduced by the pin channel.
[CmdletBinding()]
param([Parameter(Mandatory)][string]$TargetPath)
$ErrorActionPreference = 'Stop'
$path = Join-Path $TargetPath '.github/workflows/verify-main.yml'
if (-not (Test-Path -LiteralPath $path)) { Write-Host '3613-game-main-red: skipped: no .github/workflows/verify-main.yml'; return }
$workflow = [IO.File]::ReadAllText($path).Replace("`r`n", "`n")
if ($workflow.Contains('# anwisa game main-red v1')) { Write-Host '3613-game-main-red: skipped: already applied'; return }
# Capability-based: the game owns its product test runner and verify command.
if (-not (Test-Path -LiteralPath (Join-Path $TargetPath 'scripts/tests/run-tests.ps1'))) { Write-Host '3613-game-main-red: skipped: no scripts/tests/run-tests.ps1'; return }
# A manifest without gateSets runs no anwisa PR gate (a library): its verify-main is not a game's.
$manifest = Get-Content -LiteralPath (Join-Path $TargetPath '.anwisa/factory.json') -Raw | ConvertFrom-Json -AsHashtable
if (-not $manifest.Contains('gateSets')) { Write-Host '3613-game-main-red: skipped: .anwisa/factory.json has no gateSets, so verify-main.yml is not a game workflow'; return }
$pattern = '(?m)^      - name: verify (?:main|game and toolchain)\n(?:(?:        [^\n]*|          [^\n]*)\n)*?        run: (?<command>pwsh -NoProfile -File scripts/verify\.ps1[^\n]*)\n?'
$verifySteps = [regex]::Matches($workflow, $pattern)
if ($verifySteps.Count -ne 1) { throw 'game verify-main command shape changed; expected one product verify step' }
$step = $verifySteps[0].Value
$command = $verifySteps[0].Groups['command'].Value
$condition = if ($step.Contains("if: steps.guard.outputs.run == 'true'")) { "steps.guard.outputs.run == 'true'" } else { 'true' }
$step = $step.Replace("`n        run: $command", "`n        id: game-verify`n        continue-on-error: true`n        run: |`n          set +e`n          $command 2>&1 | tee `"`$RUNNER_TEMP/game-verify-main.log`"`n          code=`${PIPESTATUS[0]}`n          echo `"`$code`" > `"`$RUNNER_TEMP/game-verify-main.exit`"`n          exit `"`$code`"")
$manifest = Get-Content -LiteralPath (Join-Path $TargetPath '.anwisa/factory.json') -Raw | ConvertFrom-Json
if ($manifest.anwisaRepo -notmatch '^[\w.-]+/[\w.-]+$') { throw 'invalid supplier repository' }
if ($manifest.secretName -notmatch '^\w+$') { throw 'invalid supplier read secret' }
$extra = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '../onboard/game-main-red.steps.yml')).Replace('@@SUPPLIER@@', $manifest.anwisaRepo).Replace('@@SECRET@@', $manifest.secretName).Replace('@@RUN@@', $condition)
$workflow = $workflow.Remove($verifySteps[0].Index, $verifySteps[0].Length).Insert($verifySteps[0].Index, $step.TrimEnd() + "`n" + $extra.TrimEnd() + "`n")
if ($workflow -notmatch '(?m)^permissions:\n  contents: read\n') { throw 'game verify-main permissions shape changed' }
$workflow = $workflow.Replace("permissions:`n  contents: read`n", "permissions:`n  contents: read`n  issues: write`n")
[IO.File]::WriteAllText($path, $workflow)
