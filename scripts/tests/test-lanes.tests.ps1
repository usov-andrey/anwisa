# Regressions for the infra test lanes and shards (issue 4058): scripts/test-lanes.json,
# scripts/lib/test-lanes.ps1, verify.ps1 -InfraLane/-InfraShard, the lane jobs of
# verify-daily.yml and verify.yml, and the host sampler used by these workflows and
# verify-main.yml.
#
#   1. Behaviour of the lane and shard selectors on a made-up repository root.
#   2. The live lane data: every listed file exists once, the two lanes cover every file, and
#      the daily's shards of each lane cover it once.
#   3. Wiring: verify.ps1 narrows its selection by lane and shard before it plans coverage; the
#      daily runs every shard as its own job and reports one list of failed items and one status
#      for all, filing nothing (ADR-014);
#      the required PR check runs the main lane and depends on all template shards; every
#      verify step that can time out starts the sampler, whose summary carries the load figures.
#   4. The required PR verdict tolerates skipped lanes only on valid same-head reuse.

. "$PSScriptRoot\_harness.ps1"
. (Join-Path $script:RepoRoot "scripts\lib\test-lanes.ps1")
Initialize-TestLockRoot

function Get-JobBlock([string]$Text, [string]$Job) {
    $match = [regex]::Match($Text, "(?ms)^  $([regex]::Escape($Job)):\r?\n(.*?)(?=^  \S|\z)")
    if ($match.Success) { return $match.Groups[1].Value }
    return ''
}

function Get-CodeLines([string]$Text) {
    return (($Text -split "`r`n|`n") | Where-Object { $_.TrimStart() -notmatch '^#' }) -join "`n"
}

Write-Case "the lane selector splits a made-up file list by scripts/test-lanes.json"
$fakeRoot = Join-Path $script:LockRoot 'fake-repo'
New-Item -ItemType Directory -Force -Path (Join-Path $fakeRoot 'scripts/tests') | Out-Null
foreach ($name in @('alpha.tests.ps1', 'heavy-one.tests.ps1', 'beta.tests.ps1', 'heavy-two.tests.ps1')) {
    Set-Content -LiteralPath (Join-Path $fakeRoot "scripts/tests/$name") -Value '# made up' -Encoding utf8
}
$lanes = @{ lanes = @{ template = @(@{ file = 'heavy-one.tests.ps1' }, @{ file = 'heavy-two.tests.ps1' }) } }
Set-Content -LiteralPath (Join-Path $fakeRoot 'scripts/test-lanes.json') -Value ($lanes | ConvertTo-Json -Depth 5) -Encoding utf8
$files = @('alpha.tests.ps1', 'heavy-one.tests.ps1', 'beta.tests.ps1', 'heavy-two.tests.ps1')
$template = @(Select-InfraLaneFiles -Root $fakeRoot -Files $files -Lane template)
$main = @(Select-InfraLaneFiles -Root $fakeRoot -Files $files -Lane main)
$all = @(Select-InfraLaneFiles -Root $fakeRoot -Files $files -Lane all)
Test-Case "template keeps only the listed files" (($template -join ',') -eq 'heavy-one.tests.ps1,heavy-two.tests.ps1') ($template -join ',')
Test-Case "main keeps every other file" (($main -join ',') -eq 'alpha.tests.ps1,beta.tests.ps1') ($main -join ',')
Test-Case "all keeps everything" ($all.Count -eq 4) ($all -join ',')
$narrowed = @(Select-InfraLaneFiles -Root $fakeRoot -Files @('beta.tests.ps1', 'heavy-two.tests.ps1') -Lane template)
Test-Case "a narrowed selection stays narrowed inside its lane" (($narrowed -join ',') -eq 'heavy-two.tests.ps1') ($narrowed -join ',')
$none = @(Select-InfraLaneFiles -Root $fakeRoot -Files @('alpha.tests.ps1') -Lane template)
Test-Case "a selection with no lane file gives an empty lane" ($none.Count -eq 0) ($none -join ',')
Test-Case "valid made-up lane data has no problems" (@(Get-InfraLaneProblems -Root $fakeRoot).Count -eq 0) (@(Get-InfraLaneProblems -Root $fakeRoot) -join '; ')
$broken = @{ lanes = @{ template = @(@{ file = 'heavy-one.tests.ps1' }, @{ file = 'heavy-one.tests.ps1' }, @{ file = 'gone.tests.ps1' }) } }
Set-Content -LiteralPath (Join-Path $fakeRoot 'scripts/test-lanes.json') -Value ($broken | ConvertTo-Json -Depth 5) -Encoding utf8
$problems = @(Get-InfraLaneProblems -Root $fakeRoot)
Test-Case "a duplicate lane entry is a problem" (@($problems -match 'heavy-one\.tests\.ps1 2 times').Count -eq 1) ($problems -join '; ')
Test-Case "a lane entry with no file is a problem" (@($problems -match 'gone\.tests\.ps1, which is not a file').Count -eq 1) ($problems -join '; ')

