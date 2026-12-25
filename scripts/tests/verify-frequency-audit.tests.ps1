# Regressions for the history-backed per-check frequency audit.
. "$PSScriptRoot\_harness.ps1"
. (Join-Path $script:RepoRoot 'scripts\lib\verify-frequency-audit.ps1')

Write-Case 'Timings come from the last complete block; a nested verify does not enter the measurement'
$lines = @(
    '2026-09-01T00:00:01Z [timing] stage=lint seconds=90',
    '2026-09-01T00:00:02Z [timing] stage=TOTAL seconds=100',
    'ordinary output',
    '2026-09-02T00:00:01Z [timing] stage=lint seconds=2.5',
    '2026-09-02T00:00:02Z [timing] stage=TOTAL seconds=4'
)
$block = Get-VerifyFrequencyTimingBlock -LogLines $lines
Test-Case 'outer block overwrites nested block' ($block['lint'] -eq 2.5 -and $block['TOTAL'] -eq 4) 'timing block did not select the last contiguous TOTAL block'
Test-Case 'no TOTAL means no fabricated timing' ((Get-VerifyFrequencyTimingBlock -LogLines @('[timing] stage=lint seconds=1')).Count -eq 0) 'partial block was accepted as a complete run'
$journalTimings = Get-VerifyFrequencyJournalTimingBlock -Lines @('| `infra-tests` | 647.43 |', '| `scripts/tests/sample.tests.ps1` | 2.50 |', '| **Total** | 649.93 |')
Test-Case 'local journal rows parse their rendered single-backtick names' ($journalTimings.Count -eq 2 -and $journalTimings['infra-tests'] -eq 647.43 -and $journalTimings['scripts/tests/sample.tests.ps1'] -eq 2.5) 'journal table syntax did not yield measured timing rows'

Write-Case 'The mean keeps the number of real samples for each check'
$means = Get-VerifyFrequencyMeans -Blocks @(@{ alpha = 2.0; TOTAL = 3.0 }, @{ alpha = 4.0; TOTAL = 5.0 })
Test-Case 'mean and N' ($means['alpha'].Mean -eq 3 -and $means['alpha'].Samples -eq 2) 'two measurements must average to 3 seconds with N=2'
Test-Case 'TOTAL is counted separately' ($means['TOTAL'].Mean -eq 4 -and $means['TOTAL'].Samples -eq 2) 'whole-run total must remain its own row'

Write-Case 'Every red run is counted; the sample limits only the timings'
$runs = @(
    [pscustomobject]@{ id = 'old-1'; created_at = '2026-08-01'; conclusion = 'failure' },
    [pscustomobject]@{ id = 'old-2'; created_at = '2026-08-02'; conclusion = 'failure' },
    [pscustomobject]@{ id = 'old-3'; created_at = '2026-08-03'; conclusion = 'failure' },
    [pscustomobject]@{ id = 'old-4'; created_at = '2026-08-04'; conclusion = 'failure' },
    [pscustomobject]@{ id = 'old-5'; created_at = '2026-08-05'; conclusion = 'failure' },
    [pscustomobject]@{ id = 'old-6'; created_at = '2026-08-06'; conclusion = 'failure' },
    [pscustomobject]@{ id = 'success-1'; created_at = '2026-08-07'; conclusion = 'success' },
    [pscustomobject]@{ id = 'success-2'; created_at = '2026-08-08'; conclusion = 'success' }
)
$selection = Get-VerifyFrequencyRunSelection -Runs $runs -TimingSample 2
$failureIds = @($selection.Runs | Where-Object { $_.conclusion -eq 'failure' } | ForEach-Object id)
Test-Case 'six historical failures remain selected beyond a two-run timing sample' ($failureIds.Count -eq 6 -and $selection.TimingIds.Count -eq 2 -and @($selection.Runs).Count -eq 8) 'failure history was truncated to the timing sample'

