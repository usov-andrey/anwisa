#Requires -Version 7
# Gate: verify-stage-id-map-check.ps1.
#
# THE DEFECT CLASS. scripts/gate-removal-notice-check.ps1 notices a gate disappearing by diffing
# four declaration lists between a PR's base and head. One of the four is the stage-id map inside
# scripts/verify.ps1 - the map Invoke-Step keys the timing summary on. A step that is not in that
# map is invisible to the notice: delete it and nothing objects, because it was never declared in
# the first place. The original measurement: four of fifteen Invoke-Step calls were missing
# from the map, and three of the four were the harness canon gates (required-reading, links, and
# the platform-free scan). The map was a hand-written list
# kept in step with the runner by eye, and it had not been.
#
# WHAT THIS CHECKS. Exactly one statement: the set of Invoke-Step titles in scripts/verify.ps1
# equals the set of scripts/gates.json "verify-stage" entries' "verifyStageTitle" values (plus the
# one title scripts/gates.json cannot carry - see "THE ONE EXEMPT TITLE" below). Both directions
# are findings:
#
#   * a step with no manifest entry - a gate that gate-removal-notice cannot see, the defect above;
#   * a manifest entry with no step - a stale declaration, which is the same defect read backwards
#     (the notice would go on believing a gate is declared long after its step is gone, and would
#     then not fire when the entry is finally tidied away).
#
# ADR-007 AC-3 RE-POINTED THIS GATE AT scripts/gates.json. Before that change, the
# comparison was against scripts/verify.ps1's own hand-written $script:stageIdMap literal, and this
# header used to argue at length for why that map could not be generated from the Invoke-Step
# calls: doing so would leave scripts/gate-removal-notice-check.ps1 with an empty set to diff at
# every commit, since a runtime-computed map is absent from the file `git show` reads. The
# re-pointing resolved that: gate-removal-notice-check.ps1 no longer depends on verify.ps1 carrying a
# literal hashtable at all - it reads scripts/gates.json directly at the historical commit instead
# (ADR-007's own Decision text: "the identical `git show` reads gates.json just as well, at the
# same historical commit" - see that check's own header). With that dependency gone, this gate
# could move to comparing against the one non-hand-written declaration that remains: gates.json's
# own "verifyStageTitle" field, the same field verify.ps1 itself now reads to build its map at
# runtime (see verify.ps1's own comment on that assignment). The division of labour is unchanged
# from before the re-pointing, only the second set moved from a literal in verify.ps1 to gates.json:
#
#   step removed, manifest entry left behind   -> THIS gate is red (divergence).
#   step added, no manifest entry              -> THIS gate is red (divergence). The AC-2 hole
#                                                 cannot silently reopen, which is the whole point:
#                                                 patching the four missing lines without this gate
#                                                 would have been a fix nobody could keep.
#   step and manifest entry removed together   -> this gate stays green (they agree), and
#                                                 gate-removal-notice fires on the id that vanished
#                                                 from gates.json, demanding a `gate-removed:` line
#                                                 in the PR body. Removing a gate still costs an
#                                                 explicit admission, exactly as intended.
#
# THE ONE EXEMPT TITLE. scripts/gates.json cannot carry the harness canon's platform-name gate's
# title or id (both name the platform this repository forbids naming under scripts/ or docs/ -
# scripts/lib/canon-gates.ps1's own $canonForbiddenTermExempt has exactly one entry, scripts/
# verify.ps1, and gates.json is under scripts/ and carries no such exemption). That one title is
# matched by SHAPE among the titles this gate finds missing from the manifest - ending in
# "-free (harness canon)" - without ever naming it, the same match-by-shape discipline this file's
# own regression test already documents for the identical reason. Exactly one such title must
# exist among the "missing from manifest" set (a count of zero or more than one is itself a
# finding, same as scripts/gates.json's own verifyStagePatternExemptions note describes for the
# id-shaped version of this exemption, retired from scripts/gates-manifest-check.ps1's own
# verify-stage leg by the same re-pointing). There is no other exemption: every other step
# added to verify.ps1 needs a real scripts/gates.json entry, no hand-maintained bypass list.
#
# THE IDENTITY CHECK (restored here). A count of shape matches proves
# only that some "-free (harness canon)" title exists, never that it is the SAME gate as before -
# swap the platform-name gate's Invoke-Step call for a different, unrelated gate whose title
# happens to end in the same suffix, and the shape count alone still reads "exactly one match,
# green". An earlier fix closed that gap the first time this check existed, as an id-shaped SHA-256
# fingerprint compared against a fixed expected value (never the literal id itself, for the same
# forbidden-term reason above) - originally living in scripts/gates-manifest-check.ps1's own
# verify-stage leg. The re-pointing moved the shape-count check across when that leg retired, but never
# rebuilt the fingerprint half on the new, title-shaped ground; docs/decisions/ADR-007-zero-copy-
# gate-execution.md is where that lapse was found and this restoration is recorded.
# Once exactly one title matches the shape, its SHA-256 hex digest is compared against
# -ExpectedFreeTitleHash; a mismatch is a distinct "PATTERN-EXEMPTION IDENTITY" finding, separate
# from the "PATTERN-EXEMPTION" count finding above so the two failure modes (wrong number of
# matches vs. right number, wrong title) are never conflated in the output.
#
# HOW IT READS THE FILES: verify.ps1's Invoke-Step titles via PowerShell's own parser, not a
# regex - `Parser::ParseFile` is what scripts/pester-gate-check.ps1 already uses for the same
# reason, a regex cannot tell an Invoke-Step call from this header's own prose mentioning one, and
# this file (like every gate script here) is mostly prose. scripts/gates.json via
# ConvertFrom-Json, same as every other consumer of that manifest.
#
# EXIT CODES, the convention every gate script here states in its own header: 0 - the two sets are
# equal (after the one exemption above); 1 - they diverge (a gate finding, every difference
# named); 2 - usage/config error: a file is missing, does not parse, carries no verify-stage
# entries, or verify.ps1 contains no Invoke-Step call at all. A run that cannot determine the
# answer is a failure, not a silent pass (skill dev-process 1.4).

