# Rollback adapter for older pins: render with the target SHA's own functions offline.
[CmdletBinding()]
param([string]$Supplier, [string]$TargetPath, [string]$Pin)
$ErrorActionPreference = 'Stop'
. (Join-Path $Supplier 'scripts/onboard.ps1') -TargetPath $TargetPath -Pin $Pin
$path = Join-Path $TargetPath '.anwisa/factory.json'
$manifest = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
$labels = Get-OnboardRunnerLabels -ExistingJson ($manifest | ConvertTo-Json -Depth 30) -TargetRepo $manifest.targetRepo
if (-not $labels) { throw 'rollback requires consumer runner labels' }
$workflow = New-ThinWorkflowContent -TargetRepo $manifest.targetRepo -AnwisaRepo $manifest.anwisaRepo -Pin $Pin -SecretName $manifest.secretName -PrGateSet $manifest.gateSets.prGates -TreeGateSet $manifest.gateSets.treeGates -RunnerLabels $labels
Test-OnboardNoForbiddenAutoMerge -Content $workflow -Label 'rollback thin workflow'
$manifest.pin = $Pin
[IO.File]::WriteAllText($path, ($manifest | ConvertTo-Json -Depth 30) + "`n")
[IO.File]::WriteAllText((Join-Path $TargetPath '.github/workflows/anwisa-gates.yml'), $workflow)
