# Regressions for the weekly verify profile: scripts/lib/verify-profile.ps1,
# scripts/lib/verify-profile-report.ps1, and the wiring of both into
# scripts/verify-profile.ps1 / .github/workflows/verify-profile-weekly.yml.
#
# Nothing here touches the network. That is the reason the arithmetic and the rendering live in
# libraries with no GitHub calls in them at all: the questions worth pinning - is a stage that
# doubled from 0.04s to 0.08s a regression, does a run that finished before the next push count
# as wasted, does the digest line say what AC-5 asks it to say - are answerable against
# hand-built inputs, and answering them against live CI would make this file slow, flaky, and
# dependent on what happened to be running that morning.
#
# The audit behind this mechanism is the standing reminder of why the mechanism exists at all:
# verify's own execution median had grown from 123s to 1752s and the queue p90 to hours, with
# every gate green the whole way, because nothing measured week over week.

. "$PSScriptRoot\_harness.ps1"
. (Join-Path $script:RepoRoot "scripts\lib\verify-profile.ps1")
. (Join-Path $script:RepoRoot "scripts\lib\verify-profile-report.ps1")

Write-Case "Percentiles and medians are computed; an empty sample yields `$null, not 0"
Test-Case "median of an odd-sized sample" ((Get-VerifyProfileMedian -Values @(3, 1, 2)) -eq 2) "the median of @(3,1,2) must be 2"
Test-Case "median of an even-sized sample - the mean of the two middle values" ((Get-VerifyProfileMedian -Values @(1, 2, 3, 4)) -eq 2.5) "the median of @(1,2,3,4) must be 2.5"
Test-Case "empty sample -> `$null" ($null -eq (Get-VerifyProfileMedian -Values @())) "an empty sample did not return `$null - a zero in place of 'no data' distorts every comparison"
Test-Case "p90 at the edge of the sample" ((Get-VerifyProfilePercentile -Values @(1, 2, 3, 4, 5, 6, 7, 8, 9, 10) -Percentile 90) -ge 9) "the p90 of the ten values 1..10 must be at least 9"
Test-Case "p90 of a single value = that value" ((Get-VerifyProfilePercentile -Values @(42) -Percentile 90) -eq 42) "the p90 of a one-value sample must be the value itself"

Write-Case "Week-over-week delta: a missing previous week is 'n/a', not '+100%'"
Test-Case "growth by half" ([math]::Round((Get-VerifyProfileDeltaPercent -Current 150 -Previous 100), 1) -eq 50) "150 versus 100 is +50%"
Test-Case "no previous week -> `$null" ($null -eq (Get-VerifyProfileDeltaPercent -Current 150 -Previous $null)) "without a previous week there is no delta - it is neither zero nor +100%"
Test-Case "previous week = 0 -> `$null (no division by zero)" ($null -eq (Get-VerifyProfileDeltaPercent -Current 150 -Previous 0)) "division by a zero base produced a number"
Test-Case "formatting an empty delta" ((Format-VerifyProfileDelta $null) -eq "n/a") "an empty delta must print as 'n/a'"
Test-Case "formatting a positive delta with its sign" ((Format-VerifyProfileDelta 41.2) -match '^\+41') "a positive delta must print with a '+' sign"

Write-Case "Seconds formatting: minutes for long durations, seconds for short ones"
Test-Case "1800s prints in minutes" ((Format-VerifyProfileSeconds 1800) -match ' min$') "half an hour must read in minutes, not as 1800 seconds"
Test-Case "12s prints in seconds" ((Format-VerifyProfileSeconds 12) -match ' s$') "12 seconds must not turn into 0.2 minutes"
Test-Case "`$null prints as 'n/a'" ((Format-VerifyProfileSeconds $null) -eq "n/a") "a missing value must print as 'n/a', not as 0"

Write-Case "Parsing the [timing] block: the last block is taken, not the first"
# verify.ps1 runs are nested inside this repository's own tests: a test that invokes verify.ps1
# prints ITS [timing] block into the same job log, earlier than the real one. Anchoring on the
# first block would report a fixture's numbers as if they were the run's. The parser walks back
# from the LAST stage=TOTAL instead.
$nestedLog = @(
    "2026-09-08T00:00:01Z [timing] stage=links seconds=99.00",
    "2026-09-08T00:00:02Z [timing] stage=TOTAL seconds=100.00",
    "2026-09-08T00:00:03Z some unrelated output",
    "2026-09-08T00:10:01Z [timing] stage=links seconds=0.37",
    "2026-09-08T00:10:02Z [timing] stage=mojibake seconds=17.20",
    "2026-09-08T00:10:03Z [timing] stage=TOTAL seconds=1787.38"
)
$block = Get-VerifyProfileTimingBlock -LogLines $nestedLog
Test-Case "the last block is taken: links = 0.37, not 99" ([double]$block['links'] -eq 0.37) "the nested (earlier) block was parsed instead of the real one: links=$($block['links'])"
Test-Case "TOTAL comes from the last block" ([double]$block['TOTAL'] -eq 1787.38) "TOTAL was not taken from the last block: $($block['TOTAL'])"
Test-Case "every stage of the last block is present" ($block.Count -eq 3) "expected links, mojibake, TOTAL in the block - got $($block.Count)"

Write-Case "Parsing the [timing] block: a log without timings returns empty instead of failing"
# The other target project this mechanism also profiles is exactly this case today: its
# verify.ps1 stopped printing [timing] lines when a commit removed the incremental runner
# The report must honestly say "no data" rather than invent a breakdown.
$emptyBlock = Get-VerifyProfileTimingBlock -LogLines @("no timings here", "just output")
Test-Case "log without [timing] -> empty block" ($emptyBlock.Count -eq 0) "a log without [timing] lines produced a non-empty block"

