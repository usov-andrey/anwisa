# Idempotent consumer migration (pr-body copies); all writes are declared in pin.json.
# The common pr-body gate owns golden-run and live evidence. Remove the games'
# superseded copies of that rule, point agent instructions at the pinned anwisa command, and
# disable the legacy duplicate milestone policy; current PR gates ignore that policy.
[CmdletBinding()]
param([Parameter(Mandatory)][string]$TargetPath)
$ErrorActionPreference = 'Stop'
$manifestPath = Join-Path $TargetPath '.anwisa/factory.json'
$manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json -AsHashtable
$policy = $manifest.gateSets.prBody
# Only consumers already on the common gate. Removal also runs after this migration was
# applied: an earlier pin may have left its temporary kit class adapter behind.
if (-not $policy -or @($manifest.gateSets.prGates) -notcontains 'pr-body') { Write-Host '3636-pr-body-copies: skipped: the manifest has no pr-body gate'; return }
$plan = Get-Content -LiteralPath (Join-Path $PSScriptRoot '3636-pr-body-copies.json') -Raw | ConvertFrom-Json
foreach ($relative in $plan.remove) {
    $path = Join-Path $TargetPath $relative
    if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path }
}
# Later game edits to documents stay the game's own.
if ($policy.roadmap -eq $false) { Write-Host '3636-pr-body-copies: documents skipped: already applied'; return }
foreach ($edit in $plan.edits) {
    $path = Join-Path $TargetPath $edit.file
    if (-not (Test-Path -LiteralPath $path)) { continue }
    $text = [IO.File]::ReadAllText($path)
    # Documents are game-owned prose: rewrite only the exact superseded line, never guess.
    if (-not $text.Contains($edit.old)) { continue }
    $new = if ($text.Contains("`r`n")) { $edit.new.Replace("`n", "`r`n") } else { $edit.new }
    [IO.File]::WriteAllText($path, $text.Replace($edit.old, $new))
}
$policy.roadmap = $false
[IO.File]::WriteAllText($manifestPath, ($manifest | ConvertTo-Json -Depth 30) + "`n")
