# Fails if any extensionless stand-in under scripts/tests/helpers/ is not mode 100755 in the
# git index.
#
# WHY THIS EXISTS. Two stand-ins - scripts/tests/helpers/fake-gh-blocked-triage
# and a second committed fake-gh stand-in (since deleted) - were
# committed as mode 100644 while every one of their ~20 siblings is 100755. Content was fine
# (`#!/bin/sh`, LF line endings); the missing execute bit alone made the Linux kernel refuse to
# run them, and the resulting error - "No such file or directory" for a file that plainly
# exists - is not a message anyone would read as "chmod +x this". On Windows the extensionless
# file is never executed at all (the .cmd twin is), so `core.fileMode` differences and a mode
# committed by whichever tool staged the file are both structurally invisible on the only
# platform this project develops on day to day. Local `verify.ps1` was green throughout; the
# defect only showed up as CI on the Linux self-hosted runner going red on every PR for two
# days before anyone connected the two facts. This gate makes the mode itself
# machine-checkable so the same mistake cannot recur unnoticed, on the same platform that ran
# it before.
#
# WHAT COUNTS AS A STAND-IN. Every FILE (git ls-files -s never lists directories) directly
# under scripts/tests/helpers/ whose base name contains no "." - the same shape
# test-shim-selection-check.ps1 already treats specially: `<name>.ps1` carries
# the behaviour, `<name>.cmd` is the Windows launcher, and the bare `<name>` is the POSIX
# launcher a Linux/macOS shell execs directly, so it is the only one of the three for which a
# missing execute bit is a runtime break rather than an inert file. Nested paths match the
# same rule - the base name is what is checked, not the path depth. (The example this comment
# used to give, scripts/tests/helpers/fake-git-broad-fetch-fail/git, was deleted with the rest
# of the merge-pr.ps1 machinery; the rule is unchanged.)
#
# WHAT THIS DOES NOT DO: it does not check file CONTENT (shebang, line endings - unrelated
# failure modes with no evidence of recurring), and it does not touch the VPS shell scripts (a side
# finding of the same investigation: those are invoked as `bash -s < file.sh` / `bash file.sh` per
# the VPS runbook, so their mode is inert; they now live in the private ops repository).
# A gate that also flagged inert files would train its own reader to stop trusting it (skill
# dev-process 1.4's own reasoning, echoed in every sibling gate's header).
#
# MECHANISM: reads `git ls-files -s` (the INDEX's mode, not the filesystem's - the failure mode
# here is specifically what got COMMITTED, and reading the working tree would not reproduce it
# reliably cross-platform, since Windows checkouts do not preserve a POSIX x bit at all). Exit
# codes: 0 - every stand-in is 100755 (or nothing to check is present, per skill
# dev-process 1.4 - see the "no files" branch below, which is a THROW not a skip: a
# helpers/ directory absent from a normal checkout is a broken checkout, not a clean repo).
# 1 - at least one stand-in is not 100755, each printed with its actual mode and the fix
# command (`git update-index --chmod=+x <path>`).

[CmdletBinding()]
param(
    [string]$RepoRoot,

    # Path to `git`, or a stand-in for tests. Same seam shape as every sibling gate's -GhPath/
    # -RepoRoot seams (e.g. blocked-triage-check.ps1's -GhPath) - production leaves this unset (Historical: tag anwisa-2.x-final.)
    # and resolves `git` off PATH.
    [string]$GitPath
)

$ErrorActionPreference = 'Stop'

if (-not $RepoRoot) { $RepoRoot = Split-Path -Parent $PSScriptRoot }
$helpersRel = "scripts/tests/helpers"
$helpersDir = Join-Path $RepoRoot $helpersRel

Write-Host "== Execute bit check for scripts/tests/helpers stand-ins ==" -ForegroundColor Cyan

if (-not (Test-Path -LiteralPath $helpersDir)) {
    throw "$helpersRel not found under $RepoRoot - nothing to check, and silence here would be a false green (skill dev-process 1.4)."
}

function Resolve-GitExe {
    if ($GitPath) { return $GitPath }
    $cmd = Get-Command git -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { return $cmd.Source }
    throw "'git' not found on PATH"
}

$gitExe = Resolve-GitExe

Push-Location $RepoRoot
try {
    # -z: NUL-delimited, immune to any path containing whitespace or a newline - defensive only,
    # every path under helpers/ today is plain ASCII with no spaces.
    #
    # Reset $LASTEXITCODE first and treat a still-null read as an explicit
    # failure - a non-terminating native-launch failure never sets $LASTEXITCODE, so without
    # the reset $exitCode below would silently pick up whatever exit code the previous git
    # call left behind (typically a stale 0), turning a real failure into an unnoticed
    # success instead of the loud one below.
    $global:LASTEXITCODE = $null
    try {
        $raw = & $gitExe ls-files -s -z -- $helpersRel 2>&1
    }
    catch {
        throw "'$gitExe' raised a terminating error before returning an exit code: $($_.Exception.Message)"
    }
    $exitCode = $LASTEXITCODE
    if ($null -eq $exitCode) {
        throw "'$gitExe' produced no exit code - the launch itself likely failed, not git running and returning an error: $raw"
    }
    if ($exitCode -ne 0) {
        throw "git ls-files -s -- $helpersRel failed (exit $exitCode): $raw"
    }
}
finally {
    Pop-Location
}

$rawText = ($raw -join "`n")
$entries = @($rawText -split "`0" | Where-Object { $_ -ne "" })

if ($entries.Count -eq 0) {
    throw "git ls-files -s -- $helpersRel returned no tracked files - $helpersRel exists on disk but nothing is tracked, which means the check is looking at the wrong thing."
}

$violations = New-Object System.Collections.Generic.List[object]
$checked = 0
foreach ($entry in $entries) {
    # Format: "<mode> <sha> <stage>\t<path>"
    if ($entry -notmatch '^(?<mode>\d{6})\s+\S+\s+\d\t(?<path>.+)$') {
        throw "unrecognized 'git ls-files -s' line: '$entry'"
    }
    $mode = $Matches['mode']
    $path = $Matches['path']
    $baseName = Split-Path -Leaf $path

    # Extensionless only - see header's "WHAT COUNTS AS A STAND-IN".
    if ($baseName.Contains('.')) { continue }

    $checked++
    if ($mode -ne '100755') {
        $violations.Add([pscustomobject]@{ Path = $path; Mode = $mode })
    }
}

if ($checked -eq 0) {
    throw "no extensionless stand-in found under $helpersRel - the gate has nothing to check, which is a failure, not a pass (skill dev-process 1.4)."
}

Write-Host "Checked $checked extensionless stand-in(s) under $helpersRel"

if ($violations.Count -eq 0) {
    Write-Host "ok: every stand-in is mode 100755 in the index" -ForegroundColor Green
    exit 0
}

Write-Host ""
Write-Host "Stand-in(s) missing the execute bit in the git index: $($violations.Count)" -ForegroundColor Red
foreach ($v in $violations) {
    Write-Host ("  {0}  (mode {1}, expected 100755)" -f $v.Path, $v.Mode) -ForegroundColor Red
}
Write-Host ""
Write-Host "A POSIX launcher without the execute bit runs fine on Windows (the .cmd twin is used" -ForegroundColor Yellow
Write-Host "there) and fails on Linux/macOS with a misleading 'No such file or directory'." -ForegroundColor Yellow
Write-Host "Fix:" -ForegroundColor Yellow
foreach ($v in $violations) {
    Write-Host ("  git update-index --chmod=+x $($v.Path)") -ForegroundColor Yellow
}
exit 1