Write-Case "Stage medians across several logs"
$blocks = @(
    ([ordered]@{ "mojibake" = 10.0; "links" = 1.0; "TOTAL" = 100.0 }),
    ([ordered]@{ "mojibake" = 20.0; "links" = 3.0; "TOTAL" = 200.0 }),
    ([ordered]@{ "mojibake" = 30.0; "TOTAL" = 300.0 })
)
$medians = Get-VerifyProfileStageMedians -Blocks $blocks
Test-Case "stage median across three logs" ([double]$medians['mojibake'].Median -eq 20.0) "the mojibake median over 10/20/30 must be 20, got $($medians['mojibake'].Median)"
Test-Case "the sample size is recorded alongside the number" ([int]$medians['links'].Samples -eq 2) "a stage seen in two of three logs must carry Samples=2"

Write-Case "Stale run: superseded by a newer push BEFORE it finished"
# Without the "before it finished" condition every run on a long-lived branch counts as stale
# merely because a later commit eventually landed there - which put the measured stale share at
# 61% on real anwisa data and would keep AC-3's 10% threshold permanently red for nothing.
$runs = @(
    [pscustomobject]@{ id = 1; name = "verify"; head_branch = "feature/x"; head_sha = "aaa"; created_at = "2026-09-08T00:00:00Z"; updated_at = "2026-09-08T00:30:00Z"; conclusion = "success" },
    [pscustomobject]@{ id = 2; name = "verify"; head_branch = "feature/x"; head_sha = "bbb"; created_at = "2026-09-08T00:10:00Z"; updated_at = "2026-09-08T00:40:00Z"; conclusion = "success" },
    [pscustomobject]@{ id = 3; name = "verify"; head_branch = "feature/y"; head_sha = "ccc"; created_at = "2026-09-08T01:00:00Z"; updated_at = "2026-09-08T01:20:00Z"; conclusion = "success" },
    [pscustomobject]@{ id = 4; name = "verify"; head_branch = "feature/y"; head_sha = "ddd"; created_at = "2026-09-08T02:00:00Z"; updated_at = "2026-09-08T02:20:00Z"; conclusion = "success" }
)
Test-Case "a new push arrived while the run was in progress -> stale" (Test-VerifyProfileRunSuperseded -Run $runs[0] -AllRuns $runs) "run 1 finished at 00:30 and a new push arrived at 00:10 - the work was thrown away, so this is a stale run"
Test-Case "the run finished before the next push -> not stale" (-not (Test-VerifyProfileRunSuperseded -Run $runs[2] -AllRuns $runs)) "run 3 finished at 01:20 and the next push came only at 02:00; its result was used"
Test-Case "the latest run of a branch is not stale" (-not (Test-VerifyProfileRunSuperseded -Run $runs[3] -AllRuns $runs)) "the newest run of a branch cannot have been superseded"

Write-Case "Run counters and the stale share"
$runStats = Measure-VerifyProfileRuns -Runs (@($runs) + @([pscustomobject]@{ id = 5; name = "pr-gates"; event = "pull_request"; head_branch = "feature/z"; head_sha = "eee"; created_at = "2026-09-08T03:00:00Z"; updated_at = "2026-09-08T03:05:00Z"; conclusion = "cancelled" }))
Test-Case "total runs are counted" ($runStats.Total -eq 5) "expected 5 runs, got $($runStats.Total)"
Test-Case "breakdown by workflow" ([int]$runStats.ByWorkflow['verify'] -eq 4) "the breakdown by workflow must show 4 verify runs"
Test-Case "a cancelled run counts as stale" ($runStats.StaleCount -eq 2) "the stale runs must be cancelled run 5 and superseded run 1, got $($runStats.StaleCount)"

# The audit's own PM triage guessed the wrong workflow for the stale-share
# violation (pr-gates-review.yml, measured at 1.3%) instead of the real one (pr-gates, 89.6%
# of stale runs) - a breakdown per workflow next to the aggregate count is what would have made
# that guess unnecessary.
Test-Case "stale runs are counted per workflow, not only in aggregate" ([int]$runStats.StaleByWorkflow['verify'] -eq 1) "run 1 (stale) belongs to verify - expected 1, got $($runStats.StaleByWorkflow['verify'])"
Test-Case "a workflow without stale runs yields 0, not a missing key" ([int]$runStats.StaleByWorkflow['pr-gates'] -eq 1) "cancelled run 5 belongs to pr-gates - expected 1, got $($runStats.StaleByWorkflow['pr-gates'])"

Write-Case "Job statistics: queue, execution, runner hours"
$jobs = @(
    [pscustomobject]@{ QueueSeconds = 60.0; ExecutionSeconds = 600.0 },
    [pscustomobject]@{ QueueSeconds = 120.0; ExecutionSeconds = 1200.0 },
    [pscustomobject]@{ QueueSeconds = 1800.0; ExecutionSeconds = 1800.0 }
)
$jobStats = Measure-VerifyProfileJobs -Jobs $jobs -PopulationRunCount 30
Test-Case "execution median" ($jobStats.ExecutionMedian -eq 1200.0) "the median of 600/1200/1800 must be 1200"
Test-Case "execution maximum" ($jobStats.ExecutionMax -eq 1800.0) "the maximum was not found"
Test-Case "queue median" ($jobStats.QueueMedian -eq 120.0) "the queue median must be 120"
Test-Case "runner hours scale to the whole population, not the sample" ($jobStats.RunnerHoursEstimate -gt 8) "3 runs of ~20 minutes, scaled to 30 runs, give more than 8 hours - got $($jobStats.RunnerHoursEstimate)"
Test-Case "the sample size is recorded separately from the population" ($jobStats.Sample -eq 3 -and $jobStats.Population -eq 30) "the sample and the population must be stored separately, otherwise the estimate reads as a measurement"

