# Shared "dormitory paths" exclusion list for the pr-overlap question.
#
# Why this file exists. scripts/pr-overlap-gate.ps1 (the gate that runs AFTER a PR exists) and
# the old pre-edit owners check (deleted, tag anwisa-2.x-final) both
# need the exact same answer to "does this path count as a collision" - a worker's pre-edit
# "clear" answer disagreeing with the gate that later judges the resulting PR would be worse than
# no pre-edit answer at all. Before this
# file, each script carried its OWN copy of the list and its OWN copy of Test-ExcludedPath - two
# independent definitions that happened to read the same, with nothing making them stay that way
# and no test that would go red if they diverged (a PR body claimed the second script "reuses"
# the first script's list, which was true only by coincidence of nobody having edited either copy
# since). This file is now the ONLY place the list and the match
# function are defined; both scripts dot-source it instead of keeping a copy.
# scripts/tests/pr-overlap-exclusions.tests.ps1 pins Test-PrOverlapExcludedPath's behavior and
# greps both consumer scripts to fail if either one ever reintroduces its own copy of the list.
#
# Dot-sourced: . "$PSScriptRoot\lib\pr-overlap-exclusions.ps1"
#
# The exclusion list (reasoning ported here from scripts/pr-overlap-gate.ps1's original header,
# which itself had ported it from the now-deleted scripts/pr-overlap-check.ps1): match-anchored
# regexes against a repo-relative forward-slash path (the shape `gh pr list --json files` returns).
# A fixed, explained set of "dormitory" paths every PR's file list is filtered through BEFORE any
# comparison - overlapping only inside this set is not reported at all, on either side of the pair:
#   worklogs/**  - skill dev-process section 5: one file per session, ASCII filename with
#                  a timestamp. Two PRs can never touch the SAME worklog file by construction,
#                  but each PR's own new worklog file must never trip this gate just for living
#                  in a directory every session writes into.
#   reviews/**, proposals/** - identical "one file per session" shape as worklogs/**, same
#                  section of the skill.
#   GAME.md, PLATFORM.md - legacy root docs from before this repo's product-neutral
#                  split; neither file exists here any more, so this exclusion is inert today,
#                  kept only because two sessions once maintained them as dated, appended
#                  entries and appending unrelated dated entries to either file was expected
#                  shared-document traffic, not the kind of same-subsystem collision this gate
#                  exists to catch. Left in place rather than removed: removing a
#                  pattern that currently matches nothing changes no observable behavior, and
#                  the two consumer scripts' regression tests below still exercise it by name.
# Everything else - including src/**, scripts/**, docs/** outside the folders above - is
# compared normally.
#
# BLIND SPOT, stated plainly (a review asked twice not to leave this unwritten): a green verdict
# from either consumer script does NOT mean "no overlap exists"
# - it means no overlap exists OUTSIDE this exclusion list. Both scripts are deliberately,
# permanently blind to two sessions editing GAME.md or PLATFORM.md at the same time, even if they
# land conflicting or duplicate content (a git merge conflict will not catch it either - both
# edits typically append to different places in the same file, so the merge itself is clean).
# Mechanical file-list collisions only; the two required-reading files stay a human/coordinator
# responsibility.
$script:PrOverlapExcludeRegexes = @(
    '^worklogs/',
    '^reviews/',
    '^proposals/',
    '^GAME\.md$',
    '^PLATFORM\.md$'
)

function Test-PrOverlapExcludedPath([string]$path) {
    foreach ($rx in $script:PrOverlapExcludeRegexes) {
        if ($path -match $rx) { return $true }
    }
    return $false
}
