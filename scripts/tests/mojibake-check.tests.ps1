# Self-tests for scripts/mojibake-check.ps1. Fixtures are built dynamically under the
# per-PID scratch lock root (same approach as link-check.tests.ps1), using the script's -Files
# parameter to supply an explicit file list instead of relying on `git ls-files` - no real git
# repo needed in the fixture, which keeps these hermetic and independent of the CURRENT host's
# own ACP (AC-2 explicitly asks for a reproduction that does not depend on the running
# machine's code page, so it stays deterministic on any CI runner).

. "$PSScriptRoot\_harness.ps1"

# Cyrillic test text is built from \uXXXX escapes: the language gate keeps every
# tracked file free of Cyrillic characters.
function Get-Ru([string]$Escaped) { [regex]::Unescape($Escaped) }

$mojibakeScript = Join-Path $script:RepoRoot "scripts\mojibake-check.ps1"
$script:FixtureRoot = Join-Path $script:LockRoot "mojibake-check-scratch"

function New-Fixture([string]$name) {
    $root = Join-Path $script:FixtureRoot $name
    New-Item -ItemType Directory -Force -Path $root | Out-Null
    return $root
}

function Write-FixtureFile([string]$root, [string]$relPath, [string]$content) {
    $full = Join-Path $root $relPath
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $full) | Out-Null
    [System.IO.File]::WriteAllText($full, $content, [System.Text.UTF8Encoding]::new($false))
}

function Write-FixtureBytes([string]$root, [string]$relPath, [byte[]]$bytes) {
    $full = Join-Path $root $relPath
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $full) | Out-Null
    [System.IO.File]::WriteAllBytes($full, $bytes)
}

# Runs the real script as a child process (own process, file-redirected streams) - same reason as
# every other *.tests.ps1 in this folder: $ErrorActionPreference = "Stop" here would turn a
# merged native stderr line into a terminating error instead of captured output.
function Invoke-MojibakeCheck([string]$root, [string[]]$files) {
    $outFile = Get-OutPath "mojibake-check-$([guid]::NewGuid().ToString('N').Substring(0,8))"
    $filesArg = ''
    if ($files -and $files.Count -gt 0) {
        $quoted = ($files | ForEach-Object { "'$_'" }) -join ','
        $filesArg = " -Files @($quoted)"
    }
    $cmd = "& '$mojibakeScript' -RepoRoot '$root'$filesArg"
    $p = Start-Child $cmd $outFile
    $p.WaitForExit()
    $text = if (Test-Path $outFile) { Get-Content -LiteralPath $outFile -Raw -Encoding UTF8 } else { "" }
    return [pscustomobject]@{ ExitCode = $p.ExitCode; Output = $text }
}

# Builds the exact string that PowerShell's `Get-Content` (no -Encoding) would have produced on
# a cp1251-ACP machine reading a UTF-8 file containing $clean: the file's true bytes are UTF-8,
# and a bare read decodes those bytes through the host's single-byte ANSI code page instead. This
# is the "misread" step; the "written back" step is the caller then saving the returned
# string out as UTF-8, exactly as the architecture/baseline.json migration did.
function Get-SimulatedMisread([string]$clean, [int]$codepage) {
    $utf8Bytes = [System.Text.Encoding]::UTF8.GetBytes($clean)
    $cpEncoding = [System.Text.Encoding]::GetEncoding($codepage)
    return $cpEncoding.GetString($utf8Bytes)
}

# --- clean text: ordinary Cyrillic is not flagged -------------------------------------------

Write-Case "clean Cyrillic prose passes clean (exit 0)"
$r1 = New-Fixture "clean-basic"
Write-FixtureFile $r1 "notes.md" "$(Get-Ru '\u041f\u0440\u0438\u0432\u0435\u0442') $(Get-Ru '\u043c\u0438\u0440'). $(Get-Ru '\u042d\u0442\u043e') $(Get-Ru '\u043e\u0431\u044b\u0447\u043d\u044b\u0439') $(Get-Ru '\u0442\u0435\u043a\u0441\u0442') $(Get-Ru '\u0431\u0435\u0437') $(Get-Ru '\u043f\u043e\u0440\u0447\u0438').`n"
$res1 = Invoke-MojibakeCheck $r1 @("notes.md")
Test-Case "exit 0 on clean prose" ($res1.ExitCode -eq 0) $res1.Output
Test-Case "reports a clean run" ($res1.Output -match 'ok: no mojibake detected') $res1.Output

