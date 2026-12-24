# Warns when a PR's diff is larger than a measured, advisory threshold, unless the PR body
# names a reason it isn't split ("one PR - one reason for change").
#
# Why this exists. Large PRs correlate with more review friction on this project:
# a +1120-line PR took 3 review rounds and spawned two follow-up issues; a +1046-line one
# spawned three; a +465 and a +367 PR each passed in 1-2 rounds.
# That is anecdote, not a threshold - the number below comes from measuring every PR this repo
# has actually opened, not from an external article.
#
# Measurement (run 2026-08-14): `gh pr list --state all --json
# number,additions,deletions,reviews` over all 116 PRs (109 closed/merged, 7 still open at
# measurement time), bucketed the 109 closed/merged ones by total diff size (additions +
# deletions), averaged the length of each PR's `reviews` array (count of formal `gh pr review`
# submissions, not comments):
#
#   bucket          n    avg review-submissions
#   <200 lines      55   1.18
#   200-499 lines   24   1.29
#   500-999 lines   16   1.63
#   1000+ lines     14   1.71
#
# The step from the 200-499 bucket to the 500-999 bucket (+0.34) is the largest jump in the
# table - bigger than the 200-line jump before it (+0.11). That is the empirical basis for
# drawing the advisory line at 500 changed lines: it lines up with where review friction
# actually starts climbing on this project's own history, not just with the issue's ~500
# hypothesis. Rerun the same `gh pr list` invocation above to reproduce or update this table.
#
# Exclusion list - additions+deletions in these paths never count toward the
# total, because they are bulky and low-information for "is this PR doing too many things":
#   - anything under worklogs/**            - session dumps, never required reading (skill
#     dev-process 5)
#   - anything under mutation-proof/**      - mutation testing proof artifacts
#   - architecture/baseline.json (exact top-level path only) - a generated snapshot, regenerated
#     wholesale on almost every architecture-affecting change. The HAND-AUTHORED fixture copies
#     under scripts/architecture-eval/tests/fixtures/**/architecture/baseline.json are real test
#     fixtures a person wrote and are deliberately NOT excluded - only the one top-level
#     generated file is.
#
# Two modes:
#
# LOCAL mode (default, no -PRNumber): what a worker runs before opening a PR, from the repo
# root of their own worktree. Computes `git diff --numstat` between `git merge-base $Base HEAD`
# and HEAD, sums additions+deletions across non-excluded paths, and prints the total against the
# threshold. There is no PR body yet at this point, so this mode can only warn "remember the 'PR
# size:' line when you open the PR" - it has nothing to check an explanation against. Always
# exits 0: informational only, nothing to gate against yet.
#
# REMOTE mode (-PRNumber <n>): reads the real PR via `gh api repos/{repo}/pulls/{n}/files
# --paginate` (filename/status/additions/deletions) and `gh pr view {n} --json body`, sums the
# same way, and additionally checks whether the total is explained. <= threshold: OK, exit 0.
# > threshold with a PR-body line matching `(?im)^\s*PR size\s*:\s*\S`: OK (explained), exit 0.
# > threshold with no such line: prints a `::warning::`-prefixed message (deliberately not
# `::error::` - AC-3 requires this to read as non-blocking even outside this repo's own
# conventions) naming the total, the threshold, and the missing convention, and exits 1.
#
# AC-3, stated plainly, here and not only in the PR that adds this script: exit code 1 in
# REMOTE mode is ADVISORY ONLY. Nothing in this repo's merge flow calls this script or consumes
# its exit code - it is not wired into `.github/workflows/pr-gates.yml`, and the PR merges
# itself (`gh pr merge --auto --squash`) once the `verify` check goes green regardless - a PR
# over threshold with no explanation still merges.
# A false rejection on a legitimately large PR (a migration, a generation pass) costs more than
# a missed warning, until enough of this project's own data has accumulated to know otherwise.
# Promoting this script to a blocking gate is a separate decision for a separate issue; nothing
# about this script's existence implies or schedules that promotion.
#
# `status: "removed"` files in REMOTE mode are NOT special-cased (unlike rule-answer-check.ps1's
# add/remove asymmetry, which cares about NEW rule text specifically): a removed file's historical
# size is still real diff size, and this script counts total changed lines, not added lines.
#
# Exit codes: LOCAL mode - always 0 (informational). REMOTE mode - 0 (within threshold, or over
# threshold but explained), 1 (over threshold, unexplained - advisory, see above), 2 -
# usage/config error (missing tool, unresolvable repo, a `gh` call failed, or `git`
# merge-base/diff failed in LOCAL mode). Same convention as every other gate script here (skill
# dev-process 1.4: a run that cannot determine the answer is a failure, not a silent
# pass).

