# Regression for scripts/worklog-format-check.ps1: added/changed files under
# reviews/, proposals/ must follow the format skill dev-process's
# session-logs.md documents. Runs the real check against a scratch git repo - never this
# project's own reviews/proposals, most of which predate the gate (documented debt,
# explicitly out of scope).
#
# worklogs/ dropped from the target set: fixtures below
# use reviews/ in place of the old worklogs/ examples for the generic filename/BOM/first-line/
# ceiling rules - those rules are shared across every target directory, reviews/ already had its
# own dedicated ceiling case, and nothing here tests worklogs/-specific behavior any more since
# the gate no longer scans it.

. "$PSScriptRoot\_harness.ps1"

$script:Scratch = Join-Path $script:LockRoot "worklog-format-scratch"

function Invoke-GitScratch([string]$argsLine) {
    $ErrorActionPreference = 'Continue'
    Push-Location $script:Scratch
    try {
        $out = Invoke-Expression "git $argsLine 2>&1"
        return $out
    }
    finally { Pop-Location }
}

function New-Fixture {
    if (Test-Path $script:Scratch) { Remove-Item -Recurse -Force $script:Scratch }
    New-Item -ItemType Directory -Force -Path (Join-Path $script:Scratch "scripts") | Out-Null
    Copy-Item (Join-Path $script:RepoRoot "scripts\worklog-format-check.ps1") `
        (Join-Path $script:Scratch "scripts\worklog-format-check.ps1")

    Invoke-GitScratch "init --quiet" | Out-Null
    Invoke-GitScratch "config user.email test@example.com" | Out-Null
    Invoke-GitScratch "config user.name test" | Out-Null
    New-Item -ItemType Directory -Force -Path (Join-Path $script:Scratch "reviews") | Out-Null
    Set-Content -LiteralPath (Join-Path $script:Scratch "reviews\.gitkeep") -Value "" -Encoding ASCII
    Invoke-GitScratch "add -A" | Out-Null
    Invoke-GitScratch "commit --quiet -m base" | Out-Null
    Invoke-GitScratch "branch -m main" | Out-Null
    Invoke-GitScratch "remote add origin ." | Out-Null
    Invoke-GitScratch "update-ref refs/remotes/origin/main main" | Out-Null
}

function Write-Utf8NoBom([string]$path, [string]$content) {
    $dir = Split-Path -Parent $path
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $enc = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($path, $content, $enc)
}

function Invoke-Check {
    $outFile = Get-OutPath "worklog-format"
    $script = Join-Path $script:Scratch "scripts\worklog-format-check.ps1"
    $p = Start-Child "& '$script' -Root '$($script:Scratch)'" $outFile
    $p.WaitForExit()
    $text = if (Test-Path $outFile) { Get-Content -LiteralPath $outFile -Raw -Encoding UTF8 } else { "" }
    return [pscustomobject]@{ ExitCode = $p.ExitCode; Output = $text }
}

Write-Case "a well-formed, untracked worklog file: passes"
New-Fixture
Write-Utf8NoBom (Join-Path $script:Scratch "reviews\2026-08-14T1000-testagent.md") "Review. Not required reading.`n`n# Review`n"
$r = Invoke-Check
Test-Case "exit 0" ($r.ExitCode -eq 0) $r.Output
Test-Case "reports 1 target file" ($r.Output -match '(?m):\s*1\s*$') $r.Output

Write-Case "wrong first line: fails"
New-Fixture
Write-Utf8NoBom (Join-Path $script:Scratch "reviews\2026-08-14T1000-testagent.md") "Just some notes`n"
$r = Invoke-Check
Test-Case "exit 1" ($r.ExitCode -eq 1) $r.Output
Test-Case "names the first-line problem" ($r.Output -match 'first line must be exactly one of') $r.Output

Write-Case "BOM in the file: fails"
New-Fixture
$bomBytes = [byte[]](0xEF, 0xBB, 0xBF) + [System.Text.Encoding]::UTF8.GetBytes("Review. Not required reading.`n")
[System.IO.File]::WriteAllBytes((Join-Path $script:Scratch "reviews\2026-08-14T1000-testagent.md"), $bomBytes)
$r = Invoke-Check
Test-Case "exit 1" ($r.ExitCode -eq 1) $r.Output
Test-Case "names the BOM" ($r.Output -match 'UTF-8 BOM') $r.Output

Write-Case "non-ASCII filename: fails"
New-Fixture
# A Cyrillic word ("agent") built from code points, so this file stays ASCII.
$cyrillicAgent = [regex]::Unescape('\u0430\u0433\u0435\u043d\u0442')
Write-Utf8NoBom (Join-Path $script:Scratch "reviews\2026-08-14T1000-$cyrillicAgent.md") "Review. Not required reading.`n"
$r = Invoke-Check
Test-Case "exit 1" ($r.ExitCode -eq 1) $r.Output
Test-Case "names the filename problem" ($r.Output -match 'not ASCII-only') $r.Output

Write-Case "filename does not start with a date: fails"
New-Fixture
Write-Utf8NoBom (Join-Path $script:Scratch "reviews\testagent-notes.md") "Review. Not required reading.`n"
$r = Invoke-Check
Test-Case "exit 1" ($r.ExitCode -eq 1) $r.Output
Test-Case "names the date-prefix problem" ($r.Output -match 'start with a date') $r.Output

Write-Case "over the 8,000-character ceiling: fails"
New-Fixture
$long = "Review. Not required reading.`n" + ("x" * 8100)
Write-Utf8NoBom (Join-Path $script:Scratch "reviews\2026-08-14T1000-testagent.md") $long
$r = Invoke-Check
Test-Case "exit 1" ($r.ExitCode -eq 1) $r.Output
Test-Case "names the ceiling" ($r.Output -match '8,000-character ceiling') $r.Output

# Rule: proposals/** is exempt from the ceiling and only
# from the ceiling. These cases pin both halves of that - the exemption itself, and that it did
# not leak into reviews/, or into the other three rules for proposals/.
Write-Case "proposals/ is exempt from the ceiling"
New-Fixture
$longProposal = "Proposal. Not required reading.`n" + ("x" * 30000)
Write-Utf8NoBom (Join-Path $script:Scratch "proposals\2026-08-21-contract.md") $longProposal
$r = Invoke-Check
Test-Case "exit 0 (a 30k-character proposal is allowed)" ($r.ExitCode -eq 0) $r.Output

Write-Case "the proposals/ exemption covers the ceiling and nothing else"
New-Fixture
$longBadProposal = "# Not the mandatory first line`n" + ("x" * 30000)
Write-Utf8NoBom (Join-Path $script:Scratch "proposals\undated-contract.md") $longBadProposal
$r = Invoke-Check
Test-Case "exit 1" ($r.ExitCode -eq 1) $r.Output
Test-Case "still names the date-prefix problem" ($r.Output -match 'start with a date') $r.Output
Test-Case "still names the first-line problem" ($r.Output -match 'first line must be exactly one of') $r.Output
Test-Case "does not name the ceiling" (-not ($r.Output -match '8,000-character ceiling')) $r.Output

Write-Case "reviews/ keeps the ceiling (the exemption is proposals/ only)"
New-Fixture
$longReview = "Review. Not required reading.`n" + ("x" * 30000)
Write-Utf8NoBom (Join-Path $script:Scratch "reviews\2026-08-21-review.md") $longReview
$r = Invoke-Check
Test-Case "exit 1" ($r.ExitCode -eq 1) $r.Output
Test-Case "names the ceiling" ($r.Output -match '8,000-character ceiling') $r.Output

Write-Case "CRLF checkout does not push an under-ceiling file over the ceiling"
New-Fixture
$firstLine = "Review. Not required reading."
$bodyLine = ("y" * 38)
$numLines = 200
$linesArr = @($firstLine) + (1..$numLines | ForEach-Object { $bodyLine })
$lfContent = ($linesArr -join "`n") + "`n"
if ($lfContent.Length -ge 8000) { throw "test fixture LF length is not under the ceiling - adjust `$numLines/`$bodyLine" }
$crlfContent = $lfContent -replace "`n", "`r`n"
if ($crlfContent.Length -le 8000) { throw "test fixture CRLF length is not over the ceiling - adjust `$numLines/`$bodyLine" }
$crlfBytes = [System.Text.Encoding]::UTF8.GetBytes($crlfContent)
[System.IO.File]::WriteAllBytes((Join-Path $script:Scratch "reviews\2026-08-14T1000-testagent.md"), $crlfBytes)
$r = Invoke-Check
Test-Case "exit 0 (LF-normalized length is what's measured, not the CRLF checkout)" ($r.ExitCode -eq 0) $r.Output

Write-Case "CRLF checkout still fails a file genuinely over the ceiling once normalized"
New-Fixture
$overLfContent = "Review. Not required reading.`n" + ("x" * 8100)
$overCrlfContent = $overLfContent -replace "`n", "`r`n"
$overCrlfBytes = [System.Text.Encoding]::UTF8.GetBytes($overCrlfContent)
[System.IO.File]::WriteAllBytes((Join-Path $script:Scratch "reviews\2026-08-14T1000-testagent.md"), $overCrlfBytes)
$r = Invoke-Check
Test-Case "exit 1 (normalization doesn't mask a real overflow)" ($r.ExitCode -eq 1) $r.Output
Test-Case "names the ceiling" ($r.Output -match '8,000-character ceiling') $r.Output

Write-Case "a file outside reviews/proposals: ignored even if malformed"
New-Fixture
Write-Utf8NoBom (Join-Path $script:Scratch "docs\notes.md") "not a valid first line at all`n"
$r = Invoke-Check
Test-Case "exit 0 (out of scope)" ($r.ExitCode -eq 0) $r.Output

# Mutant coverage for the worklogs/ narrowing itself: the
# case above (docs/notes.md) does not exercise $TargetDirs at all - it would pass identically
# whether or not "worklogs" is still in that list. This one puts a file precisely where the
# removed entry used to scan: if a future edit accidentally restores "worklogs" to
# $TargetDirs, this malformed file gets caught and the check goes red (exit 1) instead of the
# exit 0 asserted here.
Write-Case "a file under worklogs/: ignored even if malformed (worklogs/ dropped from `$TargetDirs)"
New-Fixture
Write-Utf8NoBom (Join-Path $script:Scratch "worklogs\2026-08-14T1000-testagent.md") "not a valid first line at all`n"
$r = Invoke-Check
Test-Case "exit 0 (worklogs/ is no longer a target directory)" ($r.ExitCode -eq 0) $r.Output

Write-Case "an already-committed, unchanged file with bad format: not re-checked (ratchet)"
New-Fixture
Write-Utf8NoBom (Join-Path $script:Scratch "reviews\2026-08-01-old-review.md") "no formula here`n"
Invoke-GitScratch "add -A" | Out-Null
Invoke-GitScratch "commit --quiet -m 'legacy debt'" | Out-Null
Invoke-GitScratch "update-ref refs/remotes/origin/main main" | Out-Null
$r = Invoke-Check
Test-Case "exit 0 (pre-existing file untouched by this diff)" ($r.ExitCode -eq 0) $r.Output

Complete-Tests
