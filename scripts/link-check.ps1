# Link Check (TASK-013 AC-3): dangling references never happen silently again.
#
# Why this exists: ADR-001/002/003/005 argued their decisions through `AI_WORKFLOW.md`, and a
# context cleanup deleted that file. A dangling reference is
# worse than a stale document - a stale document can be read and disbelieved, a dangling
# reference doesn't resolve at all, silently turning "decision justified by X" into "decision
# justified by nothing". This gate makes that class of defect a build failure instead of
# something the next agent rediscovers by hand.
#
# Two kinds of reference are checked, per TASK-013 AC-3:
#   1. Relative markdown links: `[text](target)` - any target, not just docs/scripts/src, but
#      http(s):// and mailto: links are skipped (nothing to resolve locally), and same-file
#      anchors (`#section`) are skipped too.
#   2. Inline code paths: a backtick span whose content starts with `docs/`, `scripts/`, or
#      `src/` - e.g. `` `docs/decisions/ADR-001-test-runner.md` ``. A BARE filename in
#      backticks (`` `AI_WORKFLOW.md` ``, no path prefix) is deliberately NOT checked here: it
#      isn't a resolvable path (which directory?), and TASK-013 AC-2 already closed every one
#      of those by hand - this gate only has to stop a NEW one from reappearing as an actual
#      broken path, which is exactly the docs/scripts/src-prefixed form.
#
# Referencing a file that is a real path IN ANOTHER REPOSITORY: neither form above
# can express "this path exists, but not in this tree" - a bare relative path always resolves
# against THIS checkout, so a genuine cross-repo reference (e.g. an external
# docs/process/sample-contract.md absent from anwisa) is indistinguishable from a typo without a marker. The chosen marker is a leading
# `<repo>:` scheme, the same shape a URI scheme takes (`example:docs/process/sample-contract.md`),
# in EITHER form - `` `example:docs/process/sample-contract.md` `` in backticks, or
# `[text](example:docs/process/sample-contract.md)` as a markdown link. `<repo>` is a free-form
# short label chosen by the author (there is no registry of consumer-repo aliases anywhere in
# this repository - docs/process/target-repo-identity-inventory.md AC-3 confirms none exists, and (Historical: tag anwisa-2.x-final.)
# this gate does not start one either); the gate does not validate which repo it names, only that
# a scheme prefix is present. Both `Resolve-MarkdownTarget` and `Resolve-InlineTarget` below treat
# any target matching `Test-CanonExternalTarget` as "not a local path to resolve" - that function
# lives in scripts/lib/canon-gates.ps1 (dot-sourced above) and is the SAME function the "links
# (harness canon)" gate already uses, not a parallel copy of its regex - one rule, so the two link
# gates agree on what counts as external instead of a form that passes one and fails the other.
# Plain prose with no markup at all (unmarked plain text already passed)
# still works too, and stays fine for a one-off mention, but a `<repo>:`-prefixed reference is now
# the ONE recommended form for a link or inline-code span that specifically means "this path, in
# that other repository" - see `Test-CanonExternalTarget` in scripts/lib/canon-gates.ps1 for the
# exact rule.
#
# Both forms tolerate a trailing GitHub-style line anchor (`#L42`, `#L258-L263`) and an
# inline-path trailing line spec (`:27`, `:29,42`) - stripped before the existence check, not
# validated further (AC-3 only asks "resolves to an existing file", not "line N exists").
#
# Ratchet (AC-3, same mechanic as TASK-007's architecture/baseline.json - AE008 in
# scripts/architecture-eval/rules.ps1's Invoke-Baseline): every violation gets a stable
# fingerprint (rule + source file + target, NOT the line number - a line shifting because of an
# unrelated edit above it must not flip a legacy violation to "new"). A violation whose
# fingerprint is already in link-check-baseline.json is legacy debt and stays green; anything
# else is new and fails the gate. Since TASK-016, each baseline entry also
# carries a `count` - how many occurrences of that fingerprint were known at baseline time. A
# fingerprint already being legacy does not make EVERY occurrence of it legacy: the Nth new,
# independent occurrence past the baselined count still fails the gate (Invoke-LinkBaseline).
#
# This is scoped by FINGERPRINT NOVELTY, not by which source file changed in the diff - the two
# usually coincide (an edited file is where a new dangling reference typically appears), but they
# are not the same thing, and the gate is the stricter of the two on purpose: deleting a file
# that GAME.md (say) already links to makes that link's fingerprint appear for the first time and
# fails the gate, even though GAME.md itself was not touched in that diff. Reviewed and confirmed
# live during review by deleting architecture/adr-divergences.md, which turned
# GAME.md:65 red without GAME.md being part of the change.
#
# Usage:
#   .\scripts\link-check.ps1                  # gate: exit 1 if any NEW violation exists
#   .\scripts\link-check.ps1 -WriteBaseline    # (re)write the baseline from the current state -
#                                               # an owner/agent decision made in its own commit,
#                                               # never a side effect of a passing run.

