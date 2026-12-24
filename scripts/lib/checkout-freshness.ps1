# Shared "is the checkout I am running from stale" self-check, factored out so
# every process script that reads tracker state can carry it inline instead of relying on
# a separate reader run once per dispatcher tick.
#
# ---------------------------------------------------------------------------------------------
# THE PROBLEM. scripts/main-checkout-drift-check.ps1 already reads the main (Historical: tag anwisa-2.x-final.)
# checkout's own behind-count against origin/main - but only once per Digest step (tick 5), and
# only as a SEPARATE reader the dispatcher has to remember to run before trusting anything else.
# On 2026-08-27 that ordering broke exactly once: a fix merged, the dispatcher ran
# the old status script from the main checkout immediately afterward (still 3 commits behind -
# the drift-check's own last run predated the merge), got the exact answer the merge had just
# fixed, and read a working change as broken. The script that gave the wrong answer did not
# fail and did not stay silent - it exited 0 and printed a confident, wrong `next_action`. A
# human, or a dispatcher, has no way to tell that answer apart from a correct one without
# independently checking drift first - which is precisely the step that was skipped.
#
# The rule: a script run from a stale checkout must say so ITSELF, not depend on a
# human/dispatcher remembering to run a separate check in the right order first. This file is
# that self-check, meant to be dot-sourced and called near the very start of every process
# script's real entry point (the guarded `if ($MyInvocation.InvocationName -ne '.')` block that
# every sibling triage script already has, or the equivalent top-level call for a script that
# has no such guard).
#
# ---------------------------------------------------------------------------------------------
# WHY THIS IS SCOPED TO BRANCH `main` ONLY, NOT EVERY CALLER OF EVERY SCRIPT.
#
# The same scripts this file's functions get wired into (the *-check.ps1
# siblings) are also run by ordinary WORKER sessions, from their own worktree, on
# their own feature branch (docs/roles/worker.md Step 2: branch from `origin/main`, then work).
# A feature branch is, by construction, usually behind `origin/main` by however many unrelated
# PRs merged since that worker branched - that is normal and NOT the stale-checkout defect, and a warning
# firing on every worker's every invocation of such a script would be noise nobody could tell
# apart from a real hole. The actual incident, and every process script this guards, only ever
# runs FROM the main checkout, whose branch is always literally `main` (nothing else is ever
# checked out there - AGENTS.md/worker.md: never `git checkout` in the main checkout). Gating on
# "current branch is main" targets exactly that shape and produces zero noise for a worker on a
# feature branch, by construction, not by a threshold tuned to avoid false positives.
#
# ---------------------------------------------------------------------------------------------
# WHY NO `git fetch` HERE (cost, named honestly rather than silently accepted).
#
# A `git fetch` in every one of these scripts, on every invocation, is a real, repeated network
# cost this file deliberately does not pay - a deliberate boundary. `Get-CheckoutFreshnessInfo`
# below reads `git rev-list --count HEAD..origin/main` against WHATEVER `origin/main` already
# resolved to at the last fetch anywhere in this checkout - the same "already loaded refs" read
# `scripts/main-checkout-drift-check.ps1` performs (that script fetches first ONLY because (Historical: tag anwisa-2.x-final.)
# fetching once per Digest-step tick is its whole job; this file is called on every process
# script instead, so it cannot afford to repeat that cost on every single call).
#
# The honest consequence, named rather than hidden: if `origin/main`'s own remote-tracking ref
# has itself gone stale (nothing in this checkout has fetched in a while), this check can
# UNDER-report the true gap - it will see 0 or a small number even though the real
# `origin/main` has moved further. This file does not close that gap; AC-2 (a `git pull
# --ff-only` on the main checkout tied to the dispatcher's own per-tick cleanup in
# `docs/roles/dispatcher.md`) is what keeps the ref itself fresh enough (Historical: tag anwisa-2.x-final.)
# for this cheap, no-fetch read to be trustworthy in practice. Treat the two as one mechanism,
# not two independent guarantees.
#
# ---------------------------------------------------------------------------------------------
# ADVISORY-ONLY, same no-throw contract as every sibling triage script: a missing `git`, a
# target that is not a git repository, a repo with no `origin/main` ref at all, or any git
# failure becomes "not checked" (`Checked = $false`), never a thrown error. Get-
# CheckoutFreshnessInfo/Write-CheckoutFreshnessNotice must be structurally incapable of turning
# a caller's otherwise-successful run into a failure.