Write-Case "the shard selector deals a lane into disjoint shards that cover it"
$dealt = @('e.tests.ps1', 'a.tests.ps1', 'd.tests.ps1', 'b.tests.ps1', 'c.tests.ps1')
$s1 = @(Select-InfraShardFiles -Files $dealt -Shard '1/2')
$s2 = @(Select-InfraShardFiles -Files $dealt -Shard '2/2')
Test-Case "shard 1/2 takes every other file by name, from the first" (($s1 -join ',') -eq 'a.tests.ps1,c.tests.ps1,e.tests.ps1') ($s1 -join ',')
Test-Case "shard 2/2 takes the rest" (($s2 -join ',') -eq 'b.tests.ps1,d.tests.ps1') ($s2 -join ',')
Test-Case "no shard keeps every file" (@(Select-InfraShardFiles -Files $dealt -Shard '').Count -eq 5) 'an empty shard dropped files'
Test-Case "a shard past the file count is empty, not an error" (@(Select-InfraShardFiles -Files @('a.tests.ps1') -Shard '3/3').Count -eq 0) 'shard 3/3 of one file was not empty'
$badShard = $null
try { Select-InfraShardFiles -Files $dealt -Shard '3/2' | Out-Null } catch { $badShard = $_.Exception.Message }
Test-Case "k greater than n is refused" ($badShard -match "'3/2' is not k/n") "$badShard"

Write-Case "the live lane data names existing files and the two lanes cover every file"
$liveProblems = @(Get-InfraLaneProblems -Root $script:RepoRoot)
Test-Case "scripts/test-lanes.json has no problems" ($liveProblems.Count -eq 0) ($liveProblems -join '; ')
$every = @(Get-ChildItem -LiteralPath (Join-Path $script:RepoRoot 'scripts/tests') -Filter '*.tests.ps1' -File |
    Where-Object { -not (Test-TransientFixtureName -Name $_.Name) } | Select-Object -ExpandProperty Name)
$liveTemplate = @(Select-InfraLaneFiles -Root $script:RepoRoot -Files $every -Lane template)
$liveMain = @(Select-InfraLaneFiles -Root $script:RepoRoot -Files $every -Lane main)
Test-Case "every file runs in exactly one lane" (($liveTemplate.Count + $liveMain.Count) -eq $every.Count -and @($liveTemplate | Where-Object { $liveMain -contains $_ }).Count -eq 0) "template=$($liveTemplate.Count) main=$($liveMain.Count) all=$($every.Count)"
$dailyYaml = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot '.github/workflows/verify-daily.yml'), [System.Text.Encoding]::UTF8)
foreach ($laneCase in @(@{ Lane = 'main'; Files = $liveMain; Job = 'verify-daily' }, @{ Lane = 'template'; Files = $liveTemplate; Job = 'verify-daily-template' })) {
    $jobText = [regex]::Match($dailyYaml, "(?ms)^  $([regex]::Escape($laneCase.Job)):\r?\n(.*?)(?=^  \S|\z)").Groups[1].Value
    $shardCount = [regex]::Matches([regex]::Match($jobText, '(?m)^\s+shard: \[([0-9, ]+)\]').Groups[1].Value, '\d+').Count
    $covered = @(for ($k = 1; $k -le $shardCount; $k++) { Select-InfraShardFiles -Files $laneCase.Files -Shard "$k/$shardCount" })
    Test-Case "the $($laneCase.Lane) lane's $shardCount daily shards run each of its files once" ($shardCount -ge 2 -and $covered.Count -eq $laneCase.Files.Count -and @($covered | Select-Object -Unique).Count -eq $covered.Count) "shards=$shardCount covered=$($covered.Count) lane=$($laneCase.Files.Count)"
}
# The files whose time grew most with host load on 24.-26.11.2026 (issue 4058).
foreach ($heavy in @('anwisa-update.tests.ps1', 'anwisa-template.tests.ps1')) {
    Test-Case "$heavy runs in the template lane" ($liveTemplate -contains $heavy) ($liveTemplate -join ',')
}

