# Gate: verify-evidence-check.ps1
#
# The mechanical half of the fix for "gates green, no control" recurring one layer deeper than
# scripts/gate-removal-notice-check.ps1's own class: a worker's "verify.ps1 passed" claim in a
# PR body was never tied to a specific commit, so a reviewer or dispatcher had no way to tell
# a fresh run from one quoted before the branch changed again - exactly what happened three
# times in one day. scripts/verify.ps1 now prints a
# `verify-head: <sha> dirty=<yes|no|unknown>` stamp (scripts/lib/verify-head-evidence.ps1,
# same shape scripts/lib/review-verdict.ps1's `rfg-review-head:` stamp already uses for the
# analogous reviewer-side problem) - this script is the mechanical check that closes the
# gap: it reads that stamp back out of a PR body and compares it against
# the PR's ACTUAL current head, never by eye.
#
# Exit codes (same convention as every other gate script here - skill dev-process 1.4, a run
# that cannot determine the answer is a failure, not a silent pass):
#   0 - "fresh": the body's stamp names the PR's actual current head, and that run was clean.
#   1 - "missing": the body carries no verify-head stamp at all.
#   2 - "stale": the body's stamped sha does not match the PR's actual current head - the
#       three-times-in-one-day shape above, and AC-4's own test scenario (run, then edit, then report the
#       same old output).
#   3 - "dirty": the stamp matches the current head, but its own dirty flag is "yes" (the tree
#       was dirty) or "unknown" (git itself could not tell) - AC-3's case, seen from this
#       check's side; an unreadable answer is never accepted as a clean one either (review
#       finding 1).
#   4 - usage/config error (missing tool, unresolvable repo/PR, a `gh` call failed).
#   5 - "tests-failed": the body carries a `tests-head <sha> passed N failed M`
#       stamp at the current head with M > 0.
# A body with no verify-head stamp but a `tests-head` stamp (scripts/test-changed.ps1,
# the worker's local evidence since workers run no verify) is accepted by the same rules: stale
# when the sha is not the head, "fresh" otherwise.
#   6 - "malformed": a `verify: <fast|slow|full> ...` line not of the shape
#       `verify: <tier> <ok>/<total> <sec>s <sha>`.
# ADR-012 (replaces a game's own verify-line-sha copy): that `verify: <tier> ...`
# line, printed by a game's verify report, is checked too - a sha that is not a prefix (7+
# characters) of the head is "stale" (exit 2). With such a fresh line and no verify-head stamp
# the body is "fresh". -AllowMissing turns "missing" (no evidence line at all) into exit 0 for a
# game whose review policy, not this gate, requires the line; every other status still fails.
#
# Advisory today, same as scripts/gate-removal-notice-check.ps1 at birth: no gate routes a PR
# to this check yet - it exists so a reviewer or
# dispatcher can run it by hand (or be wired into CI in a follow-up once its exit-code
# semantics have proven out) instead of everyone re-deriving "does this PR's evidence line
# describe its own head" from scratch each time (the comparison must be
# mechanical, never just a reviewer eyeballing it).

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [int]$PRNumber,

    # owner/repo. Defaults to parsing `git remote get-url origin`, same contract as every other
    # gate script here (e.g. scripts/linked-issue-check.ps1's -Repo).
    [string]$Repo,

    # Path to the `gh` executable (or a stand-in for tests). Same contract as every other gate
    # script: defaults to resolving `gh` from PATH; a missing tool is a failure, not a skip.
    [string]$GhPath,

    # Test seams (scripts/tests/verify-evidence-check.tests.ps1): when both are given, no `gh
    # pr view` call happens at all - the check runs purely off a body string and a sha, same
    # "caller supplies it, this script trusts it" split scripts/gate-removal-notice-check.ps1's
    # own -BaseSha/-HeadSha/-Body overrides use.
    [string]$HeadSha,
    [string]$Body,

    # A body with no evidence line at all passes (exit 0) instead of exit 1.
    [switch]$AllowMissing,

    # Repo root, only used to resolve `origin` when -Repo is not given. Defaults to this
    # script's own repo.
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot)
)

$ErrorActionPreference = "Stop"

. "$PSScriptRoot\lib\gh-encoding.ps1"
. "$PSScriptRoot\lib\gh.ps1"
. "$PSScriptRoot\lib\verify-head-evidence.ps1"

