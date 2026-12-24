# Head-evidence stamp for scripts/verify.ps1's own run.
#
# Three PRs in one day reported a green local
# `verify.ps1 -OnlyLightGates` while CI on the PR's actual head was red on the platform-name
# canon gate (scripts/lib/canon-gates.ps1's `Get-CanonForbiddenTermProblems`). The gate itself scans
# every TRACKED file under docs/scripts, not a diff, so the same head cannot legitimately
# disagree between a local run and CI - the divergence was procedural: a worker ran the
# gates, then edited a file (or had one still untracked), then quoted an OLD green run in
# the PR instead of a fresh one. Nothing in the old output tied the "gates are green" claim
# to a specific commit, so a reviewer or dispatcher had no way to tell a fresh run from a
# stale one without re-running it themselves.
#
# The fix follows the same shape scripts/lib/review-verdict.ps1 already uses for the
# analogous "does this verdict still describe the current head" problem
# (`rfg-review-head:`): stamp the commit (and the tree's cleanliness) INTO the
# run's own output, in a fixed, greppable shape, and require the PR body to carry that exact
# line verbatim. A body that cites a different sha than the PR's actual head is,
# mechanically, stale evidence - no judgment call needed (AC-2).
#
# Dot-sourced: . "$PSScriptRoot/lib/verify-head-evidence.ps1"

$script:VerifyHeadStampPrefix = 'verify-head:'

# `dirty` is a three-way ValidateSet ("yes"/"no"/"unknown"), not a bool: scripts/verify.ps1
# itself falls back to "unknown" when `git` cannot answer (see that file's own comment at the
# call site) - collapsing that into a bool would silently read "unknown" as either "clean" or
# "dirty", both of which are false claims the stamp exists to avoid making.
$script:VerifyHeadStampPattern = '(?m)^verify-head:\s*(?<sha>\S+)\s+dirty=(?<dirty>yes|no|unknown)\s*$'

function Get-VerifyHeadStampPrefix { return $script:VerifyHeadStampPrefix }

# The one place that computes what the stamp SAYS (as opposed to New-VerifyHeadStamp, which
# only formats an already-known sha/dirty pair). Shared by scripts/verify.ps1 and
# scripts/tests/run-tests.ps1 -OnlyFiles (neighbor case 2: a targeted run quoted
# as evidence in a PR body carried no stamp of its own to be stale against) so both callers
# agree on the exact git invocations and the exact "unreadable answer must never print as a
# clean one" fallback - a divergence here would let the two print different answers for the
# same head, defeating the whole point of a stamp. `git` failing (not installed, not a repo -
# the same "missing tool" shape scripts/verify.ps1's header already treats as failure) falls
# back to "unknown" sha/dirty rather than a fabricated answer. Dirty is scoped to docs/scripts
# only, matching Get-CanonForbiddenTermProblems' own scan surface (scripts/lib/canon-gates.ps1)
# - a change elsewhere in the tree is real but not what the platform-name gate's own verdict
# could disagree with CI about. Plain `git status --porcelain` (no `-uno`) so a new, not-yet-
# `git add`-ed file under docs/scripts also counts as dirty - "neighbor case 1" (the gate's
# $Tracked scan would miss that same file, so this warning is the only signal anything is off).
# -RepoRoot: `git rev-parse HEAD` and
# `git status --porcelain -- docs scripts` both depend on the process's CURRENT DIRECTORY -
# `docs`/`scripts` are relative pathspecs, so run from anywhere else they match nothing and
# git silently exits 0 with an empty status, i.e. "clean". scripts/verify.ps1 happened to be
# safe because it already does `Push-Location $root` before ever calling this function, but
# that was accidental protection this function's own signature did nothing to require -
# scripts/tests/run-tests.ps1's call site had no such Push-Location, so a worker running
# `run-tests.ps1 -OnlyFiles ...` from `scripts/tests` (or any other subdirectory) got a
# false `dirty=no` stamp on a genuinely dirty tree - exactly the "unreadable/wrong answer
# printed as a clean one" failure mode this whole mechanism exists to prevent. Mandatory, not
# defaulted to `$PWD` or a re-derived `git rev-parse --show-toplevel`: a silent fallback here
# would just move the same cwd-dependent bug one level down - every caller must say explicitly
# which root it means. `git -C <root>` runs both commands as if invoked from that directory,
# regardless of the process's actual cwd.
function Get-CurrentVerifyHeadEvidence {
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot
    )
    $result = [pscustomobject]@{ Sha = "unknown"; Dirty = "unknown" }
    try {
        # No pipe to a downstream cmdlet on this same line (e.g. `| Select-Object -First 1`) -
        # empirically (2026-09-25) that clears $LASTEXITCODE back to $null even though `git`
        # itself exited 0, which would make every real head sha read back as "unknown". A bare
        # assignment from the native command's own output preserves it.
        $headShaLines = @(git -C $RepoRoot rev-parse HEAD 2>$null)
        if ($LASTEXITCODE -eq 0 -and $headShaLines.Count -gt 0) {
            $result.Sha = ([string]$headShaLines[0]).Trim()
        }
        $dirtyPaths = @(git -C $RepoRoot status --porcelain -- docs scripts 2>$null)
        if ($LASTEXITCODE -eq 0) {
            $result.Dirty = if ($dirtyPaths.Count -gt 0) { "yes" } else { "no" }
        }
    }
    catch {
        # Left at the "unknown"/"unknown" default set above - never treated as a hard failure
        # of the caller's own run (git itself not being usable is caught by every OTHER gate
        # first in scripts/verify.ps1's case).
    }
    return $result
}

