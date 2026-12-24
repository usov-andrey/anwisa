# The only local check a loop worker runs before handing a change back.
#
# Workers run neither scripts/verify.ps1 nor scripts/verify-incremental.ps1 (both refuse in a
# worker session, scripts/lib/worker-session.ps1): the incremental run measured ~575 s, the same
# as the full one, and CI `verify` is the sole required gate anyway. This script runs, in ONE
# foreground call (no background run, no waits, no polling), only the scripts/tests/*.tests.ps1
# files that match the change:
#   - the changed files themselves when they are tests;
#   - the tests that scripts/lib/incremental-selection.ps1 connects to a changed scripts/ path
#     (naming pair <stem>.ps1 <-> <stem>.tests.ps1, then tests that mention the changed file);
#   - the learned links and the repo-wide invariant tests of scripts/test-selection-links.json,
#     the same data PR verify uses; the diff is the whole repo, so a docs-only change still
#     runs the invariants (e.g. the role-size ceiling);
#   - before any run, a *.tests.ps1 missing from scripts/test-layers.json fails fast.
# The change is the diff of the working tree against the merge-base with -Ref (default
# origin/main) plus untracked files, so uncommitted edits are covered.
#
# Output: failures in full, passes as one count, and a final stamp line for the PR body
# (scripts/verify-evidence-check.ps1 accepts it as the PR's local evidence):
#   tests-head <sha> passed <N> failed <M>      (N, M = test files)
#   tests-head <sha> no-mapped-tests            (nothing maps to the change; exit 0)
# Exit: 0 all mapped tests green or none mapped, 1 a mapped test failed or the run broke.
#
# A CI `verify` failure that the mapped tests should have caught is a mapping defect of this
# script: it is fixed in the mapping, not by restoring a local verify.

[CmdletBinding()]
param(
    [string]$Ref = "origin/main",

    # Test seams (scripts/tests/test-changed.tests.ps1): repo-relative changed paths instead of
    # the git diff, and another tests directory (the run-tests.ps1 -TestsRoot) to select from.
    [string[]]$ChangedPaths,
    [string]$TestsRoot,
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot),

    # The test-layers manifest checked before the run. Default: the repo's own, but
    # only when -TestsRoot is the real tests directory; a fixture -TestsRoot checks nothing
    # unless a manifest is named.
    [string]$ManifestPath
)

$ErrorActionPreference = "Stop"

. (Join-Path $PSScriptRoot "lib\incremental-selection.ps1")
. (Join-Path $PSScriptRoot "lib\git-diff-paths.ps1")
. (Join-Path $PSScriptRoot "lib\git-output.ps1")
. (Join-Path $PSScriptRoot "lib\verify-head-evidence.ps1")

. (Join-Path $PSScriptRoot "lib\test-selection-links.ps1")
. (Join-Path $PSScriptRoot "lib\transient-fixture.ps1")
. (Join-Path $PSScriptRoot "lib\test-layers.ps1")

$script:FixtureTestsRoot = [bool]$TestsRoot
if (-not $TestsRoot) {
    $TestsRoot = Join-Path $PSScriptRoot "tests"
    if (-not $ManifestPath) { $ManifestPath = Get-TestLayerManifestPath -Root $RepoRoot }
}

function Get-ChangedScriptPaths {
    $base = Get-GitOutput @("merge-base", "HEAD", $Ref) $RepoRoot
    if ($base.ExitCode -ne 0 -or $base.Lines.Count -eq 0 -or -not $base.Lines[0]) {
        throw "merge-base HEAD $Ref failed - cannot tell what changed (fetch origin/main): $($base.Lines -join ' ')"
    }
    $diff = Get-GitOutput @("diff", "--name-status", "-M", ([string]$base.Lines[0]).Trim()) $RepoRoot
    if ($diff.ExitCode -ne 0) { throw "git diff failed: $($diff.Lines -join ' ')" }
    $untracked = Get-GitOutput @("ls-files", "--others", "--exclude-standard") $RepoRoot
    $paths = @(Get-RenameAwareChangedPaths -NameStatusLines $diff.Lines)
    if ($untracked.ExitCode -eq 0) { $paths += @($untracked.Lines | Where-Object { $_ }) }
    return @($paths | Select-Object -Unique)
}

