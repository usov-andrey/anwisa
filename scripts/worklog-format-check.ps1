# Gate: reviews/, proposals/ files this diff adds or changes follow the format skill
# dev-process's session-logs.md documents.
#
# worklogs/ dropped from scope: anwisa never writes worklogs/ files - the practice migrated to the
# shift digest - so this directory was a permanent, structural zero-target case for
# this repo, not an ordinary "this diff doesn't happen to touch it" outcome. reviews/ and
# proposals/ stay: both are still-live practices here (session-logs.md, skill dev-process 5),
# and an empty result for either on any one diff is the ordinary case, not the same defect.
# scripts/worklog.ps1 (the worklogs/ filename generator) and scripts/worklog-existence-check.ps1
# (the worklogs/-only existence half, never wired into any tier) were deleted in the same
# change, not narrowed - neither has any remaining subject once worklogs/ is out of scope.
#
# Failure class: a format that lives only as prose in a file read once at session start is not
# observed afterward, so a session can skip it and nobody notices until a person reads the file.
# A gate observes it instead.
#
# Scope: ADDED and CHANGED files only, never the whole directory. Older files predate the format,
# so a whole-tree check would go red the instant it is switched on and stay red for reasons no
# current diff caused. The same ratchet this repo's other diff-scoped gates (AE009-AE012) use
# applies here too - judge new content, leave old debt alone.
#
# What this checks (session-logs.md, verbatim):
#   - filename is ASCII-only, date-first (reviews/2026-08-07T1430-agent.md style)
#   - no UTF-8 BOM
#   - first line is exactly one of the two formulas ("Review." / "Proposal.")
#   - 8,000-character ceiling - reviews/ only; proposals/** is exempt from this one check
#     (see the ceiling check below for the full reasoning, kept there rather than
#     duplicated here)
#
# Usage (defaults are the real project; the parameters exist for scripts/tests):
#   .\scripts\worklog-format-check.ps1

[CmdletBinding()]
param(
    [string]$Root = "",
    [string[]]$TargetDirs = @("reviews", "proposals")
)

$ErrorActionPreference = "Stop"

function Stop-WithReason([string]$message) {
    Write-Host "   $message" -ForegroundColor Red
    exit 1
}

if ([string]::IsNullOrWhiteSpace($Root)) { $Root = Split-Path -Parent $PSScriptRoot }
$Root = [System.IO.Path]::GetFullPath($Root)

# Windows PowerShell 5.1 captures a native child's stdout through the console's OUTPUT encoding
# (OEM codepage by default), not UTF-8 - without this, a non-ASCII byte in a filename that `git
# status`/`git diff` prints comes back mis-decoded, and the "path" this script then looks for on
# disk never matches the real file (found by direct reproduction while testing this script; same
# fix already applied to `gh` output elsewhere in this repo, e.g. rule-answer-check.ps1's
# Set-GhOutputEncoding).
try {
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
}
catch {
    throw "Could not set [Console]::OutputEncoding to UTF-8 ($($_.Exception.Message)). Without this, git's UTF-8 filenames (non-ASCII review/proposal names) can decode incorrectly on this host."
}

# --- diff base (best effort - a missing base narrows scope to untracked files, not a skip) ----
function Get-BaseRef {
    $ErrorActionPreference = 'Continue'
    Push-Location $Root
    try {
        & git rev-parse --verify --quiet 'origin/main' 2>$null 1>$null
        if ($LASTEXITCODE -eq 0) {
            $mb = & git merge-base origin/main HEAD 2>$null
            if ($LASTEXITCODE -eq 0 -and $mb) { return $mb.Trim() }
        }
        & git rev-parse --verify --quiet 'HEAD~1' 2>$null 1>$null
        if ($LASTEXITCODE -eq 0) { return (& git rev-parse HEAD~1 2>$null).Trim() }
        return $null
    }
    finally { Pop-Location }
}

function Get-ChangedFiles([string]$baseRef) {
    $ErrorActionPreference = 'Continue'
    Push-Location $Root
    try {
        $tracked = @()
        if ($baseRef) { $tracked = @(& git -c core.quotepath=false diff --name-only --diff-filter=d $baseRef 2>$null) }
        # -c core.quotepath=false: without it, git octal-escapes non-ASCII bytes in a filename
        # and wraps the line in double quotes ("worklogs/...\320\260...md") instead of printing
        # the real UTF-8 name - Trim('"') alone leaves the octal escapes in place, the resulting
        # "path" never matches a real file on disk, Test-Path below silently skips it, and the
        # exact filenames this check exists to catch (non-ASCII) become invisible to it (found
        # by direct reproduction while testing this script).
        $status = & git -c core.quotepath=false status --porcelain --untracked-files=all 2>$null
        $untracked = @($status | Where-Object { $_ -match '^\?\? ' } | ForEach-Object { $_.Substring(3) })
        $all = @($tracked) + @($untracked) | Where-Object { $_ } | ForEach-Object { $_.Trim('"') -replace '\\', '/' } | Sort-Object -Unique
        return $all
    }
    finally { Pop-Location }
}

