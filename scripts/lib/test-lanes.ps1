# Infra test lanes (issue 4058): which scripts/tests files a verify.ps1 -InfraLane run executes.
# The data and the measurement behind it live in scripts/test-lanes.json.
# Dot-sourced by scripts/verify.ps1 and scripts/tests/test-lanes.tests.ps1.

$script:InfraLaneNames = @('all', 'main', 'template')

function Get-InfraLaneTemplateFiles {
    param([Parameter(Mandatory = $true)][string]$Root, [switch]$PrContractsOnly)
    $path = Join-Path $Root 'scripts/test-lanes.json'
    $data = Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json
    $files = $data.lanes.template
    if ($PrContractsOnly) { $files = $files | Where-Object { $_.prContract } }
    return @($files | ForEach-Object { [string]$_.file })
}

function Get-PrTemplateContractsForDiff {
    param([string]$Root, [string[]]$Changed)
    $workflow = Join-Path $Root '.github/workflows/anwisa-template.yml'
    if (-not (Test-Path -LiteralPath $workflow)) { return }

    # The optional workflow owns the trigger. Reuse its literal paths and recursive directory
    # patterns so the contracts split across the workflows share the same scope.
    $yaml = Get-Content -LiteralPath $workflow -Raw -Encoding UTF8
    $block = [regex]::Match($yaml, '(?ms)^on:\r?\n  pull_request:\r?\n    paths:\r?\n(.*?)(?=^ {0,5}\S|\z)')
    $entries = @($block.Groups[1].Value -split '\r?\n' | Where-Object { $_.Trim() -and $_.TrimStart() -notlike '#*' })
    if ($entries.Count -eq 0) { throw "$workflow has no pull_request paths to match" }
    $patterns = foreach ($entry in $entries) {
        if ($entry -cnotmatch "^ {6}- '([A-Za-z0-9_./-]+(?:/\*\*)?)'[ \t]*(?:#.*)?$") {
            throw "Unsupported pull_request path filter in ${workflow}: $entry"
        }
        $Matches[1] -replace '\*\*$', '*'
    }
    foreach ($pattern in $patterns) {
        if ($Changed -clike $pattern) { return Get-InfraLaneTemplateFiles -Root $Root -PrContractsOnly }
    }
}

# Problems with the lane data: a template file missing from scripts/tests, or listed twice.
function Get-InfraLaneProblems {
    param([Parameter(Mandatory = $true)][string]$Root)
    $problems = @()
    $template = @(Get-InfraLaneTemplateFiles -Root $Root)
    if ($template.Count -eq 0) { $problems += 'scripts/test-lanes.json lists no template lane file' }
    $testsDir = Join-Path $Root 'scripts/tests'
    foreach ($group in ($template | Group-Object)) {
        if ($group.Count -gt 1) { $problems += "scripts/test-lanes.json lists $($group.Name) $($group.Count) times" }
        if (-not (Test-Path -LiteralPath (Join-Path $testsDir $group.Name) -PathType Leaf)) {
            $problems += "scripts/test-lanes.json lists $($group.Name), which is not a file in scripts/tests"
        }
    }
    return $problems
}

# The part of $Files (scripts/tests file names) that $Lane runs: 'template' keeps the listed
# files, 'main' keeps every other file, 'all' keeps everything.
function Select-InfraLaneFiles {
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][string[]]$Files,
        [Parameter(Mandatory = $true)][ValidateSet('all', 'main', 'template')][string]$Lane
    )
    if ($Lane -eq 'all') { return @($Files) }
    $template = [System.Collections.Generic.HashSet[string]]::new(
        [string[]]@(Get-InfraLaneTemplateFiles -Root $Root), [System.StringComparer]::OrdinalIgnoreCase)
    $wantTemplate = $Lane -eq 'template'
    return @($Files | Where-Object { $template.Contains((Split-Path -Leaf $_)) -eq $wantTemplate })
}

# The part of $Files that shard $Shard ('k/n', 1 <= k <= n) of a lane runs. The files are
# sorted by name and dealt round-robin, so the n shards are disjoint, cover every file, and
# keep each file in the same shard however the jobs are scheduled. '' or '1/1' keeps all.
function Select-InfraShardFiles {
    param(
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][string[]]$Files,
        [AllowEmptyString()][string]$Shard = ''
    )
    if (-not $Shard) { return @($Files) }
    if ($Shard -notmatch '^(?<k>[1-9]\d*)/(?<n>[1-9]\d*)$' -or [int]$Matches.k -gt [int]$Matches.n) {
        throw "-InfraShard '$Shard' is not k/n with 1 <= k <= n"
    }
    $k = [int]$Matches.k
    $n = [int]$Matches.n
    $sorted = [string[]]@($Files)
    [Array]::Sort($sorted, [System.StringComparer]::OrdinalIgnoreCase)
    $kept = for ($i = 0; $i -lt $sorted.Count; $i++) { if (($i % $n) -eq ($k - 1)) { $sorted[$i] } }
    return @($kept)
}

# The coverage plan of one lane shard job. $PreLaneMode is the scope of the selection before
# -InfraLane/-InfraShard cut it: 'full' (every file, also the PR fallback when the selection is
# unsure), 'tiered' (the pr layer of the required check) or 'narrowed' (a diff or caller subset).
# The job keeps that scope and states its part: SelectedInfraFiles it runs, OtherLaneFiles of
# the selection that the other lane and shard jobs run, DeferredInfraFiles (tiered only) left to
# the daily. For full and tiered, Selected + OtherLane + Deferred = Total, so the coverage lines
# of all lane jobs of one run add up to the line one unsplit job would print.
function Get-InfraLaneCoveragePlan {
    param(
        [Parameter(Mandatory = $true)][ValidateSet('full', 'narrowed', 'tiered')][string]$PreLaneMode,
        [Parameter(Mandatory = $true)][int]$LaneBaseCount,
        [Parameter(Mandatory = $true)][int]$SelectedCount,
        [Parameter(Mandatory = $true)][int]$TotalCount,
        [Parameter(Mandatory = $true)][string]$Lane,
        [Parameter(Mandatory = $true)][string]$Shard
    )
    return [pscustomobject]@{
        Mode               = $PreLaneMode
        SelectedInfraFiles = $SelectedCount
        OtherLaneFiles     = $LaneBaseCount - $SelectedCount
        DeferredInfraFiles = if ($PreLaneMode -eq 'tiered') { $TotalCount - $LaneBaseCount } else { $null }
        Lane               = $Lane
        Shard              = $Shard
    }
}

# Whether run-tests.ps1's own mode label fits a lane job's pre-lane scope. A lane job always hands
# run-tests.ps1 a file list, so a full or narrowed selection comes back 'narrowed' (or 'full' if
# the list is every file) and a tiered one 'tiered'. Any other pair means the selection did not
# reach the child as planned, and the job's coverage stays unconfirmed.
function Test-InfraLaneChildMode {
    param(
        [Parameter(Mandatory = $true)][string]$PreLaneMode,
        [Parameter(Mandatory = $true)][string]$ChildMode
    )
    if ($PreLaneMode -eq 'tiered') { return $ChildMode -eq 'tiered' }
    return $ChildMode -in @('narrowed', 'full')
}
