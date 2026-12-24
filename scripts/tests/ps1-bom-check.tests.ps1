# Self-tests for scripts/ps1-bom-check.ps1. Fixtures are built dynamically under the
# per-PID scratch lock root (same approach as mojibake-check.tests.ps1), using the script's
# -Files parameter to supply an explicit file list instead of relying on `git ls-files` - no
# real git repo needed in the fixture.
#
# AC-3's own three cases are the heart of this file: the same non-ASCII content, BOM-less vs
# BOM'd vs comment-only, must land on opposite sides of the gate - otherwise the naive "any
# non-ASCII in a BOM-less file" rule this issue explicitly rejected would have crept back in.

. "$PSScriptRoot\_harness.ps1"

# Cyrillic test text is built from \uXXXX escapes: the language gate keeps every
# tracked file free of Cyrillic characters.
function Get-Ru([string]$Escaped) { [regex]::Unescape($Escaped) }

$ps1BomCheckScript = Join-Path $script:RepoRoot "scripts\ps1-bom-check.ps1"
$script:FixtureRoot = Join-Path $script:LockRoot "ps1-bom-check-scratch"

function New-Fixture([string]$name) {
    $root = Join-Path $script:FixtureRoot $name
    New-Item -ItemType Directory -Force -Path $root | Out-Null
    return $root
}

# UTF-8 WITHOUT BOM - the fixture files under test must be able to represent both cases
# (BOM-less and BOM'd) deliberately, so this writer takes the choice as a parameter rather than
# hardcoding either.
function Write-FixtureFile([string]$root, [string]$relPath, [string]$content, [switch]$WithBom) {
    $full = Join-Path $root $relPath
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $full) | Out-Null
    $enc = [System.Text.UTF8Encoding]::new([bool]$WithBom)
    [System.IO.File]::WriteAllText($full, $content, $enc)
}

# scripts/ps1-bom-check.ps1 itself declares `#Requires -Version 7` (gate-canon.md Rule 1, and
# that script's header comment: the gate must read the SCANNED file's true UTF-8 content, independent
# of what a real Windows PowerShell 5.1 host would have misread it as). The harness's own
# $script:PsExe is "whatever engine is currently running this test file" - Windows PowerShell
# 5.1 on a machine that has not yet switched its default invocation to pwsh 7. Launching the
# script under test via $script:PsExe would therefore be wrong on exactly the machine this gate
# matters most for: the `#Requires` line would refuse to run before a single fixture is even
# scanned, an entirely different failure than the one under test (same class of bug a reviewer
# found in scripts/tests/pwsh7-requires-check.tests.ps1's own platform guard - "the
# script under test is pinned to an engine, the launcher must be pinned too, not inherited").
# Resolved explicitly here, once, the same way verify.ps1's own step for this gate does.
function Resolve-Pwsh7ForTest {
    $cmd = Get-Command pwsh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { return $cmd.Source }
    throw "pwsh (PowerShell 7) not found in PATH - scripts/ps1-bom-check.ps1 requires it (gate-canon.md Rule 1), and this test file cannot exercise it without one (skill dev-process 1.4)."
}
$script:Pwsh7 = Resolve-Pwsh7ForTest

# Runs the real script as a child process pinned to pwsh 7 (see Resolve-Pwsh7ForTest above) -
# own process, file-redirected streams, same reason as every other *.tests.ps1 in this folder:
# $ErrorActionPreference = "Stop" here would turn a merged native stderr line into a terminating
# error instead of captured output.
function Invoke-Ps1BomCheck([string]$root, [string[]]$files) {
    $outFile = Get-OutPath "ps1-bom-check-$([guid]::NewGuid().ToString('N').Substring(0,8))"
    $filesArg = ''
    if ($files -and $files.Count -gt 0) {
        $quoted = ($files | ForEach-Object { "'$_'" }) -join ','
        $filesArg = " -Files @($quoted)"
    }
    # Reset+null-check instead of a bare
    # `exit $LASTEXITCODE`, same idiom as local-ci-run.ps1:164 and _harness.ps1's
    # Start-Child: an unresolvable $ps1BomCheckScript path never sets $LASTEXITCODE at all, and
    # a bare `exit $LASTEXITCODE` coerces that to exit code 0 - a silent pass.
    $full = "`$LASTEXITCODE = `$null; & '$ps1BomCheckScript' -RepoRoot '$root'$filesArg *> '$outFile'; if (`$null -eq `$LASTEXITCODE) { exit 1 } else { exit `$LASTEXITCODE }"
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $script:Pwsh7
    $psi.Arguments = '-NoProfile -Command "' + ($full -replace '"', '\"') + '"'
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $p = [System.Diagnostics.Process]::Start($psi)
    $p.WaitForExit()
    $text = if (Test-Path $outFile) { Get-Content -LiteralPath $outFile -Raw -Encoding UTF8 } else { "" }
    return [pscustomobject]@{ ExitCode = $p.ExitCode; Output = $text }
}