Write-Case "Budgetable stage: not TOTAL, not per-file tests, not the canon probe"
Test-Case "an ordinary gate is budgetable" (Test-VerifyProfileBudgetableStage -Stage "mojibake") "an ordinary stage must be budgetable"
Test-Case "TOTAL is not budgeted on its own" (-not (Test-VerifyProfileBudgetableStage -Stage "TOTAL")) "TOTAL is covered by the execution-median threshold; a separate per-stage budget for it would count it twice"
Test-Case "a per-file test is not budgeted" (-not (Test-VerifyProfileBudgetableStage -Stage "scripts/tests/foo.tests.ps1")) "per-file timings are a breakdown inside infra-tests, not separate stages"
Test-Case "a '*-free' stage is not budgeted" (-not (Test-VerifyProfileBudgetableStage -Stage "somename-free")) "the canon probe is matched by its shape and gets no budget entry"

Write-Case "Stage growth is sorted worst first"
$curStages = Get-VerifyProfileStageMedians -Blocks @([ordered]@{ "slow" = 200.0; "fast" = 10.0; "steady" = 50.0 })
$prevStages = Get-VerifyProfileStageMedians -Blocks @([ordered]@{ "slow" = 100.0; "fast" = 9.0; "steady" = 50.0 })
$growth = @(Get-VerifyProfileStageGrowth -Current $curStages -Previous $prevStages)
Test-Case "the worst growth comes first" ($growth[0].Stage -eq "slow") "the growth list must start with the stage that grew the most, got '$($growth[0].Stage)'"
Test-Case "the delta is computed" ([math]::Round($growth[0].DeltaPercent, 0) -eq 100) "growth from 100 to 200 is +100%"

Write-Case "Threshold violations: the ones named in AC-3 are counted, and only those"
function New-TestReport {
    param($ExecutionMedian, $QueueP90, $StaleShare, $CurrentStages, $PreviousStages, $LogsRead = 1, $ByWorkflow, $StaleByWorkflow)
    $cur = Get-VerifyProfileStageMedians -Blocks @($CurrentStages)
    $prev = Get-VerifyProfileStageMedians -Blocks @($PreviousStages)
    $curByWorkflow = if ($ByWorkflow) { $ByWorkflow } else { [ordered]@{ "verify" = 100 } }
    $curStaleByWorkflow = if ($StaleByWorkflow) { $StaleByWorkflow } else { [ordered]@{ "verify" = 5 } }
    return [pscustomobject]@{
        Repo        = "usov-andrey/anwisa"
        JobName     = "verify"
        WindowStart = [datetime]"2026-09-01T00:00:00Z"
        WindowEnd   = [datetime]"2026-09-08T00:00:00Z"
        PreviousWindowStart = [datetime]"2026-08-25T00:00:00Z"
        Current     = [pscustomobject]@{
            Runs          = [pscustomobject]@{ Total = 100; ByWorkflow = $curByWorkflow; ByEvent = ([ordered]@{ "pull_request" = 100 }); StaleCount = 5; StaleShare = $StaleShare; StaleByWorkflow = $curStaleByWorkflow }
            Jobs          = [pscustomobject]@{ Sample = 10; Population = 100; QueueMedian = 60.0; QueueP90 = $QueueP90; ExecutionMedian = $ExecutionMedian; ExecutionP90 = $ExecutionMedian; ExecutionMax = $ExecutionMedian; RunnerHoursEstimate = 10 }
            StageMedians  = $cur
            StageLogsRead = $LogsRead
        }
        Previous    = [pscustomobject]@{
            Runs          = [pscustomobject]@{ Total = 90; ByWorkflow = ([ordered]@{ "verify" = 90 }); ByEvent = ([ordered]@{ "pull_request" = 90 }); StaleCount = 4; StaleShare = 4.4 }
            Jobs          = [pscustomobject]@{ Sample = 10; Population = 90; QueueMedian = 50.0; QueueP90 = 600.0; ExecutionMedian = 500.0; ExecutionP90 = 600.0; ExecutionMax = 700.0; RunnerHoursEstimate = 8 }
            StageMedians  = $prev
            StageLogsRead = $LogsRead
        }
        StageGrowth = @(Get-VerifyProfileStageGrowth -Current $cur -Previous $prev)
        Violations  = @()
    }
}
$thresholds = [pscustomobject]@{
    ExecutionMedianSeconds  = 600
    QueueP90Seconds         = 1800
    StageGrowthPercent      = 25
    StageGrowthGraceSeconds = 30
    StaleSharePercent       = 10
}

$quiet = New-TestReport -ExecutionMedian 500.0 -QueueP90 600.0 -StaleShare 4.0 `
    -CurrentStages ([ordered]@{ "mojibake" = 17.0; "infra-tests" = 1700.0 }) `
    -PreviousStages ([ordered]@{ "mojibake" = 16.0; "infra-tests" = 1650.0 })
$quietViolations = @(Get-VerifyProfileViolations -Report $quiet -Thresholds $thresholds -BudgetStageIds @("mojibake", "infra-tests"))
Test-Case "a quiet week yields no violations" ($quietViolations.Count -eq 0) "violations were found on quiet data: $($quietViolations -join '; ')"

$loud = New-TestReport -ExecutionMedian 1800.0 -QueueP90 2700.0 -StaleShare 25.0 `
    -CurrentStages ([ordered]@{ "mojibake" = 17.0; "infra-tests" = 3000.0; "new-gate" = 40.0 }) `
    -PreviousStages ([ordered]@{ "mojibake" = 16.0; "infra-tests" = 1700.0 })
$loudViolations = @(Get-VerifyProfileViolations -Report $loud -Thresholds $thresholds -BudgetStageIds @("mojibake", "infra-tests"))
Test-Case "execution median above the threshold -> violation" (($loudViolations -join "`n") -match 'execution-median') "the execution median overrun is missing from the violations"
Test-Case "queue p90 above the threshold -> violation" (($loudViolations -join "`n") -match 'queue-p90') "the queue p90 overrun is missing from the violations"
Test-Case "a grown stage -> violation" (($loudViolations -join "`n") -match 'stage-growth: infra-tests') "the infra-tests growth from 1700 to 3000 is missing from the violations"
Test-Case "a stage without a budget -> violation" (($loudViolations -join "`n") -match 'stage-without-budget: new-gate') "a new stage without a budget entry is missing from the violations"
Test-Case "stale share above the threshold -> violation" (($loudViolations -join "`n") -match 'stale-share') "the stale run share is missing from the violations"