Write-Case "verify.ps1 narrows its selection to -InfraLane before it plans coverage"
$verifyCode = Get-CodeLines ([System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'scripts/verify.ps1'), [System.Text.Encoding]::UTF8))
Test-Case "declares -InfraLane all|main|template, default all" ($verifyCode -match "\[ValidateSet\('all', 'main', 'template'\)\]\[string\]\`$InfraLane = 'all'") 'parameter missing or changed'
Test-Case "declares -InfraShard k/n, default none" ($verifyCode -match "\[ValidatePattern\('\^\$\|\^\[1-9\]\\d\*/\[1-9\]\\d\*\$'\)\]\[string\]\`$InfraShard = ''") 'parameter missing or changed'
$laneSelect = $verifyCode.IndexOf('$laneFiles = @(Select-InfraLaneFiles -Root $root -Files $laneBase -Lane $InfraLane)')
$laneCall = $verifyCode.IndexOf('$OnlyInfraFiles = @(Select-InfraShardFiles -Files $laneFiles -Shard $InfraShard)')
$modePlan = $verifyCode.IndexOf('$script:coverage.Mode =')
Test-Case "the coverage total and full lane use the same snapshot without transient fixtures" (
    $verifyCode -match '(?ms)^    \$infraFiles = @\(Get-ChildItem[^\n]*\n[^\n]*-not \(Test-TransientFixtureName -Name \$_\.Name\)' -and
    $verifyCode.Contains('$script:coverage.TotalInfraFiles = $infraFiles.Count') -and
    $verifyCode.Contains('$laneBase = if ($OnlyInfraFiles.Count -gt 0) { @($OnlyInfraFiles) } else { $infraFiles }')
) 'a transient fixture could otherwise move file assignments between shards'
Test-Case "assigns the lane shard's files to the run's selection" ($laneSelect -ge 0 -and $laneCall -gt $laneSelect) 'no Select-InfraLaneFiles -> Select-InfraShardFiles chain feeds $OnlyInfraFiles'
Test-Case "before the coverage plan is computed" ($laneCall -ge 0 -and $modePlan -gt $laneCall) "lane call at $laneCall, coverage plan at $modePlan"
Test-Case "prints the [verify-lane] line with the shard" ($verifyCode -match '\[verify-lane\] lane=\{0\} shard=\{1\}') 'the log would not say which lane and shard ran'

