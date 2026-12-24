# Regression for scripts/ci-load-report.ps1: fixed API-shaped input must
# aggregate repeat attempts, zero timestamps, and days with no runs without live GitHub calls.
if ($PSVersionTable.PSVersion.Major -lt 7) {
    $pwsh7 = Get-Command pwsh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $pwsh7) { Write-Host 'pwsh 7 is required'; exit 1 }
    $proc = Start-Process -FilePath $pwsh7.Source -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-File',$PSCommandPath) -NoNewWindow -PassThru -Wait
    exit $proc.ExitCode
}
if (-not $env:ANWISA_PESTER_SELFRUN) {
    $env:ANWISA_PESTER_SELFRUN = '1'
    try {
        Import-Module Pester -MinimumVersion 5.0.0 -Force
        $config = New-PesterConfiguration
        $config.Run.Path = $PSCommandPath
        $config.Run.PassThru = $true
        $config.Output.Verbosity = 'Detailed'
        $result = Invoke-Pester -Configuration $config
        if ($result.TotalCount -eq 0 -or $result.FailedCount -gt 0) { exit 1 }
        exit 0
    } finally { Remove-Item Env:\ANWISA_PESTER_SELFRUN -ErrorAction SilentlyContinue }
}

Describe 'ci-load-report.ps1' {
    BeforeAll {
        $script:ReportPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'ci-load-report.ps1'
        . $script:ReportPath
        $script:NowFixture = [datetime]'2026-09-24T12:00:00Z'
        $script:RunnersFixture = @(
            [pscustomobject]@{ name='verify-runner'; status='online'; busy=$false; labels=@([pscustomobject]@{name='self-hosted'},[pscustomobject]@{name='verify'}) },
            [pscustomobject]@{ name='gates-runner'; status='online'; busy=$true; labels=@([pscustomobject]@{name='self-hosted'},[pscustomobject]@{name='gates'}) }
        )
        $script:RunsFixture = @(
            [pscustomobject]@{ id=1; name='verify'; path='.github/workflows/verify.yml'; created_at='2026-09-24T10:00:00Z'; run_started_at='2026-09-24T10:02:00Z'; updated_at='2026-09-24T10:07:00Z'; status='completed'; conclusion='success'; run_attempt=1 },
            [pscustomobject]@{ id=2; name='verify'; path='.github/workflows/verify.yml'; created_at='2026-09-23T08:00:00Z'; run_started_at='2026-09-23T10:30:00Z'; updated_at='2026-09-23T10:40:00Z'; status='completed'; conclusion='failure'; run_attempt=2 },
            [pscustomobject]@{ id=3; name='pr-gates'; path='.github/workflows/pr-gates.yml'; created_at='2026-09-24T03:00:00Z'; run_started_at='0001-01-01T00:00:00Z'; updated_at='2026-09-24T03:10:00Z'; status='completed'; conclusion='failure'; run_attempt=1 }
        )
        $script:JobsFixture = @(
            [pscustomobject]@{ run_id=1; name='verify'; runner_name='verify-runner'; labels=@('verify'); created_at='2026-09-24T10:00:00Z'; started_at='2026-09-24T10:02:00Z'; completed_at='2026-09-24T10:05:00Z'; conclusion='success'; run_attempt=1 },
            [pscustomobject]@{ run_id=2; name='verify'; runner_name='verify-runner'; labels=@('verify'); created_at='2026-09-23T08:00:00Z'; started_at='2026-09-23T10:30:00Z'; completed_at='2026-09-23T10:35:00Z'; conclusion='failure'; run_attempt=2 },
            [pscustomobject]@{ run_id=3; name='gates'; runner_name='gates-runner'; labels=@('gates'); created_at='2026-09-24T03:00:00Z'; started_at='0001-01-01T00:00:00Z'; completed_at='0001-01-01T00:00:00Z'; conclusion='failure'; run_attempt=1 }
        )
        $script:DataFixture = Get-CiLoadReportData -RepoName 'owner/repo' -Days 3 -Now $script:NowFixture -Runners $script:RunnersFixture -Runs $script:RunsFixture -Jobs $script:JobsFixture
    }

    It 'defaults to the supplier repository only' {
        $defaultRepos = & { . $script:ReportPath; $Repo }
        $expectedRepos = @('usov-andrey/anwisa')
        $defaultRepos | Should -BeExactly $expectedRepos
    }

    It 'excludes rerun waits inherited from the original created_at' {
        $script:DataFixture.QueueSamples | Should -Be 1
        $script:DataFixture.QueueMedian | Should -Be 2
        $script:DataFixture.QueueDistribution[1].Count | Should -Be 1
    }

    It 'ignores empty and year-one started_at values instead of counting a negative or enormous wait' {
        $jobs = @($script:JobsFixture) + @([pscustomobject]@{ run_id=1; name='empty'; runner_name=''; labels=@(); queued_at='2026-09-24T01:00:00Z'; started_at=''; completed_at=''; conclusion='' })
        $data = Get-CiLoadReportData -RepoName 'owner/repo' -Days 3 -Now $script:NowFixture -Runners $script:RunnersFixture -Runs $script:RunsFixture -Jobs $jobs
        $data.QueueSamples | Should -Be 1
    }

    It 'includes zero-run days and derives capacity from the live runner inventory' {
        $script:DataFixture.Daily.Count | Should -Be 3
        $script:DataFixture.Daily[0].Date | Should -Be '2026-09-22'
        $script:DataFixture.Daily[0].Runs | Should -Be 0
        $script:DataFixture.Daily[0].GreenPercent | Should -BeNullOrEmpty
        ($script:DataFixture.Capacity | Where-Object Band -eq 'verify').RunnerCount | Should -Be 1
        ($script:DataFixture.Capacity | Where-Object Band -eq 'gates').CapacityMinutes | Should -Be 4320
    }

    It 'reports verify wait and check separately per day and flags a median over 10 minutes' {
        $v = @($script:DataFixture.VerifyLatency)
        $v.Count | Should -Be 1
        $v[0].Date | Should -Be '2026-09-24'
        $v[0].WaitMedian | Should -Be 2
        $v[0].CheckMedian | Should -Be 3
        $v[0].TotalMedian | Should -Be 5
        $v[0].Red | Should -BeFalse

        $runs = @(); $jobs = @()
        foreach ($i in 1..3) {
            $runs += [pscustomobject]@{ id=$i; name='verify'; created_at='2026-09-24T01:00:00Z'; run_started_at='2026-09-24T01:00:00Z'; updated_at='2026-09-24T01:20:00Z'; status='completed'; conclusion='success'; run_attempt=1 }
            $jobs += [pscustomobject]@{ run_id=$i; labels=@('verify'); created_at='2026-09-24T01:00:00Z'; started_at='2026-09-24T01:04:00Z'; completed_at='2026-09-24T01:15:00Z'; conclusion='success'; run_attempt=1 }
        }
        $red = Get-CiLoadReportData -RepoName 'owner/repo' -Days 3 -Now $script:NowFixture -Runners $script:RunnersFixture -Runs $runs -Jobs $jobs
        $row = @($red.VerifyLatency)[0]
        $row.WaitMedian | Should -Be 4
        $row.CheckMedian | Should -Be 11
        $row.TotalMedian | Should -Be 15
        $row.Red | Should -BeTrue
    }

    It 'counts the verify runner queue behind the reuse job as wait, not as check time' {
        $runs = @([pscustomobject]@{ id=8; name='verify'; created_at='2026-09-24T01:00:00Z'; run_started_at='2026-09-24T01:00:00Z'; updated_at='2026-09-24T01:30:00Z'; status='completed'; conclusion='success'; run_attempt=1 })
        $jobs = @(
            [pscustomobject]@{ run_id=8; name='reuse'; labels=@('gates'); created_at='2026-09-24T01:00:00Z'; started_at='2026-09-24T01:00:30Z'; completed_at='2026-09-24T01:01:00Z'; conclusion='success'; run_attempt=1 },
            [pscustomobject]@{ run_id=8; name='verify'; labels=@('verify'); created_at='2026-09-24T01:01:00Z'; started_at='2026-09-24T01:13:00Z'; completed_at='2026-09-24T01:22:00Z'; conclusion='success'; run_attempt=1 }
        )
        $d = Get-CiLoadReportData -RepoName 'owner/repo' -Days 3 -Now $script:NowFixture -Runners $script:RunnersFixture -Runs $runs -Jobs $jobs
        $row = @($d.VerifyLatency)[0]
        $row.WaitMedian | Should -Be 13
        $row.CheckMedian | Should -Be 9
        $row.TotalMedian | Should -Be 22
    }

    It 'counts a verify run that ran on the expedite lane in the latency table' {
        $runs = @([pscustomobject]@{ id=7; name='verify'; created_at='2026-09-24T01:00:00Z'; run_started_at='2026-09-24T01:01:00Z'; updated_at='2026-09-24T01:05:00Z'; status='completed'; conclusion='success'; run_attempt=1 })
        $jobs = @([pscustomobject]@{ run_id=7; name='verify'; runner_name='vps2-linux-13-anwisa-expedite'; labels=@('expedite'); created_at='2026-09-24T01:00:00Z'; started_at='2026-09-24T01:01:00Z'; completed_at='2026-09-24T01:05:00Z'; conclusion='success'; run_attempt=1 })
        $d = Get-CiLoadReportData -RepoName 'owner/repo' -Days 3 -Now $script:NowFixture -Runners $script:RunnersFixture -Runs $runs -Jobs $jobs
        @($d.VerifyLatency).Count | Should -Be 1
        @($d.VerifyLatency)[0].CheckMedian | Should -Be 4
    }

    It 'aggregates daily and workflow values from the fixed fixture' {
        $today = $script:DataFixture.Daily | Where-Object Date -eq '2026-09-24'
        $today.Runs | Should -Be 2
        $today.MachineMinutes | Should -Be 3
        $today.GreenPercent | Should -Be 50
        ($script:DataFixture.Workflows | Where-Object Workflow -eq 'verify').Runs | Should -Be 2
        ($script:DataFixture.Workflows | Where-Object Workflow -eq 'verify').TotalMinutes | Should -Be 15
    }
}
