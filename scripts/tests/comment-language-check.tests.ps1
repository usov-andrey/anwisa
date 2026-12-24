# Self-tests for scripts/comment-language-check.ps1. Fixtures
# are built under the per-PID scratch lock root and passed through the script's -Files parameter,
# so no git repository is needed. Cyrillic inputs are built from code points: this file is itself
# a tracked file the gate scans.

. "$PSScriptRoot\_harness.ps1"

$commentLangScript = Join-Path $script:RepoRoot "scripts\comment-language-check.ps1"
$script:FixtureRoot = Join-Path $script:LockRoot "comment-language-check-scratch"

# "privet" (hello) in Cyrillic.
$script:Ru = [string]::new([char[]](0x43F, 0x440, 0x438, 0x432, 0x435, 0x442))

function New-Fixture([string]$name) {
    $root = Join-Path $script:FixtureRoot $name
    New-Item -ItemType Directory -Force -Path $root | Out-Null
    return $root
}

function Write-FixtureFile([string]$root, [string]$relPath, [string]$content, [switch]$Bom) {
    $full = Join-Path $root $relPath
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $full) | Out-Null
    [System.IO.File]::WriteAllText($full, $content, [System.Text.UTF8Encoding]::new([bool]$Bom))
}

# Runs the real script as a child process with file-redirected streams, like the other gate tests.
function Invoke-CommentLanguageCheck([string]$root, [string[]]$files, [string]$script = $commentLangScript) {
    $outFile = Get-OutPath "comment-language-check-$([guid]::NewGuid().ToString('N').Substring(0,8))"
    $filesArg = ''
    if ($files -and $files.Count -gt 0) {
        $quoted = ($files | ForEach-Object { "'$_'" }) -join ','
        $filesArg = " -Files @($quoted)"
    }
    $cmd = "& '$script' -RepoRoot '$root'$filesArg"
    $p = Start-Child $cmd $outFile
    $p.WaitForExit()
    $text = if (Test-Path $outFile) { Get-Content -LiteralPath $outFile -Raw -Encoding UTF8 } else { "" }
    return [pscustomobject]@{ ExitCode = $p.ExitCode; Output = $text }
}

# --- Every file type and every position is in scope --------------------------------------------

Write-Case "RED: Cyrillic in a PowerShell comment is flagged with file and line"
$r1 = New-Fixture "ps1-comment"
Write-FixtureFile $r1 "script.ps1" "`$x = 1`n# $script:Ru comment`n"
$res1 = Invoke-CommentLanguageCheck $r1 @("script.ps1")
Test-Case "exit 1" ($res1.ExitCode -eq 1) $res1.Output
Test-Case "reports script.ps1:2" ($res1.Output -match 'script\.ps1:2') $res1.Output
Test-Case "counts one line" ($res1.Output -match 'Cyrillic text in tracked files: 1 line') $res1.Output

Write-Case "RED: Cyrillic in a string literal is flagged (the earlier gate let output strings stay Russian; this one does not)"
$r2 = New-Fixture "ps1-string"
Write-FixtureFile $r2 "script.ps1" "Write-Host `"$script:Ru`"`n"
$res2 = Invoke-CommentLanguageCheck $r2 @("script.ps1")
Test-Case "exit 1" ($res2.ExitCode -eq 1) $res2.Output

Write-Case "RED: Cyrillic in a here-string is flagged"
$r3 = New-Fixture "ps1-herestring"
Write-FixtureFile $r3 "script.ps1" "`$m = @'`n# $script:Ru`n'@`n"
$res3 = Invoke-CommentLanguageCheck $r3 @("script.ps1")
Test-Case "exit 1, line 2" ($res3.ExitCode -eq 1 -and $res3.Output -match 'script\.ps1:2') $res3.Output

