#Requires -Version 7
# Gate coverage: every rule declared by a `rule: <id>` marker in
# a gate script has a violator tests/gates/<id>/ (expect.txt and a non-empty tree/, or remove.txt).
# A rule without a violator is red; so is a violator folder without a rule (the rule was deleted or
# renamed, the violator stayed). The gate scripts come from the consumer's registry
# scripts/gate-rules.json (see scripts/lib/gate-rules.ps1); no registry = nothing to check.
#
# Usage: pwsh -File scripts/gate-coverage-check.ps1 [-Root <tree to judge>] [-Registry <json>]
# Exit codes: 0 covered (or no registry), 1 a violation (printed).
[CmdletBinding()]
param(
    [string]$Root = '',
    [string]$Registry = ''
)

$ErrorActionPreference = 'Stop'
if ([string]::IsNullOrWhiteSpace($Root)) { $Root = Split-Path -Parent $PSScriptRoot }
$Root = [System.IO.Path]::GetFullPath($Root)
if ([string]::IsNullOrWhiteSpace($Registry)) { $Registry = Join-Path $Root 'scripts/gate-rules.json' }
. "$PSScriptRoot/lib/gate-rules.ps1"

if (-not (Test-Path -LiteralPath $Registry -PathType Leaf)) {
    Write-Host "ok: gate-coverage: no registry at $Registry, nothing to check"
    exit 0
}

$problems = [System.Collections.Generic.List[string]]::new()
$rules = Get-GateRule $Root (Read-GateRuleRegistry $Registry)
$seen = [System.Collections.Generic.HashSet[string]]::new()
foreach ($r in $rules) {
    if (-not $seen.Add($r.Id)) { $problems.Add("$($r.Script) rule $($r.Id) is declared twice"); continue }
    $dir = Join-Path $Root "tests/gates/$($r.Id)"
    if (-not (Test-Path -LiteralPath $dir -PathType Container)) { $problems.Add("$($r.Script) rule $($r.Id): no violator tests/gates/$($r.Id)/"); continue }
    if (-not (Test-Path -LiteralPath (Join-Path $dir 'expect.txt'))) { $problems.Add("tests/gates/$($r.Id): no expect.txt") }
    $tree = Join-Path $dir 'tree'
    if (-not (Test-Path -LiteralPath $tree) -or @(Get-ChildItem -LiteralPath $tree -Recurse -File).Count -eq 0) {
        if (-not (Test-Path -LiteralPath (Join-Path $dir 'remove.txt'))) { $problems.Add("tests/gates/$($r.Id): no tree/ with files and no remove.txt - there is no violator") }
    }
}
$gatesDir = Join-Path $Root 'tests/gates'
if (Test-Path -LiteralPath $gatesDir) {
    foreach ($d in Get-ChildItem -LiteralPath $gatesDir -Directory) {
        if ($d.Name.StartsWith('_')) { continue }
        if (-not $seen.Contains($d.Name)) { $problems.Add("tests/gates/$($d.Name): violator without a rule (no marker rule: $($d.Name) in any gate script)") }
    }
}

if ($problems.Count -gt 0) {
    foreach ($p in $problems) { Write-Host "error: $p" -ForegroundColor Red }
    Write-Host "FAIL: gate-coverage: $($problems.Count) problem(s) - a rule without a red case is indistinguishable from decoration"
    exit 1
}
Write-Host "ok: gate-coverage: $($rules.Count) rule(s), each has a violator"
exit 0
