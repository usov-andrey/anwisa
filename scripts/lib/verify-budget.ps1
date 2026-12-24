# verify.ps1's own recorded run-time budget.
#
# anwisa used to inherit scripts/timings.md from the game repository this harness was
# originally grown inside (three pinned numbers - see AGENTS.md's "Where the harness came
# from" for that provenance; not restated here, this file stays inside the platform-free
# scan's own scan roots). It was deleted along with the game-layer harness strip -
# correctly, since it described a pipeline anwisa does not run - but nothing replaced it:
# verify.ps1 measures its own TOTAL runtime and prints it, but until this file
# nothing compared that number to anything, so a time regression was invisible by
# construction (green exit code either way).
#
# scripts/verify-budget.md is the single recorded place for the numbers themselves (date,
# machine, surface composition, revision policy) - this file only parses the one
# machine-readable block it defines and does the comparison. Keeping the numbers in exactly
# one file (the .md) is deliberate: a second copy here would be the same "two places for one
# fact" failure mode this repository already hit with its own tracker labels.

# Reads scripts/verify-budget.md's fenced key=value block and returns the recorded budget.
# Throws - never returns a silent default - if the file, the block, or either key is
# missing/unparseable: skill dev-process 1.4 ("a missing tool is a failure, not a skip")
# applies to this budget exactly as it does to any other verify.ps1 input, and a silently
# assumed budget would defeat the entire point of AC-2 (comparing against a REAL, RECORDED
# number, not a number nobody actually set).
function Get-VerifyBudget {
    param(
        [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot)
    )
    $path = Join-Path $RepoRoot "scripts/verify-budget.md"
    if (-not (Test-Path -LiteralPath $path)) {
        throw "verify-budget: scripts/verify-budget.md not found - without it there is nothing to compare TOTAL against."
    }
    $text = [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8)

    $totalMatch = [regex]::Match($text, '(?m)^verify_budget_total_seconds=(?<n>[0-9]+(?:\.[0-9]+)?)\s*$')
    if (-not $totalMatch.Success) {
        throw "verify-budget: line 'verify_budget_total_seconds=<number>' not found in scripts/verify-budget.md - the file format changed without updating the parser."
    }
    $multiplierMatch = [regex]::Match($text, '(?m)^verify_budget_multiplier=(?<n>[0-9]+(?:\.[0-9]+)?)\s*$')
    if (-not $multiplierMatch.Success) {
        throw "verify-budget: line 'verify_budget_multiplier=<number>' not found in scripts/verify-budget.md - the file format changed without updating the parser."
    }

    $totalSeconds = [double]::Parse($totalMatch.Groups['n'].Value, [System.Globalization.CultureInfo]::InvariantCulture)
    $multiplier = [double]::Parse($multiplierMatch.Groups['n'].Value, [System.Globalization.CultureInfo]::InvariantCulture)
    if ($totalSeconds -le 0) {
        throw "verify-budget: verify_budget_total_seconds must be positive, got $totalSeconds."
    }
    if ($multiplier -le 0) {
        throw "verify-budget: verify_budget_multiplier must be positive, got $multiplier."
    }

    # Per-stage budget. The flat TOTAL ceiling above cannot see a single
    # stage going bad: TOTAL is ~1655s and its threshold ~4965s, so a 30s gate growing to 300s
    # is invisible inside the noise of everything else. These two keys plus the
    # `stage=<id> seconds=<n>` lines below give every stage its own ceiling.
    $stageMultiplierMatch = [regex]::Match($text, '(?m)^verify_budget_stage_multiplier=(?<n>[0-9]+(?:\.[0-9]+)?)\s*$')
    if (-not $stageMultiplierMatch.Success) {
        throw "verify-budget: line 'verify_budget_stage_multiplier=<number>' not found in scripts/verify-budget.md - the file format changed without updating the parser."
    }
    $stageGraceMatch = [regex]::Match($text, '(?m)^verify_budget_stage_grace_seconds=(?<n>[0-9]+(?:\.[0-9]+)?)\s*$')
    if (-not $stageGraceMatch.Success) {
        throw "verify-budget: line 'verify_budget_stage_grace_seconds=<number>' not found in scripts/verify-budget.md - the file format changed without updating the parser."
    }
    $stageMultiplier = [double]::Parse($stageMultiplierMatch.Groups['n'].Value, [System.Globalization.CultureInfo]::InvariantCulture)
    $stageGrace = [double]::Parse($stageGraceMatch.Groups['n'].Value, [System.Globalization.CultureInfo]::InvariantCulture)
    if ($stageMultiplier -le 0) {
        throw "verify-budget: verify_budget_stage_multiplier must be positive, got $stageMultiplier."
    }
    if ($stageGrace -lt 0) {
        throw "verify-budget: verify_budget_stage_grace_seconds cannot be negative, got $stageGrace."
    }

    $profileMatch = [regex]::Match($text, '(?m)^verify_profile_supplier_execution_median_seconds=(?<n>[0-9]+(?:\.[0-9]+)?)\s*$')
    if (-not $profileMatch.Success) {
        throw "verify-budget: expected 'verify_profile_supplier_execution_median_seconds=<number>' in scripts/verify-budget.md."
    }
    $profileMedian = [double]::Parse($profileMatch.Groups['n'].Value, [System.Globalization.CultureInfo]::InvariantCulture)
    if ($profileMedian -le 0) {
        throw "verify-budget: verify_profile_supplier_execution_median_seconds must be positive, got $profileMedian."
    }

    $stages = [ordered]@{}
    foreach ($m in [regex]::Matches($text, '(?m)^stage=(?<id>[^\s=]+)\s+seconds=(?<n>[0-9]+(?:\.[0-9]+)?)\s*$')) {
        $id = $m.Groups['id'].Value
        if ($stages.Contains($id)) {
            throw "verify-budget: stage '$id' is recorded twice in scripts/verify-budget.md - two records for one fact."
        }
        $stages[$id] = [double]::Parse($m.Groups['n'].Value, [System.Globalization.CultureInfo]::InvariantCulture)
    }
    if ($stages.Count -eq 0) {
        throw "verify-budget: no 'stage=<id> seconds=<number>' line found in scripts/verify-budget.md - the per-stage budget block is empty."
    }

    return [pscustomobject]@{
        TotalSeconds      = $totalSeconds
        Multiplier        = $multiplier
        Threshold         = [math]::Round($totalSeconds * $multiplier, 2)
        StageMultiplier   = $stageMultiplier
        StageGraceSeconds = $stageGrace
        ProfileSupplierExecutionMedianSeconds = $profileMedian
        Stages            = $stages
    }
}

