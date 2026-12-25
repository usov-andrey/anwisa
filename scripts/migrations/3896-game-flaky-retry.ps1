# Adds the flaky-test filing step to an already deployed game main-red v1 block; the
# 3613 migration returns early on such a workflow. A fresh rendering carries the step already.
[CmdletBinding()]
param([Parameter(Mandatory)][string]$TargetPath)
$ErrorActionPreference = 'Stop'
$path = Join-Path $TargetPath '.github/workflows/verify-main.yml'
if (-not (Test-Path -LiteralPath $path)) { Write-Host '3896-game-flaky-retry: skipped: no .github/workflows/verify-main.yml'; return }
$workflow = [IO.File]::ReadAllText($path).Replace("`r`n", "`n")
if ($workflow.Contains('# anwisa game flaky-test v1')) { Write-Host '3896-game-flaky-retry: skipped: already applied'; return }
if (-not $workflow.Contains('# anwisa game main-red v1')) { Write-Host '3896-game-flaky-retry: skipped: verify-main.yml has no game main-red v1 block'; return }
$marker = '      - name: file flaky game tests'
$verdict = '      - name: game main verdict after retry'
$template = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '../onboard/game-main-red.steps.yml')).Replace("`r`n", "`n")
$start = $template.IndexOf($marker)
$step = $template.Substring($start, $template.IndexOf($verdict, $start) - $start)
if ([regex]::Matches($workflow, "(?m)^$([regex]::Escape($verdict))\n").Count -ne 1) { throw 'game main-red v1 block shape changed; expected one verdict step' }
$workflow = $workflow.Replace("$verdict`n", "$step$verdict`n")
[IO.File]::WriteAllText($path, $workflow)
