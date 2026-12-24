# 3.1 O14 label rename, release A. The pairs live in scripts/anwisa/mac/label-names.json,
# shared with the rendered installs. Readers accept both names of a pair. A writer keeps its
# configured name unless the repository has only the counterpart, so a live rename never makes
# a producer fail on, or recreate, the old label. No label is renamed here.

function Get-AnwisaLabelPairs {
    $path = Join-Path $PSScriptRoot '../anwisa/mac/label-names.json'
    return @((Get-Content -LiteralPath $path -Raw -Encoding utf8 | ConvertFrom-Json).labels)
}

# The other name of a renamed label, or $null for a label outside the map.
function Get-AnwisaLabelCounterpart {
    param([Parameter(Mandatory)][string]$Name)
    foreach ($pair in Get-AnwisaLabelPairs) {
        if ($pair.legacy -eq $Name) { return [string]$pair.anwisa }
        if ($pair.anwisa -eq $Name) { return [string]$pair.legacy }
    }
    return $null
}

# Every given name followed by the counterparts that are not given already.
function Get-AnwisaLabelReadNames {
    param([string[]]$Names)
    $all = [System.Collections.Generic.List[string]]::new()
    foreach ($name in @($Names) + @($Names | ForEach-Object { Get-AnwisaLabelCounterpart -Name $_ })) {
        if ($name -and -not $all.Contains($name)) { $all.Add($name) }
    }
    return $all.ToArray()
}

function Resolve-AnwisaWriteLabel {
    param(
        [Parameter(Mandatory)][string]$GhExe,
        [Parameter(Mandatory)][string]$Repo,
        [Parameter(Mandatory)][string]$Name
    )
    $other = Get-AnwisaLabelCounterpart -Name $Name
    if (-not $other) { return $Name }
    $r = Invoke-Gh -GhExe $GhExe -GhArgs @('api', "repos/$Repo/labels?per_page=100", '--paginate', '--jq', '.[].name')
    if ($r.ExitCode -ne 0) { throw "gh api repos/$Repo/labels failed: $($r.Output) $($r.StdErr)" }
    $present = @(($r.Output | Out-String) -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    # GitHub label names compare without case, as -contains does.
    if ($present -notcontains $Name -and $present -contains $other) { return $other }
    return $Name
}
