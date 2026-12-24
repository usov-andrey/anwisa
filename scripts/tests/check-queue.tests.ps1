# Pester tests for scripts/lib/check-queue.ps1 (AC-9): the CI check queue as a
# resource the loop watches. Replays the 02.10 04:17Z-06:35Z window (60 runs queued, 7 of 7 machines busy).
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

Describe "check queue jam" {
    BeforeAll {
        $script:HarnessRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
        . (Join-Path $script:HarnessRoot 'scripts\lib\check-queue.ps1')
        $script:Now = [datetime]'2026-10-02T06:35:00Z'
        $script:Lanes = @(
            [pscustomobject]@{ workflow = '.github/workflows/pr-gates.yml'; runsOn = @('gates') },
            [pscustomobject]@{ workflow = '.github/workflows/verify.yml'; runsOn = @('verify', 'expedite') }
        )
        $script:Cfg = [pscustomobject]@{ checkQueueMaxQueued = 20; checkQueueMaxOldestMinutes = 45; checkQueueBlockNewTasks = $true }
        function script:New-Run([string]$Workflow, [int]$AgeMin, [long]$Id = 1) {
            [pscustomobject]@{ databaseId = $Id; workflowName = $Workflow; headBranch = "b$Id"; createdAt = $script:Now.AddMinutes(-$AgeMin).ToString('o') }
        }
        # The 02.10 window: 60 runs queued, 45 of them on the verify lane, the oldest waiting 140 min.
        function script:New-JamWindow {
            @(1..45 | ForEach-Object { New-Run 'verify' (140 - $_) $_ }) + @(1..15 | ForEach-Object { New-Run 'pr-gates' 3 (100 + $_) })
        }
    }

    Context "the state per machine lane" {
        It "counts runs and the oldest wait per lane, by the first runsOn label" {
            $s = Get-CheckQueueState -Queued @((New-Run 'verify' 10 1), (New-Run 'verify' 30 2), (New-Run 'pr-gates' 5 3), (New-Run 'unknown-flow' 1 4)) -WorkflowLanes $script:Lanes -Config $script:Cfg -NowUtc $script:Now
            $v = @($s.Lanes | Where-Object { $_.Lane -eq 'verify' })[0]
            $v.Count | Should -Be 2
            $v.OldestMinutes | Should -Be 30
            @($s.Lanes | Where-Object { $_.Lane -eq 'gates' })[0].Count | Should -Be 1
            @($s.Lanes | Where-Object { $_.Lane -eq 'other' })[0].Count | Should -Be 1
            $s.Active | Should -BeFalse
            $s.BlockNewTasks | Should -BeFalse
        }
        It "an empty queue is no jam" {
            $s = Get-CheckQueueState -Queued @() -WorkflowLanes $script:Lanes -Config $script:Cfg -NowUtc $script:Now
            $s.Active | Should -BeFalse
            @($s.Lanes).Count | Should -Be 0
        }
        It "a lane over the count threshold, or with a run older than the age threshold, is a jam; at the threshold it is not" {
            $atLimit = @(1..20 | ForEach-Object { New-Run 'verify' 10 $_ })
            (Get-CheckQueueState -Queued $atLimit -WorkflowLanes $script:Lanes -Config $script:Cfg -NowUtc $script:Now).Active | Should -BeFalse
            $over = @(1..21 | ForEach-Object { New-Run 'verify' 10 $_ })
            (Get-CheckQueueState -Queued $over -WorkflowLanes $script:Lanes -Config $script:Cfg -NowUtc $script:Now).Active | Should -BeTrue
            (Get-CheckQueueState -Queued @((New-Run 'verify' 46 1)) -WorkflowLanes $script:Lanes -Config $script:Cfg -NowUtc $script:Now).Active | Should -BeTrue
            (Get-CheckQueueState -Queued @((New-Run 'verify' 45 1)) -WorkflowLanes $script:Lanes -Config $script:Cfg -NowUtc $script:Now).Active | Should -BeFalse
        }
        It "0 switches a threshold off; the stop on new tasks has its own switch" {
            $cfg = [pscustomobject]@{ checkQueueMaxQueued = 0; checkQueueMaxOldestMinutes = 0 }
            (Get-CheckQueueState -Queued (New-JamWindow) -WorkflowLanes $script:Lanes -Config $cfg -NowUtc $script:Now).Active | Should -BeFalse
            $noBlock = [pscustomobject]@{ checkQueueMaxQueued = 20; checkQueueMaxOldestMinutes = 45; checkQueueBlockNewTasks = $false }
            $s = Get-CheckQueueState -Queued (New-JamWindow) -WorkflowLanes $script:Lanes -Config $noBlock -NowUtc $script:Now
            $s.Active | Should -BeTrue
            $s.BlockNewTasks | Should -BeFalse
        }
        It "uses the defaults when the config has no keys" {
            (Get-CheckQueueState -Queued (New-JamWindow) -WorkflowLanes $script:Lanes -Config ([pscustomobject]@{}) -NowUtc $script:Now).BlockNewTasks | Should -BeTrue
        }
    }

    Context "ghost runs are not live load" {
        It "a lone run queued 28820 min is no jam; 21 live runs are" {
            $s = Get-CheckQueueState -Queued @((New-Run 'pr-gates' 28820 1)) -WorkflowLanes $script:Lanes -Config $script:Cfg -NowUtc $script:Now
            $s.Active | Should -BeFalse
            $s.BlockNewTasks | Should -BeFalse
            (Get-CheckQueueState -Queued @(1..21 | ForEach-Object { New-Run 'verify' 10 $_ }) -WorkflowLanes $script:Lanes -Config $script:Cfg -NowUtc $script:Now).Active | Should -BeTrue
        }
        It "a ghost beside live runs does not add to the count or the age" {
            $q = @((New-Run 'verify' 28820 1)) + @(1..20 | ForEach-Object { New-Run 'verify' 10 (10 + $_) })
            $s = Get-CheckQueueState -Queued $q -WorkflowLanes $script:Lanes -Config $script:Cfg -NowUtc $script:Now
            $s.Active | Should -BeFalse
            @($s.Lanes)[0].Count | Should -Be 20
        }
        It "the ghost limit is the run-queued-forever limit; a run just under it is live; PascalCase CreatedAt rows work" {
            $lim = if ($script:Cfg.queuedForeverMinutes) { [int]$script:Cfg.queuedForeverMinutes } else { 1440 }
            (Test-CheckQueueGhostRun -Run (New-Run 'verify' ($lim - 1) 1) -Config $script:Cfg -NowUtc $script:Now) | Should -BeFalse
            (Test-CheckQueueGhostRun -Run (New-Run 'verify' $lim 2) -Config $script:Cfg -NowUtc $script:Now) | Should -BeTrue
            $row = [pscustomobject]@{ CreatedAt = $script:Now.AddMinutes(-28820) }
            (Test-CheckQueueGhostRun -Run $row -Config $script:Cfg -NowUtc $script:Now) | Should -BeTrue
        }
    }

    Context "a run with 0 jobs is a ghost" {
        It "929 min queued with 0 jobs is no jam; with a job it still is" {
            $q = @((New-Run 'verify' 929 36983540035))
            $fetched = Add-CheckQueueJobCounts -Queued $q -Config $script:Cfg -NowUtc $script:Now -FetchJobs { param($Id) 0 }
            $q[0].jobsTotal | Should -Be 0
            (Get-CheckQueueState -Queued $fetched -WorkflowLanes $script:Lanes -Config $script:Cfg -NowUtc $script:Now).Active | Should -BeFalse
            $live = @((New-Run 'verify' 929 2))
            $null = Add-CheckQueueJobCounts -Queued $live -Config $script:Cfg -NowUtc $script:Now -FetchJobs { param($Id) 2 }
            (Get-CheckQueueState -Queued $live -WorkflowLanes $script:Lanes -Config $script:Cfg -NowUtc $script:Now).Active | Should -BeTrue
        }
        It "only runs older than checkQueueNoJobsMinutes are fetched, the oldest first, at most the limit per pass" {
            $q = @((New-Run 'verify' 10 1)) + @(1..8 | ForEach-Object { New-Run 'verify' (100 + $_) (10 + $_) })
            $script:calls = New-Object System.Collections.Generic.List[int]
            $null = Add-CheckQueueJobCounts -Queued $q -Config $script:Cfg -NowUtc $script:Now -FetchJobs { param($Id) $script:calls.Add([int]$Id); 1 }
            $script:calls.Count | Should -Be 5
            $script:calls | Should -Not -Contain 1
            $script:calls[0] | Should -Be 18
        }
        It "a run past the ghost age limit is fetched too, so a 0-job dead record can be told apart" {
            $q = @((New-Run 'pr-gates' 30000 7))
            $script:calls = New-Object System.Collections.Generic.List[int]
            $null = Add-CheckQueueJobCounts -Queued $q -Config $script:Cfg -NowUtc $script:Now -FetchJobs { param($Id) $script:calls.Add([int]$Id); 0 }
            $script:calls.Count | Should -Be 1
            $q[0].jobsTotal | Should -Be 0
        }
        It "a failed fetch leaves the row to the age sign; a row without the count is not a ghost by 0 jobs" {
            $q = @((New-Run 'verify' 200 1))
            $null = Add-CheckQueueJobCounts -Queued $q -Config $script:Cfg -NowUtc $script:Now -FetchJobs { param($Id) throw 'api down' }
            $q[0].PSObject.Properties['jobsTotal'] | Should -BeNullOrEmpty
            (Test-CheckQueueGhostRun -Run $q[0] -Config $script:Cfg -NowUtc $script:Now) | Should -BeFalse
        }
        It "a run younger than the no-jobs limit with 0 jobs is still live" {
            $r = New-Run 'verify' 5 1
            $r | Add-Member -NotePropertyName jobsTotal -NotePropertyValue 0
            (Test-CheckQueueGhostRun -Run $r -Config $script:Cfg -NowUtc $script:Now) | Should -BeFalse
        }
    }

    Context "verify lane waits from queued jobs and per-lane limits" {
        BeforeAll {
            $script:LaneCfg = [pscustomobject]@{ checkQueueMaxQueued = 20; checkQueueMaxOldestMinutes = 45; checkQueueLaneMaxOldestMinutes = [pscustomobject]@{ verify = 10 }; checkQueueMaxQueuedPerRunner = 3; checkQueueJobsFetchLimit = 5 }
        }
        It "an in_progress run with a queued job is counted in its lane with its age from createdAt" {
            $ip = @((New-Run 'verify' 15 1), (New-Run 'verify' 2 2))
            $w = @(Get-CheckQueueWaitingJobRuns -InProgress $ip -Config $script:LaneCfg -FetchQueuedJobs { param($Id) if ($Id -eq 1) { 1 } else { 0 } })
            $w.Count | Should -Be 1
            $s = Get-CheckQueueState -Queued $w -WorkflowLanes $script:Lanes -Config $script:LaneCfg -NowUtc $script:Now
            $v = @($s.Lanes | Where-Object { $_.Lane -eq 'verify' })[0]
            $v.Count | Should -Be 1
            $v.OldestMinutes | Should -Be 15
        }
        It "the oldest wait of 11 min on the verify lane blocks new tasks, 10 min does not; gates keeps its 45" {
            (Get-CheckQueueState -Queued @((New-Run 'verify' 11 1)) -WorkflowLanes $script:Lanes -Config $script:LaneCfg -NowUtc $script:Now).BlockNewTasks | Should -BeTrue
            (Get-CheckQueueState -Queued @((New-Run 'verify' 10 1)) -WorkflowLanes $script:Lanes -Config $script:LaneCfg -NowUtc $script:Now).BlockNewTasks | Should -BeFalse
            (Get-CheckQueueState -Queued @((New-Run 'pr-gates' 30 1)) -WorkflowLanes $script:Lanes -Config $script:LaneCfg -NowUtc $script:Now).BlockNewTasks | Should -BeFalse
        }
        It "the run count limit is per runner of the lane" {
            $q = @(1..7 | ForEach-Object { New-Run 'verify' 1 $_ })
            (Get-CheckQueueState -Queued $q -WorkflowLanes $script:Lanes -Config $script:LaneCfg -NowUtc $script:Now -LaneRunners @{ verify = 2 }).Active | Should -BeTrue
            (Get-CheckQueueState -Queued $q[0..5] -WorkflowLanes $script:Lanes -Config $script:LaneCfg -NowUtc $script:Now -LaneRunners @{ verify = 2 }).Active | Should -BeFalse
        }
        It "reads at most checkQueueJobsFetchLimit runs, the oldest first; a failed read is skipped" {
            $ip = @(1..9 | ForEach-Object { New-Run 'verify' (100 - $_) $_ })
            $script:asked = New-Object System.Collections.Generic.List[long]
            $cfg = [pscustomobject]@{ checkQueueJobsFetchLimit = 3 }
            $w = @(Get-CheckQueueWaitingJobRuns -InProgress $ip -Config $cfg -FetchQueuedJobs { param($Id) $script:asked.Add([long]$Id); if ($Id -eq 1) { throw 'down' }; 1 })
            $script:asked.Count | Should -Be 3
            $script:asked[0] | Should -Be 1
            $w.Count | Should -Be 2
        }
    }

    Context "replay of the 02.10 window (AC-9)" {
        It "one jam finding per jammed lane, urgent for the PM, with a stable key; none for the lane under the threshold" {
            $s = Get-CheckQueueState -Queued (New-JamWindow) -WorkflowLanes $script:Lanes -Config $script:Cfg -NowUtc $script:Now
            $f = @(Get-CheckQueueFindings -State $s -Config $script:Cfg)
            $f.Count | Should -Be 1
            $f[0].Signature | Should -Be 'check-queue-jam-verify|factory-loop|ci-lane'
            $f[0].UrgentReason | Should -Be 'conveyor-blocker'
            # a growing queue alone does not change the key (no repost per pass)
            $bigger = @(New-JamWindow) + @(1..5 | ForEach-Object { New-Run 'verify' 1 (200 + $_) })
            $f2 = @(Get-CheckQueueFindings -State (Get-CheckQueueState -Queued $bigger -WorkflowLanes $script:Lanes -Config $script:Cfg -NowUtc $script:Now) -Config $script:Cfg)
            $f2[0].Signature | Should -Be $f[0].Signature
        }
        It "per-PR symptoms are folded into the jam; other findings stay; with no jam nothing is removed" {
            $all = @(
                [pscustomobject]@{ Signature = 'ci-not-started|factory-loop|pr-scan'; Facts = 'PR 1' },
                [pscustomobject]@{ Signature = 'ci-not-finished|factory-loop|pr-scan'; Facts = 'PR 2' },
                [pscustomobject]@{ Signature = 'no-merge-90min|factory-loop|pr-scan'; Facts = 'PR 3' },
                [pscustomobject]@{ Signature = 'pr-no-progress-fix|factory-loop|pr-scan'; Facts = 'PR 4' }
            )
            $kept = @(Remove-CheckQueueSymptomFindings -Findings $all -JamActive $true)
            $kept.Count | Should -Be 1
            $kept[0].Signature | Should -BeLike 'pr-no-progress-fix*'
            @(Remove-CheckQueueSymptomFindings -Findings $all -JamActive $false).Count | Should -Be 4
        }
    }
}