Write-Case "a second, distinct clean Cyrillic sentence (with yo and punctuation) is not flagged"
$r1b = New-Fixture "clean-yo-punctuation"
Write-FixtureFile $r1b "notes.md" "$(Get-Ru '\u0401\u0436\u0438\u043a') $(Get-Ru '\u043d\u0430\u0448\u0451\u043b') $(Get-Ru '\u0433\u0440\u0438\u0431'): «$(Get-Ru '\u043f\u043e\u0434\u0431\u0435\u0440\u0451\u0437\u043e\u0432\u0438\u043a')»! $(Get-Ru '\u0412\u0441\u0451') $(Get-Ru '\u0432') $(Get-Ru '\u043f\u043e\u0440\u044f\u0434\u043a\u0435')?`n"
$res1b = Invoke-MojibakeCheck $r1b @("notes.md")
Test-Case "exit 0 on clean prose with yo and punctuation" ($res1b.ExitCode -eq 0) $res1b.Output

# --- AC-2: reproducing the historical corruption deterministically (independent of the ACP machine)

Write-Case "AC-2 reproduction: UTF-8 text misread as cp1251 and written back as UTF-8 is caught"
$clean2 = "$(Get-Ru '\u0440\u043e\u0432\u043d\u043e') $(Get-Ru '\u0434\u0432\u0430') Remote-$(Get-Ru '\u043e\u0431\u044a\u0435\u043a\u0442\u0430')"
$corrupted2 = Get-SimulatedMisread $clean2 1251
$r2 = New-Fixture "ac2-repro-cp1251"
Write-FixtureFile $r2 "architecture-note.json" ("{`"note`": `"$corrupted2`"}`n")
$res2 = Invoke-MojibakeCheck $r2 @("architecture-note.json")
Test-Case "exit 1 - the historical corruption mechanism is caught" ($res2.ExitCode -eq 1) $res2.Output
Test-Case "reports the corrupted file" ($res2.Output -match 'architecture-note\.json') $res2.Output
Test-Case "reports line 1" ($res2.Output -match 'architecture-note\.json:1') $res2.Output
Test-Case "reports cp1251 as the matching code page" ($res2.Output -match '\[cp1251\]') $res2.Output

Write-Case "AC-2 reproduction also works for the cp1252 signature (Western-locale ACP)"
$clean2b = "$(Get-Ru '\u043f\u0440\u043e\u0432\u0435\u0440\u043a\u0430') $(Get-Ru '\u043a\u043e\u0434\u0438\u0440\u043e\u0432\u043a\u0438')"
$corrupted2b = Get-SimulatedMisread $clean2b 1252
$r2b = New-Fixture "ac2-repro-cp1252"
Write-FixtureFile $r2b "note.txt" ("$corrupted2b`n")
$res2b = Invoke-MojibakeCheck $r2b @("note.txt")
Test-Case "exit 1 - cp1252-misread text is caught too" ($res2b.ExitCode -eq 1) $res2b.Output
Test-Case "reports cp1252 as the matching code page" ($res2b.Output -match '\[cp1252\]') $res2b.Output

# --- cp866 is deliberately excluded: short legitimate Cyrillic must not be caught -----------
#
# Regression-tests the "do NOT include 866" decision as a real assertion, not just a comment:
# this exact line was confirmed this session to falsely round-trip through cp866 (via
# architecture/constitution.md). If cp866 were ever added back to $script:CodePages, this case
# would go red.

Write-Case "cp866-style false positive is NOT flagged (866 excluded by design)"
$r3 = New-Fixture "cp866-false-positive-guard"
Write-FixtureFile $r3 "constitution-excerpt.md" "1. $(Get-Ru '\u0442\u0438\u043f') payload;`n"
$res3 = Invoke-MojibakeCheck $r3 @("constitution-excerpt.md")
Test-Case "exit 0 - cp866 is not part of the codepage set, so this known false-positive text passes" ($res3.ExitCode -eq 0) $res3.Output

# --- binary extensions are skipped without failing ------------------------------------------

Write-Case "a binary-extensioned tracked file is skipped without crashing or being reported"
$r7 = New-Fixture "binary-extension-skip"
# Arbitrary bytes that are not valid UTF-8 (0x89 is not a legal UTF-8 lead byte) - if this file
# were NOT extension-skipped, the scanner would have to fall back to the "skip, not valid UTF-8"
# path instead; either way it must not crash, but the assertion below specifically proves the
# extension-based skip (no mention of the file at all, not even as "skipped").
Write-FixtureBytes $r7 "sprite.png" ([byte[]](0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0xFF, 0xD8, 0x00, 0x01, 0x02))
Write-FixtureFile $r7 "readme.md" "$(Get-Ru '\u041e\u0431\u044b\u0447\u043d\u044b\u0439') $(Get-Ru '\u0442\u0435\u043a\u0441\u0442') $(Get-Ru '\u0440\u044f\u0434\u043e\u043c') $(Get-Ru '\u0441') $(Get-Ru '\u043a\u0430\u0440\u0442\u0438\u043d\u043a\u043e\u0439').`n"
$res7 = Invoke-MojibakeCheck $r7 @("sprite.png", "readme.md")
Test-Case "exit 0 - binary extension does not crash the scan" ($res7.ExitCode -eq 0) $res7.Output
Test-Case "the binary file is never mentioned (extension-skipped, not reported as skipped either)" ($res7.Output -notmatch 'sprite\.png') $res7.Output