Write-Case "RED: Markdown, JSON, YAML, Python, HTML and shell files are all in scope"
$r4 = New-Fixture "file-types"
$names = @("doc.md", "data.json", "ci.yml", "tool.py", "page.html", "module.sh")
foreach ($n in $names) { Write-FixtureFile $r4 $n "line one`ntext $script:Ru`n" }
$res4 = Invoke-CommentLanguageCheck $r4 $names
Test-Case "exit 1" ($res4.ExitCode -eq 1) $res4.Output
foreach ($n in $names) {
    Test-Case "$n reported at line 2" ($res4.Output -match ([regex]::Escape($n) + ':2')) $res4.Output
}
Test-Case "six lines counted" ($res4.Output -match 'Cyrillic text in tracked files: 6 line') $res4.Output

Write-Case "RED: every Cyrillic block counts, including the supplementary plane, each in a Markdown file"
# One character per block or stray letter the gate names; Extended-D (U+1E030) needs a surrogate
# pair, so it is built with ConvertFromUtf32. The U+1C80, U+A640, U+2DE0 and U+1E030 files
# passed the gate while it matched only U+0400-U+052F.
$r5 = New-Fixture "range"
$rangeCases = [ordered]@{
    'base-start.md'   = [string][char]0x400
    'supp-end.md'     = [string][char]0x52F
    'ext-c-end.md'    = [string][char]0x1C8F
    'ext-a-end.md'    = [string][char]0x2DFF
    'ext-b-end.md'    = [string][char]0xA69F
    'titlo-end.md'    = [string][char]0xFE2F
    'yo.md'           = [string][char]0x401
    'supplement.md'   = [string][char]0x50F
    'ext-c.md'        = [string][char]0x1C80
    'phonetic-en.md'  = [string][char]0x1D2B
    'phonetic-en2.md' = [string][char]0x1D78
    'ext-a.md'        = [string][char]0x2DE0
    'ext-b.md'        = [string][char]0xA640
    'titlo.md'        = [string][char]0xFE2E
    'ext-d.md'        = [char]::ConvertFromUtf32(0x1E030)
    'ext-d-end.md'    = [char]::ConvertFromUtf32(0x1E08F)
}
foreach ($k in $rangeCases.Keys) { Write-FixtureFile $r5 $k "Text $($rangeCases[$k]) here`n" }
$res5 = Invoke-CommentLanguageCheck $r5 @($rangeCases.Keys)
Test-Case "exit 1" ($res5.ExitCode -eq 1) $res5.Output
foreach ($k in $rangeCases.Keys) {
    Test-Case "$k flagged at line 1" ($res5.Output -match ([regex]::Escape($k) + ':1')) $res5.Output
}
Test-Case "all range lines counted" ($res5.Output -match ("Cyrillic text in tracked files: {0} line" -f $rangeCases.Count)) $res5.Output

Write-Case "GREEN: neighbours of the Cyrillic blocks pass (Armenian, Georgian Mtavruli, other supplementary letters)"
$r5b = New-Fixture "range-neighbours"
$neighbours = [string][char]0x531 + [string][char]0x1C90 + [string][char]0x1D2C + [string][char]0xA6A0 + [string][char]0xFE30 + [char]::ConvertFromUtf32(0x1E02F) + [char]::ConvertFromUtf32(0x1E090) + [char]::ConvertFromUtf32(0x1F600)
Write-FixtureFile $r5b "near.md" "Text $neighbours here`n"
$res5b = Invoke-CommentLanguageCheck $r5b @("near.md")
Test-Case "exit 0" ($res5b.ExitCode -eq 0) $res5b.Output

Write-Case "RED: a UTF-8 BOM does not hide the first line"
$r6 = New-Fixture "bom"
Write-FixtureFile $r6 "bom.ps1" "# $script:Ru`n" -Bom
$res6 = Invoke-CommentLanguageCheck $r6 @("bom.ps1")
Test-Case "exit 1, line 1" ($res6.ExitCode -eq 1 -and $res6.Output -match 'bom\.ps1:1') $res6.Output

# --- Clean input ---------------------------------------------------------------------------------