# Returns a PSCustomObject describing whether the checkout containing $RepoPath is behind
# `origin/main`, without ever throwing:
#   Checked     - whether a usable answer was produced at all. $false whenever: $RepoPath is
#                 empty/missing, this is not a git checkout, the current branch is not literally
#                 `main` (see header, "why scoped to branch main"), or any git call failed/
#                 produced no output.
#   BehindCount - `git rev-list --count HEAD..origin/main`, meaningful only when Checked is
#                 $true. 0 when Checked is $false (never treated as "confirmed up to date" by a
#                 caller that forgets to check Checked first - callers below always check it).
#   Branch      - the resolved current branch name, or $null if it could not be read.
function Get-CheckoutFreshnessInfo {
    [CmdletBinding()]
    param(
        [string]$RepoPath
    )

    $result = [pscustomobject]@{ Checked = $false; BehindCount = 0; Branch = $null }
    try {
        if ([string]::IsNullOrWhiteSpace($RepoPath) -or -not (Test-Path -LiteralPath $RepoPath)) {
            return $result
        }

        $branchRaw = & git -C $RepoPath rev-parse --abbrev-ref HEAD 2>$null
        if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($branchRaw)) { return $result }
        $branch = $branchRaw.Trim()
        $result.Branch = $branch

        # Scoped to the main checkout only (header: "why this is scoped to branch main only") -
        # a worker's own feature-branch worktree being behind origin/main is normal, not the
        # stale-checkout defect, and would otherwise fire on every single call this file's callers make.
        if ($branch -ne "main") { return $result }

        # No `git fetch` here - see header, "why no git fetch here". Reads whatever
        # refs/remotes/origin/main already resolves to.
        $behindRaw = & git -C $RepoPath rev-list --count 'HEAD..origin/main' 2>$null
        if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($behindRaw)) { return $result }

        $result.BehindCount = [int]($behindRaw.Trim())
        $result.Checked = $true
    }
    catch {
        # Same posture as every sibling triage script's own catch block: a failure here is
        # "not checked", never a thrown error a caller has to guard against.
        return [pscustomobject]@{ Checked = $false; BehindCount = 0; Branch = $null }
    }
    return $result
}

# Prints a loud, one-line console notice when $RepoPath's own main-branch checkout is behind
# origin/main - meant to be called near the top of a process script's real entry point (the
# direct-execution branch, not when a *.tests.ps1 file dot-sources the script under test to call
# its own Invoke-*Main function against a fixture). Returns the Get-CheckoutFreshnessInfo result
# so a caller that wants to fold it into structured output (a status script's JSON) can
# still get the raw numbers without parsing this function's own text.
#
# Silent (no output at all) whenever Checked is $false - not on a feature branch, not resolvable,
# or (`git` succeeded and) already at 0 commits behind. Never prints a "you're up to date" line:
# every sibling triage script already stays silent about its own health when there's nothing to
# report, and adding a green line here on every single invocation of every wired-in script would
# be exactly the noise this file exists to avoid producing.
function Write-CheckoutFreshnessNotice {
    [CmdletBinding()]
    param(
        [string]$RepoPath,
        [string]$ScriptName
    )
    $info = Get-CheckoutFreshnessInfo -RepoPath $RepoPath
    if ($info.Checked -and $info.BehindCount -gt 0) {
        Write-Host ""
        Write-Host ("!! $ScriptName is running from a checkout $($info.BehindCount) commit(s) behind " +
            "origin/main - this script's own CODE, not just tracker data, may be stale. " +
            "This count is read from already-fetched refs (no 'git fetch' here, to keep every call " +
            "free of network cost) - if this checkout has not fetched recently either, the real gap " +
            "can be larger than this number. Run 'git pull --ff-only' from the main checkout before " +
            "trusting this script's output.") -ForegroundColor Red
    }
    return $info
}