Write-Case 'Red checks are extracted from the infra test set result'
$failed = Get-VerifyFrequencyRedNames -LogLines @(
    '  - next-tasks.tests.ps1',
    '  - next-tasks.tests.ps1',
    '  - verify-profile.tests.ps1'
)
Test-Case 'duplicates collapse within one run' ($failed.Count -eq 2 -and $failed -contains 'next-tasks.tests.ps1') 'failed test names were not unique within one run'
$counts = @{}
$countedRuns = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
foreach ($run in $selection.Runs | Where-Object { $_.conclusion -eq 'failure' }) {
    Add-VerifyFrequencyRedCounts -Counts $counts -RunIds $countedRuns -RunId ([string]$run.id) -Names @('next-tasks.tests.ps1', 'next-tasks.tests.ps1')
}
Test-Case 'one check red in six historical runs counts six times' ($counts['next-tasks.tests.ps1'] -eq 6 -and $countedRuns.Count -eq 6) 'per-check red counts did not include every historical failed run or counted duplicates within a run'

Write-Case 'The report distinguishes PR CI, local and Linux full, keeping n/a without a sample'
$report = [pscustomobject]@{
    From = [datetime]'2026-06-25T00:00:00Z'; To = [datetime]'2026-09-23T00:00:00Z'
    CI = [ordered]@{ alpha = [pscustomobject]@{ Mean = 2.0; Samples = 3 }; TOTAL = [pscustomobject]@{ Mean = 4.0; Samples = 3 } }
    PrGates = [ordered]@{}; PrGateTotal = 0.0; PrGateRunCount = 0
    WindowsFull = [ordered]@{ alpha = [pscustomobject]@{ Mean = 3.0; Samples = 1 }; TOTAL = [pscustomobject]@{ Mean = 5.0; Samples = 1 } }
    Full = [ordered]@{}
    Red = @{}; Fixes = @{}; CILogCount = 3; LocalLogCount = 1; FullLogCount = 0; RedRuns = 0; RedEvents = 0; RealFixes = 0
    RedRunTotals = @{ CI = 0; PRGates = 0; Full = 0 }; RedRunsInspected = 0; LocalUnclassifiedFailCount = 0
    CiRunSample = 10; FullRunSample = 3; FixAttributionLimit = 5
}
$formatted = Format-VerifyFrequencyAuditReport -Report $report -AuditSeconds 0.25
Test-Case 'all requested run sources are labeled' ($formatted -match 'PR verify CI: mean' -and $formatted -match 'PR gates CI: mean' -and $formatted -match 'Local full verify' -and $formatted -match 'Full verify on Linux') 'report conflated the CI and local full verify measurements'
Test-Case 'missing full-run sample remains unavailable' ($formatted -match '\| `alpha` \| 2[,.]00 s \| 3 \| 50[,.]0% \| n/a \| 0 \| n/a \| 3[,.]00 s \| 1 \| 60[,.]0% \| n/a \| 0 \| n/a \| 0 \| 0 \|') 'missing full-run data was not rendered explicitly as n/a'
Test-Case 'red-event heading promises the complete 90-day count' ($formatted -match 'Red events in 90 days' -and $formatted -notmatch 'red events in the sample') 'report still labels complete red counts as a sample'
Test-Case 'the posted report is English tracker text' ($formatted -match '^## Verify: per-check cost and catches' -and $formatted -notmatch '[\u0400-\u04FF]') 'the posted report still carries Russian text'

