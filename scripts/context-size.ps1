# Gate on the mandatory context reading chain, per role.
#
# Design: a single flat reading list that every session reads, whatever its role, measures the
# wrong thing. It makes each role read documents it never uses, while the role documents a
# session actually reads stay outside the gate and grow without a ceiling. Measuring per role
# exposes both: what each role is forced to read, and how close each of its documents is to
# that role's ceiling.
#
# This version instead treats AGENTS.md's "Required Reading Order" as a table of per-role
# entry points (one docs/roles/<id>.md link per active role - worker, dispatcher, PM), and
# walks each one's own required reading recursively: a role document may carry its own
# "## Required Reading Order" section naming further in-repo .md files it needs (the process
# skill for both worker and dispatcher, nothing extra for PM - GAME.md/PLATFORM.md were named
# here for the worker role only historically, before that layer moved to the target game
# repository and were dropped from every role's chain) - unlike before, this descends
# past the first hop, and past however many more
# a chain grows to, not just two levels deep. Each role's total is checked against its own
# ceiling ($script:RoleCeilings below); a role missing a configured ceiling is a hard failure,
# not a silent pass - the ceiling's existence is the point (AC-3), not just its number.
#
# Carried over unchanged from the earlier flat-pool version:
#   - Per-file ceilings ($fileCeilings below) apply wherever a configured file appears in a
#     role's chain, on top of that role's total: the role total bounds what a role reads in
#     all, and a per-file ceiling stops one large reference doc from taking most of that budget
#     on its own. The entries use placeholder names (REFERENCE-A.md/REFERENCE-B.md) because
#     this repository carries no product or domain context; see $fileCeilings's own comment.
#   - AGENTS.md + CLAUDE.md are gated as the router pair (ceilings in $routerCeilings below) - everyone reads
#     them, so their cost is added to every role's total once.
#   - Every file anywhere in the traversal must resolve inside this repository and must never
#     land under worklogs/, reviews/, or proposals/ - checked for every file at
#     every depth now, not just AGENTS.md's direct links.
#   - Char counts are normalized \r\n -> \n before measuring (`.gitattributes` pins eol=lf on
#     these files, but the gate does not trust checkout state alone: a CRLF checkout would
#     otherwise inflate every count).
#   - The two parent workspace routers (<workspace>\AGENTS.md, <workspace>\personal\AGENTS.md) are
#     reported but never gated - outside this project's control (Get-AncestorDir handles a
#     shallow checkout with no such ancestor without crashing).
#
# Link resolution (new): a link found inside a file's own "Required Reading Order"
# section resolves relative to THAT FILE's own directory - the same convention
# scripts/link-check.ps1 already uses for markdown-style links - not relative to the repo
# root. AGENTS.md sits at the repo root, so its role links (`docs/roles/worker.md`, ...) are
# unaffected; a role document under docs/roles/ that links back up to a root file (`GAME.md`)
# writes that link as `../../GAME.md`, exactly as it would have to for the link to resolve on
# GitHub's own file viewer.
#
# Usage:
#   .\scripts\context-size.ps1
#
# ADR-007 consumer scope: unlike link-check.ps1,
# mojibake-check.ps1, ps1-bom-check.ps1, comment-language-check.ps1 and
# adr-status-check.ps1, this script takes no -RepoRoot and always judges the checkout it lives
# in - it is NOT wired into any consumer's ADR-007 gate set (docs/decisions/ADR-007-zero-copy-
# gate-execution.md, "Left open, deliberately"). A bare -RepoRoot fix would not be enough on
# its own: the per-link "must be docs/roles/<id>.md" rule below requires every Required Reading
# Order link to be a local role document, while a consumer may point its roles at remote
# documents and keep only its own local files there. Judging a consumer needs a rule for which
# local paths a role link may take, beyond cross-repo link resolution; see the ADR section above.

$ErrorActionPreference = "Stop"

