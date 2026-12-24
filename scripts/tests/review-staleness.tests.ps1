# Pester regression for scripts/lib/review-staleness.ps1: the three-outcome
# classifier for "does an approval survive a main-merge" - Stands / RangeDiff / FullReview.
#
# Part 1 exercises the pure classifier (Get-ReviewStalenessOutcome) directly with hand-built
# patch-ids and file lists - no git process at all, same "Pester + Mock at the call boundary"
# shape gate-canon.md Rule 1 item 2 asks for.
#
# Part 2 exercises the git-dependent wrapper (Get-ReviewStalenessOutcomeFromGit) against a
# throwaway fixture repo built with real `git init`/commits (same shape
# scripts/tests/canon-probe-sweep.tests.ps1 already uses for its own fixture repos) - this is
# the only way to prove `git merge-base`/`git diff`/`git patch-id` are combined correctly, since
# a Mock of those primitives would just restate the code under test.

if (-not $env:ANWISA_PESTER_SELFRUN) {
    . (Join-Path $PSScriptRoot "helpers\invoke-pester-selfrun.ps1")
    Invoke-PesterSelfRunOrExit -ScriptPath $PSCommandPath
}

Describe "review-staleness.ps1" {

    BeforeAll {
        $script:LibScript = Join-Path (Split-Path -Parent $PSScriptRoot) "lib\review-staleness.ps1"
        . $script:LibScript

        $script:FixtureRoot = Join-Path ([System.IO.Path]::GetTempPath()) "review-staleness-fixture-$([guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Force -Path $script:FixtureRoot | Out-Null
    }

    AfterAll {
        if ($script:FixtureRoot -and (Test-Path -LiteralPath $script:FixtureRoot)) {
            Remove-Item -LiteralPath $script:FixtureRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    # ---------------------------------------------------------------------------------------
    # Part 1: the pure classifier
    # ---------------------------------------------------------------------------------------

    Context "Get-ReviewStalenessOutcome (pure)" {

        It "same patch-id, no overlap between main-touched files and the PR's own files - Stands" {
            $outcome = Get-ReviewStalenessOutcome -OldPatchId "abc123" -NewPatchId "abc123" `
                -PrFiles @("scripts/verify.ps1") -MainTouchedFiles @("docs/unrelated.md")

            $outcome | Should -Be "Stands"
        }

        It "same patch-id, no main-touched files at all - Stands" {
            $outcome = Get-ReviewStalenessOutcome -OldPatchId "abc123" -NewPatchId "abc123" `
                -PrFiles @("scripts/verify.ps1") -MainTouchedFiles @()

            $outcome | Should -Be "Stands"
        }

        It "same patch-id, main touched a file the PR also touches - RangeDiff (owner decision outcome 2)" {
            $outcome = Get-ReviewStalenessOutcome -OldPatchId "abc123" -NewPatchId "abc123" `
                -PrFiles @("scripts/verify.ps1", "scripts/lib/gates.ps1") -MainTouchedFiles @("scripts/lib/gates.ps1")

            $outcome | Should -Be "RangeDiff"
        }

        It "file overlap match is case-insensitive, same convention as gh's own filename field" {
            $outcome = Get-ReviewStalenessOutcome -OldPatchId "abc123" -NewPatchId "abc123" `
                -PrFiles @("Scripts/Verify.ps1") -MainTouchedFiles @("scripts/verify.ps1")

            $outcome | Should -Be "RangeDiff"
        }

        It "different patch-id - FullReview, regardless of file overlap (the PR's own diff changed)" {
            $outcome = Get-ReviewStalenessOutcome -OldPatchId "abc123" -NewPatchId "def456" `
                -PrFiles @("scripts/verify.ps1") -MainTouchedFiles @()

            $outcome | Should -Be "FullReview"
        }

        It "a null old patch-id (empty prior diff) differing from a real new one - FullReview" {
            $outcome = Get-ReviewStalenessOutcome -OldPatchId $null -NewPatchId "def456" `
                -PrFiles @("scripts/verify.ps1") -MainTouchedFiles @()

            $outcome | Should -Be "FullReview"
        }
    }

    # ---------------------------------------------------------------------------------------
    # Part 2: the git-dependent wrapper, against a real fixture repo
    # ---------------------------------------------------------------------------------------

    Context "Get-ReviewStalenessOutcomeFromGit (fixture repo)" {

        function script:New-FixtureRepo([string]$Name) {
            $path = Join-Path $script:FixtureRoot $Name
            New-Item -ItemType Directory -Force -Path $path | Out-Null
            Push-Location $path
            try {
                & git init --quiet
                & git config user.email "fixture@example.com"
                & git config user.name "fixture"
                "base" | Set-Content -LiteralPath (Join-Path $path "base.txt") -Encoding UTF8
                & git add -A
                & git commit --quiet -m "base commit"
                & git branch --quiet -M main
            }
            finally { Pop-Location }
            return $path
        }

        It "outcome 1 (Stands): the reviewed head only gets a no-op main-merge - no PR file touched by main" {
            $repo = New-FixtureRepo "case-stands"
            Push-Location $repo
            try {
                & git checkout --quiet -b feature/pr
                "pr content" | Set-Content -LiteralPath (Join-Path $repo "pr-file.txt") -Encoding UTF8
                & git add -A
                & git commit --quiet -m "PR's own change"
                $reviewedHead = (& git rev-parse HEAD).Trim()

                & git checkout --quiet main
                "unrelated main change" | Set-Content -LiteralPath (Join-Path $repo "main-only.txt") -Encoding UTF8
                & git add -A
                & git commit --quiet -m "main moves on, no overlap with the PR"

                & git checkout --quiet feature/pr
                & git merge --quiet main -m "Merge branch 'main' into feature/pr"
                $currentHead = (& git rev-parse HEAD).Trim()

                $outcome = Get-ReviewStalenessOutcomeFromGit -RepoPath $repo -ReviewedHead $reviewedHead -CurrentHead $currentHead -PrFiles @("pr-file.txt") -BaseRef "main"
                $outcome | Should -Be "Stands"
            }
            finally { Pop-Location }
        }

        It "outcome 2 (RangeDiff): main touches a file the PR itself also touches, PR's own diff unchanged" {
            $repo = New-FixtureRepo "case-rangediff"
            Push-Location $repo
            try {
                "shared" | Set-Content -LiteralPath (Join-Path $repo "shared.txt") -Encoding UTF8
                & git add -A
                & git commit --quiet -m "shared.txt exists on main before the PR branches"

                & git checkout --quiet -b feature/pr
                "pr content" | Set-Content -LiteralPath (Join-Path $repo "pr-file.txt") -Encoding UTF8
                & git add -A
                & git commit --quiet -m "PR's own change"
                $reviewedHead = (& git rev-parse HEAD).Trim()

                & git checkout --quiet main
                "main edited the shared file" | Add-Content -LiteralPath (Join-Path $repo "shared.txt")
                & git add -A
                & git commit --quiet -m "main touches shared.txt, which the PR also touches"

                & git checkout --quiet feature/pr
                & git merge --quiet main -m "Merge branch 'main' into feature/pr"
                $currentHead = (& git rev-parse HEAD).Trim()

                $outcome = Get-ReviewStalenessOutcomeFromGit -RepoPath $repo -ReviewedHead $reviewedHead -CurrentHead $currentHead -PrFiles @("pr-file.txt", "shared.txt") -BaseRef "main"
                $outcome | Should -Be "RangeDiff"
            }
            finally { Pop-Location }
        }

        It "outcome 3 (FullReview): a merge conflict resolution changes a hunk the PR itself carries" {
            $repo = New-FixtureRepo "case-conflict"
            Push-Location $repo
            try {
                "line one`nline two`nline three" | Set-Content -LiteralPath (Join-Path $repo "conflict.txt") -Encoding UTF8
                & git add -A
                & git commit --quiet -m "conflict.txt exists before the PR branches"

                & git checkout --quiet -b feature/pr
                "line one`nPR CHANGED THIS LINE`nline three" | Set-Content -LiteralPath (Join-Path $repo "conflict.txt") -Encoding UTF8
                & git add -A
                & git commit --quiet -m "PR's own change to conflict.txt"
                $reviewedHead = (& git rev-parse HEAD).Trim()

                & git checkout --quiet main
                "line one`nMAIN CHANGED THIS LINE`nline three" | Set-Content -LiteralPath (Join-Path $repo "conflict.txt") -Encoding UTF8
                & git add -A
                & git commit --quiet -m "main changes the same line"

                & git checkout --quiet feature/pr
                & git merge main -m "Merge branch 'main' into feature/pr" 2>$null | Out-Null
                # Resolve the conflict by keeping the PR's own line - the resulting merge commit's
                # own diff-from-merge-base now differs from the reviewed head's (a real hunk moved).
                "line one`nPR CHANGED THIS LINE`nline three" | Set-Content -LiteralPath (Join-Path $repo "conflict.txt") -Encoding UTF8
                & git add -A
                & git commit --quiet -m "Merge branch 'main' into feature/pr"
                $currentHead = (& git rev-parse HEAD).Trim()

                $outcome = Get-ReviewStalenessOutcomeFromGit -RepoPath $repo -ReviewedHead $reviewedHead -CurrentHead $currentHead -PrFiles @("conflict.txt") -BaseRef "main"
                $outcome | Should -Be "FullReview"
            }
            finally { Pop-Location }
        }

        It "outcome 3 (FullReview): a direct new commit on the PR branch (e.g. an evidence-snapshot recapture) with no main-merge at all" {
            $repo = New-FixtureRepo "case-direct-commit"
            Push-Location $repo
            try {
                & git checkout --quiet -b feature/pr
                "first snapshot" | Set-Content -LiteralPath (Join-Path $repo "docs-evidence.txt") -Encoding UTF8
                & git add -A
                & git commit --quiet -m "PR's own first commit"
                $reviewedHead = (& git rev-parse HEAD).Trim()

                "recaptured snapshot" | Set-Content -LiteralPath (Join-Path $repo "docs-evidence.txt") -Encoding UTF8
                & git add -A
                & git commit --quiet -m "recapture evidence snapshot after main moved on"
                $currentHead = (& git rev-parse HEAD).Trim()

                $outcome = Get-ReviewStalenessOutcomeFromGit -RepoPath $repo -ReviewedHead $reviewedHead -CurrentHead $currentHead -PrFiles @("docs-evidence.txt") -BaseRef "main"
                $outcome | Should -Be "FullReview"
            }
            finally { Pop-Location }
        }

        It "reviewed head equal to current head is Stands without touching git at all" {
            $repo = New-FixtureRepo "case-same-head"
            $outcome = Get-ReviewStalenessOutcomeFromGit -RepoPath $repo -ReviewedHead "same-sha" -CurrentHead "same-sha" -PrFiles @("anything.txt") -BaseRef "main"
            $outcome | Should -Be "Stands"
        }

        It "outcome 3 (FullReview): a whitespace/indent-only new commit on the PR branch, no main-merge at all" {
            $repo = New-FixtureRepo "case-whitespace-only"
            Push-Location $repo
            try {
                & git checkout --quiet -b feature/pr
                "job:`n  if: false`n  run: echo hi" | Set-Content -LiteralPath (Join-Path $repo "wf.yml") -Encoding UTF8
                & git add -A
                & git commit --quiet -m "PR's own first commit"
                $reviewedHead = (& git rev-parse HEAD).Trim()

                # Re-indent the same line one level deeper - no textual/semantic change by a
                # whitespace-insensitive comparison, but a real change in this repo's own
                # YAML/Python sources, where indentation is content, not decoration.
                "job:`n      if: false`n  run: echo hi" | Set-Content -LiteralPath (Join-Path $repo "wf.yml") -Encoding UTF8
                & git add -A
                & git commit --quiet -m "re-indent one line, no main-merge involved"
                $currentHead = (& git rev-parse HEAD).Trim()

                $outcome = Get-ReviewStalenessOutcomeFromGit -RepoPath $repo -ReviewedHead $reviewedHead -CurrentHead $currentHead -PrFiles @("wf.yml") -BaseRef "main"
                $outcome | Should -Be "FullReview"
            }
            finally { Pop-Location }
        }

        It "an unresolvable reviewed head (e.g. one that never existed, or already garbage-collected) throws rather than guessing an outcome" {
            $repo = New-FixtureRepo "case-unresolvable"
            Push-Location $repo
            try {
                $currentHead = (& git rev-parse HEAD).Trim()
            }
            finally { Pop-Location }

            # No "origin" remote at all in this fixture - Get-EnsureGitRef inside
            # Get-ReviewStalenessOutcomeFromGit attempts (and silently swallows the failure of) a
            # targeted fetch before the merge-base call below, same as it always did; a SHA that
            # never existed anywhere still cannot be produced by that attempt, so this still
            # throws exactly as before that fetch existed.
            { Get-ReviewStalenessOutcomeFromGit -RepoPath $repo -ReviewedHead "0000000000000000000000000000000000dead" -CurrentHead $currentHead -PrFiles @("base.txt") -BaseRef "main" } | Should -Throw
        }

        # The former merge lane's own `gh pr update-branch`
        # call never rebased (confirmed against gh's own --help text and, live, against a game
        # repository PR's actual post-update head, a two-parent merge commit) - the case below is a
        # genuine REBASE, which nothing in this repository's production code path currently
        # performs, added because the library's earlier header comment named it as the
        # explicitly out-of-scope assumption ("the ordinary case"), and the task's own AC
        # asks for coverage of "rebase or merge" leaving an unchanged diff green either way -
        # not because a caller was found doing it today.
        It "outcome 1 (Stands) after a REBASE (not merge) with identical diff and no file overlap - the reviewed head is fetched by SHA from the remote when a fresh checkout never had it" {
            $originPath = Join-Path $script:FixtureRoot "case-rebase-origin.git"
            New-Item -ItemType Directory -Force -Path $originPath | Out-Null
            Push-Location $originPath
            try { & git init --quiet --bare } finally { Pop-Location }

            $workPath = Join-Path $script:FixtureRoot "case-rebase-work"
            & git clone --quiet $originPath $workPath
            Push-Location $workPath
            try {
                & git config user.email "fixture@example.com"
                & git config user.name "fixture"
                "base" | Set-Content -LiteralPath (Join-Path $workPath "base.txt") -Encoding UTF8
                & git add -A
                & git commit --quiet -m "base commit"
                & git branch --quiet -M main
                & git push --quiet -u origin main

                & git checkout --quiet -b feature/pr
                "pr content" | Set-Content -LiteralPath (Join-Path $workPath "pr-file.txt") -Encoding UTF8
                & git add -A
                & git commit --quiet -m "PR's own change"
                & git push --quiet origin feature/pr
                $reviewedHead = (& git rev-parse HEAD).Trim()

                & git checkout --quiet main
                "unrelated main change" | Set-Content -LiteralPath (Join-Path $workPath "main-only.txt") -Encoding UTF8
                & git add -A
                & git commit --quiet -m "main moves on, no overlap with the PR"
                & git push --quiet origin main

                # Rebase feature/pr onto the new main - same net diff, brand-new commit SHAs.
                # Unlike a merge, $reviewedHead is NOT an ancestor of the result any more; the
                # force-push below leaves it referenced by no branch at all.
                & git checkout --quiet feature/pr
                & git rebase --quiet main
                & git push --quiet --force origin feature/pr
                $currentHead = (& git rev-parse HEAD).Trim()
            }
            finally { Pop-Location }

            # A FRESH clone - the shape a plain network `git clone` produces - only
            # ever fetches what origin's CURRENT refs point to; the abandoned pre-rebase PR head
            # is not among them, so this checkout genuinely never had it, not merely "unreachable
            # from a ref it does have". `--no-local`: both repos happen to sit on the same
            # filesystem in this fixture, and git's local-clone optimization hardlinks the WHOLE
            # objects directory (including unreachable/dangling objects) rather than transferring
            # only what is reachable from a ref - the same shortcut a real network clone (what
            # a production clone actually does) never takes. Without this
            # flag the fixture would smuggle the dangling commit in for free and prove nothing.
            $freshClonePath = Join-Path $script:FixtureRoot "case-rebase-fresh-clone"
            & git clone --quiet --no-local $originPath $freshClonePath
            git -C $freshClonePath cat-file -e "$reviewedHead^{commit}" 2>$null
            $LASTEXITCODE | Should -Not -Be 0 # sanity: absent before Get-EnsureGitRef's own fetch runs

            $outcome = Get-ReviewStalenessOutcomeFromGit -RepoPath $freshClonePath -ReviewedHead $reviewedHead -CurrentHead $currentHead -PrFiles @("pr-file.txt") -BaseRef "origin/main"
            $outcome | Should -Be "Stands"
        }
    }
}
