# Pester tests for the shared status:next removal guard: scripts/lib/queue-removal-guard.ps1
# and the stale-ref false positive of scripts/lib/task-card.ps1.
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

Describe "Queue removal guard" {
    BeforeAll {
        $scripts = Split-Path -Parent $PSScriptRoot
        . (Join-Path $scripts 'lib\branch-name.ps1')
        . (Join-Path $scripts 'lib\task-card.ps1')
        . (Join-Path $scripts 'lib\queue-removal-guard.ps1')
        . (Join-Path $scripts 'lib\issue-intake.ps1')
        . (Join-Path $scripts 'lib\triage.ps1')
        $script:Now = [datetime]::Parse('2026-10-04T12:00:00Z', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal)
        function script:Ev($minAgo, $label = 'status:backlog') {
            [pscustomobject]@{ event = 'labeled'; label = [pscustomobject]@{ name = $label }; created_at = $script:Now.AddMinutes(-$minAgo).ToString('o') }
        }
        function script:Allow($labels, $size, $places, $events = @(), $rule = '') {
            Test-QueueRemovalAllowed -Labels $labels -QueueSize $size -Places $places -StatusEvents $events -RuleId $rule -NowUtc $script:Now
        }
    }

    It "AC-2: a removal is allowed only while the queue left holds at least the cycle's places" {
        (Allow @('status:next') 11 10).Allowed | Should -BeTrue
        $d = Allow @('status:next') 10 10
        $d.Allowed | Should -BeFalse
        $d.Code | Should -Be 'queue-below-places'
        (Allow @('status:next') 4 10).Code | Should -Be 'queue-below-places'
    }

    It "AC-3: conveyor-blocker is never removed, whatever the queue holds" {
        $d = Allow @('status:next', 'conveyor-blocker') 50 10
        $d.Allowed | Should -BeFalse
        $d.Code | Should -Be 'conveyor-blocker'
        (Allow @(@{ name = 'conveyor-blocker' }) 50 10).Code | Should -Be 'conveyor-blocker'
    }

    It "AC-4: two next/backlog status changes within an hour freeze the task for 30 minutes" {
        $two = @((Ev 50 'status:next'), (Ev 20 'status:backlog'))
        (Allow @('status:next') 50 10 $two).Code | Should -Be 'frozen'
        # the freeze runs 30 minutes from the latest change, then lifts
        $old = @((Ev 80 'status:next'), (Ev 40 'status:backlog'))
        (Allow @('status:next') 50 10 $old).Allowed | Should -BeTrue
        # one change, or two far apart, is no freeze
        (Allow @('status:next') 50 10 @((Ev 5))).Allowed | Should -BeTrue
        (Allow @('status:next') 50 10 @((Ev 200), (Ev 10))).Allowed | Should -BeTrue
        # unrelated labels do not count
        (Allow @('status:next') 50 10 @((Ev 5 'area:tooling'), (Ev 4 'wave:0'))).Allowed | Should -BeTrue
    }

    It "AC-5: a new rule only reports for its first 24 hours, then enforces" {
        $script:QueueRuleStarts['new-rule'] = $script:Now.AddHours(-3)
        $d = Allow @('status:next') 50 10 @() 'new-rule'
        $d.Allowed | Should -BeFalse
        $d.Observe | Should -BeTrue
        $d.Reason | Should -Match 'would remove'
        $script:QueueRuleStarts['new-rule'] = $script:Now.AddHours(-25)
        (Allow @('status:next') 50 10 @() 'new-rule').Allowed | Should -BeTrue
        # an unregistered (older) rule enforces at once
        (Allow @('status:next') 50 10 @() 'task-card').Allowed | Should -BeTrue
        $script:QueueRuleStarts.Remove('new-rule')
    }

    It "AC-6: 'PR-duplicate of; #N' is no duplicate link, a real one still is" {
        $closed = { param($n) 'closed' }
        $g = @('status:next', 'type:task', 'wave:0', 'area:tooling')
        foreach ($body in 'Check: PR-duplicate of; #1637', 'removed "PR-duplicate of; #1637" by mistake', 'PR duplicate of #1637') {
            @(Get-TaskCardProblems -Labels $g -Milestone 'M' -Body $body -RefState $closed).Count | Should -Be 0
        }
        (Get-TaskCardProblems -Labels $g -Milestone 'M' -Body 'duplicate of #1637' -RefState $closed)[0].Code | Should -Be 'stale-ref'
        (Get-TaskCardProblems -Labels $g -Milestone 'M' -Body 'blocked by #1637' -RefState $closed)[0].Code | Should -Be 'stale-ref'
    }

    It "reopen AC-1/AC-5: a dependency on a ref closed as completed or a merged PR is no stale-ref" {
        $met = { param($n) 'closed-met' }
        $g = @('status:next', 'type:task', 'wave:0', 'area:tooling')
        foreach ($body in 'Depends on #1397', 'blocked by #1397', 'blocked-by #1397', 'depends on #1397') {
            @(Get-TaskCardProblems -Labels $g -Milestone 'M' -Body $body -RefState $met).Count | Should -Be 0
        }
    }

    It "reopen AC-2: a dependency on a ref closed not_planned or an unmerged PR still is stale-ref" {
        $notMet = { param($n) 'closed' }
        $g = @('status:next', 'type:task', 'wave:0', 'area:tooling')
        (Get-TaskCardProblems -Labels $g -Milestone 'M' -Body 'Depends on #1397' -RefState $notMet)[0].Code | Should -Be 'stale-ref'
    }

    It "reopen AC-3: a duplicate keyword on a ref closed as completed still is stale-ref" {
        $met = { param($n) 'closed-met' }
        $g = @('status:next', 'type:task', 'wave:0', 'area:tooling')
        (Get-TaskCardProblems -Labels $g -Milestone 'M' -Body 'duplicate of #1637' -RefState $met)[0].Code | Should -Be 'stale-ref'
    }

    It "a ref qualified with another repository is no stale-ref, a bare one still is" {
        $closed = { param($n) 'closed' }
        $g = @('status:next', 'type:task', 'wave:0', 'area:tooling')
        foreach ($body in 'game#1875 → blocked-by game#2025 (native link)', 'blocked by owner-login/game#2025', 'depends on game#2025', 'duplicate of game#2025') {
            @(Get-TaskCardProblems -Labels $g -Milestone 'M' -Body $body -RefState $closed).Count | Should -Be 0
        }
        (Get-TaskCardProblems -Labels $g -Milestone 'M' -Body 'blocked-by #2025' -RefState $closed)[0].Code | Should -Be 'stale-ref'
        (Get-TaskCardProblems -Labels $g -Milestone 'M' -Body 'game#1875 ↔ blocked by #2025' -RefState $closed)[0].Code | Should -Be 'stale-ref'
    }

    It "a body with a bare cross-repo ref ('#N blocked-by #M') goes to backlog once, not again after the PM returns it" {
        $closed = { param($n) 'closed' }
        $l = @('status:next', 'type:task', 'wave:0', 'area:tooling')
        $body = "- AC-4. Test on this case: #1875 blocked-by #2025, the summary of #2025 names #1875.`nblocked-by game#2025"
        $first = ConvertTo-TaskCardPlan -Issue 2361 -Repo 'o/r' -Labels $l -Milestone 'M' -Body $body -RefState $closed -CardComments { @() }
        @($first.Unfixed).Count | Should -Be 1
        $comment = ($first.Calls | ForEach-Object { $_ -join ' ' }) -join "`n"
        $again = ConvertTo-TaskCardPlan -Issue 2361 -Repo 'o/r' -Labels $l -Milestone 'M' -Body $body -RefState $closed -CardComments { @($comment) }
        @($again.Unfixed).Count | Should -Be 0
        @($again.Calls).Count | Should -Be 0
        # a changed body is checked again
        $edited = ConvertTo-TaskCardPlan -Issue 2361 -Repo 'o/r' -Labels $l -Milestone 'M' -Body ($body + ' (edit)') -RefState $closed -CardComments { @($comment) }
        @($edited.Unfixed).Count | Should -Be 1
    }

    It "AC-7: the night of 03->04.10 - no task leaves for a fixable reason, issue 1837 is not bounced, the queue stays >= places" {
        $places = 10
        # 4 tasks queued with 10 places: every removal of the night is refused by the queue size alone.
        foreach ($n in 2054, 2019, 1940, 2046, 1616, 1615, 1593, 2088, 2133, 2169) {
            (Allow @('status:next', 'wave:0') 4 $places).Allowed | Should -BeFalse
        }
        # A conveyor-blocker task is urgent for the conveyor: never removed, even with a full queue.
        (Allow @('status:next', 'conveyor-blocker') 40 $places).Code | Should -Be 'conveyor-blocker'
        # A quoted duplicate-PR phrase followed by "#N" no longer reads as a closed duplicate.
        $closed = { param($n) 'closed' }
        @(Get-TaskCardProblems -Labels @('status:next', 'type:task', 'wave:0', 'area:tooling') -Milestone 'M' -Body 'Reason: PR-duplicate of; #1637' -RefState $closed).Count | Should -Be 0
        # Next set by the PM, removed by the card check, set again - the third move is frozen.
        $bounce = @((Ev 40 'status:backlog'), (Ev 25 'status:next'), (Ev 12 'status:backlog'))
        (Allow @('status:next') 40 $places $bounce).Code | Should -Be 'frozen'
        # a deep queue lets one removal through, and the guard counts the queue shrinking
        $size = 14
        $removed = 0
        foreach ($i in 1..6) { if ((Allow @('status:next') $size $places).Allowed) { $size--; $removed++ } }
        $removed | Should -Be 4
        $size | Should -Be $places
    }

    It "AC-1: the card check puts area/wave from the queue's neighbors instead of demoting; without neighbors it still demotes" {
        $neighbors = @(@('area:tooling', 'wave:0'), @('area:tooling', 'wave:1'), @('area:docs', 'wave:0'))
        (Get-TaskCardNeighborLabel -Prefix 'area:' -CardLabels $neighbors) | Should -Be 'area:tooling'
        (Get-TaskCardNeighborLabel -Prefix 'wave:' -CardLabels $neighbors) | Should -Be 'wave:0'
        (Get-TaskCardNeighborLabel -Prefix 'area:' -CardLabels @()) | Should -Be ''
        $labels = @('status:next', 'type:defect', 'wave:0')
        $plan = ConvertTo-TaskCardPlan -Issue 2046 -Repo 'o/r' -Labels $labels -Milestone 'M' -Body 'body' -NeighborArea 'area:tooling' -NeighborWave 'wave:0' -CurrentMilestone 'M'
        @($plan.Unfixed).Count | Should -Be 0
        ($plan.Calls[0] -join ' ') | Should -Match 'area:tooling'
        ($plan.Calls[1] -join ' ') | Should -Match 'set `area:tooling`'
        @((ConvertTo-TaskCardPlan -Issue 2046 -Repo 'o/r' -Labels $labels -Milestone 'M' -Body 'body').Unfixed).Count | Should -Be 1
    }

    It "AC-1: a defect without 'Neighbouring cases' gets a stub and stays queued; the milestone is put when known" {
        $issue = [pscustomobject]@{ labels = @(@{ name = 'status:next' }, @{ name = 'type:defect' }); milestone = $null; body = 'What is wrong'; createdAt = '2026-10-01T00:00:00Z' }
        $d = [pscustomobject]@{ issue = 2054; decision = 'not-ready'; reason = 'no section' }
        $p = ConvertTo-TriagePlan -Decision $d -Repo 'o/r' -Labels @('status:next', 'type:defect') -Issue $issue -CurrentMilestone 'v2'
        $p.Error | Should -Be ''
        ($p.Calls | ForEach-Object { $_ -join ' ' }) -join "`n" | Should -Match 'Neighbouring cases'
        ($p.Calls | ForEach-Object { $_ -join ' ' }) -join "`n" | Should -Not -Match 'status:backlog'
        ($p.Calls[0] -join ' ') | Should -Match '--milestone v2'
        # the milestone is unknown: it is no reason to leave the queue, the stub is still put
        $q = ConvertTo-TriagePlan -Decision $d -Repo 'o/r' -Labels @('status:next', 'type:defect') -Issue $issue -Places 10 -QueueSize 4
        $q.Error | Should -Be ''
        ($q.Calls | ForEach-Object { $_ -join ' ' }) -join "`n" | Should -Match 'Neighbouring cases'
    }

    It "AC-1: the PM brief's apply line carries the current milestone title and the places" {
        $b = New-TriageBrief -Repo 'o/r' -Packet 'p' -Places 10 -CurrentMilestone 'v2.0.0 alpha'
        $b | Should -Match ([regex]::Escape('-Places 10 -CurrentMilestone "v2.0.0 alpha"'))
        (New-TriageBrief -Repo 'o/r' -Packet 'p' -Places 10) | Should -Not -Match 'CurrentMilestone'
    }

    It "AC-7: the whole night through the new rules - nothing leaves for a fixable reason" {
        $places = 10
        # 21:25 body check: defects without the section and without a milestone are repaired in place
        foreach ($n in 2054, 2019, 1940) {
            $issue = [pscustomobject]@{ labels = @(@{ name = 'status:next' }, @{ name = 'type:defect' }); milestone = $null; body = 'x'; createdAt = '2026-10-03T00:00:00Z' }
            $p = ConvertTo-TriagePlan -Decision ([pscustomobject]@{ issue = $n; decision = 'not-ready'; reason = 'r' }) -Repo 'o/r' -Labels @('status:next', 'type:defect') -Issue $issue -CurrentMilestone 'v2' -Places $places -QueueSize 4
            $p.Error | Should -Be ''
            ($p.Calls | ForEach-Object { $_ -join ' ' }) -join "`n" | Should -Not -Match 'status:backlog'
        }
        # 22:58 card check: no area:* is taken from the queue
        foreach ($n in 2046, 1616, 1615, 1593) {
            $plan = ConvertTo-TaskCardPlan -Issue $n -Repo 'o/r' -Labels @('status:next', 'type:task', 'wave:0') -Milestone 'M' -Body 'x' -NeighborArea 'area:tooling'
            @($plan.Unfixed).Count | Should -Be 0
            ($plan.Calls | ForEach-Object { $_ -join ' ' }) -join "`n" | Should -Not -Match 'status:backlog'
        }
        # Issue 1837 is not bounced: its quoted phrase is no duplicate link, and a flip pair freezes it
        $closed = { param($n) 'closed' }
        @((ConvertTo-TaskCardPlan -Issue 1837 -Repo 'o/r' -Labels @('status:next', 'type:task', 'wave:0', 'area:tooling') -Milestone 'M' -Body 'PR-duplicate of; №1637 and #1637' -RefState $closed).Unfixed).Count | Should -Be 0
        (Allow @('status:next') 40 $places @((Ev 40 'status:backlog'), (Ev 25 'status:next'))).Code | Should -Be 'frozen'
    }

    It "a defect without the section and without a milestone (no current one known) gets the stub, not the backlog" {
        $issue = [pscustomobject]@{ labels = @(@{ name = 'status:next' }, @{ name = 'type:defect' }); milestone = $null; body = 'x'; createdAt = '2026-10-20T00:00:00Z' }
        $d = [pscustomobject]@{ issue = 792; decision = 'not-ready'; reason = 'r' }
        $p = ConvertTo-TriagePlan -Decision $d -Repo 'o/r' -Labels @('status:next', 'type:defect') -Issue $issue -Places 10 -QueueSize 4
        $p.Error | Should -Be ''
        $text = ($p.Calls | ForEach-Object { $_ -join ' ' }) -join "`n"
        $text | Should -Match 'Neighbouring cases'
        $text | Should -Not -Match 'status:backlog'
        # neighbour: a milestone-only gap is no reason either
        $only = [pscustomobject]@{ labels = @(@{ name = 'status:next' }, @{ name = 'type:task' }); milestone = $null; body = 'x'; createdAt = '2026-10-20T00:00:00Z' }
        (ConvertTo-TriagePlan -Decision $d -Repo 'o/r' -Labels @('status:next', 'type:task') -Issue $only -Places 10 -QueueSize 4).Error | Should -Match 'milestone'
    }

    It "the events reader parses a multi-page gh output (one object per line) and freezes on it" {
        $a = Get-QueueEventsGhArgs -Repo 'o/r' -Issue 1837
        $a[1] | Should -Be 'repos/o/r/issues/1837/events'
        $a | Should -Contain '--paginate'
        $line = { param($min, $label) (Ev $min $label | ConvertTo-Json -Compress -Depth 4) }
        $page = (& $line 50 'status:next'), (& $line 20 'status:backlog'), 'not json', ''
        $events = @(ConvertFrom-QueueEventsOutput -Output ($page -join "`n"))
        $events.Count | Should -Be 2
        (Allow @('status:next') 50 10 $events).Code | Should -Be 'frozen'
        @(ConvertFrom-QueueEventsOutput -Output '').Count | Should -Be 0
        @(ConvertFrom-QueueEventsOutput -Output $null).Count | Should -Be 0
    }

    It "AC-1..3: the second stale-claim release goes to the backlog only if the guard allows; otherwise it stays in status:next" {
        $row = [pscustomobject]@{ Number = 1; IdleMinutes = 60; PriorReleases = 1 }
        $dec = [pscustomobject]@{ issue = 1; decision = 'release-claim'; reason = 'session limit' }
        $text = { param($p) ($p.Calls | ForEach-Object { $_ -join ' ' }) -join "`n" }
        # queue below places: kept in next, comment says why
        $kept = ConvertTo-TriageHoldPlan -Decision $dec -Repo 'o/r' -StaleClaims @($row) -Labels @('status:in-progress') -Places 10 -QueueSize 4
        $kept.Error | Should -Be ''
        (& $text $kept) | Should -Match 'status:next'
        (& $text $kept) | Should -Not -Match 'status:backlog'
        (& $text $kept) | Should -Match 'queue guard: '
        # conveyor-blocker: never leaves, whatever the queue holds
        $cb = ConvertTo-TriageHoldPlan -Decision $dec -Repo 'o/r' -StaleClaims @($row) -Labels @('status:in-progress', 'conveyor-blocker') -Places 10 -QueueSize 40
        (& $text $cb) | Should -Not -Match 'status:backlog'
        # a full queue: the second release still reaches the backlog
        $full = ConvertTo-TriageHoldPlan -Decision $dec -Repo 'o/r' -StaleClaims @($row) -Labels @('status:in-progress') -Places 10 -QueueSize 40
        (& $text $full) | Should -Match 'status:backlog'
        (& $text $full) | Should -Not -Match 'status:next'
        # no guard configured: the old behavior
        (& $text (ConvertTo-TriageHoldPlan -Decision $dec -Repo 'o/r' -StaleClaims @($row))) | Should -Match 'status:backlog'
    }

}

