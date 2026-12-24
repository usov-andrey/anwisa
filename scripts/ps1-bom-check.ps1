#Requires -Version 7
# PS1 BOM / Non-ASCII String Literal Check: the historical coding-standards
# "PowerShell .ps1 Scripts" pitfall - "save with UTF-8 BOM if non-ASCII, else plain English" - was prose held
# together only by an agent's attention. Caught the naive/live trap twice in one day:
# a Cyrillic `throw` string added to a BOM-less scripts/detached-push.ps1 made Windows
# PowerShell 5.1 fail to parse the file AT ALL (not degrade - vanish), and a test helper's
# `Set-Content -Encoding UTF8` silently stripped a BOM back off on macOS. This gate turns that
# prose rule into a machine question, gate-canon.md Rule 1 - a new gate, built once, not patched
# 5.1-encoding-quirk by 5.1-encoding-quirk (docs/process/gate-canon.md).
#
# --- Why "non-ASCII inside a STRING LITERAL", not "non-ASCII anywhere in a BOM-less file" -----
#
# The naive rule is too wide: today 15 tracked .ps1 files have no BOM, and almost all of them
# are harmless. Windows PowerShell 5.1 reads a BOM-less .ps1 as the system ANSI code page
# (commonly cp1252). Part of the UTF-8 byte sequence for Cyrillic and several typographic
# punctuation characters decodes, under cp1252, into one of the "smart quote" characters
# (U+2018/2019/201C/201D - the last UTF-8 byte in that range is 0x91-0x94). PowerShell treats
# those exact characters as valid string delimiters, same as `'`/`"`. Land one of those bytes
# INSIDE a string literal and the misdecoded smart quote closes (or opens) a string PowerShell's
# tokenizer wasn't expecting - the file stops parsing. Land the identical byte inside a comment
# and nothing breaks: a comment token ends at end-of-line, not at a quote character. The
# original measurement (`[System.Management.Automation.Language.Parser]::ParseFile`, `String*`
# tokens) found exactly six of the fifteen BOM-less files carrying non-ASCII inside a string
# token; this gate reproduces that same measurement as a standing check, not a one-off count.
#
# --- Detection: the engine's own tokenizer, not a regex --------------------------------------
#
# "Inside a string literal or not" is not decidable by scanning raw text with a regex (a `#`
# earlier on the same line, a here-string, an interpolated `$(...)` sub-expression all change
# the answer without changing what a naive pattern sees). `Parser::ParseFile` is asked instead,
# exactly like the original measurement: every returned token that `-is
# [System.Management.Automation.Language.StringToken]` (covers all four string kinds -
# StringLiteral, StringExpandable, HereStringLiteral, HereStringExpandable, confirmed by direct
# inspection of the token stream: all four are represented by StringLiteralToken/
# StringExpandableToken with the matching Kind, both derive from StringToken) is checked for a
# character outside \x00-\x7F anywhere in its raw `.Text` (the full token span, opening
# delimiter through closing delimiter, including any interpolated sub-expression source) - not
# just the token's decoded `.Value`, because the delimiter itself is exactly what the corruption
# mechanism above misplaces, and the raw span is what a real corrupted read would have
# encountered byte-for-byte.
#
# --- Why THIS gate script requires pwsh 7 (gate-canon.md Rule 1) - not just "because canon says so"
#
# `Parser::ParseFile` has to read the SCANNED file's true content correctly to tell whether a
# character inside a string token is genuinely non-ASCII - it needs the same UTF-8 interpretation
# the file's author intended, independent of whatever a real Windows PowerShell 5.1 host would
# have misread it as (that misreading is the BUG being detected, not a lens to detect it
# through). Verified directly: pwsh 7.6.4's `Parser::ParseFile` reads a BOM-less UTF-8 file
# (scripts/architecture-eval/rules.ps1, no BOM) and returns the literal `§` character intact
# inside its StringExpandable token text - the correct interpretation. This script's own first
# line self-enforces that requirement (Windows PowerShell 5.1 refuses to run a script starting
# with `#Requires -Version 7` at all - proof, not just an assertion, same mechanism
# pwsh7-requires-check.ps1 established). Because $PSVersionTable there is >= 7 unconditionally,
# `verify.ps1`'s own step for this gate resolves and invokes `pwsh` explicitly (Resolve-Pwsh7
# below, this file's own version) rather than reusing whatever engine is currently running
# verify.ps1 itself - `verify.ps1` is NOT edited to require pwsh 7 for its own invocation, only
# THIS step is pinned to it, same boundary pwsh7-requires-check.ps1 keeps around its own gate.
#
# --- Files without a BOM are the only candidates - files WITH a BOM are out of scope on purpose
#
# A BOM disambiguates the encoding for Windows PowerShell 5.1 too - the corruption mechanism
# above cannot happen once a BOM is present, regardless of what the string literals contain.
# "Do Not Change: files with a BOM - their encoding is a conscious choice (Cyrillic in console
# strings)" - this gate must never flag one.
#
# --- Scope -------------------------------------------------------------------------------------
#
# `git ls-files -- '*.ps1'` - repo-wide (every `.ps1` file, not just scripts/**). A future
# `.ps1` file anywhere in the tree is covered automatically.
#
# --- Usage ---------------------------------------------------------------------------------
#   .\scripts\ps1-bom-check.ps1                                  # gate: exit 1 on any
#                                                                 # violation
#   .\scripts\ps1-bom-check.ps1 -RepoRoot <path>                 # scan a different tree
#   .\scripts\ps1-bom-check.ps1 -RepoRoot <path> -Files a.ps1,b.ps1  # explicit file list instead
#                                                                 # of `git ls-files` - hermetic
#                                                                 # unit testing without a real
#                                                                 # git repo in the fixture

