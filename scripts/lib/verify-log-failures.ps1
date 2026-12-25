# Shared parser for the failure summaries in a verify / verify-daily log.
# Used by scripts/daily-red-to-issue.ps1, scripts/non-code-findings-to-issue.ps1,
# scripts/verify-findings-report.ps1 and scripts/pr-selection-replay.ps1 so a change of
# the summary format in verify.ps1 / run-tests.ps1 is fixed in one place.

function Remove-VerifyLogPrefix {
    param([string]$Line)
    # Optional GitHub Actions "<job>\t<step>\t" prefix, BOM and ISO timestamp.
    return ($Line -replace '^(?:[^\t]+\t[^\t]*\t)?\uFEFF?(?:\d{4}-\d\d-\d\dT[\d:.]+Z )?(?:\[infra-live\] )?', '')
}

# A killed verify can upload progress without ever printing the final failure list.
# Only runner-owned, file-qualified progress records count; a bare ::error:: is not a file.
function Get-VerifyLogFailedTestFiles {
    param([string[]]$Lines)
    $items = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($line in $Lines) {
        $text = Remove-VerifyLogPrefix $line
        if ($text -match '^\[verify-progress\] (?<file>[\w.\-]+\.tests\.ps1)\| ::error::' -or
            $text -match '^\[verify-progress\] finish (?<file>[\w.\-]+\.tests\.ps1) exit=(?!0\b)-?\d+\b') {
            [void]$items.Add($Matches['file'])
        }
    }
    # Game runners also print this summary in their sequential path, without progress
    # records. Keep the filename fingerprint identical in both runner modes.
    foreach ($item in @(Get-VerifyLogFailedItems -Lines $Lines -Marker 'PRODUCT TOOL TESTS FAILED:')) {
        if ($item -match '^(?<file>[\w.\-]+\.tests\.ps1)(?: \(timeout pid=\d+\))?$') {
            [void]$items.Add($Matches['file'])
        }
    }
    return @($items | Sort-Object)
}

# Items listed as "  - <name>" right after the LAST line starting with $Marker.
function Get-VerifyLogFailedItems {
    param([string[]]$Lines, [string]$Marker)
    $idx = -1
    for ($i = $Lines.Count - 1; $i -ge 0; $i--) {
        if ((Remove-VerifyLogPrefix $Lines[$i]).StartsWith($Marker)) { $idx = $i; break }
    }
    if ($idx -lt 0) { return @() }
    $items = [System.Collections.Generic.List[string]]::new()
    for ($j = $idx + 1; $j -lt $Lines.Count; $j++) {
        $t = Remove-VerifyLogPrefix $Lines[$j]
        if ($t -match '^\s+- (.+)$') { $items.Add($Matches[1].Trim()) } else { break }
    }
    return $items.ToArray()
}

# Failed items of a red verify log: test files, then the infra-tier and gate names listed
# under the markers of scripts/data/daily-red-strings.json.
function Get-VerifyLogRedItems {
    param([string[]]$Lines)
    $str = Get-Content -LiteralPath (Join-Path $PSScriptRoot '../data/daily-red-strings.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    $items = [System.Collections.Generic.List[string]]::new()
    foreach ($file in @(Get-VerifyLogFailedTestFiles -Lines $Lines)) { $items.Add($file) }
    foreach ($marker in @($str.markerInfraTier, $str.markerGates)) {
        foreach ($name in @(Get-VerifyLogFailedItems -Lines $Lines -Marker $marker)) {
            # The aggregate gate line only says "the infra tier failed"; the test files
            # listed above it are the actionable items.
            if ($name -like ($str.aggregatePrefix + '*')) { continue }
            if (-not $items.Contains($name)) { $items.Add($name) }
        }
    }
    return $items.ToArray()
}

# Non-code findings of a verify log: `NONCODE-FINDING: <check> | <detail>` lines (printed by
# scripts/verify.ps1; the first detail of a check wins), then one `flaky:<item>` finding per
# item of -Flaky (a test that failed and passed on a re-run of the same sha).
function Get-NonCodeFindings {
    param([string[]]$Lines, [string[]]$Flaky = @())
    $found = [ordered]@{}
    foreach ($line in $Lines) {
        if ($line -match '^NONCODE-FINDING:\s*([^|]+?)\s*\|\s*(.*)$') {
            if (-not $found.Contains($Matches[1])) { $found[$Matches[1]] = $Matches[2] }
        }
    }
    foreach ($item in $Flaky) {
        if ($item) { $found["flaky:$item"] = "failed, then passed on a re-run of the same sha" }
    }
    return $found
}

# The lines of every lane log under $LogDir (sorted by job directory) and whether any lane was
# killed by its step limit (a log with no verify.exit beside it).
function Read-VerifyLaneLogs {
    param([Parameter(Mandatory)][string]$LogDir, [string]$LogName = 'verify-daily.log')
    $lines = [System.Collections.Generic.List[string]]::new()
    $timedOut = $false
    $logs = @(Get-ChildItem -LiteralPath $LogDir -Filter $LogName -File -Recurse -ErrorAction SilentlyContinue |
        Sort-Object { $_.FullName } -Culture ([cultureinfo]::InvariantCulture))
    foreach ($log in $logs) {
        foreach ($line in @(Get-Content -LiteralPath $log.FullName -Encoding UTF8)) { $lines.Add([string]$line) }
        if (-not (Test-Path -LiteralPath (Join-Path $log.DirectoryName 'verify.exit') -PathType Leaf)) { $timedOut = $true }
    }
    return [pscustomobject]@{ Lines = $lines.ToArray(); TimedOut = $timedOut; Count = $logs.Count }
}
