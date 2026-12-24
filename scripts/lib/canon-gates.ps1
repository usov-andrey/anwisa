# Harness canon gate bodies, lifted out of scripts/verify.ps1 unchanged.
#
# WHY THIS FILE EXISTS. The three canon gates - required-reading, links, and the forbidden-term
# scan - were written as inline Invoke-Step bodies inside scripts/verify.ps1. An
# inline body has no seam: the only way to exercise it is to run the whole of verify.ps1, which
# takes minutes and needs a real repository, so in practice nothing exercised them at all. The
# finding was exactly that - the three newest gates in this repository were also the three
# with no test of any kind, and one of them (the forbidden-term scan) is the measuring instrument
# the repository split itself was judged by. This file is the seam:
# each gate is a pure function over (repository root, tracked-path set), returning a list of
# problem strings, so scripts/tests/canon-gates.tests.ps1 can drive it against throwaway fixture
# trees with no git and no verify.ps1 run.
#
# WHAT DID NOT CHANGE. The logic, the regexes and the messages are the ones that were inline;
# verify.ps1 still owns the step titles, the output cap and the $LASTEXITCODE convention. The
# extraction is deliberately behaviour-preserving - a rewrite would have made the new tests prove
# the new code rather than the gate that has been running.
#
# THE FORBIDDEN TERMS ARE A PARAMETER, NOT A CONSTANT HERE. Get-CanonForbiddenTermProblems takes
# -Patterns and -Exempt from its caller. That is not a generalisation for its own sake: every term
# this repository forbids under docs/ and scripts/ may be written down in exactly one tracked
# file, scripts/verify.ps1, which is the gate's single documented exemption. A copy of any term
# in this file would be a second occurrence under scripts/ and the gate would fail on its own
# implementation. Keeping every term at the call site keeps the exemption list at one entry no
# matter how many terms exist, which is what the boundary "do not weaken the gate to
# suit a test" requires and what was needed once the list grew past one name: the
# array grows inside the one already-exempted file, so N terms cost zero new exemption entries.
#
# Dot-sourced as: . "$PSScriptRoot/lib/canon-gates.ps1"   (from scripts/verify.ps1)

# Every markdown link, including an optional CommonMark title: [text](target "title").
# Without the title group a legal link puts a quote into the path.
$script:CanonLinkPattern = '\[[^\]]*\]\(\s*<?([^)\s>]*)>?(?:\s+(?:"[^"]*"|''[^'']*''|\([^)]*\)))?\s*\)'
# A reference definition - [label]: target "title" - carries a target no inline pattern sees.
$script:CanonRefDefPattern = '(?m)^[ ]{0,3}\[[^\]^\r\n]+\]:[ \t]*<?([^\s>]+)>?'
# Any bracketed span NOT immediately followed by "(" - covers full [text][label], collapsed
# [label][] and shortcut [label] at once.
$script:CanonNonInlineBracketPattern = '\[[^\]\r\n]*\](?!\()'
# Autolinks - <https://example/x> and the bare-URL form - render as links with no brackets.
$script:CanonAutolinkPattern = '(?i)(<[a-z][a-z0-9+.\-]*:[^>\s]*>)|((?<![(\w])(?:[a-z][a-z0-9+.\-]*://|mailto:|tel:)[^\s<>]+)'

# Existence is checked against `git ls-files`, not the filesystem: Test-Path is
# case-insensitive on Windows and would pass a link to docs/ROLES/Reviewer.md that no other
# checkout in the world can open. Ordinal comparer for the same reason.
#
# `return ,$set`, NOT `return $set`. PowerShell ENUMERATES an
# IEnumerable return value, so `return $set` handed the caller an Object[] and the StringComparer
# built one line above was discarded at the return statement - case-exactness held anyway only
# because Object[].Contains on strings happens to be ordinal, which is to say the property this
# comment claims was held by something the comment did not name. Swapping Ordinal here for
# OrdinalIgnoreCase changed no test result at all before this fix (scripts/tests/canon-gates.tests.ps1,
# "the tracked set is a real set" context measures this directly now). The unroll had a second,
# quieter effect: a ONE-element set unrolls to a bare String, and String.Contains is substring
# matching, so a tracked set of exactly one path answered True to any substring of it - unreachable
# against the real tree (always more than one tracked path), reachable through the -Paths seam the
# tests use. The unary comma wraps the set in a one-element array, which PowerShell unrolls back to
# the set itself - the standard idiom for returning a collection whole. scripts/declared-paths-check.ps1's
# Get-TrackedSet carries the same fix already, for the same reason; this was its
# remaining, deliberately-untouched twin until now.
function Get-CanonTrackedSet {
    [CmdletBinding()]
    param([string[]]$Paths)

    $set = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
    foreach ($f in @($Paths)) {
        if (-not [string]::IsNullOrWhiteSpace($f)) { [void]$set.Add($f.Trim()) }
    }
    return ,$set
}

