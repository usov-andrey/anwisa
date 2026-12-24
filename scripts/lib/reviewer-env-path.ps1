# Single source of truth for where reviewer.env lives on disk (docs/SECRETS.md: per-user
# LocalApplicationData, never inside the repo). Extracted because
# scripts/reviewer-token-access-check.ps1 and scripts/reviewer-token-access-setup.ps1 both (Historical: tag anwisa-2.x-final.)
# needed the exact same resolution gh-reviewer.ps1 itself uses, and defining it twice is the
# "plumbing copy" scripts/function-duplication-check.ps1 and
# docs/roles/reviewer.md's "Architecture: no plumbing copies" both exist to catch.
#
# Depends on Get-LocalAppDataDir (scripts/lib/platform.ps1) - dot-source that first.
#
# Dot-sourced as: . "$PSScriptRoot\lib\reviewer-env-path.ps1"

# Default path to reviewer.env, or $null if the platform cannot name a LocalApplicationData
# directory. $null rather than a throw: every caller already has its own SKIPPED/failure
# message tailored to what it was about to do (same rationale as Get-LocalAppDataDir itself).
function Get-DefaultReviewerEnvPath {
    $base = Get-LocalAppDataDir
    if (-not $base) { return $null }
    return (Join-Path $base "agent-secrets\reviewer.env")
}
