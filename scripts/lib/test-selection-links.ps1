# Learned file -> test links and always-run invariant tests.
#
# Data: scripts/test-selection-links.json. PR verify picks tests by changed files, and twice a
# week a test that guards the changed script was not picked (five red mains). Two remedies, both
# data:
#   - links: a changed path (exact or -like glob) selects the named tests. Each red main on test T
#     after a PR changed F adds F -> T here in the fix PR (scripts/data/daily-red-strings.json asks).
#   - invariantTests: repo-wide scanners that run on every PR and in scripts/test-changed.ps1.
#
# Dot-sourced: . "$PSScriptRoot\lib\test-selection-links.ps1"

function Read-TestSelectionLinks {
    param([string]$Path = (Join-Path (Split-Path -Parent $PSScriptRoot) "test-selection-links.json"))
    if (-not (Test-Path -LiteralPath $Path)) { return [pscustomobject]@{ invariantTests = @(); links = @() } }
    $parsed = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
    return [pscustomobject]@{ invariantTests = @($parsed.invariantTests); links = @($parsed.links) }
}

function Get-InvariantTestNames {
    param([string]$Path)
    $data = if ($Path) { Read-TestSelectionLinks -Path $Path } else { Read-TestSelectionLinks }
    return @($data.invariantTests | ForEach-Object { [string]$_.test } | Where-Object { $_ })
}

# Tests linked to the changed paths; names absent from $TestsDir are dropped (a fixture or a
# deleted test must not reach run-tests.ps1 -OnlyFiles).
function Get-LinkedTestNames {
    param(
        [AllowEmptyCollection()][string[]]$Changed,
        [string]$TestsDir,
        [string]$Path
    )
    $data = if ($Path) { Read-TestSelectionLinks -Path $Path } else { Read-TestSelectionLinks }
    $found = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($raw in $Changed) {
        $p = $raw -replace '\\', '/'
        foreach ($link in $data.links) {
            if ($p -like [string]$link.path) {
                foreach ($t in @($link.tests)) {
                    if (Test-Path -LiteralPath (Join-Path $TestsDir ([string]$t))) { [void]$found.Add([string]$t) }
                }
            }
        }
    }
    return @($found | Sort-Object)
}