Write-Case "Violations: a percentage without an absolute increase is noise, not a regression"
# required-reading actually runs in 0.07s. 0.04 -> 0.08 is "+100%" at the cost of four
# hundredths of a second; without an absolute-seconds grace, the weekly report would open an
# issue about this every week.
$noisy = New-TestReport -ExecutionMedian 500.0 -QueueP90 600.0 -StaleShare 4.0 `
    -CurrentStages ([ordered]@{ "required-reading" = 0.08; "infra-tests" = 1700.0 }) `
    -PreviousStages ([ordered]@{ "required-reading" = 0.04; "infra-tests" = 1700.0 })
$noisyViolations = @(Get-VerifyProfileViolations -Report $noisy -Thresholds $thresholds -BudgetStageIds @("required-reading", "infra-tests"))
Test-Case "doubling a tiny stage is not a violation" ($noisyViolations.Count -eq 0) "0.04 seconds of noise was counted as a violation: $($noisyViolations -join '; ')"

Write-Case "Violations: per-file test timings are not counted one by one"
# Otherwise one infra-tests slowdown gets reported ~100 times in a row, and the violations
# list stops being read - exactly the fate this mechanism is meant to avoid.
$perFile = New-TestReport -ExecutionMedian 500.0 -QueueP90 600.0 -StaleShare 4.0 `
    -CurrentStages ([ordered]@{ "scripts/tests/a.tests.ps1" = 200.0; "scripts/tests/b.tests.ps1" = 200.0; "infra-tests" = 1700.0 }) `
    -PreviousStages ([ordered]@{ "scripts/tests/a.tests.ps1" = 50.0; "scripts/tests/b.tests.ps1" = 50.0; "infra-tests" = 1700.0 })
$perFileViolations = @(Get-VerifyProfileViolations -Report $perFile -Thresholds $thresholds -BudgetStageIds @("infra-tests"))
Test-Case "per-file growth does not reach the violations" ($perFileViolations.Count -eq 0) "per-file timings were counted as separate violations: $($perFileViolations -join '; ')"

Write-Case "Violations: a gate from a single branch is not declared a 'stage without a budget'"
# Logs come from PR-branch runs (verify.yml only runs on pull_request), so a gate someone
# is adding right now shows up in exactly one log from the sample.
$branchLocal = New-TestReport -ExecutionMedian 500.0 -QueueP90 600.0 -StaleShare 4.0 -LogsRead 6 `
    -CurrentStages ([ordered]@{ "infra-tests" = 1700.0 }) `
    -PreviousStages ([ordered]@{ "infra-tests" = 1700.0 })
$branchLocal.Current.StageMedians["branch-only-gate"] = [pscustomobject]@{ Stage = "branch-only-gate"; Median = 5.0; Samples = 1 }
$branchViolations = @(Get-VerifyProfileViolations -Report $branchLocal -Thresholds $thresholds -BudgetStageIds @("infra-tests"))
Test-Case "a stage from one log out of six is not a violation" ($branchViolations.Count -eq 0) "a gate from a single PR branch was declared missing from the budget: $($branchViolations -join '; ')"

Write-Case "The owner digest line matches AC-5 word for word"
$digest = Format-VerifyProfileDigestLine -Report $loud -OpenViolations 3
Test-Case "the line starts with 'verify: PR median'" ($digest -match '^verify: PR median ') "the digest line wording drifted from AC-5: $digest"
Test-Case "the line names the delta against last week" ($digest -match 'vs last week') "the digest line has no comparison with last week: $digest"
Test-Case "the line names the queue p90" ($digest -match 'queue p90 ') "the digest line has no queue p90: $digest"
Test-Case "the line names the number of open violations" ($digest -match 'open violations 3$') "the digest line has no number of open violations: $digest"

Write-Case "Issue body: numbers, reproduction and the closing rule"
$loud.Violations = @(Get-VerifyProfileViolations -Report $loud -Thresholds $thresholds -BudgetStageIds @("mojibake", "infra-tests"))
$body = Format-VerifyProfileIssueBody -Reports @($loud) -Command "./scripts/verify-profile.ps1 -Repo usov-andrey/anwisa"
Test-Case "the body has a repository section" ($body -match '## usov-andrey/anwisa') "the issue body has no repository section"
Test-Case "the body has a metrics table" ($body -match 'execution, median') "the issue body has no metrics table"
Test-Case "the body has the top stages by growth" ($body -match 'Top stages by week-over-week growth') "the issue body has no top stages by growth"
Test-Case "the body has the reproduction command" ($body -match [regex]::Escape('./scripts/verify-profile.ps1')) "the issue body has no command that reproduces the report locally"
Test-Case "the body has the violations list" ($body -match 'execution-median') "the issue body has no violations list"
Test-Case "the body says how a violation is closed" ($body -match 'verify-budget\.md') "the issue body lacks the AC-3 rule: a violation is closed by a PR or a justified budget revision"
$bodyWithMissing = Format-VerifyProfileIssueBody -Reports @($loud) -Command "./scripts/verify-profile.ps1" -Unavailable @([pscustomobject]@{ Repo = 'owner-login/other'; Error = 'HTTP 404' })
Test-Case "the issue body is English tracker text, also with an unreadable repository" ($bodyWithMissing -match '## Repositories that could not be read' -and $bodyWithMissing -notmatch '[\u0400-\u04FF]') "the weekly issue body still carries Russian text: $bodyWithMissing"

