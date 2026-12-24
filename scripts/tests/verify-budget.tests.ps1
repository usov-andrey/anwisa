# Regressions for scripts/lib/verify-budget.ps1 and its wiring into verify.ps1:
# anwisa measured its own verify.ps1 runtime ([timing] stage=TOTAL) but never
# compared it to anything - a regression could double the runtime and every check would stay
# green. This file proves the comparison itself works (both the passing and the exceeding
# case, AC-2) without needing a real multi-hundred-second verify.ps1 run to do it - the
# comparison function is pure (scripts/lib/verify-budget.ps1's own header explains why it is
# kept separate from the file-reading half for exactly this reason) - plus structural canaries
# (following the same pattern scripts/tests/verify-speed.tests.ps1 already uses) that the
# wiring into verify.ps1 is actually present, not just the library file sitting unused.

. "$PSScriptRoot\_harness.ps1"
. (Join-Path $script:RepoRoot "scripts\lib\verify-budget.ps1")

Write-Case "Get-VerifyBudget: reads scripts/verify-budget.md"
$budget = Get-VerifyBudget -RepoRoot $script:RepoRoot
Test-Case "TotalSeconds parsed and positive" ($budget.TotalSeconds -gt 0) "verify_budget_total_seconds not recognised or not positive: $($budget.TotalSeconds)"
Test-Case "Multiplier parsed and positive" ($budget.Multiplier -gt 0) "verify_budget_multiplier not recognised or not positive: $($budget.Multiplier)"
Test-Case "Threshold = TotalSeconds * Multiplier" ($budget.Threshold -eq [math]::Round($budget.TotalSeconds * $budget.Multiplier, 2)) "Threshold ($($budget.Threshold)) does not equal TotalSeconds*Multiplier"

Write-Case "Get-VerifyBudget: a missing or broken file is an error, not a silent default (skill dev-process 1.4)"
$tmpDir = Join-Path ([System.IO.Path]::GetTempPath()) "rfg-verify-budget-test-$([guid]::NewGuid().ToString('N').Substring(0,8))"
New-Item -ItemType Directory -Force -Path (Join-Path $tmpDir "scripts") | Out-Null
try {
    $threw = $false
    try { Get-VerifyBudget -RepoRoot $tmpDir | Out-Null } catch { $threw = $true }
    Test-Case "no scripts/verify-budget.md -> throw" $threw "Get-VerifyBudget did not throw on a missing file - a silent default instead of an honest refusal"

    Set-Content -LiteralPath (Join-Path $tmpDir "scripts\verify-budget.md") -Value "no data block here" -Encoding UTF8
    $threw = $false
    try { Get-VerifyBudget -RepoRoot $tmpDir | Out-Null } catch { $threw = $true }
    Test-Case "file without the data block -> throw" $threw "Get-VerifyBudget did not throw on a file without the machine-readable block"

    Set-Content -LiteralPath (Join-Path $tmpDir "scripts\verify-budget.md") -Value "verify_budget_total_seconds=0`nverify_budget_multiplier=3" -Encoding UTF8
    $threw = $false
    try { Get-VerifyBudget -RepoRoot $tmpDir | Out-Null } catch { $threw = $true }
    Test-Case "total_seconds=0 -> throw (there is no zero or negative budget)" $threw "Get-VerifyBudget accepted a non-positive verify_budget_total_seconds"
}
finally {
    Remove-Item -Recurse -Force -LiteralPath $tmpDir -ErrorAction SilentlyContinue
}

Write-Case "Get-VerifyBudgetVerdict: passing case"
$fakeBudget = [pscustomobject]@{ TotalSeconds = 100.0; Multiplier = 3.0; Threshold = 300.0 }
$passVerdict = Get-VerifyBudgetVerdict -ActualSeconds 150.0 -Budget $fakeBudget
Test-Case "Exceeded=false at 150s against a 300s threshold" (-not $passVerdict.Exceeded) "150s should be within budget (threshold 300s), but Exceeded=true"
Test-Case "Status=OK" ($passVerdict.Status -eq "OK") "Status is not 'OK': $($passVerdict.Status)"
Test-Case "output line contains status=OK" ($passVerdict.Line -match 'status=OK') "verdict line does not contain 'status=OK': $($passVerdict.Line)"
Test-Case "output line starts with [budget]" ($passVerdict.Line -match '^\[budget\]') "verdict line does not start with '[budget]': $($passVerdict.Line)"

Write-Case "Get-VerifyBudgetVerdict: exceeding case"
$failVerdict = Get-VerifyBudgetVerdict -ActualSeconds 450.0 -Budget $fakeBudget
Test-Case "Exceeded=true at 450s against a 300s threshold" ($failVerdict.Exceeded) "450s exceeds the 300s threshold, but Exceeded=false"
Test-Case "Status=EXCEEDED" ($failVerdict.Status -eq "EXCEEDED") "Status is not 'EXCEEDED': $($failVerdict.Status)"
Test-Case "output line contains status=EXCEEDED" ($failVerdict.Line -match 'status=EXCEEDED') "verdict line does not contain 'status=EXCEEDED': $($failVerdict.Line)"