# --- AC-3: the three-way regression this issue exists to enforce ---------------------------

Write-Case "AC-3.1: no BOM, non-ASCII in a string literal - RED, names file and line"
$r1 = New-Fixture "ac3-no-bom-in-literal"
Write-FixtureFile $r1 "throw-cyrillic.ps1" "Write-Host '$(Get-Ru '\u043f\u0440\u0438\u0432\u0435\u0442')'`n"
$res1 = Invoke-Ps1BomCheck $r1 @("throw-cyrillic.ps1")
Test-Case "exit 1 - no-BOM literal with non-ASCII is caught" ($res1.ExitCode -eq 1) $res1.Output
Test-Case "reports the file" ($res1.Output -match 'throw-cyrillic\.ps1') $res1.Output
Test-Case "reports line 1" ($res1.Output -match 'throw-cyrillic\.ps1:1') $res1.Output
Test-Case "reports the string-token kind" ($res1.Output -match '\[StringLiteral\]') $res1.Output

Write-Case "AC-3.2: SAME content, saved WITH a BOM - GREEN (a BOM disambiguates the encoding)"
$r2 = New-Fixture "ac3-with-bom"
Write-FixtureFile $r2 "throw-cyrillic.ps1" "Write-Host '$(Get-Ru '\u043f\u0440\u0438\u0432\u0435\u0442')'`n" -WithBom
$res2 = Invoke-Ps1BomCheck $r2 @("throw-cyrillic.ps1")
Test-Case "exit 0 - BOM'd file is out of scope regardless of literal content" ($res2.ExitCode -eq 0) $res2.Output
Test-Case "reports it as a BOM'd file, not scanned for violations" ($res2.Output -match "BOM'd .ps1 file\(s\), out of scope by design: 1") $res2.Output

Write-Case "AC-3.3: SAME non-ASCII text, but only inside a COMMENT, no BOM - GREEN (this is the naive-rule trap the issue rejects)"
$r3 = New-Fixture "ac3-comment-only"
Write-FixtureFile $r3 "comment-cyrillic.ps1" "# $(Get-Ru '\u043f\u0440\u0438\u0432\u0435\u0442')`nWrite-Host 'hello'`n"
$res3 = Invoke-Ps1BomCheck $r3 @("comment-cyrillic.ps1")
Test-Case "exit 0 - non-ASCII in a comment (not a string literal) is not this gate's concern" ($res3.ExitCode -eq 0) $res3.Output

Write-Case "a MULTI-SEGMENT relative path (nested directories) is still scanned - a Linux runner treats a backslash as a literal filename character, not a separator, so re-joining a git-reported forward-slash path with backslashes silently skips every nested file there (this exact scenario passed on Windows before the fix - only a real non-Windows run exposes it)"
$r9 = New-Fixture "nested-dirs"
Write-FixtureFile $r9 "sub/dir/throw-cyrillic.ps1" "Write-Host '$(Get-Ru '\u043f\u0440\u0438\u0432\u0435\u0442')'`n"
$res9 = Invoke-Ps1BomCheck $r9 @("sub/dir/throw-cyrillic.ps1")
Test-Case "exit 1 - the nested file is found and scanned, not silently skipped" ($res9.ExitCode -eq 1) $res9.Output
Test-Case "reports the nested file by its forward-slash path" ($res9.Output -match 'sub/dir/throw-cyrillic\.ps1:1') $res9.Output

