# The one place an agent or the factory loop files a new issue.
#
# A task filed by an agent or by the loop never goes straight to work.
# It is born with no `status:*` label ("not triaged" = no status, there is no triage label); only
# the PM decides `status:next` + `wave`, `status:backlog` + reason, duplicate or close. So this
# helper strips every `status:*` label a caller passes. The gate
# scripts/tests/issue-intake.tests.ps1 fails when any script under scripts/** calls
# `gh issue create` itself instead of New-IntakeIssue.
#
# Fingerprint: a stable key of the finding (failed test name, `file:function`,
# loop incident signature). It is written into the body as a hidden marker; when an OPEN issue
# already carries the same marker, no new issue is filed - the text goes there as a comment
# (exact duplicates stop before the PM ever sees them).
#
# Exception: a caller passing the `main-red` label gets status:next + wave:0 + main-red at filing.
#
# Urgent triage: -UrgentReason writes a hidden marker the loop reads to start the
# PM triage session in its same pass instead of the hourly round. Allowed reasons are the canon
# list in docs/roles/pm.md ("Triage of agent-filed tasks").
#
# The supplier repository (lib/supplier-repo.ps1) accepts no automatically filed issues or
# automated report comments on issues (ADR-014): New-IntakeIssue refuses it before any GitHub
# call, the repeat comment on an open finding included. A consumer's own repository is filed as
# before.
#
# Requires lib/gh.ps1 (Invoke-Gh) to be dot-sourced by the caller.

$script:IntakeMainRedLabels = @('status:next', 'wave:0', 'main-red')
$script:IntakeUrgentReasons = @('main-red', 'conveyor-blocker', 'all-agents-stopped')

function Get-IntakeFingerprintMarker {
    param([Parameter(Mandatory = $true)][string]$Fingerprint)
    $fp = ($Fingerprint -replace '\s+', ' ').Trim() -replace '-->', '- ->'
    return "<!-- anwisa-intake-fingerprint: $fp -->"
}

function Get-IntakeUrgentMarker {
    param([Parameter(Mandatory = $true)][string]$Reason)
    return "<!-- anwisa-triage-urgent: $Reason -->"
}

# Pure: the urgent reason an issue body asks for, '' when none.
function Get-IntakeUrgentReason {
    param([AllowNull()][string]$Body)
    if ([string]$Body -match '<!-- anwisa-triage-urgent: (?<r>[a-z-]+) -->') { return $Matches['r'] }
    return ''
}

# Pure: the fingerprint an issue body carries, '' when none.
function Get-IntakeFingerprint {
    param([AllowNull()][string]$Body)
    if ([string]$Body -match '<!-- anwisa-intake-fingerprint: (?<f>.+?) -->') { return $Matches['f'] }
    return ''
}

# Pure: caller labels (array entries may be comma-joined) -> the labels a new issue is born with.
# Every status:* is dropped (the issue is born untriaged); order is kept, duplicates removed.
function ConvertTo-IntakeLabels {
    param([string[]]$Labels)
    $out = [System.Collections.Generic.List[string]]::new()
    foreach ($entry in @($Labels)) {
        foreach ($l in ([string]$entry -split ',')) {
            $t = $l.Trim()
            if (-not $t -or $t -eq 'no-roadmap' -or $t -like 'status:*' -or $out.Contains($t)) { continue }
            $out.Add($t)
        }
    }
    return $out.ToArray()
}

function Get-IntakeDefectSourceError {
    param([string[]]$Labels)
    if ($Labels -contains 'type:defect' -and @($Labels -like 'found-by:*').Count -ne 1) {
        return 'Add one found-by:* label: found-by:owner when the owner saw the defect first, found-by:agent or found-by:audit otherwise.'
    }
}