[CmdletBinding()]
param(
    [string]$RepoRoot,
    [string[]]$Files
)

$ErrorActionPreference = 'Stop'

. "$PSScriptRoot/lib/gate-scan.ps1"

if (-not $RepoRoot) { $RepoRoot = Split-Path -Parent $PSScriptRoot }
$RepoRoot = (Resolve-Path -LiteralPath $RepoRoot).Path.TrimEnd('\', '/')

function Get-CandidateFiles([string]$repoRoot, [string[]]$files) {
    if ($files -and $files.Count -gt 0) { return @($files) }

    Push-Location $repoRoot
    try {
        $raw = & git ls-files -- '*.ps1'
        if ($LASTEXITCODE -ne 0) {
            throw "git ls-files failed (exit $LASTEXITCODE) in $repoRoot - without the tracked-file list this gate would be guessing."
        }
        return @($raw | Where-Object { $_ -and $_.Trim().Length -gt 0 })
    }
    finally { Pop-Location }
}

# Returns one entry per String* token (see header comment) whose raw Text contains a character
# outside \x00-\x7F. $errors from ParseFile are not treated as fatal here: a syntactically
# unusual but lexically tokenizable file still yields a token stream worth scanning, and a
# script this gate does not own (the caller’s syntax checks are the syntax gates) has no business
# demanding the target file be syntactically perfect first.
function Find-NonAsciiStringTokens([string]$fullPath) {
    $tokens = $null
    $errors = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($fullPath, [ref]$tokens, [ref]$errors)

    $hits = New-Object System.Collections.ArrayList
    foreach ($t in $tokens) {
        if ($t -isnot [System.Management.Automation.Language.StringToken]) { continue }
        if ($t.Text -match '[^\x00-\x7F]') {
            [void]$hits.Add([pscustomobject]@{
                    Line = $t.Extent.StartLineNumber
                    Kind = $t.Kind
                    Text = $t.Text
                })
        }
    }
    return @($hits)
}

# Truncates a token's raw text for the report - some literals here run to 300+ characters
# (architecture-eval/rules.ps1's Message strings), and a report line should point a reader at
# the violation, not reprint the whole literal.
function Get-DisplaySnippet([string]$text) {
    $flat = $text -replace "`r`n", ' ' -replace "`n", ' '
    if ($flat.Length -gt 120) { return $flat.Substring(0, 117) + '...' }
    return $flat
}

# --- Entry point ---------------------------------------------------------------------------

Write-Host '== PS1 BOM / Non-ASCII String Literal Check ==' -ForegroundColor Cyan

# @(): Windows PowerShell 5.1 unrolls a ONE-element collection returned from a function into a
# bare scalar. For the string list here that is currently harmless - a scalar string's .Count is
# 1, measured, not assumed - so this wrap is defensive, not a bug fix: it pins the shape the
# count is read from instead of leaving it to a per-type quirk. (The same collapse IS a live bug
# when the elements are objects: see adr-status-check.ps1, where the unrolled pscustomobject's
# .Count is $null and binds to an [int] parameter as 0.) This script declares
# `#Requires -Version 7`, so 5.1 never runs it anyway - the wrap is for uniformity across
# the scanning gates, not for an engine this file can reach.
$candidateFiles = @(Get-CandidateFiles $RepoRoot $Files)
Write-Host ("Scanning {0} tracked .ps1 file(s)" -f $candidateFiles.Count)

$violations = New-Object System.Collections.ArrayList
$bomFileCount = 0
$scannedCount = 0

foreach ($relPath in $candidateFiles) {
    $normalizedRel = ($relPath -replace '\\', '/')
    if ([System.IO.Path]::GetExtension($normalizedRel).ToLowerInvariant() -ne '.ps1') { continue }

    $full = Join-Path $RepoRoot ($normalizedRel -replace '/', '\')
    if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { continue }
    $scannedCount++

    $bytes = [System.IO.File]::ReadAllBytes($full)
    if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) {
        # Out of scope by design (see header comment): a BOM already disambiguates the
        # encoding for Windows PowerShell 5.1, so what the string literals contain is moot.
        $bomFileCount++
        continue
    }

    # Skip the tokenizer for ASCII input. UTF-8's replacement character and the bytes
    # of UTF-16/32 BOMs keep malformed or differently encoded files on the parser path.
    if ([System.Text.Encoding]::UTF8.GetString($bytes) -cnotmatch '[^\x00-\x7F]') { continue }

    foreach ($hit in (Find-NonAsciiStringTokens $full)) {
        [void]$violations.Add([pscustomobject]@{
                File = $normalizedRel
                Line = $hit.Line
                Kind = $hit.Kind
                Text = Get-DisplaySnippet $hit.Text
            })
    }
}

Write-Host ("BOM'd .ps1 file(s), out of scope by design: {0}" -f $bomFileCount) -ForegroundColor DarkGray

Assert-GateScanNonEmpty -Gate 'ps1-bom' -What 'tracked .ps1 file(s)' `
    -Candidates $candidateFiles.Count -Scanned $scannedCount `
    -Hint 'the .ps1 files moved, the git pathspec stopped matching them, or -RepoRoot points at the wrong tree'

if ($violations.Count -gt 0) {
    Write-Host ("Non-ASCII inside a string literal, no BOM: {0}" -f $violations.Count) -ForegroundColor Red
    foreach ($v in $violations) {
        Write-Host ("  {0}:{1} [{2}]" -f $v.File, $v.Line, $v.Kind) -ForegroundColor Red
        Write-Host ("    {0}" -f $v.Text) -ForegroundColor Red
    }
    Write-Host ''
    Write-Host 'This file has no UTF-8 BOM and a string literal contains a non-ASCII character.' -ForegroundColor Red
    Write-Host 'Windows PowerShell 5.1 reads a BOM-less .ps1 as ANSI; certain' -ForegroundColor Red
    Write-Host 'UTF-8 byte sequences misdecode into smart-quote characters, which PowerShell' -ForegroundColor Red
    Write-Host 'accepts as string delimiters - the file can stop parsing entirely, not just' -ForegroundColor Red
    Write-Host 'render wrong. Fix by translating the literal to ASCII (project canon: code is' -ForegroundColor Red
    Write-Host 'English), or by saving the file with a UTF-8 BOM if the non-ASCII text itself' -ForegroundColor Red
    Write-Host 'is intentional.' -ForegroundColor Red
    exit 1
}

Write-Host 'ok: no non-ASCII string literal in a BOM-less .ps1 file' -ForegroundColor Green
exit 0