Write-Case "Weekly issue title: English only, matched exactly per week"
Test-Case "the title is written in English" ((Get-VerifyProfileIssueTitle -Week 44) -ceq 'Verify profile · week 44') "unexpected title: $(Get-VerifyProfileIssueTitle -Week 44)"
Test-Case "the English title of the same week is recognised" (Test-VerifyProfileIssueTitle -Title 'Verify profile · week 44' -Week 44) "the English weekly title was not recognised as this week's issue"
Test-Case "another week's title is not this week's issue" (-not (Test-VerifyProfileIssueTitle -Title 'Verify profile · week 43' -Week 44) -and -not (Test-VerifyProfileIssueTitle -Title 'Verify profile · week 4' -Week 44)) "a different week's issue was taken for this week's"
Test-Case "an unrelated title is not recognised" (-not (Test-VerifyProfileIssueTitle -Title 'Something else' -Week 44)) "an unrelated issue title matched the weekly profile title"

Write-Case "A report without [timing] lines honestly says 'no data' (a repository whose verify prints no stage timing)"
$noStages = New-TestReport -ExecutionMedian 200.0 -QueueP90 600.0 -StaleShare 4.0 `
    -CurrentStages ([ordered]@{}) -PreviousStages ([ordered]@{})
$noStagesSection = Format-VerifyProfileRepoSection -Report $noStages
Test-Case "the section is built even without a stage breakdown" ($noStagesSection -match 'usov-andrey/anwisa') "the report failed or came out empty where there are simply no stages"
Test-Case "the missing data is named explicitly" ($noStagesSection -match 'unavailable') "missing [timing] lines are not named explicitly - silence reads as 'stages did not grow'"

Write-Case "The 'Runs by workflow' section names which workflow produces stale runs"
# The audit behind the stale-share revision named pr-gates-review.yml as the first suspect for the
# stale-share violation; the real culprit, measured against live data, was pr-gates
# (163/182 stale runs). A per-workflow stale column in the same table the reader already
# looks at means the next audit does not have to repeat that manual investigation.
$wfBreakdown = New-TestReport -ExecutionMedian 200.0 -QueueP90 600.0 -StaleShare 20.0 `
    -CurrentStages ([ordered]@{ "infra-tests" = 1700.0 }) -PreviousStages ([ordered]@{ "infra-tests" = 1700.0 }) `
    -ByWorkflow ([ordered]@{ "pr-gates" = 80; "pr-gates-review" = 20 }) `
    -StaleByWorkflow ([ordered]@{ "pr-gates" = 18; "pr-gates-review" = 2 })
$wfSection = Format-VerifyProfileRepoSection -Report $wfBreakdown
Test-Case "the workflow table has the pr-gates stale counter" ($wfSection -match '\| pr-gates \| 80 \| 0 \| 18 \| 22\.5% \|') "the section does not show 18 stale out of 80 for pr-gates: $wfSection"
Test-Case "the workflow table has the pr-gates-review stale counter" ($wfSection -match '\| pr-gates-review \| 20 \| 0 \| 2 \| 10% \|') "the section does not show 2 stale out of 20 for pr-gates-review: $wfSection"

Write-Case "The top stages by growth (AC-2) do not drown in per-file tests"
# Many per-file scripts/tests/* rows grow faster in percentage terms than the one budgetable
# stage, infra-tests - but infra-tests is the one that actually breaches the threshold, and the
# table must show it, not five rows measured in hundredths of a second.
$noisyTable = New-TestReport -ExecutionMedian 200.0 -QueueP90 600.0 -StaleShare 4.0 `
    -CurrentStages ([ordered]@{
        "scripts/tests/a.tests.ps1" = 0.30
        "scripts/tests/b.tests.ps1" = 0.28
        "scripts/tests/c.tests.ps1" = 0.26
        "scripts/tests/d.tests.ps1" = 0.24
        "scripts/tests/e.tests.ps1" = 0.22
        "infra-tests"               = 1700.0
    }) `
    -PreviousStages ([ordered]@{
        "scripts/tests/a.tests.ps1" = 0.02
        "scripts/tests/b.tests.ps1" = 0.02
        "scripts/tests/c.tests.ps1" = 0.02
        "scripts/tests/d.tests.ps1" = 0.02
        "scripts/tests/e.tests.ps1" = 0.02
        "infra-tests"               = 900.0
    })
$noisyTableSection = Format-VerifyProfileRepoSection -Report $noisyTable
Test-Case "the stage that really breaches the threshold makes the top 5" ($noisyTableSection -match '`infra-tests`') "infra-tests grew from 900 to 1700 (+88%) but is missing from the top stages by growth"
Test-Case "per-file timings do not make the top 5" ($noisyTableSection -notmatch 'scripts/tests/') "scripts/tests/* rows are a breakdown inside infra-tests and must not take up places in the top stages"

