#Requires -Version 7
# Standalone docs check (plan 3.1, O8): the tree reads without the private tracker.
#
# --- The rule ------------------------------------------------------------------------------------
#
# anwisa moves to a public repository with a fresh history; the old tracker stays private
# (ADR-014). A tracker reference in the tree points a reader at something they cannot open, so a
# rule must be stated where it applies and provenance belongs to commit messages and PR bodies.
# This gate is red on:
#   1. a tracker reference: "#" followed by digits (also inside "repo#N"), or "issues/N", "pull/N"
#      or "milestone/N" ("milestones/N" in API routes) after a non-word character. A full link to
#      the public repository (https://github.com/usov-andrey/anwisa/issues/N, .../pull/N or
#      .../milestone/N) and an HTML character reference ("&" + "#" + digits + ";") are not
#      references;
#   2. a guillemet quote mark (U+00AB or U+00BB) outside docs/decisions/: owner quotes are replaced
#      by the decision they record, and only the decision records may quote.
#
# --- Scope ---------------------------------------------------------------------------------------
#
# `git ls-files` (or -Files, for hermetic tests), minus binary extensions (the same deny-list as
# comment-language-check.ps1), files with a NUL byte, and the archive paths below. Files are
# decoded as UTF-8.
#
# --- Archive and allowlist -----------------------------------------------------------------------
#
# scripts/standalone-docs.json holds two lists, each entry with its reason.
# `archive`: the paths that stay in the private archive repository (plans, metrics and journal
# documents). They are history, not instructions; the cut-over (plan 3.1, O10) does not carry
# them into the public repository, so this gate does not read them.
# `allowlist`: files whose references are data: verbatim copies of consumer repositories,
# recorded PR bodies, the upstream Sortie patches, and tests whose input or output is issue and
# PR references. Their comments and test titles follow the rule even though the gate cannot tell
# them from the data. An entry with `data` (regular expressions) is narrower: only references
# inside a match are data, and every other line of the file is checked as usual. The Sortie
# patches use it, so a provenance comment in a patch is red next to its mocked API routes.
#
# Each entry is an exact file or a directory prefix ending in '/'. An entry that matches no
# tracked file, or (allowlist only) no file with a finding, is an error, so neither list can
# keep a stale row.
#
# --- Usage ---------------------------------------------------------------------------------------
#   ./scripts/standalone-docs-check.ps1                                # gate: exit 1 on a finding
#   ./scripts/standalone-docs-check.ps1 -RepoRoot <path>               # scan a different tree
#   ./scripts/standalone-docs-check.ps1 -RepoRoot <path> -Files a,b    # explicit file list
#                                                                      # (hermetic unit tests)

[CmdletBinding()]
param(
    [string]$RepoRoot,
    [string[]]$Files
)

$ErrorActionPreference = 'Stop'

. "$PSScriptRoot/lib/gate-scan.ps1"

# `pwsh -File ... -Files a,b` passes one string; accept a comma-separated list either way.
if ($Files) { $Files = @($Files | ForEach-Object { $_ -split ',' } | Where-Object { $_ }) }