[CmdletBinding()]
param(
    # The runner whose Invoke-Step calls are compared. Defaults to the real one; overridable so
    # scripts/tests/verify-stage-id-map-check.tests.ps1 can point this at throwaway fixtures,
    # the same override-for-tests pattern scripts/pester-gate-check.ps1 uses for -RepoRoot.
    [string]$VerifyScriptPath = (Join-Path $PSScriptRoot "verify.ps1"),

    # The manifest whose "verify-stage" tier is compared against. Defaults to the real one, next
    # to the real verify.ps1; overridable for the same reason as -VerifyScriptPath.
    [string]$GatesManifestPath = (Join-Path $PSScriptRoot "gates.json"),

    # SHA-256 hex digest (lowercase, UTF-8 bytes) of the one Invoke-Step title expected to match
    # the "-free (harness canon)" shape - see "THE IDENTITY CHECK" above. Never the literal title
    # itself: a hash is not the forbidden term, the same reasoning $canonForbiddenTermExempt's own
    # single exemption relies on. Overridable so scripts/tests/verify-stage-id-map-check.tests.ps1
    # can exercise a mismatch without needing to know the real title either.
    [string]$ExpectedFreeTitleHash = "d5a7c47fa50a3e72ea31059d91b64ef71194fd9528f78e6599b7d6b77b904ba1"
)

$ErrorActionPreference = "Stop"

. "$PSScriptRoot\lib\gate-scan.ps1"

# Lowercase SHA-256 hex digest of $Text's UTF-8 bytes - used only to compare the one shape-exempt
# title's identity against -ExpectedFreeTitleHash (see "THE IDENTITY CHECK" above), never to store
# or print the title itself in cleartext outside this comparison.
function Get-Sha256HexDigest([string]$Text) {
    $sha256 = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = $sha256.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($Text))
    }
    finally {
        $sha256.Dispose()
    }
    return -join ($bytes | ForEach-Object { $_.ToString('x2') })
}