# Deliberately narrower than Get-IncrementalTestSelection: its stem-in-text match selected 171 of
# ~300 test files for a verify.ps1 edit. Here: a changed test itself; the <stem>.tests.ps1 pair of a
# changed script; and, only for a changed scripts/lib file WITHOUT such a pair, the tests that name
# its exact file name as a token (a lib is reached by dot-sourcing). A top-level script without a
# pair (verify.ps1 is named by dozens of tests) maps to nothing.
function Get-MappedTests {
    param([string[]]$Changed, [string]$TestsDir)
    $selected = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $unpaired = @()
    foreach ($raw in $Changed) {
        $path = $raw -replace '\\', '/'
        $name = Split-Path $path -Leaf
        if ($name -like '*.tests.ps1') {
            if (Test-Path -LiteralPath (Join-Path $TestsDir $name)) { [void]$selected.Add($name) }
            continue
        }
        if ($name -notlike '*.ps1') { continue }
        $pair = [IO.Path]::GetFileNameWithoutExtension($name) + ".tests.ps1"
        if (Test-Path -LiteralPath (Join-Path $TestsDir $pair)) { [void]$selected.Add($pair) }
        elseif ($path -match '(^|/)scripts/lib/') { $unpaired += $name }
    }
    # The same learned links and invariant tests PR verify selects
    # (scripts/test-selection-links.json, scripts/lib/incremental-selection.ps1).
    if ($Changed.Count -gt 0) {
        foreach ($t in (@(Get-LinkedTestNames -Changed $Changed -TestsDir $TestsDir) + @(Get-InvariantTestNames))) {
            if ($t -and (Test-Path -LiteralPath (Join-Path $TestsDir $t))) { [void]$selected.Add($t) }
        }
    }
    if ($unpaired.Count -gt 0) {
        foreach ($f in @(Get-ChildItem -LiteralPath $TestsDir -Filter "*.tests.ps1" -File)) {
            if ($selected.Contains($f.Name)) { continue }
            $text = [IO.File]::ReadAllText($f.FullName)
            foreach ($n in $unpaired) {
                if ($text -match ('(?<![\w.-])' + [regex]::Escape($n) + '(?![\w-])')) { [void]$selected.Add($f.Name); break }
            }
        }
    }
    return @($selected | Sort-Object)
}

# The light gates (encoding/BOM, comment language, ...) are CI's `light-gates` job: the same
# `verify.ps1 -OnlyLightGates` code, run here in the same foreground call.
# Returns $true when they pass; prints the failing gate lines and returns $false otherwise.
function Invoke-LightGates {
    # They check the repo itself, so a run on a fixture -TestsRoot (the unit-test seam) skips them.
    if ($script:FixtureTestsRoot) { return $true }
    $script = Join-Path $PSScriptRoot "verify.ps1"
    $pwsh = (Get-Process -Id $PID).Path
    $out = Join-Path ([IO.Path]::GetTempPath()) ("test-changed-lg-{0}.out" -f [guid]::NewGuid().ToString("N"))
    Write-Host "test-changed: running the light gates (verify.ps1 -OnlyLightGates)"
    & $pwsh -NoProfile -File $script -OnlyLightGates *> $out
    $code = $LASTEXITCODE
    $lines = @(Get-Content -LiteralPath $out -ErrorAction SilentlyContinue)
    Remove-Item -LiteralPath $out -Force -ErrorAction SilentlyContinue
    if ($code -eq 0) {
        Write-Host "test-changed: light gates passed" -ForegroundColor Green
        return $true
    }
    $lines | ForEach-Object { Write-Host $_ }
    Write-Host "test-changed: LIGHT GATES FAILED (exit $code); see the gate name and message above" -ForegroundColor Red
    return $false
}

