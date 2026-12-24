# Regression: run-tests.ps1's own -MaxParallel throttles how many *.tests.ps1
# FILES run at once, never the OS process count a single wide file fans out to on its own
# account. scripts/lib/test-throttle.ps1's own header records the live measurement: two files
# - run-tests-crash-cleanup-sweep-isolation.tests.ps1 (live-measured peak 29-30 descendant
# processes) and verify-staged-batch-coverage-isolation.tests.ps1 (peak 20-21) - each unfold
# into that many OS processes from a SINGLE throttle slot, independent of -MaxParallel's own
# value. No top-level slot count can bound that fan-out; what CAN be bounded is the SUM of that
# peak with a concurrently-running neighbor (the actual mechanism behind an observed `uptime`
# load average of 12.70) - by never letting one of these two run inside the same batch as anything
# else. run-tests.ps1 fixes this by pulling both names out of the throttled batch and running
# them in their own sequential pre-pass before the ordinary batch starts (see that script's own
# $script:WideFileNames comments).
#
# This file used to prove the split above by running the real run-tests.ps1 end to
# end via -OnlyFiles against the two REAL wide files plus two real fast companions - which meant
# every verify run paid for both wide files' own expensive fan-out a SECOND time (197s of this
# file's own 262.9s), purely to observe two marker lines in captured console output. The
# sequencing logic being proven here (scripts/tests/run-tests.ps1's own $script:WideFileNames
# match, further down in that script) is a pure FILE-NAME decision - it never inspects what a
# file actually does - so a cheap fixture carrying the exact same four names exercises the
# identical code path (same "== <name>" header, sequential-pre-pass banner, and parallel-run
# file-count banner lines, same red-on-break behavior) without doing any of the real work. The genuine
# wide files still run for real, once, as part of the ordinary tier under scripts/tests/ itself -
# nothing here reduces THEIR coverage; this file never re-measures their live descendant-process
# peak either (that number, and why a permanent automated case for it was rejected as unreliable
# under this repo's own shared-machine contention, is recorded in scripts/lib/test-throttle.ps1's
# own header and scripts/tests/test-throttle.tests.ps1's own header - the same reasoning applies
# here unchanged, so it is not re-argued).
#
# scripts/tests/run-tests.ps1's own -TestsRoot parameter (added for exactly this purpose) is what makes this possible: it scans an arbitrary directory for *.tests.ps1 files
# instead of always scanning its own $PSScriptRoot, while still dot-sourcing its own lib
# dependencies from its real location. The 4 fixture files below live under
# scripts/tests/fixtures/wide-file-sequencing/ - a subdirectory the real run-tests.ps1's own
# (non-recursive) scan of scripts/tests/ never sees, so they add no duplicate-named file to the
# ordinary tier.
#
# AC-2: whether the canonical wide-file NAME list itself is correct - i.e. that
# scripts/tests/run-tests.ps1's own $script:WideFileNames still names exactly these two real
# files - is checked separately, below, as a cheap static read of that script's source. That is
# deliberately NOT a side effect of the fixture run above: the fixture proves the sequencing
# MECHANISM works for whatever names are configured; this second check proves the CONFIGURED
# names are still the right ones. Conflating the two (as the earlier version of this file did,
# by using the real files themselves as both "the names under test" and "the fixture") is exactly
# what made the real wide files look load-bearing for the sequencing check when they were not.

. "$PSScriptRoot\_harness.ps1"

$script:RunTestsScript = Join-Path $PSScriptRoot "run-tests.ps1"
$script:FixtureRoot = Join-Path $PSScriptRoot "fixtures\wide-file-sequencing"
$script:WideFileA = "run-tests-crash-cleanup-sweep-isolation.tests.ps1"
$script:WideFileB = "verify-staged-batch-coverage-isolation.tests.ps1"
$script:NormalFileA = "gh-output-encoding-single-source.tests.ps1"
$script:NormalFileB = "platform-detection-single-source.tests.ps1"

Write-Case "run-tests.ps1's own wide-file name list still names exactly the two real wide files"

# A cheap static read, not an execution - this is the "is the CONFIGURED list still correct"
# half; the fixture run further down is the "does the MECHANISM still work for whatever list is
# configured" half. Matches the literal `$script:WideFileNames = @( ... )` block in
# run-tests.ps1 and pulls out its quoted string entries - narrow on purpose (this is checking
# that exact declaration, not any array anywhere in the file).
$runTestsSource = Get-Content -LiteralPath $script:RunTestsScript -Raw -Encoding UTF8
$listMatch = [regex]::Match($runTestsSource, '(?s)\$script:WideFileNames\s*=\s*@\((.*?)\)')
Test-Case "run-tests.ps1 still declares `$script:WideFileNames" $listMatch.Success (
    "expected a `"`$script:WideFileNames = @( ... )`" declaration in $script:RunTestsScript; none found"
)

