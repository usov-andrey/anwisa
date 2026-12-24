# Declarative check-frequency classes (moved up from the game repository's
# scripts/lib/check-frequency.ps1, AC-5/AC-6; ADR-012).
#
# Relation to scripts/test-layers.json: that manifest is anwisa's own per-file pr/daily policy.
# This library is the generic ladder a game repository's verify uses: the run's LEVEL decides which
# frequency classes are due. The settings file (check name -> class + rationale) is game-owned data
# and is passed in by the caller (-Path); anwisa ships the logic once.
#
#   level     chosen when                                   runs classes
#   pr        GITHUB_EVENT_NAME=pull_request                every-pr
#   main      push (merge into main)                        every-pr, main
#   nightly   schedule                                      every-pr, main, nightly
#   weekly    ANWISA_VERIFY_LEVEL=weekly                    ... + weekly
#   release   ANWISA_VERIFY_LEVEL=release, or a local run  everything
#
# A local run (no GITHUB_EVENT_NAME) is `release`: nothing is skipped on a developer's machine, so
# a lowered frequency can never hide a check from the person about to propose a change.
#
# Nothing is skipped silently: Get-SkipLine is the one wording of the line every caller prints
# for a check the level did not run. The check itself stays in the full nightly/pre-release run.
#
# Dot-sourced: . "$PSScriptRoot/check-frequency.ps1"

$script:FrequencyClasses = @('every-pr', 'main', 'nightly', 'weekly', 'release')

function Get-VerifyLevel {
    $explicit = $env:ANWISA_VERIFY_LEVEL
    if ($explicit) {
        $l = $explicit.Trim().ToLowerInvariant()
        if ($l -eq 'every-pr') { $l = 'pr' }
        # An unknown level is a caller bug; failing closed means running everything.
        if ($script:FrequencyClasses -contains $l -or $l -eq 'pr') { return $l }
        return 'release'
    }
    switch ($env:GITHUB_EVENT_NAME) {
        'pull_request' { return 'pr' }
        'push' { return 'main' }
        'schedule' { return 'nightly' }
        default { return 'release' }
    }
}

function Get-LevelRank([string]$Level) {
    if ($Level -eq 'pr') { return 0 }
    $i = [Array]::IndexOf($script:FrequencyClasses, $Level)
    if ($i -lt 0) { return $script:FrequencyClasses.Count - 1 }
    return $i
}

# Returns the check-name -> @{ class; rationale } table. A missing file yields an empty table
# (fails safe: every check runs). An unknown class value throws: a typo in the one settings file
# must be loud, never "everything every PR" or "nothing at all" by accident.
function Get-CheckFrequencyTable {
    param([Parameter(Mandatory = $true)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return @{} }
    $json = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
    $table = @{}
    foreach ($p in $json.checks.PSObject.Properties) {
        $class = [string]$p.Value.class
        if ($script:FrequencyClasses -notcontains $class) {
            throw "check-frequency.json: '$($p.Name)' has unknown class '$class' (known: $($script:FrequencyClasses -join ', '))."
        }
        if ($class -ne 'every-pr' -and -not [string]$p.Value.rationale) {
            throw "check-frequency.json: '$($p.Name)' lowers its frequency to '$class' without a rationale line from the audit report."
        }
        $table[[string]$p.Name] = @{ class = $class; rationale = [string]$p.Value.rationale }
    }
    return $table
}

function Test-CheckDue {
    param([Parameter(Mandatory = $true)][string]$Name, [Parameter(Mandatory = $true)][hashtable]$Table, [string]$Level = (Get-VerifyLevel))
    if (-not $Table.ContainsKey($Name)) { return $true }
    $class = $Table[$Name].class
    if ($class -eq 'every-pr') { return $true }
    return (Get-LevelRank $Level) -ge (Get-LevelRank $class)
}

function Get-SkipLine {
    param([Parameter(Mandatory = $true)][string]$Name, [Parameter(Mandatory = $true)][hashtable]$Table, [string]$Level = (Get-VerifyLevel))
    return "skipped by frequency class: $Name (class=$($Table[$Name].class), run level=$Level; runs in the full run)"
}