# The exact line scripts/verify.ps1 prints, and the exact line a PR body must quote verbatim
# for AC-2's mechanical check (scripts/verify-evidence-check.ps1) to accept it.
function New-VerifyHeadStamp {
    param(
        [Parameter(Mandatory = $true)][string]$Sha,
        [Parameter(Mandatory = $true)][ValidateSet("yes", "no", "unknown")][string]$Dirty
    )
    return "{0} {1} dirty={2}" -f $script:VerifyHeadStampPrefix, $Sha, $Dirty
}

# Reads the stamp back out of a PR (or issue comment) body. `-Last` semantics (via
# [regex]::Matches, keeping the LAST match) rather than the first: a worker who reruns
# verify.ps1 and pastes a second, fresher stamp into the same body is describing "this is now
# the current evidence" - the same "append, never overwrite" shape
# scripts/lib/claim-holder.ps1's session stamp already uses, read back the same way
# scripts/lib/review-verdict.ps1's `rfg-review-head:` stamp is (first-match there only because
# a review body legitimately carries at most one). Returns $null when no stamp is present at
# all - AC-2's "missing" status below, NOT "neighbor case 2" (that label names a
# different gap: run-tests.ps1 -OnlyFiles printing no stamp of its own - see
# scripts/tests/run-tests.ps1's own header).
function Get-VerifyHeadStamp {
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Body
    )
    if ([string]::IsNullOrWhiteSpace($Body)) { return $null }
    $found = [regex]::Matches($Body, $script:VerifyHeadStampPattern)
    if ($found.Count -eq 0) { return $null }
    $last = $found[$found.Count - 1]
    return [pscustomobject]@{
        Sha   = $last.Groups['sha'].Value
        Dirty = $last.Groups['dirty'].Value
    }
}

# The stamp scripts/test-changed.ps1 prints, `tests-head <sha> passed N failed M`
# or `tests-head <sha> no-mapped-tests`. The last one in a body wins, as with verify-head.
$script:TestsHeadStampPattern = '(?m)^tests-head\s+(?<sha>\S+)\s+(?:passed\s+(?<passed>\d+)\s+failed\s+(?<failed>\d+)|(?<none>no-mapped-tests))\s*$'

function New-TestsHeadStamp {
    param(
        [Parameter(Mandatory = $true)][string]$Sha,
        [int]$Passed = 0,
        [int]$Failed = 0,
        [switch]$NoMappedTests
    )
    if ($NoMappedTests) { return "tests-head $Sha no-mapped-tests" }
    return "tests-head $Sha passed $Passed failed $Failed"
}

function Get-TestsHeadStamp {
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Body
    )
    if ([string]::IsNullOrWhiteSpace($Body)) { return $null }
    $found = [regex]::Matches($Body, $script:TestsHeadStampPattern)
    if ($found.Count -eq 0) { return $null }
    $last = $found[$found.Count - 1]
    return [pscustomobject]@{
        Sha    = $last.Groups['sha'].Value
        Failed = if ($last.Groups['failed'].Success) { [int]$last.Groups['failed'].Value } else { 0 }
    }
}

# ADR-012 (moved up from a game repository's copy scripts/verify-line-sha-check.ps1): a
# game's own verify report prints `verify: <fast|slow|full> <ok>/<total> <sec>s <sha>`; the sha
# there is matched as a prefix of the head, at least 7 characters. Status: "none" (no such
# line), "fresh", "stale" (a sha that is not a prefix of the head, or shorter than 7) or
# "malformed" (a `verify: <tier>` line not of that shape). Any bad line makes the whole body bad.
$script:VerifyLinePattern = '^\s*verify:\s+(?:fast|slow|full)\s+\d+/\d+\s+\d+s\s+(?<sha>[0-9a-fA-F]+)\s*$'

