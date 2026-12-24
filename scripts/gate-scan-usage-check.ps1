# Gate over gates: every declared scanning gate must call scripts/lib/gate-scan.ps1's own
# reporting functions.
#
# THE DEFECT CLASS. docs/process/gate-empty-scan.md's own "Adding a scanning gate later" section
# says a new path-scanning gate must emit the `[gate-scan]` line (via `Write-GateScanCount` or
# `Assert-GateScanNonEmpty`). That requirement lived only as prose - nothing checked it. This
# exact shape ("the rule is only text somewhere") has already failed twice in this project:
# `docs/roles/worker.md` said "no independent reviewer" in its two most prominent places and six
# worker sessions called the retired reviewer anyway - the fix there was a script
# (the review-required gate script), not more emphatic wording. This gate is the same fix
# applied to the empty-scan rule instead.
#
# WHAT COUNTS AS "DECLARED". `scripts/gates.json`'s `scanUsage: true` flag (ADR-007
# Decision item 8 - this manifest folds in what used to be the separate
# `scripts/gate-scan-declared.json`, deleted), same pattern as `scripts/pwsh7-gates.json`: a gate becomes subject to this check by being flagged there, not by scanning
# every `*-check.ps1` under scripts/ - that would silently start failing the day an unrelated
# script happens to contain neither function name for an unrelated reason (e.g. a diff-driven
# gate for which an empty result is legitimate, per this document's own "Empty is a legitimate
# result" section - those gates are deliberately NOT flagged). Widening the set is a per-gate
# decision the same as picking assertion-vs-count-only in docs/process/gate-empty-scan.md - not
# something this script infers on its own.
#
# WHAT "CALLS IT" MEANS. A literal text match for `Write-GateScanCount` or
# `Assert-GateScanNonEmpty` anywhere in the declared script's source. This is deliberately not an
# AST-level "is this actually invoked, not just mentioned in a comment" check: every real gate
# script already carries substantial prose comments (see this file), so a comment mentioning
# either function name by name would already be an extremely unusual thing to write without also
# calling it - and the mutation-proof entry for this gate proves the check catches a REAL removed
# call (prove it by deleting the real thing, not by describing the defect).
#
# EXIT CODES (same convention as pwsh7-requires-check.ps1 and every other gate here): 0 = every
# declared gate calls one of the two functions. 1 = at least one declared gate does not (a gate
# finding, named by file). 2 = usage/config error - the manifest is missing, unreadable, or
# empty; a manifest-driven gate with nothing to check is a failure, not a silent pass (skill
# dev-process 1.4, same reasoning pwsh7-requires-check.ps1 already states for its own
# manifest).
#
# Usage (defaults are the real project; -RepoRoot/-ManifestPath exist for scripts/tests
# fixtures, same override-for-tests pattern every other gate script here uses):
#   .\scripts\gate-scan-usage-check.ps1

param(
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot),
    # Unified gate manifest. Same override reason as -RepoRoot: scripts/tests/
    # gate-scan-usage-check.tests.ps1 points this at a throwaway fixture instead of the real
    # scripts/gates.json.
    [string]$ManifestPath = (Join-Path $PSScriptRoot "gates.json")
)

$ErrorActionPreference = "Stop"

$script:RequiredCallPattern = 'Write-GateScanCount|Assert-GateScanNonEmpty'

try {
    if (-not (Test-Path -LiteralPath $ManifestPath)) {
        throw "manifest not found: $ManifestPath"
    }

    $raw = Get-Content -LiteralPath $ManifestPath -Raw -Encoding UTF8
    $doc = $raw | ConvertFrom-Json
    $manifest = @($doc.gates | Where-Object { $_.scanUsage -eq $true } | ForEach-Object { $_.path })

    if ($manifest.Count -eq 0) {
        throw "$ManifestPath declares no gate with scanUsage:true - nothing to check, and a check that silently checks nothing is a failure, not a pass (skill dev-process 1.4)."
    }

    $failures = @()
    foreach ($relPath in $manifest) {
        $fullPath = Join-Path $RepoRoot $relPath
        if (-not (Test-Path -LiteralPath $fullPath -PathType Leaf)) {
            $failures += "${relPath}: file not found at $fullPath"
            continue
        }
        $content = Get-Content -LiteralPath $fullPath -Raw -Encoding UTF8
        if ($content -notmatch $script:RequiredCallPattern) {
            $failures += "${relPath}: declared a scanning gate in $ManifestPath but calls neither Write-GateScanCount nor Assert-GateScanNonEmpty"
        }
    }

    if ($failures.Count -gt 0) {
        Write-Host ""
        Write-Host "GATE-SCAN USAGE CHECK FAILED:" -ForegroundColor Red
        $failures | ForEach-Object { Write-Host "  - $_" -ForegroundColor Red }
        Write-Host ""
        Write-Host "A scanning gate that stops reporting its [gate-scan] line goes back to being" -ForegroundColor Red
        Write-Host "indistinguishable from a gate that scanned zero files - see" -ForegroundColor Red
        Write-Host "docs/process/gate-empty-scan.md." -ForegroundColor Red
        exit 1
    }

    Write-Host "gate-scan-usage-check: $($manifest.Count) declared scanning gate(s) call Write-GateScanCount/Assert-GateScanNonEmpty" -ForegroundColor Green
    exit 0
}
catch {
    Write-Host ""
    Write-Host "gate-scan-usage-check.ps1 failed: $($_.Exception.Message)" -ForegroundColor Red
    exit 2
}