Write-Case "a lane job's coverage line keeps the selection's scope and adds up with the other lane jobs"
. (Join-Path $script:RepoRoot "scripts\lib\verify-coverage.ps1")
function Get-LaneLine($Plan, [int]$Total) {
    return Get-VerifyCoverageSummaryLine -Status complete -Mode $Plan.Mode -SelectedCount $Plan.SelectedInfraFiles -TotalCount $Total `
        -DeferredCount $Plan.DeferredInfraFiles -Lane $Plan.Lane -Shard $Plan.Shard -OtherLaneCount $Plan.OtherLaneFiles
}
# PR fallback (selection unsure): every file selected, the verify job runs the main lane of a made-up 198.
$fallbackMain = Get-InfraLaneCoveragePlan -PreLaneMode full -LaneBaseCount 198 -SelectedCount 190 -TotalCount 198 -Lane main -Shard '1/1'
$fallbackTemplate = Get-InfraLaneCoveragePlan -PreLaneMode full -LaneBaseCount 198 -SelectedCount 8 -TotalCount 198 -Lane template -Shard '1/1'
Test-Case "full fallback, main job: scope=full, not narrowed" ((Get-LaneLine $fallbackMain 198) -eq '[verify-coverage] status=complete scope=full files=190/198 lane=main shard=1/1 other-lanes=8') (Get-LaneLine $fallbackMain 198)
Test-Case "full fallback, template job: scope=full with the main lane's files as other-lanes" ((Get-LaneLine $fallbackTemplate 198) -eq '[verify-coverage] status=complete scope=full files=8/198 lane=template shard=1/1 other-lanes=190') (Get-LaneLine $fallbackTemplate 198)
Test-Case "full fallback prints no narrowed warning" (@(Get-VerifyCoverageNarrowedWarningLines -Status complete -Mode $fallbackMain.Mode).Count -eq 0) 'a lane split would print the narrowed warning'
# Tiered PR run: 67 selected (59 main + 8 template), 131 deferred to the daily.
$tieredMain = Get-InfraLaneCoveragePlan -PreLaneMode tiered -LaneBaseCount 67 -SelectedCount 59 -TotalCount 198 -Lane main -Shard '1/1'
$tieredTemplate = Get-InfraLaneCoveragePlan -PreLaneMode tiered -LaneBaseCount 67 -SelectedCount 8 -TotalCount 198 -Lane template -Shard '1/1'
Test-Case "tiered, main job: template files are other-lanes, not deferred" ((Get-LaneLine $tieredMain 198) -eq '[verify-coverage] status=complete scope=tiered files=59/198 deferred=131 lane=main shard=1/1 other-lanes=8') (Get-LaneLine $tieredMain 198)
Test-Case "tiered, both jobs: files + other-lanes + deferred = total, and their files add up to the selection" (($tieredMain.SelectedInfraFiles + $tieredMain.OtherLaneFiles + $tieredMain.DeferredInfraFiles) -eq 198 -and ($tieredMain.SelectedInfraFiles + $tieredTemplate.SelectedInfraFiles) -eq 67 -and $tieredTemplate.DeferredInfraFiles -eq 131) "main=$($tieredMain | ConvertTo-Json -Compress) template=$($tieredTemplate | ConvertTo-Json -Compress)"
$emptyTemplate = Get-InfraLaneCoveragePlan -PreLaneMode tiered -LaneBaseCount 20 -SelectedCount 0 -TotalCount 198 -Lane template -Shard '1/1'
Test-Case "a lane job with no file of its lane still names the scope and the other jobs' part" ((Get-LaneLine $emptyTemplate 198) -eq '[verify-coverage] status=complete scope=tiered files=0/198 deferred=178 lane=template shard=1/1 other-lanes=20') (Get-LaneLine $emptyTemplate 198)
$noOther = $null
try { Get-VerifyCoverageSummaryLine -Status complete -Mode full -SelectedCount 1 -TotalCount 2 -Lane main -Shard '1/2' | Out-Null } catch { $noOther = $_.Exception.Message }
Test-Case "a lane line without other-lanes is refused" ($noOther -match 'requires -Shard and -OtherLaneCount') "$noOther"
Test-Case "run-tests.ps1's narrowed label fits a full lane job, tiered fits tiered" ((Test-InfraLaneChildMode -PreLaneMode full -ChildMode narrowed) -and (Test-InfraLaneChildMode -PreLaneMode tiered -ChildMode tiered) -and -not (Test-InfraLaneChildMode -PreLaneMode tiered -ChildMode narrowed) -and -not (Test-InfraLaneChildMode -PreLaneMode full -ChildMode tiered)) 'label check changed'
$lanePlanCall = $verifyCode.IndexOf('$laneCoverage = Get-InfraLaneCoveragePlan -PreLaneMode $preLaneMode')
$lanePlanUse = $verifyCode.IndexOf('$script:coverage.Mode = $laneCoverage.Mode')
Test-Case "verify.ps1 plans a lane job's coverage from the pre-lane scope" ($verifyCode -match "\`$preLaneMode = if \(\`$tieredApplied\) \{ 'tiered' \} elseif \(\`$OnlyInfraFiles\.Count -gt 0\) \{ 'narrowed' \} else \{ 'full' \}" -and $lanePlanCall -gt $verifyCode.IndexOf('$preLaneMode = ') -and $lanePlanUse -gt $modePlan) "plan call at $lanePlanCall, use at $lanePlanUse, mode plan at $modePlan"
Test-Case "verify.ps1 keeps the lane scope over the child's label and prints the lane fields" ($verifyCode -match "if \(-not \`$script:coverage\.Lane\) \{ \`$script:coverage\.Mode = \`$groundTruth\.Mode \}" -and $verifyCode -match 'Test-InfraLaneChildMode -PreLaneMode \$script:coverage\.Mode -ChildMode \$groundTruth\.Mode' -and $verifyCode -match '-Lane \$reportLane -Shard \$script:coverage\.Shard -OtherLaneCount \$script:coverage\.OtherLaneFiles') 'a lane job would print scope=narrowed or drop its lane fields'

Write-Case "verify-daily.yml runs every shard of both lanes and reports one list of failed items and one status for all"
$daily = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot '.github/workflows/verify-daily.yml'), [System.Text.Encoding]::UTF8)
$mainJob = Get-CodeLines (Get-JobBlock $daily 'verify-daily')
$templateJob = Get-CodeLines (Get-JobBlock $daily 'verify-daily-template')
$statusJob = Get-CodeLines (Get-JobBlock $daily 'verify-daily-status')
Test-Case "the main lane is 5 shard jobs on verify-main" ($mainJob -match '(?m)^\s+shard: \[1, 2, 3, 4, 5\]' -and $mainJob -match "verify\.ps1 '-SkipInfraTests:\`$false' \`$gates -InfraLane main -InfraShard `"\$\{\{ matrix\.shard \}\}/5`"" -and $mainJob -match "\|\| 'verify-main' \}\}") $mainJob
Test-Case "only main shard 1 runs the light gates" ($mainJob -match 'gates=-SkipLightGates\s+\[ "\$\{\{ matrix\.shard \}\}" = 1 \] && gates=') $mainJob
# One template file per job (run 46012632137: two fixtures side by side in one shard were both
# force-stopped at the 1800 s file cap under load), so the shard count follows the lane's file count.
$templateCount = @(Get-InfraLaneTemplateFiles -Root $script:RepoRoot).Count
$templateMatrix = '(?m)^\s+shard: \[' + ((1..$templateCount) -join ', ') + '\]'
Test-Case "the template lane is one shard job per file ($templateCount) on probe" ($templateJob -match $templateMatrix -and $templateJob -match "verify\.ps1 '-SkipInfraTests:\`$false' -SkipLightGates -InfraLane template -InfraShard `"\$\{\{ matrix\.shard \}\}/$templateCount`"" -and $templateJob -match "name: verify-daily-template \(\$\{\{ matrix\.shard \}\}/$templateCount\)" -and $templateJob -match "\|\| 'probe' \}\}" -and $templateJob -notmatch 'verify-main') $templateJob
Test-Case "one red shard does not cancel the others" (@([regex]::Matches($mainJob + $templateJob, 'fail-fast: false')).Count -eq 2) 'a lane matrix lacks fail-fast: false'
Test-Case "the template jobs do not wait for the main jobs" ($templateJob -notmatch '(?m)^\s*needs:') $templateJob
foreach ($lane in @(@{ Name = 'main'; Text = $mainJob }, @{ Name = 'template'; Text = $templateJob })) {
    Test-Case "every $($lane.Name) shard keeps its log, even when red" ($lane.Text -match "if: always\(\)\s+uses: actions/upload-artifact@\S+ # v4\.6\.2\s+with:\s+name: verify-daily-log-$($lane.Name)-\$\{\{ matrix\.shard \}\}\s+path: \$\{\{ runner\.temp \}\}/lane/") $lane.Text
    Test-Case "a red $($lane.Name) shard fails its job" ($lane.Text -match "if: steps\.verify\.outcome == 'failure'\s+run: exit 1") $lane.Text
    Test-Case "no $($lane.Name) shard files a defect, reports the run or publishes the status itself" ($lane.Text -notmatch 'daily-red-to-issue|verify-findings-report|publish-ci-status') 'a shard would report per job or publish green for all'
}
Test-Case "the status job needs both lanes and runs when either fails" ($statusJob -match 'needs: \[verify-daily, verify-daily-template\]' -and $statusJob -match 'if: always\(\) && ') $statusJob
Test-Case "the status job reads every lane log and reports once for the run, filing nothing" ($statusJob -match 'pattern: verify-daily-log-\*' -and @([regex]::Matches($statusJob, 'verify-findings-report\.ps1')).Count -eq 1 -and $statusJob -match '-LogDir "\$\{\{ runner\.temp \}\}/lanes"' -and $statusJob -notmatch 'daily-red-to-issue|non-code-findings-to-issue') $statusJob
Test-Case "green status only when both lanes are green" ($statusJob -match "if: needs\.verify-daily\.result == 'success' && needs\.verify-daily-template\.result == 'success'\s+run: >-\s+pwsh \./scripts/publish-ci-status\.ps1[^\n]*\n[^\n]*\n[^\n]*\n\s+-State success") $statusJob
Test-Case "red status when either lane is not green" ($statusJob -match "if: needs\.verify-daily\.result != 'success' \|\| needs\.verify-daily-template\.result != 'success'\s+run: >-\s+pwsh \./scripts/publish-ci-status\.ps1[^\n]*\n[^\n]*\n[^\n]*\n\s+-State failure") $statusJob

Write-Case "the required PR check combines the main lane and every template shard"
$verifyYaml = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot '.github/workflows/verify.yml'), [System.Text.Encoding]::UTF8)
$prVerify = Get-CodeLines (Get-JobBlock $verifyYaml 'verify-main')
$prTemplate = Get-CodeLines (Get-JobBlock $verifyYaml 'verify-template')
$prVerdict = Get-CodeLines (Get-JobBlock $verifyYaml 'verify')
Test-Case "the main job runs -InfraLane main" ($prVerify -match 'pwsh \./scripts/verify\.ps1 -SkipLightGates -InfraLane main \|\| RC=') $prVerify
Test-Case "the PR template matrix has one shard per template file on probe" (
    $prTemplate -match $templateMatrix -and
    $prTemplate -match ('name: verify-template \(\$\{\{ matrix\.shard \}\}/' + $templateCount + '\)') -and
    $prTemplate -match ('verify\.ps1 -SkipLightGates -InfraLane template -InfraShard "\$\{\{ matrix\.shard \}\}/' + $templateCount + '"') -and
    $prTemplate -match "\|\| 'probe' \}\}" -and $prTemplate -match '(?m)^\s+needs: reuse\s*$'
) $prTemplate
$mergeRef = "ref: \$\{\{ github\.event_name == 'workflow_dispatch' && format\('refs/pull/\{0\}/merge', inputs\.pr\) \|\| '' \}\}"
Test-Case "both lanes check out the same tree" ($prVerify -match $mergeRef -and $prTemplate -match $mergeRef) $prTemplate
Test-Case "the required context runs after the main lane and all template shards, including on a failed dependency" (
    $prVerdict -match '(?m)^    needs: \[reuse, verify-main, verify-template\]$' -and
    $prVerdict -match '(?m)^    if: always\(\)$' -and
    $prVerdict -match 'REUSE_RESULT: \$\{\{ needs\.reuse\.result \}\}' -and
    $prVerdict -match 'REUSED: \$\{\{ needs\.reuse\.outputs\.reuse \}\}' -and
    $prVerdict -match 'MAIN_RESULT: \$\{\{ needs\.verify-main\.result \}\}' -and
    $prVerdict -match 'TEMPLATE_RESULT: \$\{\{ needs\.verify-template\.result \}\}' -and
    $prTemplate -match '(?m)^      fail-fast: false$'
) $prVerdict
foreach ($lane in @($prVerify, $prTemplate)) {
    $jobLimit = [int][regex]::Match($lane, '(?m)^    timeout-minutes: (\d+)$').Groups[1].Value
    $stepLimits = [regex]::Matches($lane, '(?m)^        timeout-minutes: (\d+)$')
    $stepTotal = ($stepLimits | ForEach-Object { [int]$_.Groups[1].Value } | Measure-Object -Sum).Sum
    Test-Case "verify step limits fit within the lane job limit with time for setup and diagnostics" (
        $stepLimits.Count -ge 1 -and $jobLimit -gt $stepTotal
    ) "job=$jobLimit minutes, steps=$stepTotal minutes"
}

Write-Case "every verify step that can time out prints the host load samples"
$postMergeYaml = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot '.github/workflows/verify-main.yml'), [System.Text.Encoding]::UTF8)
$postMergeJob = Get-CodeLines (Get-JobBlock $postMergeYaml 'verify-main')
$sampled = [ordered]@{ 'verify.yml verify' = $prVerify; 'verify.yml verify-template' = $prTemplate; 'verify-daily.yml main lane' = $mainJob; 'verify-daily.yml template lane' = $templateJob; 'verify-main.yml post-merge' = $postMergeJob }
foreach ($name in $sampled.Keys) {
    $code = $sampled[$name]
    $start = $code.IndexOf('python3 -u scripts/sample-template-host.py &')
    $run = $code.IndexOf('pwsh ./scripts/verify.ps1')
    Test-Case "$name starts the sampler before verify.ps1" ($start -ge 0 -and $run -gt $start) "sampler at $start, verify.ps1 at $run"
    Test-Case "$name stops the sampler on exit" ($code -match "trap 'kill `"\`$sampler_pid`"") $code
}
$prTrap = [regex]::Match($prVerify, "trap '[^']*' EXIT").Value
Test-Case "the PR step's trap cannot change verify's exit code under bash -e" ($prTrap -match 'kill "\$sampler_pid" 2>/dev/null \|\| true; wait "\$sampler_pid" 2>/dev/null \|\| true') $prTrap

