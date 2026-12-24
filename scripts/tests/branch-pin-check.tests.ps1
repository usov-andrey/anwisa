# Scripts/lib/branch-pin-check.ps1's Test-BranchIsMentioned must
# return a verdict that does not depend on whether a stranger's worktree happens to exist on
# disk under the repo root at scan time - `.claude/worktrees/<name>/` lives INSIDE the
# repository but is never itself a tracked file, and the old Get-ChildItem-over-disk scan
# could not tell the difference between a real, tracked mention and a coincidental one sitting
# in someone else's untracked working copy.
#
# Two directions matter, both from the issue body:
#   1. False pin (observed 2026-08-25): a branch name that appears ONLY inside another
#      worktree's untracked files must NOT be treated as pinned - the tracked repository never
#      named it on purpose.
#   2. False absence (losing a pinned commit, which this whole mechanism exists to prevent):
#      a branch name that IS committed in a tracked file must be treated as pinned regardless
#      of whether any worktree happens to exist alongside it at scan time.
# Both are proven here by running the exact same call with and without a fake worktree
# directory present and asserting identical verdicts - not just a single assertion each.
#
# Fixtures build a small, real, throwaway git repo - no live `gh` process or network call happens
# anywhere in this file.

. "$PSScriptRoot\_harness.ps1"

. (Join-Path $script:RepoRoot "scripts\lib\branch-pin-check.ps1")

$script:FixtureRoot = Join-Path $script:LockRoot "branch-pin-check-scratch"

function Invoke-GitQuiet([string]$workDir, [string[]]$gitArgs) {
    Push-Location $workDir
    try {
        $prevEap = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try { & git @gitArgs *> $null } finally { $ErrorActionPreference = $prevEap }
        if ($LASTEXITCODE -ne 0) {
            throw "git $($gitArgs -join ' ') failed with exit $LASTEXITCODE in $workDir"
        }
    }
    finally { Pop-Location }
}

function New-GitFixtureRepo([string]$name) {
    $root = Join-Path $script:FixtureRoot $name
    New-Item -ItemType Directory -Force -Path $root | Out-Null
    Invoke-GitQuiet $root @('init', '-q', '-b', 'main')
    Invoke-GitQuiet $root @('config', 'user.email', 'branch-pin-check-test@example.invalid')
    Invoke-GitQuiet $root @('config', 'user.name', 'branch pin check test')
    return $root
}

function Add-FixtureCommit([string]$root, [string]$relPath, [string]$content, [string]$message) {
    $full = Join-Path $root $relPath
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $full) | Out-Null
    [System.IO.File]::WriteAllText($full, $content, [System.Text.UTF8Encoding]::new($false))
    Invoke-GitQuiet $root @('add', $relPath)
    Invoke-GitQuiet $root @('commit', '-q', '-m', $message)
}

# Simulates another worker's worktree living inside the repo, exactly as
# `.claude/worktrees/<name>/` does in the real repository - an ordinary directory on disk,
# never added to THIS repo's git index.
function New-FakeSiblingWorktree([string]$root, [string]$name, [string]$relPath, [string]$content) {
    $full = Join-Path $root ".claude\worktrees\$name\$relPath"
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $full) | Out-Null
    [System.IO.File]::WriteAllText($full, $content, [System.Text.UTF8Encoding]::new($false))
}

Write-Case "AC-1: mention only inside a stranger's worktree is never a pin, present or absent"

$repo1 = New-GitFixtureRepo "false-pin"
Add-FixtureCommit $repo1 "worklogs/note.md" "unrelated worklog, excluded from scope anyway" "seed"
$strangerBranch = "feature/issue-100-bot-difficulty-progression"

$before = Test-BranchIsMentioned $repo1 $strangerBranch
Test-Case "no worktree present: not pinned" ($null -eq $before) "expected null, got $($before | ConvertTo-Json -Compress)"

New-FakeSiblingWorktree $repo1 "win-worker-676ac4" "worklogs/note.md" "mentions $strangerBranch here"
$after = Test-BranchIsMentioned $repo1 $strangerBranch
Test-Case "stranger worktree present: still not pinned" ($null -eq $after) "expected null, got $($after | ConvertTo-Json -Compress)"

Write-Case "AC-2: mention in a tracked file is a pin regardless of worktree presence"

$repo2 = New-GitFixtureRepo "true-pin"
$pinnedBranch = "fix/issue-131-pre-push-stale-main"
Add-FixtureCommit $repo2 "docs/roles/worker.md" "see branch $pinnedBranch for context" "seed"