Write-Case "Get-VerifyBudgetVerdict: exactly at the threshold is not an overrun"
$boundaryVerdict = Get-VerifyBudgetVerdict -ActualSeconds 300.0 -Budget $fakeBudget
Test-Case "actual == threshold -> not EXCEEDED (strictly greater, not greater-or-equal)" (-not $boundaryVerdict.Exceeded) "actual exactly at the threshold counted as an overrun - the comparison must be a strict '>'"

# Structural canaries below, same pattern as scripts/tests/verify-speed.tests.ps1's own header
# explains: verify.ps1 dot-sources scripts/lib/verify-budget.ps1 and turns the run red on
# EXCEEDED, but running a real multi-hundred-second verify.ps1 inside this file (itself
# discovered and run BY verify.ps1's own infra-tests stage) would be the same wasted-time
# problem AC-2's own coverage above already avoids by testing the pure function directly.
Write-Case "verify.ps1: loads scripts/lib/verify-budget.ps1 and compares TOTAL with the budget"
$verifyText = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot "scripts\verify.ps1"), [System.Text.Encoding]::UTF8)
$verifyLines = $verifyText -split "`r`n|`n"
$verifyCode = ($verifyLines | Where-Object { $_.TrimStart() -notmatch '^#' }) -join "`n"
Test-Case "verify.ps1 dot-sources lib/verify-budget.ps1" ($verifyCode -match 'lib[\\/]verify-budget\.ps1') "verify.ps1 does not load scripts/lib/verify-budget.ps1 - the budget comparison does not run at all"
Test-Case "verify.ps1 calls Get-VerifyBudget" ($verifyCode -match 'Get-VerifyBudget\b') "verify.ps1 does not call Get-VerifyBudget - the budget is not read"
Test-Case "verify.ps1 calls Get-VerifyBudgetVerdict" ($verifyCode -match 'Get-VerifyBudgetVerdict\b') "verify.ps1 does not call Get-VerifyBudgetVerdict - TOTAL is compared with nothing"
Test-Case "a budget overrun goes into \$nonCodeFindings, not \$failures (replaces the original AC-2)" `
    (($verifyCode -match '\$script:nonCodeFindings\s*\+=.*budgetVerdict') -and -not ($verifyCode -match '\$failures\s*\+=.*budgetVerdict')) "a budget overrun is not recorded as a NONCODE-FINDING, or turns the run red through \$failures again"

Write-Case "scripts/verify-budget.md: exists and contains the machine-readable block"
$budgetDocPath = Join-Path $script:RepoRoot "scripts\verify-budget.md"
Test-Case "the file exists" (Test-Path -LiteralPath $budgetDocPath) "scripts/verify-budget.md is missing"
$budgetDocText = [System.IO.File]::ReadAllText($budgetDocPath, [System.Text.Encoding]::UTF8)
Test-Case "contains the measurement date" ($budgetDocText -match '(?m)^-\s*\*\*Measurement date' -or $budgetDocText -match 'Measurement date') "no recorded measurement date - the number is unreadable a month later (AC-1)"
Test-Case "contains the machine description" ($budgetDocText -match 'Machine') "no description of the measurement machine (AC-1)"
Test-Case "contains the surface composition (gates/files)" ($budgetDocText -match 'Surface' -and $budgetDocText -match 'test') "no description of the surface composition - how many gates, how many test files (AC-1)"
Test-Case "contains a budget revision section (AC-3)" ($budgetDocText -match 'Revision policy|[Rr]evision') "no description of how the budget is revised as the surface grows (AC-3)"
Test-Case "does not restore scripts/timings.md" (-not (Test-Path -LiteralPath (Join-Path $script:RepoRoot "scripts\timings.md"))) "scripts/timings.md reappeared in the repository - it must not be restored (its numbers described a game-tier pipeline anwisa does not run)"

# --- AC-4: per-stage budget ----------------------------------------------------------------
#
# The flat TOTAL ceiling above is blind to one stage going bad: at baseline 1655s / threshold
# 4965s, a gate growing from 30s to 300s never gets near red, so a run can grow many times over
# with this gate green throughout. These cases cover the per-stage comparison and, more importantly, the coverage
# rule: a NEW verify-stage gate with no budget record must fail here, so an unmeasured stage
# cannot land.

Write-Case "Get-VerifyBudget: per-stage block"
Test-Case "StageMultiplier parsed and positive" ($budget.StageMultiplier -gt 0) "verify_budget_stage_multiplier not recognised or not positive: $($budget.StageMultiplier)"
Test-Case "StageGraceSeconds parsed and non-negative" ($budget.StageGraceSeconds -ge 0) "verify_budget_stage_grace_seconds not recognised: $($budget.StageGraceSeconds)"
Test-Case "there is at least one stage= record" ($budget.Stages.Count -gt 0) "the per-stage budget is empty - nothing to compare"
$nonPositiveStages = @($budget.Stages.Keys | Where-Object { [double]$budget.Stages[$_] -le 0 })
Test-Case "all per-stage numbers are positive" ($nonPositiveStages.Count -eq 0) "zero or negative budget for stages: $($nonPositiveStages -join ', ')"

Write-Case "Coverage: every verify-stage from gates.json has a budget record"
# The one deliberately unrecorded stage is matched BY SHAPE ('*-free'), never by name - the
# same discipline scripts/gates.json's own verifyStagePatternExemptions describes and the
# reason that stage carries no verifyStageTitle there either. Naming it in this file would be
# the very leak the harness canon gate exists to prevent.
$gatesJson = Get-Content -LiteralPath (Join-Path $script:RepoRoot "scripts\gates.json") -Raw | ConvertFrom-Json
$verifyStageIds = @($gatesJson.gates | Where-Object { $_.tiers -contains "verify-stage" } | ForEach-Object { $_.id })
Test-Case "gates.json returned a non-empty verify-stage list" ($verifyStageIds.Count -gt 0) "no verify-stage tier stage found in scripts/gates.json - the manifest format drifted"
$missingBudget = @($verifyStageIds | Where-Object { -not $budget.Stages.Contains($_) })
Test-Case "no verify-stage without a budget record" ($missingBudget.Count -eq 0) `
    "stages without a 'stage=<id> seconds=<n>' record in scripts/verify-budget.md: $($missingBudget -join ', ') - a new gate must come with its own budget"
