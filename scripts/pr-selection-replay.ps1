# Replays the "select tests by changed files" rule over past `verify.yml` pull_request runs,
# so the owner can see, before the rule is switched on, what it would have
# skipped. Read-only: fetches run metadata/logs through `gh` and commits through `git fetch`;
# it changes nothing in the repository and never touches CI.
#
# Method (one paragraph so the number can be reproduced):
#   1. Every `pull_request` run of verify.yml created in [-Since, -Until) is listed.
#   2. Per distinct head SHA the changed paths are `git diff --name-status -M <merge-base with
#      origin/main> <sha>` and the tests dir is that SHA's own scripts/tests, so the selection
#      is computed against the tests that existed then.
#   3. The selection is the production one: Get-IncrementalTestSelection
#      (scripts/lib/incremental-selection.ps1) + the touches-scripts / skip / full rule of
#      Get-VerifyAutoScope (scripts/lib/verify-scope.ps1), re-stated below because that
#      function reads HEAD and the working tree instead of a SHA.
#   4. For every red run the failed items are parsed from its log (the infra-tier failure
#      marker = test files, the gate failure marker = gates; both Russian, from
#      scripts/data/daily-red-strings.json). A red caused by a gate, or by a
#      throw before scripts/tests, does not depend on which tests are selected: it is counted as
#      "unaffected". A failed test file is "kept" when it is in the selection (or the selection
#      falls back to the full set), "MISSED" otherwise.
#   5. Seconds per test file are the median of the `[timing] stage=scripts/tests/<f> seconds=`
#      lines across the downloaded logs.
#
# Output: a JSON file (-OutFile) and a Markdown summary on stdout.

[CmdletBinding()]
param(
    [string]$Since = "2026-09-15",
    [string]$Until = "2026-09-30",
    [string]$Repo,
    [string]$CacheDir,
    [string]$OutFile,
    # >0: also follow reverse references between non-test scripts (A dot-sources/calls B, B
    # changed => A counts as changed) up to this many hops before selecting. 0 = production rule.
    [int]$ClosureDepth = 0
)

$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
if (-not $Repo) {
    . (Join-Path $PSScriptRoot 'lib/supplier-repo.ps1')
    $Repo = Get-AnwisaSupplierRepo
}
if (-not $CacheDir) { $CacheDir = Join-Path ([System.IO.Path]::GetTempPath()) "pr-selection-replay" }
New-Item -ItemType Directory -Force -Path $CacheDir | Out-Null

. (Join-Path $PSScriptRoot "lib/incremental-selection.ps1")
. (Join-Path $PSScriptRoot "lib/git-diff-paths.ps1")
. (Join-Path $PSScriptRoot "lib/verify-scope.ps1")
. (Join-Path $PSScriptRoot "lib/verify-log-failures.ps1")

$strings = Get-Content -LiteralPath (Join-Path $PSScriptRoot "data/daily-red-strings.json") -Raw -Encoding UTF8 | ConvertFrom-Json

function Get-Median([double[]]$Values) {
    if ($Values.Count -eq 0) { return 0 }
    $s = @($Values | Sort-Object)
    $m = [int][Math]::Floor($s.Count / 2)
    if ($s.Count % 2) { return $s[$m] }
    return ($s[$m - 1] + $s[$m]) / 2
}

$runsJson = gh run list --repo $Repo --workflow verify.yml --event pull_request --limit 1000 --json databaseId,conclusion,createdAt,headSha,headBranch,displayTitle
$runs = @($runsJson | ConvertFrom-Json | Where-Object {
        [datetime]$_.createdAt -ge [datetime]$Since -and [datetime]$_.createdAt -lt [datetime]$Until -and $_.conclusion -in 'success', 'failure'
    })