try {
    $changed = if ($PSBoundParameters.ContainsKey('ChangedPaths')) { @($ChangedPaths) } else { @(Get-ChangedScriptPaths) }
    $head = Get-CurrentVerifyHeadEvidence -RepoRoot $RepoRoot
    Write-Host ("test-changed: {0} changed path(s)" -f $changed.Count)

    # CI verify throws in its first minute on a test file missing from the
    # layers manifest; fail the same way here, before any Pester run.
    if ($ManifestPath) {
        $layerProblems = @(Get-TestLayerProblems -Entries @(Read-TestLayerManifest -Path $ManifestPath) `
                -ExistingFiles @(Get-ChildItem -LiteralPath $TestsRoot -Filter "*.tests.ps1" -File | Where-Object { -not (Test-TransientFixtureName -Name $_.Name) } | Select-Object -ExpandProperty Name))
        if ($layerProblems.Count -gt 0) {
            throw ("scripts/test-layers.json is incomplete (CI verify would fail in its first minute):`n  - " + ($layerProblems -join "`n  - "))
        }
    }

    $selection = @()
    if ($changed.Count -gt 0) {
        $selection = @(Get-MappedTests -Changed $changed -TestsDir $TestsRoot)
    }

    if ($selection.Count -eq 0) {
        Write-Host "test-changed: no test maps to the change; CI verify is the gate"
        if (-not (Invoke-LightGates)) { exit 1 }
        Write-Host (New-TestsHeadStamp -Sha $head.Sha -NoMappedTests)
        exit 0
    }

    Write-Host ("test-changed: running {0} test file(s): {1}" -f $selection.Count, ($selection -join ", "))
    if ($head.Dirty -eq "yes") {
        Write-Host "test-changed: WARNING dirty tree under docs/ or scripts/ - commit first, then rerun, so the stamp describes the head you push." -ForegroundColor Yellow
    }

    $runTests = Join-Path $PSScriptRoot "tests\run-tests.ps1"
    $pwsh = (Get-Process -Id $PID).Path
    $lines = [System.Collections.Generic.List[string]]::new()
    $savedOnly = $env:ANWISA_VERIFY_ONLY_FILES
    try {
        $env:ANWISA_VERIFY_ONLY_FILES = ($selection -join "`n")
        & $pwsh -NoProfile -File $runTests -TestsRoot $TestsRoot *>&1 | ForEach-Object {
            $line = "$_"
            $lines.Add($line)
            Write-Host $line
        }
        $runExit = $LASTEXITCODE
    }
    finally {
        if ($null -eq $savedOnly) { Remove-Item -LiteralPath Env:ANWISA_VERIFY_ONLY_FILES -ErrorAction SilentlyContinue }
        else { $env:ANWISA_VERIFY_ONLY_FILES = $savedOnly }
    }

    # run-tests.ps1 ends a red run with a header line then one "  - <file>" per failed file.
    $failed = @()
    $inFailed = $false
    foreach ($line in $lines) {
        # Current English header, plus the legacy Russian header without a non-ASCII literal.
        if ($line -match '^INFRA TESTS FAILED:\s*$' -or
            $line -match '^\S.*\p{IsCyrillic}{2} \p{IsCyrillic}{6}:\s*$') { $inFailed = $true; continue }
        if ($inFailed -and $line -match '^\s+-\s+(?<f>\S+)\s*$') { $failed += $Matches['f'] }
    }
    if ($runExit -ne 0 -and $failed.Count -eq 0) { $failed = @("run-tests.ps1 exit $runExit") }
    $passed = [Math]::Max(0, $selection.Count - $failed.Count)

    if ($failed.Count -gt 0) {
        Write-Host ("test-changed: FAILED {0}: {1}" -f $failed.Count, ($failed -join ", ")) -ForegroundColor Red
        Write-Host (New-TestsHeadStamp -Sha $head.Sha -Passed $passed -Failed $failed.Count)
        exit 1
    }
    Write-Host ("test-changed: {0} test file(s) passed" -f $passed) -ForegroundColor Green
    if (-not (Invoke-LightGates)) { exit 1 }
    Write-Host (New-TestsHeadStamp -Sha $head.Sha -Passed $passed -Failed 0)
    exit 0
}
catch {
    Write-Host "test-changed.ps1 failed: $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}
