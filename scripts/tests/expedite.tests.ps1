# Expedite lane: runs-on choice, fallback victim choice, and the entry script's
# label set/clear, dispatch and preempt log - all against a mocked `gh`.

if (-not $env:ANWISA_PESTER_SELFRUN) {
    . (Join-Path $PSScriptRoot "helpers\invoke-pester-selfrun.ps1")
    Invoke-PesterSelfRunOrExit -ScriptPath $PSCommandPath
}

Describe 'expedite lane' {
    BeforeAll {
        $script:ScriptsDir = Split-Path -Parent $PSScriptRoot
        $script:RepoRoot = Split-Path -Parent $script:ScriptsDir
        . (Join-Path $script:ScriptsDir 'expedite.ps1')

        function script:New-Job([long]$RunId, [int]$Pr, [string]$Status, [string]$StartedAt, [hashtable]$Extra = @{}) {
            $o = [ordered]@{
                RunId = $RunId; PrNumber = $Pr; Status = $Status; Lane = 'verify'; HeadSha = 'h'; PrHeadSha = 'h'
                ReviewDecision = ''; IsDraft = $false; Urgent = $false; StartedAt = $StartedAt; CreatedAt = $StartedAt
            }
            foreach ($k in $Extra.Keys) { $o[$k] = $Extra[$k] }
            [pscustomobject]$o
        }
    }

    Context 'runs-on choice' {
        It 'priority:expedite or conveyor-blocker on the PR or on a closing issue -> expedite runner' {
            Get-ExpediteRunnerLabel -PrLabels @('priority:expedite') | Should -Be 'expedite'
            Get-ExpediteRunnerLabel -PrLabels @('type:process') -IssueLabels @('priority:expedite') | Should -Be 'expedite'
            Get-ExpediteRunnerLabel -IssueLabels @('conveyor-blocker') | Should -Be 'expedite'
        }
        It 'wave:0 alone is not urgent' {
            Get-ExpediteRunnerLabel -PrLabels @('wave:0') | Should -Be 'verify'
            Get-ExpediteRunnerLabel -PrLabels @('type:process') -IssueLabels @('wave:0') | Should -Be 'verify'
            Test-ExpediteUrgent -PrLabels @('wave:0') -IssueLabels @('wave:0') | Should -BeFalse
            $script:ExpediteTriggerLabels | Should -Not -Contain 'wave:0'
        }
        It 'any other PR -> the regular verify runner' {
            Get-ExpediteRunnerLabel -PrLabels @('type:process', 'wave:3') -IssueLabels @('status:next') | Should -Be 'verify'
            Get-ExpediteRunnerLabel | Should -Be 'verify'
        }
        It 'verify.yml runs-on expression names exactly the trigger labels and the two runner labels' {
            $yml = [IO.File]::ReadAllText((Join-Path $script:RepoRoot '.github/workflows/verify.yml'))
            # The required `verify` job's own runs-on line; other jobs of the file (reuse,
            # verify-template shards) run on fixed lanes.
            $verifyJob = [regex]::Match($yml, '(?ms)^  verify-main:\r?\n(?<job>.*?)(?=^  \S|\z)').Groups['job'].Value
            $line = ($verifyJob -split "`n" | Where-Object { $_ -match '^\s+runs-on:' } | Select-Object -First 1)
            $line | Should -Not -BeNullOrEmpty
            $named = @([regex]::Matches($line, "labels\.\*\.name, '([^']+)'") | ForEach-Object { $_.Groups[1].Value } | Sort-Object)
            $named | Should -Be @($script:ExpediteTriggerLabels | Sort-Object)
            $line | Should -Match "&& 'expedite' \|\| 'verify'"
            $line | Should -Match "workflow_dispatch' && inputs\.lane"
        }
        It 'a rerun reuses a green dispatched run via a reuse job, never moving other reruns to expedite' {
            $yml = [IO.File]::ReadAllText((Join-Path $script:RepoRoot '.github/workflows/verify.yml'))
            $yml | Should -Match "event=workflow_dispatch&status=success&head_sha="
            $yml | Should -Match "(?s)reuse:\s+runs-on: \$\{\{ [^\r\n]* \|\| 'gates' \}\}.*?actions: read"
            $yml | Should -Match 'needs: reuse'
            # a failed lookup must fall back to running both lanes
            $yml | Should -Match '(?s)id: reuse\s+if: [^\r\n]*\s+continue-on-error: true'
            $yml | Should -Not -Match '(?m)^    continue-on-error:'
            $yml | Should -Match "total_count'\) \|\| n=0"
            $yml | Should -Match "\*\[!0-9\]\*\) n=0"
            $mainJob = [regex]::Match($yml, '(?ms)^  verify-main:\r?\n(?<job>.*?)(?=^  \S|\z)').Groups['job'].Value
            $mainJob | Should -Match "(?m)^    if: needs\.reuse\.outputs\.reuse != 'true'$"
            $line = ($mainJob -split "`n" | Where-Object { $_ -match '^\s+runs-on:' } | Select-Object -First 1)
            $line | Should -Match "workflow_dispatch' && inputs\.lane"
            $line | Should -Not -Match 'run_attempt'
            $required = [regex]::Match($yml, '(?ms)^  verify:\r?\n(?<job>.*?)(?=^  \S|\z)').Groups['job'].Value
            $required | Should -Match '(?m)^    if: always\(\)$'
            $required | Should -Match "REUSED: \$\{\{ needs\.reuse\.outputs\.reuse \}\}"
        }
        It 'expedite.yml sync filter names exactly the trigger labels' {
            $yml = [IO.File]::ReadAllText((Join-Path $script:RepoRoot '.github/workflows/expedite.yml'))
            $m = [regex]::Match($yml, "fromJSON\('(\[[^\]]+\])'\)")
            @(($m.Groups[1].Value | ConvertFrom-Json) | Sort-Object) | Should -Be @($script:ExpediteTriggerLabels | Sort-Object)
        }
    }

    Context 'victim choice' {
        It 'prefers a run whose head is superseded over a rework PR and over a plain run' {
            $plan = Get-ExpeditePreemptPlan -Candidates @(
                (New-Job 1 11 'in_progress' '2026-09-30T10:00:00Z'),
                (New-Job 2 12 'in_progress' '2026-09-30T10:05:00Z' @{ ReviewDecision = 'CHANGES_REQUESTED' }),
                (New-Job 3 13 'in_progress' '2026-09-30T09:00:00Z' @{ HeadSha = 'old'; PrHeadSha = 'new' }))
            $plan.Running.RunId | Should -Be 3
            $plan.Reason | Should -Be 'superseded-head'
        }
        It 'without a superseded run, prefers a CHANGES_REQUESTED or draft PR' {
            $plan = Get-ExpeditePreemptPlan -Candidates @(
                (New-Job 1 11 'in_progress' '2026-09-30T10:30:00Z'),
                (New-Job 2 12 'in_progress' '2026-09-30T10:05:00Z' @{ IsDraft = $true }))
            $plan.Running.RunId | Should -Be 2
            $plan.Reason | Should -Be 'pr-in-rework'
        }
        It 'otherwise picks the run that started last (least work lost)' {
            $plan = Get-ExpeditePreemptPlan -Candidates @(
                (New-Job 1 11 'in_progress' '2026-09-30T10:00:00Z'),
                (New-Job 2 12 'in_progress' '2026-09-30T10:20:00Z'))
            $plan.Running.RunId | Should -Be 2
            $plan.Reason | Should -Be 'least-sunk-work'
        }
        It 'an urgent PR is never a victim, even with a superseded head or while queued' {
            $plan = Get-ExpeditePreemptPlan -Candidates @(
                (New-Job 1 11 'in_progress' '2026-09-30T10:00:00Z' @{ Urgent = $true; HeadSha = 'old'; PrHeadSha = 'new' }),
                (New-Job 2 12 'queued' '2026-09-30T10:01:00Z' @{ Urgent = $true }))
            $plan.Running | Should -BeNullOrEmpty
            @($plan.QueuedAhead).Count | Should -Be 0
            $plan.Reason | Should -Be 'no-eligible-victim'
        }
        It 'queued non-urgent runs are moved behind, oldest first; no running victim when a runner is idle' {
            $plan = Get-ExpeditePreemptPlan -NeedsRunner $false -Candidates @(
                (New-Job 1 11 'in_progress' '2026-09-30T10:00:00Z'),
                (New-Job 5 15 'queued' '2026-09-30T10:09:00Z'),
                (New-Job 4 14 'queued' '2026-09-30T10:08:00Z'))
            $plan.Running | Should -BeNullOrEmpty
            @($plan.QueuedAhead | ForEach-Object RunId) | Should -Be @(4, 5)
        }
    }

    Context 'expedite.ps1 against a mocked gh' {
        BeforeEach {
            $script:Calls = New-Object System.Collections.Generic.List[string]
            $script:Pr = @{ number = 1402; state = 'OPEN'; labels = @(@{ name = 'type:process' }); headRefName = 'fix/issue-1401'; headRefOid = 'aaa'; isDraft = $false; reviewDecision = ''; closingIssuesReferences = @(@{ number = 1401 }) }
            $script:IssueObj = @{ number = 1401; state = 'OPEN'; labels = @(@{ name = 'status:in-progress' }); closedByPullRequestsReferences = @(@{ number = 1402 }) }
            $script:Other = @{ number = 1395; state = 'OPEN'; labels = @(@{ name = 'type:task' }); headRefName = 'feat/issue-1390'; headRefOid = 'bbb'; isDraft = $false; reviewDecision = 'CHANGES_REQUESTED'; closingIssuesReferences = @() }
            $script:Urgent2 = @{ number = 1409; state = 'OPEN'; labels = @(@{ name = 'priority:expedite' }); headRefName = 'fix/issue-1408'; headRefOid = 'ccc'; isDraft = $false; reviewDecision = ''; closingIssuesReferences = @() }
            $script:InFlight = @()   # workflow_runs
            $script:JobsByRun = @{}  # run id -> jobs
            Mock Resolve-GhExe { 'gh' }
            Mock Resolve-RepoSlug { 'o/r' }
            Mock Start-Sleep {}
            Mock Invoke-Gh {
                param([string]$GhExe, [string[]]$GhArgs)
                $j = $GhArgs -join ' '
                $script:Calls.Add($j)
                $ok = { param($o) [pscustomobject]@{ ExitCode = 0; Output = ($o | ConvertTo-Json -Depth 10 -Compress); StdErr = '' } }
                switch -Regex ($j) {
                    '^pr view 1402 ' { return & $ok $script:Pr }
                    '^issue view 1401 ' { return & $ok $script:IssueObj }
                    '^pr list ' { return & $ok @($script:Pr, $script:Other, $script:Urgent2) }
                    '^api repos/o/r/actions/runs\?status=in_progress' { return & $ok @{ workflow_runs = @($script:InFlight) } }
                    '^api repos/o/r/actions/runs\?status=' { return & $ok @{ workflow_runs = @() } }
                    '^api repos/o/r/actions/runs/(\d+)/jobs' { return & $ok @{ jobs = @($script:JobsByRun[$Matches[1]]) } }
                    '^api repos/o/r/actions/runs/\d+$' { return & $ok @{ status = 'completed' } }
                    '^api repos/o/r/commits/.*/check-runs' { return & $ok @{ check_runs = @() } }
                    default { return [pscustomobject]@{ ExitCode = 0; Output = ''; StdErr = '' } }
                }
            }
        }

        It 'sets priority:expedite on the PR and its issue, records the reason, dispatches verify on the expedite lane' {
            $log = Invoke-ExpediteMain -Pr 1402 -Reason 'blocks every loop worker'
            $script:Calls | Should -Contain 'api -X POST repos/o/r/issues/1402/labels -f labels[]=priority:expedite'
            $script:Calls | Should -Contain 'api -X POST repos/o/r/issues/1401/labels -f labels[]=priority:expedite'
            @($script:Calls | Where-Object { $_ -like 'api -X POST repos/o/r/issues/140?/comments -f body=*blocks every loop worker*' }).Count | Should -Be 2
            $script:Calls | Should -Contain 'workflow run verify.yml --repo o/r --ref fix/issue-1401 -f pr=1402 -f lane=expedite'
            @($script:Calls | Where-Object { $_ -like 'run cancel*' }).Count | Should -Be 0
            ($log -join "`n") | Should -Match 'lane=expedite'
        }

        It 'in the supplier repository: labels and dispatch as usual, the reason goes to the log and the job summary, no comment (ADR-014)' {
            # The mocked repository o/r stands in for the supplier the manifest names.
            Mock Get-AnwisaSupplierRepo { 'o/r' }
            $summary = Join-Path ([IO.Path]::GetTempPath()) ('expedite-summary-' + [guid]::NewGuid().ToString('N') + '.md')
            $saved = $env:GITHUB_STEP_SUMMARY
            $env:GITHUB_STEP_SUMMARY = $summary
            try {
                $log = Invoke-ExpediteMain -Pr 1402 -Reason 'blocks every loop worker'
                $script:Calls | Should -Contain 'api -X POST repos/o/r/issues/1402/labels -f labels[]=priority:expedite'
                $script:Calls | Should -Contain 'api -X POST repos/o/r/issues/1401/labels -f labels[]=priority:expedite'
                @($script:Calls | Where-Object { $_ -match '/comments\b|^(issue|pr) comment ' }).Count | Should -Be 0
                $script:Calls | Should -Contain 'workflow run verify.yml --repo o/r --ref fix/issue-1401 -f pr=1402 -f lane=expedite'
                @($log | Where-Object { $_ -match '^#140[12], not posted as a comment \(ADR-014\): .*blocks every loop worker' }).Count | Should -Be 2
                ([IO.File]::ReadAllText($summary)) | Should -Match '(?s)#### expedite: #1402.*blocks every loop worker'
            }
            finally {
                $env:GITHUB_STEP_SUMMARY = $saved
                Remove-Item -LiteralPath $summary -Force -ErrorAction SilentlyContinue
            }
        }

        It 'an explicit call without -Reason is refused' {
            { Invoke-ExpediteMain -Pr 1402 } | Should -Throw '*-Reason*'
        }

        It '-Sync on a PR with no trigger label anywhere changes nothing' {
            $log = Invoke-ExpediteMain -Pr 1402 -Sync
            @($script:Calls | Where-Object { $_ -like 'api -X POST*' -or $_ -like 'workflow run*' }).Count | Should -Be 0
            ($log -join "`n") | Should -Match 'not urgent'
        }

        It '-Sync mirrors a conveyor-blocker closing issue onto the PR with an auto reason' {
            $script:IssueObj.labels = @(@{ name = 'conveyor-blocker' })
            [void](Invoke-ExpediteMain -Pr 1402 -Sync)
            $script:Calls | Should -Contain 'api -X POST repos/o/r/issues/1402/labels -f labels[]=priority:expedite'
            @($script:Calls | Where-Object { $_ -like '*comments -f body=*auto (expedite.yml): carries conveyor-blocker*' }).Count | Should -BeGreaterThan 0
        }

        It '-Sync does not turn a wave:0 closing issue into priority:expedite' {
            $script:IssueObj.labels = @(@{ name = 'wave:0' })
            $log = Invoke-ExpediteMain -Pr 1402 -Sync
            @($script:Calls | Where-Object { $_ -like 'api -X POST*' -or $_ -like 'workflow run*' }).Count | Should -Be 0
            ($log -join "`n") | Should -Match 'not urgent'
        }

        It '-Sync reads the task of a `part of #N` PR with no closing reference' {
            $script:Pr.closingIssuesReferences = @(); $script:Pr.body = 'part of #1401'
            $script:IssueObj.labels = @(@{ name = 'conveyor-blocker' })
            [void](Invoke-ExpediteMain -Pr 1402 -Sync)
            $script:Calls | Should -Contain 'api -X POST repos/o/r/issues/1402/labels -f labels[]=priority:expedite'
        }

        It '-Sync ignores a `Refs #N` citation' {
            $script:Pr.closingIssuesReferences = @(); $script:Pr.body = 'Refs #1401'
            $script:IssueObj.labels = @(@{ name = 'conveyor-blocker' })
            [void](Invoke-ExpediteMain -Pr 1402 -Sync)
            @($script:Calls | Where-Object { $_ -like 'api -X POST*' }).Count | Should -Be 0
        }

        It '-Clear removes the label from a merged PR and the issue it closed' {
            $script:Pr.state = 'MERGED'; $script:Pr.labels = @(@{ name = 'priority:expedite' })
            $script:IssueObj.labels = @(@{ name = 'priority:expedite' }); $script:IssueObj.state = 'CLOSED'
            [void](Invoke-ExpediteMain -Pr 1402 -Clear)
            $script:Calls | Should -Contain 'api -X DELETE repos/o/r/issues/1402/labels/priority%3Aexpedite'
            $script:Calls | Should -Contain 'api -X DELETE repos/o/r/issues/1401/labels/priority%3Aexpedite'
        }

        It 'reserved runner busy with another urgent PR: dispatch on the regular lane, cancel + re-queue the rework run, log it on the PR' {
            $script:InFlight = @(
                @{ id = 901; path = '.github/workflows/verify.yml'; head_branch = 'fix/issue-1408'; head_sha = 'ccc'; created_at = '2026-09-30T10:00:00Z' },
                @{ id = 902; path = '.github/workflows/verify.yml'; head_branch = 'feat/issue-1390'; head_sha = 'bbb'; created_at = '2026-09-30T10:01:00Z' })
            $script:JobsByRun['901'] = @(@{ status = 'in_progress'; labels = @('expedite'); started_at = '2026-09-30T10:00:10Z' })
            $script:JobsByRun['902'] = @(@{ status = 'in_progress'; labels = @('verify'); started_at = [datetime]::UtcNow.AddMinutes(-2).ToString('o') })
            [void](Invoke-ExpediteMain -Pr 1402 -Reason 'second urgent' -VerifyRunnerCount 1)
            $script:Calls | Should -Contain 'workflow run verify.yml --repo o/r --ref fix/issue-1401 -f pr=1402 -f lane=verify'
            $script:Calls | Should -Contain 'run cancel 902 --repo o/r'
            $script:Calls | Should -Contain 'run rerun 902 --repo o/r'
            $script:Calls | Should -Not -Contain 'run cancel 901 --repo o/r'
            @($script:Calls | Where-Object { $_ -like 'api -X POST repos/o/r/issues/1402/comments -f body=*preempt log*cancelled run 902 of #1395*reason=pr-in-rework*re-queued*' }).Count | Should -Be 1
        }

        It 'probe shards and the gates verdict do not count as regular runners to preempt' {
            $script:InFlight = @(
                @{ id = 901; path = '.github/workflows/verify.yml'; head_branch = 'fix/issue-1408'; head_sha = 'ccc'; created_at = '2026-09-30T10:00:00Z' },
                @{ id = 902; path = '.github/workflows/verify.yml'; head_branch = 'feat/issue-1390'; head_sha = 'bbb'; created_at = '2026-09-30T10:01:00Z' })
            $script:JobsByRun['901'] = @(@{ status = 'in_progress'; labels = @('expedite') })
            $script:JobsByRun['902'] = @(
                @{ status = 'queued'; labels = @('probe') },
                @{ status = 'in_progress'; labels = @('gates'); started_at = [datetime]::UtcNow.AddMinutes(-2).ToString('o') })
            [void](Invoke-ExpediteMain -Pr 1402 -Reason 'second urgent' -VerifyRunnerCount 1)
            $script:Calls | Should -Contain 'workflow run verify.yml --repo o/r --ref fix/issue-1401 -f pr=1402 -f lane=verify'
            $script:Calls | Should -Not -Contain 'run cancel 902 --repo o/r'
        }

        It 'a regular-lane run older than the configured threshold is not cancelled (76 min in)' {
            $script:InFlight = @(
                @{ id = 901; path = '.github/workflows/verify.yml'; head_branch = 'fix/issue-1408'; head_sha = 'ccc'; created_at = '2026-09-30T10:00:00Z' },
                @{ id = 902; path = '.github/workflows/verify.yml'; head_branch = 'feat/issue-1390'; head_sha = 'bbb'; created_at = '2026-09-30T10:01:00Z' })
            $script:JobsByRun['901'] = @(@{ status = 'in_progress'; labels = @('expedite'); started_at = '2026-09-30T10:00:10Z' })
            $script:JobsByRun['902'] = @(@{ status = 'in_progress'; labels = @('verify'); started_at = [datetime]::UtcNow.AddMinutes(-76).ToString('o') })
            $log = Invoke-ExpediteMain -Pr 1402 -Reason 'second urgent' -VerifyRunnerCount 1
            $script:Calls | Should -Contain 'workflow run verify.yml --repo o/r --ref fix/issue-1401 -f pr=1402 -f lane=verify'
            @($script:Calls | Where-Object { $_ -like 'run cancel*' }).Count | Should -Be 0
            ($log -join "`n") | Should -Match 'no-eligible-victim'
        }
    }

    Context 'preemption does not cancel a long-running or approved check' {
        It 'a running job past the threshold is never a victim; a younger one still is' {
            $now = [datetime]'2026-10-02T06:00:00Z'
            $plan = Get-ExpeditePreemptPlan -ProtectAfterMinutes 10 -Now $now -Candidates @(
                (New-Job 1 11 'in_progress' '2026-10-02T04:13:00Z'),
                (New-Job 2 12 'in_progress' '2026-10-02T05:55:00Z'))
            $plan.Running.RunId | Should -Be 2
        }
        It 'the protection outranks superseded-head and rework: an old run of any kind stays' {
            $now = [datetime]'2026-10-02T06:00:00Z'
            $plan = Get-ExpeditePreemptPlan -ProtectAfterMinutes 10 -Now $now -Candidates @(
                (New-Job 1 11 'in_progress' '2026-10-02T05:00:00Z' @{ HeadSha = 'old'; PrHeadSha = 'new' }),
                (New-Job 2 12 'in_progress' '2026-10-02T05:30:00Z' @{ ReviewDecision = 'CHANGES_REQUESTED' }))
            $plan.Running | Should -BeNullOrEmpty
            $plan.Reason | Should -Be 'no-eligible-victim'
        }
        It 'an APPROVED PR''s running job is never a victim, however young' {
            $now = [datetime]'2026-10-02T06:00:00Z'
            $plan = Get-ExpeditePreemptPlan -ProtectAfterMinutes 10 -Now $now -Candidates @(
                (New-Job 1 11 'in_progress' '2026-10-02T05:59:00Z' @{ ReviewDecision = 'APPROVED' }))
            $plan.Running | Should -BeNullOrEmpty
        }
        It 'queued runs are still moved behind (no work lost) while an old running one is kept' {
            $now = [datetime]'2026-10-02T06:00:00Z'
            $plan = Get-ExpeditePreemptPlan -ProtectAfterMinutes 10 -Now $now -Candidates @(
                (New-Job 1 11 'in_progress' '2026-10-02T04:00:00Z'),
                (New-Job 4 14 'queued' '2026-10-02T05:58:00Z'))
            $plan.Running | Should -BeNullOrEmpty
            @($plan.QueuedAhead | ForEach-Object RunId) | Should -Be @(4)
        }
        It 'the threshold comes from scripts/expedite-config.json and is a positive number of minutes' {
            $cfg = Get-Content -Raw (Join-Path $script:ScriptsDir 'expedite-config.json') | ConvertFrom-Json
            Get-ExpeditePreemptProtectMinutes | Should -Be ([int]$cfg.preemptProtectRunningAfterMinutes)
            Get-ExpeditePreemptProtectMinutes | Should -BeGreaterThan 0
        }
        It 'a JSON-parsed timestamp keeps its UTC zone (no host-timezone shift in the run age)' {
            $parsed = ('{"t":"2026-10-02T05:58:00Z"}' | ConvertFrom-Json).t
            $text = ConvertTo-ExpediteUtcText $parsed
            ([datetime]$text).ToUniversalTime() | Should -Be ([datetime]::new(2026, 10, 2, 5, 58, 0, [DateTimeKind]::Utc))
            ConvertTo-ExpediteUtcText '2026-10-02T05:58:00Z' | Should -Be '2026-10-02T05:58:00Z'
        }
        It 'a config without the key is an error, not a silent default' {
            $tmp = Join-Path ([IO.Path]::GetTempPath()) ("expedite-config-" + [guid]::NewGuid().ToString('N') + '.json')
            try {
                Set-Content -LiteralPath $tmp -Value '{}' -Encoding UTF8
                { Get-ExpeditePreemptProtectMinutes -ConfigPath $tmp } | Should -Throw '*preemptProtectRunningAfterMinutes*'
            }
            finally { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
        }
    }

    Context 'expedite.yml takes no gates runner for events that do not concern it' {
        BeforeAll {
            $script:ExpYml = [IO.File]::ReadAllText((Join-Path $script:RepoRoot '.github/workflows/expedite.yml'))
            function script:Get-ExpJobLevel([string]$Job) {
                $m = [regex]::Match($script:ExpYml, "(?ms)^  ${Job}:\s*\r?\n(.*?)^    steps:")
                $m.Success | Should -BeTrue -Because "job '$Job' must exist in expedite.yml"
                return $m.Groups[1].Value
            }
        }
        It 'every job carries its event filter at job level (a false job-level if takes no runner)' {
            foreach ($job in 'sync', 'clear') {
                (Get-ExpJobLevel $job) | Should -Match '(?m)^    if:\s' -Because "a step-level-only filter still queues '$job' on a gates runner for every label event"
            }
        }
        It 'sync filters labeled events to the trigger labels and never runs on close' {
            $level = Get-ExpJobLevel 'sync'
            $level | Should -Match "github\.event\.action != 'closed'"
            $level | Should -Match "github\.event\.action != 'labeled' \|\|"
        }
        It 'clear runs only on close of an item that carries priority:expedite' {
            $level = Get-ExpJobLevel 'clear'
            $level | Should -Match "github\.event\.action == 'closed'"
            $level | Should -Match "github\.event\.pull_request\.labels\.\*\.name, 'priority:expedite'"
            $level | Should -Match "github\.event\.issue\.labels\.\*\.name, 'priority:expedite'"
        }
        It 'a push (synchronize) is not a trigger: verify.yml routes an expedited PR by label itself' {
            $on = [regex]::Match($script:ExpYml, '(?ms)^on:\s*\r?\n(.*?)^\S').Groups[1].Value
            $on | Should -Not -Match 'synchronize'
            $on | Should -Match 'labeled'
        }
    }
}
