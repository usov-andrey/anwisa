# Deterministic branch-name computation for a claimed task.
#
# Why this exists: before this file, every worker session typed its own branch name by eye,
# copying the shape of a neighboring branch (`feature/...`, `fix/...`, `docs/...`, `test/...`,
# `chore/...`) with no rule written down anywhere to check it against, so a name typed by eye
# could drift from the convention and nothing would catch it. The rule is elimination, not
# detection: the agent calls a script that creates the branch with the right
# name, so there is nothing left for an agent to invent.
#
# Why not `gh issue develop`:
#   - Without `-n/--name` it derives the branch name from the issue title. A title can be long
#     or non-ASCII, so the generated slug can be long and unreadable and does not follow this
#     repo's convention (short, ASCII, `<prefix>/issue-<N>`). The name is therefore derived
#     locally from the issue number and its `type:*` label.
#   - With `--name`, calling it again with the same name is a safe no-op, but calling it against
#     a branch that already exists and was not created through `gh issue develop` (a partially
#     completed previous claim, or a branch made by hand) fails. Idempotency (AC-5) has to cover
#     exactly that case, so this file creates the branch itself and treats an existing branch
#     of the right name as done.
#   - The name needs no network call: the caller already has the issue's labels in hand. The
#     GitHub-UI branch link (the issue's "Development" panel) is a feature this file does not
#     provide.
#
# AC-3: the prefix is derived from exactly one signal - the issue's `type:*` label - never from
# area, title text, or judgment. `type:task` / `type:defect` / `type:process` are the only
# three type labels this repo defines (scripts/label-dictionary.json); each maps to one
# conventional-commit-style prefix below. No `type:docs` / `type:test` label exists today, so
# no separate `docs/` / `test/` prefix is invented for a label that is not real - if the
# project wants one, add the label first and extend the map here, not the other way around.
#
# Dot-sourced: . "$PSScriptRoot\lib\branch-name.ps1"

$script:TaskBranchPrefixMap = [ordered]@{
    "type:defect"  = "fix"
    "type:task"    = "feature"
    "type:process" = "chore"
}

# Reads the issue's type:* label(s) and returns the single prefix it maps to. Throws - a hard
# stop, not a silent default - when the issue carries none, or more than one, of the three type
# labels: a branch name computed from an ambiguous or missing signal would be exactly the kind
# of guess this file exists to remove (skill dev-process Sec.1.4, "missing tool is a
# failure, not a skip", applied here to a missing label instead of a missing binary).
#
# $Labels accepts either plain strings or the `{name=...}` objects `gh issue view --json
# labels` returns, so callers do not need to pre-map their own label list.
# The set of valid branch prefixes on their own, with no label attached - for a caller that
# needs to recognize the canonical shape in the OTHER direction (a branch string in hand,
# asking "does this look like one of ours" or "which issue number does this name"), not compute
# one from a known issue's label (the old worktree sweep used to hardcode its own copy of this
# exact list - "(fix|feature|chore)" - so a fourth type:* label added here would silently stop
# being recognized there, with no red test to catch it, and the cost of that silent gap is a live worker's worktree being force-removed). Reading
# $script:TaskBranchPrefixMap.Values here, not a second hand-typed list, is what keeps the two
# in sync automatically - a caller of this function never needs to update when the map changes.
function Get-TaskBranchPrefixes {
    return @($script:TaskBranchPrefixMap.Values)
}

function Get-TaskBranchPrefix {
    param([Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$Labels)

    $names = @($Labels | ForEach-Object {
            if ($_ -is [string]) { $_ } else { $_.name }
        })
    $matched = @($script:TaskBranchPrefixMap.Keys | Where-Object { $names -contains $_ })

    if ($matched.Count -eq 0) {
        throw "No type:* label found (need exactly one of: $($script:TaskBranchPrefixMap.Keys -join ', ')) to compute a branch name. Labels seen: $($names -join ', ')."
    }
    if ($matched.Count -gt 1) {
        throw "More than one type:* label found ($($matched -join ', ')) - exactly one is required to compute a branch name unambiguously."
    }
    return $script:TaskBranchPrefixMap[$matched[0]]
}

# The canonical name itself: "<prefix>/issue-<N>", nothing else. Deliberately no title slug -
# issue titles are Russian sentences (AGENTS.md Communication Rules), and mechanically
# transliterating or truncating one is exactly the kind of judgment call AC-2 says an agent
# must not make; the issue number alone is already a unique, stable key. Existing branches in
# this repo's history carry a short English gloss after the number (e.g.
# `fix/issue-222-mojibake-partial-corruption`) - that gloss was hand-picked by whichever agent
# made the branch. It reads better, but it IS the invented part AC-2 removes, so it is not
# reproduced here.
function Get-CanonicalBranchName {
    param([Parameter(Mandatory = $true)][int]$IssueNumber, [Parameter(Mandatory = $true)][string]$Prefix)
    return "$Prefix/issue-$IssueNumber"
}

# Shape-only check, deliberately NOT type-label-aware: does $Branch match
# "<one of the three known prefixes>/issue-<IssueNumber>", exactly? Checked against all three
# prefixes, not just the one this issue's own type:* label would produce - a reused branch
# claimed under a DIFFERENT (later-corrected) type label is still canonical in SHAPE, and this
# function only ever answers the shape question. $IssueNumber is taken as a parameter rather
# than parsed out of $Branch, so a branch that looks canonical for the WRONG issue number (a
# copy-paste mistake) is correctly reported as non-canonical for this one.
function Test-CanonicalBranchName {
    param([Parameter(Mandatory = $true)][string]$Branch, [Parameter(Mandatory = $true)][int]$IssueNumber)
    $prefixes = $script:TaskBranchPrefixMap.Values -join '|'
    $pattern = "^($prefixes)/issue-$IssueNumber$"
    return $Branch -match $pattern
}
