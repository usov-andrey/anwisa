# Mojibake Check: "no detector catches corrupted Cyrillic - a human reviewer does".
#
# --- What corruption this catches -----------------------------------------------------------
#
# Both known real instances in this repo are the SAME mechanism in reverse: a file's true bytes
# are UTF-8, something reads them without declaring that (PowerShell's `Get-Content` with no
# `-Encoding`, under a non-Unicode ANSI code page / ACP), the bytes get decoded as if they were
# that single-byte code page instead, and the resulting garbled STRING then gets saved back out
# as UTF-8 - so the corruption survives every later UTF-8-aware read.
#   1. A migration of architecture/baseline.json: 11 of 20 `note` fields corrupted this
#      way (found by a human reviewer, not any gate).
#   2. selene.toml's `[lints]` header comment: same mechanism, found by the owner reading the
#      file for an unrelated reason. `selene` itself never
#      stumbles on it (the corruption is only in a comment), and no existing gate (`link-check`,
#      `context-size`) has any reason to open a `.toml` file - "no gate has a reason to look"
#      is exactly the gap this check closes.
#
# --- AC-1: content-based detector (Option A) vs. a `Get-Content -Encoding` lint rule (Option B)
#
# Option A (implemented here): scan tracked file CONTENT for the round-trip signature this kind
# of corruption leaves behind, run as its own verify.ps1 step - the issue's own "cheap step"
# suggestion.
#
# Option B (rejected): a static-analysis rule banning `Get-Content` without `-Encoding` inside
# `scripts/**`. Rejected because it cannot satisfy AC-2 at all, not because it is a worse idea in
# the abstract:
#   - AC-2 requires demonstrating the check catching the HISTORICAL case via reproduction (read
#     without -Encoding under a non-Unicode ACP, shown red). Option B has no call site to point
#     that reproduction at: no migration tool exists in this repo that
#     produced the baseline.json corruption - it was a one-off interactive command, not committed
#     script code.
#   - The selene.toml instance had no implicated script either - found by a human reading the
#     file, not produced by running anything in this repo.
#   - Even in the best case, Option B only ever prevents a *future* corruption introduced through
#     a *new* repo script that reads-then-rewrites text without `-Encoding`. It has no coverage
#     for corruption introduced by a non-repo mechanism entirely - a manual paste, an editor
#     resave, a different tool, an agent's own shell - which is how both real instances actually
#     happened.
# Content-based detection is the only one of the two that can be shown catching the historical
# case, and the only one with any coverage at all for corruption that doesn't come from a repo
# script.
#
# --- Detection algorithm --------------------------------------------------------------------
#
# A line is first split into FRAGMENTS - its maximal runs of consecutive non-ASCII characters,
# with every ASCII character (space, punctuation, JSON syntax, ...) acting as a boundary between
# them (`Find-MojibakeFragments` - see "Known limitation" below for why this exists).
# Each fragment is then tested independently. For a fragment `s` and a candidate single-byte
# Windows code page `cp` (`Test-MojibakeLine`):
#   1. If `s` has no character outside \x00-\x7F, skip - cannot happen for a fragment by
#      construction (fragments are maximal non-ASCII runs), kept as a defensive no-op for any
#      other caller of this function.
#   2. Re-encode `s` through `cp` using a STRICT encoder (EncoderFallback.ExceptionFallback): a
#      character `cp` cannot represent throws, and the fragment is not a match. This rules out
#      ordinary non-Latin text that has nothing to do with cp1251/cp1252 (Japanese, Thai, correct
#      Cyrillic whose characters don't happen to survive this specific round-trip, etc.).
#   3. Strictly decode the resulting bytes as UTF-8 (DecoderFallback.ExceptionFallback,
#      `[System.Text.UTF8Encoding]::new($false, $true)`). Malformed UTF-8 throws and the
#      fragment is not a match.
#   4. If both steps succeed, the round-tripped string differs from `s`, AND the round-tripped
#      string itself contains a non-ASCII character (rules out the pathological case where every
#      input character happens to map to a plain-ASCII byte) -> MATCH. `s` is almost certainly
#      UTF-8 bytes that were misdecoded as `cp` and re-saved as UTF-8 - exactly how both known
#      real corruptions look in reverse (encode the clean original through `cp`, decode the
#      result as UTF-8, and you get back text indistinguishable from what's now on disk).
# A line is a violation if ANY of its fragments matches, for the first code page (in
# `$script:CodePages` order) and first fragment (in line order) that does; `Find-MojibakeViolations`
# reports one violation per matching LINE, not per matching fragment, so a fully-corrupted line
# with several ASCII-separated words is still counted once, matching the earlier whole-line count.
#
# --- Known limitation: fragments are cut on ASCII, not on "is this character intact" ---------
#
# Before the fragment fix, this gate tested a whole LINE in one shot: it re-encoded every
# character on the line through `cp` and strict-decoded the WHOLE resulting byte array as UTF-8
# together. A genuinely intact Cyrillic character re-encodes to a single 0xC0-0xFF byte - a UTF-8
# LEAD byte, not a complete character by itself - and sitting next to another such byte (the next
# intact letter, or an adjacent corrupted run's recovered bytes) that does not form valid UTF-8;
# the strict decode of the FULL line then threw, and a corrupted portion elsewhere on that same
# line - which would have matched fine on its own - was silently dropped along with it (reviewer
# reproduction; reproduced again directly against `Test-MojibakeLine`
# while fixing this). Splitting into fragments first (this fix) means an intact Cyrillic run and
# a corrupted run sharing a line are tested independently, so the intact one can no longer poison
# detection of the corrupted one - as long as at least one ASCII character (a space, a comma, a
# quote, ...) separates them, which is true of every case demonstrated against this gate so far
# (ordinary prose, JSON with more than one field on a line).
#
# This does NOT close the gap completely: two non-ASCII runs with NO ASCII character between them
# at all - a corrupted suffix glued directly onto an otherwise-intact word, with no space or
# punctuation anywhere in between - still forms one fragment, and that fragment's whole-fragment
# round-trip can still fail the same way the whole-line round-trip used to. No case of this
# specific shape has been observed in this repo's real history or in review; narrowing further
# (sub-fragment, character-boundary detection) is the tradeoff named when fragmenting was chosen - a likely
# increase in false positives - and was deliberately not attempted here. Documented so the next
# reader does not assume ASCII-boundary fragmenting is a
# complete fix - it is a real, demonstrated improvement over whole-line testing, not full
# sub-line character-boundary detection.
#
# A second limitation comes from `$script:MinFragmentLength` (see its own comment, right above
# `Find-MojibakeFragments`, for the concrete collision that made it necessary): a corrupted
# fragment shorter than 4 characters - a one- or two-letter corrupted abbreviation with no intact
# text or other corruption anywhere else on its line - is not flagged. Neither known real
# instance nor any of the three reviewer-reproduced fragment cases is this short; accepted as the
# same kind of named, deliberate tradeoff as cp866's exclusion above, not a silent gap.
#
# --- Why exactly cp1251 and cp1252, and explicitly NOT cp866 ---------------------------------
#
# - 1251 (Windows Cyrillic): this repo's own confirmed ACP on the machine that produced BOTH
#   known real instances. Every Cyrillic character misdecoded this way carries a tell-tale
#   leading byte at U+0420 or U+0421 - the first known signature.
#   NOT reproduced literally here on purpose: the corrupted bytes
#   themselves are exactly what this gate matches on a per-line basis, so spelling them out a
#   second time in prose would make this file fail its own check the moment it scans itself.
# - 1252 (Windows Western/Latin-1): the second known signature (`Ð`/`Ñ`, U+00D0 /
#   U+00D1) - the ACP a Western-locale Windows machine would produce instead of 1251. Verified by
#   direct simulation: encoding clean Cyrillic UTF-8 bytes and decoding as cp1252 produces
#   exactly `Ð`/`Ñ`-led mojibake, and the algorithm above detects it.
# - 866 (DOS/OEM Cyrillic) is deliberately NOT included, even though it was once suggested (as
#   a WRONG diagnosis by another agent - never a confirmed corruption mechanism in this
#   repo). Empirically tested against this repo's real tree: cp866
#   produces false positives on short, entirely legitimate Cyrillic text - a numbered-list line
#   from architecture/constitution.md round-trips through cp866 into garbled output, and a
#   short line from a reviews/ file round-trips into garbage - both because cp866's
#   byte ranges for Cyrillic happen to structurally overlap UTF-8's multi-byte lead-byte ranges
#   in a way 1251/1252 do not. Do not "helpfully" re-add 866 without re-testing this - the false
#   positives are real and reproducible, not a hypothetical concern.
#
# --- Scope: which tracked files get scanned ---------------------------------------------------
#
# `git ls-files` from the repo root (or -Files, for hermetic tests) is the candidate list - this
# matches the rule "no *tracked* text file" may carry this corruption. This is a DENY-list of binary
# extensions, not an ALLOW-list of text extensions, on
# purpose: the selene.toml case is a `.toml` file, and a `.json`/`.lua`/`.md`-only allowlist
# would have missed it (an owner requirement: the list of extensions is part of the solution,
# not an implementation detail). $script:BinaryExtensions
# below matches .gitattributes' own `binary` declarations, plus
# common binary asset types not currently tracked in this repo but plausible (images, fonts,
# audio) - text inside those formats is not this gate's business even if it happens to look
# UTF-8-shaped in places.
#
# For every other tracked file: read raw bytes, strip a leading UTF-8 BOM (EF BB BF) if present,
# then strictly decode as UTF-8. If that whole-file decode throws, the file is skipped with a
# warning, not failed - a tracked file that isn't UTF-8 at all is a different problem this gate
# does not own (none exist in this repo today: verified against the full `git ls-files` output,
# 334 non-binary-by-extension files, every one decodes as UTF-8 clean).
#
# --- Out of scope: PR/issue body text on GitHub ------------------------------------------------
#
# This gate - like every step verify.ps1 runs - operates over the git working tree only. Its
# whole design is "list tracked files via `git ls-files`, read their bytes", which has no path to
# a PR or issue's chat-only body text on GitHub's servers: that text never becomes a byte in this
# repo's tree. Reaching it would need a `gh`/network call, a structurally heavier (network-
# dependent) kind of step than every other check in verify.ps1's structural-checks section
# (link-check, place-leak-check, ... are all deliberately "no product/network/LLM" per their own
# comments). Stated explicitly per the owner's requirement: out of scope for
# THIS issue, not silently dropped.
#
# --- Exceptions ---------------------------------------------------------------------------------
#
# $script:Exceptions below is a small literal array keyed by (file, exact line text after CRLF
# normalization) - not a `-WriteBaseline` ratchet/fingerprint system like link-check.ps1's.
# Currently empty ($script:Exceptions = @()). If an intentional illustrative example
# of mojibake is added to a tracked file in the future, an exception entry can be added here matching
# by exact line text (not line number).
#
# Usage:
#   .\scripts\mojibake-check.ps1                                  # gate: exit 1 on any un-
#                                                                  # excepted violation
#   .\scripts\mojibake-check.ps1 -RepoRoot <path>                 # scan a different tree (tests,
#                                                                  # AC-2 reproduction)
#   .\scripts\mojibake-check.ps1 -RepoRoot <path> -Files a.md,b.md  # explicit file list instead
#                                                                  # of `git ls-files` - hermetic
#                                                                  # unit testing without a real
#                                                                  # git repo in the fixture

