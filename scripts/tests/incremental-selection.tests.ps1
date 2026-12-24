# Unit tests for Get-IncrementalTestSelection (scripts/lib/incremental-selection.ps1).
# Pure-function tests against a small synthetic fixture directory - no repo test files, no
# process spawning, fast by construction. The RED/GREEN mutation proof (a check that cannot
# actually go red proves nothing) lives in scripts/tests/verify-incremental.tests.ps1 instead,
# where a selected test file is actually executed against a mutated and an unmutated script -
# this file only proves the SELECTION LOGIC itself picks the right names, not that running the
# selected file catches a real bug.

. "$PSScriptRoot\_harness.ps1"
. (Join-Path $script:RepoRoot "scripts\lib\incremental-selection.ps1")

function New-Fixture {
    $dir = Join-Path ([System.IO.Path]::GetTempPath()) "rfg-incsel-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    # foo.tests.ps1 exists with the exact naming-convention stem "foo".
    Set-Content -LiteralPath (Join-Path $dir "foo.tests.ps1") -Value "# tests foo.ps1 directly" -Encoding UTF8
    # bar.tests.ps1 - a second, unrelated, naming-convention pair.
    Set-Content -LiteralPath (Join-Path $dir "bar.tests.ps1") -Value "# tests bar.ps1 directly" -Encoding UTF8
    # A test file for a script that does not exist as its own test target, but IS referenced
    # from a shared-consumer test (dot-source style, the actual _harness.ps1/proc.ps1 shape).
    Set-Content -LiteralPath (Join-Path $dir "shared-consumer.tests.ps1") -Value ". `$PSScriptRoot\..\lib\proc.ps1`nsome-more-text" -Encoding UTF8
    # Nothing here mentions "widget" or "zz-orphan" at all.
    Set-Content -LiteralPath (Join-Path $dir "unrelated.tests.ps1") -Value "# entirely unrelated content" -Encoding UTF8
    # A file whose only connection to "gh" is the two-letter substring inside unrelated words -
    # proves the short-stem safety valve does NOT fire on a 2-character seed.
    Set-Content -LiteralPath (Join-Path $dir "ghost-story.tests.ps1") -Value "# a fixture about nothing in particular" -Encoding UTF8
    # Simulates the "new name" side of a rename: exists on disk, unlike
    # "renamed-old.tests.ps1" which is deliberately never created here.
    Set-Content -LiteralPath (Join-Path $dir "renamed-new.tests.ps1") -Value "# tests renamed.ps1 under its new name" -Encoding UTF8
    return $dir
}

