# Auto-detects verify.ps1's own scope from a git diff, so the decision "what to skip" lives
# in ONE place both entry points can reach.
#
# Why this exists: .github/workflows/verify.yml is deliberately thin (an owner decision) - it
# runs plain `pwsh ./scripts/verify.ps1`, no flags, so it always paid for the
# full ~21-32 minute run even on a docs-only PR. The now-deleted pre-push hook
# (.githooks/pre-push) used to narrow locally by computing its OWN diff in bash and passing
# -SkipInfraTests/-OnlyInfraFiles explicitly - so the narrowing existed, but only for the one
# caller that had gone to the trouble of proving it, exactly the drift the thin-workflow rule
# warns against ("every decision this workflow could make... belongs in scripts/verify.ps1
# itself"). This file gives verify.ps1 the same diff-proving ability the pre-push hook used to
# have, so a caller that passes no explicit flag (CI, or a bare local run) gets narrowed too,
# without verify.yml growing a single line of decision logic.
#
# Trust model, same as -SkipInfraTests/-OnlyInfraFiles's own doc comments in
# verify.ps1: this function decides for a caller that did NOT itself already prove the diff
# (an explicit flag from a caller that has, e.g. scripts/verify-incremental.ps1, is trusted
# as-is by verify.ps1 and this function is never consulted there - see verify.ps1's own
# "auto-narrowing" block). "Determined = $false" is the
# safe fallback signal - full run, nothing skipped - for every case this function cannot prove
# cleanly: no origin/main, no merge-base, a failed git call, or (see below) a caller whose HEAD
# does not actually carry a PR-shaped diff against origin/main at all.
#
# Dot-sourced, guarded by Test-Path at the call site in verify.ps1 - same safety property
# incremental-selection.ps1 already established: an environment without this
# file (e.g. a disposable pre-push test fixture repo carrying only a logging-stub
# scripts/verify.ps1) narrows NOTHING and behaves byte-for-byte as verify.ps1 always has - full
# run, every tier - never a guess.

# The ONE ceiling on a PR's diff-selected infra test files; verify.ps1 and
# scripts/pr-selection-replay.ps1 both read it.
$script:PrInfraMaxSelected = 60

function Get-PrInfraDecision {
    # The PR path's three-way decision, one place, tested. 'skip' = confidently
    # nothing to check (empty diff, a duplicate of main); 'select' = run OnlyInfraFiles;
    # 'full' = unsure (no scope, undetermined, or scripts/ touched and nothing mapped).
    param($Scope)
    if (-not $Scope -or -not $Scope.Determined) { return 'full' }
    if ($Scope.SkipInfra) { return 'skip' }
    if (@($Scope.OnlyInfraFiles).Count -gt 0) { return 'select' }
    return 'full'
}