[CmdletBinding()]
param(
    [string]$RepoRoot,
    [string]$BaselinePath,
    [string[]]$Scope,
    [switch]$WriteBaseline
)

$ErrorActionPreference = 'Stop'

. "$PSScriptRoot/lib/gate-scan.ps1"
# Test-CanonExternalTarget (the "<repo>:path" / URI-scheme check) is shared with the "links
# (harness canon)" gate rather than reimplemented here - see the `<repo>:` marker comment block above.
. "$PSScriptRoot/lib/canon-gates.ps1"
# Get-ScopeFiles below reads its `/**` directories through this: the gate's own
# invariant is about dangling references from TRACKED documents, and a raw filesystem walk
# cannot tell a committed .md file from an untracked one sitting in the same working tree.
. "$PSScriptRoot/lib/tracked-scan.ps1"
. "$PSScriptRoot/lib/legacy-env.ps1"

if (-not $RepoRoot) { $RepoRoot = Split-Path -Parent $PSScriptRoot }
$RepoRoot = (Resolve-Path -LiteralPath $RepoRoot).Path.TrimEnd('\', '/')

if (-not $BaselinePath) { $BaselinePath = Join-Path $PSScriptRoot 'link-check-baseline.json' }

# AC-3's own scope line: AGENTS.md, CLAUDE.md, GAME.md, PLATFORM.md, docs/decisions/**,
# docs/tasks/**, docs/handoffs/**, scripts/timings.md. worklogs/, reviews/, proposals/ are out
# of scope by construction - they are simply never in this list (skill dev-process
# §6.1: written once, not required reading, a reference in them is correct for its date and is
# not this gate's business).
#
# docs/handoffs/** and scripts/timings.md were NOT in this list until TASK-016:
# TASK-013 AC-2 hand-fixed dangling AI_WORKFLOW.md references in exactly those two locations,
# but nothing gated them against a new one reappearing. Widened here.
#
# Widened again: the individual docs/decisions/**, docs/tasks/**, docs/handoffs/**
# entries are replaced by a single docs/** - the finding that motivated this was
# a docs/process/ page (not in any of the three, so out of scope) describing a
# machine-guarded resource through `` `scripts/tests/publish.tests.ps1` ``, a file deleted at
# the repo split; the doc kept asserting the resource was guarded, by a script that no
# longer existed, and nothing caught it because docs/process/** had never been in scope. The
# inline-code checker below already resolves any `` `docs/...`/`scripts/...`/`src/...` `` span
# against the tree regardless of which subdirectory it lives in - the gap was purely in which
# files got scanned, not in what the scanner could recognize. worklogs/ and reviews/ do not
# exist in this repository (worklogs retired, reviews never lived under docs/); proposals/
# is a top-level directory, not under docs/, so it stays out of scope unchanged.
if (-not $Scope) {
    $Scope = @('AGENTS.md', 'CLAUDE.md', 'GAME.md', 'PLATFORM.md', 'docs/**', 'scripts/timings.md')
}

function Get-NormalizedPath([string]$path) {
    return ($path -replace '\\', '/').ToLowerInvariant()
}

# Slash-only normalization, deliberately WITHOUT the ToLowerInvariant() above. Get-NormalizedPath
# is a comparison/fingerprint key (fingerprint hashing, Get-RelativeToRepo) and is correct to
# lowercase for that purpose - filesystems in general, and case-sensitive ones (Linux ext4) in
# particular, don't care about case for equality-of-intent comparisons. But Get-ScopeFiles' output
# is not a comparison key: Find-LinkViolations joins it straight onto $repoRoot and hands the
# result to `Get-Content -LiteralPath`. On a case-INsensitive filesystem
# (Windows/macOS) a lowercased `agents.md` transparently resolves to the real `AGENTS.md` on disk,
# which is exactly how this bug stayed invisible until a real Linux run hit
# `Get-Content -LiteralPath .../agents.md` for a file that is actually named AGENTS.md and threw
# "Cannot find path ... because it does not exist." Get-ScopeFiles must therefore return the
# ORIGINAL-CASE relative path - only the slash direction needs normalizing, since every other path
# in this file after the OS-Join-Path step is `/`-separated.
function Get-NormalizedSlashes([string]$path) {
    return ($path -replace '\\', '/')
}

# Same construction as scripts/architecture-eval/rules.ps1's Get-Fingerprint: SHA256 over
# fields joined with [char]1 (not a PS 6+ `u{1}` escape - Windows PowerShell 5.1 does not
# recognize it and CI runs pwsh, so the two engines would hash differently otherwise). Line
# number is deliberately NOT part of the material - AC-4 TASK-007's stability guarantee (an
# unrelated edit shifting a line above must not flip a legacy violation to "new") applies here
# unchanged; TASK-016 does not reopen it.
#
# FORMERLY A KNOWN GAP: because the
# line number isn't part of the fingerprint, a SECOND occurrence of the exact same broken
# (source, target) pair used to collide with the already-baselined fingerprint and pass green,
# even though it was a textually new addition - the gate only distinguished new (source,
# target) *pairs*, not new *occurrences* of an already-known pair. Fixed WITHOUT touching this
# fingerprint's material (still rule+source+target, still no line number): Invoke-LinkBaseline
# below now separately tracks, per fingerprint, how many occurrences the baseline captured
# (baseline entry's `count` field) versus how many the current scan finds. When the current
# count exceeds the baselined count, the excess is new - see Invoke-LinkBaseline. AE008 in
# scripts/architecture-eval/rules.ps1 got the mirrored fix in the same PR (same `count` field on
# architecture/baseline.json entries, same "current occurrences > baselined count" rule).
function Get-LinkFingerprint([string]$rule, [string]$sourcePath, [string]$targetPath) {
    $sep = [string][char]1
    $material = @($rule, (Get-NormalizedPath $sourcePath), (Get-NormalizedPath $targetPath)) -join $sep
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($material)
        $hash = $sha.ComputeHash($bytes)
        return ([BitConverter]::ToString($hash) -replace '-', '').ToLowerInvariant()
    }
    finally { $sha.Dispose() }
}