# --- intact Cyrillic sharing a line with mojibake used to hide the corruption ---
#
# Root cause (reproduced directly against Test-MojibakeLine before this fix, not inferred from
# the issue text): the OLD algorithm re-encoded the WHOLE line through cp1251/cp1252 and then
# strict-decoded the WHOLE resulting byte array as UTF-8 in one shot. A genuinely intact
# Cyrillic character re-encodes to a single cp1251/cp1252 byte in the 0xC0-0xFF range, which is
# a UTF-8 LEAD byte, not a complete character on its own; sitting next to another such byte (the
# very next intact Cyrillic letter, or the recovered bytes of an adjacent corrupted run) it does
# not form a valid UTF-8 sequence, so the strict decode of the FULL line throws - and the
# corrupted portion elsewhere on that same line, which would have matched fine in isolation, was
# discarded along with it. All three cases below were verified against a reviewer-reproduced
# scenario before the fix landed: each used to come back exit 0
# ("ok: no mojibake detected") despite genuine corruption being present.

Write-Case "AC-1a: intact Cyrillic text sharing a line with mojibake is still caught"
$cleanWord222a = "$(Get-Ru '\u041d\u043e\u0440\u043c\u0430\u043b\u044c\u043d\u044b\u0439') $(Get-Ru '\u0442\u0435\u043a\u0441\u0442') $(Get-Ru '\u0440\u044f\u0434\u043e\u043c')"
$corruptedTail222a = Get-SimulatedMisread "$(Get-Ru '\u0440\u043e\u0432\u043d\u043e') $(Get-Ru '\u0434\u0432\u0430') Remote-$(Get-Ru '\u043e\u0431\u044a\u0435\u043a\u0442\u0430')" 1251
$r8 = New-Fixture "issue-222-mixed-line"
Write-FixtureFile $r8 "mixed.md" ("$cleanWord222a`: $corruptedTail222a`n")
$res8 = Invoke-MojibakeCheck $r8 @("mixed.md")
Test-Case "exit 1 - mixed intact+mojibake line is caught, not dropped whole" ($res8.ExitCode -eq 1) $res8.Output
Test-Case "reports mixed.md line 1" ($res8.Output -match 'mixed\.md:1') $res8.Output
Test-Case "reports cp1251 as the matching code page" ($res8.Output -match '\[cp1251\]') $res8.Output

Write-Case "AC-1b: minified single-line JSON, one field of two corrupted, is still caught"
$corruptedField222b = Get-SimulatedMisread "$(Get-Ru '\u043f\u0440\u043e\u0432\u0435\u0440\u043a\u0430') $(Get-Ru '\u043a\u043e\u0434\u0438\u0440\u043e\u0432\u043a\u0438')" 1251
$json1line222b = "{`"a`":`"$(Get-Ru '\u043d\u043e\u0440\u043c\u0430\u043b\u044c\u043d\u043e\u0435') $(Get-Ru '\u0437\u043d\u0430\u0447\u0435\u043d\u0438\u0435')`",`"b`":`"$corruptedField222b`"}"
$r9 = New-Fixture "issue-222-json-oneline"
Write-FixtureFile $r9 "data.json" ("$json1line222b`n")
$res9 = Invoke-MojibakeCheck $r9 @("data.json")
Test-Case "exit 1 - the corrupted field is caught even though the intact field shares its line" ($res9.ExitCode -eq 1) $res9.Output
Test-Case "reports data.json line 1" ($res9.Output -match 'data\.json:1') $res9.Output

Write-Case "AC-1c: the same JSON split across lines was already caught before this fix - stays caught"
$jsonMultiline222c = "{`n  `"a`": `"$(Get-Ru '\u043d\u043e\u0440\u043c\u0430\u043b\u044c\u043d\u043e\u0435') $(Get-Ru '\u0437\u043d\u0430\u0447\u0435\u043d\u0438\u0435')`",`n  `"b`": `"$corruptedField222b`"`n}"
$r10 = New-Fixture "issue-222-json-multiline"
Write-FixtureFile $r10 "data.json" ("$jsonMultiline222c`n")
$res10 = Invoke-MojibakeCheck $r10 @("data.json")
Test-Case "exit 1 - the corrupted field's own line is caught once fields are on separate lines" ($res10.ExitCode -eq 1) $res10.Output
Test-Case "reports the corrupted field's line (line 3), not the intact field's line" ($res10.Output -match 'data\.json:3') $res10.Output
Test-Case "the intact field's own line (line 2) is not reported as a violation" ($res10.Output -notmatch 'data\.json:2 ') $res10.Output

Complete-Tests