# --- Size-ceiling enforcement ----------------------------------------------------
# History, not restated in full: the ceilings below were once suspended to a non-fatal warning
# during a bootstrap window, and role totals grew far past them with nothing red about it.
# Hard enforcement is restored: every ceiling below is reset to its measured total on
# the cleanup PR that restored this flag, plus a working margin - not the pre-suspension numbers,
# which no longer reflect what a role's required chain actually costs after that cleanup's own
# delete/move pass (see docs/process/context-budget-inventory.md for the classification and (Historical: tag anwisa-2.x-final.)
# what did/did not move). $script:SizeCeilingsSuspended stays a named, revertible switch
# (not deleted outright) so a future approved bootstrap window can suspend it again
# the same way the earlier suspension did, without reinventing the mechanism.
$script:SizeCeilingsSuspended = $false
$script:SizeViolations = [System.Collections.Generic.List[string]]::new()

# Per-file breakdown and cross-role membership, kept for the detailed over-ceiling message
# below: a role total that exceeds its ceiling is otherwise a "didn't fit"
# verdict with no "shrink by how much, which file, shared with whom" - a gap that once burned
# three CI round-trips rediscovering by bisection.
# $script:RoleFileBreakdown: roleId -> ordered list of {Display; Chars} for the router pair
# plus that role's own recursively-walked chain.
$script:RoleFileBreakdown = @{}
# $script:AllFileRoles: lowercased repo-relative file path -> HashSet of role ids that read it
# (router files are read by every role; a chain file is read by every role whose walk reaches
# it). A file present under more than one role id here is exactly a "shared file" (cases 1-4
# of the report below); a file with exactly one role id is case 5 (unaffected - no extra
# reporting).
$script:AllFileRoles = @{}

# Records a size-ceiling violation for one final report after every router, role, and pooled
# file has been measured. Warnings stay non-fatal only when $script:SizeCeilingsSuspended above
# is explicitly flipped back to $true for a future bootstrap window.
function Assert-SizeCeiling([bool]$exceeded, [string]$message) {
    if (-not $exceeded) { return }
    if ($script:SizeCeilingsSuspended) {
        Write-Host "  WARNING: $message (size ceilings suspended - not blocking)" -ForegroundColor Yellow
        return
    }
    $script:SizeViolations.Add($message)
}

$rootDir = Split-Path -Parent $PSScriptRoot

. "$PSScriptRoot\lib\required-reading.ps1"

function Get-CharCount([string]$fullPath) {
    if (-not (Test-Path -LiteralPath $fullPath)) {
        throw "Mandatory context file missing: $fullPath"
    }
    $content = Get-Content -LiteralPath $fullPath -Raw -Encoding UTF8
    if (-not $content) { return 0 }
    # Count the document, not the checkout: CRLF vs LF must not change whether the gate is
    # green. Normalize both real CRLF and the (impossible in Markdown, cheap to also cover)
    # lone-CR case down to LF before measuring.
    $normalized = $content -replace "`r`n", "`n" -replace "`r", "`n"
    return $normalized.Length
}

$forbiddenFolders = @('worklogs', 'reviews', 'proposals')

# Throws if $fullPath resolves under a forbidden folder or outside the repo.
# $describedAs is the original link text/target, used only to make the error message legible.
function Assert-PathAllowed([string]$fullPath, [string]$describedAs) {
    $segments = $fullPath -split '[\\/]' | Where-Object { $_ }
    foreach ($seg in $segments) {
        if ($forbiddenFolders -contains $seg.ToLowerInvariant()) {
            throw "required reading '$describedAs' resolves into '$seg' ($fullPath) - worklogs/, reviews/, proposals/ must never be mandatory reading (AC-1)"
        }
    }
    if (-not $fullPath.StartsWith($rootDir, [StringComparison]::OrdinalIgnoreCase)) {
        throw "required reading '$describedAs' resolves outside this repository ($fullPath) - the rule and everything it requires live in one repo; a required-reading link must not depend on state outside this repository."
    }
}

Write-Host "== Context Size Check ==" -ForegroundColor Cyan

# --- 1. Router pair: everyone reads AGENTS.md + CLAUDE.md ---------------------------------
$routerCeilings = [ordered]@{
    # Measured + margin, not a round number: the router pair is one router doc and one table
    # with no per-role prose, and every role reads it, so its ceiling stays close to its size.
    "AGENTS.md" = 1700
    "CLAUDE.md" = 100
}
$routerTotal = 0
# Every role reads both router files (see the loop below, which seeds each role's own
# breakdown with these same entries) - captured once here rather than re-measured per role.
$script:RouterFileInfos = @()
foreach ($rel in $routerCeilings.Keys) {
    $chars = Get-CharCount (Join-Path $rootDir $rel)
    $ceiling = $routerCeilings[$rel]
    Write-Host ("  {0,-20} : {1,6} chars (router, <= {2})" -f $rel, $chars, $ceiling)
    Assert-SizeCeiling ($chars -gt $ceiling) "$rel ($chars chars) exceeds its $ceiling char router ceiling (AC-2)"
    $routerTotal += $chars
    $script:RouterFileInfos += [pscustomobject]@{ Display = $rel; Chars = $chars }
}