$unknownBudget = @($budget.Stages.Keys | Where-Object { $verifyStageIds -notcontains $_ -and $_ -notlike "*-free" })
Test-Case "no budget records for non-existent stages" ($unknownBudget.Count -eq 0) `
    "scripts/verify-budget.md records stages that are not in gates.json: $($unknownBudget -join ', ') - the gate was removed but the number stayed"

Write-Case "Get-VerifyBudgetStageVerdict: passing and exceeding case"
$fakeStageBudget = [pscustomobject]@{
    StageMultiplier   = 2.0
    StageGraceSeconds = 30.0
    Stages            = ([ordered]@{ "slow-gate" = 100.0; "tiny-gate" = 0.05 })
}
$stageOk = Get-VerifyBudgetStageVerdict -Stage "slow-gate" -ActualSeconds 150.0 -Budget $fakeStageBudget
Test-Case "150s against a 100s budget (threshold 200s) -> OK" (-not $stageOk.Exceeded) "150s is within the 200s threshold, but Exceeded=true"
Test-Case "line starts with [budget-stage]" ($stageOk.Line -match '^\[budget-stage\]') "verdict line does not start with '[budget-stage]': $($stageOk.Line)"
$stageBad = Get-VerifyBudgetStageVerdict -Stage "slow-gate" -ActualSeconds 260.0 -Budget $fakeStageBudget
Test-Case "260s against a 100s budget -> EXCEEDED" ($stageBad.Exceeded) "260s exceeds both the 200s threshold and the 30s grace, but Exceeded=false"
Test-Case "Status=EXCEEDED" ($stageBad.Status -eq "EXCEEDED") "Status is not 'EXCEEDED': $($stageBad.Status)"

Write-Case "Get-VerifyBudgetStageVerdict: the grace seconds save tiny stages from a false red"
# 0.05s -> 0.20s is "+300%, 4x the multiplier" and costs 0.15 seconds. Without the grace this
# is a red run; with it, the gate stays quiet until a stage gets materially slower in
# wall-clock terms. A gate that reds on scheduler noise gets switched off within a week -
# scripts/verify-budget.md's own "Why a flat multiplier" section names that failure mode.
$tinyNoise = Get-VerifyBudgetStageVerdict -Stage "tiny-gate" -ActualSeconds 0.20 -Budget $fakeStageBudget
Test-Case "0.05s -> 0.20s is not an overrun (growth below the grace)" (-not $tinyNoise.Exceeded) "0.15s of noise counted as a regression - the gate would go red every morning"
$tinyReal = Get-VerifyBudgetStageVerdict -Stage "tiny-gate" -ActualSeconds 95.0 -Budget $fakeStageBudget
Test-Case "0.05s -> 95s is an overrun (growth above the grace)" ($tinyReal.Exceeded) "real growth of a tiny stage to 95s not caught"

Write-Case "Get-VerifyBudgetStageVerdict: a stage without a budget -> `$null, not 'all good'"
Test-Case "an unknown stage returns `$null" ($null -eq (Get-VerifyBudgetStageVerdict -Stage "no-such-gate" -ActualSeconds 999.0 -Budget $fakeStageBudget)) `
    "a stage without a budget record silently counted as within budget - the coverage check above decides about it, not this function"

Write-Case "verify.ps1: every stage goes through Invoke-VerifyBudgetedStage and Resolve-VerifyBudgetStageResult"
# The per-stage comparison runs inside Invoke-Step (right after each stage's body), and its
# verdict is advisory. verify.ps1 names the wrapper and the one decision
# function; the per-stage verdict line must never feed $script:failures directly again.
Test-Case "verify.ps1 calls Invoke-VerifyBudgetedStage" ($verifyCode -match 'Invoke-VerifyBudgetedStage\b') "verify.ps1 does not call Invoke-VerifyBudgetedStage - the per-stage budget is not measured"
Test-Case "verify.ps1 decides the stage outcome through Resolve-VerifyBudgetStageResult" ($verifyCode -match 'Resolve-VerifyBudgetStageResult\b') "verify.ps1 does not call Resolve-VerifyBudgetStageResult - the 'budget overrun = warning' decision is bypassed"
Test-Case "a per-stage budget overrun does NOT go into `$failures" (-not ($verifyCode -match 'failures\s*\+=.*result\.Verdict')) "verify.ps1 adds the per-stage budget verdict to `$failures again - host load turns a correct PR red again"
Test-Case "a per-stage budget overrun is printed as ::warning:: on CI" ($verifyCode -match '::warning') "no ::warning:: GitHub annotation for a per-stage budget overrun - the warning is lost in the log"

Write-Case "scripts/verify-budget.md: the per-stage block is described, not only recorded"
Test-Case "the document explains the per-stage threshold" ($budgetDocText -match 'verify_budget_stage_multiplier' -and $budgetDocText -match 'verify_budget_stage_grace_seconds') "scripts/verify-budget.md does not describe the per-stage budget keys"
Test-Case "the document shows a sample [budget-stage] line" ($budgetDocText -match '\[budget-stage\]') "no sample of the per-stage verdict output - the number is unreadable a month later (AC-1 of the same file)"

# --- the per-stage verdict is advisory, the measurement runs once --------------------------
#
# Host load alone can push one attempt of a commit just over a stage threshold and the next
# attempt of the same commit well under it (the profile below: infra-tests 3487.5s against a
# 3428.14s threshold). No single sample tells load from regression, so an exceeded stage warns and the gate's own exit
# code alone decides the run (scripts/lib/verify-budget.ps1, the ADVISORY header).
#
# AC-2 (no wall clock as a criterion): every assertion below on a timing VERDICT feeds fixed
# numbers to the pure functions. The only real measurements left assert what host load can only
# make larger (a 60ms sleep is never measured under 60ms), never "fast enough".
Write-Case "Resolve-VerifyBudgetStageResult: audit profile - wall time above the threshold, exit code 0 -> warning, not red"
# Red on the old behaviour (Invoke-Step added the exceeded verdict to $script:failures, and
# Resolve-VerifyBudgetStageResult did not exist), green on the new one.
$auditBudget = [pscustomobject]@{ StageMultiplier = 2.0; StageGraceSeconds = 30.0; Stages = ([ordered]@{ "infra-tests" = 1714.07 }) }
$auditVerdict = Get-VerifyBudgetStageVerdict -Stage "infra-tests" -ActualSeconds 3487.5 -Budget $auditBudget
Test-Case "3487.5s against a 3428.14s threshold - EXCEEDED (profile input)" ($auditVerdict.Exceeded) "the audit profile did not exceed the budget - the test below checks nothing"
$auditResult = [pscustomobject]@{ Stage = "infra-tests"; Seconds = 3487.5; ExitCode = 0; Verdict = $auditVerdict }
$auditOutcome = Resolve-VerifyBudgetStageResult -Result $auditResult -Title "infra tests"
Test-Case "no failures - the run is green" (@($auditOutcome.Failures).Count -eq 0) "a budget overrun with exit code 0 turned the run red: $(@($auditOutcome.Failures) -join '; ') - host load decides the verdict again"
Test-Case "exactly one warning with a [budget-stage] line" (@($auditOutcome.Warnings).Count -eq 1 -and $auditOutcome.Warnings[0] -match 'status=EXCEEDED') "the overrun did not reach the warnings: $(@($auditOutcome.Warnings) -join '; ')"

Write-Case "Resolve-VerifyBudgetStageResult: light-gates CPU stage (mojibake 49.9s CPU against 47.2s) -> warning, not red"
$mojibakeBudget = [pscustomobject]@{ StageMultiplier = 2.0; StageGraceSeconds = 30.0; Stages = ([ordered]@{ "mojibake" = 17.20 }) }
$mojibakeVerdict = Get-VerifyBudgetStageVerdict -Stage "mojibake" -ActualSeconds 49.9 -Budget $mojibakeBudget
Test-Case "49.9s - EXCEEDED (profile input)" ($mojibakeVerdict.Exceeded) "the mojibake profile did not exceed the budget"
$mojibakeOutcome = Resolve-VerifyBudgetStageResult -Result ([pscustomobject]@{ Stage = "mojibake"; Seconds = 49.9; ExitCode = 0; Verdict = $mojibakeVerdict }) -Title "mojibake"
Test-Case "no failures" (@($mojibakeOutcome.Failures).Count -eq 0) "a CPU overrun under load turned light-gates red"
Test-Case "one warning" (@($mojibakeOutcome.Warnings).Count -eq 1) "the overrun did not reach the warnings"

Write-Case "Resolve-VerifyBudgetStageResult: a non-zero gate exit code always turns red, within budget or not"
$okVerdict = Get-VerifyBudgetStageVerdict -Stage "mojibake" -ActualSeconds 19.8 -Budget $mojibakeBudget
$failInBudget = Resolve-VerifyBudgetStageResult -Result ([pscustomobject]@{ Stage = "mojibake"; Seconds = 19.8; ExitCode = 1; Verdict = $okVerdict }) -Title "mojibake"
Test-Case "code 1 within budget -> failure named after the stage" (@($failInBudget.Failures).Count -eq 1 -and $failInBudget.Failures[0] -eq "mojibake") "a gate failing on content did not turn the run red"
Test-Case "code 1 within budget -> no warning" (@($failInBudget.Warnings).Count -eq 0) "a stage within budget produced a warning"
$failOverBudget = Resolve-VerifyBudgetStageResult -Result ([pscustomobject]@{ Stage = "mojibake"; Seconds = 49.9; ExitCode = 1; Verdict = $mojibakeVerdict }) -Title "mojibake"
Test-Case "code 1 and an overrun -> one failure and one warning" (@($failOverBudget.Failures).Count -eq 1 -and @($failOverBudget.Warnings).Count -eq 1) "Failures=$(@($failOverBudget.Failures).Count) Warnings=$(@($failOverBudget.Warnings).Count)"
$noBudget = Resolve-VerifyBudgetStageResult -Result ([pscustomobject]@{ Stage = "no-such-gate"; Seconds = 999.0; ExitCode = 0; Verdict = $null }) -Title "no-such-gate"
Test-Case "stage without a budget (Verdict=`$null), code 0 -> neither failure nor warning" (@($noBudget.Failures).Count -eq 0 -and @($noBudget.Warnings).Count -eq 0) "a stage without a budget record produced a failure or a warning"