function Test-VerifyLineSha {
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Body,
        [Parameter(Mandatory = $true)][string]$ActualHeadSha
    )
    $lines = @(($Body -split "`r?`n") | Where-Object { $_ -match '^\s*verify:\s+(fast|slow|full)\b' })
    if ($lines.Count -eq 0) {
        return [pscustomobject]@{ Status = "none"; CitedSha = $null; Line = $null }
    }
    $head = $ActualHeadSha.Trim().ToLowerInvariant()
    $status = "fresh"
    $cited = $null
    $badLine = $null
    foreach ($line in $lines) {
        if ($line -notmatch $script:VerifyLinePattern) {
            $status = "malformed"; $badLine = $line.Trim(); break
        }
        $sha = $Matches['sha'].ToLowerInvariant()
        if ($sha.Length -lt 7 -or -not $head.StartsWith($sha)) {
            $status = "stale"; $cited = $sha; $badLine = $line.Trim(); break
        }
        $cited = $sha
    }
    return [pscustomobject]@{ Status = $status; CitedSha = $cited; Line = $badLine }
}

# AC-3: an explicit warning, not silence, when the run itself was against a dirty tree under
# docs/ or scripts/ - a green run that does not describe what will actually be committed.
# Only "yes" warns; "unknown" (git itself could not answer) and "no" print nothing here -
# "unknown" is a rarer, separate failure mode (git missing/unusable), already covered by this
# file's own "a missing tool is a failure, not a skip" rule elsewhere in verify.ps1, not a
# silent dirty tree this function exists to surface.
function Get-VerifyHeadDirtyWarningLines {
    param(
        [Parameter(Mandatory = $true)][ValidateSet("yes", "no", "unknown")][string]$Dirty
    )
    if ($Dirty -ne "yes") { return @() }
    return @(
        "[verify-head] WARNING: dirty tree under docs/ or scripts/ (modified or not-yet-tracked files) - this run does not describe what will actually be committed.",
        "   Commit or stash first, then rerun verify.ps1 on a clean tree before quoting its output in a PR."
    )
}

# AC-2/AC-4's mechanical check, pure and testable without any `gh` call: does $Body's OWN
# quoted verify-head stamp still describe $ActualHeadSha (the PR's real current head, read by
# the caller from `gh pr view ... --json headRefOid` or equivalent)?
#
#   - "missing": no stamp in the body at all.
#   - "stale": a stamp is present but its sha does not match the actual head - exactly the
#     shape seen on three real PRs (a rerun quoted, then the tree changed, then the PR was opened
#     or updated without a fresh run) - AC-4's own scenario.
#   - "dirty": the sha matches, but the run itself was stamped dirty=yes OR dirty=unknown -
#     "unknown" means git itself could not answer whether the tree was clean, which is not
#     proof of a clean run either (review finding 1 on this PR: an unreadable answer must never
#     print as a clean one, same rule scripts/verify.ps1:180 already states for the printer
#     side - this check enforces it fail-closed on the reader side too). Both sub-cases reach
#     this same status/exit code; a caller that needs to tell them apart reads `.Dirty` itself.
#   - "fresh": sha matches and the run was stamped dirty=no - the only status this check
#     accepts as genuine evidence of a green run at the current head.
function Test-VerifyEvidenceFresh {
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Body,
        [Parameter(Mandatory = $true)][string]$ActualHeadSha
    )
    $stamp = Get-VerifyHeadStamp -Body $Body
    if ($null -eq $stamp) {
        # A worker session runs no verify; its local evidence is the tests-head stamp.
        $testsStamp = Get-TestsHeadStamp -Body $Body
        if ($null -eq $testsStamp) {
            return [pscustomobject]@{ Status = "missing"; CitedSha = $null; Dirty = $null }
        }
        if (-not [string]::Equals($testsStamp.Sha, $ActualHeadSha, [System.StringComparison]::OrdinalIgnoreCase)) {
            return [pscustomobject]@{ Status = "stale"; CitedSha = $testsStamp.Sha; Dirty = $null }
        }
        if ($testsStamp.Failed -gt 0) {
            return [pscustomobject]@{ Status = "tests-failed"; CitedSha = $testsStamp.Sha; Dirty = $null }
        }
        return [pscustomobject]@{ Status = "fresh"; CitedSha = $testsStamp.Sha; Dirty = "no" }
    }
    if (-not [string]::Equals($stamp.Sha, $ActualHeadSha, [System.StringComparison]::OrdinalIgnoreCase)) {
        return [pscustomobject]@{ Status = "stale"; CitedSha = $stamp.Sha; Dirty = $stamp.Dirty }
    }
    if ($stamp.Dirty -ne "no") {
        return [pscustomobject]@{ Status = "dirty"; CitedSha = $stamp.Sha; Dirty = $stamp.Dirty }
    }
    return [pscustomobject]@{ Status = "fresh"; CitedSha = $stamp.Sha; Dirty = $stamp.Dirty }
}