Write-Case 'Proposals are ranked by the local and Linux full verify'
$costReport = [pscustomobject]@{
    From = [datetime]'2026-06-25T00:00:00Z'; To = [datetime]'2026-09-23T00:00:00Z'
    WindowsFull = [ordered]@{ local_only = [pscustomobject]@{ Mean = 80.0 }; shared = [pscustomobject]@{ Mean = 20.0 } }
    Full = [ordered]@{ linux_only = [pscustomobject]@{ Mean = 70.0 }; shared = [pscustomobject]@{ Mean = 30.0 } }
    CI = [ordered]@{ ci_only = [pscustomobject]@{ Mean = 999.0 }; TOTAL = [pscustomobject]@{ Mean = 1000.0 } }
    PrGates = [ordered]@{}; PrGateRunCount = 0; PrGateTotal = 0.0
    CheckNames = @('local_only', 'linux_only', 'shared', 'ci_only')
    Red = @{}; Fixes = @{}; CILogCount = 0; LocalLogCount = 1; FullLogCount = 1
    RedRuns = 0; RedEvents = 0; RedRunTotals = @{ CI = 0; PRGates = 0; Full = 0 }
    LocalUnclassifiedFailCount = 0; RealFixes = 0; FixAttributionLimit = 5
    CiRunSample = 10; FullRunSample = 3
}
$ranked = @(Get-VerifyFrequencyFullCostRank -Report $costReport)
$costFormatted = Format-VerifyFrequencyAuditReport -Report $costReport -AuditSeconds 0.25
Test-Case 'Windows-only and Linux-only costs rank while CI-only checks do not' ($ranked.Count -eq 3 -and $ranked[0].Name -eq 'local_only' -and $ranked[1].Name -eq 'linux_only' -and $ranked.Name -notcontains 'ci_only') 'rank used PR costs or omitted one of the full-verify sources'
Test-Case 'frequency rationale names both full-verify measurements' ($costFormatted -match 'full Windows verify = 80[,.]00 s, full Linux verify = n/a' -and $costFormatted -match 'full Windows verify = n/a, full Linux verify = 70[,.]00 s') 'recommendation rationale omitted measured Windows or Linux full cost'

Write-Case 'Local verify journal comments are recognised in the English form'
$enJournal = "### Full local ``verify.ps1`` timings`n`nResult: **FAIL**`n| ``infra-tests`` | 10.00 |"
$enKind = Get-VerifyFrequencyJournalCommentKind -Body $enJournal
Test-Case 'English journal heading and FAIL result are recognised' ($enKind.IsTimingJournal -and $enKind.IsFailed) 'English journal comment was skipped or its FAIL result missed'
$enPass = Get-VerifyFrequencyJournalCommentKind -Body ($enJournal -replace 'FAIL', 'PASS')
Test-Case 'a PASS result is a timing journal but not a failure' ($enPass.IsTimingJournal -and -not $enPass.IsFailed) 'PASS journal comment was counted as a failure'
$noHeading = Get-VerifyFrequencyJournalCommentKind -Body ($enJournal -replace 'Full local', 'Partial local')
Test-Case 'a different heading wording is not the timings journal' (-not $noHeading.IsTimingJournal) 'a comment without the exact timings heading was read as a timing journal'
$other = Get-VerifyFrequencyJournalCommentKind -Body "### Some other report`n`nResult: **FAIL**"
Test-Case 'a comment without the timings heading is not a timing journal' (-not $other.IsTimingJournal) 'an unrelated comment was read as a local verify timing journal'