Describe "PM triage comment markers in English" {
    BeforeAll {
        $scripts = Split-Path -Parent $PSScriptRoot
        . (Join-Path $scripts 'lib\branch-name.ps1')
        . (Join-Path $scripts 'lib\task-card.ps1')
        . (Join-Path $scripts 'lib\queue-removal-guard.ps1')
        . (Join-Path $scripts 'lib\issue-intake.ps1')
        . (Join-Path $scripts 'lib\claim-holder.ps1')
        . (Join-Path $scripts 'lib\triage.ps1')
        $script:Now = [datetime]::Parse('2026-10-04T12:00:00Z', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal)
        function script:StaysPlan([string[]]$bodies) {
            ConvertTo-TriagePlan -Decision ([pscustomobject]@{ issue = 9; decision = 'backlog'; reason = 'r' }) -Repo 'o/r' -Labels @('status:backlog') -CommentBodies $bodies
        }
        function script:StaleRow([object[]]$comments) {
            $issue = [pscustomobject]@{ number = 5; title = 't'; labels = @(@{ name = 'status:in-progress' }); updatedAt = '2026-10-04T10:00:00Z'; comments = $comments }
            @(Select-TriageStaleClaims -Issues @($issue) -Repo 'o/r' -NowUtc $script:Now)[0]
        }
        function script:C([string]$body) { [pscustomobject]@{ body = $body; createdAt = '2026-10-04T09:00:00Z' } }
    }

    It "reader: a last PM 'stays in backlog' comment writes nothing again" {
        $p = StaysPlan @('PM, triage: stays in `status:backlog`. Reason and condition to return: r')
        $p.Unchanged | Should -BeTrue
        @($p.Calls).Count | Should -Be 0
    }

    It "reader: a pre-3.1 'stays' comment with an issue number after the prefix still counts" {
        $legacy = 'PM, triage (' + [char]35 + '1637): stays in `status:backlog`. r'
        (StaysPlan @($legacy)).Unchanged | Should -BeTrue
        (StaysPlan @($legacy, 'PM, triage: from backlog to work, `status:next` + `wave:0`. r')).Unchanged | Should -Not -BeTrue
    }

    It "reader: only the LAST PM triage comment counts" {
        # an older "stays" superseded by a newer "to work" decision: the stay is written again
        $p = StaysPlan @('PM, triage: stays in `status:backlog`. r', 'PM, triage: from backlog to work, `status:next` + `wave:0`. r')
        $p.Unchanged | Should -Not -BeTrue
        @($p.Calls).Count | Should -Be 1
        # and the reverse: an older decision, a newer stay
        (StaysPlan @('PM, triage: closed. Reason: r', 'PM, triage: stays in `status:backlog`. r')).Unchanged | Should -BeTrue
        # a quoted marker mid-comment is no PM decision
        (StaysPlan @('see "PM, triage: stays in `status:backlog`"')).Unchanged | Should -Not -BeTrue
    }

    It "writer: the comment is English and is read back by the reader" {
        $p = StaysPlan @()
        $text = [string]$p.Calls[0][-1]
        $text.StartsWith('PM, triage: stays in `status:backlog`. ', [StringComparison]::Ordinal) | Should -BeTrue
        $text | Should -Not -Match '[\u0410-\u044F\u0401\u0451]'
        (StaysPlan @($text)).Unchanged | Should -BeTrue
    }

    It "writers: every triage plan comment and the absorbed-by body are English" {
        $all = @(
            ConvertTo-TriagePlan -Decision ([pscustomobject]@{ issue = 9; decision = 'next'; wave = 0; reason = 'r' }) -Repo 'o/r' -Labels @()
            ConvertTo-TriagePlan -Decision ([pscustomobject]@{ issue = 9; decision = 'backlog'; reason = 'r' }) -Repo 'o/r' -Labels @()
            ConvertTo-TriagePlan -Decision ([pscustomobject]@{ issue = 9; decision = 'close'; reason = 'r' }) -Repo 'o/r' -Labels @()
            ConvertTo-TriagePlan -Decision ([pscustomobject]@{ issue = 9; decision = 'duplicate-of'; target = 3; reason = 'r' }) -Repo 'o/r' -Labels @()
            ConvertTo-TriagePlan -Decision ([pscustomobject]@{ issue = 9; decision = 'already-fixed-by'; target = 3; reason = 'r' }) -Repo 'o/r' -Labels @()
            ConvertTo-TriagePlan -Decision ([pscustomobject]@{ issue = 9; decision = 'absorbed-by'; target = 3; reason = 'r' }) -Repo 'o/r' -Labels @() -TargetId 77 -Issue ([pscustomobject]@{ body = 'b' })
            ConvertTo-TriagePlan -Decision ([pscustomobject]@{ issue = 9; decision = 'not-ready'; reason = 'r' }) -Repo 'o/r' -Labels @('status:next')
        )
        foreach ($p in $all) { $p.Error | Should -Be '' }
        $text = ($all | ForEach-Object { $_.Calls } | ForEach-Object { $_ -join ' ' }) -join "`n"
        $text | Should -Not -Match '[\u0410-\u044F\u0401\u0451]'
        $text | Should -Match 'PM, triage: duplicate of #3\.'
        $text | Should -Match 'PM, triage: already done in PR #3\.'
        $text | Should -Match 'Absorbed by #3: '
        $text | Should -Match 'Body not ready: r'
    }

    It "stale-claim marker reader: an earlier release counts" {
        (StaleRow @((C 'PM, stale claim: claim released (no activity for 60 min, no live agent), `status:next`. r'))).PriorReleases | Should -Be 1
        (StaleRow @((C 'PM, stale claim: x'), (C 'PM, stale claim: y'))).PriorReleases | Should -Be 2
        (StaleRow @((C 'an ordinary comment'))).PriorReleases | Should -Be 0
    }

    It "stale-claim writer: the release comment is English and the reader counts it" {
        $row = [pscustomobject]@{ Number = 5; IdleMinutes = 60; PriorReleases = 0 }
        $plan = ConvertTo-TriageHoldPlan -Decision ([pscustomobject]@{ issue = 5; decision = 'release-claim'; reason = 'r' }) -Repo 'o/r' -StaleClaims @($row)
        $comment = [string]$plan.Calls[1][-1]
        $comment | Should -BeLike 'PM, stale claim: *'
        $comment | Should -Not -Match '[\u0410-\u044F\u0401\u0451]'
        (StaleRow @((C $comment))).PriorReleases | Should -Be 1
        $second = ConvertTo-TriageHoldPlan -Decision ([pscustomobject]@{ issue = 5; decision = 'release-claim'; reason = 'r' }) -Repo 'o/r' -StaleClaims @([pscustomobject]@{ Number = 5; IdleMinutes = 60; PriorReleases = 1 })
        (($second.Calls | ForEach-Object { $_ -join ' ' }) -join "`n") | Should -Not -Match '[\u0410-\u044F\u0401\u0451]'
    }

    It "the stale-claim holder is read from an English claim comment" {
        $en = "**Task holder**`n`n- Agent: worker-en`n- Branch: ``feature/issue-5``"
        (StaleRow @((C $en))).Holder | Should -Be 'worker-en'
    }
}
