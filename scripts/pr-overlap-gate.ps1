# Checks whether ONE pull request's changed files overlap with any OTHER currently open pull
# request's changed files. Ran as one of the gates inside
# scripts/merge-pr.ps1 until that script was deleted; its verdict now
# publishes as the `pr-overlap` commit status from the `pr-overlap` job in
# `.github/workflows/pr-gates.yml`.
#
# This file is now the ONLY implementation of the overlap comparison in the repo.
# It began as a deliberate port rather than a call into scripts/pr-overlap-check.ps1,
# which then still existed: that script's comparison algorithm - exclusion list,
# overlap-ok label+explanation exemption - was exactly what this gate needed, but its entire
# reason for being a separate script was publishing a GitHub Checks API check run for EVERY
# currently open PR on every trigger. The rule at the time: keep it as simple as possible
# and run everything on the one Windows machine - no Checks API, no published check runs, no
# service-shaped machinery; the script's product is console output. Reusing
# scripts/pr-overlap-check.ps1 as-is would have meant either dragging its Checks API writes into
# every merge-pr.ps1 run (exactly the machinery just ruled out) or editing it down to a
# console-only mode, and its full 400-line design was built around the sweep-and-publish shape
# end to end, not a single-PR read. Cheaper and clearer to port just the comparison algorithm
# this gate actually needs, console-only, as its own small file - same reasoning this project
# already uses elsewhere for small ported pieces (see scripts/linked-issue-check.ps1 /
# roadmap-link-check.ps1 headers).
#
# What happened to the original: the workflow job that was its only caller was deleted, and then
# the script and its regression were deleted as dead code, after checking that this file covers
# the same comparison cases (the coverage that lived only in the deleted suite was moved into
# scripts/tests/pr-overlap-gate.tests.ps1 in the same change). The Checks-API half died with it,
# by the owner decision above. The original is readable in git history, like the deleted workflows.
#
# Exclusion list and overlap-ok exemption were copied unchanged from scripts/pr-overlap-check.ps1.
# The exclusion list itself now lives in scripts/lib/pr-overlap-exclusions.ps1 (two scripts used
# to each keep their own copy, with nothing keeping them equal); the overlap-ok exemption stays
# local to this file below.
# Only the SCOPE differed from the deleted original: that script evaluated and published for every
# open PR; this one evaluates ONLY the PR named by -PRNumber, against every OTHER currently open
# PR, and prints its verdict to the console instead of writing a check run anywhere.
#
# Priority rule: a changed-file overlap used to fail BOTH sides of the pair, with no
# way for either to proceed until a human (or nobody) applied overlap-ok by hand - a mutual
# deadlock, not a conflict detection. The rule adopted here: the LOWER PR number goes first.
# Rationale for this exact tiebreak over the alternatives (older PR / earlier approve): PR
# numbers are assigned once by GitHub, identical in every `gh pr list` response regardless of
# which machine or account asks (required: two independent runs on different machines must pick
# the same winner), need no extra API field
# beyond `number` this gate already reads, and cannot be raced or reordered by a review landing
# a moment apart on two machines the way "earlier approve" timestamps could. A PR whose only
# conflicts are with HIGHER-numbered open PRs wins: it passes (exit 0) same as a clean PR, so
# the PR can proceed to auto-merge, but the console output still names what it beat so the
# information isn't lost. A PR with at least one conflict against a LOWER-numbered open PR loses:
# it fails (exit 1), naming exactly which PR(s) it must wait for - "wait for PR #N to merge
# first", not the old generic "overlap with #N" both sides used to get identically. Once
# the lower PR merges and drops out of the open-PR list, the next gate run against the same files
# sees one fewer conflict - no code here does that eviction; it falls out of `gh pr list --state
# open` naturally. overlap-ok (below) is checked BEFORE any priority comparison and is unaffected
# by PR number - it still lets a PR self-exempt regardless of where it would otherwise land in
# the ordering.
#
# Drafts never block: a draft cannot merge, so a higher-numbered PR waiting on a
# lower-numbered DRAFT would wait forever. A
# lower-numbered overlapping draft is therefore dropped from the blocking set and reported as
# "skipped draft PR #N". The rule reads only the OTHER side's draft state: a draft being checked
# itself still waits for lower-numbered non-draft PRs exactly as before, and overlap-ok plus the
# lower-number-first order among non-drafts are unchanged. The two pooled-budget checks below end
# in the same "wait for the named PR to merge", so they skip other drafts the same way.
#
# Stuck holders never block either: a lower-numbered PR that cannot merge NOW -
# `mergeStateStatus` DIRTY (conflict with the base) or `reviewDecision` CHANGES_REQUESTED (its
# latest decisive review verdict) - is dropped from the priority rule's blocking set the same
# way a draft is, and named with its reason. 30.09: two loop-fix PRs waited on five lower PRs,
# each DIRTY or CHANGES_REQUESTED, and only the owner-only overlap-ok label let them through.
# Every lower PR that can merge still goes first; the skipped PR brings `main` in later, which
# its own worker has to do anyway. Scope: the priority rule only - the two pooled-budget
# projections below still count a stuck PR, because its content does land once it is fixed.
# This gate only runs on its own PR's events; the workflow that re-ran a red `pr-overlap` job on
# other PRs' close/draft/review events is gone.
#
# Only a real merge conflict blocks. What changed: a pair of PRs that share a changed
# file used to be a "conflict" for the priority rule by that fact alone. Now the gate asks git
# itself: `git merge-tree --write-tree <this head> <other head>` (Test-PrPairMergesClean). A pair
# git merges without a conflict is printed as "shares file X with #N, merges cleanly" and never
# waits; only pairs with a real merge conflict go through the priority order (plus the draft and
# stuck-holder skips) as before. A head that cannot be fetched or a git error counts as a
# conflict (old behaviour). overlap-ok is unchanged; the pooled context-size budget (below) is
# still projected for a clean pair sharing a required-reading file; `review-required` is
# untouched.
# Why: PRs that change one file but do not conflict merge at the
# same time. 12 APPROVED PRs sat BLOCKED behind each other, almost all only because they
# shared the old loop's library - strict serialization, one CI round (~40 min) each. In
# anwisa branch protection is `strict: false`, so a clean pair needs no re-verify; `verify-main`
# after the batch remains the safety net for semantic conflicts, red main stops the line.
# Rollback: in Invoke-PROverlapGateMain delete the "A shared file is not a conflict" block (the
# loop filling $cleanPairs/$realConflicts and its budget check) so $conflicts stays the plain
# shared-file list; or revert the PR that introduced it.
#
# Exit codes: 0 - no changed-file overlap with any other open PR (after the exclusion list), OR
# every shared-file pair merges cleanly, OR
# every conflict is with a higher-numbered PR (this PR wins pr-overlap priority), OR the PR is
# labeled overlap-ok with a one-line explanation in its body; 1 - overlap found against a
# lower-numbered PR and not exempted (must wait for that PR to merge first), OR labeled
# overlap-ok with NO explanation (a silent label does not lift the failure); 2 -
# usage/config error (missing tool, unresolvable repo, a `gh` call failed, or the requested PR is
# not in the open-PR list gh returned).

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [int]$PRNumber,

    [string]$Repo,

    [string]$GhPath,

    # Overflow guard, ported from scripts/pr-overlap-check.ps1's -PrListLimit (that file is gone,
    # so its reasoning is restated rather than cited): `gh pr list`'s own
    # default is 30. Left unbounded, a repo with more open PRs
    # than the limit would silently drop the rest, and a dropped PR is exactly the one this
    # gate's conflict might be with - a silent false GREEN in the gate built to catch
    # collisions, and more likely precisely as this gate succeeds at raising how many PRs run in
    # parallel. 200 is comfortably above anything this project has produced; what actually
    # protects past that number is the loud failure below, not the constant. Pinned by
    # scripts/tests/pr-overlap-gate.tests.ps1.
    [int]$PrListLimit = 200,
    [switch]$FetchPairHistory
)

$ErrorActionPreference = "Stop"

$root = Split-Path -Parent $PSScriptRoot

# Set-GhOutputEncoding moved to scripts/lib/gh-encoding.ps1 (same "moves, not copies" rule
# already applied to Register-LegacyCodePagesIfNeeded).
. "$PSScriptRoot\lib\gh-encoding.ps1"

# $script:PrOverlapExcludeRegexes / Test-PrOverlapExcludedPath - see that file's header for the
# full reasoning and for why this is dot-sourced rather than defined here
# (two scripts used to each carry their own copy of the same list, with nothing keeping them
# equal).
. "$PSScriptRoot\lib\pr-overlap-exclusions.ps1"

# Resolve-GhExe/Resolve-Repo/Invoke-Gh moved to scripts/lib/gh.ps1 (a shared definition
# dot-sourced here, not a 27th copy; see that file's own header for which contract shape won and
# why, including the stdout/stderr-splitting fixes this file's own copies used to carry inline).
. "$PSScriptRoot\lib\gh.ps1"

# The exclusion list and Test-PrOverlapExcludedPath moved to scripts/lib/pr-overlap-exclusions.ps1
# - single source, dot-sourced above.
# Full reasoning (the "dormitory paths", and the blind-spot note) lives there, not
# duplicated here (one copy of the rationale, not one per consumer).

