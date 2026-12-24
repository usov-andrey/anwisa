# Regression for _harness.ps1's own top-of-file call to Set-GhOutputEncoding
# (scripts/lib/proc.ps1).
#
# Context: an earlier change deleted scripts/tests/pr-hygiene.tests.ps1, and with it the
# file's codepage block - the only check that forced console codepage 866/437 in a CHILD
# process, loaded the REAL _harness.ps1 inside that child, and mutation-provably proved
# Set-GhOutputEncoding's call there (scripts/lib/proc.ps1:37's catch-clause comment now names
# this file, not the deleted one) decodes a native process's captured UTF-8 stdout correctly.
# That change's other half - the pr-overlap-check comparison logic pr-hygiene.tests.ps1 also carried
# - moved intact into scripts/tests/pr-overlap-check.tests.ps1, but that file never had a
# codepage block of its own, so nothing carried the codepage proof forward. This file restores
# it as a standalone check that does not depend on any workflow YAML (GitHub Actions workflows
# are out of scope for restoration) or on any single caller script.
#
# Fixture: a throwaway git repo built fresh in $script:LockRoot, holding one commit whose file
# content is Cyrillic - not any commit from this project's real history, which the i18n gate
# keeps translating comments out of, and would make this file's fixture text a
# moving target it does not control.

. "$PSScriptRoot\_harness.ps1"

$script:HarnessCodepageProbe = Join-Path $PSScriptRoot "helpers\probe-harness-codepage.ps1"

# Same shape as stale-review-check.tests.ps1's New-GitRepo: a real `git init` in its own temp
# directory, not this project's real object store.
function New-CyrillicFixtureRepo {
    $dir = Join-Path $script:LockRoot ("harness-codepage-fixture-" + [guid]::NewGuid().ToString("N").Substring(0, 8))
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $relPath = "cyrillic.txt"
    # Cyrillic built from code points (no literal Cyrillic in tracked files): "Task holder: codepage 866/437 check for _harness.ps1".
    $text = [regex]::Unescape('\u0414\u0435\u0440\u0436\u0430\u0442\u0435\u043b\u044c \u0437\u0430\u0434\u0430\u0447\u0438: \u043f\u0440\u043e\u0432\u0435\u0440\u043a\u0430 \u043a\u043e\u0434\u043e\u0432\u043e\u0439 \u0441\u0442\u0440\u0430\u043d\u0438\u0446\u044b 866/437 \u0434\u043b\u044f _harness.ps1')
    Push-Location $dir
    try {
        & git init --quiet | Out-Null
        & git config user.email "harness-codepage-tests@example.invalid" | Out-Null
        & git config user.name "harness-codepage-tests" | Out-Null
        # No BOM: git/gh write plain UTF-8, and a BOM in front of the content would make this
        # fixture decode differently from the real thing this check exists to guard.
        [System.IO.File]::WriteAllText((Join-Path $dir $relPath), $text, (New-Object System.Text.UTF8Encoding($false)))
        & git add $relPath | Out-Null
        & git commit --quiet -m "fixture" | Out-Null
    }
    finally { Pop-Location }
    $commit = (& git -C $dir rev-parse HEAD).Trim()
    return [pscustomobject]@{ Dir = $dir; Commit = $commit; RelPath = $relPath; Text = $text }
}

# Runs the probe as an isolated CHILD PROCESS whose OWN [Console]::OutputEncoding starts at
# $codepage, independent of whatever codepage THIS process (the test runner) happens to run
# under - same model as the deleted probe-workflow-step-under-codepage.ps1.
function Invoke-HarnessLoadUnderCodepage([int]$codepage, [pscustomobject]$fixture) {
    $outFile = Get-OutPath ("harness-cp-" + $codepage)
    $cmd = "[Console]::OutputEncoding = [System.Text.Encoding]::GetEncoding($codepage); " +
    "& '$script:HarnessCodepageProbe' -FixtureRepoDir '$($fixture.Dir)' -Commit '$($fixture.Commit)' -RelPath '$($fixture.RelPath)'"
    $p = Start-Child $cmd $outFile
    # Bounded, not a bare `.WaitForExit()` - the identical unbounded "spawn +
    # blocking wait" shape already fixed at every other Start-Child call
    # site in this suite (see _harness.ps1's own Wait-ChildBounded header). 120s matches
    # run-tests-crash-cleanup.tests.ps1's own Case 3 budget for an equally trivial, single
    # probe-script child.
    $wait = Wait-ChildBounded -Proc $p -TimeoutSeconds 120
    if ($wait.TimedOut) {
        Write-Host ("[timeout] $script:HarnessCodepageProbe under test (codepage $codepage) did not finish within {0}s - force-stopped" -f $wait.ElapsedSeconds) -ForegroundColor Red
    }
    $p.Refresh()
    $text = if (Test-Path $outFile) { Get-Content -LiteralPath $outFile -Raw -Encoding UTF8 } else { $null }
    if ($null -eq $text) { $text = "" }
    return [pscustomobject]@{ ExitCode = $p.ExitCode; Output = $text.Trim() }
}

Write-Case "_harness.ps1's own Set-GhOutputEncoding call decodes correctly under codepage 866/437"

Register-LegacyCodePagesIfNeeded
$fixture = New-CyrillicFixtureRepo

foreach ($codepage in @(866, 437)) {
    $result = Invoke-HarnessLoadUnderCodepage $codepage $fixture
    Test-Case "codepage $codepage : _harness.ps1 loaded inside the child, native git-show capture still decodes the Cyrillic fixture correctly" (
        ($result.ExitCode -eq 0) -and ($result.Output -eq $fixture.Text)
    ) "expected exit 0 and output [$($fixture.Text)]; got exit=$($result.ExitCode) output=[$($result.Output)]"
}

Complete-Tests
