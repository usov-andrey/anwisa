# Shared branch-name-mention ("pin") check, factored out of the old origin
# branch cleanup so a second script deleting branches by the same class of
# risk - the old worktree sweep - reused the identical rule instead of reimplementing (or
# forgetting) it. Both callers were deleted (tag anwisa-2.x-final).
#
# Why this exists: the old origin branch cleanup grepped every candidate branch name across
# the repository before deleting it from `origin`, specifically to avoid losing a pinned commit -
# deleting `fix/issue-131-pre-push-stale-main` would have destroyed the only surviving copy of a
# commit object a regression test pins by SHA, because a squash-merge makes the branch's own
# pre-squash head unreachable from `main`. The old worktree sweep ran `git branch -D` on
# local branches under the exact same risk (force-deleting a squash-merged branch is exactly as
# destructive as `git push origin --delete`) but at first never re-ran that scan - a purely
# theoretical hole only because no local worktree existed for that specific pinned branch, but
# nothing in the code depended on that being true.
#
# A hit means some file is talking ABOUT this specific branch on purpose (docs/roles/worker.md
# and dispatcher.md both name `fix/issue-131-pre-push-stale-main` explicitly) - the caller's job
# is to skip deletion outright when this returns non-null, regardless of what a PR/SHA
# comparison says.
#
# Dot-sourced: . "$PSScriptRoot\lib\branch-pin-check.ps1" (from scripts/) or
#              . "$PSScriptRoot\branch-pin-check.ps1" (from scripts/lib/ itself)
#
# Scope fix: this used to walk every file physically present under $root via
# Get-ChildItem -Recurse. Other workers' worktrees live INSIDE this repository, at
# `.claude/worktrees/<name>/`, so that walk saw their working copies too - undetermined by
# design, since which worktrees happen to exist at scan time isn't a property of the branch,
# it's a property of who else is running right now. Two failure directions came out of that,
# both bad: a branch name that only ever appeared inside a stranger's worktree (their own
# copy of a file this repo excludes via worklogs/reviews/proposals at its OWN root, or simply
# their working-tree state) got treated as pinned here even though the tracked repository
# never named it (observed 2026-08-25: `feature/issue-100-bot-difficulty-progression`
# via `.claude/worktrees/win-worker-676ac4/worklogs/...`); and the mirror case - no worktrees
# present at scan time, sole mention living in one - would have silently allowed deleting a
# genuine pin. `git ls-files` scopes the scan to exactly the tracked contents of
# $root's own repository: deterministic regardless of what worktrees happen to exist on the
# machine when this runs, since worktree directories are never themselves tracked files of the
# repo whose root is being scanned (each worktree is its own separate git working copy).
$script:DefaultPinScopeExcludeDirs = @('worklogs', 'reviews', 'proposals', '.git')