# The exemption - Test-OverlapOkLabel/Test-OverlapOkExplanation - moved to
# scripts/lib/pr-overlap-ok.ps1: single source now shared with
# scripts/pr-overlap-unstick-check.ps1, which needs the exact same "is this PR's overlap-ok label
# actually explained" answer to avoid requesting a useless rerun against this gate's own
# deterministic body-state failure. Full reasoning lives in that lib file's own header, not
# duplicated here (same "one copy of the rationale" principle as the exclusions file above). All
# of this is pinned by scripts/tests/pr-overlap-gate.tests.ps1.
. "$PSScriptRoot\lib\pr-overlap-ok.ps1"
. "$PSScriptRoot\lib\required-reading.ps1"
# Test-MainFixIssue / Test-MainFixPr / Get-FactoryMainStateFromRuns: the factory loop's own
# main-fix predicate and main state, so this gate and the red-main merge hold never disagree.
. "$PSScriptRoot\lib\main-fix.ps1"

# --- End ported section ---

# --- Pooled context-size budget on overlap-ok -------------------------------------
# Root cause: overlap-ok's exemption above only asks "do these two PRs' diffs intersect
# line-by-line" - it has no idea that a role-required-reading file (AGENTS.md, CLAUDE.md,
# docs/roles/*.md and whatever THEIR OWN "Required Reading Order" pulls in, e.g. the dev-process
# skill, factory.md) is pooled against a per-role character ceiling (scripts/context-size.ps1).
# Two PRs can each add lines to the SAME such file on genuinely disjoint lines - a legitimate
# overlap-ok - and still, once both land, push that role's pooled total over its ceiling: exactly
# the class behind three real chain-stalls the night of 31.08->01.09 (worker 14700/14500;
# reviewer 5762/5600 after three PRs combined; a third averted by hand around 04:30). The fix
# below makes overlap-ok on such a file conditional on the combined growth actually fitting -
# verified by a script, not by eyes - rather than adding a second, hand-maintained copy of
# context-size.ps1's own ceiling table here: this gate discovers WHICH files are pooled by
# walking the same "Required Reading Order" links context-size.ps1 itself walks
# (Get-PooledBudgetFileSet, mechanism only, never the ceiling numbers), then asks the REAL
# scripts/context-size.ps1 for the actual verdict by re-running it against a projected combined
# char count (Test-ContextSizeGreenWithOverride) - so a future ceiling change, a new role, or a
# longer required-reading chain all stay correct here automatically, with nothing to keep in
# sync by hand.
#
# The projection is arithmetic, not a real text merge (the assumption: character growth simply
# adds up): projectedChars = mineChars + otherChars - mainChars, i.e. this PR's
# own local char count for the file (already reflects main merged with
# this PR's own edit, since pull_request-triggered `actions/checkout` checks out the merge ref)
# plus however many characters the OTHER open PR added to that same file relative to `main`. A
# baseline (unpatched) run of context-size.ps1 is compared against the projected (patched) run,
# not the patched run's exit code alone (Test-ContextSizeGreenWithOverride called twice) - so a
# role that is ALREADY over its ceiling for an unrelated reason is never misattributed to this
# PR's overlap-ok; that is scripts/context-size.ps1's own required gate's problem to catch, not
# this one's to report a second time under a misleading message.

