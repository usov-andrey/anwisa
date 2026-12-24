# Sets ONE commit status on ONE SHA via GitHub's Statuses API (`POST
# /repos/{repo}/statuses/{sha}`).
#
# Why the Statuses API and not the Checks API (unlike publish-independent-approve-check.ps1,
# whose structure this script was mirrored on - that file was deleted once the workflow job
# that called it went; it is readable in git history, same as the workflows themselves): the
# Checks API is app-scoped - it needs a GitHub App installation token, which GitHub Actions supplies for free but a bare `gh` session
# on a developer machine does not have. GitHub Actions was unused in this project from
# 2026-08-14 through 2026-08-22, all three original workflow files (verify.yml, pr-hygiene.yml,
# review-independence.yml) deleted (after the Actions billing block of 2026-08-13, which is
# what local-ci was built for) - so for that window a pass/fail
# signal on a PR could only be produced and published from the owner's own machine.
# Superseded since: `verify.yml` runs again on the self-hosted VPS runner
# and is now the authoritative verify, using its own native GitHub App token there - but that
# runner does not call this script, so this script's own reasoning (a bare `gh` session on a
# developer machine has no App token) still applies to every caller it actually has. This
# script keeps its caller: `scripts/local-ci-run.ps1` runs
# it, on demand, and is the only thing that does. Commit statuses were
# measured live to work with any write-scoped personal-access-token-backed session - the Checks
# API was not tested and is assumed unusable outside Actions. Both API objects render in a PR's
# "checks" list in GitHub's UI, but they are not the same object and not interchangeable - see
# docs/local-ci.md's AC-2 table for the exact per-gate wording of what that swap does and does
# not reproduce.
#
# Token handling (AC-3's explicit requirement): the credential is never read, printed, or passed
# as an argument by this script at all. It relies entirely on `gh`'s own already-authenticated
# session (OS-keyring-backed `gh auth login`, confirmed live: `gh auth status` shows a session
# with `repo`+`workflow` scopes for the repo owner). This is a DELIBERATE difference from
# scripts/gh-reviewer.ps1, which manages a SEPARATE reviewer identity's token from a dedicated
# secrets file (%LOCALAPPDATA%\agent-secrets\reviewer.env) because review independence from the
# PR author is the entire point of that script - the reviewer must never be the same account as
# whoever pushed the code. A commit status has no such identity constraint: GitHub accepts a
# status from any token with write access to the repo, and this publisher is not standing in for
# a second reviewing party, only for a CI runner that can no longer run. Inventing a new secrets
# file here would duplicate exactly the token-handling machinery gh-reviewer.ps1 already has,
# for an identity distinction that does not apply to this script's job. So: no secrets file, no
# manual token read - just shell out to `gh`, exactly like
# scripts/publish-independent-approve-check.ps1 did for the Checks API (deleted, in git
# history). "Never on the
# command line, never in a prompt, never in a log" (AC-3's wording) is satisfied because the
# credential never becomes a string this script's own code ever touches, prints, or receives as
# an argument - it lives and stays entirely inside `gh`'s own OS-backed credential store.
#
# CI-only guard - deliberately NOT copied from publish-independent-approve-check.ps1 (deleted,
# in git history): that
# script refused to run outside GitHub Actions ($env:GITHUB_ACTIONS -ne 'true' AND no -GhPath)
# because a bare local invocation of IT once wrote a fabricated conclusion onto a real PR's real
# check run (that script's own header carried the incident; read it in git history). This script has the opposite
# design goal: running locally, on purpose, unattended by GitHub Actions, is the entire reason
# this script exists. Do not "fix" this by copying that guard back in - it would make this
# script refuse to do its one job.
#
# Exit codes: 0 - the status was published; 2 - usage/config error (missing tool, or the `gh
# api` call itself failed). No "expected business no" case (exit 1) exists here - setting a commit status has no refusal state, only success or infra failure.