if ($listMatch.Success) {
    $declaredNames = @([regex]::Matches($listMatch.Groups[1].Value, '"([^"]+)"') | ForEach-Object { $_.Groups[1].Value })
    $expectedNames = @($script:WideFileA, $script:WideFileB)
    $sameSet = $declaredNames.Count -eq $expectedNames.Count -and
        -not (Compare-Object $declaredNames $expectedNames)
    Test-Case "the declared list names exactly $($expectedNames -join ', ')" $sameSet (
        "declared: $($declaredNames -join ', '); expected: $($expectedNames -join ', ') - if this " +
        "changed on purpose, this file's fixture names below (and the checked-in files under " +
        "scripts/tests/fixtures/wide-file-sequencing/) need to change with it"
    )
}

Write-Case "a mixed -OnlyFiles selection (2 wide-named fixtures + 2 fast fixtures) runs green end to end"

$outPath = Get-OutPath "wide-file-sequencing"
$cmd = "& '$script:RunTestsScript' -TestsRoot '$script:FixtureRoot' -OnlyFiles @('$script:WideFileA','$script:WideFileB','$script:NormalFileA','$script:NormalFileB')"
$proc = Start-Child $cmd $outPath
# The fixtures under scripts/tests/fixtures/wide-file-sequencing/ report one trivial
# check each and do no real work - this run finishes in low single-digit seconds on a quiet
# machine, nothing like the real wide files' own tens-of-seconds-to-minutes fan-out. The 900s
# budget below predates the fixtures (it was sized for the REAL wide files' contended-machine
# worst case, see the historical note further down) and is left generous rather than re-tuned
# tight against the new, much smaller expected runtime - "a limit that trips on a legitimate
# busy run is worse than no limit", and there is no cost to leaving headroom here now that the
# run itself is cheap.
#
# Historical sizing note (before the fixtures, kept for provenance): a review first bounded this
# with Wait-ChildBounded instead of a bare `.WaitForExit()`. The original 300s was then raised to
# 900s (300s * 3, reusing scripts/verify-budget.md's own multiplier) after two
# independent reproductions clocked the REAL wide files at ~303s under this repo's own
# documented shared-machine contention (up to 80-85 concurrent pwsh.exe processes from other
# agent sessions). That contention-driven number no longer describes what this line waits on -
# it is kept as an unchanged, generous ceiling rather than lowered, since the switch to fixtures
# already removed the cost this budget used to have to cover.
$wait = Wait-ChildBounded -Proc $proc -TimeoutSeconds 900
if ($wait.TimedOut) {
    Write-Host ("[timeout] $script:RunTestsScript under test did not finish within {0}s - force-stopped" -f $wait.ElapsedSeconds) -ForegroundColor Red
}
$proc.Refresh()
$exitCode = $proc.ExitCode
$text = if (Test-Path -LiteralPath $outPath) { Get-Content -LiteralPath $outPath -Raw -Encoding UTF8 } else { "" }
Remove-Item -LiteralPath $outPath -ErrorAction SilentlyContinue

Test-Case "the mixed run exits 0" ($exitCode -eq 0) "exit=$exitCode; output tail: $(if ($text.Length -gt 1200) { $text.Substring($text.Length - 1200) } else { $text })"

Write-Case "both wide-named fixtures are named in their own sequential pre-pass, not silently folded into the ordinary batch"

$prePassPattern = [regex]::Escape("== sequential pass of wide files")
Test-Case "the pre-pass marker line is present" (
    $text -match $prePassPattern
) "expected a line naming the wide-file pre-pass; none found in captured output"

$prePassLine = (($text -split "`r?`n") | Where-Object { $_ -match $prePassPattern }) -join "`n"
Test-Case "the pre-pass marker line names both wide files" (
    $prePassLine -match [regex]::Escape($script:WideFileA) -and $prePassLine -match [regex]::Escape($script:WideFileB)
) "expected the marker line itself to name both $script:WideFileA and $script:WideFileB; found: $prePassLine"

foreach ($wideName in @($script:WideFileA, $script:WideFileB)) {
    $headerPattern = "(?m)^== $([regex]::Escape($wideName))\s*$"
    Test-Case "'$wideName' has its own '== <name>' section in the output" (
        $text -match $headerPattern
    ) "expected a standalone '== $wideName' section header; none found"
}

Write-Case "the ordinary parallel batch's own reported file count excludes the 2 wide-named fixtures (2 of the 4 selected, not 4)"

# run-tests.ps1 only prints this line from the parallel branch (canParallel -eq $true); with 2
# normal files selected and this repo requiring pwsh 7+, that branch is the one taken here. A
# match reporting 4 files (or any count other than 2) would mean the wide-named fixtures leaked
# back into the throttled batch this fix exists to keep them out of.
Test-Case "the parallel-batch line reports exactly 2 files, not 4" (
    $text -match "parallel run: 2 files"
) "expected '== parallel run: 2 files, throttle=...'; output tail: $(if ($text.Length -gt 800) { $text.Substring($text.Length - 800) } else { $text })"

Complete-Tests
