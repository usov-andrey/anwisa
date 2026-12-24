#Requires -Version 7
# Builds the PM triage packet - the whole context a PM session needs to
# decide every open issue with no `status:*` label, collected by code so the PM searches nothing itself:
#   - each triage item's text, and its duplicate candidates (shared file names, function names,
#     issue references, intake fingerprint) among open issues, issues closed in -ClosedDays,
#     PRs merged in -MergedHours and open PRs (with changed files);
#   - titles and labels of all open issues; issues closed in -ClosedDays; PRs merged in
#     -MergedHours and open PRs, with titles and changed files;
#   - the answer schema scripts/triage-apply.ps1 applies.
#
#   pwsh scripts/triage-packet.ps1 -Repo owner/repo [-Issue N] [-OutFile packet.md]
#
# -Issue limits the items to one (the urgent run of item 2a); the rest of the packet is the same.
# Prints the packet (markdown), or nothing when no issue awaits triage and no hold is listed. Exit 1 on gh failure.

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Repo,
    [int]$Issue = 0,
    # The closed list is the last 3 days; older issues are found with scripts/issue-search.ps1.
    [int]$ClosedDays = 3,
    [int]$MergedHours = 48,
    # The backlog rows that are new facts (labels, body or milestone changed); none = no backlog section.
    [int[]]$BacklogIssues = @(),
    [string]$OutFile,
    [string]$GhPath,
    [string]$HarnessRoot = (Split-Path -Parent $PSScriptRoot),
    [Nullable[datetime]]$NowUtc
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib\gh-encoding.ps1')
. (Join-Path $PSScriptRoot 'lib\gh.ps1')
. (Join-Path $PSScriptRoot 'lib\issue-intake.ps1')
. (Join-Path $PSScriptRoot 'lib\triage.ps1')

function Get-TriageJson {
    param([string]$GhExe, [string[]]$GhArgs)
    $r = Invoke-Gh -GhExe $GhExe -GhArgs $GhArgs
    if ($r.ExitCode -ne 0) { throw "gh $($GhArgs[0..1] -join ' ') failed: $($r.Output) $($r.StdErr)" }
    $text = ([string]($r.Output | Out-String)).Trim()
    if (-not $text) { return @() }
    return @($text | ConvertFrom-Json | ForEach-Object { $_ })
}

function Format-TriageLabels($labels) { (@($labels | ForEach-Object { if ($_.name) { $_.name } else { [string]$_ } }) -join ', ') }

# The status:* label of a row, or '-' (the open-issue list is one line per issue: #N status title).
function Get-TriageStatusName($labels) {
    $s = @(Get-TriageLabelNames -Labels $labels | Where-Object { $_ -like 'status:*' }) | Select-Object -First 1
    if ($s) { return $s }
    return '-'
}

# The closed issues an item is checked against - found by searching the item's file and
# function names (gh search issues), not by listing recent closures, so an issue closed a month ago still matches.
function Get-TriageClosedSearch {
    param([string]$GhExe, [string]$Repo, [object[]]$Items)
    $found = @{}
    foreach ($it in @($Items)) {
        $tokens = @(Get-TriageTokens -Text "$($it.title)`n$($it.body)")
        $terms = @($tokens | Where-Object { $_ -like 'file:*' -or $_ -like 'fn:*' } | ForEach-Object { $_.Substring($_.IndexOf(':') + 1) } | Select-Object -First 4)
        # The intake fingerprint and the item's own number (a closed issue naming it) match as in the old body-carrying list.
        $terms += @($tokens | Where-Object { $_ -like 'fp:*' } | ForEach-Object { $_.Substring(3) } | Select-Object -First 1)
        $terms += "#$($it.number)"
        foreach ($t in $terms) {
            $r = Invoke-Gh -GhExe $GhExe -GhArgs @('search', 'issues', '--repo', $Repo, '--state', 'closed', '--limit', '20', '--json', 'number,title,body', '--', $t)
            if ($r.ExitCode -ne 0) { Write-Warning "triage-packet: closed-issue search for '$t' failed; duplicate candidates may be incomplete"; continue }
            $text = ([string]($r.Output | Out-String)).Trim()
            if (-not $text) { continue }
            foreach ($row in @($text | ConvertFrom-Json | ForEach-Object { $_ })) { $found[[int]$row.number] = $row }
        }
    }
    return @($found.Values)
}

