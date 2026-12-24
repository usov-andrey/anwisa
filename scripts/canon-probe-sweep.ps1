# Standalone entry point for scripts/lib/canon-probe-sweep.ps1's orphan sweep.
#
# Callable on its own - a manual run after a force-killed canon-gates.tests.ps1 hosting process,
# or a dispatcher tick (docs/roles/dispatcher.md "Each tick" step 2, alongside the old worktree (Historical: tag anwisa-2.x-final.)
# sweep, which by design never touched a detached worktree - see this script's own library file
# for why that was correct and this sweep has to live separately).
#
# Advisory only, like scripts/scratch-sweep.ps1: prints the
# swept/skipped counts and always exits 0 unless a per-record error actually occurred (the old
# worktree sweep's exit-1-on-errors posture) - a sweep that finds nothing to sweep is not
# a verify.ps1 failure, and this script does not belong on the gate-canon list.
#
# Errors are printed here, not left to the library: this script used to rely on
# Invoke-CanonProbeSweep's own Write-Output lines to have already shown each error's text on the
# console - which not only never worked reliably (those lines were part of the function's
# polluted return value, not independent console output - see the library's own header), it also
# meant this script's own summary line printed only a COUNT, with the actual "why" (e.g. `git
# worktree remove --force` failing because a still-running nested verify.ps1 holds a file handle
# open - the exact scenario this sweep exists for) visible nowhere in this script's own
# output. Now printed explicitly, straight from the structured `$result.Errors` array, regardless
# of what the library function did or did not already print to the console itself.
[CmdletBinding()]
param(
    [string]$RepoRoot,
    [string]$TempPath = ([System.IO.Path]::GetTempPath()),
    [int]$MaxAgeSeconds = 300
)

$ErrorActionPreference = "Stop"

. (Join-Path $PSScriptRoot "lib/canon-probe-sweep.ps1")

if (-not $RepoRoot) {
    $RepoRoot = Split-Path $PSScriptRoot -Parent
}
$RepoRoot = (Get-Item -LiteralPath $RepoRoot).FullName

$result = Invoke-CanonProbeSweep -RepoRoot $RepoRoot -TempPath $TempPath -MaxAgeSeconds $MaxAgeSeconds
Write-Host ("[canon-probe-sweep] swept-worktrees={0} swept-logs={1} skipped-young={2} errors={3}" -f `
    $result.SweptWorktrees, $result.SweptLogs, $result.SkippedYoung, $result.Errors.Count) -ForegroundColor DarkCyan

foreach ($err in $result.Errors) {
    Write-Host "[canon-probe-sweep] ERROR $err" -ForegroundColor Red
}

if ($result.Errors.Count -gt 0) { exit 1 }
exit 0