function Get-CanonLinkTargets([string]$Text) {
    $out = @()
    foreach ($m in [regex]::Matches($Text, $script:CanonLinkPattern)) { $out += $m.Groups[1].Value.Trim() }
    return $out
}

function Get-CanonReferenceDefinitionTargets([string]$Text) {
    $out = @()
    foreach ($m in [regex]::Matches($Text, $script:CanonRefDefPattern)) { $out += $m.Groups[1].Value.Trim() }
    return $out
}

function Test-CanonExternalTarget([string]$Target) {
    return ($Target -match '^[A-Za-z][A-Za-z0-9+.-]*:') -or ($Target -match '^//')
}

# Repository-relative, forward-slashed, with . and .. collapsed. $FromDir is itself
# repository-relative ("" for the root). A leading slash is a root-absolute target -
# filesystem root in a checkout, site root in a renderer, and neither is this repository.
function Resolve-CanonRepoRelative([string]$FromDir, [string]$Target) {
    if ($Target.StartsWith('/')) { return $null }
    $combined = if ([string]::IsNullOrEmpty($FromDir)) { $Target } else { "$FromDir/$Target" }
    $stack = New-Object System.Collections.Generic.List[string]
    foreach ($part in ($combined -split '/')) {
        if ($part -eq '' -or $part -eq '.') { continue }
        if ($part -eq '..') {
            if ($stack.Count -eq 0) { return $null }
            $stack.RemoveAt($stack.Count - 1)
            continue
        }
        $stack.Add($part)
    }
    return ($stack -join '/')
}

# required-reading: AGENTS.md carries a "Required Reading Order" section, and every link in it
# points at a docs/roles/*.md file - no exemption for external URLs (the violation this gate most
# needs to catch) and none for a reference-style link, which hides the target away from the
# obligation.
function Get-CanonRequiredReadingProblems {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [Parameter(Mandatory = $true)]$Tracked
    )

    $agentsRel = "AGENTS.md"
    $problems = @()
    if (-not $Tracked.Contains($agentsRel)) {
        $problems += "AGENTS.md is not tracked at the repository root"
        return $problems
    }

    # @(...) is load-bearing: Get-Content returns $null for an empty file and a bare
    # string for a one-line file.
    $lines = @(Get-Content -LiteralPath (Join-Path $Root $agentsRel))
    $start = -1
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match '^#{1,6}\s+Required Reading Order\s*$') { $start = $i; break }
    }
    if ($start -lt 0) {
        $problems += "AGENTS.md has no 'Required Reading Order' section"
        return $problems
    }

    $end = $lines.Count
    for ($i = $start + 1; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match '^#{1,6}\s+\S') { $end = $i; break }
    }
    $section = ($lines[$start..($end - 1)]) -join "`n"
    $targets = @(Get-CanonLinkTargets -Text $section)
    if ($targets.Count -eq 0) { $problems += "'Required Reading Order' links at nothing" }
    foreach ($target in $targets) {
        $path = ($target -split '#')[0]
        if ($path -cnotmatch '^docs/roles/[^/]+\.md$') {
            $shownTarget = if ([string]::IsNullOrWhiteSpace($target)) { "(empty)" } else { $target }
            $problems += "'Required Reading Order' points outside docs/roles/: $shownTarget"
        }
    }
    foreach ($m in [regex]::Matches($section, $script:CanonNonInlineBracketPattern)) {
        $problems += "'Required Reading Order' contains a non-inline link or bracket: $($m.Value)"
    }
    foreach ($m in [regex]::Matches($section, $script:CanonAutolinkPattern)) {
        $problems += "'Required Reading Order' contains an autolink: $($m.Value)"
    }
    return $problems
}