Write-Case "GREEN: English text, other non-ASCII (em dash, arrows, accents) and a BOM pass"
$r7 = New-Fixture "clean"
Write-FixtureFile $r7 "script.ps1" "# Hello $([char]0x2014) caf$([char]0xE9) $([char]0x2192) ok`n`$x = 1`n" -Bom
Write-FixtureFile $r7 "doc.md" "# Title`n`nPlain text.`n"
$res7 = Invoke-CommentLanguageCheck $r7 @("script.ps1", "doc.md")
Test-Case "exit 0" ($res7.ExitCode -eq 0) $res7.Output
Test-Case "reports a clean run" ($res7.Output -match 'ok: no Cyrillic text') $res7.Output

Write-Case "GREEN: binary files are skipped (by extension, and by a NUL byte)"
$r8 = New-Fixture "binary"
$ruBytes = [System.Text.Encoding]::UTF8.GetBytes($script:Ru)
[System.IO.File]::WriteAllBytes((Join-Path $r8 "image.png"), $ruBytes)
[System.IO.File]::WriteAllBytes((Join-Path $r8 "blob.dat"), ([byte[]](0, 1, 2) + $ruBytes))
$res8 = Invoke-CommentLanguageCheck $r8 @("image.png", "blob.dat")
Test-Case "exit 0" ($res8.ExitCode -eq 0) $res8.Output

# --- Allowlist -----------------------------------------------------------------------------------

Write-Case "the retired pr-body-consumers entry no longer exempts Cyrillic: its fixtures store escapes"
$r13 = New-Fixture "pr-body-consumers"
Write-FixtureFile $r13 "tests/fixtures/pr-body-consumers/golden/AGENTS.md.txt" "$script:Ru`n"
$res13 = Invoke-CommentLanguageCheck $r13 @("tests/fixtures/pr-body-consumers/golden/AGENTS.md.txt")
Test-Case "exit 1" ($res13.ExitCode -eq 1) $res13.Output
Test-Case "reports the file at line 1" ($res13.Output -match 'pr-body-consumers/golden/AGENTS\.md\.txt:1') $res13.Output

# The real allowlist is empty, so the mechanism is proven on a scratch copy of the gate whose
# list holds one synthetic entry; the copy keeps the gate's lib/ beside it.
$script:GateCopyRoot = Join-Path $script:FixtureRoot "gate-copy"
New-Item -ItemType Directory -Force -Path (Join-Path $script:GateCopyRoot "lib") | Out-Null
foreach ($lib in @("gate-scan.ps1", "cyrillic.ps1")) {
    Copy-Item -LiteralPath (Join-Path $script:RepoRoot "scripts/lib/$lib") -Destination (Join-Path $script:GateCopyRoot "lib")
}
$gateText = Get-Content -LiteralPath $commentLangScript -Raw -Encoding UTF8
$syntheticEntry = @"
`$script:Allowlist = @(
    [pscustomobject]@{
        Path = 'tests/fixtures/legacy-sample/'
        Why  = 'Synthetic legacy sample for the gate self-test.'
    }
)
"@
$copyText = [regex]::Replace($gateText, '(?m)^\$script:Allowlist = @\(\)\r?$', { param($m) $syntheticEntry })
$allowlistGate = Join-Path $script:GateCopyRoot "comment-language-check.ps1"
[System.IO.File]::WriteAllText($allowlistGate, $copyText, [System.Text.UTF8Encoding]::new($true))

Write-Case "the gate's own allowlist is empty, and the scratch copy carries the synthetic entry"
Test-Case "real gate declares an empty allowlist" ($gateText -match '(?m)^\$script:Allowlist = @\(\)\r?$') $gateText
Test-Case "scratch copy differs from the gate by the synthetic entry" ($copyText -ne $gateText -and $copyText -match "tests/fixtures/legacy-sample/") $copyText

Write-Case "an allowlisted directory may hold Cyrillic; the same text elsewhere is red"
$r9 = New-Fixture "allowlist"
Write-FixtureFile $r9 "tests/fixtures/legacy-sample/AGENTS.md.txt" "$script:Ru`n"
Write-FixtureFile $r9 "tests/fixtures/other/AGENTS.md.txt" "$script:Ru`n"
$res9a = Invoke-CommentLanguageCheck $r9 @("tests/fixtures/legacy-sample/AGENTS.md.txt") $allowlistGate
Test-Case "allowlisted file: exit 0" ($res9a.ExitCode -eq 0) $res9a.Output
Test-Case "allowlisted file is reported with its reason, not silently swallowed" ($res9a.Output -match 'Allowlisted file\(s\) with Cyrillic: 1' -and $res9a.Output -match 'legacy-sample/ - Synthetic legacy sample') $res9a.Output
$res9b = Invoke-CommentLanguageCheck $r9 @("tests/fixtures/other/AGENTS.md.txt") $allowlistGate
Test-Case "same text outside the allowlist: exit 1" ($res9b.ExitCode -eq 1) $res9b.Output

