#Requires -Version 7
# Gate: pwsh7-requires-check.ps1
#
# Turns gate-canon.md Rule 1 ("new/migrated gates only in pwsh 7") into a checkable
# statement instead of prose that lives only in SKILL.md/gate-canon.md (AC-3). AC-1's chosen
# mechanism is `#Requires -Version 7` as a gate script's literal FIRST line: PowerShell
# itself refuses to run a script declaring this under anything older than 7 (Windows
# PowerShell 5.1 included) - so the marker is both grep-able (this script's job) and
# self-enforcing (run this exact file under powershell.exe 5.1 and it will not execute at
# all - proof, not just an assertion. scripts/tests/pwsh7-requires-check.tests.ps1
# demonstrates that directly).
#
# A gate script becomes "migrated" for this check by carrying "pwsh7": true on its entry in
# scripts/gates.json (ADR-007 Decision item 8 - was a separate scripts/pwsh7-gates.json
# file, folded in and deleted) - not by scanning every *.ps1
# under scripts/, which would silently start failing the day an unrelated script happens to open
# the same way for an unrelated reason. This script lists itself with pwsh7:true in that manifest:
# it targets pwsh 7 too, and a check that does not hold itself to its own rule is not evidence the
# rule holds.
#
# -ManifestPath is always a scripts/gates.json-shaped object (top-level "gates" array, filtered
# to pwsh7:true entries' "path" values) - the bare flat-array shape (the old
# scripts/pwsh7-gates.json format) was dropped once nothing, including this
# script's own fixture tests, still needed it (scripts/tests/pwsh7-requires-check.tests.ps1 now
# writes gates.json-shaped fixtures too).
#
# Cross-platform by construction (AC-2's "macOS does not regress"): this script only reads
# JSON and a file's first line, no OS-specific path or process handling, so it needs no
# platform branch - and macOS already runs pwsh 7 for
# everything, so this check applies there unchanged.
#
# Do Not Change: this script does not touch scripts/verify.ps1 or
# scripts/tests/run-tests.ps1 as runners - run-tests.ps1 already discovers any
# *.tests.ps1 file on its own, so scripts/tests/pwsh7-requires-check.tests.ps1 is picked up
# without editing either. It also migrates exactly one gate (itself), not the ~125-script
# backlog (gate-canon.md Rule 2, "migration by displacement, not big-bang").

param(
    # Repo root the manifest's paths are relative to. Defaults to this script's own repo;
    # overridable so scripts/tests/pwsh7-requires-check.tests.ps1 can point this at a
    # throwaway fixture tree instead of the real repository.
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot),

    # Manifest of gate scripts considered migrated: scripts/gates.json by default (its
    # gates[].pwsh7:true entries), or a gates.json-shaped fixture document for the fixture
    # tests. Same override reason as -RepoRoot.
    [string]$ManifestPath = (Join-Path $PSScriptRoot "gates.json")
)

$ErrorActionPreference = "Stop"

$script:RequiredFirstLine = '#Requires -Version 7'

# scripts/gates.json's own shape only (a top-level "gates" array, filtered here to pwsh7:true
# entries' "path" values) - see this file's header (the old flat-array back-compat branch is
# dropped).
function Get-Pwsh7ManifestPaths([object]$Parsed) {
    if ($null -eq $Parsed) { return @() }
    $gates = @($Parsed.gates | ForEach-Object { $_ })
    return @($gates | Where-Object { $_.pwsh7 -eq $true } | ForEach-Object { $_.path })
}

try {
    if (-not (Test-Path -LiteralPath $ManifestPath)) {
        throw "manifest not found: $ManifestPath"
    }

    $raw = Get-Content -LiteralPath $ManifestPath -Raw -Encoding UTF8
    $parsed = $raw | ConvertFrom-Json
    # ForEach-Object before @() wrap: Windows PowerShell 5.1's ConvertFrom-Json collapses a
    # single-element JSON array back to a scalar (same defect documented at length in
    # rule-answer-check.ps1). Moot for THIS script once every caller is pwsh 7 - but this
    # script's own test fixtures include a one-entry manifest, so it is written defensively.
    $manifest = @(Get-Pwsh7ManifestPaths $parsed)

    if ($manifest.Count -eq 0) {
        throw "$ManifestPath lists no files - nothing to check, and a check that silently checks nothing is a failure, not a pass (skill dev-process 1.4)."
    }

    $failures = @()
    foreach ($relPath in $manifest) {
        $fullPath = Join-Path $RepoRoot $relPath
        if (-not (Test-Path -LiteralPath $fullPath)) {
            $failures += "${relPath}: file not found at $fullPath"
            continue
        }
        $firstLine = Get-Content -LiteralPath $fullPath -TotalCount 1 -Encoding UTF8
        $shown = if ($null -eq $firstLine) { '<empty file>' } else { $firstLine }
        if ($shown -ne $script:RequiredFirstLine) {
            $failures += "${relPath}: first line is '$shown', expected '$script:RequiredFirstLine'"
        }
    }

    if ($failures.Count -gt 0) {
        Write-Host ""
        Write-Host "PWSH7 GATE FAILED (gate-canon.md Rule 1):" -ForegroundColor Red
        $failures | ForEach-Object { Write-Host "  - $_" -ForegroundColor Red }
        exit 1
    }

    Write-Host "pwsh7-requires-check: $($manifest.Count) migrated gate(s) declare '$script:RequiredFirstLine'" -ForegroundColor Green
    exit 0
}
catch {
    Write-Host ""
    Write-Host "pwsh7-requires-check.ps1 failed: $($_.Exception.Message)" -ForegroundColor Red
    exit 2
}
