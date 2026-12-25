# Move legacy values into the manifest so the live gate can use the consumer's policy alone.
[CmdletBinding()]
param([Parameter(Mandatory)][string]$TargetPath)
$ErrorActionPreference = 'Stop'
$manifestPath = Join-Path $TargetPath '.anwisa/factory.json'
$manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json -AsHashtable
$policy = $manifest.gateSets.prBody
if (-not $policy) { Write-Host '4095-live-check: skipped: the manifest has no gateSets.prBody'; return }

# These are historical wire values. Decoding them here preserves submitted evidence.
$legacy = Get-Content -LiteralPath (Join-Path $PSScriptRoot '4095-live-check.json') -Raw | ConvertFrom-Json
$live = $policy[$legacy.policyKey]
if (-not $live) { Write-Host '4095-live-check: skipped: gateSets.prBody has no predecessor live policy'; return }
if ($policy.Contains('liveCheck')) { throw 'PR-body policy contains both liveCheck and its predecessor' }

$live.evidenceLine = $legacy.evidenceLine
$live.unavailablePattern = $legacy.unavailablePattern
if (-not $live.Contains('carryOver')) { $live.carryOver = $legacy.carryOver }
if ($live[$legacy.alternateEvidenceFlag] -and $live.readabilityScript) {
    $live.alternateEvidenceLine = $legacy.alternateEvidenceLine
}
$live.Remove($legacy.alternateEvidenceFlag)
$policy.Remove($legacy.policyKey)
$policy.liveCheck = $live
[IO.File]::WriteAllText($manifestPath, ($manifest | ConvertTo-Json -Depth 30) + "`n")