[CmdletBinding()]
param(
    # LOCAL mode only: base ref to diff HEAD against. Ignored in REMOTE mode.
    [string]$Base = "origin/main",

    # Presence (not value) of -PRNumber selects REMOTE mode - see $isRemote below. Omit it
    # entirely to run in LOCAL mode.
    [int]$PRNumber = 0,

    # owner/repo, REMOTE mode only. Defaults to parsing `git remote get-url origin`, same
    # contract as every other gate script here (e.g. rule-answer-check.ps1's -Repo).
    [string]$Repo,

    # Path to the `gh` executable (or a stand-in for tests), REMOTE mode only. Same contract as
    # every other gate script: defaults to resolving `gh` from PATH; a missing tool is a
    # failure, not a skip.
    [string]$GhPath
)

$ErrorActionPreference = "Stop"

$root = Split-Path -Parent $PSScriptRoot

# The advisory line itself - see the measurement table above.
$script:Threshold = 500

# --- Exclusion list (AC-4) ----------------------------------------------------------------
function Test-ExcludedPath([string]$path) {
    if ($path -match '^worklogs/') { return $true }
    if ($path -match '^mutation-proof/') { return $true }
    # Exact top-level path only - a fixture copy under
    # scripts/architecture-eval/tests/fixtures/**/architecture/baseline.json is real test
    # content a person wrote and must NOT match here.
    if ($path -eq 'architecture/baseline.json') { return $true }
    return $false
}

# --- REMOTE mode helpers (mirrors rule-answer-check.ps1 / roadmap-link-check.ps1) ---------
# Set-GhOutputEncoding moved to scripts/lib/gh-encoding.ps1 (the same "moves, not copies" rule
# already applied to Register-LegacyCodePagesIfNeeded). This file re-duplicated it after that
# move - dot-sourcing instead this time, not a fourth local copy.
. "$PSScriptRoot\lib\gh-encoding.ps1"

# Resolve-GhExe / Resolve-Repo / Invoke-Gh moved to scripts/lib/gh.ps1 (same "moves, not
# copies" rule as Set-GhOutputEncoding above; also closes a bug in this file, since its old
# local Invoke-Gh here had no $ErrorActionPreference = "Continue" guard).
. "$PSScriptRoot\lib\gh.ps1"

# A line starting with "PR size:" followed by at least one non-whitespace character. Multiline
# body, case-insensitive, anchored per-line - same shape as pr-overlap-check.ps1's
# Test-OverlapOkExplanation, so it does not accidentally match "PR size:" appearing mid-sentence.
function Test-PrSizeExplanation([string]$body) {
    if ([string]::IsNullOrEmpty($body)) { return $false }
    return [bool]($body -match '(?im)^\s*PR size\s*:\s*\S')
}

function Get-RemotePrTotal([object[]]$files) {
    $total = 0
    foreach ($f in $files) {
        if (Test-ExcludedPath $f.filename) { continue }
        $add = if ($null -ne $f.additions) { [int]$f.additions } else { 0 }
        $del = if ($null -ne $f.deletions) { [int]$f.deletions } else { 0 }
        $total += ($add + $del)
    }
    return $total
}