Write-Case "the sampler's summary line carries the load figures of its samples"
$python = (Get-Command python3 -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
$probe = @'
import importlib.util, sys
spec = importlib.util.spec_from_file_location('sampler', sys.argv[1])
sampler = importlib.util.module_from_spec(spec)
spec.loader.exec_module(sampler)
print(sampler.summary([2.0, 4.0, 6.0, 8.0, 10.0, 12.0, 14.0, 16.0, 18.0, 20.0], [40.0, 60.0]))
print(sampler.summary([], []))
'@
$probePath = Join-Path $script:LockRoot 'sampler-probe.py'
Set-Content -LiteralPath $probePath -Value $probe -Encoding utf8
$lines = @(& $python -B $probePath (Join-Path $script:RepoRoot 'scripts/sample-template-host.py') 2>&1 | ForEach-Object { [string]$_ })
Test-Case "the probe ran" ($LASTEXITCODE -eq 0 -and $lines.Count -eq 2) ($lines -join "`n")
if ($lines.Count -eq 2) {
    $first = ($lines[0] -replace '^\[template-host\] summary ', '') | ConvertFrom-Json
    Test-Case "the line has the [template-host] summary prefix" ($lines[0].StartsWith('[template-host] summary {')) $lines[0]
    Test-Case "mean and p90 of the 1-min load" ($first.samples -eq 10 -and $first.load1_mean -eq 11.0 -and $first.load1_p90 -eq 20.0) $lines[0]
    Test-Case "mean CPU pressure" ($first.cpu_pressure_some_avg10_mean_pct -eq 50.0) $lines[0]
    $empty = ($lines[1] -replace '^\[template-host\] summary ', '') | ConvertFrom-Json
    Test-Case "no samples yet gives a summary without figures, not an error" ($empty.samples -eq 0 -and $null -eq $empty.load1_mean) $lines[1]
}

Write-Case "the required job's shell step reports the dependency results"
$verdictBody = [regex]::Match($prVerdict, '(?ms)^        run: \|\n(.*)\z').Groups[1].Value
$bindResults = 'REUSE_RESULT=$1 REUSED=$2 MAIN_RESULT=$3 TEMPLATE_RESULT=$4'
foreach ($case in @(
        @{ Name = 'both lanes pass'; Reuse = 'success'; Reused = 'false'; Main = 'success'; Template = 'success'; Exit = 0 },
        @{ Name = 'a valid same-head rerun skips both lanes'; Reuse = 'success'; Reused = 'true'; Main = 'skipped'; Template = 'skipped'; Exit = 0 },
        @{ Name = 'a failed main lane makes verify red'; Reuse = 'success'; Reused = 'false'; Main = 'failure'; Template = 'success'; Exit = 1 },
        @{ Name = 'a failed template shard makes verify red'; Reuse = 'success'; Reused = 'false'; Main = 'success'; Template = 'failure'; Exit = 1 },
        @{ Name = 'a cancelled template shard makes verify red'; Reuse = 'success'; Reused = 'false'; Main = 'success'; Template = 'cancelled'; Exit = 1 },
        @{ Name = 'an unexpected skip makes verify red'; Reuse = 'success'; Reused = 'false'; Main = 'skipped'; Template = 'skipped'; Exit = 1 },
        @{ Name = 'an unsuccessful reuse job makes verify red'; Reuse = 'failure'; Reused = 'true'; Main = 'skipped'; Template = 'skipped'; Exit = 1 }
    )) {
    $output = & bash -c ("$bindResults" + "`n" + $verdictBody) -- $case.Reuse $case.Reused $case.Main $case.Template
    Test-Case $case.Name ($LASTEXITCODE -eq $case.Exit -and $verdictBody) ($output -join "`n")
}

Complete-Tests
