# Regression for scripts/verify-evidence-check.ps1.
#
# Classic harness style (Test-Case/Write-Case), not Pester: this script's public interface is
# a single exit code driven off a PR body string and the PR's actual head sha, same shape
# scripts/tests/gate-removal-notice-check.tests.ps1 already tests its own gate script with. No
# `gh` call at all: -HeadSha/-Body together bypass it entirely (the script's own contract), so
# this file drives the real script as a real child process with no network and no PR number
# that has to exist.
#
# This file did not exist when the gate's first version was reviewed (finding 2): the comment at
# scripts/verify-evidence-check.ps1's own -HeadSha/-Body param block already named it as the
# place these seams get exercised, but nothing had exercised them yet - a wrong mapping in the
# script's own `switch` (exit code <-> status) would have gone unnoticed by every other test in
# this repo, since scripts/tests/verify-head-evidence.tests.ps1 only tests the pure library
# functions the script calls, never the script's own exit codes.

. "$PSScriptRoot\_harness.ps1"

$script:CheckScript = Join-Path $script:RepoRoot "scripts\verify-evidence-check.ps1"

function Invoke-EvidenceCheck([string]$HeadSha, [string]$Body, [switch]$AllowMissing) {
    $outFile = Get-OutPath "verify-evidence-check"
    $extra = if ($AllowMissing) { " -AllowMissing" } else { "" }
    $cmd = "& '$script:CheckScript' -PRNumber 999 -HeadSha '$HeadSha' -Body '$($Body -replace "'", "''")'$extra"
    $p = Start-Child $cmd $outFile
    $p.WaitForExit()
    return [pscustomobject]@{
        ExitCode = $p.ExitCode
        Output   = Get-Content -LiteralPath $outFile -Raw -ErrorAction SilentlyContinue
    }
}

# ================================================================================================
Write-Case "exit 0 (fresh): stamp names the actual head, dirty=no"
$r0 = Invoke-EvidenceCheck -HeadSha "abc123" -Body "verify-head: abc123 dirty=no"
Test-Case "exit code is 0" ($r0.ExitCode -eq 0) "exit=$($r0.ExitCode) out=[$($r0.Output)]"
Test-Case "output says OK" ($r0.Output -match "OK:") "out=[$($r0.Output)]"

Write-Case "exit 1 (missing): body carries no verify-head stamp at all"
$r1 = Invoke-EvidenceCheck -HeadSha "abc123" -Body "This PR fixes a thing. No evidence line here."
Test-Case "exit code is 1" ($r1.ExitCode -eq 1) "exit=$($r1.ExitCode) out=[$($r1.Output)]"
Test-Case "output says FAIL and names the missing stamp" ($r1.Output -match "FAIL" -and $r1.Output -match "verify-head") "out=[$($r1.Output)]"

Write-Case "exit 2 (stale): stamp's sha does not match the actual head - the recorded stale-evidence shape"
$r2 = Invoke-EvidenceCheck -HeadSha "newsha999" -Body "verify-head: oldsha111 dirty=no"
Test-Case "exit code is 2" ($r2.ExitCode -eq 2) "exit=$($r2.ExitCode) out=[$($r2.Output)]"
Test-Case "output says FAIL and names both shas" ($r2.Output -match "FAIL" -and $r2.Output -match "oldsha111" -and $r2.Output -match "newsha999") "out=[$($r2.Output)]"

Write-Case "exit 3 (dirty): sha matches, but the stamped run was dirty=yes"
$r3 = Invoke-EvidenceCheck -HeadSha "abc123" -Body "verify-head: abc123 dirty=yes"
Test-Case "exit code is 3" ($r3.ExitCode -eq 3) "exit=$($r3.ExitCode) out=[$($r3.Output)]"
Test-Case "output says FAIL" ($r3.Output -match "FAIL") "out=[$($r3.Output)]"

Write-Case "exit 3 (dirty): sha matches, but the stamped run's dirty flag is unknown - review finding 1, never read as fresh"
$r3b = Invoke-EvidenceCheck -HeadSha "abc123" -Body "verify-head: abc123 dirty=unknown"
Test-Case "exit code is 3, not 0 (an unreadable answer is never a clean one)" ($r3b.ExitCode -eq 3) "exit=$($r3b.ExitCode) out=[$($r3b.Output)]"
Test-Case "output says FAIL" ($r3b.Output -match "FAIL") "out=[$($r3b.Output)]"

