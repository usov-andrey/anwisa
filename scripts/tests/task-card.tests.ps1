# Pester tests for the task card requirements: scripts/lib/task-card.ps1 - the one list
param([string]$OnlyCase = "")
if ($PSVersionTable.PSVersion.Major -lt 7) {
    $pwsh7 = Get-Command pwsh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $pwsh7) { Write-Host "::error::pwsh (PowerShell 7) was not found on PATH." -ForegroundColor Red; exit 1 }
    $relaunchArgs = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $PSCommandPath)
    if ($OnlyCase) { $relaunchArgs += @("-OnlyCase", $OnlyCase) }
    $proc = Start-Process -FilePath $pwsh7.Source -ArgumentList $relaunchArgs -NoNewWindow -PassThru -Wait
    exit $proc.ExitCode
}

if (-not $env:ANWISA_PESTER_SELFRUN) {
    . (Join-Path $PSScriptRoot "helpers\invoke-pester-selfrun.ps1")
    Invoke-PesterSelfRunOrExit -ScriptPath $PSCommandPath -OnlyCase $OnlyCase
}

Describe "Task card requirements and PM pass" {
    BeforeAll {
        $scripts = Split-Path -Parent $PSScriptRoot
        . (Join-Path $scripts 'lib\branch-name.ps1')
        . (Join-Path $scripts 'lib\task-card.ps1')
        $script:Good = @('status:next', 'type:task', 'wave:1', 'area:tooling')
        function script:Plan($labels, $ms = 'M1', $body = 'text', $cur = '', $open = @('M1', 'M2'), $ref = $null) {
            ConvertTo-TaskCardPlan -Issue 7 -Repo 'o/r' -Labels $labels -Milestone $ms -Body $body -CurrentMilestone $cur -OpenMilestones $open -RefState $ref
        }
        function script:Cmd($plan) { (@($plan.Calls) | ForEach-Object { $_ -join ' ' }) -join "`n" }
    }

    It "a fit card has no problems and no repair" {
        @(Get-TaskCardProblems -Labels $script:Good -Milestone 'M1' -Body 'x').Count | Should -Be 0
        @((Plan $script:Good).Calls).Count | Should -Be 0
    }

    It "AC-1: a game card with bug and no type:* gets type:defect and a reason comment" {
        $p = Plan @('status:next', 'bug', 'wave:1', 'area:game')
        $c = Cmd $p
        $c | Should -Match '--add-label type:defect'
        $c | Should -Match '--remove-label bug'
        $c | Should -Match 'issue comment 7 .*type:defect'
        @($p.Unfixed).Count | Should -Be 0
    }

    It "AC-2: no wave or area goes to backlog with the reason; a missing milestone is put" {
        $p = Plan @('status:next', 'type:task', 'area:game') 'M1'
        (Cmd $p) | Should -Match '--add-label status:backlog --remove-label status:next'
        (Cmd $p) | Should -Match 'no wave'
        $q = Plan $script:Good '' 'x' 'Cur'
        (Cmd $q) | Should -Match '--milestone Cur'
        @($q.Unfixed).Count | Should -Be 0
        $r = Plan $script:Good '' 'x' '' @('A', 'B')
        (Cmd $r) | Should -Match 'status:backlog'
        $s = Plan $script:Good '' 'x' '' @('Only')
        (Cmd $s) | Should -Match '--milestone Only'
    }

    It "No current milestone: a repo without a current milestone has no milestone rule; other rules still apply" {
        @(Get-TaskCardProblems -Labels $script:Good -Milestone '' -Body 'x' -SkipMilestone).Count | Should -Be 0
        @(Get-TaskCardProblems -Labels $script:Good -Milestone '' -Body 'x').Count | Should -Be 1
        $p = ConvertTo-TaskCardPlan -Issue 7 -Repo 'o/r' -Labels $script:Good -Milestone '' -Body 'x' -OpenMilestones @('A', 'B') -SkipMilestone
        @($p.Calls).Count | Should -Be 0
        $q = ConvertTo-TaskCardPlan -Issue 7 -Repo 'o/r' -Labels @('status:next', 'type:task', 'wave:1') -Milestone '' -Body 'x' -OpenMilestones @('A', 'B') -SkipMilestone
        (Cmd $q) | Should -Match 'no area'
        (Cmd $q) | Should -Not -Match 'milestone'
    }

    It "AC-3: umbrella, digest and journal lose their status" {
        foreach ($k in 'umbrella', 'digest', 'journal') {
            $p = Plan (@($script:Good) + $k)
            (Cmd $p) | Should -Match '--remove-label status:next'
            (Cmd $p) | Should -Match 'issue comment 7'
        }
    }

    It "two queue statuses keep the less eager one" {
        $p = Plan (@($script:Good) + 'status:backlog')
        (Cmd $p) | Should -Match '--remove-label status:next'
    }

    It "Retired triage label: status:next + the retired triage label is not a second status; only the retired one is removed" {
        $retired = Get-RetiredTriageLabel
        @(Get-TaskCardProblems -Labels (@($script:Good) + $retired) -Milestone 'M1' -Body 'x').Count | Should -Be 0
        $p = Plan (@($script:Good) + $retired)
        (Cmd $p) | Should -Be "issue edit 7 --repo o/r --remove-label $retired"
        (Cmd $p) | Should -Not -Match 'status:next'
        # neighbours: a card that is also repaired, or demoted, or a skipped kind, loses it too and keeps the right statuses
        (Cmd (Plan (@($script:Good) + $retired) '' 'x' 'Cur')) | Should -Match "--remove-label $retired"
        (Cmd (Plan (@('status:next', 'type:task', 'area:game', $retired)))) | Should -Match "--remove-label status:next,$retired"
        (Cmd (Plan (@($script:Good) + $retired + 'umbrella'))) | Should -Match "--remove-label status:next,$retired"
        # two real statuses are still a conflict, the retired label never counts toward it
        $q = Plan (@($script:Good) + 'status:backlog' + $retired)
        (Cmd $q) | Should -Match 'kept `status:backlog`'
    }

    It "a held card (status:in-progress) is left alone" {
        @((Plan @('status:next', 'status:in-progress', 'bug')).Calls).Count | Should -Be 0
    }

    It "an empty body and a stale duplicate reference go to backlog" {
        (Cmd (Plan $script:Good 'M1' '')) | Should -Match 'empty body'
        $ref = { param($n) if ($n -eq 55) { 'closed' } else { 'open' } }
        (Cmd (Plan $script:Good 'M1' 'duplicate of #55' '' @() $ref)) | Should -Match 'closed tasks: #55'
        @((Plan $script:Good 'M1' 'see #55 history' '' @() $ref).Calls).Count | Should -Be 0
    }

    It "English keywords AC-1: the dependency/duplicate reader takes the English keywords" {
        $ref = { param($n) if ($n -eq 55) { 'closed' } else { 'open' } }
        foreach ($body in 'duplicate of #55', 'blocked by #55', 'blocked-by #55', 'depends on #55') {
            (Get-TaskCardProblems -Labels $script:Good -Milestone 'M1' -Body $body -RefState $ref)[0].Code | Should -Be 'stale-ref' -Because "EN: $body"
        }
    }

    It "English keywords AC-2: the stale-ref comment is English, and it suppresses the repeat" {
        $ref = { param($n) 'closed' }
        $body = 'duplicate of #55'
        $hash = Get-TaskCardBodyHash -Body $body
        $first = ConvertTo-TaskCardPlan -Issue 7 -Repo 'o/r' -Labels $script:Good -Milestone 'M1' -Body $body -RefState $ref -CardComments { @() }
        (Cmd $first) | Should -Match ([regex]::Escape("PM, task card: ``status:backlog``, not fit to start. Reason: body refers to closed tasks: #55 (body: $hash)."))
        (Cmd $first) | Should -Not -Match '[\u0410-\u044F\u0401\u0451]'
        $english = Cmd $first
        @((ConvertTo-TaskCardPlan -Issue 7 -Repo 'o/r' -Labels $script:Good -Milestone 'M1' -Body $body -RefState $ref -CardComments { @($english) }).Calls).Count | Should -Be 0
        # a comment for another body hash does not suppress it
        $other = "PM, task card: ``status:backlog``. Reason: body refers to closed tasks: #55 (body: 000000000000)."
        @((ConvertTo-TaskCardPlan -Issue 7 -Repo 'o/r' -Labels $script:Good -Milestone 'M1' -Body $body -RefState $ref -CardComments { @($other) }).Unfixed).Count | Should -Be 1
    }

    It "AC-4: claim and PM pass read one list" {
        $codes = @(Get-TaskCardRequirements | ForEach-Object { $_.Code })
        # Every problem code the check can emit is a declared requirement.
        $src = Get-Content -LiteralPath (Join-Path $scripts 'lib\task-card.ps1') -Raw
        foreach ($m in [regex]::Matches($src, "& \`$add '([a-z-]+)'")) { $codes | Should -Contain $m.Groups[1].Value }
        # The claim blockers are exactly the ClaimBlocks requirements.
        $blocking = @(Get-TaskCardRequirements | Where-Object { $_.ClaimBlocks } | ForEach-Object { $_.Code } | Sort-Object)
        $blocking | Should -Be @('type-missing', 'type-multiple')
        (Get-TaskCardClaimBlockers -Labels @('bug')).Code | Should -Be @('type-missing')
        # The type labels are the branch-name map's own keys, not a second list.
        (Get-TaskCardTypeLabels | Sort-Object) | Should -Be (@($script:TaskBranchPrefixMap.Keys) | Sort-Object)
        # The pass uses the same library.
    }
}