Write-Case 'A daily split into lane jobs is read as one run; a template-only failure is counted (issue 4058)'
$laneJobs = @(
    [pscustomobject]@{ id = 11; name = 'verify-daily (1/5)' },
    [pscustomobject]@{ id = 12; name = 'verify-daily (2/5)' },
    [pscustomobject]@{ id = 21; name = 'verify-daily-template (1/8)' },
    [pscustomobject]@{ id = 99; name = 'verify-daily-status' }
)
$laneLogs = @{
    11 = @('[timing] stage=links seconds=5', '[timing] stage=scripts/tests/alpha.tests.ps1 seconds=40', '[timing] stage=TOTAL seconds=300')
    12 = @('[timing] stage=links seconds=7', '[timing] stage=scripts/tests/beta.tests.ps1 seconds=60', '[timing] stage=TOTAL seconds=400')
    21 = @('  - made-up-template.tests.ps1', '[timing] stage=scripts/tests/made-up-template.tests.ps1 seconds=900', '[timing] stage=TOTAL seconds=950')
    99 = @('  - status-job-noise.tests.ps1')
}
$laneRun = Get-VerifyFrequencyLaneRunLog -Jobs $laneJobs -JobName 'verify-daily' -LogReader { param($JobId) $laneLogs[[int]$JobId] }
Test-Case 'every lane and shard job is read, the status job is not' (@($laneRun.Jobs).Count -eq 3 -and @($laneRun.Jobs | ForEach-Object id) -notcontains 99) (@($laneRun.Jobs | ForEach-Object name) -join ', ')
$laneRed = @(Get-VerifyFrequencyRedNames -LogLines $laneRun.Lines)
Test-Case 'a failure only the template lane logged is a red name of the run' ($laneRed -contains 'made-up-template.tests.ps1' -and $laneRed -notcontains 'status-job-noise.tests.ps1') ($laneRed -join ', ')
Test-Case 'per-file timings of all shards are kept' ($laneRun.Timings['scripts/tests/alpha.tests.ps1'] -eq 40 -and $laneRun.Timings['scripts/tests/beta.tests.ps1'] -eq 60 -and $laneRun.Timings['scripts/tests/made-up-template.tests.ps1'] -eq 900) (($laneRun.Timings.Keys | ForEach-Object { "$_=$($laneRun.Timings[$_])" }) -join ', ')
Test-Case 'a stage every job reports keeps the longest job value' ($laneRun.Timings['links'] -eq 7 -and $laneRun.Timings['TOTAL'] -eq 950) "links=$($laneRun.Timings['links']) TOTAL=$($laneRun.Timings['TOTAL'])"
$single = Get-VerifyFrequencyLaneRunLog -Jobs @([pscustomobject]@{ id = 11; name = 'verify-daily' }) -JobName 'verify-daily' -LogReader { param($JobId) $laneLogs[[int]$JobId] }
Test-Case 'a historical single-job daily is still read' ($single -and $single.Timings['TOTAL'] -eq 300) 'the single verify-daily job was not read'
$prJobs = @(
    [pscustomobject]@{ id = 31; name = 'reuse' },
    [pscustomobject]@{ id = 32; name = 'verify (main)' },
    [pscustomobject]@{ id = 33; name = 'verify-template (2/8)' },
    [pscustomobject]@{ id = 34; name = 'verify' }
)
$prLogs = @{
    31 = @('  - reuse-noise.tests.ps1')
    32 = @('[timing] stage=scripts/tests/alpha.tests.ps1 seconds=30', '[timing] stage=TOTAL seconds=600')
    33 = @('  - made-up-template.tests.ps1', '[timing] stage=scripts/tests/made-up-template.tests.ps1 seconds=700', '[timing] stage=TOTAL seconds=720')
    34 = @('  - verdict-noise.tests.ps1')
}
$prRun = Get-VerifyFrequencyLaneRunLog -Jobs $prJobs -JobName 'verify' -LogReader { param($JobId) $prLogs[[int]$JobId] }
$prRed = @(Get-VerifyFrequencyRedNames -LogLines $prRun.Lines)
Test-Case 'a PR verify run is read from its main job and template shards' ((@($prRun.Jobs | ForEach-Object id) -join ',') -eq '32,33') (@($prRun.Jobs | ForEach-Object name) -join ', ')
Test-Case 'a failure only the PR template job logged is a red name of the run' ($prRed -contains 'made-up-template.tests.ps1' -and $prRed -notcontains 'reuse-noise.tests.ps1' -and $prRed -notcontains 'verdict-noise.tests.ps1') ($prRed -join ', ')
Test-Case 'the PR template job timings are kept' ($prRun.Timings['scripts/tests/made-up-template.tests.ps1'] -eq 700 -and $prRun.Timings['scripts/tests/alpha.tests.ps1'] -eq 30) (($prRun.Timings.Keys | ForEach-Object { "$_=$($prRun.Timings[$_])" }) -join ', ')
$oldPr = Get-VerifyFrequencyLaneRunLog -Jobs @([pscustomobject]@{ id = 32; name = 'verify' }) -JobName 'verify' -LogReader { param($JobId) $prLogs[[int]$JobId] }
Test-Case 'a historical single-job PR still contributes test timings' ($oldPr.Timings['scripts/tests/alpha.tests.ps1'] -eq 30) 'the single verify job was not read'
$auditSource = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'scripts/verify-frequency-audit.ps1'))
Test-Case 'the audit reads the CI kind by lane jobs too' ($auditSource -match "-Lanes:\(\`$wf\.Kind -in @\('Full', 'CI'\)\)") 'the CI kind would read only the verify job and drop the template files'
Test-Case 'a run with no daily job gives nothing' ($null -eq (Get-VerifyFrequencyLaneRunLog -Jobs @([pscustomobject]@{ id = 99; name = 'verify-daily-status' }) -JobName 'verify-daily' -LogReader { param($JobId) @() })) 'a non-lane job was read as the daily'