# links: every relative markdown link in AGENTS.md and docs/**/*.md, inline or reference-style,
# resolves to a file git actually tracks, case exact.
function Get-CanonLinkProblems {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [Parameter(Mandatory = $true)]$Tracked
    )

    $problems = @()
    $mdRel = @($Tracked | Where-Object { $_ -eq 'AGENTS.md' -or ($_ -like 'docs/*' -and $_ -like '*.md') } | Sort-Object)
    foreach ($rel in $mdRel) {
        $full = Join-Path $Root ($rel -replace '/', [System.IO.Path]::DirectorySeparatorChar)
        if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { continue }
        $text = Get-Content -LiteralPath $full -Raw
        if ($null -eq $text) { continue }
        $fromDir = if ($rel -match '/') { $rel.Substring(0, $rel.LastIndexOf('/')) } else { "" }
        $allTargets = @(Get-CanonLinkTargets -Text $text) + @(Get-CanonReferenceDefinitionTargets -Text $text)
        foreach ($target in $allTargets) {
            if (Test-CanonExternalTarget -Target $target) { continue }
            if ([string]::IsNullOrWhiteSpace($target) -or $target.StartsWith('#')) { continue }
            $path = ($target -split '#')[0]
            if ([string]::IsNullOrWhiteSpace($path)) { continue }
            $resolved = Resolve-CanonRepoRelative -FromDir $fromDir -Target $path
            if ($null -eq $resolved -or -not $Tracked.Contains($resolved)) {
                $problems += "${rel} -> ${target} does not resolve to a tracked file"
            }
        }
    }
    return $problems
}

# The platform-free scan: no file under docs/ or scripts/ matches any entry of -Patterns. This is
# the measuring instrument of the platform-free split - the harness is provider- and product-neutral, and
# the gate goes green only when the last of the product context is gone. -Patterns is one or more
# regexes, one per forbidden term (the factory leads more than one target project,
# so the gate has to know N names, not one). -Exempt is the caller's list of tracked paths that may
# carry any of the terms because they have to name what they forbid; see this file's header for why
# the terms themselves are not written down here. Adding a term costs one more -Patterns entry at
# the call site, never a new -Exempt entry - that is what keeps the exemption list at one file
# regardless of how many terms it lists.
function Get-CanonForbiddenTermProblems {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [Parameter(Mandatory = $true)]$Tracked,
        [Parameter(Mandatory = $true)][string[]]$Patterns,
        [string[]]$Exempt = @()
    )

    # Literal patterns can be checked across the whole file. General regexes may depend on
    # line boundaries, so keep their matching at line scope even for a clean file.
    $canPrefilter = $true
    foreach ($pattern in $Patterns) {
        if ($pattern -cnotmatch '^(?:\(\?i\))?[A-Za-z0-9_-]+\z') {
            $canPrefilter = $false
            break
        }
    }
    $regexOptions = [System.Text.RegularExpressions.RegexOptions]::IgnoreCase
    if ($canPrefilter) {
        # The regex engine can search for any of the literals in one pass over clean files.
        $regexOptions = $regexOptions -bor [System.Text.RegularExpressions.RegexOptions]::Compiled
        $termPatterns = @([regex]::new(($Patterns -join '|'), $regexOptions))
    }
    else {
        $termPatterns = @(foreach ($pattern in $Patterns) { [regex]::new($pattern, $regexOptions) })
    }
    $problems = [System.Collections.Generic.List[string]]::new()
    $scanned = foreach ($rel in $Tracked) {
        if ($rel -like 'docs/*' -or $rel -like 'scripts/*') { $rel }
    }
    foreach ($rel in ($scanned | Sort-Object)) {
        if ($Exempt -contains $rel) { continue }
        $full = [System.IO.Path]::Combine($Root, $rel)
        if (-not [System.IO.File]::Exists($full)) { continue }
        $text = [System.IO.File]::ReadAllText($full)
        if ($canPrefilter -and -not $termPatterns[0].IsMatch($text)) { continue }
        $reader = [System.IO.StringReader]::new($text)
        try {
            $n = 0
            while ($null -ne ($line = $reader.ReadLine())) {
                $n++
                foreach ($pattern in $termPatterns) {
                    if ($pattern.IsMatch($line)) {
                        $problems.Add("${rel}:${n} mentions the game platform")
                        break
                    }
                }
            }
        }
        finally { $reader.Dispose() }
    }
    return $problems
}