# --- 2. Discover active roles from AGENTS.md's Required Reading Order --------------
$agentsPath = Join-Path $rootDir "AGENTS.md"
$agentsLinks = Get-FurtherReadingLinks $agentsPath
if ($null -eq $agentsLinks) {
    throw "AGENTS.md: no 'Required Reading Order' section found - context-size gate can't verify the mandatory chain"
}
if ($agentsLinks.Count -eq 0) {
    throw "AGENTS.md: 'Required Reading Order' section has no markdown links to check"
}
# Every link here must be a docs/roles/<id>.md role reference - not just "at least one",
# ALL of them: a stray non-role link would pass Assert-PathAllowed
# (it isn't in a forbidden folder, it resolves inside the repo) and then simply never be
# counted against ANY role's total, because nothing downstream walks it - a link to an
# arbitrarily large file could sit here uncounted forever, silently reopening the exact hole
# a pooled ceiling used to close. Rejecting anything that isn't docs/roles/*.md here removes
# the possibility outright, rather than trusting every future edit to keep this section role-
# links-only by convention.
foreach ($l in $agentsLinks) {
    Assert-PathAllowed $l $l
    if ($l -notmatch '[\\/]docs[\\/]roles[\\/][^\\/]+\.md$') {
        throw "AGENTS.md's Required Reading Order contains a non-role link ('$l') - every link there must be a docs/roles/<id>.md role reference; anything else would resolve and pass the folder/outside-repo checks but never be counted against any role's ceiling."
    }
}

# Unreachable by construction (round-2 review, N3): $agentsLinks is already asserted non-empty
# above, and the loop above already rejects any element that isn't a docs/roles/*.md link - so
# by the time execution reaches here, $roleLinks cannot be empty either. Kept as an explicit
# assert rather than deleted: if a future edit ever changes the loop above to filter instead of
# reject, this is the line that would need to start doing real work again.
$roleLinks = $agentsLinks
if ($roleLinks.Count -eq 0) {
    throw "AGENTS.md's Required Reading Order lists no docs/roles/*.md role reference - at least one active role's reference must be linked there"
}

# --- 3. Per-file ceilings that apply wherever a file shows up in any role's chain ---------
# Generic mechanism, no real target today: no role's own "Required Reading Order" links a file
# here yet. The feature stays because a role may need to pull in a large discover-on-demand
# reference doc that deserves its own ceiling on top of the role's pooled total. The entries
# carry placeholder names that imply no product or domain concept, since this repository
# carries no product or domain context (AGENTS.md); scripts/tests/context-size.tests.ps1's
# fixtures use the same names.
$fileCeilings = @{
    "REFERENCE-A.md" = 8000
    "REFERENCE-B.md" = 6000
}

