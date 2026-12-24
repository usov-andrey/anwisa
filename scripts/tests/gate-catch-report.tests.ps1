# Exercise the real CLI with a local gh transport. No GitHub credentials or network needed.
if (-not $env:ANWISA_PESTER_SELFRUN) {
    . (Join-Path $PSScriptRoot 'helpers/invoke-pester-selfrun.ps1')
    Invoke-PesterSelfRunOrExit -ScriptPath $PSCommandPath
}
Describe 'gate-catch-report CLI' {
    BeforeAll {
        $script:entry = Join-Path (Split-Path $PSScriptRoot) 'gate-catch-report.ps1'
        $script:root = Join-Path $TestDrive 'repo'
        [void][IO.Directory]::CreateDirectory((Join-Path $root 'scripts'))
        $script:manifestJson = @{ gates=@(
            @{id='links';path=$null;tiers=@('verify-stage','pr-gates-job');prGatesJob='light-gates';verifyStageTitle='links (harness canon)'},
            @{id='style';path='scripts/style.ps1';tiers=@('verify-stage','pr-gates-job');verifyStageTitle='style check';prGatesJob='light-gates'},
            @{id='rule-answer-check';path='scripts/rule-answer-check.ps1';tiers=@('pr-gates-job');prGatesJob='rule-answer-check'},
            @{id='pr-overlap-gate';path='scripts/pr-overlap-gate.ps1';tiers=@('pr-gates-job');prGatesJob='pr-overlap'},
            @{id='hook-only';path='hook.ps1';tiers=@('hook')},
            @{id='pester-only';path='test.ps1';tiers=@('pester-only')}
        ) } | ConvertTo-Json -Depth 10
        @{checks=@(@{file='scripts/inventory-only.ps1'})} | ConvertTo-Json -Depth 10 | Set-Content (Join-Path $root 'scripts/check-inventory.json')
        $script:transport = Join-Path $TestDrive 'gh.ps1'
        @'
param([Parameter(ValueFromRemainingArguments=$true)]$Arguments)
$ErrorActionPreference = 'Stop'
$global:LASTEXITCODE = 0
if ($Arguments.Count -ne 3 -or $Arguments[0] -ne 'api' -or $Arguments[1] -ne '--allow-escape-sequences') { throw 'Only gh api GET is allowed' }
$endpoint = $Arguments[2]
Add-Content (Join-Path $PSScriptRoot 'requests.txt') $endpoint
$data = Get-Content (Join-Path $PSScriptRoot 'responses.json') -Raw | ConvertFrom-Json -AsHashtable
if (-not $data.ContainsKey($endpoint)) { $global:LASTEXITCODE=1; return }
$data[$endpoint]
'@ | Set-Content $transport
        function Invoke-Fixture([switch]$MissingLog, [switch]$MissingJobs, [switch]$MissingPrs, [switch]$Paginate, [switch]$Repeat, [switch]$Fresh, [switch]$Legacy, [switch]$BudgetAndCheck, [switch]$Generic, [switch]$Translated, [switch]$Active, [ValidateSet('', 'pre-stage', 'publish', 'dispatch', 'timeout', 'unmapped', 'non-gate', 'daily', 'pr-template')][string]$Coverage = '', [string]$DailyJobName = 'verify-daily') {
            $manifest = $manifestJson | ConvertFrom-Json
            if ($Translated) {
                ($manifest.gates | Where-Object id -eq 'style').verifyStageTitle = 'infra tests (scripts/tests)'
                ($manifest.gates | Where-Object id -eq 'links').verifyStageTitle = 'context-size (required context <= 16000 characters)'
            }
            if ($Coverage -eq 'timeout') {
                $manifest.gates += [pscustomobject]@{id='tail';path='scripts/tail.ps1';tiers=@('verify-stage','pr-gates-job');verifyStageTitle='tail check';prGatesJob='light-gates'}
            }
            # Real runner headers establish execution order, independently of manifest order.
            $runner = @($manifest.gates | Where-Object verifyStageTitle | ForEach-Object { 'Invoke-Step "' + $_.verifyStageTitle + '" {}' })
            $runner | Set-Content (Join-Path $root 'scripts/verify.ps1')
            $manifest | ConvertTo-Json -Depth 10 | Set-Content (Join-Path $root 'scripts/gates.json')
            $responses = @{}
            $prefix = 'repos/owner/repo'
            if (-not $MissingPrs) {
                $responses["$prefix/pulls?state=all&sort=updated&direction=desc&per_page=100&page=1"] = @(
                    @{number=42; updated_at='2026-10-28T10:00:00Z';head=@{ref='feature/x';sha='abc'}}
                ) | ConvertTo-Json -Depth 10 -AsArray
            }
            $run = @{id=1;head_branch='feature/x';head_sha='abc';pull_requests=@();run_attempt=2;status='completed';conclusion='success';created_at='2026-08-01T10:00:00Z';updated_at='2026-10-28T10:00:00Z'}
            if ($Active) { $run.status = 'in_progress'; $run.conclusion = '' }
            foreach ($workflow in @('pr-gates.yml','verify.yml','verify-main.yml','verify-daily.yml')) {
                $responses["$prefix/actions/workflows/$workflow/runs?exclude_pull_requests=false&per_page=100&page=1"] = '{"workflow_runs":[]}'
            }
            $url = "$prefix/actions/workflows/pr-gates.yml/runs?exclude_pull_requests=false&per_page=100&page="
            if ($Paginate) {
                $responses[($url+'1')] = @{workflow_runs=@(1..100 | ForEach-Object {
                    @{id=(100+$_);run_attempt=1;status='completed';conclusion='success';created_at='2026-10-28T10:00:00Z';updated_at='2026-10-28T10:00:00Z'}
                })} | ConvertTo-Json -Depth 10
                $responses[($url+'2')] = @{workflow_runs=@($run)} | ConvertTo-Json -Depth 10
            } else { $responses[($url+'1')] = @{workflow_runs=@($run)} | ConvertTo-Json -Depth 10 }
            $steps = @(@{name='light-gates';conclusion='failure';started_at='2026-10-28T10:00:00Z';completed_at='2026-10-28T10:01:00Z'})
            $jobs = @(
                @{id=10;name='light-gates';conclusion='failure';run_attempt=1;completed_at='2026-10-28T10:01:00Z';steps=$steps},
                @{id=11;name='rule-answer-check';conclusion='failure';run_attempt=1;completed_at='2026-10-28T10:01:00Z';steps=@(@{name='new-tests-check';conclusion='failure';started_at='2026-10-28T10:00:00Z';completed_at='2026-10-28T10:01:00Z'})},
                @{id=12;name='pr-overlap';conclusion='failure';run_attempt=1;completed_at='2026-10-28T10:01:00Z';steps=@(@{name='pr-overlap';conclusion='failure';started_at='2026-10-28T10:00:00Z';completed_at='2026-10-28T10:01:00Z'})}
            )
            if ($Repeat) {
                $jobs += @{id=15;name='light-gates';conclusion='failure';run_attempt=2;completed_at='2026-10-28T10:02:00Z';steps=$steps}
                $responses["$prefix/actions/jobs/15/logs"] = "2026-10-28T10:01:00Z == style check`n2026-10-28T10:01:01Z ERROR: $(if ($Fresh) { 'different path' } else { 'bad path' })`n2026-10-28T10:01:02Z    FAIL: style check`n2026-10-28T10:01:03Z CHECKS FAILED:`n2026-10-28T10:00:07Z   - style check"
            }
            if (-not $MissingJobs) { $responses["$prefix/actions/runs/1/attempts/1/jobs?per_page=100&page=1"] = @{jobs=$jobs} | ConvertTo-Json -Depth 10 }
            # The same job repeated across attempt endpoints is counted once.
            $responses["$prefix/actions/runs/1/attempts/2/jobs?per_page=100&page=1"] = @{jobs=$jobs} | ConvertTo-Json -Depth 10
            if (-not $MissingLog) { $responses["$prefix/actions/jobs/10/logs"] = "2026-10-28T10:00:00Z == style check`n2026-10-28T10:00:00Z WARNING [budget-stage] stage=links baseline=1 threshold=3 actual=4 status=EXCEEDED`n2026-10-28T10:00:01Z ERROR: bad path`n2026-10-28T10:00:02Z    FAIL: style check`n2026-10-28T10:00:03Z CHECKS FAILED:`n2026-10-28T10:00:07Z   - style check" }
            if ($Legacy) {
                # ASCII JSON escapes represent real archived translated output.
                $heading = '"\u041f\u0420\u041e\u0412\u0415\u0420\u041a\u0410 \u041d\u0415 \u041f\u0420\u041e\u0428\u041b\u0410:"' | ConvertFrom-Json
                $responses["$prefix/actions/jobs/10/logs"] = "2026-10-28T10:00:00Z == style check (issue #N)`n2026-10-28T10:00:01Z ERROR: bad path`n2026-10-28T10:00:02Z    FAIL: style check (issue #N)`n2026-10-28T10:00:03Z == Timings`n2026-10-28T10:00:04Z $heading`n2026-10-28T10:00:05Z   - style check (issue #N)`n2026-10-28T10:00:05Z   - stage budget: [budget-stage] stage=links baseline=1 threshold=3 actual=4 status=EXCEEDED`n2026-10-28T10:00:06Z verify-head: abc dirty=no"
            }
            if ($Legacy -and $Repeat) {
                # The next job has different timings and unrelated last-stage output.
                # Neither may change the budget defect identity or imply a check failure.
                $responses["$prefix/actions/jobs/15/logs"] = "2026-10-28T10:00:00Z == links (harness canon)`n2026-10-28T10:00:01Z ok`n2026-10-28T10:00:02Z == style check`n2026-10-28T10:00:03Z ERROR: unrelated diagnostic`n2026-10-28T10:00:04Z CHECKS FAILED:`n2026-10-28T10:00:05Z   - stage budget: [budget-stage] stage=links baseline=2.50 threshold=7.50 actual=9.20 status=EXCEEDED"
            }
            if ($BudgetAndCheck) {
                $responses["$prefix/actions/jobs/10/logs"] = $responses["$prefix/actions/jobs/10/logs"] -replace '(?m)^.*verify-head:.*$', '2026-10-28T10:00:07Z   - links (harness canon)'
            }
            if ($Translated) {
                $infra = '"\u043f\u0440\u043e\u0432\u0435\u0440\u043a\u0438 \u0438\u043d\u0444\u0440\u0430\u0441\u0442\u0440\u0443\u043a\u0442\u0443\u0440\u044b (scripts/tests)"' | ConvertFrom-Json
                $context = '"context-size (\u043e\u0431\u044f\u0437\u0430\u0442\u0435\u043b\u044c\u043d\u044b\u0439 \u043a\u043e\u043d\u0442\u0435\u043a\u0441\u0442 <= 16000 \u0441\u0438\u043c\u0432\u043e\u043b\u043e\u0432)"' | ConvertFrom-Json
                $responses["$prefix/actions/jobs/10/logs"] = "2026-10-28T10:00:00Z == $infra`n2026-10-28T10:00:01Z ERROR: failed test name`n2026-10-28T10:00:02Z FAIL: $infra`n2026-10-28T10:00:03Z == $context`n2026-10-28T10:00:04Z ERROR: 17000 characters`n2026-10-28T10:00:05Z FAIL: $context`n2026-10-28T10:00:06Z CHECKS FAILED:`n2026-10-28T10:00:07Z   - $infra`n2026-10-28T10:00:08Z   - $context"
            }
            if ($Generic) {
                foreach ($id in @(10,15)) {
                    $responses["$prefix/actions/jobs/$id/logs"] = "2026-10-28T10:00:00Z == style check`n2026-10-28T10:00:01Z FAIL: style check`n2026-10-28T10:00:02Z CHECKS FAILED:`n2026-10-28T10:00:07Z   - style check"
                }
            }
            if ($Active) {
                $responses["$prefix/actions/runs/1/attempts/1/jobs?per_page=100&page=1"] = '{"jobs":[]}'
                # A failed step inside an unfinished job is not a completed catch yet.
                $jobs += @{id=16;name='light-gates';status='in_progress';conclusion='';completed_at='';steps=$steps}
                $responses["$prefix/actions/runs/1/attempts/2/jobs?per_page=100&page=1"] = @{jobs=$jobs} | ConvertTo-Json -Depth 10
            }
            if ($Coverage) {
                $job = $jobs[0]
                switch ($Coverage) {
                    'daily' {
                        $job.name = $DailyJobName
                        $job.steps = @(@{name='verify (full, unscoped - the daily layer, issue';conclusion='success'}, @{name='fail the job if verify failed';conclusion='failure'})
                        $responses[($url+'1')] = '{"workflow_runs":[]}'
                        $responses["$prefix/actions/workflows/verify-daily.yml/runs?exclude_pull_requests=false&per_page=100&page=1"] = @{workflow_runs=@($run)} | ConvertTo-Json -Depth 10
                        $text = "== links (harness canon)`n== style check`nERROR: daily defect`nFAIL: style check`nCHECKS FAILED:`n  - style check"
                    }
                    'pr-template' {
                        # The required verdict reports the shard failure without a second catch.
                        $job.name = 'verify-template (2/8)'
                        $job.steps = @(@{name='verify (template lane)';conclusion='failure'})
                        $jobs += @{id=17;name='verify';conclusion='failure';run_attempt=1;completed_at='2026-10-28T10:01:00Z';steps=@(@{name='require both verify lanes';conclusion='failure'})}
                        $responses[($url+'1')] = '{"workflow_runs":[]}'
                        $responses["$prefix/actions/workflows/verify.yml/runs?exclude_pull_requests=false&per_page=100&page=1"] = @{workflow_runs=@($run)} | ConvertTo-Json -Depth 10
                        $text = "== links (harness canon)`n== style check`nERROR: template lane defect`nFAIL: style check`nCHECKS FAILED:`n  - style check"
                    }
                    'pre-stage' { $text = "== environment`n== test layers (issue #N)`nERROR: manifest invalid" }
                    'dispatch' {
                        $job.steps = @(@{name="verify dispatch targets this run's own commit";conclusion='failure'})
                        $text = 'ERROR: wrong dispatch commit'
                    }
                    'publish' {
                        $job.steps = @(@{name='light-gates';conclusion='success'}, @{name='publish verdict';conclusion='failure'})
                        $text = "== links (harness canon)`n== style check`nAll checks passed.`nERROR: HTTP 502 publishing verdict"
                    }
                    'timeout' { $text = "== links (harness canon)`nok`n== style check`nERROR: step limit exceeded" }
                    'unmapped' { $text = "== style check`nFAIL: renamed check`nCHECKS FAILED:`n  - renamed check" }
                    'non-gate' { $text = "== style check`n== GOALS.md structural/freshness check (issue #N)`nFAIL: GOALS.md structural/freshness check (issue #N)`nCHECKS FAILED:`n  - GOALS.md structural/freshness check (issue #N)" }
                }
                $responses["$prefix/actions/jobs/10/logs"] = ($text -split "`n" | ForEach-Object { "2026-10-28T10:00:01Z $_" }) -join "`n"
                foreach ($attempt in 1..2) { $responses["$prefix/actions/runs/1/attempts/$attempt/jobs?per_page=100&page=1"] = @{jobs=$jobs} | ConvertTo-Json -Depth 10 }
            }
            $responses["$prefix/actions/jobs/11/logs"] = '2026-10-28T10:00:00Z ERROR: new tests missing'
            $responses["$prefix/actions/jobs/12/logs"] = ('2026-10-28T10:00:01Z ##[error]PR #{0} overlap with PR #{1}' -f 42,7)
            $responses | ConvertTo-Json -Depth 20 | Set-Content (Join-Path $TestDrive 'responses.json')
            $state = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
            $output = & pwsh -NoProfile -File $entry -Repo owner/repo -RepoRoot $root -StateRoot $state -GhPath $transport -Now '2026-10-28T12:00:00Z' 2>&1
            $LASTEXITCODE | Should -Be 0 -Because ($output -join "`n")
            $script:markdown = Get-Content (Join-Path $state 'outputs/gate-catch-report-2026-10-28.md') -Raw
            $result = Get-Content (Join-Path $state 'outputs/gate-catch-report-2026-10-28.json') -Raw | ConvertFrom-Json
            if ($Active) {
                $script:firstSnapshot = $result
                # Same active attempt gains a newly completed failed job. A cached job list
                # would hide it even though completed job logs themselves stay immutable.
                $jobs += @{id=14;name='light-gates';status='completed';conclusion='failure';run_attempt=2;completed_at='2026-10-28T10:02:00Z';steps=$steps}
                $responses["$prefix/actions/runs/1/attempts/2/jobs?per_page=100&page=1"] = @{jobs=$jobs} | ConvertTo-Json -Depth 10
                $responses["$prefix/actions/jobs/14/logs"] = "2026-10-28T10:00:00Z == style check`n2026-10-28T10:00:01Z ERROR: another bad path`n2026-10-28T10:00:02Z FAIL: style check`n2026-10-28T10:00:03Z CHECKS FAILED:`n2026-10-28T10:00:07Z   - style check"
                $responses | ConvertTo-Json -Depth 20 | Set-Content (Join-Path $TestDrive 'responses.json')
                $output = & pwsh -NoProfile -File $entry -Repo owner/repo -RepoRoot $root -StateRoot $state -GhPath $transport -Now '2026-10-28T12:05:00Z' 2>&1
                $LASTEXITCODE | Should -Be 0 -Because ($output -join "`n")
                $result = Get-Content (Join-Path $state 'outputs/gate-catch-report-2026-10-28.json') -Raw | ConvertFrom-Json
            }
            return $result
        }
    }
    It 'attributes exact stage and gate-step failures, deduplicates jobs, and includes older reruns' {
        $data = Invoke-Fixture -Paginate
        $data.Rows.Count | Should -Be 4
        @($data.Events).Count | Should -Be 3
        ($data.Rows | Where-Object Id -eq 'style').Catches | Should -Be 1
        ($data.Rows | Where-Object Id -eq 'rule-answer-check').Catches | Should -Be 1
        ($data.Rows | Where-Object Id -eq 'links').Catches | Should -Be 0
        @($data.Rows | Where-Object Unknown).Count | Should -Be 0
        $data.Events[0].Prs | Should -Contain 42
        $markdown | Should -Match 'style check \| 1 \| 0 \| 0 \| 1'
        $markdown | Should -Match 'scripts/inventory-only.ps1: not a gate'
        $markdown | Should -Match ('PRs: #{0}' -f 42)
        $markdown | Should -Not -Match 'hook-only|pester-only'
    }
    It 'keeps an unreadable shared stage source unknown rather than zero' {
        $data = Invoke-Fixture -MissingLog
        ($data.Rows | Where-Object Id -eq 'style').Unknown | Should -BeTrue
        ($data.Rows | Where-Object Id -eq 'rule-answer-check').Unknown | Should -BeFalse
        $markdown | Should -Match 'Unknown catch totals: 2'
        $markdown | Should -Match '\| style \|.*\| unknown \|'
    }
    It 'propagates missing job coverage even when another attempt has observed catches' {
        $data = Invoke-Fixture -MissingJobs
        ($data.Rows | Where-Object Id -eq 'style').Unknown | Should -BeTrue
        ($data.Rows | Where-Object Id -eq 'style').Catches | Should -Be 1
        $markdown | Should -Match 'observed catches \(lower bound if unknown\)'
    }
    It 'reports unresolved PR associations as unknown while retaining catch counts' {
        $data = Invoke-Fixture -MissingPrs
        ($data.Rows | Where-Object Id -eq 'style').Catches | Should -Be 1
        $markdown | Should -Match 'unknown \(known: 0\)'
    }
    It 'names recurring diagnostic candidates and fresh variants with their caught PRs' {
        $data = Invoke-Fixture -Repeat
        ($data.Rows | Where-Object Id -eq 'style').Catches | Should -Be 2
        $markdown | Should -Match 'style: 2 observed; one recurring diagnostic; candidate to fix at source'
        $markdown | Should -Match ('PRs: #{0}. 1 signature' -f 42)
        $data = Invoke-Fixture -Repeat -Fresh
        $markdown | Should -Match 'style: 2 observed; fresh diagnostic variants observed'
        $markdown | Should -Match ('PRs: #{0}. 2 signature' -f 42)
    }

    It 'recovers archived title families and fatal budgets without counting warning budgets' {
        $data = Invoke-Fixture -Legacy -Repeat
        ($data.Rows | Where-Object Id -eq 'style').Catches | Should -Be 1
        ($data.Rows | Where-Object Id -eq 'style').BudgetOverruns | Should -Be 0
        $links = $data.Rows | Where-Object Id -eq 'links'
        $links.Catches | Should -Be 2
        $links.BudgetOverruns | Should -Be 2
        $links.OwnErrorCatches | Should -Be 0
        $budgets = @($data.Events | Where-Object Gate -eq 'links')
        @($budgets | Where-Object Cause -ne 'budget').Count | Should -Be 0
        @($budgets.Signature | Sort-Object -Unique).Count | Should -Be 1
        $budgets[0].Signature | Should -Not -Be 'unclassified'
        $markdown | Should -Match '\| links \| verify-stage, pr-gates-job \| 2 \| 2 \| 1 \|'
        $markdown | Should -Match '\| links \(harness canon\) \| 2 \| 2 \| 0 \| 1 \|'
        $markdown | Should -Match 'zero catches of their own error class.*: links \(harness canon\)'
        $markdown | Should -Match ('links: 2 budget overrun\(s\) of 2 observed catches; 2 budget-only; recurring stage time budget exceeded; false\?\. PRs: #{0}' -f 42)
        $markdown | Should -Not -Match 'links: 2 observed; unclassified'
        $data.Events | Where-Object Gate -eq 'style' | Measure-Object | Select-Object -ExpandProperty Count | Should -Be 1
        # A simultaneous check and budget failure is still one catch, and must not
        # falsely establish a zero-own-error class merely because a budget also fired.
        $data = Invoke-Fixture -Legacy -BudgetAndCheck
        ($data.Rows | Where-Object Id -eq 'links').Catches | Should -Be 1
        ($data.Rows | Where-Object Id -eq 'links').BudgetOverruns | Should -Be 1
        ($data.Rows | Where-Object Id -eq 'links').OwnErrorCatches | Should -Be 1
        ($data.Events | Where-Object Gate -eq 'links').Cause | Should -Be 'check+budget'
        $markdown | Should -Match 'zero catches of their own error class.*: none established'
    }

    It 'maps translated infra and context title families to their current gate IDs' {
        $data = Invoke-Fixture -Translated
        ($data.Rows | Where-Object Id -eq 'style').Catches | Should -Be 1
        ($data.Rows | Where-Object Id -eq 'links').Catches | Should -Be 1
    }
    It 'does not infer recurrence from generic failure status markers alone' {
        $data = Invoke-Fixture -Generic -Repeat
        $caught = @($data.Events | Where-Object Gate -eq 'style')
        $caught.Count | Should -Be 2
        @($caught | Where-Object Signature -ne 'unclassified').Count | Should -Be 0
        $markdown | Should -Match 'style: 2 observed; unclassified; root cause unknown'
    }
    It 'counts completed failures inside active workflows and refreshes mutable job lists' {
        $data = Invoke-Fixture -Active
        ($firstSnapshot.Rows | Where-Object Id -eq 'style').Catches | Should -Be 1
        ($data.Rows | Where-Object Id -eq 'style').Catches | Should -Be 2
        @($data.Rows | Where-Object Unknown).Count | Should -Be 0
    }

    It 'counts a readable pre-stage manifest abort as zero rather than a source gap' {
        $data = Invoke-Fixture -Coverage pre-stage
        ($data.Rows | Where-Object Id -eq 'style').Catches | Should -Be 0
        @($data.Rows | Where-Object Unknown).Count | Should -Be 0
        $data.Gaps.Count | Should -Be 0
        $markdown | Should -Match 'Classes with zero catches across all gates and complete coverage:.*style check'
    }
    It 'does not treat a failed dispatch check as a gate failure or gap' {
        $data = Invoke-Fixture -Coverage dispatch
        ($data.Rows | Where-Object Id -eq 'style').Catches | Should -Be 0
        @($data.Rows | Where-Object Unknown).Count | Should -Be 0
        $data.Gaps.Count | Should -Be 0
    }
    It 'counts passed gates followed by a failed publish step as zero rather than unknown' {
        $data = Invoke-Fixture -Coverage publish
        ($data.Rows | Where-Object Id -eq 'style').Catches | Should -Be 0
        @($data.Rows | Where-Object Unknown).Count | Should -Be 0
        $data.Gaps.Count | Should -Be 0
    }
    It 'limits a middle-stage timeout gap to the stopped stage and later stages' {
        $data = Invoke-Fixture -Coverage timeout
        ($data.Rows | Where-Object Id -eq 'links').Unknown | Should -BeFalse
        ($data.Rows | Where-Object Id -eq 'links').Catches | Should -Be 0
        ($data.Rows | Where-Object Id -eq 'style').Unknown | Should -BeTrue
        ($data.Rows | Where-Object Id -eq 'tail').Unknown | Should -BeTrue
        @($data.Rows | Where-Object Unknown).Count | Should -Be 2
        $markdown | Should -Match 'Job 10: no final verdict; stopped in style check; unknown gates: style, tail'
    }
    It 'requires reverse summary attribution and lists recognised non-gate failures separately' {
        $data = Invoke-Fixture -Coverage unmapped
        @($data.Rows | Where-Object Unknown).Count | Should -Be 2
        $markdown | Should -Match 'Job 10: unmapped failure summary entry at log line 4'
        $data = Invoke-Fixture -Coverage non-gate
        @($data.Rows | Where-Object Unknown).Count | Should -Be 0
        ($data.Rows | Where-Object Id -eq 'style').Catches | Should -Be 0
        $markdown | Should -Match 'GOALS.md structural/freshness check: not a gate'
    }

    It 'retains daily catches when a successful shell wrapper relays the verify failure later' {
        $data = Invoke-Fixture -Coverage daily
        ($data.Rows | Where-Object Id -eq 'style').Catches | Should -Be 1
        @($data.Rows | Where-Object Unknown).Count | Should -Be 0
        $data.Gaps.Count | Should -Be 0
    }

    # Issue 4058: a red gate in the PR's verify-template job is counted once, from that job's
    # own log; the `verify` job that only relays it in its wait step adds no catch and no gap.
    It 'reads a red gate in the PR verify-template job' {
        $data = Invoke-Fixture -Coverage pr-template
        ($data.Rows | Where-Object Id -eq 'style').Catches | Should -Be 1
        @($data.Rows | Where-Object Unknown).Count | Should -Be 0
        $data.Gaps.Count | Should -Be 0
    }

    # Issue 4058: the daily runs as matrix shard jobs, which GitHub names `verify-daily (k/n)`.
    It 'reads a red gate in a daily shard job: <Name>' -TestCases @(
        @{ Name = 'verify-daily (1/5)' }, @{ Name = 'verify-daily-template (3/8)' }
    ) {
        param($Name)
        $data = Invoke-Fixture -Coverage daily -DailyJobName $Name
        ($data.Rows | Where-Object Id -eq 'style').Catches | Should -Be 1
        $data.Gaps.Count | Should -Be 0
    }

}