# Per-stage verdict. A stage is EXCEEDED only when BOTH hold:
#
#   actual > baseline * StageMultiplier   AND   actual - baseline > StageGraceSeconds
#
# The multiplier alone is unusable at the bottom of the range, and not hypothetically: several
# recorded stages run in hundredths of a second (`required-reading` at 0.04s), where scheduler
# noise routinely doubles the number. A 2x gate on those would be red most mornings and
# switched off by the end of the week - the exact failure scripts/verify-budget.md's own "Why a
# flat multiplier" section warns about. The grace makes the gate ask a question worth asking:
# did this stage get materially slower in wall-clock terms, not just proportionally.
#
# A stage with no recorded budget returns $null here - "unbudgeted" is not "fine". Deciding what
# to do about it belongs to the caller: verify.ps1's own coverage test
# (scripts/tests/verify-budget.tests.ps1) is what turns a gates.json stage with no budget record
# into a failure, so a new gate cannot slip in unmeasured.
function Get-VerifyBudgetStageVerdict {
    param(
        [Parameter(Mandatory)][string]$Stage,
        [Parameter(Mandatory)][double]$ActualSeconds,
        [Parameter(Mandatory)][pscustomobject]$Budget
    )
    if (-not $Budget.Stages.Contains($Stage)) { return $null }
    $baseline = [double]$Budget.Stages[$Stage]
    $threshold = [math]::Round($baseline * $Budget.StageMultiplier, 2)
    $exceeded = ($ActualSeconds -gt $threshold) -and (($ActualSeconds - $baseline) -gt $Budget.StageGraceSeconds)
    $status = if ($exceeded) { "EXCEEDED" } else { "OK" }
    $line = "[budget-stage] stage={0} baseline={1:F2} threshold={2:F2} actual={3:F2} status={4}" -f `
        $Stage, $baseline, $threshold, $ActualSeconds, $status
    return [pscustomobject]@{
        Stage     = $Stage
        Exceeded  = $exceeded
        Status    = $status
        Baseline  = $baseline
        Threshold = $threshold
        Line      = $line
    }
}

# Pure comparison, deliberately separate from Get-VerifyBudget above (AC-2 asks
# for "output on both the passing and the exceeding case" - keeping this pure and separate is
# what lets scripts/tests/verify-budget.tests.ps1 exercise both branches directly, with made-
# up numbers, instead of needing a real multi-hundred-second verify.ps1 run to prove either
# branch actually works).
function Get-VerifyBudgetVerdict {
    param(
        [Parameter(Mandatory)][double]$ActualSeconds,
        [Parameter(Mandatory)][pscustomobject]$Budget
    )
    $exceeded = $ActualSeconds -gt $Budget.Threshold
    $margin = if ($Budget.Threshold -gt 0) { [math]::Round($ActualSeconds / $Budget.Threshold, 2) } else { 0 }
    $status = if ($exceeded) { "EXCEEDED" } else { "OK" }
    $line = "[budget] baseline={0:F2} threshold={1:F2} actual={2:F2} status={3} margin={4}x" -f `
        $Budget.TotalSeconds, $Budget.Threshold, $ActualSeconds, $status, $margin
    return [pscustomobject]@{
        Exceeded = $exceeded
        Status   = $status
        Margin   = $margin
        Line     = $line
    }
}