# Discovers the set of files pooled against SOME role's context-size ceiling, as repo-relative
# forward-slash paths: AGENTS.md, CLAUDE.md, and every file reachable from AGENTS.md's own
# "Required Reading Order" (the docs/roles/*.md role documents) by recursively walking THEIR
# "Required Reading Order" sections too, matching scripts/context-size.ps1's own traversal depth
# (it descends past the first hop). A file outside `-RootDir` is skipped, not thrown on (the
# outside-repo rule is context-size.ps1's own gate to enforce; this function
# only needs to know what to check, not to re-police that rule a second time).
function Get-PooledBudgetFileSet([string]$RootDir) {
    $set = New-Object 'System.Collections.Generic.HashSet[string]'
    [void]$set.Add('AGENTS.md')
    [void]$set.Add('CLAUDE.md')

    $visited = New-Object 'System.Collections.Generic.HashSet[string]'
    $queue = New-Object 'System.Collections.Generic.Queue[string]'
    $agentsPath = Join-Path $RootDir 'AGENTS.md'
    foreach ($l in (Get-FurtherReadingLinks $agentsPath)) { $queue.Enqueue($l) }

    while ($queue.Count -gt 0) {
        $current = $queue.Dequeue()
        $key = $current.ToLowerInvariant()
        if ($visited.Contains($key)) { continue }
        [void]$visited.Add($key)
        if (-not $current.StartsWith($RootDir, [StringComparison]::OrdinalIgnoreCase)) { continue }
        $rel = ($current.Substring($RootDir.Length).TrimStart('\', '/')) -replace '\\', '/'
        [void]$set.Add($rel)
        foreach ($l in (Get-FurtherReadingLinks $current)) { $queue.Enqueue($l) }
    }
    return $set
}

# Char count of a local file, normalized the same way scripts/context-size.ps1's own
# Get-CharCount normalizes (CRLF/CR -> LF before counting) - a missing file counts as 0.
function Get-LocalNormalizedCharCount([string]$FullPath) {
    if (-not (Test-Path -LiteralPath $FullPath)) { return 0 }
    $content = Get-Content -LiteralPath $FullPath -Raw -Encoding UTF8
    if (-not $content) { return 0 }
    return (($content -replace "`r`n", "`n" -replace "`r", "`n")).Length
}

# Char count of $Path (repo-relative, forward slashes) at git ref $Ref, fetched via `gh api`
# (never a local git fetch of the other PR's branch - this gate otherwise only ever talks to
# GitHub through `gh`, the same reasoning as for scripts/lib/gh.ps1 applies here too: one
# transport, one mockable seam). A 404 (file does not exist at that ref - e.g. added only on one
# side) counts as 0, matching Get-LocalNormalizedCharCount's own missing-file convention; any
# OTHER `gh api` failure (auth, network, rate limit) throws - same "loud failure, not a silent
# false-green" rule the `gh pr list` call above already follows, and the same outer try/catch
# turns it into exit 2.
function Get-GhFileCharCount {
    param(
        [Parameter(Mandatory = $true)][string]$GhExe,
        [Parameter(Mandatory = $true)][string]$Repo,
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Ref
    )
    $endpoint = "repos/$Repo/contents/$Path`?ref=$Ref"
    $result = Invoke-Gh -GhExe $GhExe -GhArgs @("api", $endpoint, "-q", ".content")
    if ($result.ExitCode -ne 0) {
        if ($result.StdErr -match '404|Not Found' -or $result.Output -match '404|Not Found') { return 0 }
        throw "gh api contents lookup failed for '$Path' at ref '$Ref': $($result.Output) $($result.StdErr)"
    }
    $b64 = ($result.Output -replace '\s', '')
    if (-not $b64) { return 0 }
    $bytes = [System.Convert]::FromBase64String($b64)
    $text = [System.Text.Encoding]::UTF8.GetString($bytes)
    return (($text -replace "`r`n", "`n" -replace "`r", "`n")).Length
}

# Produces an exact-length projection without invalidating a document's own required-reading
# links.  Growing appends inert padding.  Shrinking keeps the complete Required Reading Order
# section, then retains as much non-structural text as still fits; without that section the real
# context-size traversal would silently become shorter and yield a false green.  A projection too
# small even for the section is deliberately an error rather than an invented, structureless
# result -- the caller must fail loudly instead of certifying an unknowable combined state.
function Get-RequiredReadingSafeProjection {
    param(
        [Parameter(Mandatory = $true)][string]$Content,
        [Parameter(Mandatory = $true)][int]$TargetChars,
        [Parameter(Mandatory = $true)][string]$RelativeFile
    )
    $normalized = $Content -replace "`r`n", "`n" -replace "`r", "`n"
    if ($TargetChars -ge $normalized.Length) {
        return $normalized + ('x' * ($TargetChars - $normalized.Length))
    }

    $section = [regex]::Match(
        $normalized,
        '(?ms)^##\s*Required Reading Order\s*$(.*?)(?=^---\s*$|^##\s|\z)'
    )
    if (-not $section.Success) {
        return $normalized.Substring(0, $TargetChars)
    }
    if ($TargetChars -lt $section.Length) {
        throw "Projected '$RelativeFile' has $TargetChars chars, below its Required Reading Order structure ($($section.Length)); refusing a false-green context-size projection."
    }

    $outside = $normalized.Substring(0, $section.Index) + $normalized.Substring($section.Index + $section.Length)
    return $section.Value + $outside.Substring(0, $TargetChars - $section.Length)
}

# --- Isolated projection root ------------------------------------------------
# A what-if projection must never be written into the live working tree.  Until this issue the
# helper below overwrote the REAL required-reading document (.claude/skills/dev-process/SKILL.md,
# docs/roles/worker.md, AGENTS.md) with its projected content -- and, at a zero-char target,
# deleted it -- undoing that only in a `finally`.  Two things that mitigation cannot cover:
#   1. A hard kill skips `finally` entirely (tool timeout, Ctrl+C at process level, host power
#      loss -- of which this host has had eight), leaving a mandatory document truncated or gone.
#   2. The window is wide and repeated, not instantaneous: the binary search over available
#      budget room calls this helper dozens of times, each spawning a `pwsh` child process while
#      the file sits replaced, and up to eight agents work this host concurrently.  Any of them
#      reading the chain during that window reads the truncated projection as canon, silently.
# This is not hypothetical: one implementer had a mutated SKILL.md picked up by a commit and had
# to amend it out.
# So the projection now happens inside a throwaway copy of the required-reading surface and the
# real context-size.ps1 runs from that copy.  Nothing in the mechanism writes to the working
# tree at all, so no missed restore can damage it and no concurrent reader can observe it.
$script:ProjectionShadowRoots = @{}
$script:ProjectionShadowDirty = @{}

# The context-size traversal reads only markdown (the router pair plus each role's chain) and
# the gate script's own two PowerShell files, so the copy is exactly that -- a few dozen small
# files, built once per process and reused across probes, rather than cloning a multi-megabyte
# checkout for every step of a binary search.  Enumeration is by explicit subtree and never
# `-Recurse` from the repository root: the main checkout carries every agent's worktree under
# .claude/worktrees/, which must not be walked.
function Get-ProjectionSourceRelativePaths {
    param([Parameter(Mandatory = $true)][string]$RootDir)
    $rels = New-Object System.Collections.Generic.List[string]
    $prefixLength = $RootDir.TrimEnd([char]'\', [char]'/').Length + 1
    foreach ($f in @(Get-ChildItem -LiteralPath $RootDir -File -Filter '*.md' -Force -ErrorAction SilentlyContinue)) {
        $rels.Add($f.Name)
    }
    foreach ($sub in @('docs', '.claude/skills')) {
        $subPath = Join-Path $RootDir ($sub -replace '/', [IO.Path]::DirectorySeparatorChar)
        if (-not (Test-Path -LiteralPath $subPath)) { continue }
        foreach ($f in @(Get-ChildItem -LiteralPath $subPath -Recurse -File -Filter '*.md' -Force -ErrorAction SilentlyContinue)) {
            $rels.Add(($f.FullName.Substring($prefixLength) -replace '\\', '/'))
        }
    }
    $rels.Add('scripts/context-size.ps1')
    $libPath = Join-Path $RootDir (Join-Path 'scripts' 'lib')
    foreach ($f in @(Get-ChildItem -LiteralPath $libPath -File -Filter '*.ps1' -Force -ErrorAction SilentlyContinue)) {
        $rels.Add('scripts/lib/' + $f.Name)
    }
    return $rels
}

# Makes the shadow copy of one file match the live checkout again -- including the case where
# the live file does not exist, which must leave no stale copy behind.  Called both when the
# shadow root is built and before every probe, so each probe starts from pristine content no
# matter how the previous one ended.
function Sync-ProjectionFile {
    param(
        [Parameter(Mandatory = $true)][string]$RootDir,
        [Parameter(Mandatory = $true)][string]$ShadowRoot,
        [Parameter(Mandatory = $true)][string]$RelativeFile
    )
    $native = $RelativeFile -replace '/', [IO.Path]::DirectorySeparatorChar
    $src = Join-Path $RootDir $native
    $dst = Join-Path $ShadowRoot $native
    if (-not (Test-Path -LiteralPath $src -PathType Leaf)) {
        Remove-Item -LiteralPath $dst -Force -ErrorAction SilentlyContinue
        return
    }
    $dstDir = Split-Path -Parent $dst
    if ($dstDir -and -not (Test-Path -LiteralPath $dstDir)) {
        New-Item -ItemType Directory -Path $dstDir -Force | Out-Null
    }
    Copy-Item -LiteralPath $src -Destination $dst -Force
}

# Runs the REAL scripts/context-size.ps1 as a child process from $ScriptRoot and reports whether
# it exits green.  Read-only against whatever tree it is pointed at.
function Test-ContextSizeGreenAt {
    param([Parameter(Mandatory = $true)][string]$ScriptRoot)
    $contextSizeScript = Join-Path $ScriptRoot (Join-Path 'scripts' 'context-size.ps1')
    & pwsh -NoProfile -File $contextSizeScript *> $null
    return ($LASTEXITCODE -eq 0)
}

# Builds (once per process, per root) the isolated tree the projections are applied to.
function Get-ProjectionShadowRoot {
    param([Parameter(Mandatory = $true)][string]$RootDir)
    $key = [IO.Path]::GetFullPath($RootDir)
    if ($script:ProjectionShadowRoots.ContainsKey($key)) { return $script:ProjectionShadowRoots[$key] }

    $shadow = Join-Path ([IO.Path]::GetTempPath()) ('pr-overlap-gate-projection-' + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $shadow -Force | Out-Null
    foreach ($rel in @(Get-ProjectionSourceRelativePaths -RootDir $key)) {
        Sync-ProjectionFile -RootDir $key -ShadowRoot $shadow -RelativeFile $rel
    }

    # Fail loudly if the copy is not a faithful stand-in.  An unprojected run inside the shadow
    # root must reach the same verdict as the same run against the live checkout -- which is
    # itself read-only and therefore safe to do.  Without this check, a required-reading file the
    # enumeration above failed to include would show up as a budget violation that does not
    # exist, and the gate would block PRs for an invented reason.
    $liveGreen = Test-ContextSizeGreenAt -ScriptRoot $key
    $shadowGreen = Test-ContextSizeGreenAt -ScriptRoot $shadow
    if ($liveGreen -ne $shadowGreen) {
        Remove-Item -LiteralPath $shadow -Recurse -Force -ErrorAction SilentlyContinue
        throw "Isolated projection root does not reproduce the live context-size verdict (live green=$liveGreen, copy green=$shadowGreen); refusing to project against an unfaithful copy."
    }

    $script:ProjectionShadowRoots[$key] = $shadow
    $script:ProjectionShadowDirty[$shadow] = New-Object 'System.Collections.Generic.HashSet[string]'
    return $shadow
}

# Best-effort disposal of every shadow root this process created.  Losing this cleanup leaks a
# temp directory and nothing else -- which is exactly the point: the failure mode of the whole
# mechanism is now a stray copy under TEMP, never a damaged document in the repository.
function Remove-ProjectionShadowRoots {
    foreach ($shadow in @($script:ProjectionShadowRoots.Values)) {
        Remove-Item -LiteralPath $shadow -Recurse -Force -ErrorAction SilentlyContinue
    }
    $script:ProjectionShadowRoots = @{}
    $script:ProjectionShadowDirty = @{}
}

# Runs the REAL scripts/context-size.ps1 (unmodified, as a child process) against an isolated
# copy of the current checkout's required-reading surface and reports whether it exits green.
# Every entry in $OverrideCharsByFile is projected before ONE context-size run, so combined
# growth spread across several pooled files in the same required-reading chain is measured
# together.  Projected content is always derived from the LIVE file, so probes never compound.
# Never touches which ceiling applies to which role, or what the ceiling number is -- that stays
# owned entirely by context-size.ps1.
function Test-ContextSizeGreenWithOverrides {
    param(
        [Parameter(Mandatory = $true)][string]$RootDir,
        [hashtable]$OverrideCharsByFile = @{}
    )
    $rootFull = [IO.Path]::GetFullPath($RootDir)
    $shadowRoot = Get-ProjectionShadowRoot -RootDir $rootFull
    $dirty = $script:ProjectionShadowDirty[$shadowRoot]

    # Undo whatever the previous probe projected, by re-copying from the live tree.  This is the
    # reset the old `finally` used to be, moved onto disposable state: skipping it can only
    # produce a wrong verdict on the next probe, never a corrupted repository.
    foreach ($rel in @($dirty)) {
        Sync-ProjectionFile -RootDir $rootFull -ShadowRoot $shadowRoot -RelativeFile $rel
    }
    $dirty.Clear()

    foreach ($relativeFile in @($OverrideCharsByFile.Keys | Sort-Object)) {
        $native = $relativeFile -replace '/', [IO.Path]::DirectorySeparatorChar
        $livePath = Join-Path $rootFull $native
        $shadowPath = Join-Path $shadowRoot $native
        [void]$dirty.Add($relativeFile)
        $original = if (Test-Path -LiteralPath $livePath -PathType Leaf) { Get-Content -LiteralPath $livePath -Raw -Encoding UTF8 } else { '' }
        $targetChars = [int]$OverrideCharsByFile[$relativeFile]
        if ($targetChars -lt 0) { $targetChars = 0 }
        # A zero-length projected file is indistinguishable from a deletion by char count.
        # Model the safer state (absent): context-size then rejects a missing mandatory link
        # instead of treating an empty placeholder as a harmless leaf and false-greening.
        if ($targetChars -eq 0) {
            Remove-Item -LiteralPath $shadowPath -Force -ErrorAction SilentlyContinue
            continue
        }
        $projectedContent = Get-RequiredReadingSafeProjection -Content $original -TargetChars $targetChars -RelativeFile $relativeFile
        $shadowDir = Split-Path -Parent $shadowPath
        if ($shadowDir -and -not (Test-Path -LiteralPath $shadowDir)) {
            New-Item -ItemType Directory -Path $shadowDir -Force | Out-Null
        }
        Set-Content -LiteralPath $shadowPath -Value $projectedContent -NoNewline -Encoding UTF8
    }

    return (Test-ContextSizeGreenAt -ScriptRoot $shadowRoot)
}

# Single-file helper kept for focused regression probes.  The gate itself uses the plural form
# above so it cannot miss a breach distributed over several shared files.
function Test-ContextSizeGreenWithOverride {
    param(
        [Parameter(Mandatory = $true)][string]$RootDir,
        [Parameter(Mandatory = $true)][string]$RelativeFile,
        [Nullable[int]]$OverrideChars = $null
    )
    $overrides = @{}
    if ($null -ne $OverrideChars) { $overrides[$RelativeFile] = [int]$OverrideChars }
    return Test-ContextSizeGreenWithOverrides -RootDir $RootDir -OverrideCharsByFile $overrides
}

# The CI job checks out the PR's merge ref, while a caller on a main checkout sizes main.
# Sizes every pooled file this PR changes at its merge ref so both projections start from the
# same tree; a file with no merge-ref size (conflict, absent) keeps the local one.
function Get-MergeRefSizeOverrides {
    param(
        [Parameter(Mandatory = $true)][string]$GhExe,
        [Parameter(Mandatory = $true)][string]$Repo,
        [int]$PRNumber = 0,
        [AllowEmptyCollection()][string[]]$Files = @()
    )
    $overrides = @{}
    if ($PRNumber -le 0) { return $overrides }
    foreach ($f in $Files) {
        $norm = $f -replace '\\', '/'
        $mergeChars = Get-GhFileCharCount -GhExe $GhExe -Repo $Repo -Path $norm -Ref "refs/pull/$PRNumber/merge"
        if ($mergeChars -gt 0) { $overrides[$norm] = $mergeChars }
    }
    return $overrides
}

# For every file this PR's overlap-ok exemption covers that is ALSO pooled against a role's
# context-size ceiling (Get-PooledBudgetFileSet), projects every shared file together if this PR
# and every OTHER open PR named in $Conflicts were to land, and asks the real context-size.ps1
# whether that aggregate still fits. Returns violation records (empty = no problem
# found). $HeadRefOidByNumber maps an open PR's number to its head commit SHA.
function Test-OverlapOkPooledBudget {
    param(
        [Parameter(Mandatory = $true)][string]$RootDir,
        [Parameter(Mandatory = $true)][string]$GhExe,
        [Parameter(Mandatory = $true)][string]$Repo,
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$Conflicts,
        [Parameter(Mandatory = $true)][hashtable]$HeadRefOidByNumber,
        # Drafts cannot merge, so they never count as "the other PR to wait for".
        [int[]]$DraftNumbers = @(),
        # When given, this PR's own char count comes from its merge ref, the tree the
        # CI job checks out, not from the local checkout (main for a caller on main).
        [int]$PRNumber = 0,
        # This PR's changed files; every pooled one is sized at the merge ref, not only shared ones.
        [string[]]$MyFiles = @()
    )
    $budgetFiles = Get-PooledBudgetFileSet -RootDir $RootDir
    $mergeOverrides = Get-MergeRefSizeOverrides -GhExe $GhExe -Repo $Repo -PRNumber $PRNumber `
        -Files @($MyFiles | Where-Object { $budgetFiles.Contains(($_ -replace '\\', '/')) })
    $otherPRsByFile = @{}
    $skippedDrafts = New-Object 'System.Collections.Generic.HashSet[int]'
    foreach ($c in $Conflicts) {
        foreach ($f in $c.Files) {
            $norm = $f -replace '\\', '/'
            if (-not $budgetFiles.Contains($norm)) { continue }
            if ($DraftNumbers -contains [int]$c.Number) {
                if ($skippedDrafts.Add([int]$c.Number)) {
                    Write-Host "skipped draft PR #$($c.Number) in the overlap-ok pooled-budget projection (a draft cannot merge)" -ForegroundColor Yellow
                }
                continue
            }
            if (-not $otherPRsByFile.ContainsKey($norm)) {
                $otherPRsByFile[$norm] = New-Object System.Collections.Generic.List[int]
            }
            $otherPRsByFile[$norm].Add([int]$c.Number)
        }
    }

    $projectedByFile = @{}
    $otherPRsByProjectedFile = @{}
    foreach ($norm in $otherPRsByFile.Keys) {
        $fullPath = Join-Path $RootDir ($norm -replace '/', [IO.Path]::DirectorySeparatorChar)
        $mineChars = Get-LocalNormalizedCharCount $fullPath
        if ($mergeOverrides.ContainsKey($norm)) { $mineChars = $mergeOverrides[$norm] }
        else {
            $mergeChars = Get-MergeRefSizeOverrides -GhExe $GhExe -Repo $Repo -PRNumber $PRNumber -Files @($norm)
            if ($mergeChars.ContainsKey($norm)) { $mineChars = $mergeChars[$norm]; $mergeOverrides[$norm] = $mineChars }
        }
        $mainChars = Get-GhFileCharCount -GhExe $GhExe -Repo $Repo -Path $norm -Ref 'main'

        $sumOtherDelta = 0
        $otherNums = @()
        foreach ($num in $otherPRsByFile[$norm]) {
            $oid = $HeadRefOidByNumber[$num]
            if (-not $oid) { continue }
            $otherChars = Get-GhFileCharCount -GhExe $GhExe -Repo $Repo -Path $norm -Ref $oid
            $sumOtherDelta += ($otherChars - $mainChars)
            $otherNums += $num
        }
        if ($otherNums.Count -eq 0) { continue }

        $projected = $mineChars + $sumOtherDelta
        if ($projected -lt 0) { $projected = 0 }

        $projectedByFile[$norm] = $projected
        $otherPRsByProjectedFile[$norm] = $otherNums
    }
    if ($projectedByFile.Count -eq 0) { return @() }

    $baselineGreen = Test-ContextSizeGreenWithOverrides -RootDir $RootDir -OverrideCharsByFile $mergeOverrides
    if (-not $baselineGreen) {
        # Already red on its own merits - scripts/context-size.ps1's own required gate's
        # finding, not this exemption's to duplicate under a misleading "combined growth"
        # message.
        return @()
    }
    $allOverrides = @{}
    foreach ($k in $mergeOverrides.Keys) { $allOverrides[$k] = $mergeOverrides[$k] }
    foreach ($k in $projectedByFile.Keys) { $allOverrides[$k] = $projectedByFile[$k] }
    if (-not (Test-ContextSizeGreenWithOverrides -RootDir $RootDir -OverrideCharsByFile $allOverrides)) {
        $violations = New-Object System.Collections.Generic.List[object]
        foreach ($norm in $projectedByFile.Keys) {
            $violations.Add([pscustomobject]@{ File = $norm; OtherPRs = $otherPRsByProjectedFile[$norm]; Projected = $projectedByFile[$norm] })
        }
        return $violations
    }
    return @()
}
# --- End pooled context-size budget section --------------------------------------

# --- Cross-file, same-chain pooled budget -----------------------------------------
# Root cause: Test-OverlapOkPooledBudget above only ever looks at $Conflicts - files this
# PR and ANOTHER open PR touch at the literal SAME path. If two branches instead grow TWO
# DIFFERENT pooled files that both belong to the SAME role's required-reading chain (e.g. one PR
# grows docs/roles/worker.md, another grows .claude/skills/dev-process/SKILL.md, both pulled into
# the "worker" chain), there is no line-level overlap at all - $Conflicts stays empty for that
# pair, nobody has any reason to add the overlap-ok label, and the overlap-ok budget check is never even
# reached. The combined growth can still push that role's ceiling over budget once both land.
# This section closes that gap with its own discovery (Get-PooledBudgetFilesByRole, grouped by
# role instead of flattened) and its own check (Test-ChainPooledBudget), reusing the same real
# scripts/context-size.ps1 verdict via Test-ContextSizeGreenWithOverrides above - never a second,
# hand-maintained ceiling table. Unlike the overlap-ok budget check, this one is called UNCONDITIONALLY
# (regardless of labels or literal file overlap) and is never exemptable by overlap-ok:
# context-size ceilings are scripts/context-size.ps1's own enforcement, not this gate's
# line-overlap exemption to waive.

# Discovers each ACTIVE role's own pooled-file set, grouped by role id instead of flattened into
# one set (Get-PooledBudgetFileSet's own shape) - this check needs to know WHICH chain a file
# belongs to, not just that it is pooled by SOME chain, to sum two different files together only
# when they share a chain. Same traversal as Get-PooledBudgetFileSet / scripts/context-size.ps1
# itself (AGENTS.md's own "Required Reading Order" names each role's entry point; that role
# document's own "Required Reading Order" is then walked recursively). Router files
# (AGENTS.md/CLAUDE.md) are added to every role's set, matching context-size.ps1's own router-pair
# pooling into every role's total. A link outside -RootDir is skipped, not thrown on, matching
# Get-PooledBudgetFileSet's own rule.
function Get-PooledBudgetFilesByRole([string]$RootDir) {
    $byRole = @{}
    $agentsPath = Join-Path $RootDir 'AGENTS.md'
    $roleLinks = Get-FurtherReadingLinks $agentsPath
    if ($null -eq $roleLinks) { return $byRole }

    foreach ($roleLink in $roleLinks) {
        if (-not $roleLink.StartsWith($RootDir, [StringComparison]::OrdinalIgnoreCase)) { continue }
        $roleId = [System.IO.Path]::GetFileNameWithoutExtension($roleLink).ToLowerInvariant()

        $set = New-Object 'System.Collections.Generic.HashSet[string]'
        [void]$set.Add('AGENTS.md')
        [void]$set.Add('CLAUDE.md')

        $visited = New-Object 'System.Collections.Generic.HashSet[string]'
        $queue = New-Object 'System.Collections.Generic.Queue[string]'
        $queue.Enqueue($roleLink)
        while ($queue.Count -gt 0) {
            $current = $queue.Dequeue()
            $key = $current.ToLowerInvariant()
            if ($visited.Contains($key)) { continue }
            [void]$visited.Add($key)
            if (-not $current.StartsWith($RootDir, [StringComparison]::OrdinalIgnoreCase)) { continue }
            $rel = ($current.Substring($RootDir.Length).TrimStart('\', '/')) -replace '\\', '/'
            [void]$set.Add($rel)
            foreach ($l in (Get-FurtherReadingLinks $current)) { $queue.Enqueue($l) }
        }
        $byRole[$roleId] = $set
    }
    return $byRole
}

# For every role chain THIS PR touches (at least one of the role's pooled files is among this
# PR's changed files), finds every OTHER currently open PR that touches a DIFFERENT pooled file
# in that SAME chain. Exclusion of Test-OverlapOkPooledBudget's own territory is per FILE, not per
# PR (was per-PR until then): only the exact (file, otherPR) pair that literally overlaps
# with this PR is skipped here (that pair's growth is Test-OverlapOkPooledBudget's own message
# and its own overlap-ok gate to report) - an other PR that ALSO grows a DIFFERENT pooled file
# in the same chain still counts for that file, even though it shares an unrelated literal path
# with this PR. The old per-PR skip dropped that second file's growth on the floor entirely:
# neither Test-OverlapOkPooledBudget (which only ever looks at the literally-overlapping file)
# nor this check (which excluded the whole other PR) ever measured it, as a real run showed.
# Projects every pooled file in the chain that this PR or any such other PR touches, together, in
# ONE Test-ContextSizeGreenWithOverrides run per role (same arithmetic as
# Test-OverlapOkPooledBudget: projected = mineChars + sum(otherChars - mainChars) per file) - so
# growth spread across several DIFFERENT files in the same chain is measured together, not file
# by file. Returns violation records (empty = no problem found); $FilesByNumber and
# $HeadRefOidByNumber mirror Test-OverlapOkPooledBudget's own $Conflicts/$HeadRefOidByNumber
# shape but cover every open PR, not just this PR's literal-path conflicts.
function Test-ChainPooledBudget {
    param(
        [Parameter(Mandatory = $true)][string]$RootDir,
        [Parameter(Mandatory = $true)][string]$GhExe,
        [Parameter(Mandatory = $true)][string]$Repo,
        [Parameter(Mandatory = $true)][int]$PRNumber,
        [Parameter(Mandatory = $true)][hashtable]$FilesByNumber,
        [Parameter(Mandatory = $true)][hashtable]$HeadRefOidByNumber,
        # Drafts cannot merge, so they never count as "the other PR to wait for".
        [int[]]$DraftNumbers = @()
    )
    $rolesByFile = Get-PooledBudgetFilesByRole -RootDir $RootDir
    if ($rolesByFile.Count -eq 0) { return @() }

    $myFiles = @($FilesByNumber[$PRNumber] | ForEach-Object { $_ -replace '\\', '/' })
    if ($myFiles.Count -eq 0) { return @() }

    $violations = New-Object System.Collections.Generic.List[object]
    $skippedDrafts = New-Object 'System.Collections.Generic.HashSet[int]'

    foreach ($roleId in @($rolesByFile.Keys | Sort-Object)) {
        $chainSet = $rolesByFile[$roleId]
        $myChainFiles = @($myFiles | Where-Object { $chainSet.Contains($_) })
        if ($myChainFiles.Count -eq 0) { continue }

        $otherNums = New-Object System.Collections.Generic.List[int]
        $otherFilesByNum = @{}
        foreach ($num in $FilesByNumber.Keys) {
            if ([int]$num -eq $PRNumber) { continue }
            $otherFiles = @($FilesByNumber[$num] | ForEach-Object { $_ -replace '\\', '/' })
            $otherFilesByNum[[int]$num] = $otherFiles
            # No longer skipped for sharing ANY literal path with this PR - only the exact
            # overlapping FILE is excluded below, per (file, PR) pair, not the whole PR. A PR
            # touching a different chain file besides the one it shares with mine must still be
            # considered here.
            $otherChainFiles = @($otherFiles | Where-Object { $chainSet.Contains($_) })
            if ($otherChainFiles.Count -eq 0) { continue }
            if ($DraftNumbers -contains [int]$num) {
                if ($skippedDrafts.Add([int]$num)) {
                    Write-Host "skipped draft PR #$num in the same-chain pooled-budget projection (a draft cannot merge)" -ForegroundColor Yellow
                }
                continue
            }
            [void]$otherNums.Add([int]$num)
        }
        if ($otherNums.Count -eq 0) { continue }

        $touched = New-Object 'System.Collections.Generic.HashSet[string]'
        foreach ($f in $myChainFiles) { [void]$touched.Add($f) }
        foreach ($num in $otherNums) {
            foreach ($f in ($otherFilesByNum[$num] | Where-Object { $chainSet.Contains($_) })) { [void]$touched.Add($f) }
        }

        $overrideCharsByFile = @{}
        $otherPRsByFile = @{}
        foreach ($norm in $touched) {
            # Precompute which other PRs actually CONTRIBUTE to this file before touching gh at
            # all: a file whose only "other" touches are literal-path overlaps with mine
            # (this exact (file, PR) pair - Test-OverlapOkPooledBudget's own territory, see below)
            # has nothing left to combine here, so it must be skipped BEFORE any gh call, not
            # after. Fetching $mainChars unconditionally for every $touched file (as a straight
            # port of the old per-PR skip would do) re-introduces a real network call, and a fetch
            # of a ref that may not even exist mocked in tests, for a file this check ends up
            # discarding anyway.
            $contributingOthers = @()
            foreach ($num in $otherNums) {
                $otherFiles = $otherFilesByNum[$num]
                if ($otherFiles -notcontains $norm) { continue }
                # This exact (file, PR) pair is a literal path overlap with this PR (I also touch
                # $norm) - Test-OverlapOkPooledBudget's own $Conflicts-based check already owns
                # reporting it, with its own message and its own overlap-ok gate. Per-file,
                # not per-PR: a different file this same other PR touches is NOT skipped by
                # this check, only this one is.
                if ($myFiles -contains $norm) { continue }
                if (-not $HeadRefOidByNumber[$num]) { continue }
                $contributingOthers += [int]$num
            }
            if ($contributingOthers.Count -eq 0) { continue }

            $fullPath = Join-Path $RootDir ($norm -replace '/', [IO.Path]::DirectorySeparatorChar)
            $mineChars = Get-LocalNormalizedCharCount $fullPath
            $mainChars = Get-GhFileCharCount -GhExe $GhExe -Repo $Repo -Path $norm -Ref 'main'

            $sumOtherDelta = 0
            foreach ($num in $contributingOthers) {
                $oid = $HeadRefOidByNumber[$num]
                $otherChars = Get-GhFileCharCount -GhExe $GhExe -Repo $Repo -Path $norm -Ref $oid
                $sumOtherDelta += ($otherChars - $mainChars)
            }

            $projected = $mineChars + $sumOtherDelta
            if ($projected -lt 0) { $projected = 0 }
            $overrideCharsByFile[$norm] = $projected
            $otherPRsByFile[$norm] = $contributingOthers
        }
        if ($overrideCharsByFile.Count -eq 0) { continue }

        # This PR's own chain files are sized at the merge ref (the job's tree).
        $mergeOverrides = Get-MergeRefSizeOverrides -GhExe $GhExe -Repo $Repo -PRNumber $PRNumber -Files $myChainFiles

        $baselineGreen = Test-ContextSizeGreenWithOverrides -RootDir $RootDir -OverrideCharsByFile $mergeOverrides
        if (-not $baselineGreen) {
            # Already red on its own merits - scripts/context-size.ps1's own required gate's
            # finding, not this check's to duplicate under a misleading "combined growth" message.
            continue
        }
        $allOverrides = @{}
        foreach ($k in $mergeOverrides.Keys) { $allOverrides[$k] = $mergeOverrides[$k] }
        foreach ($k in $overrideCharsByFile.Keys) { $allOverrides[$k] = $overrideCharsByFile[$k] }
        if (-not (Test-ContextSizeGreenWithOverrides -RootDir $RootDir -OverrideCharsByFile $allOverrides)) {
            $involvedOthers = @($otherPRsByFile.Values | ForEach-Object { $_ } | Sort-Object -Unique)
            $violations.Add([pscustomobject]@{
                    Role     = $roleId
                    Files    = @($overrideCharsByFile.Keys | Sort-Object)
                    OtherPRs = $involvedOthers
                })
        }
    }
    return $violations
}
# --- End cross-file, same-chain pooled budget section -----------------------------

# --- Real merge conflict, not a shared file --------------------------------------
# Runs one git command against $RootDir and returns ExitCode/Output; the single seam the tests
# mock or point at a scratch repository.
function Invoke-PrOverlapGit {
    param(
        [Parameter(Mandatory = $true)][string]$RootDir,
        [Parameter(Mandatory = $true)][string[]]$GitArgs
    )
    $out = $null
    $code = 0
    try {
        $out = & git -C $RootDir @GitArgs 2>&1 | Out-String
        $code = $LASTEXITCODE
    }
    catch {
        $out = $_.Exception.Message
        $code = 128
    }
    return [pscustomobject]@{ ExitCode = $code; Output = [string]$out }
}

function Test-PrOverlapCommitAvailable {
    param([string]$RootDir, [string]$Oid)
    if (-not $Oid) { return $false }
    return ((Invoke-PrOverlapGit -RootDir $RootDir -GitArgs @('cat-file', '-e', "$Oid^{commit}")).ExitCode -eq 0)
}

# Does git merge the two PR heads without a conflict? `git merge-tree --write-tree` (git >= 2.38)
# performs the real three-way merge in memory - nothing is written to the working tree or refs.
# Exit 0 = clean, 1 = conflict. Anything else (missing commit, old git, fetch failure) is reported
# as NOT clean with its reason: the conservative side, so the gate falls back to the old
# "lower number first" wait rather than letting a possibly-conflicting pair through.
function Test-PrPairMergesClean {
    param(
        [Parameter(Mandatory = $true)][string]$RootDir,
        [string]$MyOid,
        [int]$MyNumber,
        [string]$OtherOid,
        [int]$OtherNumber,
        [string]$FetchUrl
    )
    if (-not $FetchUrl) {
        $missing = if (-not (Test-PrOverlapCommitAvailable -RootDir $RootDir -Oid $MyOid)) { $MyNumber }
            elseif (-not (Test-PrOverlapCommitAvailable -RootDir $RootDir -Oid $OtherOid)) { $OtherNumber }
        if ($null -ne $missing) {
            if ($MyOid -cmatch '^[a-f0-9]{40}$' -and $OtherOid -cmatch '^[a-f0-9]{40}$') {
                $FetchUrl = Get-OriginUrl -Dir $RootDir
            }
            if (-not $FetchUrl) {
                return [pscustomobject]@{ Clean = $false; Reason = "head of #$missing not available locally" }
            }
        }
    }
    $history = $null
    try {
        if ($FetchUrl) {
            if ($MyOid -cnotmatch '^[a-f0-9]{40}$' -or $OtherOid -cnotmatch '^[a-f0-9]{40}$') {
                return [pscustomobject]@{ Clean = $false; Reason = 'exact PR heads are unavailable' }
            }
            $history = [IO.Directory]::CreateTempSubdirectory('overlap-')
            $RootDir = $history.FullName
            $init = Invoke-PrOverlapGit -RootDir $RootDir -GitArgs @('init', '--bare')
            if ($init.ExitCode -ne 0) { throw "Cannot initialize merge-check repository: $($init.Output)" }
            Write-Host "Fetch PR #$MyNumber $MyOid and #$OtherNumber $OtherOid (depth 128)"
            $fetch = Invoke-PrOverlapGit -RootDir $RootDir -GitArgs @('-c', 'credential.helper=', '-c',
                'credential.helper=!gh auth git-credential', 'fetch', '--depth=128', '--no-tags', $FetchUrl, $MyOid, $OtherOid)
            if ($fetch.ExitCode -ne 0) {
                return [pscustomobject]@{ Clean = $false; Reason = "bounded fetch failed: $($fetch.Output)" }
            }
            $bases = Invoke-PrOverlapGit -RootDir $RootDir -GitArgs @('merge-base', '--all', $MyOid, $OtherOid)
            if ($bases.ExitCode -ne 0 -or -not $bases.Output.Trim()) {
                return [pscustomobject]@{ Clean = $false; Reason = 'bounded fetch did not reach a common ancestor' }
            }
            $shallow = Join-Path $RootDir 'shallow'
            if (Test-Path -LiteralPath $shallow) {
                # A shallow boundary above the known bases could hide another merge base.
                $exclusive = Invoke-PrOverlapGit -RootDir $RootDir -GitArgs (@('rev-list', $MyOid, $OtherOid, '--not') + ($bases.Output.Trim() -split '\s+'))
                if ($exclusive.ExitCode -ne 0 -or @(Get-Content -LiteralPath $shallow | Where-Object { $_ -in ($exclusive.Output -split '\s+') }).Count) {
                    return [pscustomobject]@{ Clean = $false; Reason = 'bounded fetch did not prove the PR pair merge bases' }
                }
            }
        }
        $r = Invoke-PrOverlapGit -RootDir $RootDir -GitArgs @('merge-tree', '--write-tree', $MyOid, $OtherOid)
    }
    finally {
        if ($history) { Remove-Item -LiteralPath $history.FullName -Recurse -Force }
    }
    if ($r.ExitCode -eq 0) { return [pscustomobject]@{ Clean = $true; Reason = 'merges cleanly' } }
    if ($r.ExitCode -eq 1) { return [pscustomobject]@{ Clean = $false; Reason = 'merge conflict' } }
    return [pscustomobject]@{ Clean = $false; Reason = "git merge-tree failed (exit $($r.ExitCode)), treated as conflict" }
}
# --- End real merge conflict section ---------------------------------------------

# Why an open PR cannot merge now, or $null when it can (as far as this gate reads).
# `mergeStateStatus` DIRTY = conflict with the base; `reviewDecision` CHANGES_REQUESTED = its
# latest decisive review verdict asks for changes. Anything else (CLEAN, BLOCKED, UNKNOWN, an
# empty/absent value, APPROVED, REVIEW_REQUIRED) counts as able to merge - the conservative side,
# so a lower PR whose state GitHub has not computed yet still blocks. Drafts stay their own rule
# and are not reported here.
function Get-PrOverlapCannotMergeReason {
    param([Parameter(Mandatory = $true)]$Pr)
    $reasons = New-Object System.Collections.Generic.List[string]
    if ([string]$Pr.mergeStateStatus -eq 'DIRTY') { $reasons.Add('conflict with main') }
    if ([string]$Pr.reviewDecision -eq 'CHANGES_REQUESTED') { $reasons.Add('changes requested') }
    if ($reasons.Count -eq 0) { return $null }
    return ($reasons -join ' / ')
}

# The main check of -Repo from scripts/gates.json (factoryLoop.repos[].mainCheck, the same
# setting the loop's red-main merge hold reads); '' when the repo has none (no red-main rule).
function Get-PrOverlapMainCheck {
    param([string]$RootDir, [string]$Repo)
    $path = Join-Path $RootDir 'scripts/gates.json'
    if (-not (Test-Path -LiteralPath $path)) { return '' }
    $cfg = Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json
    if (-not $cfg.PSObject.Properties['factoryLoop'] -or -not $cfg.factoryLoop.PSObject.Properties['repos']) { return '' }
    . (Join-Path $PSScriptRoot 'lib/supplier-repo.ps1')
    $row = $cfg.factoryLoop.repos | Where-Object {
        $configuredRepo = if ($_.repo -eq '{anwisaRepo}') { Get-AnwisaSupplierRepo -RepoRoot $RootDir } else { $_.repo }
        $configuredRepo -eq $Repo
    } | Select-Object -First 1
    if (-not $row -or -not $row.PSObject.Properties['mainCheck']) { return '' }
    return [string]$row.mainCheck
}

# While main is red the factory loop holds the merge of every PR that is not a main fix
# (Select-FactoryMergeHeld), so for a main-fix PR such a lower PR cannot merge now - waiting for it is
# a deadlock (07.10: a fix PR waited behind another fix PR, then behind a held PR). Returns number ->
# reason for the -Lower PRs held that way; empty when -Target is not a main fix, main is not known red,
# or the repo has no main check. Any read failure is reported and returns empty: the lower PRs keep
# blocking (the conservative side).
function Get-PrOverlapMainRedHeld {
    param([Parameter(Mandatory = $true)]$Target, [AllowEmptyCollection()][object[]]$Lower = @(), [string]$RootDir, [string]$Repo, [string]$GhExe)
    $held = @{}
    if (@($Lower).Count -eq 0) { return $held }
    try {
        $check = Get-PrOverlapMainCheck -RootDir $RootDir -Repo $Repo
        if (-not $check) { return $held }
        $issues = @{}
        $readIssues = {
            param($Pr)
            foreach ($n in @(Get-PrTaskNumbers -Pr $Pr)) {
                if ($issues.Contains([int]$n)) { continue }
                $r = Invoke-Gh -GhExe $GhExe -GhArgs @('api', "repos/$Repo/issues/$n")
                if ($r.ExitCode -ne 0) { throw "gh api repos/$Repo/issues/$n failed: $($r.Output) $($r.StdErr)" }
                $i = ($r.Output | Out-String) | ConvertFrom-Json
                $issues[[int]$n] = [pscustomobject]@{ Labels = @($i.labels | ForEach-Object { [string]$_.name }); Body = [string]$i.body }
            }
        }
        & $readIssues $Target
        if (-not (Test-MainFixPr -Pr $Target -Issues $issues)) { return $held }
        $runs = Invoke-Gh -GhExe $GhExe -GhArgs @('run', 'list', '--repo', $Repo, '--workflow', $check, '--branch', 'main', '--status', 'completed', '--limit', '30', '--json', 'status,conclusion,headSha,url,startedAt,updatedAt')
        if ($runs.ExitCode -ne 0) { throw "gh run list --workflow $check failed: $($runs.Output) $($runs.StdErr)" }
        # Plain assignment, not @(...): the ConvertFrom-Json double-wrapping trap (see Invoke-PROverlapGateMain).
        $runList = ($runs.Output | Out-String) | ConvertFrom-Json
        $main = Get-FactoryMainStateFromRuns -Runs $runList
        if (-not $main.Known -or -not $main.Red) { return $held }
        foreach ($p in @($Lower)) {
            & $readIssues $p
            if (-not (Test-MainFixPr -Pr $p -Issues $issues)) { $held[[int]$p.number] = "held by the red-main merge hold: main is red ($check) and its task is not a main fix" }
        }
    }
    catch {
        Write-Host "::warning::red-main hold not read, lower PRs keep blocking: $($_.Exception.Message)" -ForegroundColor Yellow
        return @{}
    }
    return $held
}

# The whole check, as a function returning an exit code instead of calling `exit` itself
# (same shape as scripts/roadmap-link-check.ps1's Invoke-RoadmapLinkCheckMain and
# scripts/stale-review-check.ps1's Invoke-StaleReviewCheckMain).
# Two reasons this shape exists instead of the plain top-level try/catch this file used to have:
#
# - `exit` inside a function called from a Pester `It` block terminates the WHOLE test host
#   process, not just the mock scenario under test - so a function meant to be dot-sourced and
#   unit-tested cannot call it. Returning an int and letting the one real entry point below
#   translate it to `exit` keeps the CLI contract identical while making the logic callable
#   in-process.
# - scripts/tests/pr-overlap-gate.tests.ps1 (Pester, `Mock Invoke-Gh`) dot-sources this file and
#   calls this function directly, many times, with different arguments - no PATH shim, no child
#   process per case (gate-canon.md Rule 1 item 2 / Rule 2).
function Invoke-PROverlapGateMain {
    param(
        [Parameter(Mandatory = $true)]
        [int]$PRNumber,

        [string]$Repo,

        [string]$GhPath,

        [int]$PrListLimit = 200,
        [switch]$FetchPairHistory
    )

    try {
        Set-GhOutputEncoding
        $script:GhExe = Resolve-GhExe -GhPath $GhPath
        $script:Repo = Resolve-Repo -Repo $Repo -StartDir $root

        $listResult = Invoke-Gh -GhExe $script:GhExe -GhArgs @("pr", "list", "--state", "open", "--repo", $script:Repo, "--limit", "$PrListLimit", "--json", "number,labels,body,files,headRefOid,isDraft,mergeStateStatus,reviewDecision,closingIssuesReferences")
        if ($listResult.ExitCode -ne 0) {
            throw "gh pr list --state open failed: $($listResult.Output) $($listResult.StdErr)"
        }
        # Not wrapped in @(...) - deliberate. This is the PowerShell 5.1 ConvertFrom-Json
        # double-wrapping trap, and the full writeup lives HERE now (other scripts point at this
        # file for it, e.g. scripts/stale-review-check.ps1): the file that used to carry it,
        # scripts/pr-overlap-check.ps1, was deleted.
        # ConvertFrom-Json already emits a top-level JSON array as a single Object[] pipeline value
        # (verified on this project's Windows PowerShell 5.1, including a one-element array - it
        # stays Object[], not a bare PSCustomObject), and `@(pipeline)` around an expression whose
        # ONE emitted pipeline object already IS that array wraps it a SECOND time: Count becomes 1,
        # holding the real array as its only element, instead of flattening. Plain assignment has no
        # such extra wrapping step, so it is the correct form here.
        $prs = ($listResult.Output | Out-String) | ConvertFrom-Json

        if ($prs.Count -ge $PrListLimit) {
            throw "gh pr list returned $($prs.Count) open PRs, which is >= -PrListLimit of $PrListLimit - the real count may be higher and some may have been silently dropped. Raise -PrListLimit rather than trust a possibly-incomplete list."
        }

        $target = @($prs | Where-Object { [int]$_.number -eq $PRNumber }) | Select-Object -First 1
        if (-not $target) {
            throw "PR #$PRNumber is not in the open-PR list gh returned ($($prs.Count) open PRs) - it may already be closed/merged, or -Repo points at the wrong repository."
        }

        $filesByNumber = @{}
        $headRefOidByNumber = @{}
        $isDraftByNumber = @{}
        $cannotMergeReasonByNumber = @{}
        foreach ($pr in $prs) {
            $paths = @($pr.files | ForEach-Object { $_.path } | Where-Object { -not (Test-PrOverlapExcludedPath $_) })
            $filesByNumber[[int]$pr.number] = @($paths | Sort-Object -Unique)
            $headRefOidByNumber[[int]$pr.number] = $pr.headRefOid
            $isDraftByNumber[[int]$pr.number] = ($pr.isDraft -eq $true)
            $cannotMergeReasonByNumber[[int]$pr.number] = Get-PrOverlapCannotMergeReason -Pr $pr
        }
        $draftNumbers = @($isDraftByNumber.Keys | Where-Object { $isDraftByNumber[$_] -and $_ -ne $PRNumber } | ForEach-Object { [int]$_ })

        $myFiles = $filesByNumber[$PRNumber]
        $conflicts = New-Object System.Collections.Generic.List[object]
        foreach ($other in $prs) {
            if ([int]$other.number -eq $PRNumber) { continue }
            $otherFiles = $filesByNumber[[int]$other.number]
            $overlap = @($myFiles | Where-Object { $otherFiles -contains $_ })
            if ($overlap.Count -gt 0) {
                $conflicts.Add([pscustomobject]@{ Number = [int]$other.number; Files = $overlap })
            }
        }

        # Unconditional, independent of labels or literal file overlap - see the
        # "Cross-file, same-chain pooled budget" section above for the full mechanism. Runs before
        # any label/conflict branching below because a PR with no literal file overlap at all
        # (the exact case this closes) would otherwise fall straight through the
        # "$conflicts.Count -eq 0" branch further down without ever being checked.
        $chainViolations = Test-ChainPooledBudget -RootDir $root -GhExe $script:GhExe -Repo $script:Repo -PRNumber $PRNumber -FilesByNumber $filesByNumber -HeadRefOidByNumber $headRefOidByNumber -DraftNumbers $draftNumbers
        if ($chainViolations.Count -gt 0) {
            Write-Host ""
            Write-Host "::error::PR #$PRNumber's changes, combined with a DIFFERENT pooled file another open PR is growing in the SAME required-reading chain, would push a role's context-size ceiling over budget - verified by re-running scripts/context-size.ps1 against the projected combined content, not by eye. overlap-ok does not exempt this: it addresses line-level file overlap only, never the pooled context-size ceiling itself (that stays scripts/context-size.ps1's own enforcement)." -ForegroundColor Red
            foreach ($v in $chainViolations) {
                Write-Host ("  role '$($v.Role)': " + ($v.Files -join ', ') + " combined with PR(s) " + (($v.OtherPRs | ForEach-Object { "#$_" }) -join ', ')) -ForegroundColor Red
            }
            Write-Host "Wait for one of the named PR(s) to merge first (then rebase), or trim one side, before arming auto-merge." -ForegroundColor Red
            return 1
        }

        $labels = @($target.labels | ForEach-Object { $_.name })
        $hasLabel = Test-OverlapOkLabel $labels
        $hasExplanation = Test-OverlapOkExplanation $target.body

        if ($hasLabel -and $hasExplanation) {
            # Overlap-ok on a role-required-reading file is conditional on the
            # pooled context-size budget still fitting once every other open PR sharing that
            # file also lands - not on line-level non-overlap alone. See the "Pooled
            # context-size budget" section above for the full mechanism.
            $budgetViolations = Test-OverlapOkPooledBudget -RootDir $root -GhExe $script:GhExe -Repo $script:Repo -Conflicts $conflicts -HeadRefOidByNumber $headRefOidByNumber -DraftNumbers $draftNumbers -PRNumber $PRNumber -MyFiles $myFiles
            if ($budgetViolations.Count -gt 0) {
                Write-Host ""
                Write-Host "::error::PR #$PRNumber's overlap-ok exemption does not cover the pooled context-size budget: combined growth of the following file(s), once this PR AND the named other open PR(s) both land, would push a role's required-reading total over its ceiling (scripts/context-size.ps1) - verified by re-running that gate against the projected combined content, not by eye:" -ForegroundColor Red
                foreach ($v in $budgetViolations) {
                    Write-Host ("  $($v.File): projected ~$($v.Projected) chars once combined with PR(s) " + (($v.OtherPRs | ForEach-Object { "#$_" }) -join ', ')) -ForegroundColor Red
                }
                Write-Host "overlap-ok on non-overlapping lines is not enough by itself here - wait for the other PR to merge (then rebase) or trim one side before arming auto-merge." -ForegroundColor Red
                return 1
            }
            Write-Host "OK: PR #$PRNumber is labeled overlap-ok with an explanation, and the pooled context-size budget for any shared required-reading file still fits once every other open PR sharing it is projected too - overlap gate skipped for this PR." -ForegroundColor Green
            return 0
        }
        if ($hasLabel -and -not $hasExplanation) {
            Write-Host ""
            # "label but no explanation" is only true when the body has no
            # explanation-shaped line at all. When one exists but isn't in an accepted form (see
            # Test-OverlapOkExplanation's accepted forms above), say so instead - the previous
            # unconditional wording sent one PR's author to write an explanation that was already
            # in the body, just wrapped in **bold**.
            if (Test-OverlapOkExplanationCandidate $target.body) {
                Write-Host "::error::PR #$PRNumber has the overlap-ok label and a line that looks like an explanation, but it is not in an accepted form. Accepted: a line starting with 'overlap-ok:', optionally preceded by a list marker ('- '/'* ') and optionally wrapping the key in a single matching pair of **bold**, __underline__ or ``code`` - not a form split across lines, missing the colon, or with the key preceded by other words. Reword the explanation line into one of these forms; do not write a new one, one is already there." -ForegroundColor Red
            } else {
                Write-Host "::error::PR #$PRNumber has the overlap-ok label but no one-line explanation in its body (needs a line like 'overlap-ok: <reason>'). A label with no explanation does not lift the failure." -ForegroundColor Red
            }
            return 1
        }
        # A shared file is not a conflict. A pair whose heads git merges without a
        # conflict leaves the priority rule entirely; only real merge conflicts wait.
        # Drafts are classified by the draft rule below, not merged here.
        $cleanPairs = New-Object System.Collections.Generic.List[object]
        $realConflicts = New-Object System.Collections.Generic.List[object]
        $fetchUrl = if ($FetchPairHistory) { Get-OriginUrl -Dir $root }
        if ($FetchPairHistory -and -not $fetchUrl) { throw 'Overlap CI checkout has no origin.' }
        foreach ($c in $conflicts) {
            if ($isDraftByNumber[$c.Number]) { $realConflicts.Add($c); continue }
            $pair = Test-PrPairMergesClean -RootDir $root -MyOid $target.headRefOid -MyNumber $PRNumber -OtherOid $headRefOidByNumber[$c.Number] -OtherNumber $c.Number -FetchUrl $fetchUrl
            if ($pair.Clean) {
                $cleanPairs.Add($c)
                Write-Host ("shares file " + ($c.Files -join ', ') + " with #$($c.Number), merges cleanly") -ForegroundColor Green
            }
            else {
                if ($pair.Reason -ne 'merge conflict') {
                    Write-Host "PR #$($c.Number): $($pair.Reason)" -ForegroundColor Yellow
                }
                $realConflicts.Add($c)
            }
        }
        if ($cleanPairs.Count -gt 0) {
            # The overlap-ok pooled budget still applies to a shared required-reading file: once both
            # clean PRs land, their combined growth must still fit the role's ceiling.
            $cleanBudgetViolations = Test-OverlapOkPooledBudget -RootDir $root -GhExe $script:GhExe -Repo $script:Repo -Conflicts $cleanPairs.ToArray() -HeadRefOidByNumber $headRefOidByNumber -DraftNumbers $draftNumbers -PRNumber $PRNumber -MyFiles $myFiles
            if ($cleanBudgetViolations.Count -gt 0) {
                Write-Host ""
                Write-Host "::error::PR #$PRNumber merges cleanly with the PR(s) below, but the combined growth of a shared required-reading file would push a role's context-size ceiling over budget:" -ForegroundColor Red
                foreach ($v in $cleanBudgetViolations) {
                    Write-Host ("  $($v.File): projected ~$($v.Projected) chars once combined with PR(s) " + (($v.OtherPRs | ForEach-Object { "#$_" }) -join ', ')) -ForegroundColor Red
                }
                Write-Host "Wait for the other PR to merge (then rebase) or trim one side before arming auto-merge." -ForegroundColor Red
                return 1
            }
        }
        $conflicts = $realConflicts

        if ($conflicts.Count -eq 0) {
            if ($cleanPairs.Count -gt 0) {
                Write-Host "OK: PR #$PRNumber shares files with other open PR(s), but every pair merges cleanly - nothing to wait for." -ForegroundColor Green
                return 0
            }
            Write-Host "OK: PR #$PRNumber has no changed-file overlap with any other open PR (after the exclusion list: worklogs/**, reviews/**, proposals/**, GAME.md, PLATFORM.md)." -ForegroundColor Green
            return 0
        }

        # Priority rule: the lower PR number goes first. Split this PR's conflicts into
        # the ones that block it (an open PR with a LOWER number - it must merge first) and the ones
        # it wins against (an open PR with a HIGHER number - not this PR's problem to wait on).
        # A lower-numbered DRAFT cannot merge, so it never blocks - skipped and named.
        $lower = @($conflicts | Where-Object { $_.Number -lt $PRNumber })
        # While main is red, a lower PR the red-main merge hold keeps cannot merge
        # now either when THIS PR is a main fix - read only when such a lower PR would block at all.
        $lowerLive = @($lower | Where-Object { -not $isDraftByNumber[$_.Number] -and -not $cannotMergeReasonByNumber[$_.Number] })
        if ($lowerLive.Count -gt 0) {
            $lowerPrs = @($prs | Where-Object { [int]$_.number -in @($lowerLive | ForEach-Object { $_.Number }) })
            $mainRedHeld = Get-PrOverlapMainRedHeld -Target $target -Lower $lowerPrs -RootDir $root -Repo $script:Repo -GhExe $script:GhExe
            foreach ($n in @($mainRedHeld.Keys)) { $cannotMergeReasonByNumber[[int]$n] = $mainRedHeld[$n] }
        }
        # A lower-numbered PR that is DIRTY or CHANGES_REQUESTED cannot merge now
        # either - skipped and named with its reason, same as a draft.
        $skippedDrafts = @($lower | Where-Object { $isDraftByNumber[$_.Number] })
        $skippedStuck = @($lower | Where-Object { -not $isDraftByNumber[$_.Number] -and $cannotMergeReasonByNumber[$_.Number] })
        $blocking = @($lower | Where-Object { -not $isDraftByNumber[$_.Number] -and -not $cannotMergeReasonByNumber[$_.Number] })
        $yielding = @($conflicts | Where-Object { $_.Number -gt $PRNumber })
        foreach ($d in $skippedDrafts) {
            Write-Host ("skipped draft PR #$($d.Number) (a draft cannot merge, so it does not block): " + ($d.Files -join ', ')) -ForegroundColor Yellow
        }
        foreach ($d in $skippedStuck) {
            Write-Host ("skipped PR #$($d.Number) ($($cannotMergeReasonByNumber[$d.Number])): it cannot merge now, so it does not block: " + ($d.Files -join ', ')) -ForegroundColor Yellow
        }

        if ($blocking.Count -eq 0) {
            Write-Host "OK: PR #$PRNumber overlaps only higher-numbered open PR(s) and/or lower-numbered PR(s) that cannot merge now, so it wins pr-overlap priority - lower PR number merges first; drafts, conflicted and changes-requested PRs, and for a main fix PRs held by the red-main hold never block:" -ForegroundColor Green
            foreach ($c in $yielding) {
                Write-Host ("  PR #$($c.Number) waits for #${PRNumber}: " + ($c.Files -join ', ')) -ForegroundColor Green
            }
            return 0
        }

        Write-Host ""
        Write-Host "::error::PR #$PRNumber has changed-file overlap with lower-numbered open PR(s) - by pr-overlap priority (lower PR number merges first), it must wait:" -ForegroundColor Red
        foreach ($c in $blocking) {
            Write-Host ("  Waiting for PR #$($c.Number) to merge first: " + ($c.Files -join ', ')) -ForegroundColor Red
        }
        if ($yielding.Count -gt 0) {
            Write-Host "Also overlaps with higher-numbered PR(s) that wait on this one once the above clears:" -ForegroundColor Red
            foreach ($c in $yielding) {
                Write-Host ("  PR #$($c.Number): " + ($c.Files -join ', ')) -ForegroundColor Red
            }
        }
        Write-Host "If the overlap is intentional and should not wait, add the overlap-ok label PLUS a line 'overlap-ok: <reason>' in the PR body." -ForegroundColor Red
        return 1
    }
    catch {
        Write-Host ""
        Write-Host "pr-overlap-gate.ps1 failed: $($_.Exception.Message)" -ForegroundColor Red
        return 2
    }
    finally {
        # Disposal only: losing this leaks a temp directory, never repository state.
        Remove-ProjectionShadowRoots
    }
}

# Runs only when this file is executed directly (`& pr-overlap-gate.ps1 ...`), never when
# dot-sourced (`. pr-overlap-gate.ps1`, `$MyInvocation.InvocationName -eq '.'`) - the guard is
# what lets scripts/tests/pr-overlap-gate.tests.ps1 dot-source this file, `Mock Invoke-Gh`, and
# call Invoke-PROverlapGateMain directly without also running a live top-level check against
# real state on every dot-source. Every current caller (`.github/workflows/pr-gates.yml`'s
# `pr-overlap` job runs `pwsh ./scripts/pr-overlap-gate.ps1 ...`; scripts/merge-pr.ps1's
# Invoke-GateScript did the same before that script was deleted) runs this file as a
# child process, never dot-sourced, so this is not a behavior change for any of them.
if ($MyInvocation.InvocationName -ne '.') {
    exit (Invoke-PROverlapGateMain -PRNumber $PRNumber -Repo $Repo -GhPath $GhPath -PrListLimit $PrListLimit -FetchPairHistory:$FetchPairHistory)
}