# Ceiling per role (AC-3: the ceiling's existence is mandatory, its number is the
# implementer's call). Role id = the docs/roles/<id>.md filename, lowercased - only a role
# actually linked from AGENTS.md's own Required Reading Order is ever walked or checked here
# (see the role-discovery loop above); an entry for anything else is unreachable dead config.
#
# Reset, replacing the earlier numbers wholesale rather than
# bumping them again: those numbers had drifted so far behind measured reality (a role total
# several times its own ceiling, with the check merely warning) that
# continuing to "bump" them one increment at a time was no longer honest - the suspension
# (history above) had made the whole mechanism advisory for weeks. Each number below is this
# cleanup PR's own measured total for that role (run this gate, read the printed total) plus a
# working margin, same style earlier ceilings used before they went stale - not
# a round number chosen first, and not a return to the pre-suspension numbers, which no longer
# describe what any role's required chain actually costs after the cleanup's own delete/move pass.
#   worker     - pulls in the process skill on top of its own (largest) role document. Does
#                not pull in either $fileCeilings entry today - neither is linked from any
#                role's own chain (see $fileCeilings's own comment above).
#   dispatcher - pulls in the process skill and factory.md (whole file).
#   reviewer   - rules on a PR independently; a further, semantic (not blind-compression)
#                pass on reviewer.md itself is separate work.
# Admission rules (docs/process/context-budget-principles.md): a ceiling is never raised as
# routine work - an overage is fixed by cutting content, not by raising the ceiling. A
# temporary bump is debt with a named closing PR (Rule 3), never a permanent grant, and a
# raised ceiling is freed capacity the next PR can spend without cutting anything. A change
# that needs to add reading to a role cuts equivalent prose from the same chain first
# (pointer-to-issue instead of restated detail). A margin under 10% of a ceiling is a
# recorded decision, not a reason to raise it.
$script:RoleCeilings = @{
    "worker"     = 14500
    "reviewer"   = 5600
    # docs/roles/pm.md is linked from AGENTS.md's Required Reading Order, so the role-discovery
    # loop above walks it exactly like worker/dispatcher/reviewer and checks this ceiling the
    # normal way every run.
    "pm"         = 6600
}