Write-Case 'The audit finds its issues by label and exact title, and opens the audit issue when it is missing'
$auditGh = (Get-Process -Id $PID).Path
$createdNumber = 31
. (Join-Path $script:RepoRoot 'scripts/verify-frequency-audit.ps1')
# Replaces the gh transport under the real New-IntakeIssue; everything above it is production code.
function Invoke-Gh {
    param([string]$GhExe, [string[]]$GhArgs)
    $script:ghCalls.Add($GhArgs)
    if ($GhArgs[0] -eq 'issue' -and $GhArgs[1] -eq 'create') {
        return [pscustomobject]@{ ExitCode = $script:createExit; Output = $(if ($script:createExit) { '' } else { "https://github.com/made-up-owner/made-up-repo/issues/$createdNumber" }); StdErr = 'made-up refusal' }
    }
    return [pscustomobject]@{ ExitCode = 1; Output = ''; StdErr = 'not found' }
}
function Invoke-MadeUpAudit {
    param([object[]]$Issues, [int]$CreateExit = 0, [switch]$NoPost)
    $script:ghCalls = [System.Collections.Generic.List[object]]::new()
    $script:apiPaths = [System.Collections.Generic.List[string]]::new()
    $script:posted = [System.Collections.Generic.List[object]]::new()
    $script:createExit = $CreateExit
    $script:madeUpIssues = $Issues
    $reader = {
        param($Path, $Jq, $Paginate)
        $script:apiPaths.Add($Path)
        if ($Path -like 'repos/made-up-owner/made-up-repo/issues[?]*labels=journal*') {
            return @($script:madeUpIssues | ForEach-Object { $_ | ConvertTo-Json -Compress })
        }
        if ($Path -match '/issues/\d+/comments') {
            return (@{ id = 1; created_at = '2026-09-20T00:00:00Z'; body = "### Full local ``verify.ps1`` timings`n`n| ``infra-tests`` | 12.50 |" } | ConvertTo-Json -Compress)
        }
        return @()
    }
    $output = Invoke-VerifyFrequencyAuditMain -Repo 'made-up-owner/made-up-repo' -GhPath $auditGh -CiRunSample 1 -FullRunSample 1 `
        -FixAttributionSample 1 -LaterSuccessSample 1 -NowUtc ([datetime]::new(2026, 9, 23, 0, 0, 0, [DateTimeKind]::Utc)) `
        -PostComment:(-not $NoPost) -ApiReader $reader -Commenter { param($Repo, $Number, $Body) $script:posted.Add([pscustomobject]@{ Repo = $Repo; Number = $Number; Body = $Body }) } 6>&1
    return [pscustomobject]@{ Exit = @($output)[-1]; Text = (@($output) -join "`n"); Creates = @($script:ghCalls | Where-Object { $_[0] -eq 'issue' -and $_[1] -eq 'create' }) }
}
$auditIssue = @{ number = 7; title = $script:AuditIssueTitle; state = 'open' }
$journalIssue = @{ number = 9; title = $script:LocalJournalIssueTitle; state = 'closed' }

