#Requires -Version 7
# Compatibility entry point for callers of the retired goals gate.
# Goals and KR are suspended: they have no measured source after
# the move to Sortie. Historical contracts live in GOALS.md and docs/process/goals.md;
# a new design is a separate task. Keep the old arguments accepted until callers migrate.
[CmdletBinding()]
param(
    [string]$Path,
    [string]$Repo,
    [string]$GhPath,
    [switch]$SkipMovers,
    [Nullable[datetime]]$NowUtc,
    [int]$DefaultCadenceDays = 2,
    [int]$FreshnessGraceDays = 2,
    [string]$StartDir,
    [switch]$SkipFreshness,
    [switch]$FreshnessOnly
)

if ($MyInvocation.InvocationName -ne '.') {
    Write-Host 'SKIPPED: goals and KR are suspended; a redesign is pending.'
    exit 0
}