[CmdletBinding()]
param(
    [string]$RepoRoot,
    [string[]]$Files
)

$ErrorActionPreference = 'Stop'

. "$PSScriptRoot/lib/gate-scan.ps1"

if (-not $RepoRoot) { $RepoRoot = Split-Path -Parent $PSScriptRoot }
$RepoRoot = (Resolve-Path -LiteralPath $RepoRoot).Path.TrimEnd('\', '/')

# .NET trims most legacy code pages out of the default encoding table; on .NET Core/pwsh,
# GetEncoding(N) throws for them unless System.Text.CodePagesEncodingProvider is registered
# first. Windows PowerShell 5.1 (.NET Framework) already has them without a provider - this is a
# no-op there. Same pattern as scripts/tests/_harness.ps1's Register-LegacyCodePagesIfNeeded, not
# shared with it: this script must not depend on a scripts/tests/ file to run standalone as a
# verify.ps1 step.
function Register-MojibakeCodePages {
    param([int[]]$CodePages)
    try {
        foreach ($cp in $CodePages) { [System.Text.Encoding]::GetEncoding($cp) | Out-Null }
        return
    }
    catch {
    }
    Add-Type -AssemblyName System.Text.Encoding.CodePages -ErrorAction Stop
    [System.Text.Encoding]::RegisterProvider([System.Text.CodePagesEncodingProvider]::Instance)
    # If this still throws, let it - missing capability is a failure, not a silent skip (skill
    # dev-process 1.4): a host that cannot construct cp1251/cp1252 cannot run this gate at
    # all, and reporting a clean run anyway would be worse than not running it.
    foreach ($cp in $CodePages) { [System.Text.Encoding]::GetEncoding($cp) | Out-Null }
}

$script:CodePages = @(1251, 1252)
Register-MojibakeCodePages -CodePages $script:CodePages

# Binary-extension deny-list: matches .gitattributes' own `binary`
# declarations, plus common binary asset types not currently
# tracked in this repo but plausible.
$script:BinaryExtensions = @(
    '.png', '.jpg', '.jpeg', '.gif', '.bmp', '.ico', '.webp',
    '.ttf', '.otf', '.woff', '.woff2',
    '.mp3', '.ogg', '.wav'
)

# See "Exceptions" in the header comment above: currently empty ($script:Exceptions = @()).
# Exception entries can be added here as [pscustomobject]@{ File = '...'; Line = '...'; Why = '...' }
# matched by exact (file, line) text.
$script:Exceptions = @()

# --- Detection -----------------------------------------------------------------------------

# Minimum fragment length (characters) eligible for the round-trip test - discovered as a
# necessary companion to fragmenting itself while adding it, not a hypothetical
# precaution: fragmenting alone reproduced a REAL new false positive on this repo's own tree.
# A common 2-character Cyrillic possessive pronoun (transliterated "eyo") is short enough that
# its cp1251 bytes (0xC5 0xB8) happen to form a coincidentally-valid-but-different UTF-8
# sequence (decodes to Latin capital Y-diaeresis, U+0178) purely by chance - the pronoun's
# second letter sits at cp1251 0xB8 (its capital form at 0xA8), which falls inside the UTF-8
# continuation-byte range (0x80-0xBF), so a preceding 2-byte-UTF-8-lead-shaped byte can pair
# with it into a technically valid, semantically meaningless decode. Found live: scanning this
# repo's full tree post-fragmenting flagged exactly this word, 3 times, in proposals/ and
# worklogs/ prose that has nothing to do with corruption. Before fragmenting, this exact same
# collision was already happening at the sub-string level every time that word appeared
# mid-line, but the SAME whole-line atomic decode-or-drop behavior that hid real corruption
# (the bug fragmenting fixed) also hid this coincidental one - fragmenting un-hides both at once, and
# this constant re-suppresses the latter without reintroducing the former. 4 is double the
# length of the shortest confirmed collision (2), and comfortably below every fragment length in
# the historical corruption (architecture/baseline.json prose) and all three reviewer-reproduced
# fragment cases (shortest is the reproduction's own English-glossed "exactly two Remote objects"
# phrase, 24 characters in its original Cyrillic form) - short accidental collisions get
# combinatorially less likely as length grows, so a short/long split is the right axis, not a
# per-word allowlist. Verified empirically, not just argued: with this threshold, the full
# tracked tree (427 files) round-trips back to the same 0-violation, 0-exception result it had
# before the fragmenting fix.
$script:MinFragmentLength = 4

# Splits a line into its maximal runs of non-ASCII characters, discarding runs shorter than
# $script:MinFragmentLength. See the header comment's "Known limitation" section for
# why fragmenting exists and what it still does not cover, and the constant above for why a
# length floor is part of the same fix, not a separate concern. Every ASCII character (space,
# punctuation, JSON syntax, ...) is a boundary: it round-trips through cp1251/cp1252 as itself
# and can never be part of the mojibake signature this gate matches on, so splitting on it can
# only separate independently-testable non-ASCII runs, never cut a real corrupted sequence in
# half.
function Find-MojibakeFragments([string]$s) {
    foreach ($match in $script:FragmentPattern.Matches($s)) {
        $match.Value
    }
}

$script:FragmentPattern = [regex]::new('[^\x00-\x7F]{' + $script:MinFragmentLength + ',}')

# Returns the round-tripped string if $s is a mojibake match for $codepage, else $null. See the
# header comment's "Detection algorithm" section for the four-step rationale.
function Test-MojibakeLine([string]$s, [int]$codepage) {
    if ($s -notmatch '[^\x00-\x7F]') { return $null }

    $cpEncoding = [System.Text.Encoding]::GetEncoding(
        $codepage,
        [System.Text.EncoderFallback]::ExceptionFallback,
        [System.Text.DecoderFallback]::ExceptionFallback)

    try {
        $bytes = $cpEncoding.GetBytes($s)
    }
    catch {
        return $null
    }

    $utf8Strict = [System.Text.UTF8Encoding]::new($false, $true)
    try {
        $decoded = $utf8Strict.GetString($bytes)
    }
    catch {
        return $null
    }

    if ($decoded -eq $s) { return $null }
    if ($decoded -notmatch '[^\x00-\x7F]') { return $null }
    return $decoded
}

function Get-CandidateFiles([string]$repoRoot, [string[]]$files) {
    if ($files -and $files.Count -gt 0) { return @($files) }

    Push-Location $repoRoot
    try {
        $raw = & git ls-files
        if ($LASTEXITCODE -ne 0) {
            throw "git ls-files failed (exit $LASTEXITCODE) in $repoRoot - without the tracked-file list this gate would be guessing."
        }
        return @($raw | Where-Object { $_ -and $_.Trim().Length -gt 0 })
    }
    finally { Pop-Location }
}

# Scans every candidate file for mojibake. Returns violations (one per matching line - a line
# matching more than one candidate code page is only reported once, for the first code page it
# matches, since one line is one defect regardless of how many code pages happen to reproduce
# it) plus the list of tracked files skipped because they are not valid UTF-8 (a different
# problem this gate does not own).
function Find-MojibakeViolations([string]$repoRoot, [string[]]$candidateFiles, [int[]]$codepages) {
    # ArrayList, not Generic.List[object] returned through `@()`: same Windows PowerShell 5.1
    # dynamic-binder issue documented in link-check.ps1's Find-LinkViolations - reusing the same
    # known-safe pattern instead of rediscovering it independently.
    $violations = New-Object System.Collections.ArrayList
    $skipped = New-Object System.Collections.ArrayList
    $scanned = 0
    $utf8Strict = [System.Text.UTF8Encoding]::new($false, $true)

    foreach ($relPath in $candidateFiles) {
        $normalizedRel = ($relPath -replace '\\', '/')
        $ext = [System.IO.Path]::GetExtension($normalizedRel).ToLowerInvariant()
        if ($script:BinaryExtensions -contains $ext) { continue }

        $full = Join-Path $repoRoot ($normalizedRel -replace '/', '\')
        if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { continue }

        $scanned++
        $bytes = [System.IO.File]::ReadAllBytes($full)
        $offset = 0
        if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) {
            $offset = 3
        }

        try {
            $text = $utf8Strict.GetString($bytes, $offset, $bytes.Length - $offset)
        }
        catch {
            [void]$skipped.Add($normalizedRel)
            continue
        }

        # An eligible fragment cannot cross an ASCII line ending. Keep the strict decode
        # above so files with invalid UTF-8 still appear in the skipped report.
        if (-not $script:FragmentPattern.IsMatch($text)) { continue }

        $normalizedText = $text -replace "`r`n", "`n" -replace "`r", "`n"
        $lines = $normalizedText -split "`n"

        for ($i = 0; $i -lt $lines.Length; $i++) {
            $line = $lines[$i]
            if (-not $script:FragmentPattern.IsMatch($line)) { continue }
            # Test fragments (maximal non-ASCII runs), not the whole line in one
            # shot. The whole-line round-trip used to fail atomically the moment ANY byte on the
            # line - including one from a genuinely intact Cyrillic character having nothing to
            # do with the corruption - could not complete a valid UTF-8 sequence once every
            # character on the line was re-encoded and the WHOLE result decoded together; that
            # dropped the entire line, corrupted portion included. Fragmenting first means an
            # intact run and a corrupted run on the same line are tested independently, so the
            # intact one no longer poisons the corrupted one's detection. A line that is one
            # single non-ASCII run behaves exactly as before (Find-MojibakeFragments returns
            # that one run unchanged) - no regression for the common fully-corrupted-line case.
            $fragments = Find-MojibakeFragments $line
            $matchedFragment = $null
            $matchedCp = $null
            $matchedDecoded = $null
            foreach ($cp in $codepages) {
                foreach ($fragment in $fragments) {
                    $decoded = Test-MojibakeLine $fragment $cp
                    if ($decoded) {
                        $matchedFragment = $fragment
                        $matchedCp = $cp
                        $matchedDecoded = $decoded
                        break
                    }
                }
                if ($matchedFragment) { break }
            }
            if ($matchedFragment) {
                [void]$violations.Add([pscustomobject]@{
                        File        = $normalizedRel
                        Line        = $i + 1
                        Codepage    = $matchedCp
                        RawLine     = $line
                        DecodedLine = $matchedDecoded
                        RawFragment = $matchedFragment
                    })
            }
        }
    }

    return [pscustomobject]@{ Violations = @($violations); Skipped = @($skipped); Scanned = $scanned }
}

function Test-IsException([string]$file, [string]$line) {
    foreach ($ex in $script:Exceptions) {
        if ($ex.File -eq $file -and $ex.Line -eq $line) { return $true }
    }
    return $false
}

# --- Entry point ---------------------------------------------------------------------------

Write-Host '== Mojibake Check ==' -ForegroundColor Cyan

# @(): Windows PowerShell 5.1 unrolls a ONE-element collection returned from a function into a
# bare scalar. For the string list here that is currently harmless - a scalar string's .Count is
# 1, measured, not assumed - so this wrap is defensive, not a bug fix: it pins the shape the
# count is read from instead of leaving it to a per-type quirk. (The same collapse IS a live bug
# when the elements are objects: see adr-status-check.ps1, where the unrolled pscustomobject's
# .Count is $null and binds to an [int] parameter as 0.)
$candidateFiles = @(Get-CandidateFiles $RepoRoot $Files)
Write-Host ("Scanning {0} tracked file(s), code pages: {1}" -f $candidateFiles.Count, ($script:CodePages -join ', '))

$scan = Find-MojibakeViolations $RepoRoot $candidateFiles $script:CodePages

Assert-GateScanNonEmpty -Gate 'mojibake' -What 'tracked text file(s)' `
    -Candidates $candidateFiles.Count -Scanned $scan.Scanned `
    -Hint 'the tracked tree moved, git ls-files returned nothing, or -RepoRoot points at the wrong tree'

if ($scan.Skipped.Count -gt 0) {
    Write-Host ("Skipped (tracked but not valid UTF-8 - a different problem, not this gate's): {0}" -f $scan.Skipped.Count) -ForegroundColor Yellow
    foreach ($s in $scan.Skipped) { Write-Host ("  - {0}" -f $s) -ForegroundColor Yellow }
}

$excepted = New-Object System.Collections.ArrayList
$new = New-Object System.Collections.ArrayList
foreach ($v in $scan.Violations) {
    if (Test-IsException $v.File $v.RawLine) { [void]$excepted.Add($v) } else { [void]$new.Add($v) }
}

if ($excepted.Count -gt 0) {
    Write-Host ("Excepted (known, explained, exact-line-matched - see `$script:Exceptions above): {0}" -f $excepted.Count) -ForegroundColor DarkGray
    foreach ($v in $excepted) {
        Write-Host ("  {0}:{1} [cp{2}] - excepted" -f $v.File, $v.Line, $v.Codepage) -ForegroundColor DarkGray
    }
}

if ($new.Count -gt 0) {
    Write-Host ("Mojibake violation(s): {0}" -f $new.Count) -ForegroundColor Red
    foreach ($v in $new) {
        Write-Host ("  {0}:{1} [cp{2}]" -f $v.File, $v.Line, $v.Codepage) -ForegroundColor Red
        Write-Host ("    raw line:     {0}" -f $v.RawLine) -ForegroundColor Red
        Write-Host ("    raw fragment: {0}" -f $v.RawFragment) -ForegroundColor Red
        Write-Host ("    decoded:      {0}" -f $v.DecodedLine) -ForegroundColor Red
    }
    Write-Host ''
    Write-Host 'A line that round-trips through cp1251/cp1252 back into DIFFERENT, still non-ASCII text' -ForegroundColor Red
    Write-Host 'is almost certainly UTF-8 bytes that were misdecoded as that code page and re-saved as' -ForegroundColor Red
    Write-Host 'UTF-8. Fix the source encoding at the point of read/write - do not hand-' -ForegroundColor Red
    Write-Host 'translate the corrupted text back, restore it from the pre-corruption source or history.' -ForegroundColor Red
    exit 1
}

Write-Host 'ok: no mojibake detected' -ForegroundColor Green
exit 0