# Structural canaries below: the driver and the weekly workflow are not executed here (both
# talk to the Actions API, and the workflow needs a runner). The same pattern
# scripts/tests/verify-speed.tests.ps1's own header explains - pin that the wiring exists,
# behaviourally test the pure parts above.
Write-Case "scripts/verify-profile.ps1: exists and does what AC-1/AC-2 ask"
$driverPath = Join-Path $script:RepoRoot "scripts\verify-profile.ps1"
Test-Case "the file exists" (Test-Path -LiteralPath $driverPath) "scripts/verify-profile.ps1 is missing - there is no mechanism"
$driverText = [System.IO.File]::ReadAllText($driverPath, [System.Text.Encoding]::UTF8)
$driverCode = (($driverText -split "`r`n|`n") | Where-Object { $_.TrimStart() -notmatch '^#' }) -join "`n"
Test-Case "dot-sources both libraries" ($driverCode -match 'lib[\\/]verify-profile\.ps1' -and $driverCode -match 'lib[\\/]verify-profile-report\.ps1') "the driver does not dot-source the profile libraries"
Test-Case "reads runs through the Actions API" ($driverCode -match 'actions/runs') "the driver does not call /actions/runs - there is nowhere to get runs from"
Test-Case "reads the run's jobs" ($driverCode -match 'actions/runs/\$\(\$Run\.id\)/jobs|actions/runs/.*?/jobs') "the driver does not read the run's jobs - there is nowhere to get queue and execution times from"
Test-Case "reads job logs for the stages" ($driverCode -match 'actions/jobs/.*?/logs') "the driver does not read job logs - there is nowhere to get [timing] lines from"
Test-Case "can open an issue" ($driverCode -match '\$OpenIssue') "the driver has no -OpenIssue mode - the weekly workflow cannot open an issue"
Test-Case "the default threshold (for any second repository) is stricter than anwisa's (AC-3)" ($driverCode -match 'DefaultExecutionMedianThreshold\s*=\s*300') "the default threshold must be 5 minutes - an unlisted repository must not get the supplier's looser threshold"
Test-Case "the issue is opened through the approval helper with labels type:process/area:tooling" ($driverCode -match 'New-IntakeIssue' -and $driverCode -match 'type:process' -and $driverCode -match 'area:tooling') "the issue is not opened through New-IntakeIssue or lacks the type:process/area:tooling labels - it will not reach PM approval"
Test-Case "found-by:audit is added when there are violations (AC-3)" ($driverCode -match 'found-by:audit') "an issue with violations is not labelled found-by:audit"
Test-Case "a rerun in the same week does not create a duplicate" ($driverCode -match 'Find-VerifyProfileIssue') "there is no check for this week's existing issue - a Monday rerun would create a duplicate"
Test-Case "-Repo goes through Get-VerifyProfileRepoSlugs" ($driverCode -match 'Get-VerifyProfileRepoSlugs') "the driver does not split -Repo on commas - the workflow's bash step would again get one merged slug"
Test-Case "the job log is re-read with --allow-escape-sequences when gh refuses (a recurrence, run 36174692681)" ($driverCode -match '--allow-escape-sequences') "the driver does not retry gh api .../logs with --allow-escape-sequences - newer gh refuses to print a log with ANSI codes, and exit 2 comes back"
Test-Case "failing to read one job's log must not bring down the whole repository report" ($driverCode -match 'WARN.*log of job') "one unreadable job log fails the whole window instead of a WARN - one bad log must not cost the whole repository report"

Write-Case ".github/workflows/verify-profile-weekly.yml: schedule, runner, timeout"
$wfPath = Join-Path $script:RepoRoot ".github\workflows\verify-profile-weekly.yml"
Test-Case "the workflow exists" (Test-Path -LiteralPath $wfPath) "there is no .github/workflows/verify-profile-weekly.yml - the mechanism does not run on its own"
$wfText = [System.IO.File]::ReadAllText($wfPath, [System.Text.Encoding]::UTF8)
Test-Case "runs on a Monday schedule" ($wfText -match 'cron:\s*["''][^"'']*\*\s*1["'']') "there is no Monday cron - AC-2 asks for a weekly Monday run"
Test-Case "dedicated self-hosted verify-main lane" ($wfText -match "runs-on:[^\r\n]* \|\| 'verify-main' ") "the scheduled profile must use verify-main, leaving the verify lane for PR checks"
Test-Case "timeout-minutes is set" ($wfText -match 'timeout-minutes:') "there is no timeout-minutes - a hung run would hold the runner for a long time"
# This repository accepts no automatically filed issues (ADR-014): the report goes to the job summary.
$wfCode = (($wfText -split "`r`n|`n") | Where-Object { $_.TrimStart() -notmatch '^#' }) -join "`n"
Test-Case "writes the report to the job summary and opens no issue" ($wfCode -match '-OutFile "\$GITHUB_STEP_SUMMARY"' -and $wfCode -notmatch '-OpenIssue|-IssueRepo|issues:\s*write') "the workflow still opens an issue, or the report does not reach the job summary"
# The second repository comes from the repository variable, so the workflow names
# no private repository; both still go into one -Repo list.
Test-Case "profiles this repository plus VERIFY_PROFILE_EXTRA_REPOS in one -Repo list" ($wfText -match '-Repo \$\{\{ github\.repository \}\}\$\{\{ vars\.VERIFY_PROFILE_EXTRA_REPOS && format\(\x27,\{0\}\x27, vars\.VERIFY_PROFILE_EXTRA_REPOS\) \|\| \x27\x27 \}\}') "workflow does not profile this repository together with the repositories of VERIFY_PROFILE_EXTRA_REPOS"

Write-Case "Get-VerifyProfileRepoSlugs: -Repo as one comma-joined string from a bash step"
# The seam AC-1 asks for directly: a bash `run:` step (verify-profile-weekly.yml) hands pwsh
# ONE comma-joined string, not a two-element array - `[string[]]$Repo` never sees a comma as
# an array separator unless PowerShell's own parser splits it, which only happens from
# interactive PowerShell.
Test-Case "one comma-joined string -> two slugs" (
    @(Compare-Object (Get-VerifyProfileRepoSlugs -Repo @("owner/repo-a,owner/repo-b")) `
        @("owner/repo-a", "owner/repo-b")).Count -eq 0
) "one string 'a,b' must yield exactly two slugs - this is what breaks when bash passes -Repo as a single argument"
Test-Case "an already real array (interactive PowerShell) is not split again" (
    @(Compare-Object (Get-VerifyProfileRepoSlugs -Repo @("owner/repo-a", "owner/repo-b")) `
        @("owner/repo-a", "owner/repo-b")).Count -eq 0
) "a ready two-element array must not turn into anything else - split/trim is idempotent, there is no second comma"
Test-Case "spaces around the comma are trimmed" (
    @(Compare-Object (Get-VerifyProfileRepoSlugs -Repo @("a, b")) @("a", "b")).Count -eq 0
) "'a, b' must yield 'a' and 'b' without a space, not 'a' and ' b'"
Test-Case "empty elements from a doubled/dangling comma are dropped" (
    @(Compare-Object (Get-VerifyProfileRepoSlugs -Repo @("a,,b")) @("a", "b")).Count -eq 0
) "'a,,b' must yield exactly 'a' and 'b', with no empty string between them"
Test-Case "a trailing comma does not yield an empty slug" (
    @(Compare-Object (Get-VerifyProfileRepoSlugs -Repo @("a,")) @("a")).Count -eq 0
) "'a,' must yield one slug 'a', not 'a' and an empty string"
Test-Case "empty -Repo -> empty list" ((Get-VerifyProfileRepoSlugs -Repo @()).Count -eq 0) "an empty -Repo must return an empty list, not throw"

