# Regression for scripts/lib/gate-scan.ps1.
#
# The library exists to remove one specific indistinguishability: a gate that scanned zero files
# printing the same "ok" as a gate that scanned everything and found nothing. Two things are
# pinned here.
#
# 1. The library's own contract: Assert-GateScanNonEmpty terminates with exit 2 and a named
#    reason on zero, returns silently above zero, and Write-GateScanCount never terminates -
#    that difference is the whole "empty is legal here / empty is a defect here" decision, and
#    it must be a behaviour, not a comment.
#
# 2. The mutation the issue asks for as proof (AC-3), applied to a REAL gate rather than to a
#    toy: a deliberately broken repo root makes a real gate go red instead of green. The gates
#    are invoked with -RepoRoot pointing at a tree that has none of what they scan, which is
#    the same observable state a mass file move produces - the condition under which splitting
#    this repository would otherwise silence them all at once.
#
# The canonical [gate-scan] line is asserted verbatim, not just the exit code: the count is what
# a reader (or a later gate over CI logs) uses to tell "found nothing" from "read nothing", so a
# refactor that keeps the exit code and drops the number has to go red here.

. "$PSScriptRoot\_harness.ps1"

$script:LibPath = Join-Path $script:RepoRoot "scripts\lib\gate-scan.ps1"
$script:FixtureRoot = Join-Path $script:LockRoot "gate-scan-scratch"
New-Item -ItemType Directory -Force -Path $script:FixtureRoot | Out-Null

# Own process, file-redirected output - same reason as every other *.tests.ps1 here: `exit 2`
# inside a dot-sourced function ends the whole process, so the assertion cannot be exercised
# in-process without taking the test runner down with it.
function Invoke-Snippet([string]$body, [string]$outName) {
    $outFile = Get-OutPath $outName
    $p = Start-Child ". '$script:LibPath'; $body" $outFile
    $p.WaitForExit()
    $text = if (Test-Path $outFile) { Get-Content -LiteralPath $outFile -Raw -Encoding UTF8 } else { "" }
    Remove-Item -LiteralPath $outFile -Force -ErrorAction SilentlyContinue
    return [pscustomobject]@{ ExitCode = $p.ExitCode; Output = $text }
}

# Two of the gates exercised below declare `#Requires -Version 7` (gate-canon.md Rule 1), so
# they must be launched under pwsh 7 explicitly rather than under whatever engine is running
# this file - same resolver, same reason, as scripts/tests/windows-only-calls-check.tests.ps1.
function Resolve-Pwsh7ForTest {
    $cmd = Get-Command pwsh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { return $cmd.Source }
    throw "pwsh (PowerShell 7) not found in PATH - two gates exercised here require it (gate-canon.md Rule 1), and this test file cannot exercise them without one (skill dev-process 1.4)."
}
$script:Pwsh7 = Resolve-Pwsh7ForTest

