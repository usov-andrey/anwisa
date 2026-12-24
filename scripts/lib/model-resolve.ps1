#Requires -Version 7
# Model class -> exact model id. Roles and loop rounds pick a CLASS (`opus` /
# `sonnet`); the exact id lives in ONE place, scripts/gates.json `models`, so a model change is
# one line and a short alias that silently changes meaning (Claude Code resolved `opus` to
# Opus 5, not 5.5) can never reach `claude --model`.
#
# Dot-sourced: . "$PSScriptRoot/lib/model-resolve.ps1"

function Get-ModelTable {
    param([string]$GatesPath = (Join-Path (Split-Path -Parent $PSScriptRoot) 'gates.json'))
    $raw = Get-Content -Raw -LiteralPath $GatesPath | ConvertFrom-Json -AsHashtable
    if (-not $raw.ContainsKey('models')) { throw "scripts/gates.json has no 'models' block." }
    return $raw['models']
}

# An exact id names a version: claude-<family>-<digits>[-<digits>][-<date>]. `claude-opus` or
# `opus` alone does not.
function Test-ExactModelId {
    param([string]$Model)
    return ($Model -match '^claude-[a-z]+(-[a-z]+)*-\d+(-\d+)*$')
}

# Class (`opus`) -> exact id from the table; an already exact id passes through; anything else
# (short alias, unknown class) throws.
function Resolve-ModelId {
    param(
        [Parameter(Mandatory = $true)][string]$Model,
        [hashtable]$Table,
        [string]$GatesPath = (Join-Path (Split-Path -Parent $PSScriptRoot) 'gates.json')
    )
    if (-not $Table) { $Table = Get-ModelTable -GatesPath $GatesPath }
    $key = $Model.Trim().ToLowerInvariant()
    if ($Table.ContainsKey($key) -and -not $key.StartsWith('_')) {
        $id = [string]$Table[$key]
        if (-not (Test-ExactModelId $id)) { throw "gates.json models.$key = '$id' is not an exact model id." }
        return $id
    }
    if (Test-ExactModelId $key) { return $key }
    $classes = @($Table.Keys | Where-Object { -not $_.StartsWith('_') }) -join ', '
    throw "model '$Model' is neither a class in gates.json models ($classes) nor an exact versioned id."
}

# Model the run actually used, read from the stream-json log: the system/init line's `model`,
# else the keys of the result line's `modelUsage`. Returns $null when the log says nothing.
function Get-ClaudeActualModel {
    param([Parameter(Mandatory = $true)][string]$LogPath)
    if (-not (Test-Path -LiteralPath $LogPath)) { return $null }
    $fromResult = $null
    foreach ($line in @(Get-Content -LiteralPath $LogPath -ErrorAction SilentlyContinue)) {
        if ($line -notmatch '"model(Usage)?"\s*:') { continue }
        try { $obj = $line | ConvertFrom-Json -ErrorAction Stop } catch { continue }
        if ($obj.type -eq 'system' -and $obj.model) { return [string]$obj.model }
        if ($obj.type -eq 'result' -and $obj.modelUsage) {
            $names = @($obj.modelUsage.PSObject.Properties.Name)
            if ($names.Count -gt 0) { $fromResult = $names[0] }
        }
    }
    return $fromResult
}

# Same model: equal after dropping a context suffix like `[1m]`, or the expected id plus a
# `-YYYYMMDD` snapshot date. `claude-opus-5` is NOT `claude-opus-5-5`.
function Test-ModelMatches {
    param([string]$Expected, [string]$Actual)
    $norm = { param($m) ([string]$m).Trim().ToLowerInvariant() -replace '\[[^\]]*\]$', '' }
    $e = & $norm $Expected
    $a = & $norm $Actual
    return ($a -eq $e -or $a -match ('^' + [regex]::Escape($e) + '-\d{8}$'))
}
