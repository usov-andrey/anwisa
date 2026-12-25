# Regression for scripts/main-race-guard.ps1 and the verify-main.yml shape.
#
# Pester + Mock over Invoke-Gh, same seam as daily-red-to-issue.tests.ps1.

if ($PSVersionTable.PSVersion.Major -lt 7) {
    $pwsh7 = Get-Command pwsh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $pwsh7) {
        Write-Host "::error::pwsh (PowerShell 7) was not found on PATH - this suite covers a #Requires -Version 7 script"
        exit 1
    }
    $proc = Start-Process -FilePath $pwsh7.Source -ArgumentList @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $PSCommandPath) -NoNewWindow -PassThru -Wait
    exit $proc.ExitCode
}

if (-not $env:ANWISA_PESTER_SELFRUN) {
    . (Join-Path $PSScriptRoot "helpers\invoke-pester-selfrun.ps1")
    Invoke-PesterSelfRunOrExit -ScriptPath $PSCommandPath
}

Describe "scripts/main-race-guard.ps1" {
    BeforeAll {
        $script:Scripts = Split-Path -Parent $PSScriptRoot
        . (Join-Path $script:Scripts "main-race-guard.ps1")
        $script:Now = [datetime]::new(2026, 9, 30, 12, 0, 0, [System.DateTimeKind]::Utc)
        $script:Cfg = Get-MainRaceConfig
    }

    BeforeEach {
        Mock Resolve-GhExe { "gh" }
        Mock Resolve-Repo { "example/repo" }
        $script:Runs = @()
        Mock Invoke-Gh {
            param([string[]]$GhArgs)
            return [pscustomobject]@{ ExitCode = 0; Output = (ConvertTo-Json -InputObject ([pscustomobject]@{ workflow_runs = @($script:Runs) }) -Depth 6); StdErr = '' }
        }
        function New-Run($Id, $Conclusion, $MinutesAgo, $Status = "completed") {
            $t = $script:Now.AddMinutes(-$MinutesAgo).ToString("o")
            [pscustomobject]@{ id = $Id; status = $Status; conclusion = $Conclusion; run_started_at = $t; created_at = $t }
        }
    }

    It "config carries only the informational reporting window" {
        @($script:Cfg.PSObject.Properties.Name | Sort-Object) | Should -Be @('_comment', 'raceWindowDays')
        $script:Cfg.raceWindowDays | Should -Be 7
    }

    It "prints only an informational count for <Count> red runs" -TestCases @(
        @{ Count = 0 }, @{ Count = 1 }, @{ Count = 2 }, @{ Count = 3 }
    ) {
        param($Count)
        $script:Runs = @(for ($i = 0; $i -lt $Count; $i++) { New-Run ($i + 1) 'failure' 30 })
        $output = @(Invoke-MainRaceGuardMain -Action RaceCount -NowUtc $script:Now -Repo 'example/repo' 6>&1 |
            ForEach-Object { "$_" })
        $output | Should -Be @("race-red-main: $Count red post-merge run(s) in the last 7 days in example/repo (information only)", "$Count")
    }

    It "has no Throttle action and never sleeps" {
        $code = Get-Content -LiteralPath (Join-Path $script:Scripts "main-race-guard.ps1") -Raw
        $code | Should -Not -Match 'Start-Sleep|function Get-Throttle|ValidateSet\("Throttle'
    }

    It "counts only red push runs inside the window" {
        $script:Runs = @(
            (New-Run 1 "failure" (60 * 24 * 2)),
            (New-Run 2 "failure" (60 * 24 * 6)),
            (New-Run 3 "failure" (60 * 24 * 9)),
            (New-Run 4 "success" 30),
            (New-Run 5 "cancelled" 30)
        )
        Invoke-MainRaceGuardMain -Action RaceCount -NowUtc $script:Now -Repo "example/repo" | Should -Be 2
    }

    It "throws when gh fails" {
        Mock Invoke-Gh { [pscustomobject]@{ ExitCode = 1; Output = ''; StdErr = 'boom' } }
        { Invoke-MainRaceGuardMain -Action RaceCount -NowUtc $script:Now -Repo "example/repo" } | Should -Throw "*gh api workflow runs failed*"
    }
}