# --- LOCAL mode helpers ---------------------------------------------------------------------
# No -C: this deliberately runs against the CALLER's current directory, not this script's own
# repo root - a worker invokes this from the root of their own worktree (the normal way every
# `.\scripts\*.ps1` invocation in this repo already works), and that is also what makes this
# testable against a throwaway fixture repo without hardcoding paths.
function Invoke-GitLocal {
    param([string[]]$GitArgs)
    $out = & git @GitArgs 2>&1
    $code = $LASTEXITCODE
    return [pscustomobject]@{ ExitCode = $code; Output = @($out) }
}

function Get-LocalDiffTotal([string]$baseRef) {
    $mbResult = Invoke-GitLocal @("merge-base", $baseRef, "HEAD")
    if ($mbResult.ExitCode -ne 0) {
        throw "git merge-base $baseRef HEAD failed: $($mbResult.Output -join "`n")"
    }
    $mergeBase = (@($mbResult.Output) | Select-Object -Last 1).ToString().Trim()
    if (-not $mergeBase) {
        throw "git merge-base $baseRef HEAD returned no commit - cannot compute a diff base."
    }

    # --no-renames: a renamed file's numstat line otherwise reads "added\tdeleted\told => new",
    # which this script would rather not try to parse reliably. Counting a rename as a full
    # delete+add is a reasonable overcount for an advisory heuristic - it never suppresses a
    # warning that should fire.
    $diffResult = Invoke-GitLocal @("diff", "--numstat", "--no-renames", $mergeBase, "HEAD")
    if ($diffResult.ExitCode -ne 0) {
        throw "git diff --numstat $mergeBase HEAD failed: $($diffResult.Output -join "`n")"
    }

    $total = 0
    $excludedTotal = 0
    foreach ($line in @($diffResult.Output)) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        $parts = $line -split "`t"
        if ($parts.Count -lt 3) { continue }
        $added = $parts[0]
        $deleted = $parts[1]
        $path = $parts[2]
        # git prints "-" for both columns on a binary file it can't produce a text diff for.
        # Treated as 0 here (not a crash) - a binary file carries no reviewable lines to count.
        $addedN = if ($added -eq '-') { 0 } else { [int]$added }
        $deletedN = if ($deleted -eq '-') { 0 } else { [int]$deleted }
        $lineTotal = $addedN + $deletedN
        if (Test-ExcludedPath $path) {
            $excludedTotal += $lineTotal
        }
        else {
            $total += $lineTotal
        }
    }
    return [pscustomobject]@{ Total = $total; Excluded = $excludedTotal }
}

