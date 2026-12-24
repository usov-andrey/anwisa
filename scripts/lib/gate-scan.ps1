# Empty-scan reporting for path-scanning gates.
#
# THE DEFECT CLASS. A gate that scanned ZERO files reports exactly what a gate that found no
# violations reports: "ok". From outside - a CI log, a green check on a PR page - the two are
# indistinguishable. Every gate here that walks a file set has the same shape:
#
#     foreach ($rel in $candidates) {
#         $full = Join-Path $RepoRoot $rel
#         if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { continue }   # silent skip
#         ...
#     }
#     Write-Host 'ok: no violation found'; exit 0
#
# The `continue` is deliberate and safe as long as ONE path can go missing. It stops being safe
# the moment EVERY path can go missing at once - a scope directory that moved, a `git ls-files`
# pathspec that no longer matches anything, a repository root resolved one level too high. Then
# the loop body never runs, `$violations` stays empty, and the gate reports success having read
# nothing. The recorded instance that made this visible was found only by luck:
# the gate's OWN test expected two violations in a fixture and did not get them. Nothing in the
# gate's output would have said so.
#
# WHY IT MATTERS BEYOND ONE GATE (dispatcher comment 2026-08-26). Splitting this
# repository into a game repo and a Dark Factory repo is a mass file move: every path changes at
# once, and the new repository has a different root. That is precisely the condition under which
# a path-scanning gate finds nothing - so at the exact moment the gates matter most, this whole
# class of them can go green while reading nothing, and nobody would learn it from the log.
#
# WHAT THIS FILE PROVIDES.
#
#   Write-GateScanCount   - prints one canonical, greppable line with the number of items the
#                           gate ACTUALLY read. Use it in a gate where an empty set is a
#                           legitimate outcome (a diff touched no guarded file, a tracker query
#                           matched no PR). The number becomes visible either way; only the
#                           verdict differs.
#
#   Assert-GateScanNonEmpty - the same line, plus: zero scanned items terminate the gate with a
#                           named reason and exit code 2. Use it in a gate whose scope can never
#                           legitimately be empty in this repository (there is always at least
#                           one tracked .ps1 file, at least one markdown document, at least one
#                           ADR).
#
# The choice between the two is per gate, recorded in docs/process/gate-empty-scan.md - not left
# to whoever reads the script next.
#
# SCANNED, NOT CANDIDATE. `-Scanned` must be the count of items the gate actually opened and
# examined, never the size of the candidate list it started from. Those two numbers diverge
# exactly in the failure this file exists to catch: `git ls-files` returns 173 paths, every one
# of them fails to resolve, and a gate printing the candidate count still says "Scanning 173
# file(s)" while reading none. Pass both (`-Candidates` is optional) and the log shows the gap.
#
# EXIT CODE 2, not 1. Same convention every gate script here already states in its own header:
# 1 = a real finding, 2 = the run could not determine the answer (usage/config error). A gate
# with an empty scope has not found that the repository is clean; it has failed to look. Skill
# dev-process 1.4: a check that cannot determine the answer is a failure, not a skip.
#
# Dot-sourced as: . "$PSScriptRoot/lib/gate-scan.ps1"   (from scripts/*.ps1)

# One machine-readable line per scanning gate. Fixed key=value shape on purpose: it is meant to
# be grepped out of a CI log across every gate in one pass, which a prose sentence is not.
#
# Emitted through Write-Host rather than the output stream: every caller is a gate script whose
# stdout is a human/CI log, not a pipeline someone consumes - the same choice all the gates here
# already make for their own "Scanning N file(s)" lines.
function Write-GateScanCount {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Gate,
        [Parameter(Mandatory = $true)][int]$Scanned,
        [Parameter(Mandatory = $true)][string]$What,
        [int]$Candidates = -1
    )

    $candidateText = if ($Candidates -ge 0) { [string]$Candidates } else { 'n/a' }
    Write-Host ("[gate-scan] gate={0} what={1} candidates={2} scanned={3}" -f $Gate, $What, $candidateText, $Scanned)
}

# Same line, then the assertion. Terminates the calling script with exit 2 when nothing was
# scanned - `exit` inside a dot-sourced function ends the SCRIPT, which is what is wanted here:
# there is no useful work left for a gate that read nothing, and returning a flag for the caller
# to check would reintroduce exactly the silent-skip shape this file exists to remove.
#
# $Hint is the gate-specific half of the message ("the scope directory scripts/tests moved or
# was renamed"). The generic half - what an empty scan means and why it is not a pass - is
# written once, here.
function Assert-GateScanNonEmpty {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Gate,
        [Parameter(Mandatory = $true)][int]$Scanned,
        [Parameter(Mandatory = $true)][string]$What,
        [int]$Candidates = -1,
        [string]$Hint = ''
    )

    Write-GateScanCount -Gate $Gate -Scanned $Scanned -What $What -Candidates $Candidates
    if ($Scanned -gt 0) { return }

    Write-Host ''
    Write-Host ("EMPTY SCAN: gate '{0}' examined 0 {1}." -f $Gate, $What) -ForegroundColor Red
    if ($Candidates -gt 0) {
        Write-Host ("It had {0} candidate(s) and resolved none of them - the candidate list and the" -f $Candidates) -ForegroundColor Red
        Write-Host 'scanned set have come apart, which is the path-resolution failure itself, not an' -ForegroundColor Red
        Write-Host 'empty repository.' -ForegroundColor Red
    }
    Write-Host 'A gate that read nothing reports the same "ok" as a gate that found no violation,' -ForegroundColor Red
    Write-Host 'so this is a failure, not a pass (skill dev-process 1.4).' -ForegroundColor Red
    if ($Hint) {
        Write-Host ''
        Write-Host ("Likely cause: {0}" -f $Hint) -ForegroundColor Red
    }
    Write-Host ''
    Write-Host 'If this scope is now legitimately empty, that is a decision to record in' -ForegroundColor Red
    Write-Host 'docs/process/gate-empty-scan.md - switch this gate to Write-GateScanCount and say' -ForegroundColor Red
    Write-Host 'why there. Do not delete the assertion silently.' -ForegroundColor Red
    exit 2
}