# The first argument of every `Invoke-Step "<title>" { ... }` command, as written. A title built
# by expression rather than a literal string is reported as a finding rather than skipped: this
# gate cannot compare what it cannot read, and a silent skip is the failure mode it exists to
# remove.
function Get-InvokeStepTitles {
    param([System.Management.Automation.Language.Ast]$Ast, [ref]$Unreadable)

    $titles = [System.Collections.Generic.List[string]]::new()
    $commands = $Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true)
    foreach ($cmd in $commands) {
        if ($cmd.GetCommandName() -ne 'Invoke-Step') { continue }
        $first = if ($cmd.CommandElements.Count -ge 2) { $cmd.CommandElements[1] } else { $null }
        if ($first -is [System.Management.Automation.Language.StringConstantExpressionAst]) {
            $titles.Add($first.Value)
        }
        else {
            $Unreadable.Value += "line $($cmd.Extent.StartLineNumber): Invoke-Step is called with a title this gate cannot read as a literal string"
        }
    }
    return $titles
}

# scripts/gates.json's own "verifyStageTitle" values, for every entry whose "tiers" contains
# "verify-stage". Returns $null when the manifest cannot be read as a gates[] array
# at all - the same "nothing to compare against" signal Get-StageIdMapKeys used to give for a
# missing hashtable, now for a missing/unparseable manifest instead.
function Get-ManifestVerifyStageTitles {
    param([string]$Path)

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    try {
        $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
        $doc = $raw | ConvertFrom-Json
    }
    catch {
        return $null
    }
    if ($null -eq $doc.gates) { return $null }

    $titles = [System.Collections.Generic.List[string]]::new()
    foreach ($gate in @($doc.gates)) {
        if ($gate.tiers -contains 'verify-stage' -and $gate.verifyStageTitle) {
            $titles.Add([string]$gate.verifyStageTitle)
        }
    }
    # Write-Output -NoEnumerate, not a bare `return $titles`: PowerShell's output stream
    # enumerates a collection written to it, so a zero-element $titles would return NOTHING at
    # all rather than an empty collection - the caller's `$manifestTitles = Get-
    # ManifestVerifyStageTitles ...` would then capture $null off an empty-but-valid manifest,
    # indistinguishable from the genuine "manifest unreadable" case above. -NoEnumerate passes
    # $titles through as the single object it is instead.
    Write-Output -NoEnumerate $titles
}