# Wrapped in a callable function (gate-canon.md Rule 1 item 2 / Rule 2 -
# migration by displacement, wiring only) so scripts/tests/pr-size-check.tests.ps1 can
# dot-source this file, `Mock Invoke-Gh`, and call the function directly - same shape as
# scripts/roadmap-link-check.ps1's own Invoke-RoadmapLinkCheckMain. Body is
# unchanged from the previous top-level try/catch: `exit N` became `return N`, nothing else.
# LOCAL mode still reads/writes the CALLER's current directory via bare `git` calls (no -C) -
# same as before this wrapper existed; a caller (production or test) that wants LOCAL mode
# against a specific worktree still has to Push-Location there first.
function Invoke-PrSizeCheckMain {
    [CmdletBinding()]
    param(
        [string]$Base = "origin/main",
        [int]$PRNumber = 0,
        [string]$Repo,
        [string]$GhPath
    )

    try {
        $isRemote = $PSBoundParameters.ContainsKey('PRNumber')

        if (-not $isRemote) {
            $result = Get-LocalDiffTotal $Base
            Write-Host "Diff size vs $Base : $($result.Total) lines (additions+deletions, after exclusions; $($result.Excluded) excluded lines not counted)" -ForegroundColor Cyan
            if ($result.Total -gt $script:Threshold) {
                Write-Host ""
                Write-Host "WARNING: this diff is $($result.Total) lines, over the $script:Threshold-line advisory threshold. This is informational only - nothing blocks on it locally. When you open the PR, add a line starting with 'PR size:' followed by a one-line reason it isn't split (e.g. 'PR size: generation pass over the whole asset catalog, splitting it would leave a half-migrated state'). The remote mode of this same script checks for that line once a PR exists." -ForegroundColor Yellow
            }
            else {
                Write-Host "OK: within the $script:Threshold-line advisory threshold." -ForegroundColor Green
            }
            return 0
        }

        Set-GhOutputEncoding
        $script:GhExe = Resolve-GhExe -GhPath $GhPath
        $script:Repo = Resolve-Repo -Repo $Repo -StartDir $root

        $prResult = Invoke-Gh -GhExe $script:GhExe -GhArgs @("pr", "view", "$PRNumber", "--repo", $script:Repo, "--json", "body")
        if ($prResult.ExitCode -ne 0) {
            throw "gh pr view #$PRNumber failed: $($prResult.Output) $($prResult.StdErr)"
        }
        $prData = $prResult.Output | ConvertFrom-Json

        $filesResult = Invoke-Gh -GhExe $script:GhExe -GhArgs @("api", "repos/$script:Repo/pulls/$PRNumber/files", "--paginate")
        if ($filesResult.ExitCode -ne 0) {
            throw "gh api repos/$script:Repo/pulls/$PRNumber/files failed: $($filesResult.Output) $($filesResult.StdErr)"
        }
        # ForEach-Object before @() wrap: same Windows PowerShell 5.1 ConvertFrom-Json array-
        # collapsing defect documented at length in rule-answer-check.ps1 (this project's own
        # reproduction, same fix).
        $filesData = @($filesResult.Output | ConvertFrom-Json | ForEach-Object { $_ })

        $total = Get-RemotePrTotal $filesData

        if ($total -le $script:Threshold) {
            Write-Host "OK: PR #$PRNumber is $total lines (additions+deletions, after exclusions) - within the $script:Threshold-line advisory threshold." -ForegroundColor Green
            return 0
        }

        if (Test-PrSizeExplanation $prData.body) {
            Write-Host "OK: PR #$PRNumber is $total lines, over the $script:Threshold-line advisory threshold, but its body explains why (a 'PR size:' line)." -ForegroundColor Green
            return 0
        }

        Write-Host ""
        Write-Host "::warning::PR #$PRNumber is $total lines (additions+deletions, after exclusions), over the $script:Threshold-line advisory threshold, and its body has no 'PR size: <reason>' line explaining why it isn't split. This is a WARNING, not a blocker (AC-3) - nothing in this repo's merge flow consumes this script's exit code." -ForegroundColor Yellow
        return 1
    }
    catch {
        Write-Host ""
        Write-Host "pr-size-check.ps1 failed: $($_.Exception.Message)" -ForegroundColor Red
        return 2
    }
}

# Runs only when this file is executed directly, never when dot-sourced - same guard as
# scripts/roadmap-link-check.ps1 (its own comment explains the mechanism in full).
# Every current caller runs this file as a child process, never dot-sourced, so this is not a
# behavior change for any of them. -PRNumber is only forwarded when the CALLER actually bound
# it, so Invoke-PrSizeCheckMain's own $PSBoundParameters.ContainsKey('PRNumber') check (the
# isRemote switch) still sees the same true/false it would from a direct invocation.
if ($MyInvocation.InvocationName -ne '.') {
    if ($PSBoundParameters.ContainsKey('PRNumber')) {
        exit (Invoke-PrSizeCheckMain -Base $Base -PRNumber $PRNumber -Repo $Repo -GhPath $GhPath)
    }
    else {
        exit (Invoke-PrSizeCheckMain -Base $Base -Repo $Repo -GhPath $GhPath)
    }
}