Write-Case "Invoke-VerifyBudgetedStage: a stage that exceeded its budget runs exactly once - no retry"
# A 60ms sleep against a 0.03s effective threshold: host load can only lengthen the sleep, so
# Exceeded=true holds on a loaded runner too (AC-2) - nothing here asserts "fast enough".
$overCallCount = 0
$overBudget = [pscustomobject]@{ StageMultiplier = 2.0; StageGraceSeconds = 0.02; Stages = ([ordered]@{ "over-gate" = 0.01 }) }
$overBody = { $script:overCallCount++; Start-Sleep -Milliseconds 60; $global:LASTEXITCODE = 0 }
$overResult = Invoke-VerifyBudgetedStage -Stage "over-gate" -Body $overBody -Budget $overBudget
Test-Case "the body was called exactly once" ($overCallCount -eq 1) "the body was called $overCallCount time(s) - a retry for the sake of a warning only wastes a loaded runner's time"
Test-Case "Verdict.Exceeded=true (a 60ms sleep is never shorter than 60ms)" ($overResult.Verdict.Exceeded) "Seconds=$($overResult.Seconds) - the measurement did not exceed the 0.03s threshold"
Test-Case "ExitCode=0 - an overrun does not touch the gate exit code" ($overResult.ExitCode -eq 0) "ExitCode=$($overResult.ExitCode)"
Test-Case "the result has no Retried field" ($null -eq $overResult.PSObject.Properties['Retried']) "the result still has a Retried field - the confirming retry was not removed"