# The per-stage verdict is ADVISORY - it never turns a run red. History, kept
# because it is the reason for the decision:
#   - A confirming retry was added first (re-run an exceeded stage once, red only on a second
#     exceedance). Both measurements are taken under the same sustained contention, so false
#     reds dropped but never reached zero.
#   - Then the 17 network-free light-gates stages moved to child-process CPU time. CPU time is
#     dampened by contention, not immune to it: one PR's `light-gates` went red four times in a
#     row on one approved head (mojibake 49.9-51.0s CPU against its 47.2s effective threshold,
#     label-dictionary-check 37.6-46.1s wall against 14.9s), every other gate green.
#   - infra-tests (wall clock, no retry - a second run does not fit the job timeout) went red on
#     one PR at 3487.5s against 3428.14s (+1.7%); the same commit on the same runner then
#     measured 3059.5s.
# One commit, one runner, a 12% spread: no threshold separates host load from a regression on
# a single sample, wall clock or CPU. So a stage over its budget prints `[budget-stage] ...
# status=EXCEEDED` as a WARNING (plus a GitHub `::warning::` annotation on CI) and the run's
# verdict stays with the gate's own exit code. A real slowdown is still caught where it can be
# told apart from noise - across many runs: verify-profile-weekly.yml profiles the `[timing]`
# lines every week against the same per-stage budget and opens a triage issue for growth.
# The flat 3x TOTAL ceiling (Get-VerifyBudgetVerdict above) stays red: it is
# coarse enough that load has never reached it.
#
# With no red to confirm, the confirming retry is gone too: it would only re-run an already slow
# stage on an already contended runner to decide a warning.