function Invoke-Gate([string]$scriptName, [string]$argLine, [string]$outName, [switch]$Pwsh7Only) {
    $gate = Join-Path $script:RepoRoot ("scripts\" + $scriptName)
    $outFile = Get-OutPath $outName
    $p = if ($Pwsh7Only) {
        Start-Child "& '$gate' $argLine" $outFile -ExePath $script:Pwsh7
    }
    else {
        Start-Child "& '$gate' $argLine" $outFile
    }
    $p.WaitForExit()
    $text = if (Test-Path $outFile) { Get-Content -LiteralPath $outFile -Raw -Encoding UTF8 } else { "" }
    Remove-Item -LiteralPath $outFile -Force -ErrorAction SilentlyContinue
    return [pscustomobject]@{ ExitCode = $p.ExitCode; Output = $text }
}

# --- The library's own contract ---------------------------------------------------------------

Write-Case "Assert-GateScanNonEmpty: zero scanned items is exit 2 with a named reason"
$res1 = Invoke-Snippet "Assert-GateScanNonEmpty -Gate 'sample' -What 'thing(s)' -Candidates 7 -Scanned 0 -Hint 'the tree moved'; Write-Host 'NOT REACHED'" "gate-scan-zero"
Test-Case "exit 2 - could not determine the answer, not a finding and not a pass" ($res1.ExitCode -eq 2) $res1.Output
Test-Case "names the empty scan" ($res1.Output -match 'EMPTY SCAN: gate .sample. examined 0 thing\(s\)') $res1.Output
Test-Case "prints the machine-readable count line" ($res1.Output -match 'gate=sample what=thing\(s\) candidates=7 scanned=0') $res1.Output
Test-Case "reports the candidate/scanned gap explicitly" ($res1.Output -match 'It had 7 candidate\(s\) and resolved none of them') $res1.Output
Test-Case "carries the caller's hint" ($res1.Output -match 'the tree moved') $res1.Output
Test-Case "terminates - nothing after the assertion runs" (-not ($res1.Output -match 'NOT REACHED')) $res1.Output

Write-Case "Assert-GateScanNonEmpty: a non-empty scan prints the count and returns"
$res2 = Invoke-Snippet "Assert-GateScanNonEmpty -Gate 'sample' -What 'thing(s)' -Candidates 7 -Scanned 7; Write-Host 'REACHED'" "gate-scan-nonzero"
Test-Case "exit 0" ($res2.ExitCode -eq 0) $res2.Output
Test-Case "prints the count line" ($res2.Output -match 'gate=sample what=thing\(s\) candidates=7 scanned=7') $res2.Output
Test-Case "does not terminate the caller" ($res2.Output -match 'REACHED') $res2.Output
Test-Case "says nothing about an empty scan" (-not ($res2.Output -match 'EMPTY SCAN')) $res2.Output

Write-Case "Write-GateScanCount: zero is reported, never enforced - the 'empty is legal here' half"
$res3 = Invoke-Snippet "Write-GateScanCount -Gate 'diff-driven' -What 'touched file(s)' -Scanned 0; Write-Host 'REACHED'" "gate-scan-count-zero"
Test-Case "exit 0 - an empty diff is a real result for a diff-driven gate" ($res3.ExitCode -eq 0) $res3.Output
Test-Case "the zero is still visible in the log" ($res3.Output -match 'gate=diff-driven what=touched file\(s\) candidates=n/a scanned=0') $res3.Output
Test-Case "does not terminate the caller" ($res3.Output -match 'REACHED') $res3.Output

# --- AC-3: mutation proof against real gates --------------------------------------------------
#
# An empty directory as -RepoRoot is the mutation: every path the gate resolves is now wrong, in
# exactly the way a mass file move makes them wrong. Before the empty-scan guard each of these
# gates answered "ok" here.

$script:EmptyRoot = Join-Path $script:FixtureRoot "empty-tree"
Remove-Item -LiteralPath $script:EmptyRoot -Recurse -Force -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Force -Path $script:EmptyRoot | Out-Null
# Link-check.ps1's `/**` scope branch now reads its candidates via Get-TrackedFiles
# (`git -C $RepoRoot ls-files`), not a raw filesystem walk - a bare, non-git directory is no
# longer an "empty tree" to it, it is "not a repository at all", which fails closed with its own
# distinct error rather than reaching Assert-GateScanNonEmpty's "scanned=0" path this mutation
# means to exercise. An actual (empty) git repository has zero tracked files for the same reason
# a mass file move would - `git ls-files` returns nothing - so it models the intended mutation
# (the tree moved) instead of a different one (the tree was never a repository).
& git -C $script:EmptyRoot init -q 2>&1 | Out-Null

Write-Case "AC-3 mutation: link-check against a tree where no scope entry resolves"
$m1 = Invoke-Gate "link-check.ps1" "-RepoRoot '$script:EmptyRoot' -BaselinePath '$(Join-Path $script:EmptyRoot 'baseline.json')'" "gate-scan-mut-link"
Test-Case "exit 2, not the old 'ok: no new dangling references'" ($m1.ExitCode -eq 2) $m1.Output
Test-Case "scanned=0 is stated" ($m1.Output -match 'gate=link-check .*scanned=0') $m1.Output

Write-Case "AC-3 mutation: pin-reachability against a tree with no scope directory"
$m2 = Invoke-Gate "pin-reachability-check.ps1" "-RepoRoot '$script:EmptyRoot'" "gate-scan-mut-pin"
Test-Case "exit 2, not the old clean no-op" ($m2.ExitCode -eq 2) $m2.Output
Test-Case "scanned=0 is stated" ($m2.Output -match 'gate=pin-reachability .*scanned=0') $m2.Output

Write-Case "AC-3 mutation: the file-list gates scan nothing when handed an unresolvable path"
$m4 = Invoke-Gate "ps1-bom-check.ps1" "-RepoRoot '$script:EmptyRoot' -Files 'gone/away.ps1'" "gate-scan-mut-bom" -Pwsh7Only
Test-Case "ps1-bom: exit 2 with 1 candidate and 0 scanned" ($m4.ExitCode -eq 2) $m4.Output
Test-Case "ps1-bom: the candidate/scanned gap is in the log" ($m4.Output -match 'gate=ps1-bom .*candidates=1 scanned=0') $m4.Output

$m5 = Invoke-Gate "comment-language-check.ps1" "-RepoRoot '$script:EmptyRoot' -Files 'gone/away.ps1'" "gate-scan-mut-comment"
Test-Case "comment-language: exit 2 with 1 candidate and 0 scanned" ($m5.ExitCode -eq 2) $m5.Output
Test-Case "comment-language: the candidate/scanned gap is in the log" ($m5.Output -match 'gate=comment-language .*candidates=1 scanned=0') $m5.Output

$m6 = Invoke-Gate "mojibake-check.ps1" "-RepoRoot '$script:EmptyRoot' -Files 'gone/away.md'" "gate-scan-mut-mojibake"
Test-Case "mojibake: exit 2 with 1 candidate and 0 scanned" ($m6.ExitCode -eq 2) $m6.Output
Test-Case "mojibake: the candidate/scanned gap is in the log" ($m6.Output -match 'gate=mojibake .*candidates=1 scanned=0') $m6.Output

$m7 = Invoke-Gate "windows-only-calls-check.ps1" "-RepoRoot '$script:EmptyRoot' -Files 'scripts/tests/gone.ps1'" "gate-scan-mut-winonly" -Pwsh7Only
Test-Case "windows-only-calls: exit 2 with 1 candidate and 0 scanned" ($m7.ExitCode -eq 2) $m7.Output
Test-Case "windows-only-calls: the candidate/scanned gap is in the log" ($m7.Output -match 'gate=windows-only-calls .*candidates=1 scanned=0') $m7.Output

Remove-Item -LiteralPath $script:EmptyRoot -Recurse -Force -ErrorAction SilentlyContinue

Complete-Tests