$noWorktree = Test-BranchIsMentioned $repo2 $pinnedBranch
Test-Case "no worktree present: pinned via tracked file" ($null -ne $noWorktree) "expected a hit, got null"
Test-Case "hit points at the tracked file" ($noWorktree.File -eq 'docs/roles/worker.md') "got $($noWorktree.File)"

New-FakeSiblingWorktree $repo2 "some-other-worker" "unrelated.txt" "nothing to do with $pinnedBranch"
$withWorktree = Test-BranchIsMentioned $repo2 $pinnedBranch
Test-Case "stranger worktree present: verdict unchanged (still pinned)" ($null -ne $withWorktree) "expected a hit, got null"
Test-Case "same file/line both times" (
    $null -ne $withWorktree -and $null -ne $noWorktree -and
    $withWorktree.File -eq $noWorktree.File -and $withWorktree.Line -eq $noWorktree.Line
) "verdicts differed depending on the stranger worktree's presence"

Write-Case "excluded dirs (worklogs/reviews/proposals) still excluded when tracked"

$repo3 = New-GitFixtureRepo "excluded-dirs"
$excludedBranch = "chore/tracked-but-excluded"
Add-FixtureCommit $repo3 "worklogs/session.md" "mentions $excludedBranch" "seed"
Add-FixtureCommit $repo3 "reviews/r1.md" "also mentions $excludedBranch" "seed"
Add-FixtureCommit $repo3 "proposals/p1.md" "also mentions $excludedBranch" "seed"

$excludedResult = Test-BranchIsMentioned $repo3 $excludedBranch
Test-Case "tracked-but-excluded-dir mention is not a pin" ($null -eq $excludedResult) "expected null, got $($excludedResult | ConvertTo-Json -Compress)"

Add-FixtureCommit $repo3 "docs/note.md" "now mentions $excludedBranch in-scope" "seed2"
$inScopeResult = Test-BranchIsMentioned $repo3 $excludedBranch
Test-Case "same branch, now also mentioned in-scope: pinned" ($null -ne $inScopeResult) "expected a hit, got null"

# Recidivism on this same function - a case-insensitive, boundary-free substring
# search treated an ordinary English word and an identifier fragment as a pin. Both fixtures
# below reproduce the SHAPE of the two cases found live during a re-check of two short
# scratch branch names - using different stand-in branch names here on purpose, so this test
# file's own fixtures don't themselves become a fresh tracked mention of the real branch names
# and re-pin them (those two are supposed to become deletable once this fix lands).
Write-Case "AC-1: ordinary word in prose is not a false pin (recidivism shape: capitalized common word)"

$repo4 = New-GitFixtureRepo "false-pin-word-in-prose"
$wordBranch = "trunk"
Add-FixtureCommit $repo4 "docs/note.md" "Trunk allocation x fleet size" "seed"
$wordResult = Test-BranchIsMentioned $repo4 $wordBranch
Test-Case "capitalized English word 'Trunk' does not pin lowercase branch 'trunk'" ($null -eq $wordResult) "expected null, got $($wordResult | ConvertTo-Json -Compress)"

Write-Case "AC-1: substring inside a camelCase identifier is not a false pin (recidivism shape: lowercase branch as a fragment of a larger identifier)"

$repo5 = New-GitFixtureRepo "false-pin-identifier-substring"
$idBranch = "objid"
Add-FixtureCommit $repo5 "scripts/example.ps1" "function Get-MergedObjIdCache() { }" "seed"
$idResult = Test-BranchIsMentioned $repo5 $idBranch
Test-Case "'objid' inside identifier 'ObjIdCache' does not pin" ($null -eq $idResult) "expected null, got $($idResult | ConvertTo-Json -Compress)"

Write-Case "AC-2: real pin (word-boundary-safe, exact-case) still resolves"

$repo6 = New-GitFixtureRepo "real-pin-still-found"
$realPin = "fix/issue-131-pre-push-stale-main"
Add-FixtureCommit $repo6 "docs/roles/worker.md" "the pinned branch is `` $realPin `` - do not delete" "seed"
$realPinResult = Test-BranchIsMentioned $repo6 $realPin
Test-Case "real pin, exact case, punctuation-delimited: still found" ($null -ne $realPinResult) "expected a hit, got null"
Test-Case "real pin hit points at the right file" ($realPinResult.File -eq 'docs/roles/worker.md') "got $($realPinResult.File)"

Write-Case "AC-2 reverse direction: a mention that used to be found by bare substring must still be found here, and a case-differing near-miss of the SAME text must correctly stop matching"