# Pure: the packet text from already-fetched data. -SearchedClosed: closed issues (with body) found by search for
# the duplicate check; -ClosedIssues is the short recent list shown to the PM.
function Format-TriagePacket {
    param([string]$Repo, [object[]]$Items, [object[]]$OpenIssues, [object[]]$ClosedIssues, [object[]]$MergedPrs, [object[]]$OpenPrs, [int]$ClosedDays, [int]$MergedHours, [object[]]$NotReady = @(), $Holds = $null, [object[]]$BacklogItems = @(), [switch]$OwnerOnly, [object[]]$SearchedClosed = @(), [object[]]$RuleViolations = @())
    $searchedNumbers = @(@($SearchedClosed) | Where-Object { $_ } | ForEach-Object { [int]$_.number })
    $closedForCandidates = @(@($SearchedClosed) + @(@($ClosedIssues) | Where-Object { $_ -and ($searchedNumbers -notcontains [int]$_.number) }))
    $sb = [System.Text.StringBuilder]::new()
    # The mode line comes first, so the PM never proposes `next` the apply step would refuse.
    if ($OwnerOnly) { $null = $sb.AppendLine('MODE owner-only: `next` only for tasks with `priority:expedite` (the owner''s label); without it - `backlog`/`close`/duplicate. A `status:next` set during the freeze is approved by the owner: do not move it to backlog.').AppendLine() }
    $null = $sb.AppendLine("# PM triage packet: $Repo").AppendLine()
    $null = $sb.AppendLine('Decide every task below by the rules of `docs/roles/pm.md` ("Triage of agent-filed tasks").')
    $null = $sb.AppendLine('The answer is a JSON array, one object per task, in a file; `scripts/triage-apply.ps1 -Repo ' + $Repo + ' -DecisionFile <file>` applies it:')
    $null = $sb.AppendLine().AppendLine('```json')
    $null = $sb.AppendLine('[{"issue": 1, "decision": "next", "wave": 0, "reason": "one line"},')
    $null = $sb.AppendLine(' {"issue": 2, "decision": "backlog", "reason": "one line: why not now and when to return"},')
    $null = $sb.AppendLine(' {"issue": 3, "decision": "duplicate-of", "target": 1, "reason": "one line"},')
    $null = $sb.AppendLine(' {"issue": 4, "decision": "already-fixed-by", "target": 99, "reason": "the PR that already did it"},')
    $null = $sb.AppendLine(' {"issue": 5, "decision": "close", "reason": "one line"},')
    $null = $sb.AppendLine(' {"issue": 6, "decision": "absorbed-by", "target": 123, "reason": "the rework that will replace this code"}]')
    $null = $sb.AppendLine('```').AppendLine()
    $null = $sb.AppendLine("## Tasks awaiting triage ($(@($Items).Count))").AppendLine()
    foreach ($it in @($Items)) {
        $urgent = Get-IntakeUrgentReason -Body $it.body
        $null = $sb.AppendLine("### #$($it.number) $($it.title)").AppendLine()
        $null = $sb.AppendLine("Labels: $(Format-TriageLabels $it.labels); filed: $($it.createdAt)$(if ($urgent) { "; urgent: $urgent" })").AppendLine()
        $null = $sb.AppendLine('````').AppendLine(([string]$it.body).Trim()).AppendLine('````').AppendLine()
        $cands = @(Get-TriageDuplicateCandidates -Item $it -OpenIssues $OpenIssues -ClosedIssues $closedForCandidates -Prs (@($MergedPrs) + @($OpenPrs)))
        if ($cands.Count -eq 0) { $null = $sb.AppendLine('No duplicate candidates.').AppendLine(); continue }
        $null = $sb.AppendLine('Duplicate / already-done candidates:')
        foreach ($c in ($cands | Select-Object -First 10)) {
            $null = $sb.AppendLine("- $($c.Kind) #$($c.Number) $($c.Title) - shared: $($c.Shared -join ', ')")
        }
        $null = $sb.AppendLine()
    }
    if (@($NotReady).Count -gt 0) {
        $null = $sb.AppendLine("## In status:next, body not ready for the gates ($(@($NotReady).Count))").AppendLine()
        $null = $sb.AppendLine('Fill in what is missing yourself (`gh issue edit`: the neighbouring-cases section, `--milestone`) or answer `not-ready` with the reason - `{"issue": 6, "decision": "not-ready", "reason": "what is missing"}`:').AppendLine()
        foreach ($n in @($NotReady)) { $null = $sb.AppendLine("- #$($n.Number) $($n.Title) - $(Format-IssueBodyGaps -Gaps $n.Gaps)") }
        $null = $sb.AppendLine()
    }
    if (@($BacklogItems).Count -gt 0) {
        $null = $sb.AppendLine("## The queue is empty, places are free: status:backlog ($(@($BacklogItems).Count))").AppendLine()
        $null = $sb.AppendLine('Decide each one: back to work (`next` + wave), stay in backlog with the reason and the condition to return (`backlog`), or close (`close`):').AppendLine()
        foreach ($b in @($BacklogItems | Sort-Object { [int]$_.number })) {
            $null = $sb.AppendLine("- #$($b.number) $($b.title) [$(Format-TriageLabels $b.labels)]")
            if ($b.body) { $null = $sb.AppendLine('  ````').AppendLine(([string]$b.body).Trim()).AppendLine('  ````') }
        }
        $null = $sb.AppendLine()
    }
    if (@($RuleViolations).Count -gt 0) {
        $null = $sb.AppendLine("## A conveyor rule made in the game, not in anwisa ($(@($RuleViolations).Count))").AppendLine()
        # Issue-intake accepts these English wiring lines and their old Russian forms.
        $null = $sb.AppendLine('A game task refers to anwisa, carries area:ci/area:tooling/type:process and has no `Wires anwisa#N` / `Paired task anwisa#N` line. Decide: `absorbed-by` / `duplicate-of` an anwisa task, or add the marker to the body (`gh issue edit`):').AppendLine()
        foreach ($v in @($RuleViolations)) { $null = $sb.AppendLine("- #$($v.number) $($v.title)") }
        $null = $sb.AppendLine()
    }
    $reworks = @(Select-TriageReworks -Issues $OpenIssues)
    $null = $sb.AppendLine("## Open reworks ($($reworks.Count))").AppendLine()
    $null = $sb.AppendLine('If the defect lies in code one of them will replace, answer `absorbed-by` - `{"issue": 7, "decision": "absorbed-by", "target": 123, "reason": "what is replaced"}`: the task goes to the backlog, blocked by the rework.').AppendLine()
    foreach ($r in $reworks) { $null = $sb.AppendLine("- #$($r.number) $($r.title)") }
    if ($reworks.Count -eq 0) { $null = $sb.AppendLine('No open reworks.') }
    $null = $sb.AppendLine()
    if ($Holds) { $null = $sb.Append((Format-TriageHoldsSection -Holds $Holds -Repo $Repo)) }
    $null = $sb.AppendLine("## Open issues ($(@($OpenIssues).Count))").AppendLine()
    foreach ($i in @($OpenIssues | Sort-Object { [int]$_.number })) { $null = $sb.AppendLine("- #$($i.number) $(Get-TriageStatusName $i.labels) $($i.title)") }
    $null = $sb.AppendLine().AppendLine("## Closed in the last $ClosedDays days ($(@($ClosedIssues).Count))").AppendLine()
    $null = $sb.AppendLine('Find older closed issues with `pwsh scripts/issue-search.ps1 -Repo ' + $Repo + ' -Query "words" -State closed` (up to 10 lines `#N state title`).').AppendLine()
    foreach ($i in @($ClosedIssues | Sort-Object { [int]$_.number })) { $null = $sb.AppendLine("- #$($i.number) $($i.title) ($($i.stateReason))") }
    foreach ($set in @(@{ Name = "PRs merged in the last $MergedHours h"; Prs = $MergedPrs }, @{ Name = 'Open PRs'; Prs = $OpenPrs })) {
        $null = $sb.AppendLine().AppendLine("## $($set.Name) ($(@($set.Prs).Count))").AppendLine()
        foreach ($p in @($set.Prs | Sort-Object { [int]$_.number })) {
            $files = @($p.files | ForEach-Object { $_.path })
            $shown = (@($files | Select-Object -First 15) -join ', ') + $(if ($files.Count -gt 15) { ", (+$($files.Count - 15))" } else { '' })
            $null = $sb.AppendLine("- PR #$($p.number) $($p.title) - files: $shown")
        }
    }
    return $sb.ToString()
}