Write-Case "A window with exactly one run does not fail on IEnumerable parameter binding"
# Reproduces the exact seam a review found: Get-VerifyProfileRuns used to `return
# $runs` bare, and PowerShell unrolls a one-element array onto the pipeline the same way it
# would unroll any other collection - a caller that captures the result with a plain `=`
# assignment (scripts/verify-profile.ps1's own `$runs = Get-VerifyProfileRuns ...`) then holds
# the single [pscustomobject] itself, not an array. Measure-VerifyProfileRuns's own -Runs
# parameter is typed [System.Collections.IEnumerable], which PSCustomObject does not implement,
# so parameter binding threw before the function body ever ran. Two or more runs never hit this,
# because PowerShell only collapses a SINGLE emitted object - which is exactly why a quiet week
# (or a brand-new target project) is the only case that ever surfaces it.
#
# scripts/verify-profile.ps1 is dot-source-safe (its own trailing `if ($MyInvocation.
# InvocationName -ne '.')` guard), so it is sourced here directly rather than re-implementing
# Get-VerifyProfileRuns's HTTP-shaped plumbing - Invoke-Gh is then redefined AFTER that source,
# shadowing scripts/lib/gh.ps1's real implementation for the rest of this file, the same
# function-lookup-is-dynamic seam `Mock Invoke-Gh` relies on elsewhere in this suite (this file's
# own harness has no Pester, hence a plain function override instead of `Mock`).
. (Join-Path $script:RepoRoot "scripts\verify-profile.ps1")
function Invoke-Gh {
    param([string]$GhExe, [string[]]$GhArgs)
    $oneRunJson = '{"id":1,"name":"verify","event":"push","status":"completed","conclusion":"success","created_at":"2026-09-08T00:00:00Z","updated_at":"2026-09-08T00:05:00Z","head_branch":"main","head_sha":"aaa"}'
    return [pscustomobject]@{ ExitCode = 0; Output = $oneRunJson; StdErr = "" }
}
$oneRun = Get-VerifyProfileRuns -RepoSlug "owner/repo" -From ([datetime]"2026-09-01T00:00:00Z") -To ([datetime]"2026-09-08T00:00:00Z")
Test-Case "one run in the window -> Runs.Count = 1" (@($oneRun).Count -eq 1) "expected one run, got $(@($oneRun).Count)"
$oneRunStats = Measure-VerifyProfileRuns -Runs $oneRun
Test-Case "Measure-VerifyProfileRuns accepts a single run without unrolling it to a scalar" ($oneRunStats.Total -eq 1) "Total must be 1, got $($oneRunStats.Total)"