[CmdletBinding()]
param(
    # owner/repo. Optional, default-resolved from `git remote get-url origin` via the shared
    # `Resolve-Repo` in scripts/lib/gh.ps1 (the single source every script that shells out to
    # `gh` dot-sources, no per-script duplication any more).
    [string]$Repo,

    [Parameter(Mandatory = $true)]
    [string]$Sha,

    [Parameter(Mandatory = $true)]
    [string]$Context,

    [Parameter(Mandatory = $true)]
    [ValidateSet("pending", "success", "failure", "error")]
    [string]$State,

    [string]$Description,

    # Maps to the API's `target_url` field. A local log file path is NOT a valid value here -
    # the API field is documented as a URL, and GitHub renders it as a clickable link on the PR
    # checks list. Callers with nothing real to link should omit this rather than pass a local
    # path or a fabricated URL.
    [string]$TargetUrl,

    # Path to the `gh` executable (or a stand-in for tests). Same contract as every other script
    # in this repo that shells out to `gh`: defaults to resolving `gh` from PATH, and a missing
    # tool is a thrown failure here too, not a silent skip (skill dev-process 1.4).
    [string]$GhPath
)

$ErrorActionPreference = "Stop"

# Set-GhOutputEncoding moved to scripts/lib/gh-encoding.ps1 (same "moves, not copies" rule
# already applied to Register-LegacyCodePagesIfNeeded).
. "$PSScriptRoot\lib\gh-encoding.ps1"

# Resolve-GhExe/Resolve-Repo moved to scripts/lib/gh.ps1 (shared `gh` CLI layer, "moves, not
# copies").
. "$PSScriptRoot\lib\gh.ps1"

try {
    Set-GhOutputEncoding
    $script:GhExe = Resolve-GhExe -GhPath $GhPath
    $script:Repo = Resolve-Repo -Repo $Repo -StartDir $PSScriptRoot

    $apiArgs = @(
        "api", "repos/$script:Repo/statuses/$Sha",
        "--method", "POST",
        "-f", "state=$State",
        "-f", "context=$Context"
    )
    # GitHub's commit-status API caps `description` at 140 characters and rejects a
    # longer one with 422. Every caller here publishes a REQUIRED status context, so that 422 does
    # not merely lose a message - it leaves the context stuck at whatever state was published
    # before (typically `pending`), forever, which is exactly the stranded-required-context failure
    # an earlier review made this script's callers guard against structurally.
    # Truncating is unambiguously better than failing: the state (success/failure/error) is the part
    # branch protection acts on, the description is human-readable detail, and `-TargetUrl` already
    # points at the run log holding the untruncated text. The ellipsis makes the truncation visible
    # rather than silent.
    if ($Description) {
        $desc = $Description
        if ($desc.Length -gt 140) { $desc = $desc.Substring(0, 137) + "..." }
        $apiArgs += @("-f", "description=$desc")
    }
    if ($TargetUrl) { $apiArgs += @("-f", "target_url=$TargetUrl") }

    # Function-scoped Continue: under
    # script-scope $ErrorActionPreference = "Stop", a captured stderr line from `gh` would throw
    # the instant PowerShell wraps it, before this script gets a chance to inspect $LASTEXITCODE
    # and build its own, more specific error message.
    $ErrorActionPreference = "Continue"
    # Reset first - a non-terminating native-launch
    # failure never touches $LASTEXITCODE, so without this reset a stale exit code from
    # whatever gh call ran last could read as success here.
    $global:LASTEXITCODE = $null
    $out = & $script:GhExe @apiArgs 2>&1
    $code = $LASTEXITCODE
    $ErrorActionPreference = "Stop"

    if ($null -eq $code) {
        throw "gh api POST repos/$script:Repo/statuses/$Sha produced no exit code - the launch itself may have failed (missing/invalid gh path): $($out -join "`n")"
    }
    if ($code -ne 0) {
        throw "gh api POST repos/$script:Repo/statuses/$Sha failed (exit $code): $($out -join "`n")"
    }

    Write-Host "OK: published status '$State' for context '$Context' on $script:Repo@$Sha" -ForegroundColor Green
}
catch {
    Write-Host ""
    Write-Host "publish-ci-status.ps1 failed: $($_.Exception.Message)" -ForegroundColor Red
    exit 2
}

exit 0
