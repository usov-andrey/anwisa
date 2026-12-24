# Computes which scripts/tests/*.tests.ps1 files are worth running for a given set of
# changed paths under scripts/.
#
# Why this exists: verify.ps1's existing -SkipInfraTests is all-or-nothing over the whole
# scripts/tests tier (scripts/timings.md names the same gap: before an earlier fix, the whole
# tier was one undivided number). Profiling found the infra-tests tier now costs ~750s of a
# ~800s run (measured 2026-08-16, see scripts/timings.md), spread across ~60 files run
# unconditionally every time - a change to one script pays for every other script's test file
# too. This function narrows that to the files actually relevant to what changed, so a local
# iteration loop does not have to eat the whole tier for a one-file edit.
#
# Deliberately over-inclusive, never under-inclusive: a false positive (a selected file that
# turns out unrelated) only costs a few extra seconds; a false negative (an unselected file
# that would have caught a real defect) is a silent hole in the gate. Every ambiguous case
# below resolves toward "include it".
#
# Dot-sourced: . "$PSScriptRoot\lib\incremental-selection.ps1"

$script:MinContentMatchStemLength = 4

$script:SelectionLinksLib = Join-Path $PSScriptRoot "test-selection-links.ps1"
if (Test-Path -LiteralPath $script:SelectionLinksLib) { . $script:SelectionLinksLib }

# $ChangedScriptsPaths: repo-relative paths (either slash direction) already filtered to
# things under scripts/ - this function does not itself decide what "changed" means; that is
# the caller's job (scripts/verify-incremental.ps1), same separation lib/branch-name.ps1 keeps
# between "what the label says" and "how the branch is named".
#
# Returns $null when nothing under scripts/ changed at all - the caller's signal to skip the
# whole tier exactly like -SkipInfraTests already does, not to call this function with an
# empty list and get an empty-array "run nothing" answer by accident.
#
# Returns an empty array (not $null) when scripts/ changed but no test file could be
# connected to any of it - the caller's signal that the safe fallback is the FULL tier, not a
# silently empty one: an unmapped change is a coverage gap, and a coverage gap is a reason to
# run everything, not a reason to run nothing (skill dev-process 1.4, "a missing tool
# is a failure, not a skip", applied here to "no test found" instead of "no tool found").
function Get-IncrementalTestSelection {
    param(
        # -ChangedPaths is the games' name (game-profile callers pass the whole changed set, not a
        # scripts/-only slice); -ChangedScriptsPaths stays as an alias for anwisa's.
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][Alias('ChangedScriptsPaths')][string[]]$ChangedPaths,
        [Parameter(Mandatory = $true)][string]$TestsDir
    )

    $ChangedScriptsPaths = $ChangedPaths
    if ($ChangedScriptsPaths.Count -eq 0) { return $null }

    $allTestFiles = @(Get-ChildItem -LiteralPath $TestsDir -Filter "*.tests.ps1" -File -ErrorAction SilentlyContinue)
    if ($allTestFiles.Count -eq 0) { return @() }

    $selected = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $contentSeeds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

    foreach ($rawPath in $ChangedScriptsPaths) {
        $normalized = $rawPath -replace '\\', '/'
        $name = Split-Path $normalized -Leaf

        # Case 1: the changed file IS a test file itself - always run it, its own coverage of
        # itself is exactly what changed. Guarded by Test-Path the same way Case 2 already is:
        # $ChangedScriptsPaths comes from `git diff`, which does not distinguish
        # add/modify/delete at the path-list level this function receives, so a deleted test
        # file's name would otherwise reach $selected and crash run-tests.ps1 -OnlyFiles with a
        # file that no longer exists on disk.
        if ($normalized -match '(^|/)scripts/tests/[^/]+\.tests\.ps1$') {
            if (Test-Path -LiteralPath (Join-Path $TestsDir $name)) {
                [void]$selected.Add($name)
            }
            continue
        }

        # Case 2: naming-convention direct match - scripts/<stem>.ps1 <-> scripts/tests/
        # <stem>.tests.ps1, the pairing every check in this repo already follows (adr-status-
        # check.ps1 / adr-status-check.tests.ps1, ...).
        if ($name -like '*.ps1' -and $name -notlike '*.tests.ps1') {
            $stem = [System.IO.Path]::GetFileNameWithoutExtension($name)
            $directTestName = "$stem.tests.ps1"
            if (Test-Path -LiteralPath (Join-Path $TestsDir $directTestName)) {
                [void]$selected.Add($directTestName)
            }
        }

        # Seed case 3 below with both the full filename (any extension - a changed .cmd/.sh
        # helper matters just as much as a changed .ps1) and its extension-less stem (many
        # test files reach a helper through Get-TestShim "fake-gh-statuses", not the literal file name
        # with its platform-specific extension).
        [void]$contentSeeds.Add($name)
        $stemAny = [System.IO.Path]::GetFileNameWithoutExtension($name)
        if ($stemAny.Length -ge $script:MinContentMatchStemLength) {
            [void]$contentSeeds.Add($stemAny)
        }
    }

    # Case 3: content-reference match - any test file that textually mentions a changed
    # file's name (or stem) is a plausible dependent, whether it dot-sources it (gh-encoding.ps1,
    # ports.ps1, process-tree.ps1, platform.ps1, _harness.ps1 are shared by most of the tier
    # this way), shells out to it,
    # or references it as a fixture/helper path. A short seed (< 4 chars) is dropped before
    # this runs - a stem that short (e.g. "gh") would match nearly every file in the tier and
    # defeat the whole point of narrowing the set.
    if ($contentSeeds.Count -gt 0) {
        $seeds = @($contentSeeds)
        foreach ($f in $allTestFiles) {
            if ($selected.Contains($f.Name)) { continue }
            $text = [System.IO.File]::ReadAllText($f.FullName)
            foreach ($seed in $seeds) {
                if ($text.IndexOf($seed, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) {
                    [void]$selected.Add($f.Name)
                    break
                }
            }
        }
    }

    # Case 4: learned links from red main (scripts/test-selection-links.json).
    if (Get-Command Get-LinkedTestNames -ErrorAction SilentlyContinue) {
        foreach ($t in @(Get-LinkedTestNames -Changed $ChangedScriptsPaths -TestsDir $TestsDir)) { [void]$selected.Add($t) }
    }

    # Leading unary comma, deliberately: `return @($selected | Sort-Object)` alone hits the
    # well-known PowerShell trap where a function returning a genuinely EMPTY collection
    # through the success stream is seen by the caller as `$null`, not an empty array -
    # verified by direct reproduction while writing this function's own regression tests
    # (scripts/tests/incremental-selection.tests.ps1). That would silently collapse the two
    # documented return states above ("nothing changed" vs "changed but unmapped") into one,
    # which is exactly the ambiguity this function's contract exists to keep apart.
    return , @($selected | Sort-Object)
}