# Pure: the repair of a red main is a conveyor stop, so it must not wait for PM triage (one such
# repair waited 70 min). An issue filed with the `main-red` label is born in the queue: the only
# exception to "born without status:*"; every other issue still goes to the PM.
function Add-IntakeMainRedLabels {
    param([string[]]$Labels, [string[]]$CallerLabels)
    $l = @($Labels)
    $asked = @(@($CallerLabels) | ForEach-Object { [string]$_ -split ',' } | ForEach-Object { $_.Trim() })
    if ($asked -notcontains 'main-red') { return $l }
    foreach ($m in $script:IntakeMainRedLabels) { if ($l -notcontains $m) { $l += $m } }
    if ($l -contains 'type:defect' -and -not ($l -like 'found-by:*')) { $l += 'found-by:audit' }
    return $l
}

# Resolve only open milestones. A source without one must never fall back to the process plan.
function Get-IntakeMilestone {
    param([string]$GhExe, [string]$Repo, [int]$SourceIssue, [string]$Milestone)
    $reason = ''
    if ($SourceIssue) {
        $r = Invoke-Gh -GhExe $GhExe -GhArgs @('api', "repos/$Repo/issues/$SourceIssue")
        if ($r.ExitCode -ne 0) { throw "milestone: source #$SourceIssue lookup failed; no issue created" }
        $source = ($r.Output | Out-String) | ConvertFrom-Json
        if (-not $source.milestone) { $reason = "source #$SourceIssue has no milestone" }
        elseif ($source.milestone.state -ne 'open') { $reason = "source #$SourceIssue milestone is closed" }
        else { return [pscustomobject]@{ Title = [string]$source.milestone.title; Reason = '' } }
    }
    else {
        if (-not $Milestone) {
            # Read the target repository, never the shared scripts clone's configuration.
            $r = Invoke-Gh -GhExe $GhExe -GhArgs @('api', "repos/$Repo/contents/scripts/gates.json", '--jq', '.content')
            if ($r.ExitCode -eq 0) {
                try {
                    $config = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String(($r.Output | Out-String))) | ConvertFrom-Json
                    if ($config.factoryLoop.currentMilestone) { $Milestone = [string]$config.factoryLoop.currentMilestone }
                } catch { throw 'milestone: invalid process configuration; no issue created' }
            }
        }
        if ($Milestone) {
            $r = Invoke-Gh -GhExe $GhExe -GhArgs @('api', "repos/$Repo/milestones?state=open&per_page=100", '--paginate', '--slurp')
            if ($r.ExitCode -ne 0) { throw 'milestone: open milestone lookup failed; no issue created' }
            $pages = ($r.Output | Out-String) | ConvertFrom-Json
            $found = @($pages | ForEach-Object { $_ } | Where-Object { $_.state -eq 'open' -and
                ([string]$_.number -eq $Milestone -or $_.title -ceq $Milestone) })
            if ($found.Count -eq 1) { return [pscustomobject]@{ Title = [string]$found[0].title; Reason = '' } }
            $reason = "configured milestone '$Milestone' is closed or missing"
        }
        else { $reason = 'process milestone is not configured or configuration is unavailable' }
    }
    return [pscustomobject]@{ Title = ''; Reason = $reason }
}

# Pure: the body a new issue is filed with - caller body + fingerprint/urgent markers.
function Get-IntakeBody {
    param([string]$Body, [string]$Fingerprint, [string]$UrgentReason)
    $parts = @([string]$Body)
    if ($Fingerprint) { $parts += (Get-IntakeFingerprintMarker -Fingerprint $Fingerprint) }
    if ($UrgentReason) { $parts += (Get-IntakeUrgentMarker -Reason $UrgentReason) }
    return ($parts -join "`n`n")
}

# Pure: a pipeline-rule task is done in anwisa only. A game-repo task that names an anwisa issue
# and carries area:ci / area:tooling / type:process duplicates anwisa code unless its body says it only wires
# an already merged mechanism (a "wires" body line) or is a temporary local patch paired with an OPEN anwisa
# task (a "paired" body line, N not in -ClosedAnwisaIssues). Shared game kit code is outside the rule.
# The marker lines are read in English only.
. (Join-Path $PSScriptRoot 'supplier-repo.ps1')