Describe ".github/workflows/verify-main.yml shape" {
    BeforeAll {
        $repoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
        $script:Wf = Get-Content -LiteralPath (Join-Path $repoRoot ".github/workflows/verify-main.yml") -Raw
        # Workflow text without comment lines, so the header prose cannot satisfy an assertion.
        $script:Code = (($script:Wf -split "`r?`n") | Where-Object { $_ -notmatch '^\s*#' }) -join "`n"
        . (Join-Path $repoRoot "scripts/lib/hosted-runners.ps1")
    }

    It "keeps strict merge protection off and states why" {
        $script:Wf | Should -Match 'Strict merge protection stays off, because it would make every open PR update and re-run'
    }

    It "runs on every push to main directly, and keeps the schedule backstop" {
        $script:Code | Should -Match '(?m)^  push:\s*\n    branches: \[main\]'
        $script:Code | Should -Match '(?m)^  schedule:'
        $script:Code | Should -Match '(?m)^  workflow_dispatch:'
    }

    It "never cancels a running verify: one running, newest push replaces only the pending one" {
        $script:Code | Should -Match '(?m)^concurrency:\s*\n  group: verify-main\s*\n  cancel-in-progress: false'
        $script:Code | Should -Not -Match 'cancel-in-progress: true'
    }

    It "has no sleep or interval wait on the path push -> verify-main" {
        $script:Code | Should -Not -Match 'Start-Sleep|\bsleep\b|Throttle'
        $repoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
        Test-Path -LiteralPath (Join-Path $repoRoot ".github/workflows/verify-main-debounce.yml") | Should -BeFalse
    }

    It "verifies on its own verify-main runner label, never a PR verify runner or a hosted runner outside the public repository" {
        $runsOn = @([regex]::Matches($script:Code, '(?m)^\s+runs-on:\s*(.+?)\s*$') | ForEach-Object { ConvertTo-SelfHostedRunsOn $_.Groups[1].Value })
        $runsOn | Should -Be @('[verify-main]')
    }

    It "re-checks the failed tests before the normal verify and publishes green only from a passed re-check" {
        $find = $script:Code.IndexOf('main-fast-recheck.ps1 -Action Find')
        $run = $script:Code.IndexOf('main-fast-recheck.ps1 -Action Run')
        $verify = $script:Code.IndexOf('- name: verify' + "`n")
        $find | Should -BeGreaterThan -1
        $run | Should -BeGreaterThan $find
        $verify | Should -BeGreaterThan $run
        $pub = [regex]::Match($script:Code, "(?s)- name: publish status \(success of the fast re-check[^\n]*\n\s*if: ([^\n]+)").Groups[1].Value
        $pub | Should -Match "steps\.fastcheck\.outcome == 'success'"
        $script:Code | Should -Match 'name: verify-main-log'
    }

    It "retracts the early green with an always() failure status when the full verify did not finish green" {
        $m = [regex]::Match($script:Code, "(?s)- name: retract the early green[^\n]*\n(.*?)\n      - name: ")
        $m.Success | Should -BeTrue
        $step = $m.Groups[1].Value
        $step | Should -Match "if: always\(\)"
        $step | Should -Match "steps\.fastcheck\.outcome == 'success'"
        $step | Should -Match "steps\.verify\.outcome != 'success'"
        $step | Should -Match "-State failure"
        $step | Should -Match '-Context "verify-main-hourly"'
    }

    It "never publishes success for a skipped or cancelled run" {
        $success = [regex]::Match($script:Code, "(?s)- name: publish status \(success\)\s*\n\s*if: ([^\n]+)").Groups[1].Value
        $success | Should -Match "steps\.verify\.outcome == 'success'"
        $success | Should -Match "steps\.guard\.outputs\.skip != 'true'"
    }

    It "the re-run of a red verify repeats only the failed test files, never a second full verify" {
        # One verify step: its two branches (scoped / unscoped) are the only verify.ps1 calls.
        ([regex]::Matches($script:Code, 'pwsh \./scripts/verify\.ps1')).Count | Should -Be 2
        $m = [regex]::Match($script:Code, "(?s)- name: re-run only the failed test files[^\n]*\n(.*?)\n      - name: ")
        $m.Success | Should -BeTrue
        $m.Groups[1].Value | Should -Match "main-fast-recheck\.ps1 -Action Run -Files `"\$\{\{ steps\.decide\.outputs\.files \}\}`""
        $m.Groups[1].Value | Should -Match "steps\.decide\.outputs\.files != ''"
        $script:Code | Should -Match 'main-fast-recheck\.ps1 -Action Decide -LogPath "\$RUNNER_TEMP/verify-main\.log" -ExitFile "\$RUNNER_TEMP/verify-main\.exit"'
    }

    It "step budgets sum below the job limit, and the loop reads the same job limit" {
        $job = [int][regex]::Match($script:Code, '(?m)^    timeout-minutes: (\d+)').Groups[1].Value
        $steps = @([regex]::Matches($script:Code, '(?m)^        timeout-minutes: (\d+)') | ForEach-Object { [int]$_.Groups[1].Value })
        $steps.Count | Should -Be 3
        # The 07.10 incident: the first run took 50 min (18:09 -> 18:59); the full verify budget must hold it.
        [int][regex]::Match($script:Code, "(?s)- name: verify\n        id: verify\n.*?timeout-minutes: (\d+)").Groups[1].Value | Should -BeGreaterOrEqual 50
        # Checkout, guard, last-green search and the report/publish steps get the rest (>= 10 min).
        (($steps | Measure-Object -Sum).Sum + 10) | Should -BeLessOrEqual $job
        $repoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
        (Get-Content -LiteralPath (Join-Path $repoRoot 'scripts/lib/main-fix.ps1') -Raw) | Should -Match "\`$script:FactoryMainJobLimitMinutes = $job\b"
    }

    It "a verify killed by its step limit is told apart (no exit file) and published red, not left silent" {
        $v = [regex]::Match($script:Code, "(?s)- name: verify\n        id: verify\n(.*?)\n      - name: ").Groups[1].Value
        $v | Should -Match '\|\| RC=\$\?'
        $v | Should -Match 'echo "\$RC" > "\$RUNNER_TEMP/verify-main\.exit"'
        $fail = [regex]::Match($script:Code, "(?s)- name: publish status \(failure\)\s*\n\s*if: ([^\n]+)\n(.*?)\n      - name: ")
        $fail.Groups[1].Value | Should -Match "steps\.retry\.outcome != 'success'"
        $fail.Groups[1].Value | Should -Not -Match 'always\(\)|cancelled\(\)'
        $fail.Groups[2].Value | Should -Match "steps\.decide\.outputs\.timedout == 'true'"
        $script:Code | Should -Match "(?m)^        if: steps\.guard\.outputs\.skip != 'true' && steps\.verify\.outcome == 'failure' && steps\.retry\.outcome != 'success'\n        run: exit 1"
    }

    It "a flaky first run (re-run green) keeps the early green: the retraction skips it" {
        $m = [regex]::Match($script:Code, "(?s)- name: retract the early green[^\n]*\n(.*?)\n      - name: ")
        $m.Groups[1].Value | Should -Match "steps\.retry\.outcome != 'success'"
    }

    It "a red run reports its failed items to the log and the job summary, files nothing, and prints the race counter" {
        $script:Code | Should -Not -Match 'daily-red-to-issue\.ps1|non-code-findings-to-issue\.ps1|issue-intake\.ps1'
        $m = [regex]::Match($script:Code, "(?s)- name: report findings to the run log and the job summary\n(.*?)\n      - name: ")
        $m.Success | Should -BeTrue
        $step = $m.Groups[1].Value
        # Gated only by the guard, never by the verdict, so a red run reports too; a red verify
        # reaches it because the verify step itself carries continue-on-error.
        $step | Should -Match "(?m)^        if: steps\.guard\.outputs\.skip != 'true'$"
        $verify = [regex]::Match($script:Code, "(?s)- name: verify\n(.*?)\n      - name: ")
        $verify.Groups[1].Value | Should -Match '(?m)^        continue-on-error: true$'
        $step | Should -Match '(?m)^        continue-on-error: true$'
        $step | Should -Match 'pwsh \./scripts/verify-findings-report\.ps1 "\$@"'
        $step | Should -Match "steps\.verify\.outcome \}\}`" = `"failure`" \] && \[ `"\$\{\{ steps\.retry\.outcome \}\}`" != `"success`" \]; then set -- `"\$@`" -Red"
        $step | Should -Not -Match 'GH_TOKEN'
        # Before both verdict steps, so a finding is in the summary whichever status the run publishes.
        $script:Code.IndexOf('- name: report findings to the run log') | Should -BeLessThan $script:Code.IndexOf('- name: publish status (success)')
        $script:Code | Should -Match 'main-race-guard\.ps1 -Action RaceCount'
    }
}

Describe "scripts/main-fast-recheck.ps1" {
    BeforeAll {
        . (Join-Path (Split-Path -Parent $PSScriptRoot) "main-fast-recheck.ps1")
        $script:S = Get-Content -LiteralPath (Join-Path (Split-Path -Parent $PSScriptRoot) "data/daily-red-strings.json") -Raw -Encoding UTF8 | ConvertFrom-Json
        $script:Markers = @($script:S.markerInfraTier, $script:S.markerGates)
        function New-VerdictRun($Id, $Conclusion, $Created, $Status = "completed") {
            [pscustomobject]@{ id = $Id; status = $Status; conclusion = $Conclusion; created_at = $Created }
        }
    }

    It "takes the failed test files from the log of the red run" {
        $log = @("some output", ($script:S.markerInfraTier + ":"), "  - a.tests.ps1", "  - b.tests.ps1", "end")
        Get-FastRecheckFiles -Lines $log -Markers $script:Markers -AggregatePrefix $script:S.aggregatePrefix | Should -Be @("a.tests.ps1", "b.tests.ps1")
    }

    It "Find reads a red run's progress-only artifact and writes the failed file once" {
        $script:DownloadedDir = $null
        Mock Resolve-GhExe { 'gh' }
        Mock Invoke-Gh {
            param([string[]]$GhArgs)
            if ($GhArgs[0] -eq 'api') {
                return [pscustomobject]@{ ExitCode = 0; StdErr = ''; Output = '{"workflow_runs":[{"id":1001,"status":"completed","conclusion":"failure","created_at":"2026-01-01T10:00:00Z"}]}' }
            }
            if ($GhArgs[0] -eq 'run' -and $GhArgs[1] -eq 'download') {
                $GhArgs[2] | Should -Be '1001'
                $script:DownloadedDir = $GhArgs[$GhArgs.IndexOf('-D') + 1]
                New-Item -ItemType Directory -Path $script:DownloadedDir | Out-Null
                Copy-Item (Join-Path $PSScriptRoot 'fixtures/main-fast-recheck/progress-only.txt') (Join-Path $script:DownloadedDir 'verify-main.log')
                return [pscustomobject]@{ ExitCode = 0; StdErr = ''; Output = '' }
            }
            throw "Unexpected gh arguments: $GhArgs"
        }
        $savedOutput = $env:GITHUB_OUTPUT
        try {
            $env:GITHUB_OUTPUT = Join-Path $TestDrive 'find-output.txt'
            Invoke-MainFastRecheckMain -Action Find -Repo 'example/repo' -CurrentRunId '1002'
            @(Get-Content $env:GITHUB_OUTPUT) | Should -Be @('files=example-gate.tests.ps1')
        }
        finally {
            $env:GITHUB_OUTPUT = $savedOutput
            if ($script:DownloadedDir) { Remove-Item $script:DownloadedDir -Recurse -Force }
        }
    }

    It "finds annotation-only and failed-exit records with raw, timestamp and Actions prefixes" {
        $line = '[verify-progress] required-checks-sync-check.tests.ps1| ::error::[-] failed assertion'
        foreach ($prefix in @('', '[infra-live] ', '2026-10-24T13:47:25.0Z [infra-live] ', "verify-main`tverify`t2026-10-24T13:47:25.0Z [infra-live] ")) {
            @(Get-FastRecheckFiles -Lines @($prefix + $line) -Markers $script:Markers) | Should -Be @('required-checks-sync-check.tests.ps1')
        }
        $lines = @('[infra-live] [verify-progress] finish crashed.tests.ps1 exit=1 seconds=1 timedOut=False at 13:47:25Z',
            '[infra-live] [verify-progress] finish green.tests.ps1 exit=0 seconds=1 timedOut=False at 13:47:25Z',
            '::error::a bare annotation', '[infra-live] ordinary.tests.ps1| ::error::unqualified output')
        @(Get-FastRecheckFiles -Lines $lines -Markers $script:Markers) | Should -Be @('crashed.tests.ps1')
    }

    It "merges streamed and final summaries while retaining a failed gate's veto" {
        $lines = @('[infra-live] [verify-progress] a.tests.ps1| ::error::[-] failed',
            ('[infra-live] ' + $script:S.markerInfraTier + ':'), '[infra-live]   - a.tests.ps1', '[infra-live]   - b.tests.ps1')
        @(Get-FastRecheckFiles -Lines $lines -Markers $script:Markers) | Should -Be @('a.tests.ps1', 'b.tests.ps1')
        $lines += @(($script:S.markerGates + ':'), '  - some-lint-check')
        @(Get-FastRecheckFiles -Lines $lines -Markers $script:Markers).Count | Should -Be 0
    }

    It "re-checks nothing when a failed item is not a test file - the normal verify decides" {
        $log = @(($script:S.markerInfraTier + ":"), "  - a.tests.ps1", ($script:S.markerGates + ":"), "  - some-lint-check")
        @(Get-FastRecheckFiles -Lines $log -Markers $script:Markers -AggregatePrefix $script:S.aggregatePrefix).Count | Should -Be 0
    }

    It "re-checks nothing when the log lists no failed item" {
        @(Get-FastRecheckFiles -Lines @("all green") -Markers $script:Markers).Count | Should -Be 0
    }

    It "the latest verdict is the newest completed run that is not cancelled; the current run is ignored" {
        $runs = @(
            (New-VerdictRun 1 "success" "2026-10-05T00:00:00Z"),
            (New-VerdictRun 2 "failure" "2026-10-05T00:32:00Z"),
            (New-VerdictRun 3 "cancelled" "2026-10-05T00:40:00Z"),
            (New-VerdictRun 4 $null "2026-10-05T00:49:00Z" "in_progress"),
            (New-VerdictRun 5 "success" "2026-10-05T00:50:00Z")
        )
        (Get-LatestVerdictRun -Runs $runs -CurrentRunId "5").id | Should -Be 2
        (Get-LatestVerdictRun -Runs $runs -CurrentRunId "99").id | Should -Be 5
        Get-LatestVerdictRun -Runs @() -CurrentRunId "1" | Should -BeNullOrEmpty
    }

    Context "Get-MainRetryPlan - the re-run of THIS run's red verify" {
        It "07.10 case: a red first run on test files re-runs only those files on the same sha" {
            $log = @("verify-main.yml run 37509077964 on 9e202232", ($script:S.markerInfraTier + ":"), "  - a.tests.ps1", "  - b.tests.ps1", ($script:S.markerGates + ":"), ("  - " + $script:S.aggregatePrefix + " (2)"))
            $p = Get-MainRetryPlan -Lines $log -ExitRecorded $true -Markers $script:Markers -AggregatePrefix $script:S.aggregatePrefix
            $p.TimedOut | Should -BeFalse
            @($p.Files) | Should -Be @("a.tests.ps1", "b.tests.ps1")
        }
        It "no recorded exit code: the step limit killed verify - timed out, nothing re-run, red" {
            $log = @(($script:S.markerInfraTier + ":"), "  - a.tests.ps1")
            $p = Get-MainRetryPlan -Lines $log -ExitRecorded $false -Markers $script:Markers -AggregatePrefix $script:S.aggregatePrefix
            $p.TimedOut | Should -BeTrue
            @($p.Files).Count | Should -Be 0
        }
        It "a gate failed, or no item could be read: nothing re-run, the red stands" {
            $gate = @(($script:S.markerInfraTier + ":"), "  - a.tests.ps1", ($script:S.markerGates + ":"), "  - some-lint-check")
            @((Get-MainRetryPlan -Lines $gate -ExitRecorded $true -Markers $script:Markers -AggregatePrefix $script:S.aggregatePrefix).Files).Count | Should -Be 0
            $none = Get-MainRetryPlan -Lines @("boom") -ExitRecorded $true -Markers $script:Markers
            $none.TimedOut | Should -BeFalse
            @($none.Files).Count | Should -Be 0
        }
        It "-Action Decide writes timedout= and files= to GITHUB_OUTPUT" {
            $dir = Join-Path ([System.IO.Path]::GetTempPath()) ("decide-" + [guid]::NewGuid().ToString("N"))
            New-Item -ItemType Directory -Path $dir | Out-Null
            try {
                $log = Join-Path $dir "verify-main.log"
                Set-Content -LiteralPath $log -Value @(($script:S.markerInfraTier + ":"), "  - a.tests.ps1") -Encoding UTF8
                $exit = Join-Path $dir "verify-main.exit"
                Set-Content -LiteralPath $exit -Value "1"
                $out = Join-Path $dir "out.txt"
                $script = Join-Path (Split-Path -Parent $PSScriptRoot) "main-fast-recheck.ps1"
                & pwsh -NoProfile -Command "`$env:GITHUB_OUTPUT='$out'; & '$script' -Action Decide -LogPath '$log' -ExitFile '$exit'" | Out-Null
                $LASTEXITCODE | Should -Be 0
                @(Get-Content -LiteralPath $out) | Should -Be @("timedout=false", "files=a.tests.ps1")
                Remove-Item -LiteralPath $exit, $out
                & pwsh -NoProfile -Command "`$env:GITHUB_OUTPUT='$out'; & '$script' -Action Decide -LogPath '$log' -ExitFile '$exit'" | Out-Null
                @(Get-Content -LiteralPath $out) | Should -Be @("timedout=true", "files=")
            }
            finally { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue }
        }
    }

    It "has no sleep and runs run-tests.ps1 on the listed files only" {
        $code = Get-Content -LiteralPath (Join-Path (Split-Path -Parent $PSScriptRoot) "main-fast-recheck.ps1") -Raw
        $code | Should -Not -Match 'Start-Sleep'
        $code | Should -Match 'ANWISA_VERIFY_ONLY_FILES'
        $code | Should -Match 'tests/run-tests\.ps1'
    }
}