# --- Additional coverage: the shapes the original measurement had to distinguish -------------

Write-Case "here-string with non-ASCII, no BOM - RED (HereStringExpandable is a StringToken too)"
$r4 = New-Fixture "here-string"
Write-FixtureFile $r4 "here.ps1" "`$x = @`"`nprivet mir $(Get-Ru '\u041f\u0440\u0438\u0432\u0435\u0442')`n`"@`n"
$res4 = Invoke-Ps1BomCheck $r4 @("here.ps1")
Test-Case "exit 1 - here-string content is in scope" ($res4.ExitCode -eq 1) $res4.Output
Test-Case "reports the HereStringExpandable kind" ($res4.Output -match '\[HereStringExpandable\]') $res4.Output

Write-Case "non-ASCII after a '#' that is itself inside a string literal - RED (a naive regex would misread the '#' as starting a comment and miss this)"
$r5 = New-Fixture "hash-inside-string"
Write-FixtureFile $r5 "hash.ps1" "Write-Host 'issue #N: $(Get-Ru '\u043f\u0440\u0438\u0432\u0435\u0442')'`n"
$res5 = Invoke-Ps1BomCheck $r5 @("hash.ps1")
Test-Case "exit 1 - the '#' inside the quotes never starts a real comment" ($res5.ExitCode -eq 1) $res5.Output

Write-Case "plain ASCII, no BOM - GREEN (the common, harmless case - most BOM-less files today)"
$r6 = New-Fixture "plain-ascii"
Write-FixtureFile $r6 "plain.ps1" "Write-Host 'hello world'`n"
$res6 = Invoke-Ps1BomCheck $r6 @("plain.ps1")
Test-Case "exit 0 - nothing non-ASCII anywhere" ($res6.ExitCode -eq 0) $res6.Output
Test-Case "reports a clean run" ($res6.Output -match 'ok: no non-ASCII string literal') $res6.Output

Write-Case "two violations in one file - both reported, count is right"
$r7 = New-Fixture "two-violations"
Write-FixtureFile $r7 "two.ps1" "Write-Host '$(Get-Ru '\u043e\u0434\u0438\u043d')'`nWrite-Host 'hello'`nWrite-Host '$(Get-Ru '\u0434\u0432\u0430')'`n"
$res7 = Invoke-Ps1BomCheck $r7 @("two.ps1")
Test-Case "exit 1" ($res7.ExitCode -eq 1) $res7.Output
Test-Case "reports 2 violations" ($res7.Output -match 'no BOM: 2') $res7.Output
Test-Case "reports line 1" ($res7.Output -match 'two\.ps1:1') $res7.Output
Test-Case "reports line 3" ($res7.Output -match 'two\.ps1:3') $res7.Output

Write-Case "non-.ps1 tracked file is ignored even if passed explicitly"
$r8 = New-Fixture "non-ps1-ignored"
Write-FixtureFile $r8 "notes.md" "$(Get-Ru '\u043f\u0440\u0438\u0432\u0435\u0442') $(Get-Ru '\u043c\u0438\u0440')`n"
# clean.ps1 keeps the scan non-empty. Passing ONLY the non-.ps1 file would make the gate scan
# zero files, which is exit 2 - and would prove nothing about the extension
# filter, since a failure for the wrong reason looks the same from the exit code.
Write-FixtureFile $r8 "clean.ps1" "Write-Host 'ascii only'`n"
$res8 = Invoke-Ps1BomCheck $r8 @("notes.md", "clean.ps1")
Test-Case "exit 0 - extension filter excludes it" ($res8.ExitCode -eq 0) $res8.Output
Test-Case "only the .ps1 file was scanned, the .md was not" ($res8.Output -match 'gate=ps1-bom .*candidates=2 scanned=1') $res8.Output

# --- Against the real repository: proves the fix actually shipped, not just the fixtures -----

Write-Case "the real repository is clean (the fix actually landed, not just the fixtures above)"
$resReal = Invoke-Ps1BomCheck $script:RepoRoot @()
Test-Case "exit 0 against the real tracked tree" ($resReal.ExitCode -eq 0) $resReal.Output

Complete-Tests