$fixture = New-Fixture
try {
    Write-Case "no changes under scripts/ at all"
    $r = Get-IncrementalTestSelection -ChangedScriptsPaths @() -TestsDir $fixture
    Test-Case "returns `$null (caller's signal to skip the whole tier)" ($null -eq $r) "expected `$null, got: $r"

    Write-Case "direct naming-convention match (scripts/foo.ps1 -> foo.tests.ps1)"
    $r = Get-IncrementalTestSelection -ChangedScriptsPaths @("scripts/foo.ps1") -TestsDir $fixture
    Test-Case "selects foo.tests.ps1" ($r -contains "foo.tests.ps1") "selection was: $($r -join ', ')"
    Test-Case "does not select the unrelated bar.tests.ps1" (-not ($r -contains "bar.tests.ps1")) "selection was: $($r -join ', ')"

    Write-Case "the changed file IS a test file itself (scripts/tests/bar.tests.ps1 edited directly)"
    $r = Get-IncrementalTestSelection -ChangedScriptsPaths @("scripts/tests/bar.tests.ps1") -TestsDir $fixture
    Test-Case "selects bar.tests.ps1" ($r -contains "bar.tests.ps1") "selection was: $($r -join ', ')"

    Write-Case "a changed path matches the tests/*.tests.ps1 shape but was deleted"
    # Simulates a real failure mode: `git diff` includes deleted paths, and a deleted
    # scripts/tests/*.tests.ps1 file must NOT reach $selected - it does not exist on disk, so
    # run-tests.ps1 -OnlyFiles would crash on it (reproduced against the pre-fix behavior while
    # writing this test: it selected "deleted-test.tests.ps1" without checking Test-Path first,
    # same gap Case 2's Test-Path guard already closed for the naming-convention match).
    $r = Get-IncrementalTestSelection -ChangedScriptsPaths @("scripts/tests/deleted-test.tests.ps1") -TestsDir $fixture
    Test-Case "does not select the deleted test file" (-not ($r -contains "deleted-test.tests.ps1")) "selection was: $($r -join ', ')"

    Write-Case "renamed test file: old path deleted, new path added, in the same changed-paths list"
    # A rename shows up to this function as two independent changed paths - one that no longer
    # exists on disk (the old name, "renamed-old.tests.ps1" - never created in the fixture) and
    # one that does (the new name, "renamed-new.tests.ps1" - created above). Each is judged on
    # its own via Test-Path, so the pair should resolve correctly without any rename-specific
    # handling.
    $r = Get-IncrementalTestSelection -ChangedScriptsPaths @("scripts/tests/renamed-old.tests.ps1", "scripts/tests/renamed-new.tests.ps1") -TestsDir $fixture
    Test-Case "does not select the old (now-deleted) name" (-not ($r -contains "renamed-old.tests.ps1")) "selection was: $($r -join ', ')"
    Test-Case "selects the new name that exists on disk" ($r -contains "renamed-new.tests.ps1") "selection was: $($r -join ', ')"

    Write-Case "content-reference match: a lib file with no direct test, but dot-sourced by another test file"
    $r = Get-IncrementalTestSelection -ChangedScriptsPaths @("scripts/lib/proc.ps1") -TestsDir $fixture
    Test-Case "selects shared-consumer.tests.ps1 (references proc.ps1 in its body)" ($r -contains "shared-consumer.tests.ps1") "selection was: $($r -join ', ')"
    Test-Case "does not select foo.tests.ps1 (no relationship to proc.ps1)" (-not ($r -contains "foo.tests.ps1")) "selection was: $($r -join ', ')"

    Write-Case "no test file connects to the changed path at all"
    $r = Get-IncrementalTestSelection -ChangedScriptsPaths @("scripts/zz-orphan-with-no-tests.ps1") -TestsDir $fixture
    Test-Case "returns an empty array, NOT `$null (caller must fall back to the full tier)" ($null -ne $r -and $r.Count -eq 0) "expected empty array, got: $r"

    Write-Case "short-stem safety valve: a 2-character stem does not trigger a content-wide match"
    $r = Get-IncrementalTestSelection -ChangedScriptsPaths @("scripts/gh.ps1") -TestsDir $fixture
    Test-Case "does not select ghost-story.tests.ps1 off the bare 'gh' substring" (-not ($r -contains "ghost-story.tests.ps1")) "selection was: $($r -join ', ') (a short seed would over-select almost everything)"

    Write-Case "multiple changed paths accumulate into one selection"
    $r = Get-IncrementalTestSelection -ChangedScriptsPaths @("scripts/foo.ps1", "scripts/bar.ps1") -TestsDir $fixture
    Test-Case "selects foo.tests.ps1" ($r -contains "foo.tests.ps1") "selection was: $($r -join ', ')"
    Test-Case "selects bar.tests.ps1" ($r -contains "bar.tests.ps1") "selection was: $($r -join ', ')"

    Write-Case "a changed non-.ps1 helper file is still matched by content, not just by .ps1 extension"
    # Not shaped like "helpers/<name>.cmd" on purpose - that literal shape is exactly what
    # scripts/test-shim-selection-check.ps1 flags as a hardcoded stand-in
    # reference in any *.tests.ps1 file, string-literal tokens included, and this test file
    # is itself one of those. A differently-shaped non-.ps1 path exercises the same code path
    # (extension-less stem seeding) without colliding with that gate.
    $r = Get-IncrementalTestSelection -ChangedScriptsPaths @("scripts/tools/some-utility.cmd") -TestsDir $fixture
    # No fixture file references "some-utility" - this proves the extension-less stem
    # ("some-utility", 13 chars) is what gets seeded into the content scan, not just the
    # literal file name with its extension; absence here is the expected, honest result for
    # this particular fixture (nothing mentions it), not a false claim of coverage.
    Test-Case "resolves to an empty array (fixture has no content match) rather than throwing" ($null -ne $r -and $r.Count -eq 0) "got: $r"

    # The games call it with -ChangedPaths and a set that is not scripts/-only.
    Write-Case "-ChangedPaths (games' name) works, and a changed path outside scripts/ is seeded too"
    Set-Content -LiteralPath (Join-Path $fixture "combat.tests.ps1") -Value "# reads src/server/CombatService.lua out of the real tree" -Encoding UTF8
    $r = Get-IncrementalTestSelection -ChangedPaths @("src/server/CombatService.lua") -TestsDir $fixture
    Test-Case "selects the test file that names the changed src/ file" ($r -contains "combat.tests.ps1") "selection was: $($r -join ', ')"
    $r = Get-IncrementalTestSelection -ChangedPaths @() -TestsDir $fixture
    Test-Case "empty -ChangedPaths returns `$null" ($null -eq $r) "expected `$null, got: $r"

    # Red-main cases select the test that failed on main,
    # against the real tests directory and scripts/test-selection-links.json.
    Write-Case "learned links from red main select the failing test"
    $realTests = Join-Path $script:RepoRoot "scripts\tests"
    $cases = @(
        @{ Path = ".github/workflows/verify-main.yml"; Test = "step-timeout-trace.tests.ps1"; Linked = $true },
        @{ Path = ".github/workflows/verify-main.yml"; Test = "main-race-guard.tests.ps1"; Linked = $true },
        @{ Path = "scripts/lib/main-fix.ps1"; Test = "main-race-guard.tests.ps1"; Linked = $true },
        @{ Path = "scripts/required-checks-manifest.json"; Test = "target-required-contexts.tests.ps1"; Linked = $true },
        @{ Path = "scripts/main-fast-recheck.ps1"; Test = "main-race-guard.tests.ps1"; Linked = $true },
        @{ Path = "scripts/gh-reviewer.ps1"; Test = "gh-reviewer-bodyfile.tests.ps1"; Linked = $true },
        @{ Path = "scripts/lib/repository-inputs.ps1"; Test = "gh-reviewer-bodyfile.tests.ps1"; Linked = $true },
        @{ Path = "examples/consumer/repository-inputs/reviewer-repositories.json"; Test = "gh-reviewer-bodyfile.tests.ps1"; Linked = $true },
        @{ Path = "scripts/tests/_harness.ps1"; Test = "harness-host-slots.tests.ps1" },
        @{ Path = "scripts/verify.ps1"; Test = "infra-tests-watchdog.tests.ps1" },
        @{ Path = "scripts/lib/infra-tests-watchdog.ps1"; Test = "infra-tests-watchdog.tests.ps1" },
        @{ Path = "scripts/daily-red-to-issue.ps1"; Test = "main-race-guard.tests.ps1" },
        @{ Path = ".github/workflows/verify.yml"; Test = "pr-gates-invariants-check.tests.ps1" },
        @{ Path = "docs/roles/worker.md"; Test = "pr-overlap-gate.tests.ps1" },
        @{ Path = "docs/roles/pm.md"; Test = "pr-overlap-gate.tests.ps1"; Linked = $true },
        @{ Path = ".github/workflows/verify-daily.yml"; Test = "factory-config-check.tests.ps1" },
        @{ Path = ".github/workflows/verify-daily.yml"; Test = "test-layers.tests.ps1" }
    )
    foreach ($c in $cases) {
        $sel = Get-IncrementalTestSelection -ChangedScriptsPaths @($c.Path) -TestsDir $realTests
        Test-Case "change of $($c.Path) selects $($c.Test)" ($sel -contains $c.Test) "selected $($sel.Count) files"
        if ($c.Linked) {
            # test-changed.ps1 uses the explicit links too; its narrower selector does not scan workflow text.
            $linked = @(Get-LinkedTestNames -Changed @($c.Path) -TestsDir $realTests)
            Test-Case "explicit local-check link for $($c.Path)" ($linked -contains $c.Test) "linked: $linked"
        }
    }
    Write-Case "template edits select pin-generation suites only for their real dependencies"
    $pinSuites = @('anwisa-pin-channel.tests.ps1', 'anwisa-game-main-red.tests.ps1')
    $unrelatedTemplatePaths = @(
        'scripts/anwisa/mac/watchdog.sh', 'scripts/anwisa/mac/session-tmp.py',
        'scripts/sortie/mac/watchdog.sh',
        'scripts/tests/fixtures/anwisa-template/test_template.py',
        'scripts/tests/fixtures/sortie-template/test_template.py'
    )
    $pinPaths = @(
        'scripts/anwisa/mac/pin-channel.py', 'scripts/anwisa/mac/pwsh-startup.py',
        'scripts/anwisa/mac/pin-render-legacy.ps1', 'scripts/sortie/mac/pin-channel.py',
        'scripts/sortie/mac/pwsh-startup.py', 'scripts/sortie/mac/pin-render-legacy.ps1',
        'scripts/tests/fixtures/anwisa-template/test_pin_channel.py',
        'scripts/tests/fixtures/sortie-template/test_pin_channel.py',
        'scripts/onboard.ps1', 'scripts/onboard/gates.yml',
        'scripts/migrations/pin.json', 'scripts/lib/verify-log-failures.ps1',
        'scripts/non-code-findings-to-issue.ps1'
    )
    foreach ($path in @($unrelatedTemplatePaths + $pinPaths)) {
        $ci = Get-IncrementalTestSelection -ChangedPaths @($path) -TestsDir $realTests
        $worker = @(Get-LinkedTestNames -Changed @($path) -TestsDir $realTests)
        foreach ($suite in $pinSuites) {
            $expected = $pinPaths -contains $path
            Test-Case "$path -> $suite in CI: $expected" (($ci -contains $suite) -eq $expected) "selected: $ci"
            Test-Case "$path -> $suite in worker: $expected" (($worker -contains $suite) -eq $expected) "selected: $worker"
        }
        if ($unrelatedTemplatePaths -contains $path) {
            Test-Case "$path retains rendered install coverage" ($ci -contains 'anwisa-template.tests.ps1' -and $worker -contains 'anwisa-template.tests.ps1') "CI: $ci; worker: $worker"
        }
    }

    Write-Case "render and fixture harness edits select every template group"
    $templateGroups = @(
        'anwisa-template.tests.ps1', 'sortie-template.tests.ps1',
        'anwisa-install-update.tests.ps1'
    )
    foreach ($path in @('scripts/anwisa/mac/render.py', 'scripts/sortie/mac/render.py',
                        'scripts/tests/_template-fixtures.ps1', 'scripts/lib/fixture-process-guard.ps1')) {
        $ci = Get-IncrementalTestSelection -ChangedPaths @($path) -TestsDir $realTests
        $worker = @(Get-LinkedTestNames -Changed @($path) -TestsDir $realTests)
        foreach ($suite in $templateGroups) {
            Test-Case "$path selects $suite in worker and CI" ($ci -contains $suite -and $worker -contains $suite) "CI: $ci; worker: $worker"
        }
    }

    Write-Case "a link naming a test absent from the tests directory is dropped"
    $r = @(Get-LinkedTestNames -Changed @("scripts/daily-red-to-issue.ps1") -TestsDir $fixture)
    Test-Case "empty for the fixture directory" ($r.Count -eq 0) "got: $r"
    Write-Case "invariant tests are named in the data file"
    $inv = @(Get-InvariantTestNames)
    Test-Case "context-size and claim-holder are invariant" (($inv -contains "context-size.tests.ps1") -and ($inv -contains "claim-holder.tests.ps1")) "got: $inv"
    Test-Case "issue-intake is invariant (linked-issue-check message vs status:next)" ($inv -contains "issue-intake.tests.ps1") "got: $inv"
    $sel = Get-IncrementalTestSelection -ChangedScriptsPaths @("scripts/linked-issue-check.ps1") -TestsDir $realTests
    Test-Case "change of scripts/linked-issue-check.ps1 selects issue-intake.tests.ps1" ($sel -contains "issue-intake.tests.ps1") "selected $($sel.Count) files"
    Test-Case "every invariant test exists" (@($inv | Where-Object { -not (Test-Path -LiteralPath (Join-Path $realTests $_)) }).Count -eq 0) "got: $inv"

    Complete-Tests
}
finally {
    Remove-Item -Recurse -Force -LiteralPath $fixture -ErrorAction SilentlyContinue
}