$found = Invoke-MadeUpAudit -Issues @(@{ number = 3; title = "$($script:AuditIssueTitle) notes"; state = 'open' }, @{ number = 5; title = $script:AuditIssueTitle; state = 'closed' }, $auditIssue, $journalIssue)
Test-Case 'the report goes to the open issue with the exact title' ($found.Exit -eq 0 -and $script:posted.Count -eq 1 -and $script:posted[0].Number -eq 7 -and $script:posted[0].Repo -eq 'made-up-owner/made-up-repo') $found.Text
Test-Case 'an existing audit issue is not opened again' ($found.Creates.Count -eq 0) $found.Text
Test-Case 'local timings come from the journal issue found by title' ($script:apiPaths -contains "repos/made-up-owner/made-up-repo/issues/$($journalIssue.number)/comments?per_page=100" -and $script:posted[0].Body -match '12[,.]50') ($script:apiPaths -join "`n")

$missing = Invoke-MadeUpAudit -Issues @()
$create = @(@($missing.Creates) | ForEach-Object { $_ })
Test-Case 'a missing audit issue is opened once and gets the report' ($missing.Exit -eq 0 -and $missing.Creates.Count -eq 1 -and $script:posted.Count -eq 1 -and $script:posted[0].Number -eq $createdNumber) $missing.Text
Test-Case 'the new issue carries the title and label the next run looks for' ($create -ccontains $script:AuditIssueTitle -and $create -ccontains 'journal' -and $create -ccontains 'made-up-owner/made-up-repo') ($create -join ' ')
Test-Case 'a missing journal issue reads no comments and is reported' (@($script:apiPaths | Where-Object { $_ -match '/issues/\d+/comments' }).Count -eq 0 -and $missing.Text -match 'NOTICE: .*no local verify timings') $missing.Text

$refused = Invoke-MadeUpAudit -Issues @() -CreateExit 1
Test-Case 'a refused issue creation fails the run and posts nothing' ($refused.Exit -eq 2 -and $script:posted.Count -eq 0 -and $refused.Text -match 'made-up refusal') $refused.Text
$readOnly = Invoke-MadeUpAudit -Issues @() -NoPost
Test-Case 'a run without -PostComment opens no issue' ($readOnly.Exit -eq 0 -and $readOnly.Creates.Count -eq 0 -and $script:posted.Count -eq 0) $readOnly.Text

# The supplier repository accepts no automatically filed issues or automated report comments on
# issues (ADR-014).
$script:ghCalls = [System.Collections.Generic.List[object]]::new()
$script:apiPaths = [System.Collections.Generic.List[string]]::new()
$script:posted = [System.Collections.Generic.List[object]]::new()
$supplierOutput = Invoke-VerifyFrequencyAuditMain -Repo (Get-AnwisaSupplierRepo) -GhPath $auditGh -PostComment `
    -ApiReader { param($Path, $Jq, $Paginate) $script:apiPaths.Add($Path); return @() } `
    -Commenter { param($Repo, $Number, $Body) $script:posted.Add($Number) } 6>&1
$supplierText = @($supplierOutput) -join "`n"
Test-Case 'the supplier repository refuses -PostComment before any API call' (@($supplierOutput)[-1] -eq 2 -and $script:apiPaths.Count -eq 0 -and $script:ghCalls.Count -eq 0 -and $script:posted.Count -eq 0 -and $supplierText -match 'accepts no automatically filed issues or automated report comments on issues \(ADR-014\)') $supplierText

$weekly = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot '.github/workflows/verify-frequency-audit-weekly.yml'))
$weeklyCode = (($weekly -split "`r`n|`n") | Where-Object { $_.TrimStart() -notmatch '^#' }) -join "`n"
Test-Case 'the weekly workflow audits the repository it runs in into the job summary, posting nothing' ($weeklyCode -match '-Repo \$\{\{ github\.repository \}\}\s+-OutFile "\$GITHUB_STEP_SUMMARY"' -and $weeklyCode -notmatch '-PostComment|issues:\s*write') 'the workflow does not take the repository from github.repository, or it still posts to an issue'
Test-Case 'neither the workflow nor the script fixes an issue number' ("$weekly`n$auditSource" -notmatch '(?i)IssueNumber\s*=?\s*\d|issues/\d') 'an issue number is written in the workflow or the script'

Complete-Tests
