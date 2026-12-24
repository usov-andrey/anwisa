# Language check (successor of the earlier comment-language gate).
#
# --- The rule ------------------------------------------------------------------------------------
#
# anwisa is written in English: code, comments, output strings, docs, templates, data and test
# inputs (AGENTS.md, "Language"; plan 3.1, O7). This gate is red on any Cyrillic character in any
# tracked text file outside the named allowlist below. The earlier version read only comment tokens
# of selected source files and left string literals and every other file type alone, because owner-facing
# text was Russian then; now nothing in the tree is Russian, so the whole file is the scope
# and the tokenizers are gone.
#
# Input written by consumer repositories in their own language (for example golden-run words in a
# game's PR body) is still parsed: the parsers spell those words with \uXXXX escapes, and the
# fixtures that prove such legacy parsing store their Russian lines as \uXXXX escapes too; the tests
# that unpack them decode the escapes, so the fixtures need no allowlist entry.
#
# --- Scope ---------------------------------------------------------------------------------------
#
# `git ls-files` (or -Files, for hermetic tests), minus binary extensions (the same deny-list as
# mojibake-check.ps1) and minus any file containing a NUL byte. Files are decoded as UTF-8; a
# leading BOM is ignored. Cyrillic is every Unicode Cyrillic block and the Cyrillic letters outside
# them: Cyrillic and Cyrillic Supplement (U+0400-U+052F), Extended-C (U+1C80-U+1C8F), the two
# phonetic modifier letters U+1D2B and U+1D78, Extended-A (U+2DE0-U+2DFF), Extended-B
# (U+A640-U+A69F), the combining titlo halves U+FE2E-U+FE2F and, in the supplementary plane,
# Extended-D (U+1E030-U+1E08F), matched as its UTF-16 surrogate pairs. This source names them only
# by escapes so that the gate does not flag itself.
#
# --- Allowlist -----------------------------------------------------------------------------------
#
# $script:Allowlist names each allowed path (an exact file, or a directory prefix ending in '/')
# with the reason. It is empty: nothing in the tree needs Cyrillic. It may only hold fixtures that
# prove legacy parsing and cannot store escapes, and a protocol string that an older installed
# release still compares, with its follow-up named. Allowlisted files are reported, not hidden.
# An entry that matches no tracked file is an error, so the list cannot keep a stale row.
#
# --- Usage ---------------------------------------------------------------------------------------
#   ./scripts/comment-language-check.ps1                                # gate: exit 1 on Cyrillic
#   ./scripts/comment-language-check.ps1 -RepoRoot <path>               # scan a different tree
#   ./scripts/comment-language-check.ps1 -RepoRoot <path> -Files a,b    # explicit file list
#                                                                       # (hermetic unit tests)

[CmdletBinding()]
param(
    [string]$RepoRoot,
    [string[]]$Files
)

$ErrorActionPreference = 'Stop'

. "$PSScriptRoot/lib/gate-scan.ps1"
. "$PSScriptRoot/lib/cyrillic.ps1"