# Logs and timings: red runs only (a green run's log is not needed for attribution).
$timings = @{}
$logs = @{}
foreach ($run in ($runs | Where-Object conclusion -eq 'failure')) {
    $f = Join-Path $CacheDir "$($run.databaseId).log"
    if (-not (Test-Path $f)) { gh run view $run.databaseId --repo $Repo --log-failed > $f 2> $null }
    $logs[$run.databaseId] = @(Get-Content -LiteralPath $f -Encoding UTF8)
}
# Timings come from every log in the cache (not only this window's), so a narrow -Since/-Until
# window still gets a full-suite median.
foreach ($cached in (Get-ChildItem -LiteralPath $CacheDir -Filter '*.log')) {
    foreach ($l in (Get-Content -LiteralPath $cached.FullName -Encoding UTF8)) {
        if ((Remove-VerifyLogPrefix $l) -match '^\[timing\] stage=scripts/tests/(\S+) seconds=([\d.]+)') {
            if (-not $timings.ContainsKey($Matches[1])) { $timings[$Matches[1]] = [System.Collections.Generic.List[double]]::new() }
            $timings[$Matches[1]].Add([double]::Parse($Matches[2], [cultureinfo]::InvariantCulture))
        }
    }
}
$median = @{}
foreach ($k in $timings.Keys) { $median[$k] = Get-Median $timings[$k].ToArray() }

Push-Location $root
try {
    git fetch -q origin main 2>$null
    $selCache = @{}
    $shas = @($runs | Select-Object -ExpandProperty headSha -Unique)
    foreach ($sha in $shas) {
        $have = $false
        git cat-file -e "$sha^{commit}" 2>$null
        if ($LASTEXITCODE -eq 0) { $have = $true }
        else {
            git fetch -q origin $sha 2>$null
            if ($LASTEXITCODE -eq 0) { $have = $true }
        }
        if (-not $have) { $selCache[$sha] = [pscustomobject]@{ Ok = $false } ; continue }
        $mb = (git merge-base $sha origin/main 2>$null)
        if (-not $mb) { $selCache[$sha] = [pscustomobject]@{ Ok = $false }; continue }
        $status = @(git diff --name-status -M $mb $sha 2>$null)
        $changed = @(Get-RenameAwareChangedPaths -NameStatusLines $status | ForEach-Object { $_ -replace '\\', '/' } | Sort-Object -Unique)
        $tree = Join-Path $CacheDir ("tree-" + $sha.Substring(0, 12))
        if (-not (Test-Path (Join-Path $tree "scripts"))) {
            # One archive per SHA (not one `git show` per file): ~250 files x ~200 SHAs.
            if (Test-Path "$tree.partial") { Remove-Item -Recurse -Force "$tree.partial" }
            New-Item -ItemType Directory -Force -Path "$tree.partial" | Out-Null
            $tarFile = "$tree.tar"
            git archive --format=tar -o $tarFile $sha scripts 2>$null
            tar -xf $tarFile -C "$tree.partial" 2>$null
            Remove-Item -Force $tarFile -ErrorAction SilentlyContinue
            Move-Item -LiteralPath "$tree.partial" -Destination $tree
        }
        $tmp = Join-Path $tree "scripts/tests"
        $directChanged = @($changed)
        if ($ClosureDepth -gt 0) { $changed = @(Expand-ReverseDependencies -Changed $changed -ScriptsDir (Join-Path $tree "scripts") -Depth $ClosureDepth) }
        $total = @(Get-ChildItem -LiteralPath $tmp -Filter '*.tests.ps1').Count
        $sel = Get-IncrementalTestSelection -ChangedScriptsPaths $changed -TestsDir $tmp
        # Same ceiling as the live PR path: above it, direct guards only, then the first N.
        if ($ClosureDepth -gt 0 -and @($sel).Count -gt $script:PrInfraMaxSelected) {
            $sel0 = Get-IncrementalTestSelection -ChangedScriptsPaths $directChanged -TestsDir $tmp
            if ($null -ne $sel0 -and @($sel0).Count -gt 0) { $sel = $sel0; $changed = $directChanged }
        }
        if (@($sel).Count -gt $script:PrInfraMaxSelected) { $sel = @($sel | Sort-Object | Select-Object -First $script:PrInfraMaxSelected) }
        $touchesScripts = [bool](@($changed | Where-Object { $_ -match '^scripts/' }).Count)
        $guards = if ($null -ne $sel) { @($sel) } else { @() }
        # Same three-way rule as Get-VerifyAutoScope: scripts/ touched and nothing mapped -> full;
        # scripts/ untouched and nothing mapped -> skip the tier. (An empty diff is 'skipped' too.)
        $mode = if ($guards.Count -gt 0) { 'narrowed' } elseif ($touchesScripts) { 'full-fallback' } else { 'skipped' }
        $selCache[$sha] = [pscustomobject]@{ Ok = $true; Changed = $changed.Count; Total = $total; Mode = $mode; Selected = $guards }
    }
}
finally { Pop-Location }

