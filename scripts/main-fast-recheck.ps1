#Requires -Version 7
# Fast re-check of a red main.
#
# verify-main.yml runs this before its normal scoped verify. When the latest verdict run of the
# workflow is a failure, the failed test files of that run (the `verify-main-log` artifact the red
# run uploaded) are run alone on the new tip - minutes, not the whole scoped verify. If they pass,
# the workflow publishes the green `verify-main-hourly` status that releases the red-main merge hold, then
# runs the normal verify; a normal verify that fails on another test turns main red again as usual.
#
#   -Action Find   Prints `files=<a.tests.ps1,b.tests.ps1>` (to $GITHUB_OUTPUT when set): the failed
#                  test files of the latest failed verdict run, or `files=` when there is nothing to
#                  re-check. A cancelled run is no verdict. A failed item that is not a test file
#                  (a gate, a lint) cannot be re-proven by tests alone, so then nothing is re-checked
#                  and the normal verify decides.
#   -Action Run    Runs scripts/tests/run-tests.ps1 on -Files; exit code is its exit code.
#   -Action Decide The re-run plan of THIS run's red first verify: prints `timedout=` and `files=`.
#                  No -ExitFile on disk = the verify step was killed by its own step limit (timedout=true, a red
#                  verdict, no re-run). Otherwise `files=` lists the failed test files of -LogPath: the re-run on the
#                  same sha repeats only them, never the whole verify, so both runs fit the job limit. `files=`
#                  empty (a gate or lint failed, or no item could be read) = no re-run, the red stands.
#
# Fails loudly (throws) when `gh` fails.

[CmdletBinding()]
param(
    [ValidateSet("Find", "Run", "Decide")][string]$Action,
    [string]$LogPath,
    [string]$ExitFile,
    [string]$Repo,
    [string]$GhPath,
    [string]$StartDir,
    [string]$CurrentRunId,
    [string]$WorkflowFile = "verify-main.yml",
    [string]$ArtifactName = "verify-main-log",
    [string]$Files
)

$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot

. "$PSScriptRoot\lib\gh-encoding.ps1"
. "$PSScriptRoot\lib\gh.ps1"
. "$PSScriptRoot\lib\verify-log-failures.ps1"

# Pure: the test files to re-run from a verify log, or @() when any failed item is not a test file
# or nothing failed. The same markers daily-red-to-issue.ps1 reads.
function Get-FastRecheckFiles {
    param([string[]]$Lines, [string[]]$Markers, [string]$AggregatePrefix)
    $items = [System.Collections.Generic.List[string]]::new()
    foreach ($file in @(Get-VerifyLogFailedTestFiles -Lines $Lines)) { $items.Add($file) }
    foreach ($marker in $Markers) {
        foreach ($name in @(Get-VerifyLogFailedItems -Lines $Lines -Marker $marker)) {
            # The aggregate "infra tier failed" line is not an item; the files above it are.
            if ($AggregatePrefix -and $name -like ($AggregatePrefix + '*')) { continue }
            if (-not $items.Contains($name)) { $items.Add($name) }
        }
    }
    if ($items.Count -eq 0) { return @() }
    foreach ($i in $items) { if ($i -notmatch '^[\w.\-]+\.tests\.ps1$') { return @() } }
    return $items.ToArray()
}

# Pure: the run whose verdict counts - the newest completed run that is not cancelled.
function Get-LatestVerdictRun {
    param($Runs, [string]$CurrentRunId)
    $v = @($Runs | Where-Object { "$($_.id)" -ne "$CurrentRunId" -and $_.status -eq "completed" -and $_.conclusion -in @("success", "failure") } |
            Sort-Object { [datetime]$_.created_at } -Descending)
    if ($v.Count -eq 0) { return $null }
    return $v[0]
}

# Pure: the re-run plan of a red first verify. -ExitRecorded is false when the verify step never wrote
# its exit code (killed by the step limit). Returns {TimedOut; Files}.
function Get-MainRetryPlan {
    param([string[]]$Lines = @(), [bool]$ExitRecorded, [string[]]$Markers, [string]$AggregatePrefix)
    if (-not $ExitRecorded) { return [pscustomobject]@{ TimedOut = $true; Files = @() } }
    return [pscustomobject]@{ TimedOut = $false; Files = @(Get-FastRecheckFiles -Lines $Lines -Markers $Markers -AggregatePrefix $AggregatePrefix) }
}