Write-Case "a directory entry matches by full prefix only, not by a look-alike name"
$r10 = New-Fixture "allowlist-prefix"
Write-FixtureFile $r10 "tests/fixtures/legacy-sample-copy/x.txt" "$script:Ru`n"
$res10 = Invoke-CommentLanguageCheck $r10 @("tests/fixtures/legacy-sample-copy/x.txt") $allowlistGate
Test-Case "exit 1" ($res10.ExitCode -eq 1) $res10.Output

Write-Case "the allowlist holds only fixtures and protocol strings with a follow-up"
function Get-AllowlistEntries([string]$text) {
    return @([regex]::Matches($text, "(?m)^\s*Path\s*=\s*'([^']+)'\s*\r?\n\s*Why\s*=\s*'([^']+)'") |
        ForEach-Object { [pscustomobject]@{ Path = $_.Groups[1].Value; Why = $_.Groups[2].Value } })
}
$copyEntries = @(Get-AllowlistEntries $copyText)
Test-Case "the entry parser reads the synthetic entry (the check below is not vacuous)" ($copyEntries.Count -eq 1 -and $copyEntries[0].Path -eq 'tests/fixtures/legacy-sample/') (($copyEntries | ForEach-Object { $_.Path }) -join '; ')
$entries = @(Get-AllowlistEntries $gateText)
$pathCount = [regex]::Matches($gateText, "(?m)^\s*Path\s*=").Count
$listed = ($entries | ForEach-Object { "$($_.Path): $($_.Why)" }) -join '; '
Test-Case "every entry of the gate is parsed with its reason" ($entries.Count -eq $pathCount) $listed
$other = @($entries | Where-Object { $_.Path -notmatch '(^|/)fixtures/' -and $_.Why -notmatch '^Protocol string: .*Follow-up: \S' })
Test-Case "every entry is under a fixtures directory or a protocol string naming its follow-up" ($other.Count -eq 0) $listed

Write-Case "a full scan of a tree without the allowlisted files is red on the stale entry"
$r12 = New-Fixture "allowlist-stale"
Write-FixtureFile $r12 "readme.md" "English only.`n"
Push-Location $r12
try {
    & git init --quiet 2>$null
    & git add readme.md 2>$null
}
finally { Pop-Location }
$res12 = Invoke-CommentLanguageCheck $r12 @() $allowlistGate
Test-Case "exit 1" ($res12.ExitCode -eq 1) $res12.Output
Test-Case "names the stale entry" ($res12.Output -match 'Stale allowlist' -and $res12.Output -match 'tests/fixtures/legacy-sample/') $res12.Output
$res12b = Invoke-CommentLanguageCheck $r12 @()
Test-Case "the real gate with its empty allowlist is green on the same tree" ($res12b.ExitCode -eq 0) $res12b.Output

# --- The real tree -------------------------------------------------------------------------------

Write-Case "the repository's own tree passes, and no allowlist entry is stale"
$res11 = Invoke-CommentLanguageCheck $script:RepoRoot @()
Test-Case "exit 0 on the real tree" ($res11.ExitCode -eq 0) $res11.Output
Test-Case "no stale allowlist entry" ($res11.Output -notmatch 'Stale allowlist') $res11.Output

Complete-Tests