if (-not $RepoRoot) { $RepoRoot = Split-Path -Parent $PSScriptRoot }
$RepoRoot = (Resolve-Path -LiteralPath $RepoRoot).Path.TrimEnd('\', '/')

$script:BinaryExtensions = @(
    '.png', '.jpg', '.jpeg', '.gif', '.bmp', '.ico', '.webp',
    '.ttf', '.otf', '.woff', '.woff2',
    '.mp3', '.ogg', '.wav'
)

$script:Allowlist = @()

function Test-IsAllowlisted([string]$file) {
    foreach ($entry in $script:Allowlist) {
        if ($entry.Path.EndsWith('/')) {
            if ($file.StartsWith($entry.Path, [System.StringComparison]::Ordinal)) { return $entry }
        }
        elseif ($file -ceq $entry.Path) { return $entry }
    }
    return $null
}

function Get-CandidateFiles([string]$repoRoot, [string[]]$files) {
    if ($files -and $files.Count -gt 0) { return @($files) }

    Push-Location $repoRoot
    try {
        $raw = & git -c core.quotepath=off ls-files
        if ($LASTEXITCODE -ne 0) {
            throw "git ls-files failed (exit $LASTEXITCODE) in $repoRoot - without the tracked-file list this gate would be guessing."
        }
        return @($raw | Where-Object { $_ -and $_.Trim().Length -gt 0 })
    }
    finally { Pop-Location }
}

# --- Entry point ---------------------------------------------------------------------------

Write-Host '== Language check: no Cyrillic in tracked files ==' -ForegroundColor Cyan

$candidateFiles = @(Get-CandidateFiles $RepoRoot $Files)
Write-Host ("Scanning {0} tracked file(s)" -f $candidateFiles.Count)

$violations = New-Object System.Collections.ArrayList
$allowedFiles = New-Object System.Collections.ArrayList
$usedEntries = New-Object System.Collections.Generic.HashSet[string]
$scannedCount = 0
$utf8 = [System.Text.UTF8Encoding]::new($false, $false)

foreach ($relPath in $candidateFiles) {
    $normalizedRel = ($relPath -replace '\\', '/')
    $ext = [System.IO.Path]::GetExtension($normalizedRel).ToLowerInvariant()
    if ($script:BinaryExtensions -contains $ext) { continue }

    $full = Join-Path $RepoRoot $normalizedRel
    if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { continue }
    $scannedCount++

    $bytes = [System.IO.File]::ReadAllBytes($full)
    if ([Array]::IndexOf($bytes, [byte]0) -ge 0) { continue }
    $text = $utf8.GetString($bytes)
    if ($text -notmatch $script:CyrillicPattern) { continue }

    $entry = Test-IsAllowlisted $normalizedRel
    if ($entry) {
        [void]$usedEntries.Add($entry.Path)
        [void]$allowedFiles.Add($normalizedRel)
        continue
    }

    $lines = $text -split "`r`n|`n|`r"
    for ($i = 0; $i -lt $lines.Length; $i++) {
        if ($lines[$i] -match $script:CyrillicPattern) {
            $shown = $lines[$i].Trim()
            if ($shown.Length -gt 160) { $shown = $shown.Substring(0, 160) + '...' }
            [void]$violations.Add([pscustomobject]@{ File = $normalizedRel; Line = $i + 1; Text = $shown })
        }
    }
}

Assert-GateScanNonEmpty -Gate 'comment-language' -What 'tracked text file(s)' `
    -Candidates $candidateFiles.Count -Scanned $scannedCount `
    -Hint 'git ls-files returned paths that do not resolve, or -RepoRoot points at the wrong tree'

if ($allowedFiles.Count -gt 0) {
    Write-Host ("Allowlisted file(s) with Cyrillic: {0}" -f $allowedFiles.Count) -ForegroundColor DarkGray
    foreach ($entry in $script:Allowlist) {
        if ($usedEntries.Contains($entry.Path)) {
            Write-Host ("  {0} - {1}" -f $entry.Path, $entry.Why) -ForegroundColor DarkGray
        }
    }
}

# A stale allowlist row is checked only on a full tree scan: an explicit -Files list is a
# partial view by design.
$stale = @()
if (-not ($Files -and $Files.Count -gt 0)) {
    $stale = @($script:Allowlist | Where-Object { -not $usedEntries.Contains($_.Path) })
}

$failed = $false
if ($violations.Count -gt 0) {
    $failed = $true
    Write-Host ("Cyrillic text in tracked files: {0} line(s)" -f $violations.Count) -ForegroundColor Red
    foreach ($v in $violations) {
        Write-Host ("  {0}:{1}" -f $v.File, $v.Line) -ForegroundColor Red
        Write-Host ("    {0}" -f $v.Text) -ForegroundColor Red
    }
    Write-Host ''
    Write-Host 'anwisa is English (AGENTS.md, "Language"). Translate the text. A parser of' -ForegroundColor Red
    Write-Host 'consumer-written Russian input spells the words with \uXXXX escapes; only fixtures that' -ForegroundColor Red
    Write-Host 'prove such legacy parsing may be added to $script:Allowlist in this script.' -ForegroundColor Red
}
if ($stale.Count -gt 0) {
    $failed = $true
    Write-Host ("Stale allowlist entr(ies), no tracked file with Cyrillic under them: {0}" -f $stale.Count) -ForegroundColor Red
    foreach ($s in $stale) { Write-Host ("  {0}" -f $s.Path) -ForegroundColor Red }
}
if ($failed) { exit 1 }

Write-Host 'ok: no Cyrillic text in tracked files outside the allowlist' -ForegroundColor Green
exit 0