Describe "daily-red-to-issue.ps1 -Kind main" {
    BeforeAll {
        . (Join-Path (Split-Path -Parent $PSScriptRoot) "daily-red-to-issue.ps1")
        $script:S = Get-Content -LiteralPath (Join-Path (Split-Path -Parent $PSScriptRoot) "data/daily-red-strings.json") -Raw -Encoding UTF8 | ConvertFrom-Json
        $script:T0 = [datetime]::new(2026, 9, 30, 12, 0, 0, [System.DateTimeKind]::Utc)
    }

    BeforeEach {
        Mock Resolve-GhExe { "gh" }
        Mock Resolve-Repo { "example/repo" }
        $script:OpenIssues = @()
        $script:Created = [System.Collections.Generic.List[object]]::new()
        $script:CreatedBodies = [System.Collections.Generic.List[string]]::new()
        $script:Commented = [System.Collections.Generic.List[object]]::new()
        $script:Edited = [System.Collections.Generic.List[object]]::new()
        Mock Invoke-Gh {
            param([string[]]$GhArgs)
            if ($GhArgs[1] -eq 'repos/example/repo/labels/found-by%3Aaudit') { return [pscustomobject]@{ ExitCode = 0; Output = '{"name":"found-by:audit"}'; StdErr = '' } }
            if ($GhArgs[1] -eq 'list') { return [pscustomobject]@{ ExitCode = 0; Output = (ConvertTo-Json -InputObject @($script:OpenIssues) -Depth 5); StdErr = '' } }
            if ($GhArgs[1] -eq 'comment') { $script:Commented.Add($GhArgs); return [pscustomobject]@{ ExitCode = 0; Output = ''; StdErr = '' } }
            if ($GhArgs[1] -eq 'edit') { $script:Edited.Add($GhArgs); return [pscustomobject]@{ ExitCode = 0; Output = ''; StdErr = '' } }
            if ($GhArgs[1] -eq 'create') {
                $script:CreatedBodies.Add([IO.File]::ReadAllText($GhArgs[$GhArgs.IndexOf('--body-file') + 1]))
                $script:Created.Add($GhArgs)
                return [pscustomobject]@{ ExitCode = 0; Output = 'https://github.com/example/repo/issues/1'; StdErr = '' }
            }
            return [pscustomobject]@{ ExitCode = 1; Output = ''; StdErr = 'unexpected' }
        }
        $script:Log = Join-Path ([System.IO.Path]::GetTempPath()) ("main-red-" + [guid]::NewGuid().ToString("N") + ".log")
        [System.IO.File]::WriteAllLines($script:Log, @(($script:S.markerInfraTier + ":"), "  - a.tests.ps1", "end"), (New-Object System.Text.UTF8Encoding $false))
    }

    It "files with the main title prefix, not the daily one" {
        Invoke-DailyRedToIssueMain -LogPath $script:Log -RunUrl "u" -Repo "example/repo" -NowUtc $script:T0 -Kind main
        $script:Created.Count | Should -Be 1
        $a = $script:Created[0]
        $a[$a.IndexOf('--title') + 1] | Should -Be "$($script:S.main.titlePrefix) 30.09: a.tests.ps1"
        $script:S.main.titlePrefix | Should -Not -Be $script:S.titlePrefix
    }

    It "files the current merge policy in the actual defect body" {
        Invoke-DailyRedToIssueMain -LogPath $script:Log -RunUrl "u" -Repo "example/repo" -NowUtc $script:T0 -Kind main
        $script:CreatedBodies.Count | Should -Be 1
        $body = $script:CreatedBodies[0]
        $body | Should -Match 'strict merge protection stays off, because it would make every open PR update and re-run verify'
        $body | Should -Match 'is plain information and does not trigger any protection change'
        $body | Should -Not -Match '(?i)threshold|two reds|within 7 days'
    }

    It "a second red for the same item comments on the open issue, no duplicate" {
        $script:OpenIssues = @([pscustomobject]@{ number = 5; title = "$($script:S.main.titlePrefix) 29.09: a.tests.ps1" })
        Invoke-DailyRedToIssueMain -LogPath $script:Log -RunUrl "u" -Repo "example/repo" -NowUtc $script:T0 -Kind main
        $script:Created.Count | Should -Be 0
        $script:Commented.Count | Should -Be 1
        $script:Edited.Count | Should -Be 1
        $e = $script:Edited[0]
        $e[$e.IndexOf('--add-label') + 1] | Should -Be 'main-red,wave:0'
    }

    It "an open daily issue does not swallow a main red (different prefix)" {
        $script:OpenIssues = @([pscustomobject]@{ number = 5; title = "$($script:S.titlePrefix) 29.09: a.tests.ps1" })
        Invoke-DailyRedToIssueMain -LogPath $script:Log -RunUrl "u" -Repo "example/repo" -NowUtc $script:T0 -Kind main
        $script:Created.Count | Should -Be 1
    }
}