Write-Case "exit 4 (usage error): no -HeadSha resolvable and -GhPath names a tool that does not exist"
$outFile4 = Get-OutPath "verify-evidence-check-usage-error"
# Body given (satisfies one half of the override pair), HeadSha withheld - forces the real-gh
# fallback path (Resolve-GhExe). -GhPath points at a path Test-Path rejects outright, so that
# function throws immediately (no process spawned, no hang) - this fixture proves the usage-
# error path fails closed with exit 4, not that a real `gh` call itself failed.
$missingGh = Join-Path $script:LockRoot "this-gh-does-not-exist.exe"
$cmd4 = "& '$script:CheckScript' -PRNumber 999 -Body 'verify-head: abc123 dirty=no' -GhPath '$($missingGh -replace "'", "''")' -RepoRoot '$($script:RepoRoot -replace "'", "''")'"
$p4 = Start-Child $cmd4 $outFile4
$p4.WaitForExit()
$r4 = [pscustomobject]@{
    ExitCode = $p4.ExitCode
    Output   = Get-Content -LiteralPath $outFile4 -Raw -ErrorAction SilentlyContinue
}
Test-Case "exit code is 4" ($r4.ExitCode -eq 4) "exit=$($r4.ExitCode) out=[$($r4.Output)]"
Test-Case "output names the missing gh path" ($r4.Output -match "gh") "out=[$($r4.Output)]"

Write-Case "sha comparison stays case-insensitive through the real script, not only the library function"
$rCase = Invoke-EvidenceCheck -HeadSha "ABCDEF1" -Body "verify-head: abcdef1 dirty=no"
Test-Case "exit code is 0" ($rCase.ExitCode -eq 0) "exit=$($rCase.ExitCode) out=[$($rCase.Output)]"

# Cases of the golden copy verify-line-sha-check.tests.ps1, now covered here.
$fullHead = "0123456789abcdef"

Write-Case "verify line with the full head sha is fresh (no verify-head stamp needed)"
$rl1 = Invoke-EvidenceCheck -HeadSha $fullHead -Body "text`nverify: fast 12/12 41s $fullHead"
Test-Case "exit code is 0" ($rl1.ExitCode -eq 0) "exit=$($rl1.ExitCode) out=[$($rl1.Output)]"

Write-Case "verify line with a 7-character head prefix is fresh"
$rl2 = Invoke-EvidenceCheck -HeadSha $fullHead -Body "verify: slow 3/3 120s 0123456"
Test-Case "exit code is 0" ($rl2.ExitCode -eq 0) "exit=$($rl2.ExitCode) out=[$($rl2.Output)]"

Write-Case "verify line with an old sha is stale (exit 2)"
$rl3 = Invoke-EvidenceCheck -HeadSha $fullHead -Body "verify: fast 12/12 41s ffffffffffff"
Test-Case "exit code is 2" ($rl3.ExitCode -eq 2) "exit=$($rl3.ExitCode) out=[$($rl3.Output)]"
Test-Case "output names staleness" ($rl3.Output -match "stale") "out=[$($rl3.Output)]"

Write-Case "verify line with a sha shorter than 7 characters is stale"
$rl4 = Invoke-EvidenceCheck -HeadSha $fullHead -Body "verify: fast 1/1 1s 0123"
Test-Case "exit code is 2" ($rl4.ExitCode -eq 2) "exit=$($rl4.ExitCode) out=[$($rl4.Output)]"

Write-Case "verify line not of the shape is malformed (exit 6)"
$rl5 = Invoke-EvidenceCheck -HeadSha $fullHead -Body "verify: fast all green"
Test-Case "exit code is 6" ($rl5.ExitCode -eq 6) "exit=$($rl5.ExitCode) out=[$($rl5.Output)]"
Test-Case "output names the shape" ($rl5.Output -match "not of the shape") "out=[$($rl5.Output)]"

Write-Case "one good and one old verify line - red"
$rl6 = Invoke-EvidenceCheck -HeadSha $fullHead -Body "verify: fast 1/1 1s 0123456`nverify: slow 1/1 1s abcdef0"
Test-Case "exit code is 2" ($rl6.ExitCode -eq 2) "exit=$($rl6.ExitCode) out=[$($rl6.Output)]"

Write-Case "-AllowMissing: a body with no evidence line passes"
$rl7 = Invoke-EvidenceCheck -HeadSha $fullHead -Body "Closes #53`nsome description" -AllowMissing
Test-Case "exit code is 0" ($rl7.ExitCode -eq 0) "exit=$($rl7.ExitCode) out=[$($rl7.Output)]"

Write-Case "-AllowMissing does not excuse a stale verify line"
$rl8 = Invoke-EvidenceCheck -HeadSha $fullHead -Body "verify: fast 1/1 1s abcdef0" -AllowMissing
Test-Case "exit code is 2" ($rl8.ExitCode -eq 2) "exit=$($rl8.ExitCode) out=[$($rl8.Output)]"

Write-Case "-AllowMissing does not excuse a stale verify-head stamp"
$rl9 = Invoke-EvidenceCheck -HeadSha "newsha999" -Body "verify-head: oldsha111 dirty=no" -AllowMissing
Test-Case "exit code is 2" ($rl9.ExitCode -eq 2) "exit=$($rl9.ExitCode) out=[$($rl9.Output)]"

Complete-Tests
