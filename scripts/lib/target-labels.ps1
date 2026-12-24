# Labels the harness sets or reads in a TARGET repository. The list is scripts/label-dictionary.json:
# an entry with `"targetRepo": true` (optional `color`) must exist in every target repo. gh answers "'x' not
# found" for a missing label and the old callers dropped that, so waits and triage moves went unseen in a repo
# that never got the label. Confirm-TargetRepoLabels creates what is missing; a failure is thrown, never silent.

function Get-TargetRepoLabelSpecs {
    param([string]$DictionaryPath = (Join-Path (Split-Path -Parent $PSScriptRoot) 'label-dictionary.json'))
    $dict = Get-Content -LiteralPath $DictionaryPath -Raw -Encoding UTF8 | ConvertFrom-Json
    return @($dict.labels | Where-Object { $_.PSObject.Properties['targetRepo'] -and $_.targetRepo -eq $true } | ForEach-Object {
            [pscustomobject]@{
                Name        = [string]$_.label
                Color       = $(if ($_.PSObject.Properties['color'] -and $_.color) { [string]$_.color } else { 'ededed' })
                Description = ([string]$_.purpose).Substring(0, [Math]::Min(100, ([string]$_.purpose).Length))
            }
        })
}

# -Invoker: name of a gh wrapper taking -GhExe and -GhArgs and returning {ExitCode; Output; StdErr} (Invoke-Gh, Invoke-FactoryGh). Returns the names it created.
function Confirm-TargetRepoLabels {
    param([Parameter(Mandatory = $true)][string]$Repo, [Parameter(Mandatory = $true)][string]$GhExe, [string]$Invoker = 'Invoke-Gh', [object[]]$Specs = (Get-TargetRepoLabelSpecs))
    $list = & $Invoker -GhExe $GhExe -GhArgs @('label', 'list', '--repo', $Repo, '--limit', '500', '--json', 'name')
    if ($list.ExitCode -ne 0) { throw "target labels of ${Repo}: gh label list failed: $($list.StdErr) $($list.Output)" }
    $have = @(([string]$list.Output | ConvertFrom-Json) | ForEach-Object { [string]$_.name })
    $created = New-Object System.Collections.Generic.List[string]
    foreach ($s in $Specs) {
        if ($have -contains $s.Name) { continue }
        $r = & $Invoker -GhExe $GhExe -GhArgs @('label', 'create', $s.Name, '--repo', $Repo, '--color', $s.Color, '--description', $s.Description)
        if ($r.ExitCode -ne 0) { throw "target label '$($s.Name)' is missing in $Repo and could not be created: $($r.StdErr) $($r.Output)" }
        $created.Add($s.Name)
    }
    return $created.ToArray()
}