try {
    Set-GhOutputEncoding

    $haveAllOverrides = $HeadSha -and $PSBoundParameters.ContainsKey('Body')
    if (-not $haveAllOverrides) {
        $ghExe = Resolve-GhExe -GhPath $GhPath
        $repoSlug = Resolve-Repo -Repo $Repo -StartDir $RepoRoot

        $prevPref = $ErrorActionPreference
        $ErrorActionPreference = "Continue"
        # $LASTEXITCODE reset (see scripts/gate-removal-notice-check.ps1's own comment at
        # its identical call): a non-terminating native-launch failure never touches
        # $LASTEXITCODE, so without this reset a stale exit code from whatever `gh` call ran
        # last could read as success here.
        $global:LASTEXITCODE = $null
        $json = & $ghExe pr view $PRNumber --repo $repoSlug --json headRefOid,body 2>&1
        $code = $LASTEXITCODE
        $ErrorActionPreference = $prevPref
        if ($null -eq $code) {
            throw "gh pr view $PRNumber --repo $repoSlug produced no exit code - the launch itself may have failed (missing/invalid gh path): $($json -join "`n")"
        }
        if ($code -ne 0) {
            throw "gh pr view $PRNumber --repo $repoSlug failed (exit $code): $($json -join "`n")"
        }
        $pr = $json | ConvertFrom-Json
        if (-not $HeadSha) { $HeadSha = $pr.headRefOid }
        if (-not $PSBoundParameters.ContainsKey('Body')) { $Body = $pr.body }
    }

    if (-not $HeadSha) {
        throw "Could not resolve the PR's current head sha for PR #$PRNumber."
    }

    $lineResult = Test-VerifyLineSha -Body ([string]$Body) -ActualHeadSha $HeadSha
    if ($lineResult.Status -eq "malformed") {
        Write-Host "FAIL: '$($lineResult.Line)' is not of the shape 'verify: <tier> <ok>/<total> <sec>s <sha>'." -ForegroundColor Red
        exit 6
    }
    if ($lineResult.Status -eq "stale") {
        Write-Host "FAIL: the verify line's sha '$($lineResult.CitedSha)' is not a prefix (7+ characters) of the PR's current head $HeadSha - the line is stale; rerun verify on the current head." -ForegroundColor Red
        exit 2
    }

    $result = Test-VerifyEvidenceFresh -Body ([string]$Body) -ActualHeadSha $HeadSha
    if ($result.Status -eq "missing" -and $lineResult.Status -eq "fresh") {
        Write-Host "OK: verify line sha '$($lineResult.CitedSha)' matches the PR's current head $HeadSha." -ForegroundColor Green
        exit 0
    }
    if ($result.Status -eq "missing" -and $AllowMissing) {
        Write-Host "OK: the PR body carries no verify evidence line; presence is required by review policy, not by this gate." -ForegroundColor Green
        exit 0
    }

    switch ($result.Status) {
        "fresh" {
            Write-Host "OK: verify-head/tests-head stamp '$($result.CitedSha)' matches the PR's current head $HeadSha, tree was clean." -ForegroundColor Green
            exit 0
        }
        "missing" {
            Write-Host "FAIL: the PR body carries no 'verify-head:' stamp - run scripts/verify.ps1 and quote its printed stamp line verbatim." -ForegroundColor Red
            exit 1
        }
        "stale" {
            Write-Host "FAIL: the PR body's verify-head stamp ('$($result.CitedSha)') does not match the PR's current head ($HeadSha) - the evidence describes a commit that is no longer the head. Rerun scripts/verify.ps1 on the current head and quote the fresh stamp." -ForegroundColor Red
            exit 2
        }
        "dirty" {
            Write-Host "FAIL: the PR body's verify-head stamp matches the current head ($HeadSha), but that run's own dirty flag was '$($result.Dirty)', not 'no' - either the tree was dirty under docs/scripts, or git itself could not tell (never accepted as clean either way). Rerun on a clean tree with a working git." -ForegroundColor Red
            exit 3
        }
        "tests-failed" {
            Write-Host "FAIL: the PR body's tests-head stamp ('$($result.CitedSha)') reports failed tests - fix them and rerun scripts/test-changed.ps1." -ForegroundColor Red
            exit 5
        }
        default {
            throw "Test-VerifyEvidenceFresh returned an unrecognized status: $($result.Status)"
        }
    }
}
catch {
    Write-Host ""
    Write-Host "verify-evidence-check.ps1 failed: $($_.Exception.Message)" -ForegroundColor Red
    exit 4
}