$repo7 = New-GitFixtureRepo "reverse-direction"
$realPin2 = "fix/issue-131-pre-push-stale-main"
# Genuine mention: exact case, backtick-delimited - this is the shape every real pin reference
# in this repo actually takes (docs/roles/worker.md, dispatcher.md). Must still be found.
Add-FixtureCommit $repo7 "docs/roles/worker.md" "recorded instance: `` $realPin2 `` holds proof" "seed"
$stillFound = Test-BranchIsMentioned $repo7 $realPin2
Test-Case "genuine exact-case mention still found after tightening the match" ($null -ne $stillFound) "expected a hit, got null"

# Adversarial near-miss of the SAME branch name: a doc that only differs by case (e.g. a
# sentence-initial capitalization slip) must NOT count as a pin post-fix, even though the old
# case-insensitive bare-substring check would have matched it. This is the exact tradeoff the fix
# accepts - proven here to point only at a synthetic near-miss, never at any real pin mention in
# this repo (AC-2/AC-4 re-verify the real `docs/roles/worker.md` and `dispatcher.md` mentions
# keep their exact case, so this tradeoff never actually fires against them).
$repo8 = New-GitFixtureRepo "reverse-direction-case-drop"
$caseDifferentMention = $realPin2.ToUpperInvariant()
Add-FixtureCommit $repo8 "docs/scratch.md" "typo'd reference: $caseDifferentMention" "seed"
$caseMiss = Test-BranchIsMentioned $repo8 $realPin2
Test-Case "case-differing near-miss of a real pin's name no longer matches (accepted tradeoff of case-sensitive matching)" ($null -eq $caseMiss) "expected null (case must not match), got $($caseMiss | ConvertTo-Json -Compress)"

# Independent review of the word-boundary fix found two shapes left uncovered by the tests
# above; the AC-1 and AC-2 fixtures below cover them.
#
# All-lowercase substring collision. Both fixtures above ('trunk'/'Trunk',
# 'objid' inside 'ObjIdCache') differ in case from their false-positive text, so
# -CaseSensitive alone already rejects them and the test never actually exercises the
# boundary check (\b, now the (?<!\w)/(?!\w) lookaround) on its own. This fixture matches in
# case on purpose ('base' inside 'database', both lowercase) so only the boundary construct -
# not case-sensitivity - is what makes it correctly not-a-pin. Confirmed by mutation:
# temporarily reverting the pattern in scripts/lib/branch-pin-check.ps1 to a bare
# [regex]::Escape($branch), with no boundary assertions at all, turns this specific test red
# while the false-positive-shaped tests above (which rely on case, not boundaries) stay green -
# this is the test that was missing, not a new code path in the library.
Write-Case "AC-1: all-lowercase substring collision ('base' inside 'database') is not a false pin"

$repo9 = New-GitFixtureRepo "all-lowercase-collision"
$collisionBranch = "base"
Add-FixtureCommit $repo9 "docs/note.md" "the database schema needs a migration" "seed"
$collisionResult = Test-BranchIsMentioned $repo9 $collisionBranch
Test-Case "'base' inside all-lowercase 'database' does not pin (boundary check alone, not case, rejects it)" ($null -eq $collisionResult) "expected null, got $($collisionResult | ConvertTo-Json -Compress)"

# Branch name ending in a non-word character. A bare \b...\b pattern anchors its
# boundary at the pattern's OWN first/last character, which only works when that character is
# a word character. A hypothetical branch ending in '-' (unreachable today only by
# convention - every branch in this repo is type/issue-N[-slug], checked via `git branch -r`
# when this was found, not guaranteed by the code) compiled, under the old pattern, to
# \brelease-\b; \b cannot match between two non-word characters (the trailing '-' and a
# following space or end-of-string), so a genuine tracked mention would silently fail to
# match - a miss in the dangerous direction (undetected pin, deletion proceeds).
# scripts/lib/branch-pin-check.ps1 now uses (?<!\w)...(?!\w) lookaround instead, which asserts
# against the surrounding text rather than the pattern's own edge characters and closes this
# gap. This fixture proves the fix, not merely today's naming convention: it is exactly the
# shape the issue names, and it must be found.
Write-Case "AC-2: branch name ending in a non-word character is still found as a genuine pin"

$repo10 = New-GitFixtureRepo "trailing-non-word-branch"
$trailingBranch = "release-"
Add-FixtureCommit $repo10 "docs/roles/worker.md" "the pinned branch is release- for context" "seed"
$trailingResult = Test-BranchIsMentioned $repo10 $trailingBranch
Test-Case "branch name ending in '-' followed by a space is still found as a genuine pin (lookaround fix)" ($null -ne $trailingResult) "expected a hit, got null - the dangerous-direction miss (undetected pin)"
Test-Case "trailing-non-word-branch hit points at the tracked file" ($null -eq $trailingResult -or $trailingResult.File -eq 'docs/roles/worker.md') "got $($trailingResult | ConvertTo-Json -Compress)"

Complete-Tests