# Scans every tracked text file in $root's repository (via `git ls-files`, excluding
# $excludeDirs) for a literal, whole-string mention of $branch. True on the first hit - this is
# a name-mention scan, not a SHA-reachability proof (scripts/pin-reachability-check.ps1 covers
# 40-hex tokens separately).
#
# Word-boundary + case-sensitive match (recidivism on this same function):
# a bare case-insensitive substring search treats an ordinary English word or an identifier
# fragment as a "pin". Observed live on a re-check of two short branch names being recycled
# as pin-check test subjects (both false positives, two different shapes; not spelled out
# verbatim here on purpose, to avoid this very comment becoming a fresh mention that pins
# them again):
#   - the first matched a capitalized ordinary English word in
#     `.claude/skills/audit-token-usage/SKILL.md` - not a mention of the branch. Git branch
#     names are case-sensitive, so the lowercase branch and its capitalized look-alike are
#     different strings; case-insensitive matching was strictly too permissive here.
#   - the second matched as a substring inside a camelCase identifier ending "...Oid" in
#     the old worktree sweep - a fragment of a larger identifier, not a standalone
#     mention. `-CaseSensitive` alone already rejects this one too (the branch name is
#     all-lowercase, the identifier's matching fragment is not), but the function kept the
#     same latent risk this file's own header used to name only as commentary ("potentially
#     Base64, Database") for an all-lowercase collision - same shape, just not yet observed
#     with a case difference to hide behind. Word boundaries close that gap directly instead
#     of leaving it to accidental casing.
# Neither change touches the shape this function exists to protect: a real pinned branch
# name (`fix/issue-131-pre-push-stale-main`) is always quoted verbatim, exact case, and set off
# by non-word punctuation (backticks, spaces) in the docs that name it - see
# scripts/tests/branch-pin-check.tests.ps1 for the regression proving both the false-positive
# fixes and that the real pin (plus a case-differing near-miss that must now correctly miss)
# still resolve the way each one should.
#
# Boundary construct fixed to lookaround, not literal \b (found by independent review of the
# word-boundary fix): plain `\b...\b` anchors a boundary at the FIRST and LAST character of the pattern
# itself, which only works when those characters are word characters. Every branch name in this
# repo's convention (`type/issue-N[-slug]`) starts and ends alphanumeric today, so `\b` never
# visibly misbehaved - but nothing in the code depended on that being true, and the review
# named the failure mode: a hypothetical branch ending in a non-word character (e.g.
# `release-`) would compile to `\brelease-\b`, and `\b` cannot match at a position between two
# non-word characters (the trailing `-` and, say, a following space or end-of-string) - so a
# genuine, tracked mention of that exact branch name would silently fail to match, missing in
# the dangerous direction (a real pin goes undetected, deletion proceeds). Replacing
# `\b...\b` with `(?<!\w)...(?!\w)` (negative lookaround, zero-width, same case-sensitive
# semantics) fixes this outright: it asserts "not preceded by / not followed by a word
# character" directly against the surrounding text, regardless of whether the pattern's own
# first/last character happens to be a word character - so it matches correctly whether the
# branch name ends alphanumeric (today's convention) or not (the untested edge). See
# scripts/tests/branch-pin-check.tests.ps1 for the regression proving both the pre-existing
# all-lowercase-collision case (already handled correctly by either construct, just not
# previously regression-tested) and this trailing-non-word-character fix (a genuine behavior
# change from `\b...\b`).
function Test-BranchIsMentioned([string]$root, [string]$branch, [string[]]$excludeDirs = $script:DefaultPinScopeExcludeDirs) {
    $needlePattern = '(?<!\w)' + [regex]::Escape($branch) + '(?!\w)'
    $tracked = & git -C $root ls-files -z 2>$null
    if ($LASTEXITCODE -ne 0) { throw "'git ls-files' failed in '$root' - is it a git repository?" }
    $relPaths = @()
    if ($tracked) { $relPaths = $tracked -split "`0" | Where-Object { $_ } }
    foreach ($rel in $relPaths) {
        $skip = $false
        foreach ($d in $excludeDirs) {
            if ($rel -eq $d -or $rel.StartsWith("$d/")) { $skip = $true; break }
        }
        if ($skip) { continue }
        $ext = [System.IO.Path]::GetExtension($rel)
        # Binary/asset files (place builds, images) can't hold a text mention and Select-String
        # over a large binary asset would be pure waste; skip by the same extension allowlist the rest
        # of the git-hygiene tooling in this repo already treats as "text".
        if ($ext -in @('.png', '.jpg', '.jpeg', '.gif', '.ico')) { continue }
        $full = Join-Path $root ($rel -replace '/', [System.IO.Path]::DirectorySeparatorChar)
        try {
            $hit = Select-String -LiteralPath $full -Pattern $needlePattern -CaseSensitive -ErrorAction Stop
        }
        catch { continue }
        if ($hit) { return [pscustomobject]@{ File = $rel; Line = $hit[0].LineNumber } }
    }
    return $null
}