$rows = foreach ($run in $runs) {
    $s = $selCache[$run.headSha]
    $seconds = $null
    if ($s.Ok) {
        $seconds = switch ($s.Mode) {
            'narrowed' { ($s.Selected | ForEach-Object { if ($median.ContainsKey($_)) { $median[$_] } else { 0 } } | Measure-Object -Sum).Sum }
            'skipped' { 0 }
            default { ($median.Values | Measure-Object -Sum).Sum }
        }
    }
    $gates = @(); $tests = @(); $verdict = 'green'; $missed = @()
    if ($run.conclusion -eq 'failure') {
        $lines = $logs[$run.databaseId]
        $gates = @(Get-VerifyLogFailedItems $lines $strings.markerGates)
        $tests = @(Get-VerifyLogFailedItems $lines $strings.markerInfraTier)
        if ($tests.Count -eq 0) { $verdict = 'unaffected-by-selection' }
        elseif (-not $s.Ok) { $verdict = 'unknown-commit-gone' }
        elseif ($s.Mode -eq 'full-fallback') { $verdict = 'kept-full-fallback' }
        else {
            $missed = @($tests | Where-Object { $_ -notin $s.Selected })
            $verdict = if ($missed.Count -gt 0) { 'MISSED' } else { 'kept' }
        }
    }
    [pscustomobject]@{
        Run = $run.databaseId; Branch = $run.headBranch; Sha = $run.headSha; Conclusion = $run.conclusion
        Changed = if ($s.Ok) { $s.Changed } else { $null }; Mode = if ($s.Ok) { $s.Mode } else { 'n/a' }
        Selected = if ($s.Ok) { @($s.Selected).Count } else { $null }; Total = if ($s.Ok) { $s.Total } else { $null }
        SelectedSeconds = $seconds; Verdict = $verdict; FailedGates = $gates; FailedTests = $tests
        MissedTests = $missed; SelectedNames = if ($s.Ok) { $s.Selected } else { @() }
    }
}

if ($OutFile) { $rows | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $OutFile -Encoding UTF8 }

$ok = @($rows | Where-Object { $_.Mode -ne 'n/a' })
$red = @($rows | Where-Object Conclusion -eq 'failure')
"runs=$($rows.Count) red=$($red.Count) with-commit=$($ok.Count)"
"selection modes: " + (($ok | Group-Object Mode | ForEach-Object { "$($_.Name)=$($_.Count)" }) -join ' ')
$avgSel = ($ok | Where-Object Mode -eq 'narrowed' | Measure-Object Selected -Average).Average
"narrowed runs: mean selected tests = $([Math]::Round($avgSel,1))"
"mean selected seconds per run (all modes) = $([Math]::Round(($ok | Measure-Object SelectedSeconds -Average).Average,0)) ; full set = $([Math]::Round(($median.Values | Measure-Object -Sum).Sum,0)) s"
"median selected seconds per run = $([Math]::Round((Get-Median @($ok | ForEach-Object { [double]$_.SelectedSeconds })),0))"
"red verdicts: " + (($red | Group-Object Verdict | ForEach-Object { "$($_.Name)=$($_.Count)" }) -join ' ')
foreach ($m in ($red | Where-Object Verdict -eq 'MISSED')) {
    "MISSED run=$($m.Run) branch=$($m.Branch) sha=$($m.Sha.Substring(0,10)) tests=$($m.MissedTests -join ',') changed=$($m.Changed)"
}