function Get-IntakeSupplierRefPattern([string]$Supplier) {
    return '(?:anwisa|' + [regex]::Escape($Supplier) + ')#'
}

$script:IntakeWiresPattern = '(?im)^\s*[-*>\s]*Wires\s+{0}\d+'
$script:IntakePairedPattern = '(?im)^\s*[-*>\s]*Paired\s+task\s+{0}(?<n>\d+)'

function Get-IntakeAnwisaRefs {
    param([AllowNull()][string]$Text, [string]$Supplier = (Get-AnwisaSupplierRepo))
    $refs = [System.Collections.Generic.List[int]]::new()
    $reference = Get-IntakeSupplierRefPattern -Supplier $Supplier
    $url = [regex]::Escape($Supplier)
    $pattern = "(?i)(?<![\w/.-])${reference}(?<n>\d+)|github\.com/$url/issues/(?<n>\d+)"
    foreach ($m in [regex]::Matches([string]$Text, $pattern)) {
        $n = [int]$m.Groups['n'].Value
        if (-not $refs.Contains($n)) { $refs.Add($n) }
    }
    return $refs.ToArray()
}

function Get-IntakeRuleViolation {
    param(
        [string]$Repo, [string]$Title, [AllowNull()][string]$Body, [string[]]$Labels = @(),
        [int[]]$ClosedAnwisaIssues = @()
    )
    $none = [pscustomobject]@{ Violates = $false; Message = '' }
    $supplier = Get-AnwisaSupplierRepo
    if ($Repo -ieq $supplier -or $Repo -ieq 'anwisa') { return $none }
    $names = @(ConvertTo-IntakeLabels -Labels $Labels)
    if (-not ($names | Where-Object { $_ -in @('area:ci', 'area:tooling', 'type:process') })) { return $none }
    if (@(Get-IntakeAnwisaRefs -Text "$Title`n$Body" -Supplier $supplier).Count -eq 0) { return $none }
    $text = [string]$Body
    $reference = Get-IntakeSupplierRefPattern -Supplier $supplier
    $pairedPattern = $script:IntakePairedPattern -f $reference
    $wires = [regex]::IsMatch($text, ($script:IntakeWiresPattern -f $reference))
    $paired = @([regex]::Matches($text, $pairedPattern) | Where-Object { $ClosedAnwisaIssues -notcontains [int]$_.Groups['n'].Value })
    if ($wires -or $paired.Count -gt 0) { return $none }
    $closedPair = [regex]::IsMatch($text, $pairedPattern)
    $msg = 'A pipeline rule is made only in anwisa: the "make" task is the owner''s to file in ' + $supplier + ' (it accepts no automatically filed issues), keep the "wire" task here and add the line `Wires anwisa#N` to its body (the mechanism is already merged). A temporary local patch in an emergency: the line `Paired task anwisa#N` (N is open and names the unification and the removal of the copy), and a temporary-copy header with a deadline in the file.'
    if ($closedPair) { $msg = 'The paired anwisa task is closed: a pair stays open until the copy is removed. ' + $msg }
    return [pscustomobject]@{ Violates = $true; Message = $msg }
}

# The anwisa issues a "paired" marker line of this body names that are CLOSED (one gh call each).
function Get-IntakeClosedPairs {
    param([string]$GhExe, [AllowNull()][string]$Body)
    $closed = @()
    $supplier = Get-AnwisaSupplierRepo
    $pairedPattern = $script:IntakePairedPattern -f (Get-IntakeSupplierRefPattern -Supplier $supplier)
    foreach ($m in [regex]::Matches([string]$Body, $pairedPattern)) {
        $n = [int]$m.Groups['n'].Value
        $r = Invoke-Gh -GhExe $GhExe -GhArgs @('issue', 'view', "$n", '--repo', $supplier, '--json', 'state', '--jq', '.state')
        if ($r.ExitCode -eq 0 -and ([string]($r.Output | Out-String)).Trim() -eq 'CLOSED') { $closed += $n }
    }
    return $closed
}