function Invoke-TriagePacketMain {
    Set-GhOutputEncoding
    $gh = Resolve-GhExe -GhPath $GhPath
    $now = if ($NowUtc) { $NowUtc.ToUniversalTime() } else { [datetime]::UtcNow }
    $open = @(Get-TriageJson -GhExe $gh -GhArgs @('issue', 'list', '--repo', $Repo, '--state', 'open', '--limit', '1000', '--json', 'number,title,body,labels,createdAt,milestone'))
    $items = @(Select-TriageUntriaged -Issues $open)
    $notReady = @(Select-TriageNotReady -Issues $open)
    if ($Issue -gt 0) {
        $items = @($items | Where-Object { [int]$_.number -eq $Issue })
        $notReady = @($notReady | Where-Object { $_.Number -eq $Issue })
    }
    $holds = Get-TriageHolds -GhExe $gh -Repo $Repo -HarnessRoot $HarnessRoot -NowUtc $now
    if ($Issue -gt 0) { $holds = [pscustomobject]@{ StaleClaims = @(); BacklogPrs = @() } }
    $backlogItems = @()
    if (@($BacklogIssues).Count -gt 0 -and $Issue -le 0) {
        $taken = @(@($items | ForEach-Object { [int]$_.number }) + @($notReady | ForEach-Object { [int]$_.Number }))
        $backlogItems = @($open | Where-Object { $_ -and (@($_.labels | ForEach-Object { [string]$_.name }) -contains 'status:backlog') -and ($taken -notcontains [int]$_.number) -and ($BacklogIssues -contains [int]$_.number) })
    }
    $violations = @()
    if ($Issue -le 0) {
        $allBodies = (@($open | ForEach-Object { [string]$_.body }) -join "`n")
        $violations = @(Select-IntakeRuleViolations -Repo $Repo -Issues $open -ClosedAnwisaIssues @(Get-IntakeClosedPairs -GhExe $gh -Body $allBodies))
    }
    if ($items.Count -eq 0 -and $notReady.Count -eq 0 -and @($holds.StaleClaims).Count -eq 0 -and @($holds.BacklogPrs).Count -eq 0 -and $backlogItems.Count -eq 0 -and $violations.Count -eq 0) { return 0 }
    $since = $now.AddDays(-$ClosedDays).ToString('yyyy-MM-dd', [cultureinfo]::InvariantCulture)
    $closed = @(Get-TriageJson -GhExe $gh -GhArgs @('issue', 'list', '--repo', $Repo, '--state', 'closed', '--limit', '300', '--search', "closed:>=$since", '--json', 'number,title,body,stateReason'))
    $searched = @(Get-TriageClosedSearch -GhExe $gh -Repo $Repo -Items $items)
    $mergedSince = $now.AddHours(-$MergedHours).ToString('yyyy-MM-ddTHH:mm:ssZ', [cultureinfo]::InvariantCulture)
    $merged = @(Get-TriageJson -GhExe $gh -GhArgs @('pr', 'list', '--repo', $Repo, '--state', 'merged', '--limit', '200', '--search', "merged:>=$mergedSince", '--json', 'number,title,body,files'))
    $openPrs = @(Get-TriageJson -GhExe $gh -GhArgs @('pr', 'list', '--repo', $Repo, '--state', 'open', '--limit', '200', '--json', 'number,title,body,files'))
    $text = Format-TriagePacket -Repo $Repo -Items $items -OpenIssues $open -ClosedIssues $closed -MergedPrs $merged -OpenPrs $openPrs -ClosedDays $ClosedDays -MergedHours $MergedHours -NotReady $notReady -Holds $holds -BacklogItems $backlogItems -SearchedClosed $searched -RuleViolations $violations -OwnerOnly:(Test-TriageOwnerOnly -Repo $Repo -HarnessRoot $HarnessRoot)
    if ($OutFile) { [System.IO.File]::WriteAllText($OutFile, $text, (New-Object System.Text.UTF8Encoding $false)) } else { [Console]::Out.WriteLine($text) }
    return 0
}

if ($MyInvocation.InvocationName -ne '.') {
    try { exit (Invoke-TriagePacketMain) }
    catch { Write-Host "triage-packet: $($_.Exception.Message)" -ForegroundColor Red; exit 1 }
}