# --- 4. Walk each role's chain: router total + everything the role document requires,
#        recursively (AC-4 - descends past the first hop) -----------------------------------
$roleReports = @()
foreach ($roleLink in $roleLinks) {
    $roleId = [System.IO.Path]::GetFileNameWithoutExtension($roleLink).ToLowerInvariant()

    Write-Host ""
    Write-Host ("-- role: {0} ({1}) --" -f $roleId, $roleLink) -ForegroundColor Cyan

    # Seeded with the router pair: every role's own breakdown starts with the two
    # files it shares with every other role, so a later shared-file report can find them here
    # too, not just in the recursively-walked chain below.
    $roleFiles = New-Object 'System.Collections.Generic.List[object]'
    foreach ($rf in $script:RouterFileInfos) {
        $roleFiles.Add([pscustomobject]@{ Display = $rf.Display; Chars = $rf.Chars })
        $routerKey = $rf.Display.ToLowerInvariant()
        if (-not $script:AllFileRoles.ContainsKey($routerKey)) {
            $script:AllFileRoles[$routerKey] = New-Object 'System.Collections.Generic.HashSet[string]'
        }
        [void]$script:AllFileRoles[$routerKey].Add($roleId)
    }

    $visited = New-Object 'System.Collections.Generic.HashSet[string]'
    $queue = New-Object 'System.Collections.Generic.Queue[string]'
    $queue.Enqueue($roleLink)

    $roleTotal = $routerTotal
    while ($queue.Count -gt 0) {
        $current = $queue.Dequeue()
        $key = $current.ToLowerInvariant()
        if ($visited.Contains($key)) { continue }
        [void]$visited.Add($key)

        Assert-PathAllowed $current $current
        $chars = Get-CharCount $current
        $fname = [System.IO.Path]::GetFileName($current)
        $ceiling = $fileCeilings[$fname]
        $label = if ($ceiling) { "<= $ceiling" } else { "no per-file ceiling, pooled" }
        $relForDisplay = $current.Substring($rootDir.Length).TrimStart('\', '/')
        Write-Host ("    {0,-45} : {1,6} chars ($label)" -f $relForDisplay, $chars)
        if ($ceiling) {
            Assert-SizeCeiling ($chars -gt $ceiling) "$fname ($chars chars) exceeds its $ceiling char per-file ceiling (AC-2), pulled in by role '$roleId'"
        }
        $roleTotal += $chars

        # Record this file against the role for the shared-file margin report below: the key
        # is the repo-relative path, normalized like link resolution already
        # normalizes separators, so the same file linked via a different relative spelling in
        # two roles' chains still collapses to one entry.
        $fileKey = (($relForDisplay -replace '\\', '/')).ToLowerInvariant()
        if (-not $script:AllFileRoles.ContainsKey($fileKey)) {
            $script:AllFileRoles[$fileKey] = New-Object 'System.Collections.Generic.HashSet[string]'
        }
        [void]$script:AllFileRoles[$fileKey].Add($roleId)
        $roleFiles.Add([pscustomobject]@{ Display = $relForDisplay; Chars = $chars })

        $further = Get-FurtherReadingLinks $current
        if ($null -ne $further) {
            foreach ($l in $further) {
                Assert-PathAllowed $l $l
                $queue.Enqueue($l)
            }
        }
    }
    $script:RoleFileBreakdown[$roleId] = $roleFiles

    $roleCeiling = $script:RoleCeilings[$roleId]
    if (-not $roleCeiling) {
        $script:SizeViolations.Add("role '$roleId' (from AGENTS.md's Required Reading Order) has no ceiling configured in `$script:RoleCeilings - every active role must have one (AC-3); add an entry to scripts/context-size.ps1")
    }

    Write-Host ("  {0} role total (router + its own chain): {1} chars" -f $roleId, $roleTotal) -ForegroundColor Yellow
    # The role-ceiling violation itself is not raised here: the detailed report needs every role's
    # file breakdown and cross-role membership gathered first, so the message can name shared
    # files' margins in OTHER roles too - done in the pass below, once every role has run.

    $roleReports += [pscustomobject]@{
        Role = $roleId
        Total = $roleTotal
        Ceiling = if ($roleCeiling) { $roleCeiling } else { "unconfigured" }
    }
}

# --- 4b. Detailed over-ceiling report -----------------------------------
# Before this report, an over-ceiling role only got "role 'X' total (T chars) exceeds its C char
# ceiling" - true, but it answers "did it fit", not "by how much, which file, and who else
# pays for editing it" - the exact three questions one incident (GOALS.md) spent three CI
# round-trips answering by bisection. Every role has now been walked
# (loop above), so $script:RoleFileBreakdown and $script:AllFileRoles are complete for all of
# them - safe to build the cross-role shared-file report now, not per-role as it goes.
$roleReportByRole = @{}
foreach ($r in $roleReports) { $roleReportByRole[$r.Role] = $r }

foreach ($r in $roleReports) {
    if ($r.Ceiling -eq "unconfigured") { continue }
    if ($r.Total -le $r.Ceiling) { continue }
    $over = $r.Total - $r.Ceiling

    $breakdown = $script:RoleFileBreakdown[$r.Role]
    $fileLines = ($breakdown | ForEach-Object { "$($_.Display) ($($_.Chars) chars)" }) -join "; "
    $msg = "role '$($r.Role)' total ($($r.Total) chars) exceeds its $($r.Ceiling) char ceiling by $over chars - shrink by $over chars. Chain: $fileLines."

    # Shared-file margins: for every file in this role's own chain that ALSO shows up in
    # another role's chain (cases 1-4 - GOALS.md across pm/
    # dispatcher, the dev-process skill across worker/dispatcher, the router pair across
    # every role), report the remaining margin (ceiling - total) for every role that reads
    # it - editing that file spends margin in all of them at once, not just this role. A file
    # read by only this one role is skipped: nothing shared to report.
    $sharedLines = @()
    $seenKeys = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($f in $breakdown) {
        $fkey = (($f.Display -replace '\\', '/')).ToLowerInvariant()
        if ($seenKeys.Contains($fkey)) { continue }
        [void]$seenKeys.Add($fkey)

        $rolesForFile = $script:AllFileRoles[$fkey]
        if ($null -eq $rolesForFile -or $rolesForFile.Count -le 1) { continue }

        $perRole = @()
        foreach ($otherRoleId in ($rolesForFile | Sort-Object)) {
            $otherReport = $roleReportByRole[$otherRoleId]
            if ($null -eq $otherReport -or $otherReport.Ceiling -eq "unconfigured") { continue }
            $otherMargin = $otherReport.Ceiling - $otherReport.Total
            $perRole += "$otherRoleId margin $otherMargin"
        }
        if ($perRole.Count -gt 0) {
            $sharedLines += "$($f.Display) is also required by: $($perRole -join ', ')"
        }
    }
    if ($sharedLines.Count -gt 0) {
        $msg += " Shared files: " + ($sharedLines -join "; ") + "."
    }

    $script:SizeViolations.Add($msg)
}

Write-Host ""
foreach ($r in $roleReports) {
    Write-Host ("  {0,-12} : {1,6} / {2,6} chars" -f $r.Role, $r.Total, $r.Ceiling) -ForegroundColor Yellow
}

# --- 5. Reported-only total: parent workspace routers, never gated -----------------------
# <workspace>\AGENTS.md and <workspace>\personal\AGENTS.md are not required-reading links - they're fixed
# workspace paths this script has always also measured, so a per-role reduction claim can't
# hide behind counting only the project's own files. Soft by construction: `Test-Path` first,
# no throw either way, so this reporting never depends on external state for pass/fail - only
# for what number gets printed alongside the gated ones.
#
# Getting there needs 2-3 nested `Split-Path -Parent` calls above $rootDir. A
# checkout with no great-grandparent in its path (depth <= 2 from the disk root - e.g. a repo
# cloned directly to `D:\repo`) runs out of ancestors partway through. `Split-Path -Parent`
# returns an empty string once it reaches the drive root instead of throwing, but a NEXT
# `Split-Path -Parent` call on that empty string, or a `Join-Path` that receives it, both throw
# ("Cannot bind argument ... because it is an empty string") - confirmed by direct
# reproduction, not by reading the cmdlet docs. Get-AncestorDir walks the chain itself and
# stops (returning $null) the moment a step would go under the drive root, so a shallow
# checkout hits the same soft "not present, don't report it" path this section already takes
# for a missing file, instead of an unhandled exception.
function Get-AncestorDir([string]$path, [int]$levels) {
    $current = $path
    for ($i = 0; $i -lt $levels; $i++) {
        if ([string]::IsNullOrEmpty($current)) { return $null }
        $parent = Split-Path -Parent $current
        if ([string]::IsNullOrEmpty($parent)) { return $null }
        $current = $parent
    }
    return $current
}

$parentRouters = @()
$personalDir = Get-AncestorDir $rootDir 2   # personal/AGENTS.md
if ($personalDir) { $parentRouters += (Join-Path $personalDir "AGENTS.md") }
$workspaceDir = Get-AncestorDir $rootDir 3   # <workspace>\AGENTS.md
if ($workspaceDir) { $parentRouters += (Join-Path $workspaceDir "AGENTS.md") }

$parentChars = 0
foreach ($p in $parentRouters) {
    if (Test-Path -LiteralPath $p) {
        $chars = Get-CharCount $p
        $parentChars += $chars
        Write-Host ("  {0,-45} : {1,6} chars (parent router, not gated)" -f $p, $chars)
    }
}

# The informational "full session chain" uses the LARGEST role total (in practice, the
# dispatcher role today - it pulls in the process skill plus the whole of factory.md) rather
# than a single pooled number: with per-role ceilings there is no one "the" gated total any
# more, and the biggest chain any real session reads is the more honest number to warn on
# (same 25,000 threshold as the old pooled check). Which role holds this title is not pinned to any one role by
# construction - it is whichever role's chain measures largest on a given run.
$maxRoleTotal = ($roleReports | Measure-Object -Property Total -Maximum).Maximum
$fullSessionChain = $maxRoleTotal + $parentChars
Write-Host ("Full session chain (largest role + parent workspace routers): {0} chars (informational - outside this project's control, no ceiling set by AC-2)" -f $fullSessionChain) -ForegroundColor DarkYellow

$fullChainWarnThreshold = 25000
if ($fullSessionChain -gt $fullChainWarnThreshold) {
    Write-Host ("   WARNING: full session chain ({0} chars) is over {1} - not gated, but this number now has no owner if nobody reads this line. Worth a look at the parent routers." -f $fullSessionChain, $fullChainWarnThreshold) -ForegroundColor Yellow
}

if ($script:SizeViolations.Count -gt 0) {
    Write-Host ""
    Write-Host ("context-size violations ({0}):" -f $script:SizeViolations.Count) -ForegroundColor Red
    foreach ($violation in $script:SizeViolations) {
        Write-Host ("  - {0}" -f $violation) -ForegroundColor Red
    }
    throw "context-size found $($script:SizeViolations.Count) violation(s); see the complete list above"
}

if ($script:SizeCeilingsSuspended) {
    Write-Host "   ok (size ceilings suspended - see WARNING lines above for any overflow; non-size checks still enforced: no required reading under worklogs/reviews/proposals, links resolve inside the repo, every role has a configured ceiling)" -ForegroundColor Green
}
else {
    Write-Host "   ok (every role's total <= its own ceiling; no required reading under worklogs/reviews/proposals)" -ForegroundColor Green
}