# Why CPU time (the false reds recurred after the retry): the confirming retry (since removed, see
# above) cut the false-red rate (11/7 days -> 2/~22h) but does not reach zero, because it is
# STILL a wall-clock measurement - if `light-gates`' shared 4-core runner stays contended for
# both the first AND the immediate retry (tens of seconds, not an instant), both measurements
# inflate together and the retry answers nothing. Two candidates were on the table (AC-1)
# and neither is taken as originally framed:
#   - CPU time instead of wall clock, UNCONDITIONALLY - rejected in scripts/verify-budget.md
#     ("Why a flat multiplier" section's neighbor) because several of these stages
#     (`label-dictionary-check`) spend most of their time waiting on `gh api` over the network,
#     where CPU time reads near-zero regardless of how slow the call actually is - switching
#     those to CPU time would hide a real regression in exactly that direction.
#   - An absolute floor for baseline < 30s stages - rejected on its own: the AC-1 recidive
#     numbers (48.85s/34.40s, 80.66s/34.40s) are themselves already within a plausible "real
#     3x regression" range for a 17.20s baseline, so a floor wide enough to absorb contention
#     would also swallow a genuine one - there is no wall-clock number that tells the two apart.
#
# What IS taken: apply CPU time, but only to the stages verified (by reading their own source,
# not by guessing) to do no network/subprocess I/O at all - grepped for `gh api|issue|pr|run`,
# `Invoke-RestMethod`, `Invoke-WebRequest`, `Start-Process`, `Start-Job` across every
# `prGatesJob=light-gates` stage in scripts/gates.json. Exactly one of those 18 stages,
# `label-dictionary-check`, calls `gh` (it was among the stages hit by the false reds too) -
# it keeps the wall-clock measurement, unchanged, and stays exactly as exposed to a
# real network regression as before. The other 17 do file/`git`-local scans only (`git
# ls-files`, `git config core.hooksPath` - both local, no network) with no I/O wait worth
# measuring - each one DOES run as its own child `pwsh -File <gate>.ps1` process (every one of
# these 17 Invoke-Step bodies in verify.ps1 spawns one - see Invoke-VerifyBudgetedGateProcess's
# own header below for why that matters to how the measurement is taken), it is just that
# neither of them makes a network call or waits on one, so CPU time and wall-clock time are
# CLOSE under uncontended load - a local idle-Windows probe read
# mojibake cpu=17.20s/wall=14.28s, comment-language cpu=5.94s/wall=5.17s,
# ps1-bom-check cpu=2.20s/wall=1.98s (CPU running ~1.1-1.2x of wall, not identical, but inside
# the same noise band the existing wall-clock-derived baselines already carry) - which is why
# the EXISTING recorded baselines (scripts/verify-budget.md, medians of past CI runs) stay
# usable as CPU-time baselines without re-measuring anything.
#
# CPU time is NOT immune to `light-gates`' contention "by construction" - that claim did not
# survive contact with real numbers (head 2c565b0, the first CI run where this file's
# live-poll read actually returns a nonzero CPU number instead of the earlier 0.51s/0s bug). Measured on the actual contended self-hosted runner:
# mojibake actual=33.61s (baseline 17.20, wall span for the same run ~45.8s), comment-language
# 12.72s (baseline 6.62), review-scope-closure-check 13.31s (baseline 5.78), link-check 9.46s
# (baseline 4.14), ps1-bom-check 6.62s (baseline 2.78) - roughly double each stage's own
# uncontended baseline, not the same number contention would leave wall-clock at. Contention
# delays WHEN the OS schedules the child, which does not add CPU-seconds of real work by
# itself, but on this runner some of that delay still shows up as counted CPU time (scheduler
# and GC overhead attributed to the process) - CPU time is dampened by contention, not immune
# to it.
#
# This still does not require re-baselining, because scripts/verify-budget.md's stage
# threshold already ANDs two conditions, not one: `actual > baseline*2` AND
# `actual - baseline > 30s` (the 30s grace floor). For mojibake that floor alone requires
# actual > 47.20s (baseline 17.20 + 30) - stricter than the raw `baseline*2` = 34.40s - and the
# measured contended actual of 33.61s clears the REAL effective threshold (47.20s) with a
# 1.40x margin, not the razor-thin 1.02x margin comparing only against 34.40s would suggest.
# The other four measured stages clear their own grace-dominated floor (comment-language
# 36.62s vs actual 12.72s = 2.9x margin; review-scope-closure-check 35.78s vs 13.31s = 2.7x;
# link-check 34.14s vs 9.46s = 3.6x; ps1-bom-check 32.78s vs 6.62s = 5.0x). A real regression in
# one of these 17 (a slower algorithm, more files to scan) still consumes more CPU and still
# reds well before it could be mistaken for this measured contention noise (see AC-2 coverage
# in scripts/tests/verify-budget.tests.ps1, "CPU-time stage" cases).
# The classification used to live here as a hand-written array (`$script:VerifyBudgetCpuTimeStages`). Moved into
# scripts/gates.json's own per-gate "cpuTimeBudget": true field instead - the same file that
# already carries `prGatesJob`/`pwsh7`/`scanUsage` per gate, and the file
# scripts/verify-stage-id-map-check.ps1 already keeps honest against verify.ps1's
# own step list. A second hand-maintained list here would drift from gates.json's `path` field
# exactly the way the tracker labels once did - one fact, one place.
# scripts/tests/verify-budget.tests.ps1's "staleness guard" case greps every gate.path this
# field marks true for the same network/subprocess patterns used to build this classification
# in the first place, so a future PR that adds a `gh api`/`Invoke-RestMethod`/`Start-Process` call to one of these 17 scripts reds instead of silently
# reintroducing the exact masking CPU time was first rejected for.
function Test-VerifyBudgetUsesCpuTime {
    param(
        [Parameter(Mandatory)][string]$Stage,
        [string]$RepoRoot = (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
    )
    $manifest = Get-VerifyBudgetGatesManifest -RepoRoot $RepoRoot
    $gate = $manifest.gates | Where-Object { $_.id -eq $Stage } | Select-Object -First 1
    return [bool]($gate -and $gate.cpuTimeBudget -eq $true)
}

# Cached per dot-source (module-scope), not per call: scripts/gates.json does not change during
# a single verify.ps1 run, and Invoke-VerifyBudgetedStage below calls
# Test-VerifyBudgetUsesCpuTime once per stage -
# re-parsing the same ~200-line JSON file that many times per run is pure waste.
$script:VerifyBudgetGatesManifestCache = $null
function Get-VerifyBudgetGatesManifest {
    param([Parameter(Mandatory)][string]$RepoRoot)
    if (-not $script:VerifyBudgetGatesManifestCache) {
        $path = Join-Path $RepoRoot "scripts/gates.json"
        if (-not (Test-Path -LiteralPath $path)) {
            throw "verify-budget: scripts/gates.json not found - without it there is no CPU/wall-clock classification."
        }
        $script:VerifyBudgetGatesManifestCache = Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json
    }
    return $script:VerifyBudgetGatesManifestCache
}

# [System.Diagnostics.Process]::GetCurrentProcess()
# only ever reports the CURRENT process's own CPU time - never a child's. Every one of the 17
# `cpuTimeBudget: true` gates runs its actual check in a SEPARATE `pwsh -File <gate>.ps1`
# process (verify.ps1's own Invoke-Step bodies - grep confirms none run in-process), so reading
# the parent verify.ps1 process's CPU time measures almost nothing: on CI, mojibake's real run
# read `actual=0.51` against a `baseline=17.20` budget - the parent barely touched the CPU while
# the child did 17s of real work - which is functionally "budget disabled", not "budget immune
# to contention" (AC-2 was not met by that version).
#
# Fixed by having the stage's own body report ITS child's CPU time directly, instead of this
# library inferring it from the outside: Invoke-VerifyBudgetedGateProcess below starts the
# child via [System.Diagnostics.Process]::Start (not the `&` call operator, which returns no
# handle to read TotalProcessorTime from once the child exits - PowerShell does not expose one),
# waits for it, and stashes the child's own TotalProcessorTime here. Invoke-VerifyBudgetedStage
# reads this script-scoped value back out once $Body returns, rather than a return value,
# because several existing non-CPU-time $Body scriptblocks already use their own return value
# for other things (verify.ps1's Invoke-Step does not consume it either way, but nothing here
# should assume that stays true).
$script:VerifyBudgetLastChildCpuSeconds = $null

# Every `cpuTimeBudget: true` stage's Invoke-Step body must call this instead of `& $exe -File
# ...` directly - see the comment above. Also sets $global:LASTEXITCODE to the child's real
# exit code, since Invoke-Step/Invoke-VerifyBudgetedStage key pass/fail off that variable
# exactly as they did for the `&`-operator call this replaces; [System.Diagnostics.Process] does
# not populate it on its own the way the call operator does.
#
# CI failure found on run 36235677102 (Linux self-hosted runner):
# this same contention-immunity test passed 79/79 locally on Windows but threw
# Invoke-VerifyBudgetedStageAttempt's "body never called Invoke-VerifyBudgetedGateProcess"
# error on CI - even though the test body plainly does call it. `TotalSeconds` on a real
# TimeSpan is a non-nullable [double] (a .NET value type can never be $null), and every
# exception path below (a bad $Exe, a Refresh() failure) is a terminating .NET error that
# would propagate with ITS OWN message, not silently vanish into that downstream check. The
# only way $script:VerifyBudgetLastChildCpuSeconds can stay $null after this function runs to
# completion is if `[System.Diagnostics.Process]::Start($psi)` itself returned $null - member
# access on a $null `$proc` returns $null in PowerShell without throwing at all, so
# `$proc.TotalProcessorTime.TotalSeconds` silently becomes $null instead of a real number.
# `Process.Start` returning null this way is documented for UseShellExecute reuse (not our
# case here) but is also a known transient failure under heavy concurrent process-creation
# load - exactly the contention this file's own header (New-DirectoryWithRetry, Get-FreePort)
# already retries around for other OS-level races on this same
# self-hosted runner. A bounded retry is the same fix, applied to process start instead of
# directory creation or port binding; a $proc that is STILL null after retrying is a real,
# non-transient problem and must throw loudly and specifically here - not fall through to
# leave the caller guessing via a misleading "you forgot to call the helper" message.
#
# Round 3 (CI runs 36238053540/36238053542, still on head 50645e08, AFTER the round-2 retry
# above already landed): the exact same downstream "body never called the helper" error fired
# again - but this time the exception location was verify-budget.ps1's OWN throw at what was
# then line 394 (the check inside Invoke-VerifyBudgetedStageAttempt), not the round-2 "Start
# returned `$null after N attempts" message added below. That rules out Start() returning
# $null on every one of the retry attempts (that path throws ITS OWN message, never reaches
# the downstream check) - the round-2 retry loop must have exited normally (a truthy $proc,
# no exception) yet still left $script:VerifyBudgetLastChildCpuSeconds `$null. Since the
# read is unconditional once $proc is truthy, this can only happen if $proc.WaitForExit(),
# $proc.Refresh(), or the TotalProcessorTime read itself failed in some way that the round-2
# code did not retry around - it only retried Process.Start() returning $null, not a failure
# anywhere later in the same measurement. Round 3 widened the retry to wrap the WHOLE
# start-wait-measure sequence per attempt, catching any exception AND treating a still-`$null`
# CPU-time read as retriable.
#
# Round 4 (CI run 36241382068, head 22adf04f, AFTER round 3's widened retry landed): STILL
# failed, with round 3's OWN "could not start and measure the child process... after N
# attempts" message (Russian text in the actual thrown string, translated here), and the
# embedded $lastFailure text was round 3's own "TotalProcessorTime.TotalSeconds came back
# null after Refresh()" - proving all 3 retry attempts hit the exact same null read, not a
# transient race. Confirmed this exact test (the CPU-stage-immune-to-child-Start-Sleep one)
# has thrown on EVERY CI run on this branch since before round 2 (checked run 36235677102, head
# f3197f92) - a 100% reproduction rate is a deterministic bug, not contention; retrying an
# operation that fails the same way every time cannot fix it, which is why rounds 2 and 3 only
# ever moved where the same failure surfaced. The one thing distinguishing this specific test
# from every other cpuTimeBudget caller: its child (`Start-Sleep -Milliseconds 500`) does
# almost no real CPU work before exiting - exactly the case where a known Linux .NET quirk
# bites: calling `.Refresh()` AFTER `WaitForExit()` has already reaped the child (WaitForExit
# on Unix collects the exit status via wait4(), which also hands back the child's final CPU
# usage internally) discards that already-correct cached value and forces a fresh read of
# `/proc/<pid>/stat` for a PID that no longer exists post-reap, which is what actually goes
# missing for a child too short-lived/low-CPU to have left other traces around it. Round 4's
# fix dropped the explicit `.Refresh()` call, theorizing `WaitForExit()` alone already
# reaps the exit status and its CPU total.
#
# Round 5 (CI run 36245546260, head 65d1dd71, AFTER round 4's Refresh()-removal landed):
# round 4's own fix broke the NORMAL case it never touched before - the AC-2 baseline
# measurement (a real, genuinely CPU-heavy 2,000,000-iteration child, scripts/tests/verify-
# budget.tests.ps1 line ~361) now ALSO measured 0 CPU-seconds, so the AC-2 regression-
# detection test itself failed (a 3x-iteration child no longer measured as costing more than
# its own baseline, because the baseline was itself a false zero). Proves round 4's theory
# wrong: on this runner, without an explicit `.Refresh()`, `TotalProcessorTime` keeps
# whatever value was cached at/near `Process.Start()` (effectively zero) for the ENTIRE life
# of the `$proc` object, never the true post-exit total - `WaitForExit()` alone does not
# refresh it. Round 5 restored `.Refresh()` right after `WaitForExit()`, in the same spot,
# theorizing that would be enough.
#
# Round 6 (CI run 36249908714, head 1e8d94eb, AFTER round 5's Refresh()-restore landed):
# the EXACT SAME 3 assertions failed again, with the EXACT SAME "baseline=0" signature -
# i.e. calling `.Refresh()` immediately after `.WaitForExit()` still reads back 0.0 on this
# runner, disproving round 5's fix too (it passed 82/82 locally on Windows both times,
# confirming this is a real Windows-vs-this-Linux-host difference, not this branch's own
# logic being wrong the same way twice). The common failure shape across every attempt that
# reads `TotalProcessorTime` ONLY after the child has already exited and been reaped
# (WaitForExit() collects the exit status via wait4(), which discards the process's `/proc`
# entry) is that any read taken strictly post-exit is unreliable on this specific host,
# regardless of whether `.Refresh()` is called - both "no Refresh()" (round 4) and "Refresh()
# right after WaitForExit()" (round 5) are still POST-exit reads, so both produced the same
# 0.0. Round 6 stops trying to guess the right post-exit incantation and instead samples
# `TotalProcessorTime` WHILE the child is still alive (before it can be reaped at all),
# keeping the highest value seen across the process's lifetime plus one final post-exit
# read - so measurement no longer depends on whatever this host does with an already-exited
# PID's accounting. A near-zero-CPU child (round 4's `Start-Sleep` case) still legitimately
# reports ~0 this way (it never uses meaningful CPU while it's alive either), so this does not
# reintroduce a way to mask a genuine regression the way dropping the fallback would.
function Invoke-VerifyBudgetedGateProcess {
    param(
        [Parameter(Mandatory)][string]$Exe,
        [Parameter(Mandatory)][string[]]$ArgumentList,
        [int]$MaxStartAttempts = 3,
        [int]$RetryDelayMilliseconds = 200,
        # Injection point for scripts/tests/verify-budget.tests.ps1 only (same reasoning as
        # New-DirectoryWithRetry's own -Action parameter above): a real `Process.Start`
        # returning $null needs genuine OS-level process-creation contention to reproduce on
        # demand, which a test cannot force reliably. A fake StartAction proves the retry LOOP
        # and the clear-throw-after-exhausting-attempts behaviour deterministically instead.
        # Real callers never pass this and get the real [System.Diagnostics.Process]::Start.
        [scriptblock]$StartAction = { param($psi) [System.Diagnostics.Process]::Start($psi) },
        # Round 6: how often to sample the LIVE process's CPU time while it is still running,
        # so a slow post-exit /proc read on this host is never the only source of truth.
        [int]$PollMilliseconds = 20
    )
    $lastFailure = $null
    for ($attempt = 1; $attempt -le $MaxStartAttempts; $attempt++) {
        try {
            $psi = [System.Diagnostics.ProcessStartInfo]::new()
            $psi.FileName = $Exe
            foreach ($arg in $ArgumentList) { $psi.ArgumentList.Add($arg) }
            $psi.UseShellExecute = $false
            $psi.CreateNoWindow = $true
            $proc = & $StartAction $psi
            if (-not $proc) {
                throw "[System.Diagnostics.Process]::Start returned `$null"
            }
            # Round 6: poll the LIVE process's own TotalProcessorTime while it still exists,
            # keeping the maximum observed value - this is the measurement that must not
            # depend on this host's post-exit /proc accounting at all. A best-effort read: a
            # race where the process exits between the HasExited check and Refresh() just
            # means this particular sample is skipped, not an error (the loop condition or the
            # post-exit read below still cover that case).
            $maxCpuSeconds = 0.0
            while (-not $proc.HasExited) {
                Start-Sleep -Milliseconds $PollMilliseconds
                try {
                    $proc.Refresh()
                    if (-not $proc.HasExited) {
                        $liveCpuSeconds = $proc.TotalProcessorTime.TotalSeconds
                        if ($null -ne $liveCpuSeconds -and $liveCpuSeconds -gt $maxCpuSeconds) {
                            $maxCpuSeconds = $liveCpuSeconds
                        }
                    }
                }
                catch {
                    # Process exited mid-poll (a genuine race, not this host's post-exit
                    # accounting quirk) - fall through to the loop's own exit check.
                }
            }
            $proc.WaitForExit()
            try {
                $proc.Refresh()
                $postExitCpuSeconds = $proc.TotalProcessorTime.TotalSeconds
                if ($null -ne $postExitCpuSeconds -and $postExitCpuSeconds -gt $maxCpuSeconds) {
                    $maxCpuSeconds = $postExitCpuSeconds
                }
            }
            catch {
                # Rounds 4/5 both showed this post-exit read can come back unreliable (0 or
                # $null) on this host - the live-polled max above is the value that must not
                # depend on this read succeeding.
            }
            $script:VerifyBudgetLastChildCpuSeconds = $maxCpuSeconds
            $global:LASTEXITCODE = $proc.ExitCode
            return
        }
        catch {
            $lastFailure = $_
            Start-Sleep -Milliseconds $RetryDelayMilliseconds
        }
    }
    throw ("verify-budget: failed to start and measure child process '{0}' {1} in {2} " +
        "attempt(s) - {3} (without a reliable child-process CPU time " +
        "there is no number that could be compared with the budget).") `
        -f $Exe, ($ArgumentList -join ' '), $MaxStartAttempts, $lastFailure
}

function Invoke-VerifyBudgetedStage {
    param(
        [Parameter(Mandatory)][string]$Stage,
        [Parameter(Mandatory)][scriptblock]$Body,
        [Parameter(Mandatory)][pscustomobject]$Budget
    )
    $useCpuTime = Test-VerifyBudgetUsesCpuTime -Stage $Stage

    # Keep live wall time separate from the budget's CPU-time measurements.
    $trace = $env:ANWISA_VERIFY_TRACE_STAGES -eq '1'
    if ($trace) {
        Write-Host "[light-gate] stage=$Stage state=started"
        $wall = [System.Diagnostics.Stopwatch]::StartNew()
    }

    # Exactly one run of $Body, exceeded or not (see the header above).
    $seconds = Invoke-VerifyBudgetedStageAttempt -Stage $Stage -Body $Body -UseCpuTime $useCpuTime
    $exitCode = $LASTEXITCODE
    if ($trace) {
        $elapsed = $wall.Elapsed.TotalSeconds.ToString('F2', [System.Globalization.CultureInfo]::InvariantCulture)
        Write-Host "[light-gate] stage=$Stage state=finished seconds=$elapsed exit_code=$exitCode"
    }
    $verdict = Get-VerifyBudgetStageVerdict -Stage $Stage -ActualSeconds $seconds -Budget $Budget

    return [pscustomobject]@{
        Stage    = $Stage
        Seconds  = [math]::Round($seconds, 2)
        ExitCode = $exitCode
        Verdict  = $verdict
    }
}

# The one place that decides what a measured stage does to the run. A non-zero exit
# code fails the run (the gate's own verdict); an exceeded per-stage budget only warns - the
# ADVISORY header above says why no single timing sample may red a run. Kept out of verify.ps1's Invoke-Step so scripts/tests/verify-budget.tests.ps1 can
# prove the decision on the infra-tests numbers above (3487.5s against 3428.14s) directly, without a real hour-long stage.
function Resolve-VerifyBudgetStageResult {
    param(
        [Parameter(Mandatory)][pscustomobject]$Result,
        [Parameter(Mandatory)][string]$Title
    )
    $failures = @()
    $warnings = @()
    if ($Result.Verdict -and $Result.Verdict.Exceeded) {
        $warnings += "stage '$($Result.Stage)' exceeded its per-stage budget (a warning, not red; growth is caught by verify-profile-weekly): $($Result.Verdict.Line)"
    }
    if ($Result.ExitCode -ne 0) {
        $failures += $Title
    }
    return [pscustomobject]@{
        Failures = $failures
        Warnings = $warnings
    }
}

# One measured invocation of $Body - kept as its own function (it predates the advisory verdict,
# when the confirming retry was its second call site) so the CPU-time branch's error path (a stage marked
# cpuTimeBudget: true whose body never called Invoke-VerifyBudgetedGateProcess, so there is no
# child CPU number to read) is written and tested in one place.
#
# `& $Body` below is piped to `Out-Null` in both branches (CI runs
# 36238053540/36238053542): found via verify-incremental.ps1 against the real
# former "brief evidence-before-push block check" stage (since removed), whose $Body was
# `& $psExe ... -File brief-evidence-block-check.ps1` - a bare call-operator invocation of an
# EXTERNAL process. PowerShell's `&` operator streams that child's own stdout (everything it
# Write-Host'd - a real console handle for a non-interactive `pwsh -File` child, not the
# success stream, but still plain text on the OS-level stdout the `&` operator reads back) as
# pipeline OUTPUT of the call. Left unsuppressed, that text becomes part of THIS function's own
# implicit return value too (every unswallowed expression result in a PowerShell function
# combines into its output, not just the trailing `return`) - so the wall-clock branch actually
# returned `@(<child's own stdout lines...>, $sw.Elapsed.TotalSeconds)`, an Object[] instead of
# the promised [double], which crashed the caller's `-ActualSeconds` argument transformation
# with "Cannot convert the System.Object[] value... to type System.Double." This is unrelated
# to cpuTimeBudget stages specifically (the CPU-time branch has the exact same
# `& $Body` shape and is equally exposed the moment any of ITS bodies' underlying gate script
# prints to stdout through a bare `&`/call-operator child) - `Out-Null` on both branches is the
# general fix: $Body's job is side effects (console output, exit code, the CPU-time script
# variable above), never a value this function should adopt as its own.
function Invoke-VerifyBudgetedStageAttempt {
    param(
        [Parameter(Mandatory)][string]$Stage,
        [Parameter(Mandatory)][scriptblock]$Body,
        [Parameter(Mandatory)][bool]$UseCpuTime
    )
    if ($UseCpuTime) {
        $script:VerifyBudgetLastChildCpuSeconds = $null
        & $Body | Out-Null
        if ($null -eq $script:VerifyBudgetLastChildCpuSeconds) {
            throw ("verify-budget: stage '{0}' is marked cpuTimeBudget=true in scripts/gates.json, but its body did not call " +
                "Invoke-VerifyBudgetedGateProcess - there is no child-process CPU time that could be " +
                "compared with the budget (reading the parent's TotalProcessorTime " +
                "does not see work done by the stage's child process).") -f $Stage
        }
        return $script:VerifyBudgetLastChildCpuSeconds
    }
    else {
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        & $Body | Out-Null
        $sw.Stop()
        return $sw.Elapsed.TotalSeconds
    }
}