function Get-VerifyAutoScope {
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [string]$BaseRef = "origin/main",
        [string]$TestsDir,
        # PR selection: reverse-reference hops added to
        # the changed set before selecting (Expand-ReverseDependencies), and test files that run
        # on EVERY narrowed selection (the selection mechanism's own tests, repo-wide scanners).
        # Both default to off, so every other caller is byte-for-byte what it was.
        [int]$ClosureDepth = 0,
        [string[]]$AlwaysTests = @(),
        # Ceiling for the reverse-reference selection. When the closure picks more
        # test files than this, the selection falls back to depth 0 (direct guards only) - still
        # a selection, never the full set. 0 = no ceiling (every other caller unchanged).
        [int]$MaxSelected = 0,
        [switch]$IncludeTemplateContracts
    )

    if (-not $TestsDir) { $TestsDir = Join-Path $Root "scripts/tests" }

    $result = [pscustomobject]@{
        Determined     = $false
        SkipInfra      = $false
        OnlyInfraFiles = @()
        Reason         = ""
        ChangedCount   = 0
    }

    Push-Location $Root
    try {
        $null = git rev-parse --verify --quiet $BaseRef 2>$null
        if ($LASTEXITCODE -ne 0) {
            $result.Reason = "$BaseRef does not resolve - the diff base is unknown"
            return $result
        }

        $headSha = (git rev-parse HEAD 2>$null)
        if ($LASTEXITCODE -ne 0 -or -not $headSha) {
            $result.Reason = "HEAD does not resolve"
            return $result
        }

        $mergeBase = (git merge-base HEAD $BaseRef 2>$null)
        if ($LASTEXITCODE -ne 0 -or -not $mergeBase) {
            $result.Reason = "merge-base(HEAD, $BaseRef) not found"
            return $result
        }

        # Guard against verify-main.yml's hourly full-repo safety net: that job runs verify.ps1 with HEAD already ON (or an
        # ancestor of) origin/main - there merge-base(HEAD, origin/main) equals HEAD itself, no
        # PR-shaped diff exists to narrow by at all. Treating that as "nothing changed" would
        # turn the one job that exists specifically to catch cross-PR interaction breakage
        # (a break visible only in the MERGED result, not in any single PR's own diff) into a
        # silent no-op. Narrowing only ever
        # applies when HEAD carries commit(s) origin/main does not have - the genuine "one PR's
        # diff against its base" shape verify.yml's `pull_request` trigger produces (there HEAD
        # is the PR's merge commit, whose diff against origin/main's tip is exactly the PR's own
        # changed files, thanks to a clean merge).
        if ($mergeBase -eq $headSha) {
            $result.Reason = "HEAD == merge-base($BaseRef) - not a PR diff (for example, a full run on main), narrowing does not apply"
            return $result
        }

        # --name-status -M, not --name-only: a rename/copy line ("R100<TAB>old<TAB>new") is
        # the only shape that carries the OLD path at all - --name-only, even with -M passed
        # alongside it, reports only the new name (reproduced on a throwaway repo: `git mv
        # pr-gates.yml pr-gates2.yml` then `git diff --name-only -M` prints just "pr-gates2.yml"). Losing the old name matters here
        # specifically because Get-IncrementalTestSelection's content-reference match (Case 3
        # below) finds a guard by searching test file TEXT for a changed file's name -
        # scripts/tests/pr-gates-invariants-check.tests.ps1 names ".github/workflows/pr-gates.yml"
        # literally - so a rename that drops the old name from the seed set makes that guard
        # invisible to the very diff that renamed its target, and the tier is judged
        # "nothing here guards this" for exactly the diff a guard exists to catch. Both names go
        # into $changed below so the seed set covers pre- and post-rename text alike; the rename
        # target (new path) is also what a same-content-different-name rewrite already covers,
        # so this only ever adds coverage, never removes it (renaming the GUARD file itself stays
        # safe on its own, unaffected by this: Get-IncrementalTestSelection matches by content, not
        # by the test file's own name).
        $statusOutput = @(git diff --name-status -M $mergeBase HEAD 2>$null)
        if ($LASTEXITCODE -ne 0) {
            $result.Reason = "git diff --name-status -M $mergeBase..HEAD failed"
            return $result
        }

        # Rename/copy line parsing is shared with scripts/verify-incremental.ps1's own
        # Get-ChangedPaths: one function decides what a "changed path" is for a --name-status -M
        # line, instead of two hand-rolled copies of the same R/C-line handling that had already
        # drifted apart once.
        $diffPathsLib = Join-Path $PSScriptRoot "git-diff-paths.ps1"
        if (-not (Test-Path $diffPathsLib)) {
            $result.Determined = $false
            $result.Reason = "scripts/lib/git-diff-paths.ps1 unavailable - nothing can safely parse the rename/copy lines of the diff"
            return $result
        }
        . $diffPathsLib
        $changed = @(Get-RenameAwareChangedPaths -NameStatusLines $statusOutput)

        # Over-inclusive on purpose (same rule scripts/lib/incremental-selection.ps1 documents
        # for itself): also folds in uncommitted working-tree changes, so a local `verify.ps1`
        # run BEFORE a commit is not narrowed against a diff that understates what is actually
        # on disk. A false positive here (an extra path considered "changed") only costs a
        # slightly wider - never narrower - scope; a missed one would be a real coverage gap.
        $statusLines = @(git status --porcelain 2>$null)
        foreach ($line in $statusLines) {
            if ($line.Length -gt 3) {
                $p = $line.Substring(3).Trim()
                if ($p -match '->') {
                    # Rename/copy line ("R  old -> new", staged-but-uncommitted `git mv`): the
                    # same defect as the committed-range loop above, just for the
                    # working tree instead of a commit range. Keeping only the
                    # new name drops the old path from the seed set entirely, so a guard that
                    # names the file by its OLD name (e.g. a test asserting on the pre-rename
                    # path) is invisible to the very diff that renamed its target - exactly the
                    # gap closed above for `git diff --name-status -M`, reproduced here for
                    # `git status --porcelain` on a staged, not-yet-committed rename. Both names
                    # go in, same reasoning as $changed above: this only ever adds coverage.
                    $renameParts = $p -split '->'
                    $oldPath = $renameParts[0].Trim()
                    $newPath = $renameParts[-1].Trim()
                    if ($oldPath) { $changed += $oldPath }
                    $p = $newPath
                }
                if ($p) { $changed += $p }
            }
        }
        $changed = @($changed | Where-Object { $_ } | Sort-Object -Unique)

        $result.Determined = $true
        $result.ChangedCount = $changed.Count

        if ($changed.Count -eq 0) {
            $result.SkipInfra = $true
            $result.Reason = "$BaseRef..HEAD and the working tree do not differ - nothing to check beyond the base"
            return $result
        }

        # ONE path set, ONE decision. Before this issue there were two different
        # definitions of "a relevant change" inside this single function: the SKIP decision was
        # made from a bare '^scripts/' prefix, while the SELECTION that decides WHICH test files
        # to run was fed a wider set of prefixes. A pull request whose diff touched only the wide
        # half - '.github/workflows/pr-gates.yml' is the recorded case - was therefore judged
        # "scripts/ was not touched", the whole scripts/tests tier was skipped, and the selector that
        # would have named that file's own guards was never consulted at all. Measured live on
        # 24.7 s on CI against 197 s for the same commit's full local run, with
        # pr-gates-invariants-check.tests.ps1 and pr-gates-review-skip.tests.ps1 - the two files
        # that exist to keep a job-level `if:` publishing a `skipped` check run under a
        # required context's name (blocking a PR forever) from landing again - among the tests
        # that never ran. A change to pr-gates.yml would have driven past its own guard.
        #
        # The rule that replaces it is evidence-based, not prefix-based: the tier may be skipped
        # only when NO test file in it can be connected to ANY changed path. "Can be connected"
        # is not re-implemented here - it is exactly Get-IncrementalTestSelection, the same
        # function that already decides the narrowing, now asked about the whole diff rather than
        # a hand-maintained slice of it. That removes the class, not the instance: any future
        # path (a new top-level config file, a new .github/ directory) is covered the day a test
        # starts referencing it, with no prefix list to remember to update. The prefix list this
        # replaced is gone for the same reason - it was the bug's own mechanism.
        #
        # The one asymmetry that stays is the pre-existing safe fallback, unchanged: a change
        # under scripts/ that maps to NO test file runs the FULL tier (an unmapped change is a
        # coverage gap, and a coverage gap is a reason to run everything). Outside scripts/, an
        # unmapped change means nothing guards it, and skipping is the honest answer.
        $scriptsPattern = '^scripts/'

        $touchesScripts = $false
        $normalizedChanged = [System.Collections.Generic.List[string]]::new()
        foreach ($raw in $changed) {
            $p = $raw -replace '\\', '/'
            if ($p -match $scriptsPattern) { $touchesScripts = $true }
            $normalizedChanged.Add($p)
        }

        # Resolved next to THIS file ($PSScriptRoot), not under $Root: $Root is whichever git
        # working tree is being diffed (a real checkout in production, a small throwaway fixture
        # repo in this file's own tests, scripts/tests/verify-scope.tests.ps1) - the selector
        # script itself always ships as this file's own sibling, in the same scripts/lib/
        # directory, regardless of which tree's history is being inspected.
        #
        # Missing selector: the skip decision DEPENDS on this function's answer, so
        # "not available" can no longer fall through to a skip - that would be a guess in the
        # fail-open direction, which is the exact shape of the defect this issue fixes. It
        # reports Determined = $false instead, this file's own documented signal for "cannot
        # prove it - run everything, narrow nothing". It never happens in the real repository
        # (verify.ps1's Test-Path guard around THIS file already keeps a fixture without
        # scripts/lib/ from reaching here at all); the branch exists so the safe direction is
        # written down rather than assumed.
        $selLib = Join-Path $PSScriptRoot "incremental-selection.ps1"
        if (-not (Test-Path $selLib)) {
            $result.Determined = $false
            $result.Reason = "scripts/lib/incremental-selection.ps1 unavailable - nothing can prove that no tests guard the changed paths"
            return $result
        }
        . $selLib
        $selectionPaths = @($normalizedChanged)
        if ($ClosureDepth -gt 0) {
            $selectionPaths = @(Expand-ReverseDependencies -Changed $selectionPaths -ScriptsDir (Join-Path $Root "scripts") -Depth $ClosureDepth)
        }
        $sel = Get-IncrementalTestSelection -ChangedScriptsPaths $selectionPaths -TestsDir $TestsDir
        $guards = @()
        if ($null -ne $sel) { $guards = @($sel) }

        $capNote = ""
        if ($ClosureDepth -gt 0 -and $MaxSelected -gt 0 -and $guards.Count -gt $MaxSelected) {
            $wide = $guards.Count
            $sel0 = Get-IncrementalTestSelection -ChangedScriptsPaths @($normalizedChanged) -TestsDir $TestsDir
            # No direct guards: keep the closure selection rather than turn it into the full set.
            if ($null -ne $sel0 -and @($sel0).Count -gt 0) {
                $guards = @($sel0)
                $selectionPaths = @($normalizedChanged)
                $capNote = "; the reverse hop selected $wide files (> the ceiling of $MaxSelected) - selection by direct links"
            }
        }
        # Hard bound (a judge decision): depth 0 itself above the ceiling keeps only the
        # first $MaxSelected direct guards (sorted, deterministic); the rest is deferred to the
        # daily run. It stays a selection, never the full set. The cut keeps
        # first the test files the diff itself adds/changes and the `<script>.tests.ps1` of each
        # changed script, then the rest sorted.
        if ($MaxSelected -gt 0 -and $guards.Count -gt $MaxSelected) {
            $direct = $guards.Count
            $priority = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
            foreach ($p in $normalizedChanged) {
                $leaf = [System.IO.Path]::GetFileName($p)
                if ($p -match '^scripts/tests/[^/]+\.tests\.ps1$') { [void]$priority.Add($leaf) }
                elseif ($p -match '^scripts/.+\.ps1$') { [void]$priority.Add(($leaf -replace '\.ps1$', '.tests.ps1')) }
            }
            # Learned links (scripts/test-selection-links.json) are kept first too,
            # or a path with more guards than the ceiling would defer its linked test alphabetically.
            foreach ($t in @(Get-LinkedTestNames -Changed @($normalizedChanged) -TestsDir $TestsDir)) { [void]$priority.Add([string]$t) }
            $ownTests = @($priority | Where-Object { Test-Path -LiteralPath (Join-Path $TestsDir $_) } | Sort-Object)
            $rest = @($guards | Where-Object { -not $priority.Contains([string]$_) } | Sort-Object)
            $guards = @(@($ownTests) + $rest | Select-Object -First $MaxSelected)
            $capNote += "; $direct direct links above the ceiling of $MaxSelected - $MaxSelected selected, the rest deferred (daily run)"
        }

        # Unsure => full set: a scripts/ change no test is connected to leaves OnlyInfraFiles
        # empty with SkipInfra false (caller reads that as "run everything"). Only a selection
        # that is NOT that fallback gets the always-run tests added; adding them to the fallback
        # would turn "run everything" into "run three files".
        $alwaysAdded = 0
        $isFullFallback = $touchesScripts -and $guards.Count -eq 0
        if ($AlwaysTests.Count -gt 0 -and -not $isFullFallback) {
            $present = @($AlwaysTests | Where-Object { Test-Path -LiteralPath (Join-Path $TestsDir $_) })
            $before = $guards.Count
            $guards = @(@($guards) + $present | Sort-Object -Unique)
            $alwaysAdded = $guards.Count - $before
        }

        # Template-triggering PRs run the contracts moved to required shards by issue 4067.
        # Apply after the ordinary selection ceiling so a wide diff cannot drop one of them.
        $contractsAdded = 0
        if ($IncludeTemplateContracts -and -not $isFullFallback) {
            . (Join-Path $PSScriptRoot 'test-lanes.ps1')
            $contracts = @(Get-PrTemplateContractsForDiff -Root $Root -Changed $normalizedChanged.ToArray())
            if ($contracts.Count -gt 0) {
                $before = $guards.Count
                $guards = @($guards + $contracts | Sort-Object -Unique)
                $contractsAdded = $guards.Count - $before
            }
        }

        if ($touchesScripts) {
            $result.SkipInfra = $false
            if ($guards.Count -gt 0) { $result.OnlyInfraFiles = $guards }
        }
        else {
            $result.SkipInfra = ($guards.Count -eq 0)
            if ($guards.Count -gt 0) { $result.OnlyInfraFiles = $guards }
        }

        $infraNote =
            if ($result.SkipInfra) { "no test in scripts/tests guards the changed paths" }
            elseif ($result.OnlyInfraFiles.Count -gt 0) {
                $closureNote = if ($ClosureDepth -gt 0) { "; reverse links: $($selectionPaths.Count - $normalizedChanged.Count) script(s) added to the changed ones (depth $ClosureDepth)" } else { "" }
                $alwaysNote = if ($alwaysAdded -gt 0) { "; +$alwaysAdded always-run" } else { "" }
                $contractsNote = if ($contractsAdded -gt 0) { "; +$contractsAdded template contracts" } else { "" }
                "narrowing infra-tests to $($result.OnlyInfraFiles.Count) file(s) guarding the changed paths$closureNote$alwaysNote$contractsNote$capNote"
            }
            else { "scripts/ changed - infra-tests in full (narrowing found no connected files)" }
        $result.Reason = "$BaseRef..HEAD (+ working tree): $($changed.Count) changed paths; $infraNote"

        return $result
    }
    finally {
        Pop-Location
    }
}
