# The one main-fix predicate: is a task, or a PR through its tasks, the repair of a
# red main? Read by the factory loop's merge hold (Select-FactoryMergeHeld / -ArmTargets / -DisarmTargets
# through the PR facts' MainFix) and by scripts/pr-overlap-gate.ps1 (a lower PR the hold keeps
# cannot merge now). Before this the loop knew a fix only by the `main-red` label, so a task filed by the
# daily red path (defect-from-red-daily-check.ps1, daily-red-to-issue.ps1 -Kind daily: no label, only the
# intake marker) had its own PR held by the red main it was fixing.
#
# A task is a main fix when it carries the `main-red` label (verify-main path, daily-red-to-issue.ps1
# -Kind main) or its body carries the intake's urgent marker `main-red` (New-IntakeIssue
# -UrgentReason main-red, every red-main path).

. (Join-Path $PSScriptRoot 'issue-intake.ps1')       # Get-IntakeUrgentReason
. (Join-Path $PSScriptRoot 'issue-references.ps1')   # Get-PrTaskNumbers

$script:MainFixLabel = 'main-red'

# Pure: a property of a hashtable or an object, $null when absent.
# Moved here unchanged from the old launch guard (deleted; tag anwisa-2.x-final).
function Get-LaunchProp {
    param($Object, [string]$Name)
    if ($null -eq $Object) { return $null }
    if ($Object -is [System.Collections.IDictionary]) { return $(if ($Object.Contains($Name)) { $Object[$Name] } else { $null }) }
    if ($Object.PSObject.Properties[$Name]) { return $Object.$Name }
    return $null
}

# Pure: one task. -Labels: label names; -Body: the issue body.
function Test-MainFixIssue {
    param([AllowEmptyCollection()][string[]]$Labels = @(), [AllowNull()][string]$Body = '')
    if (@($Labels) -contains $script:MainFixLabel) { return $true }
    return ((Get-IntakeUrgentReason -Body $Body) -eq $script:MainFixLabel)
}

# Pure: a PR is a main fix when any of its tasks (Get-PrTaskNumbers: closing references and tranche
# references) is one. -Issues: number -> {Labels; Body}; a task missing from it counts as not a fix.
function Test-MainFixPr {
    param($Pr, [System.Collections.IDictionary]$Issues = @{})
    foreach ($n in @(Get-PrTaskNumbers -Pr $Pr)) {
        if (-not $Issues.Contains([int]$n)) { continue }
        $i = $Issues[[int]$n]
        if (Test-MainFixIssue -Labels @($i.Labels | Where-Object { $_ }) -Body ([string]$i.Body)) { return $true }
    }
    return $false
}

# Pure: while main is red, the open tasks a hand-filed repair needs the `main-red` label on. A PR
# whose closing task is not a main fix yet, and whose body or whose task's body names the CURRENT red episode -
# the failing main run's id (from -RunUrl) or its head sha (-Head, 7+ chars) - repairs the red main: its task is
# a target. The check's name alone is no evidence: ordinary tasks mention verify-main, and the red->green release
# closes every main-red task. -Issues: number -> {Labels; Body} of the open tasks; a task missing from it
# (closed) is no target.
function Select-MainRedLabelTargets {
    param([AllowEmptyCollection()][object[]]$Prs = @(), [System.Collections.IDictionary]$Issues = @{}, [string]$RunUrl = '', [string]$Head = '')
    $needles = [System.Collections.Generic.List[string]]::new()
    if ([string]$RunUrl -match '/runs/(\d+)') { $needles.Add("(?<!\d)$($Matches[1])(?!\d)") }
    if ([string]$Head -match '^[0-9a-fA-F]{7,40}$') { $needles.Add("(?i)(?<![0-9a-f])$([regex]::Escape($Head.Substring(0, 7)))") }
    if ($needles.Count -eq 0) { return @() }
    $targets = [System.Collections.Generic.List[int]]::new()
    foreach ($pr in $Prs) {
        if ($null -eq $pr) { continue }
        $tasks = @(@($pr.closingIssuesReferences) | Where-Object { $_ -and $_.number } | ForEach-Object { [int]$_.number } | Where-Object { $Issues.Contains($_) })
        if ($tasks.Count -eq 0) { continue }
        if (Test-MainFixPr -Pr $pr -Issues $Issues) { continue }
        $prBody = if ($pr.PSObject.Properties['body']) { [string]$pr.body } else { '' }
        foreach ($n in $tasks) {
            $i = $Issues[$n]
            $text = "$prBody`n$([string]$i.Body)"
            if (@($needles | Where-Object { $text -match $_ }).Count -gt 0) { if (-not $targets.Contains($n)) { $targets.Add($n) } }
        }
    }
    return $targets.ToArray()
}

# The job limit of the main check (`timeout-minutes` of verify-main.yml's job). GitHub ends a
# job killed by it as `cancelled`, the same word as a manual cancel; a cancelled run that lasted this long is the
# limit.
$script:FactoryMainJobLimitMinutes = 120

# Pure (moved here unchanged from the old loop): a time as UTC DateTime,
# never round-tripped through a culture-bound string.
function ConvertTo-FactoryUtcTime {
    param($Value)
    if ($null -eq $Value -or [string]$Value -eq '') { return $null }
    if ($Value -is [datetime]) { return $Value.ToUniversalTime() }
    return [datetime]::Parse([string]$Value, [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]'AssumeUniversal,AdjustToUniversal')
}

# Pure: a cancelled run that ran up to the job limit (startedAt..updatedAt) - a red verdict,
# not silence. A manual cancel ends earlier; a run without both times is never read as one.
function Test-FactoryMainRunJobLimit {
    param($Run, [int]$JobLimitMinutes = $script:FactoryMainJobLimitMinutes)
    if ($null -eq $Run -or $JobLimitMinutes -le 0 -or [string](Get-LaunchProp $Run 'conclusion') -ne 'cancelled') { return $false }
    $from = ConvertTo-FactoryUtcTime (Get-LaunchProp $Run 'startedAt')
    $to = ConvertTo-FactoryUtcTime (Get-LaunchProp $Run 'updatedAt')
    if ($null -eq $from -or $null -eq $to) { return $false }
    return (($to - $from).TotalMinutes -ge $JobLimitMinutes)
}

# Pure (moved here from the old loop): the main state from the main check's
# finished runs, newest first. A running run changes nothing, a manually cancelled one is skipped, a run
# cancelled by the job limit is red; no verdict = not known and not red.
function Get-FactoryMainStateFromRuns {
    param([AllowEmptyCollection()][object[]]$Runs = @(), [int]$JobLimitMinutes = $script:FactoryMainJobLimitMinutes)
    foreach ($r in $Runs) {
        if ($null -eq $r) { continue }
        $status = [string](Get-LaunchProp $r 'status')
        if ($status -and $status -ne 'completed') { continue }
        $c = [string](Get-LaunchProp $r 'conclusion')
        if (Test-FactoryMainRunJobLimit -Run $r -JobLimitMinutes $JobLimitMinutes) { $c = 'timed_out' }
        if ($c -notin @('success', 'failure', 'timed_out', 'startup_failure')) { continue }
        return [pscustomobject]@{ Red = ($c -ne 'success'); Known = $true; Url = [string](Get-LaunchProp $r 'url'); Head = [string](Get-LaunchProp $r 'headSha') }
    }
    return [pscustomobject]@{ Red = $false; Known = $false; Url = ''; Head = '' }
}