# Pure: the open issues of a game repo that break the rule (filed past intake) - rows {number,title,message}.
function Select-IntakeRuleViolations {
    param([string]$Repo, [object[]]$Issues, [int[]]$ClosedAnwisaIssues = @())
    foreach ($i in @($Issues)) {
        if (-not $i) { continue }
        $labels = @(@($i.labels) | ForEach-Object { if ($_.name) { [string]$_.name } else { [string]$_ } })
        $v = Get-IntakeRuleViolation -Repo $Repo -Title ([string]$i.title) -Body ([string]$i.body) -Labels $labels -ClosedAnwisaIssues $ClosedAnwisaIssues
        if ($v.Violates) { [pscustomobject]@{ number = $i.number; title = $i.title; message = $v.Message } }
    }
}

# Pure: the open issue already carrying this fingerprint, or $null.
function Find-IntakeDuplicate {
    param([object[]]$Issues, [string]$Fingerprint)
    if (-not $Fingerprint) { return $null }
    $marker = Get-IntakeFingerprintMarker -Fingerprint $Fingerprint
    foreach ($i in @($Issues)) {
        if ($i -and ([string]$i.body).Contains($marker)) { return $i }
    }
    return $null
}

# Files the issue (or comments on the open one with the same fingerprint). Returns the gh-shaped
# result {ExitCode, Output, StdErr} plus Action = created|commented and Number (0 when unknown).
# A failed duplicate lookup does not block filing: a missed dedup is one extra triage item, a
# missed filing is a lost finding.
function New-IntakeIssue {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$GhExe,
        [Parameter(Mandatory = $true)][string]$Repo,
        [Parameter(Mandatory = $true)][string]$Title,
        [string]$Body = '',
        [string[]]$Labels = @(),
        # Extra `gh issue create` arguments, e.g. @('--milestone', 'v2.0').
        [string[]]$ExtraArgs = @(),
        [string]$Fingerprint,
        # Comment posted on the duplicate; default = the new title and body.
        [string]$RepeatComment,
        [string]$UrgentReason,
        [int]$SourceIssue = 0,
        [switch]$PipelineOwn,
        [string]$Milestone
    )
    if ($UrgentReason -and $script:IntakeUrgentReasons -notcontains $UrgentReason) {
        throw "New-IntakeIssue: -UrgentReason '$UrgentReason' is not one of: $($script:IntakeUrgentReasons -join ', ')"
    }
    # No issue and no repeat comment in the supplier repository, whoever calls.
    if (Test-AnwisaSupplierRepo -Repo $Repo) {
        return [pscustomobject]@{ ExitCode = 1; Output = ''; StdErr = (Get-AnwisaSupplierNoFilingMessage -Repo $Repo); Action = 'refused'; Number = 0 }
    }
    $born = @(Add-IntakeMainRedLabels -Labels (ConvertTo-IntakeLabels -Labels $Labels) -CallerLabels $Labels)
    $sourceError = Get-IntakeDefectSourceError -Labels $born
    if ($sourceError) {
        return [pscustomobject]@{ ExitCode = 1; Output = ''; StdErr = $sourceError; Action = 'refused'; Number = 0 }
    }
    if ($Fingerprint) {
        $list = Invoke-Gh -GhExe $GhExe -GhArgs @('issue', 'list', '--repo', $Repo, '--state', 'open', '--limit', '1000', '--json', 'number,body,url')
        if ($list.ExitCode -eq 0 -and $list.Output) {
            $parsed = $null
            try { $parsed = ($list.Output | Out-String) | ConvertFrom-Json } catch { $parsed = $null }
            $dup = Find-IntakeDuplicate -Issues @($parsed) -Fingerprint $Fingerprint
            if ($dup) {
                $text = if ($RepeatComment) { $RepeatComment } else { "Repeat of the same finding (fingerprint ``$Fingerprint``), no new task filed:`n`n**$Title**`n`n$Body" }
                $c = Invoke-Gh -GhExe $GhExe -GhArgs @('issue', 'comment', "$($dup.number)", '--repo', $Repo, '--body', $text)
                $url = if ($dup.url) { [string]$dup.url } else { "https://github.com/$Repo/issues/$($dup.number)" }
                return [pscustomobject]@{ ExitCode = $c.ExitCode; Output = $url; StdErr = $c.StdErr; Action = 'commented'; Number = [int]$dup.number }
            }
        }
    }
    foreach ($source in ($born -like 'found-by:*')) {
        $label = Invoke-Gh -GhExe $GhExe -GhArgs @('api', "repos/$Repo/labels/$([uri]::EscapeDataString($source))")
        if ($label.ExitCode -ne 0) {
            return [pscustomobject]@{ ExitCode = $label.ExitCode; Output = $label.Output; Action = 'label lookup'; Number = 0
                StdErr = "Cannot apply label '$source' in $Repo; no issue created. $($label.StdErr)" }
        }
    }
    # Structured references take precedence over the current run (a decide task can split its source).
    if (-not $PipelineOwn -and -not $SourceIssue) {
        if ("$Title`n$Body" -match '(?im)(?:^|\n)\s*(?:(?:Remainder|Prerequisite)\s+#|Parent:\s*#)(?<n>\d+)') { $SourceIssue = [int]$Matches['n'] }
        elseif ($env:SORTIE_ISSUE_IDENTIFIER -match '^\d+$') { $SourceIssue = [int]$env:SORTIE_ISSUE_IDENTIFIER }
    }
    # Older callers may supply the gh option; route it through the same open-state validation.
    $remaining = @()
    for ($i = 0; $i -lt $ExtraArgs.Count; $i++) {
        if ($ExtraArgs[$i] -eq '--milestone') { $i++; $Milestone = $ExtraArgs[$i] }
        elseif ($ExtraArgs[$i] -like '--milestone=*') { $Milestone = $ExtraArgs[$i].Substring(12) }
        else { $remaining += $ExtraArgs[$i] }
    }
    $plan = Get-IntakeMilestone -GhExe $GhExe -Repo $Repo -SourceIssue $SourceIssue -Milestone $Milestone
    if ($plan.Reason) { $Body += "`n`nMilestone assignment: $($plan.Reason); controller assignment required." }
    $fullBody = Get-IntakeBody -Body $Body -Fingerprint $Fingerprint -UrgentReason $UrgentReason
    $tmp = [System.IO.Path]::GetTempFileName()
    try {
        [System.IO.File]::WriteAllText($tmp, $fullBody, (New-Object System.Text.UTF8Encoding $false))
        $ghArgs = @('issue', 'create', '--repo', $Repo, '--title', $Title, '--body-file', $tmp)
        foreach ($l in $born) { $ghArgs += @('--label', $l) }
        $ghArgs += $remaining
        if ($plan.Title) { $ghArgs += @('--milestone', $plan.Title) }
        $r = Invoke-Gh -GhExe $GhExe -GhArgs $ghArgs
        if ($plan.Reason) { Write-Host "issue-intake: creation exit $($r.ExitCode), '$Title': $($plan.Reason); controller assignment required" }
    }
    finally { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    $out = ([string]($r.Output | Out-String)).Trim()
    $num = if ($out -match '/issues/(?<n>\d+)') { [int]$Matches['n'] } else { 0 }
    return [pscustomobject]@{ ExitCode = $r.ExitCode; Output = $out; StdErr = $r.StdErr; Action = 'created'; Number = $num }
}