Write-Case "Invoke-VerifyBudgetedStage: a non-zero body exit code reaches the result"
$exitCodeCallCount = 0
$exitCodeBudget = [pscustomobject]@{ StageMultiplier = 2.0; StageGraceSeconds = 0.02; Stages = ([ordered]@{ "exitcode-gate" = 0.01 }) }
$exitCodeBody = { $script:exitCodeCallCount++; $global:LASTEXITCODE = 1 }
$exitCodeResult = Invoke-VerifyBudgetedStage -Stage "exitcode-gate" -Body $exitCodeBody -Budget $exitCodeBudget
Test-Case "the body was called once" ($exitCodeCallCount -eq 1) "the body was called $exitCodeCallCount time(s)"
Test-Case "ExitCode=1" ($exitCodeResult.ExitCode -eq 1) "ExitCode=$($exitCodeResult.ExitCode) - a gate failure on content was lost"
Test-Case "Resolve-VerifyBudgetStageResult turns such a result red" (@((Resolve-VerifyBudgetStageResult -Result $exitCodeResult -Title "exitcode gate").Failures).Count -eq 1) "the failed stage did not reach the failures"

# --- CPU time for network-free light-gates stages -------------------------------------------
#
# AC-1's own provenance: the confirming retry cut false reds but did not reach zero
# (11/7 days before -> 2/~22h after, both cases the RETRY itself also exceeding under sustained
# `light-gates` contention). Wall-clock cannot tell that apart from a real 3x regression on the
# same stage - both produce the same number. The fix classifies stages: the 17
# `prGatesJob=light-gates` stages verified (by reading their source, see
# scripts/lib/verify-budget.ps1's own comment above $script:VerifyBudgetLastChildCpuSeconds) to
# do no network/subprocess I/O measure CPU time instead of wall clock; the one that does
# (`label-dictionary-check`, confirmed `gh api` calls) keeps wall-clock, unchanged (its retry since removed).
#
# The FIRST version of this section did not actually prove any of that: it measured
# [System.Diagnostics.Process]::GetCurrentProcess() (the CURRENT/test-runner process), while
# every real `cpuTimeBudget: true` stage in verify.ps1 runs its own work in a SEPARATE child
# `pwsh -File` process - exactly what CI's own mojibake run showed (actual=0.51s against
# baseline=17.20s: the parent barely touched the CPU while the child did the real work). Every
# case below therefore drives Invoke-VerifyBudgetedStage through Invoke-VerifyBudgetedGateProcess
# - the same production helper verify.ps1 itself calls - so a body that does NOT spawn a real
# child process would now hard-throw (see Invoke-VerifyBudgetedStageAttempt's own error path),
# and these tests would have failed to even run against the reviewed head (84e93565), let alone
# pass for the right reason.