function Get-ScopeFiles([string]$repoRoot, [string[]]$scope) {
    $files = New-Object System.Collections.Generic.List[string]
    foreach ($entry in $scope) {
        if ($entry.EndsWith('/**')) {
            $dirRel = $entry.Substring(0, $entry.Length - 3)
            Get-TrackedFiles -RepoRoot $repoRoot -ScopeRelative $dirRel -Filter '*.md' | ForEach-Object {
                $rel = $_.FullName.Substring($repoRoot.Length + 1)
                $files.Add((Get-NormalizedSlashes $rel))
            }
        }
        else {
            $full = Join-Path $repoRoot ($entry -replace '/', '\')
            if (Test-Path -LiteralPath $full) {
                $files.Add((Get-NormalizedSlashes $entry))
            }
        }
    }
    return @($files | Sort-Object -Unique)
}

# Strips a trailing GitHub-style line anchor (#L42, #L258-L263) or same-file anchor (#section).
# Returns $null if the whole target was just an anchor (nothing to resolve).
function Remove-Anchor([string]$target) {
    $idx = $target.IndexOf('#')
    if ($idx -eq 0) { return $null }
    if ($idx -gt 0) { return $target.Substring(0, $idx) }
    return $target
}

# Resolves a markdown link target `[text](target)` found in $sourceRelPath. Returns $null for
# targets that are not local paths to check (external URLs, same-file anchors).
# A handful of path-illegal characters (*, ?, ", <, >, |) show up in this repo's prose
# for reasons that are not "a reference to one specific file": glob patterns (`src/**`,
# `scripts/tests/*.tests.ps1`) describing a class of files, not a path GetFullPath can resolve.
# Those are not this gate's business - AC-3 checks that a reference to an existing file
# resolves, not that a glob pattern is non-empty. $null here means "not a checkable path",
# same as an external URL or anchor-only target.
#
# The six are listed HERE, by hand, instead of being inherited from GetInvalidPathChars().
# That call is platform-dependent: on Windows it returns ", <, >, | plus the
# control characters, but on macOS/Linux it returns NUL and nothing else (verified on mac,
# pwsh 7.6.4, 2026-08-14). Inheriting it meant the gate filtered a different set of targets
# depending on which machine ran it - prose containing `|` or `<` in a link target passed
# silently on Windows and turned into LINK001 on macOS, for a reason that has nothing to do
# with the contents of the repository. That is a known defect class: a gate
# whose verdict depends on OS path normalization rather than on what is written in the file.
# GetInvalidPathChars() is still unioned in, so Windows keeps its control characters too - the
# six named here are simply no longer conditional on the runtime supplying them.
[char[]]$script:IllegalPathChars = @([System.IO.Path]::GetInvalidPathChars()) +
    @([char]'*', [char]'?', [char]'"', [char]'<', [char]'>', [char]'|')

function Test-HasIllegalPathChars([string]$path) {
    return ($path.IndexOfAny($script:IllegalPathChars) -ge 0)
}

# A bare `:` past this point (after anchor and line-spec stripping) means a line-spec form this
# script does not yet know how to strip slipped through - `Path.GetFullPath` behaves
# inconsistently across .NET runtimes for a colon outside the drive-letter position (.NET
# Framework/Windows PowerShell 5.1 throws; .NET Core/pwsh does not, silently normalizing it into
# a literal path segment instead). Relying on that throw to filter it out is exactly how one
# such case (`:12-27`, a hyphen range) passed clean locally under `powershell.exe` and only
# failed in CI's `pwsh` (first CI run). None of this repo's own paths are
# ever Windows-drive-absolute, so any surviving colon here is always "not a checkable path" -
# treating it as such is a deterministic, engine-independent decision instead of a caught
# exception.
function Test-HasStrayColon([string]$path) {
    return ($path.IndexOf(':') -ge 0)
}

# A target beginning with a URI-style scheme (one letter, then letters/digits/+/./-,
# then `:`) names a path in ANOTHER repository, not this one - e.g.
# `example:docs/process/sample-contract.md` points at an external file of that name, which this
# gate must never try to resolve against anwisa's own tree. `Test-CanonExternalTarget` in
# scripts/lib/canon-gates.ps1 (dot-sourced above) is used directly here rather than reimplemented
# under a second name - a scheme-prefixed target already has one settled meaning in this
# repository ("not a local path" - it is why `https://` and `mailto:` already skip below), and
# this gate reuses that meaning, and the actual function that defines it, instead of a parallel
# copy that could quietly drift out of agreement with the "links (harness canon)" gate the next
# time either one is edited. Deliberately checked explicitly in BOTH resolvers below, even where
# the surrounding checks (Test-HasStrayColon for a markdown target, the docs/scripts/src prefix
# match for an inline one) already happen to skip a scheme-prefixed target today: the explicit
# check is what makes that skip a documented, tested feature instead of an accident of two
# unrelated rules.

# Prose in this repo sometimes shows link SYNTAX as an example rather than writing a link:
# ADR-005 §"3." literally contains a backtick-wrapped `[...](...)` to say "no markdown link to
# AI_WORKFLOW.md is left". $mdLinkRegex cannot tell an example from a link and hands `...` on as
# a target. On Windows that was harmless purely by accident of Win32 path canonicalization -
# trailing dots are stripped, so `<repo>/docs/decisions/...` collapsed back onto the
# docs/decisions directory itself, Test-Path was true, and no violation was recorded. POSIX has
# no such rule: `...` is an ordinary directory name, nothing is there, and the identical prose
# turned the gate red on macOS. Same reasoning standard as Test-HasStrayColon above -
# decide "not a checkable path" deterministically here instead of leaning on one runtime's path
# normalization (or a caught exception) to make the case disappear on one OS and not the other.
#
# The line is drawn per SEGMENT, not over the whole target, because `.` and `..` ARE real path
# segments this gate must keep resolving (`./x.md`, `../decisions/ADR-001-test-runner.md` are
# checked exactly as before). A segment made of nothing but dots and at least three of them -
# or of U+2026, the one-character ellipsis the same prose also uses - is never a path in
# this repo, it is always an author writing "and so on". Per-segment also covers the
# `docs/.../x.md` spelling, which a whole-target-is-dots rule would miss. A merely dot-CONTAINING
# filename (`..foo`, `x...md`) is not a placeholder and stays checked; only an all-dots segment
# is skipped. `<...>` needs nothing extra: Resolve-MarkdownTarget already unwraps CommonMark's
# `<>` form before this runs, so it arrives here as plain `...`.
#
# The ellipsis is spelled [char]0x2026 rather than as a literal: this file has no BOM, and
# Windows PowerShell 5.1 reads a BOM-less .ps1 in the ANSI codepage, which would mangle a
# non-ASCII literal in executable code (harmless in the comments above, not in a char set).
[char[]]$script:PlaceholderSegmentChars = @([char]'.', [char]0x2026)

function Test-HasPlaceholderSegment([string]$path) {
    foreach ($segment in ($path -split '[\\/]')) {
        if ($segment.Length -eq 0) { continue }
        if ($segment -eq '.' -or $segment -eq '..') { continue }
        if ($segment.Trim($script:PlaceholderSegmentChars).Length -eq 0) { return $true }
    }
    return $false
}

function Resolve-MarkdownTarget([string]$raw, [string]$sourceRelPath, [string]$repoRoot) {
    $t = $raw.Trim()
    if ($t -match '^(https?://|mailto:)') { return $null }
    # A `<repo>:path` cross-repo reference (see Test-CanonExternalTarget above) is
    # never a local path either, same as http(s)/mailto above - checked explicitly, ahead of
    # Test-HasStrayColon below, so this stays true regardless of what that unrelated check does.
    if (Test-CanonExternalTarget $t) { return $null }
    # `<path with spaces.md>` - CommonMark's escape for a target containing whitespace.
    if ($t.StartsWith('<') -and $t.EndsWith('>') -and $t.Length -ge 2) {
        $t = $t.Substring(1, $t.Length - 2)
    }
    $t = Remove-Anchor $t
    if ([string]::IsNullOrEmpty($t)) { return $null }
    $t = $t.Trim()
    if ([string]::IsNullOrWhiteSpace($t)) { return $null }
    if (Test-HasIllegalPathChars $t) { return $null }
    if (Test-HasStrayColon $t) { return $null }
    if (Test-HasPlaceholderSegment $t) { return $null }

    $sourceFull = Join-Path $repoRoot ($sourceRelPath -replace '/', '\')
    $sourceDir = Split-Path -Parent $sourceFull
    try {
        return [System.IO.Path]::GetFullPath((Join-Path $sourceDir $t))
    }
    catch {
        return $null
    }
}

# Resolves an inline-code path `` `docs/...` `` / `` `scripts/...` `` / `` `src/...` `` -
# always repo-root relative (that is how every such reference in this repo is actually
# written, regardless of which file it appears in - confirmed against docs/decisions/**,
# docs/tasks/** during TASK-013 AC-2). Returns $null if $content is not one of the three
# prefixes, or resolves to nothing after stripping trailers.
function Resolve-InlineTarget([string]$content, [string]$repoRoot) {
    $t = $content.Trim()
    # A `<repo>:path` cross-repo reference (see Test-CanonExternalTarget above) is
    # never a local path - checked explicitly, ahead of the docs/scripts/src prefix match below,
    # so this stays true regardless of whether that prefix match's own shape ever widens.
    if (Test-CanonExternalTarget $t) { return $null }
    if ($t -notmatch '^(docs|scripts|src)/') { return $null }
    # Trailing line spec: `:27`, `:29,42`, `:12-27` (found live in
    # docs/tasks/TASK-007-architecture-eval.md:30 - a hyphen range, not just a comma list).
    # Windows PowerShell 5.1's [System.IO.Path]::GetFullPath (.NET Framework) throws on the
    # colon left behind by an unstripped range and the surrounding try/catch swallowed it,
    # which is exactly how this bug passed locally and only surfaced in CI's `pwsh` (.NET Core,
    # whose GetFullPath is more permissive and does not throw on the same malformed path) -
    # a difference between engines, not between repos, as a CI run showed.
    $t = $t -replace ':[0-9]+([,-][0-9]+)*$', ''
    $t = Remove-Anchor $t
    if ([string]::IsNullOrEmpty($t)) { return $null }
    $t = $t.Trim()
    if ([string]::IsNullOrWhiteSpace($t)) { return $null }
    if (Test-HasIllegalPathChars $t) { return $null }
    if (Test-HasStrayColon $t) { return $null }
    if (Test-HasPlaceholderSegment $t) { return $null }

    try {
        return [System.IO.Path]::GetFullPath((Join-Path $repoRoot ($t -replace '/', '\')))
    }
    catch {
        return $null
    }
}

function Get-RelativeToRepo([string]$repoRoot, [string]$fullPath) {
    if ($fullPath.StartsWith($repoRoot, [StringComparison]::OrdinalIgnoreCase)) {
        return (Get-NormalizedPath $fullPath.Substring($repoRoot.Length + 1))
    }
    return (Get-NormalizedPath $fullPath)
}

# --- Scan --------------------------------------------------------------------------------------

$mdLinkRegex = [regex]'\[[^\]]*\]\(([^)]+)\)'
$inlineCodeRegex = [regex]'`([^`]+)`'

function Find-LinkViolations([string]$repoRoot, [string[]]$scopeFiles) {
    # System.Collections.ArrayList + [void]$x.Add(...), not Generic.List[object] + `return
    # @($x)`: the latter trips a Windows PowerShell 5.1 dynamic-binder bug
    # (PSEnumerableBinder/PSToObjectArrayBinder, "Argument types do not match") when a function
    # returns a generic List through the `@()` array subexpression operator. ArrayList is the
    # same collection type scripts/architecture-eval/rules.ps1 already uses for exactly this
    # reason throughout its own violation-building functions - reusing it here instead of
    # rediscovering the same bug independently.
    $violations = New-Object System.Collections.ArrayList

    foreach ($relPath in $scopeFiles) {
        $fullPath = Join-Path $repoRoot ($relPath -replace '/', '\')
        $raw = Get-Content -LiteralPath $fullPath -Raw -Encoding UTF8
        if (-not $raw) { continue }
        $normalized = $raw -replace "`r`n", "`n" -replace "`r", "`n"
        $lines = $normalized -split "`n"

        for ($i = 0; $i -lt $lines.Length; $i++) {
            $line = $lines[$i]
            $lineNum = $i + 1

            foreach ($m in $mdLinkRegex.Matches($line)) {
                $rawTarget = $m.Groups[1].Value
                $full = Resolve-MarkdownTarget $rawTarget $relPath $repoRoot
                if (-not $full) { continue }
                # Previously, a markdown link resolving outside this repo (dev-process's
                # old external mount, via AGENTS.md) was skipped here and left to
                # context-size.ps1's own tolerance rules. Nothing in this repo depends on state
                # outside it (a checkout must verify on its own), and the
                # skill moved in-repo - so there is no longer a legitimate case for a required-
                # reading link to resolve outside the repo, and this gate checks every markdown
                # link the same way regardless of where it resolves.
                if (Test-Path -LiteralPath $full) { continue }
                $targetRel = Get-RelativeToRepo $repoRoot $full
                [void]$violations.Add([pscustomobject]@{
                        Rule       = 'LINK001'
                        Kind       = 'markdown-link'
                        SourcePath = $relPath
                        Line       = $lineNum
                        RawTarget  = $rawTarget.Trim()
                        TargetPath = $targetRel
                    })
            }

            foreach ($m in $inlineCodeRegex.Matches($line)) {
                $content = $m.Groups[1].Value
                $full = Resolve-InlineTarget $content $repoRoot
                if (-not $full) { continue }
                if (Test-Path -LiteralPath $full) { continue }
                $targetRel = Get-RelativeToRepo $repoRoot $full
                [void]$violations.Add([pscustomobject]@{
                        Rule       = 'LINK001'
                        Kind       = 'inline-path'
                        SourcePath = $relPath
                        Line       = $lineNum
                        RawTarget  = $content.Trim()
                        TargetPath = $targetRel
                    })
            }
        }
    }

    foreach ($v in $violations) {
        $v | Add-Member -NotePropertyName Fingerprint -NotePropertyValue (Get-LinkFingerprint $v.Rule $v.SourcePath $v.TargetPath)
    }

    return @($violations)
}

# --- Baseline ratchet (same mechanic as architecture-eval AE008) -------------------------------

function Read-LinkBaseline([string]$path) {
    if (-not (Test-Path -LiteralPath $path)) { return @() }
    $raw = Get-Content -LiteralPath $path -Raw -Encoding UTF8
    if ([string]::IsNullOrWhiteSpace($raw)) { return @() }
    return @($raw | ConvertFrom-Json)
}

# TASK-016: baselineFps used to be a plain presence set - a fingerprint either
# was or wasn't in the baseline, with no notion of "how many times". That is what let a second,
# textually new occurrence of an already-baselined (source, target) pair pass green. Now each
# baseline entry carries a `count` (occurrences captured at baseline time for that fingerprint).
# A fingerprint can still legitimately appear on more than one baseline row (pre-migration data,
# or a future hand-edit) - counts are summed per fingerprint, defaulting a missing/absent
# `count` field to 1 (one raw violation row = one occurrence, matching the pre-TASK-016 format
# exactly, so an unmigrated baseline degrades to the old behavior instead of erroring).
function Get-LinkBaselineCounts($baseline) {
    $counts = @{}
    foreach ($b in $baseline) {
        $c = if ($b.PSObject.Properties.Name -contains 'count' -and $b.count) { [int]$b.count } else { 1 }
        if ($counts.ContainsKey($b.fingerprint)) { $counts[$b.fingerprint] += $c } else { $counts[$b.fingerprint] = $c }
    }
    return $counts
}

function Invoke-LinkBaseline($violations, $baseline) {
    $baselineCounts = Get-LinkBaselineCounts $baseline

    # ArrayList, same reason as Find-LinkViolations above (PS 5.1 dynamic-binder bug on
    # Generic.List[object] through `@()`).
    $legacy = New-Object System.Collections.ArrayList
    $new = New-Object System.Collections.ArrayList
    $currentFps = @{}

    # Find-LinkViolations emits one violation object per LINE (not deduplicated by fingerprint),
    # so grouping by Fingerprint here recovers "how many occurrences of this (rule, source,
    # target) pair does the CURRENT scan see" - directly comparable to the baseline's `count`.
    # Sorted by (SourcePath, Line) for a deterministic split: the first `baselineCount`
    # occurrences (in that stable order) are legacy, anything past that is new. Which literal
    # line is labelled "new" is cosmetic when the occurrences are otherwise identical broken
    # links - the count is what the gate acts on.
    $groups = @($violations | Group-Object Fingerprint)
    foreach ($g in $groups) {
        $currentFps[$g.Name] = $true
        $baselineCount = if ($baselineCounts.ContainsKey($g.Name)) { $baselineCounts[$g.Name] } else { 0 }
        $sorted = @($g.Group | Sort-Object SourcePath, Line)
        for ($i = 0; $i -lt $sorted.Count; $i++) {
            if ($i -lt $baselineCount) { [void]$legacy.Add($sorted[$i]) } else { [void]$new.Add($sorted[$i]) }
        }
    }

    $resolved = New-Object System.Collections.ArrayList
    $resolvedFps = @{}
    foreach ($b in $baseline) {
        if (-not $currentFps.ContainsKey($b.fingerprint) -and -not $resolvedFps.ContainsKey($b.fingerprint)) {
            $resolvedFps[$b.fingerprint] = $true
            [void]$resolved.Add($b)
        }
    }

    return [pscustomobject]@{
        Legacy   = @($legacy)
        New      = @($new)
        Resolved = @($resolved)
    }
}

# --- Entry point ---------------------------------------------------------------------------
#
# Runs only when this file is executed directly (`& link-check.ps1 ...`), never when
# dot-sourced (`. link-check.ps1 ...`, `$MyInvocation.InvocationName -eq '.'`) - same guard,
# same reason as scripts/roadmap-link-check.ps1's identical line: it is what lets
# scripts/tests/link-check.tests.ps1 dot-source this file to reach Get-ScopeFiles directly
# (its own test requirement - asserting the ORIGINAL-CASE path Get-ScopeFiles returns,
# mechanically, on any OS) without also running a live top-level scan-and-`exit` against
# whatever $RepoRoot/$Scope happen to be bound to. Every current caller (scripts/verify.ps1 and
# a bare `.\scripts\link-check.ps1` invocation) runs this file as a child process, never
# dot-sourced, so this is not a behavior change for any of them.
if ($MyInvocation.InvocationName -ne '.') {

Write-Host '== Link Check (TASK-013 AC-3) ==' -ForegroundColor Cyan

$scopeFiles = @(Get-ScopeFiles $RepoRoot $Scope)
Write-Host ("Scope: {0} file(s)" -f $scopeFiles.Count)

# Get-ScopeFiles drops a scope entry that does not resolve, silently and by design - one renamed
# document must not crash the gate. When EVERY entry drops, that same tolerance turns the gate
# into a no-op reporting "ok: no new dangling references".
# No -Candidates here, deliberately. Everywhere else `candidates` is the file list the gate
# started from, so `candidates` and `scanned` count the same kind of thing and their gap means
# "these did not resolve". This gate's -Scope is a list of ENTRIES, most of them directory
# globs that expand to many files; reporting 8 candidates against 25 scanned would break that
# comparison for anyone reading the [gate-scan] lines across gates.
Assert-GateScanNonEmpty -Gate 'link-check' -What 'in-scope markdown file(s)' `
    -Scanned $scopeFiles.Count `
    -Hint 'every -Scope entry failed to resolve - the documents moved, or -RepoRoot points at the wrong tree'

$violations = Find-LinkViolations $RepoRoot $scopeFiles

# FORMERLY: -WriteBaseline wrote one entry per raw violation, not
# one per unique fingerprint (e.g. 39 entries for 29 distinct fingerprints in TASK-013's initial
# baseline). Harmless for the OLD gate logic (a presence check indexed by fingerprint doesn't
# care about duplicate rows), but it also meant the baseline never recorded HOW MANY occurrences
# of a pair were known - which is exactly the gap TASK-016 closes. Fixed here:
# one row per unique fingerprint, carrying a `count` = number of occurrences the current scan
# found for that fingerprint. `capturedBy` is ANWISA_AGENT, read through legacy-env.ps1 (skill dev-process §2 - every
# session identifies itself), not a hardcoded task id: this switch is invoked by whichever
# session runs it, not only the one that first introduced it.
if ($WriteBaseline) {
    $entries = @($violations | Group-Object Fingerprint | ForEach-Object {
            $first = $_.Group[0]
            [pscustomobject]@{
                fingerprint = $_.Name
                rule        = $first.Rule
                sourcePath  = $first.SourcePath
                targetPath  = $first.TargetPath
                rawTarget   = $first.RawTarget
                count       = $_.Count
                # InvariantCulture: "yyyy" goes through the current culture's CALENDAR, so on
                # a host whose culture uses the Buddhist calendar (for example en-TH) every
                # baseline entry would be stamped 543 years ahead. Nothing goes red on it -
                # the field is only ever read by humans - but a baseline that misdates itself
                # is worse than no date at all.
                capturedAt  = (Get-Date).ToString('yyyy-MM-dd', [System.Globalization.CultureInfo]::InvariantCulture)
                capturedBy  = $(if ($agent = Get-AnwisaEnv -Name 'ANWISA_AGENT') { $agent } else { 'unknown' })
            }
        })
    $json = if ($entries.Count -eq 0) { '[]' } else { $entries | ConvertTo-Json -Depth 5 }
    [System.IO.File]::WriteAllText($BaselinePath, $json, [System.Text.UTF8Encoding]::new($false))
    Write-Host ("Baseline written: {0} entr{1} -> {2}" -f $entries.Count, $(if ($entries.Count -eq 1) { 'y' } else { 'ies' }), $BaselinePath) -ForegroundColor Yellow
    exit 0
}

$baseline = Read-LinkBaseline $BaselinePath
$result = Invoke-LinkBaseline $violations $baseline

if ($result.Legacy.Count -gt 0) {
    Write-Host ("Legacy (baselined, not gated): {0}" -f $result.Legacy.Count) -ForegroundColor DarkGray
}
if ($result.Resolved.Count -gt 0) {
    Write-Host ("Resolved since baseline capture (baseline may be shrunk): {0}" -f $result.Resolved.Count) -ForegroundColor Green
    foreach ($r in $result.Resolved) {
        Write-Host ("  - {0} -> {1}" -f $r.sourcePath, $r.targetPath) -ForegroundColor Green
    }
}

if ($result.New.Count -gt 0) {
    Write-Host ("NEW dangling reference(s): {0}" -f $result.New.Count) -ForegroundColor Red
    foreach ($v in $result.New) {
        Write-Host ("  {0}:{1}  [{2}] `"{3}`" -> {4} (does not exist)" -f $v.SourcePath, $v.Line, $v.Kind, $v.RawTarget, $v.TargetPath) -ForegroundColor Red
    }
    Write-Host ''
    Write-Host 'A new dangling reference is not baselined debt - fix the link, or restore/redirect it per' -ForegroundColor Red
    Write-Host 'TASK-013 AC-2''s three outcomes. If this is deliberately pre-existing debt being captured for' -ForegroundColor Red
    Write-Host 'the first time, that is an owner decision made via -WriteBaseline in its own commit, not a side' -ForegroundColor Red
    Write-Host 'effect of a passing run.' -ForegroundColor Red
    exit 1
}

Write-Host 'ok: no new dangling references' -ForegroundColor Green
exit 0

}