$baseRef = Get-BaseRef
if (-not $baseRef) {
    Write-Host "== worklog format ==" -ForegroundColor Cyan
    Write-Host "   WARN: no diff base found (fresh clone / no history) - falling back to untracked files only." -ForegroundColor Yellow
}
$changed = Get-ChangedFiles $baseRef

$targets = @($changed | Where-Object {
        $rel = $_
        ($TargetDirs | Where-Object { $rel -eq $_ -or $rel.StartsWith("$_/") }).Count -gt 0
    } | Where-Object { $_.EndsWith('.md') })

Write-Host "== worklog format ==" -ForegroundColor Cyan
Write-Host ("  added/changed files under {0}: {1}" -f ($TargetDirs -join ', '), $targets.Count)

if ($targets.Count -eq 0) {
    Write-Host "   ok (no added/changed file under reviews/ or proposals/)" -ForegroundColor Green
    exit 0
}

$allowedFirstLines = @(
    "Review. Not required reading.",
    "Proposal. Not required reading."
)

$problems = New-Object System.Collections.ArrayList

foreach ($rel in $targets) {
    $full = Join-Path $Root $rel
    if (-not (Test-Path -LiteralPath $full)) { continue } # deleted in this diff, nothing to check

    $baseName = Split-Path -Leaf $rel
    if ($baseName -cnotmatch '^[\x21-\x7E]+$') {
        [void]$problems.Add("${rel}: filename is not ASCII-only")
    }
    elseif ($baseName -cnotmatch '^\d{4}-\d{2}-\d{2}') {
        [void]$problems.Add("${rel}: filename must start with a date (YYYY-MM-DD...)")
    }

    $bytes = [System.IO.File]::ReadAllBytes($full)
    if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) {
        [void]$problems.Add("${rel}: has a UTF-8 BOM")
    }

    $text = [System.Text.Encoding]::UTF8.GetString($bytes)
    # Measure the LF-normalized length, not the raw checkout bytes. A CRLF
    # checkout (Windows core.autocrlf=true, or any clone that predates the .gitattributes rule
    # below) adds one extra character per line versus what's stored in git and versus what the
    # first-line/BOM checks above already treat as the content - `git show`/mac read the LF count,
    # this gate used to read the CRLF count, and a file under the ceiling in git could overflow it
    # purely from checkout (one PR's worklog went 7942->8096 chars; another PR's
    # proposals/2026-08-14-roadmap-v2.md was at 7994/8000 on the merge result). Stripping `\r` makes
    # the ceiling check agree with the LF content regardless of how this copy was checked out -
    # this is the primary fix; the `.gitattributes eol=lf` rule for these directories (same issue)
    # is belt-and-suspenders so `git diff`/editors/other tooling see the same line endings too.
    #
    # proposals/** is exempt from the ceiling entirely: drop the size check for proposals/** altogether, leaving it only the
    # filename, BOM and first-line rules. Everything else about proposals/** is still
    # checked, and reviews/ keeps the 8,000 ceiling unchanged - that is where it
    # does its real work, keeping a session log from growing into something nobody reads.
    #
    # Why: proposals/ holds contracts and plans, a different kind of document from a session log.
    # AGENTS.md's Documentation Discipline says proposals/ is never required reading, so its length
    # costs no agent any context budget, and a contract cannot be split to fit a session-log
    # ceiling without losing its meaning.
    $normalizedLength = ($text -replace "`r", "").Length
    if ($normalizedLength -gt 8000 -and -not $rel.StartsWith("proposals/")) {
        [void]$problems.Add("${rel}: $normalizedLength characters, over the 8,000-character ceiling")
    }

    $firstLine = ($text -split "`r?`n", 2)[0]
    if (-not ($allowedFirstLines -contains $firstLine)) {
        $allowedList = ($allowedFirstLines | ForEach-Object { "'$_'" }) -join ' / '
        [void]$problems.Add("${rel}: first line must be exactly one of $allowedList - found: '$firstLine'")
    }
}

if ($problems.Count -gt 0) {
    Stop-WithReason ("worklog format violation(s):`n     " + ($problems -join "`n     "))
}

Write-Host "   ok (all added/changed review/proposal files follow the format)" -ForegroundColor Green