Write-Case "driver reports real job queue time and reads the supplier execution ceiling from the budget"
# Substitute only the gh transport. The scheduled command's own entry function reads
# fabricated runs/jobs, computes both windows and writes its normal Markdown report.
$script:ProfileExecutionSeconds = 600
$script:ProfileQueueSeconds = 120
$script:ProfileJobHasCreatedAt = $true
$script:ProfileMainJobName = $null
function Invoke-Gh {
    param([string]$GhExe, [string[]]$GhArgs)
    $endpoint = $GhArgs[1]
    if ($endpoint -match '/actions/runs/\d+/jobs\?') {
        $created = if ($endpoint -match '/runs/7/jobs') { [datetime]'2026-01-08T02:00:00Z' } else { [datetime]'2026-01-01T02:00:00Z' }
        $started = $created.AddSeconds($script:ProfileQueueSeconds)
        $job = [ordered]@{
            id = 17; name = ($script:ProfileMainJobName ?? 'verify'); conclusion = 'success'
            started_at = $started.ToString('o', [cultureinfo]::InvariantCulture)
            completed_at = $started.AddSeconds($script:ProfileExecutionSeconds).ToString('o', [cultureinfo]::InvariantCulture)
        }
        if ($script:ProfileJobHasCreatedAt) { $job.created_at = $created.ToString('o', [cultureinfo]::InvariantCulture) }
        # gh --jq can only return fields the driver actually requested.
        if ($GhArgs[-1] -notmatch '\bcreated_at\b') { $job.Remove('created_at') }
        $output = $job | ConvertTo-Json -Compress
        if ($null -ne $script:ProfileMainJobName) {
            $finished = $started.AddSeconds($script:ProfileExecutionSeconds)
            $verdict = @{
                id = 18; name = 'verify'; conclusion = 'success'
                created_at = $finished.ToString('o')
                started_at = $finished.AddSeconds(2).ToString('o')
                completed_at = $finished.AddSeconds(15).ToString('o')
            }
            $output = ($verdict | ConvertTo-Json -Compress) + "`n" + $output
        }
    }
    elseif ($endpoint -match '/actions/jobs/17/logs$') {
        $output = "[timing] stage=infra-tests seconds=450`n[timing] stage=TOTAL seconds=600"
    }
    elseif ($endpoint -match '/actions/jobs/18/logs$') { $output = 'Main lane and all template shards passed.' }
    elseif ($endpoint -match '/actions/runs\?') {
        $date = if ($endpoint -match 'created=2026-01-08') { '2026-01-08' } else { '2026-01-01' }
        $output = [ordered]@{
            id = $(if ($date -eq '2026-01-08') { 7 } else { 8 }); name = 'verify'; event = 'pull_request'; status = 'completed'
            conclusion = 'success'; created_at = "${date}T00:00:00Z"
            updated_at = "${date}T03:00:00Z"; head_branch = 'feature/made-up'; head_sha = 'abc'
        } | ConvertTo-Json -Compress
    }
    else { throw "unexpected profile API call: $endpoint" }
    return [pscustomobject]@{ ExitCode = 0; Output = $output; StdErr = '' }
}
New-Item -ItemType Directory -Force -Path $script:LockRoot | Out-Null
$reportPath = Join-Path $script:LockRoot 'made-up-profile.md'
& {
    $root = Join-Path $script:LockRoot 'profile-budget-fixture'
    $budgetDirectory = New-Item -ItemType Directory -Path (Join-Path $root 'scripts') -Force
    Set-Content -LiteralPath (Join-Path $budgetDirectory.FullName 'verify-budget.md') -Value @'
verify_budget_total_seconds=500
verify_budget_multiplier=3
verify_budget_stage_multiplier=2
verify_budget_stage_grace_seconds=30
verify_profile_supplier_execution_median_seconds=420
stage=infra-tests seconds=400
'@
    $supplier = Get-AnwisaSupplierRepo
    $ghExe = (Get-Command gh -CommandType Application | Select-Object -First 1).Source
    foreach ($case in @(
        @{ Name = 'below'; Repo = $supplier; Execution = 419; Queue = 1799; Violations = @() },
        @{ Name = 'equal'; Repo = $supplier; Execution = 420; Queue = 1800; Violations = @() },
        @{ Name = 'above'; Repo = $supplier; Execution = 421; Queue = 1801; Violations = @('execution-median', 'queue-p90') },
        @{ Name = 'other repository'; Repo = 'owner/made-up'; Execution = 301; Queue = 1799; Violations = @('execution-median') }
    )) {
        $script:ProfileExecutionSeconds = $case.Execution
        $script:ProfileQueueSeconds = $case.Queue
        $exit = Invoke-VerifyProfileMain -Repo @($case.Repo) -GhPath $ghExe `
            -Now ([datetime]'2026-01-15T00:00:00Z') -JobName verify -JobSample 1 -PreviousJobSample 1 -StageLogSample 0 -OutFile $reportPath
        $rendered = [IO.File]::ReadAllText($reportPath)
        Test-Case "$($case.Name): normal driver succeeds" ($exit -eq 0) "exit=$exit"
        Test-Case "$($case.Name): correct violation count" ($rendered -match "Total threshold violations: \*\*$($case.Violations.Count)\*\*") $rendered
        foreach ($metric in @('execution-median', 'queue-p90')) {
            Test-Case "$($case.Name): $metric boundary" (($rendered -match "- ${metric}:") -eq ($case.Violations -contains $metric)) $rendered
        }
    }
}
$script:ProfileJobHasCreatedAt = $false
$incomplete = Get-VerifyProfileJobTiming -RepoSlug 'owner/made-up' -Run ([pscustomobject]@{ id = 7; created_at = '2026-01-08T00:00:00Z' }) -JobName verify
Test-Case "missing job creation time is unknown, never an original-run queue estimate" ($null -eq $incomplete) "timing=$incomplete"

Write-Case "the weekly profile reads timings and stage logs from the job that ran tests"
$verifyWorkflow = Get-Content -LiteralPath (Join-Path $script:RepoRoot '.github/workflows/verify.yml') -Raw
$mainJobName = [regex]::Match($verifyWorkflow, '(?m)^  verify-main:\r?\n(?:    [^\r\n]*\r?\n)*?    name: ([^\r\n]+)').Groups[1].Value
$script:ProfileJobHasCreatedAt = $true
$script:ProfileQueueSeconds = 120
$script:ProfileExecutionSeconds = 600
foreach ($case in @(
    @{ Label = 'a split run uses the main job'; MainJobName = $mainJobName },
    @{ Label = 'a single-job run keeps verify'; MainJobName = $null }
)) {
    $script:ProfileMainJobName = $case.MainJobName
    $window = Get-VerifyProfileWindow -RepoSlug 'owner/made-up' -From ([datetime]'2026-01-08T00:00:00Z') `
        -To ([datetime]'2026-01-15T00:00:00Z') -JobName verify -JobSample 1 -StageLogSample 1
    $stage = $window.StageMedians['infra-tests'].Median
    Test-Case $case.Label ($window.Jobs.QueueMedian -eq 120 -and $window.Jobs.ExecutionMedian -eq 600 -and $stage -eq 450) `
        "queue=$($window.Jobs.QueueMedian) execution=$($window.Jobs.ExecutionMedian) infra-tests=$stage"
}

Write-Case "-OpenIssue refuses the supplier before the profile and any GitHub call"
# ADR-014: nothing automated opens an issue in the supplier repository, in any spelling of it.
# Last in this file: the transport below replaces the profile fixture above.
$script:ProfileGhCalls = 0
function Invoke-Gh {
    param([string]$GhExe, [string[]]$GhArgs)
    $script:ProfileGhCalls++
    throw "unexpected gh call: $($GhArgs -join ' ')"
}
$ghExe = (Get-Command gh -CommandType Application | Select-Object -First 1).Source
$refusedOutput = Invoke-VerifyProfileMain -Repo @('owner/made-up') -GhPath $ghExe -Now ([datetime]'2026-01-15T00:00:00Z') `
    -JobName verify -JobSample 1 -PreviousJobSample 1 -StageLogSample 0 -OpenIssue `
    -IssueRepo ("https://github.com/" + (Get-AnwisaSupplierRepo).ToUpperInvariant() + ".git") 6>&1
$refusedText = @($refusedOutput) -join "`n"
Test-Case "-OpenIssue for the supplier exits 2 with no GitHub call and no profile" (@($refusedOutput)[-1] -eq 2 -and $script:ProfileGhCalls -eq 0 -and $refusedText -match '-OpenIssue refused - .*accepts no automatically filed issues.*\(ADR-014\)' -and $refusedText -notmatch 'Total threshold violations') $refusedText

Complete-Tests