# Reverse-reference closure for the PR selection: a non-test script that mentions
# the file name of a changed non-test script counts as changed too, up to $Depth hops, so a
# test that names only the dependent (a removed tick test -> lib/tick-transcript-stats.ps1 (Historical: tag anwisa-2.x-final.)
# via the tick script) is selected. Replay on 15-29.09 (docs/process/pr-test-selection-
# history-1339.md): depth 1 cuts the missed real reds from 4 to 1 for 43% of test seconds;
# unbounded depth keeps 60% of the suite. Only widens the changed set, never narrows it.
function Expand-ReverseDependencies([string[]]$Changed, [string]$ScriptsDir, [int]$Depth) {
    $set = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($c in $Changed) { [void]$set.Add($c) }
    $texts = @{}
    $scriptsUnix = $ScriptsDir.Replace([string][char]92, '/')
    foreach ($f in (Get-ChildItem -LiteralPath $ScriptsDir -Recurse -File -Include *.ps1, *.sh, *.cmd -ErrorAction SilentlyContinue)) {
        $unix = $f.FullName.Replace([string][char]92, '/')
        if ($unix -match '/tests/') { continue }
        $rel = 'scripts/' + $unix.Substring($scriptsUnix.Length).TrimStart('/')
        $texts[$rel] = [System.IO.File]::ReadAllText($f.FullName)
    }
    $frontier = @($Changed | ForEach-Object { $_ -replace '\\', '/' } | Where-Object { $_ -match '^scripts/' -and $_ -notmatch '^scripts/tests/' })
    for ($hop = 0; $hop -lt $Depth -and $frontier.Count -gt 0; $hop++) {
        $next = @()
        foreach ($rel in $texts.Keys) {
            if ($set.Contains($rel)) { continue }
            foreach ($c in $frontier) {
                if ($texts[$rel].IndexOf((Split-Path $c -Leaf), [System.StringComparison]::OrdinalIgnoreCase) -ge 0) {
                    [void]$set.Add($rel); $next += $rel; break
                }
            }
        }
        $frontier = $next
    }
    return @($set)
}