function Find-FastRecheckFiles {
    param([string]$GhExe, [string]$Repo, [string]$WorkflowFile, [string]$CurrentRunId, [string]$ArtifactName)
    $r = Invoke-Gh -GhExe $GhExe -GhArgs @("api", "repos/$Repo/actions/workflows/$WorkflowFile/runs?per_page=30&status=completed")
    if ($r.ExitCode -ne 0) { throw "gh api workflow runs failed: $($r.Output) $($r.StdErr)" }
    $parsed = ($r.Output | Out-String) | ConvertFrom-Json
    $run = Get-LatestVerdictRun -Runs @(if ($parsed -and $parsed.workflow_runs) { $parsed.workflow_runs } else { @() }) -CurrentRunId $CurrentRunId
    if (-not $run) { Write-Host "fast-recheck: no earlier verdict run"; return @() }
    if ($run.conclusion -ne "failure") { Write-Host "fast-recheck: latest verdict run $($run.id) is $($run.conclusion), nothing to re-check"; return @() }
    $dir = Join-Path ([System.IO.Path]::GetTempPath()) ("fast-recheck-" + [guid]::NewGuid().ToString("N"))
    $d = Invoke-Gh -GhExe $GhExe -GhArgs @("run", "download", "$($run.id)", "--repo", $Repo, "-n", $ArtifactName, "-D", $dir)
    if ($d.ExitCode -ne 0) { Write-Host "fast-recheck: no $ArtifactName artifact on run $($run.id) - normal verify decides"; return @() }
    $log = Get-ChildItem -LiteralPath $dir -File -Recurse | Select-Object -First 1
    if (-not $log) { return @() }
    $strings = Get-Content -LiteralPath (Join-Path $PSScriptRoot "data/daily-red-strings.json") -Raw -Encoding UTF8 | ConvertFrom-Json
    $files = @(Get-FastRecheckFiles -Lines (Get-Content -LiteralPath $log.FullName -Encoding UTF8) -Markers @($strings.markerInfraTier, $strings.markerGates) -AggregatePrefix $strings.aggregatePrefix)
    Write-Host "fast-recheck: failed run $($run.id) -> $($files.Count) test file(s): $($files -join ', ')"
    return $files
}

function Invoke-MainFastRecheckMain {
    [CmdletBinding()]
    param(
        [ValidateSet("Find", "Run", "Decide")][string]$Action,
        [string]$LogPath, [string]$ExitFile, [string]$Repo, [string]$GhPath, [string]$StartDir,
        [string]$CurrentRunId, [string]$WorkflowFile = "verify-main.yml",
        [string]$ArtifactName = "verify-main-log", [string]$Files
    )
    if (-not $Action) { throw "-Action Find|Run is required" }
    if ($Action -eq "Find") {
        Set-GhOutputEncoding
        $ghExe = Resolve-GhExe -GhPath $GhPath
        $repoSlug = Resolve-Repo -Repo $Repo -StartDir $(if ($StartDir) { $StartDir } else { $root })
        $found = @(Find-FastRecheckFiles -GhExe $ghExe -Repo $repoSlug -WorkflowFile $WorkflowFile -CurrentRunId $CurrentRunId -ArtifactName $ArtifactName)
        $line = "files=" + ($found -join ",")
        if ($env:GITHUB_OUTPUT) { Add-Content -LiteralPath $env:GITHUB_OUTPUT -Value $line -Encoding UTF8 } else { Write-Host $line }
    }
    elseif ($Action -eq "Decide") {
        if (-not $LogPath -or -not $ExitFile) { throw "-LogPath and -ExitFile are required for -Action Decide" }
        $strings = Get-Content -LiteralPath (Join-Path $PSScriptRoot "data/daily-red-strings.json") -Raw -Encoding UTF8 | ConvertFrom-Json
        $lines = if (Test-Path -LiteralPath $LogPath) { @(Get-Content -LiteralPath $LogPath -Encoding UTF8) } else { @() }
        $plan = Get-MainRetryPlan -Lines $lines -ExitRecorded (Test-Path -LiteralPath $ExitFile) -Markers @($strings.markerInfraTier, $strings.markerGates) -AggregatePrefix $strings.aggregatePrefix
        Write-Host "main-retry: timed out=$($plan.TimedOut); re-run $(@($plan.Files).Count) failed test file(s): $(@($plan.Files) -join ', ')"
        $out = @("timedout=$(([string]$plan.TimedOut).ToLowerInvariant())", ("files=" + (@($plan.Files) -join ",")))
        if ($env:GITHUB_OUTPUT) { Add-Content -LiteralPath $env:GITHUB_OUTPUT -Value $out -Encoding UTF8 } else { $out | ForEach-Object { Write-Host $_ } }
    }
    else {
        if (-not $Files) { throw "-Files is required for -Action Run" }
        # A separate process: run-tests.ps1 reads the list from the environment (see its header).
        $env:ANWISA_VERIFY_ONLY_FILES = (($Files -split ",") -join "`n")
        & pwsh -NoProfile -File (Join-Path $PSScriptRoot "tests/run-tests.ps1")
        exit $LASTEXITCODE
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    Invoke-MainFastRecheckMain @PSBoundParameters
}