try {
    if (-not (Test-Path -LiteralPath $VerifyScriptPath -PathType Leaf)) {
        throw "verify script not found: $VerifyScriptPath"
    }

    $tokens = $null
    $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile(
        (Resolve-Path -LiteralPath $VerifyScriptPath).ProviderPath, [ref]$tokens, [ref]$parseErrors)
    if ($parseErrors -and $parseErrors.Count -gt 0) {
        throw "$VerifyScriptPath does not parse: $($parseErrors[0].Message)"
    }

    $unreadable = @()
    $titles = Get-InvokeStepTitles -Ast $ast -Unreadable ([ref]$unreadable)
    $manifestTitles = Get-ManifestVerifyStageTitles -Path $GatesManifestPath

    if ($null -eq $manifestTitles) {
        throw "$GatesManifestPath carries no readable gates[] array with 'verify-stage' entries - without it there is nothing to compare the steps against, and gate-removal-notice-check.ps1 has nothing to diff either."
    }

    # An empty scan here would mean the parser found no steps at all - a renamed Invoke-Step, a
    # rewritten runner - and the comparison would then pass by reading nothing.
    Assert-GateScanNonEmpty -Gate 'verify-stage-id-map' -Scanned $titles.Count `
        -What 'Invoke-Step call(s) in the verify runner' `
        -Hint 'the runner stopped calling its steps through Invoke-Step, or this gate is pointed at the wrong file'

    if ($unreadable.Count -gt 0) {
        Write-Host ""
        Write-Host "FAIL: the step list cannot be read as written:" -ForegroundColor Red
        foreach ($u in $unreadable) { Write-Host "  - $u" -ForegroundColor Red }
        exit 1
    }

    $titleSet = [System.Collections.Generic.HashSet[string]]::new([string[]]$titles, [System.StringComparer]::Ordinal)
    $manifestTitleSet = [System.Collections.Generic.HashSet[string]]::new([string[]]$manifestTitles, [System.StringComparer]::Ordinal)

    $missingFromManifest = @($titles | Where-Object { -not $manifestTitleSet.Contains($_) } | Sort-Object -Unique)
    $staleInManifest = @($manifestTitles | Where-Object { -not $titleSet.Contains($_) } | Sort-Object -Unique)

    # THE ONE EXEMPT TITLE - see this file's own header. scripts/gates.json cannot name the
    # harness canon's platform-name gate, so its Invoke-Step title is always "missing from the
    # manifest" by construction; matched here by shape (ends "-free (harness canon)") rather than
    # by value, same discipline scripts/gates.json's own verifyStagePatternExemptions note and
    # this file's own regression test already use. Exactly one such title must be missing - zero
    # or more than one means the shape stopped uniquely identifying that one gate, which needs a
    # human to look, so it stays a finding rather than being silently exempted away.
    $shapeExemptPattern = '-free \(harness canon\)$'
    $shapeExemptMatches = @($missingFromManifest | Where-Object { $_ -match $shapeExemptPattern })
    $findings = @()
    if ($shapeExemptMatches.Count -ne 1) {
        $findings += ("PATTERN-EXEMPTION: expected exactly one Invoke-Step title missing from {0} to match '{1}' (the harness's own platform-name gate, exempt from gates.json by that gate's own rule), found {2}" -f $GatesManifestPath, $shapeExemptPattern, $shapeExemptMatches.Count)
    }
    else {
        # THE IDENTITY CHECK (restored) - a shape-count of exactly one
        # proves only that SOME "-free (harness canon)" title exists, never that it is the SAME
        # title as before: a swap for a different, unrelated "-free"-shaped gate would still count
        # as one match. Compare the matched title's own fingerprint against the fixed expected
        # value instead of trusting the count alone.
        $actualHash = Get-Sha256HexDigest -Text $shapeExemptMatches[0]
        if ($actualHash -ne $ExpectedFreeTitleHash) {
            $findings += ("PATTERN-EXEMPTION IDENTITY: the Invoke-Step title matching '{0}' has changed - its SHA-256 digest ({1}) does not match -ExpectedFreeTitleHash ({2}). A deliberate rename of the harness's platform-name gate updates -ExpectedFreeTitleHash's default; an unexplained mismatch is a silent substitution for a different '-free'-shaped gate, not a rename." -f $shapeExemptPattern, $actualHash, $ExpectedFreeTitleHash)
        }
    }
    $missingFromManifest = @($missingFromManifest | Where-Object { $_ -notmatch $shapeExemptPattern })

    if ($missingFromManifest.Count -eq 0 -and $staleInManifest.Count -eq 0 -and $findings.Count -eq 0) {
        Write-Host ("OK: all {0} verify step(s) are declared in {1}'s verify-stage tier (plus the one exempt title), and it declares nothing else." -f $titleSet.Count, $GatesManifestPath) -ForegroundColor Green
        exit 0
    }

    Write-Host ""
    foreach ($f in $findings) { Write-Host ("FAIL: $f") -ForegroundColor Red }
    if ($missingFromManifest.Count -gt 0) {
        Write-Host "Step(s) run by the verify runner with no verify-stage manifest entry:" -ForegroundColor Red
        foreach ($t in $missingFromManifest) { Write-Host "  - $t" -ForegroundColor Red }
        Write-Host "  These gates are invisible to scripts/gate-removal-notice-check.ps1: deleting one" -ForegroundColor Red
        Write-Host "  reddens nothing and needs no 'gate-removed:' line in the PR body." -ForegroundColor Red
    }
    if ($staleInManifest.Count -gt 0) {
        Write-Host "Manifest verify-stage entr(ies) with no step behind them:" -ForegroundColor Red
        foreach ($k in $staleInManifest) { Write-Host "  - $k" -ForegroundColor Red }
        Write-Host "  $GatesManifestPath declares a gate the runner no longer runs." -ForegroundColor Red
    }
    Write-Host ""
    Write-Host "FAIL: the verify runner's step set and $GatesManifestPath's verify-stage tier have come apart." -ForegroundColor Red
    exit 1
}
catch {
    Write-Host ""
    Write-Host "verify-stage-id-map-check.ps1 failed: $($_.Exception.Message)" -ForegroundColor Red
    exit 2
}