$psExe = (Get-Process -Id $PID).Path

Write-Case "Test-VerifyBudgetUsesCpuTime: the light-gates stage classification is read from scripts/gates.json (AC-1)"
foreach ($cpuStage in @('mojibake', 'link-check', 'ps1-bom-check', 'comment-language', 'context-size')) {
    Test-Case "$cpuStage is measured by CPU time" (Test-VerifyBudgetUsesCpuTime -Stage $cpuStage) "$cpuStage must have `"cpuTimeBudget`": true in scripts/gates.json - it is a confirmed network-free light-gates stage"
}
Test-Case "label-dictionary-check stays on wall-clock (networked - 'gh api')" (-not (Test-VerifyBudgetUsesCpuTime -Stage 'label-dictionary-check')) "label-dictionary-check was switched to CPU time, but it calls 'gh api' - that would hide a real network regression (verify-budget.md 'Why a flat multiplier' neighbor)"
Test-Case "infra-tests stays on wall-clock (not part of light-gates, already without a retry)" (-not (Test-VerifyBudgetUsesCpuTime -Stage 'infra-tests')) "infra-tests must not be reclassified - it is not in light-gates and was not in this issue's scope"

Write-Case "Invoke-VerifyBudgetedStage: a CPU stage does not go red from a CHILD process's Start-Sleep, even when the sleep is longer than the wall-clock threshold (AC-1 - contention immunity)"
# Start-Sleep in a REAL CHILD pwsh process simulates exactly what `light-gates`' runner
# contention does to a real gate: wall time balloons (here to 500ms) while the CHILD process
# does almost no CPU work to get there. Routed through Invoke-VerifyBudgetedGateProcess - the
# same helper verify.ps1 itself calls for every cpuTimeBudget=true stage - so this proves the
# CHILD's own TotalProcessorTime is what gets measured, not the test runner's.
#
# The old version asserted `Seconds < 1.0` and a verdict against a 0.05s
# budget - i.e. that pwsh's own startup CPU stays under one second, which a loaded runner broke
# (the audited commit's attempt 2: "Retried=false ..." failed). The property under test is "the sleep is
# not counted", so the reference is this same call's own wall time, which load only lengthens:
# a 3s sleep must leave the measured CPU at least 1.5s below the wall time around the call.
$cpuSleepBudget = [pscustomobject]@{ StageMultiplier = 2.0; StageGraceSeconds = 30.0; Stages = ([ordered]@{ "mojibake" = 17.20 }) }
$cpuSleepBody = {
    Invoke-VerifyBudgetedGateProcess -Exe $psExe -ArgumentList @("-NoProfile", "-Command", "Start-Sleep -Milliseconds 3000")
}
$cpuSleepWall = [System.Diagnostics.Stopwatch]::StartNew()
$cpuSleepResult = Invoke-VerifyBudgetedStage -Stage "mojibake" -Body $cpuSleepBody -Budget $cpuSleepBudget
$cpuSleepWall.Stop()
Test-Case "the child process's CPU time does not count the 3s sleep (Seconds + 1.5 < wall)" (($cpuSleepResult.Seconds + 1.5) -lt $cpuSleepWall.Elapsed.TotalSeconds) "Seconds=$($cpuSleepResult.Seconds), wall=$([math]::Round($cpuSleepWall.Elapsed.TotalSeconds, 2)) - the child process's sleep got into the measurement, the measurement did not switch to its CPU time"

Write-Case "Invoke-VerifyBudgetedGateProcess: Process.Start() returning `$null - retry, then an explicit error (CI run 36235677102)"
# CI on the Linux self-hosted runner threw the DOWNSTREAM "body never called the helper" error
# for this exact contention-immunity test, even though the body plainly calls it - a symptom
# that only fits `[System.Diagnostics.Process]::Start` returning $null (member access on $null
# stays $null in PowerShell without throwing, so TotalProcessorTime.TotalSeconds - a non-
# nullable double - silently became $null too). $StartAction is the only way to reproduce that
# specific return value deterministically; a real OS-level start race cannot be forced on
# demand (same reasoning as New-DirectoryWithRetry's own -Action injection point above it).
$startAttempts = 0
$flakyThenOkStart = {
    param($psi)
    $script:startAttempts++
    if ($script:startAttempts -lt 2) { return $null }
    return [System.Diagnostics.Process]::Start($psi)
}
Invoke-VerifyBudgetedGateProcess -Exe $psExe -ArgumentList @("-NoProfile", "-Command", "exit 0") -StartAction $flakyThenOkStart | Out-Null
Test-Case "first attempt returned `$null, the second a real process -> no error, LASTEXITCODE=0" ($startAttempts -eq 2 -and $LASTEXITCODE -eq 0) "startAttempts=$startAttempts, LASTEXITCODE=$LASTEXITCODE - a retry after a null start must ask once more and then measure the real child process"

$startAttempts = 0
$alwaysNullStart = { param($psi) $script:startAttempts++; return $null }
$threwOnExhaustedStart = $false
$exhaustedStartMessage = $null
try {
    Invoke-VerifyBudgetedGateProcess -Exe $psExe -ArgumentList @("-NoProfile", "-Command", "exit 0") -StartAction $alwaysNullStart -MaxStartAttempts 3 -RetryDelayMilliseconds 1 | Out-Null
}
catch {
    $threwOnExhaustedStart = $true
    $exhaustedStartMessage = $_.Exception.Message
}
Test-Case "3 attempts, Start() always `$null -> an explicit error about Process.Start, not the later one about 'did not call the helper'" ($threwOnExhaustedStart -and $exhaustedStartMessage -match 'Process\]::Start') "threw=$threwOnExhaustedStart message='$exhaustedStartMessage' - after the attempts are exhausted a clear error must be thrown from Invoke-VerifyBudgetedGateProcess itself, not a vague error from Invoke-VerifyBudgetedStageAttempt"
Test-Case "startAttempts=3 - all MaxStartAttempts used, did not throw early" ($startAttempts -eq 3) "startAttempts=$startAttempts, expected 3"

Write-Case "Invoke-VerifyBudgetedStage: a CPU stage with a real regression in the CHILD process keeps going red, the threshold is not tied to machine speed (AC-2)"
# review finding (b): the first version of this case burned CPU inline in the test runner's own
# process, which the reviewed bug also happened to measure - so it passed for the wrong reason
# and never exercised Invoke-VerifyBudgetedGateProcess at all. This version spawns
# scripts/tests/fixtures/verify-budget-cpu-work.ps1 as a real child `pwsh -File` process, exactly
# the way every real gate is invoked from verify.ps1.
#
# review finding (c): a threshold hard-coded to one machine's measured seconds (the old
# "1.59-1.89s CPU on the dev machine" comment) is exactly the machine-speed dependency the
# coordinator's review explicitly ruled out. Instead, a "baseline" iteration count's CPU cost
# is measured LIVE, on whichever machine runs this test, and the stage budget/grace are
# DERIVED from that live number - the "3x baseline" regression case AC-2 itself asks for,
# expressed as a ratio over a live measurement rather than an absolute number tuned to one run.
$fixturePath = Join-Path $script:RepoRoot "scripts\tests\fixtures\verify-budget-cpu-work.ps1"
$baselineIterations = 2000000
Invoke-VerifyBudgetedGateProcess -Exe $psExe -ArgumentList @("-NoProfile", "-File", $fixturePath, "-Iterations", "$baselineIterations")
$baselineChildSeconds = $script:VerifyBudgetLastChildCpuSeconds
Test-Case "baseline (2,000,000 iterations, child process) measured and positive" ($baselineChildSeconds -gt 0) "baseline child-process CPU time not measured or not positive: $baselineChildSeconds - a live measurement is required so the test threshold does not depend on machine speed (review finding (c))"

#
# The old second assertion here demanded Exceeded against a 2x-of-baseline
# threshold - true only while pwsh's fixed startup CPU stays small next to the work, which a
# loaded runner inflates. The verdict arithmetic is covered with fixed numbers above; what only
# a real child can prove is that more work in the child measures as more CPU.
$regressedIterations = $baselineIterations * 3
Invoke-VerifyBudgetedGateProcess -Exe $psExe -ArgumentList @("-NoProfile", "-File", $fixturePath, "-Iterations", "$regressedIterations")
$regressedChildSeconds = $script:VerifyBudgetLastChildCpuSeconds
Test-Case "3x iterations (a real child pwsh -File) cost more CPU time than the live baseline" ($regressedChildSeconds -gt $baselineChildSeconds) "regressed=$regressedChildSeconds, baseline=$baselineChildSeconds - 3x iterations in the child process must cost more CPU time than the baseline of the same process on the same machine"

# --- staleness guard for the gates.json-based classification -----------------------------
#
# The classification itself (moved to scripts/gates.json's "cpuTimeBudget" field, review point
# (4)) can go stale the same way the old hand-written array could: a future PR adds a network or
# subprocess call to one of these 17 scripts without flipping its classification back to
# wall-clock, quietly reintroducing the exact masking CPU time was first rejected for (a
# network wait reading near-zero CPU time). This greps every gate's OWN script source
# (via its `path` in gates.json) for the same network/subprocess patterns the classification
# itself was built from - the file's own header above (scripts/lib/verify-budget.ps1) names them.
Write-Case "Staleness guard: a cpuTimeBudget=true stage with a network/subprocess call in its script -> red"
$networkOrSubprocessPattern = 'gh\s+(api|issue|pr|run|repos)|Invoke-RestMethod|Invoke-WebRequest|Start-Process|Start-Job'
$cpuTimeGates = @($gatesJson.gates | Where-Object { $_.cpuTimeBudget -eq $true })
Test-Case "at least one cpuTimeBudget=true stage found in gates.json" ($cpuTimeGates.Count -gt 0) "no stage with `"cpuTimeBudget`": true found in scripts/gates.json - the guard checks nothing, the classification may have been lost in a merge"
$staleCpuTimeGates = @()
foreach ($gate in $cpuTimeGates) {
    $gateScriptPath = Join-Path $script:RepoRoot $gate.path
    if (-not (Test-Path -LiteralPath $gateScriptPath)) {
        throw "verify-budget staleness guard: path '$($gate.path)' of gate '$($gate.id)' from gates.json not found - the manifest drifted from the tree"
    }
    $gateScriptText = [System.IO.File]::ReadAllText($gateScriptPath, [System.Text.Encoding]::UTF8)
    $gateScriptLines = $gateScriptText -split "`r`n|`n"
    $gateScriptCode = ($gateScriptLines | Where-Object { $_.TrimStart() -notmatch '^#' }) -join "`n"
    if ($gateScriptCode -match $networkOrSubprocessPattern) { $staleCpuTimeGates += $gate.id }
}
Test-Case "no cpuTimeBudget=true stages with a network/subprocess call in their own script" ($staleCpuTimeGates.Count -eq 0) `
    "stages are marked `"cpuTimeBudget`": true in gates.json, but their own script makes a network/subprocess call ($networkOrSubprocessPattern): $($staleCpuTimeGates -join ', ') - child-process CPU time would hide a real network/subprocess regression there, exactly why label-dictionary-check stays on wall-clock"

Write-Case "infra-tests: the per-stage budget threshold is below the hard watchdog timeout"
$verifyText = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot "scripts\verify.ps1"), [System.Text.Encoding]::UTF8)
$timeoutMatch = [regex]::Match($verifyText, '\[int\]\$InfraTestsTimeoutSeconds\s*=\s*(\d+)')
Test-Case "the infra-tests timeout value is found in verify.ps1" $timeoutMatch.Success "[int]`$InfraTestsTimeoutSeconds = N not found"
if ($timeoutMatch.Success) {
    $infraThreshold = [double]$budget.Stages['infra-tests'] * $budget.StageMultiplier + $budget.StageGraceSeconds
    $infraTimeout = [int]$timeoutMatch.Groups[1].Value
    Test-Case "infra-tests budget threshold ($infraThreshold) < timeout ($infraTimeout), otherwise the budget can never fire" ($infraThreshold -lt $infraTimeout) "the watchdog kills the run before the budget goes red - a dead check"
    Test-Case "infra-tests timeout ($infraTimeout) < the 90-minute limit of the verify.yml job" ($infraTimeout -lt 5400) "the timeout does not fit into timeout-minutes: 90"
}

Complete-Tests