if (-not $RepoRoot) { $RepoRoot = Split-Path -Parent $PSScriptRoot }
$RepoRoot = (Resolve-Path -LiteralPath $RepoRoot).Path.TrimEnd('\', '/')

$script:ReferencePattern = '(?<!&)#\d+|(?<![\w-])(?:issues|pull|milestones?)/\d+'
$script:PublicLinkPattern = 'https?://github\.com/usov-andrey/anwisa/(?:issues|pull|milestones?)/\d+(?:#[\w-]+)?'
$script:CharacterReferencePattern = '&#\d+;'
$script:QuotePattern = '[\u00AB\u00BB]'
$script:QuoteAllowedPrefix = 'docs/decisions/'
$compiled = [System.Text.RegularExpressions.RegexOptions]::Compiled
$publicLink = [regex]::new($script:PublicLinkPattern, $compiled)
$characterReference = [regex]::new($script:CharacterReferencePattern, $compiled)
$reference = [regex]::new($script:ReferencePattern, $compiled)
# Data replacements can expose a reference by removing its left boundary. This filter
# deliberately includes every possible prefix, even ones the final rules will ignore.
$possibleFinding = [regex]::new('#\d+|(?:issues|pull|milestones?)/\d+|' + $script:QuotePattern,
    ($compiled -bor [System.Text.RegularExpressions.RegexOptions]::IgnoreCase))

$script:BinaryExtensions = @(
    '.png', '.jpg', '.jpeg', '.gif', '.bmp', '.ico', '.webp',
    '.ttf', '.otf', '.woff', '.woff2',
    '.mp3', '.ogg', '.wav'
)

$script:ConfigPath = Join-Path $PSScriptRoot 'standalone-docs.json'
$config = Get-Content -LiteralPath $script:ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
$script:Archive = @($config.archive | ForEach-Object { [pscustomobject]@{ Path = [string]$_.path; Why = [string]$_.why } })
$script:Allowlist = @($config.allowlist | ForEach-Object { [pscustomobject]@{ Path = [string]$_.path; Why = [string]$_.why; Data = @($_.data | Where-Object { $_ }) } })
foreach ($entry in @($script:Archive) + @($script:Allowlist)) {
    if ([string]::IsNullOrWhiteSpace($entry.Path) -or [string]::IsNullOrWhiteSpace($entry.Why)) {
        throw "$($script:ConfigPath): every archive and allowlist entry needs a path and a reason (why)."
    }
}

function Test-PathListed([object[]]$list, [string]$file) {
    foreach ($entry in $list) {
        if ($entry.Path.EndsWith('/')) {
            if ($file.StartsWith($entry.Path, [System.StringComparison]::Ordinal)) { return $entry }
        }
        elseif ($file -ceq $entry.Path) { return $entry }
    }
    return $null
}

function Get-StandaloneDocsCandidates([string]$repoRoot, [string[]]$files) {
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

Write-Host '== Standalone docs check: no tracker references, no quote marks outside decisions ==' -ForegroundColor Cyan

$candidateFiles = @(Get-StandaloneDocsCandidates $RepoRoot $Files)
Write-Host ("Scanning {0} tracked file(s)" -f $candidateFiles.Count)

$violations = New-Object System.Collections.ArrayList
$allowedFiles = New-Object System.Collections.ArrayList
$usedAllow = New-Object System.Collections.Generic.HashSet[string]
$usedArchive = New-Object System.Collections.Generic.HashSet[string]
$scannedCount = 0
$utf8 = [System.Text.UTF8Encoding]::new($false, $false)
$found = [System.Collections.Generic.List[string]]::new()

foreach ($relPath in $candidateFiles) {
    $normalizedRel = ($relPath -replace '\\', '/')
    $ext = [System.IO.Path]::GetExtension($normalizedRel).ToLowerInvariant()
    if ($script:BinaryExtensions -contains $ext) { continue }

    $full = "$RepoRoot/$($normalizedRel.TrimStart('/'))"
    if (-not [System.IO.File]::Exists($full)) { continue }

    $archived = Test-PathListed $script:Archive $normalizedRel
    if ($archived) {
        [void]$usedArchive.Add($archived.Path)
        continue
    }
    $scannedCount++

    $bytes = [System.IO.File]::ReadAllBytes($full)
    if ([Array]::IndexOf($bytes, [byte]0) -ge 0) { continue }
    $text = $utf8.GetString($bytes)
    $quotesAllowed = $normalizedRel.StartsWith($script:QuoteAllowedPrefix, [System.StringComparison]::Ordinal)

    # Most files hold nothing: one whole-text test before the per-line pass.
    if (-not $possibleFinding.IsMatch($text)) { continue }
    $whole = $characterReference.Replace($publicLink.Replace($text, ' '), ' ')
    if ($whole -notmatch $script:ReferencePattern -and ($quotesAllowed -or $text -notmatch $script:QuotePattern)) { continue }

    # An allowlisted file only needs to hold a finding (else its entry is stale), not its lines.
    # An entry with data patterns allows only the references inside their matches.
    $entry = Test-PathListed $script:Allowlist $normalizedRel
    if ($entry) {
        [void]$usedAllow.Add($entry.Path)
        [void]$allowedFiles.Add($normalizedRel)
        if ($entry.Data.Count -eq 0) { continue }
    }

    $lines = $text -split "`r`n|`n|`r"
    for ($i = 0; $i -lt $lines.Length; $i++) {
        $line = $lines[$i]
        if (-not $possibleFinding.IsMatch($line)) { continue }
        if ($entry) {
            foreach ($pattern in $entry.Data) { $line = [regex]::Replace($line, $pattern, ' ') }
        }
        $found.Clear()
        $rest = $characterReference.Replace($publicLink.Replace($line, ' '), ' ')
        foreach ($m in $reference.Matches($rest)) { $found.Add($m.Value) }
        if (-not $quotesAllowed -and $line -match $script:QuotePattern) { $found.Add('quote mark') }
        if ($found.Count -gt 0) {
            $shown = $lines[$i].Trim()
            if ($shown.Length -gt 160) { $shown = $shown.Substring(0, 160) + '...' }
            [void]$violations.Add([pscustomobject]@{ File = $normalizedRel; Line = $i + 1; Found = ($found -join ', '); Text = $shown })
        }
    }
}

Assert-GateScanNonEmpty -Gate 'standalone-docs' -What 'tracked text file(s)' `
    -Candidates $candidateFiles.Count -Scanned $scannedCount `
    -Hint 'git ls-files returned paths that do not resolve, or -RepoRoot points at the wrong tree'

if ($allowedFiles.Count -gt 0) {
    Write-Host ("Allowlisted file(s) with references as data: {0}" -f $allowedFiles.Count) -ForegroundColor DarkGray
    foreach ($entry in $script:Allowlist) {
        if ($usedAllow.Contains($entry.Path)) {
            Write-Host ("  {0} - {1}" -f $entry.Path, $entry.Why) -ForegroundColor DarkGray
        }
    }
}

# Stale rows are checked only on a full tree scan: an explicit -Files list is a partial view.
$stale = @()
if (-not ($Files -and $Files.Count -gt 0)) {
    $stale = @($script:Allowlist | Where-Object { -not $usedAllow.Contains($_.Path) }) +
        @($script:Archive | Where-Object { -not $usedArchive.Contains($_.Path) })
}

$failed = $false
if ($violations.Count -gt 0) {
    $failed = $true
    Write-Host ("Tracker references or quote marks: {0} line(s)" -f $violations.Count) -ForegroundColor Red
    foreach ($v in $violations) {
        Write-Host ("  {0}:{1} [{2}]" -f $v.File, $v.Line, $v.Found) -ForegroundColor Red
        Write-Host ("    {0}" -f $v.Text) -ForegroundColor Red
    }
    Write-Host ''
    Write-Host 'The public tree must read without the private tracker. State the rule where it applies' -ForegroundColor Red
    Write-Host '(provenance goes to the commit message and the PR body), link the public repository with' -ForegroundColor Red
    Write-Host 'a full URL, write examples as "#N", and replace an owner quote with the decision it' -ForegroundColor Red
    Write-Host 'records. Only files whose references are data may join the allowlist of scripts/standalone-docs.json.' -ForegroundColor Red
}
if ($stale.Count -gt 0) {
    $failed = $true
    Write-Host ("Stale list entr(ies), no tracked file (allowlist: no finding) under them: {0}" -f $stale.Count) -ForegroundColor Red
    foreach ($s in $stale) { Write-Host ("  {0}" -f $s.Path) -ForegroundColor Red }
}
if ($failed) { exit 1 }

Write-Host 'ok: no tracker references or quote marks outside the archive and the allowlist' -ForegroundColor Green
exit 0
