# The single project verification command.
#
# Main rule (skill dev-process §1.4): a missing tool is a FAILURE, not a skip.
# Otherwise the agent would honestly report "all checks passed" while no checks ran.

# [CmdletBinding()], not our own [switch]$Verbose: without it, the parameter name would just
# happen to coincide with the common -Verbose and work by accident - the very first
# [CmdletBinding()] added by someone later (say, for -ErrorAction) would silently steal the
# name for itself (review 2026-08-07T1840-claude-opus-pr5-review, should-fix). With
# CmdletBinding, -Verbose is an ordinary common PowerShell parameter, read as
# $VerbosePreference -eq 'Continue'.
[CmdletBinding()]
param(
    # Skip scripts/tests (resource-queue checks, ~170 seconds). Off by default: a manual run
    # by a human or an agent must check everything, no exceptions - otherwise a silent skip
    # would eventually get passed off as "all green".
    #
    # The flag exists ONLY for callers that have themselves proven scripts/** was not changed
    # (CI and scripts/verify-incremental.ps1 - see their code). verify.ps1 does not take that
    # decision on faith and does not accept it silently: the skip is always visible in the
    # output as an explicit line, never as silence.
    [switch]$SkipInfraTests,

    # Narrows the infra-tests step (scripts/tests, ~60 files) below to exactly these
    # *.tests.ps1 file names. Off by default (empty
    # array): a plain `verify.ps1` call, with no flags at all, still runs every stage exactly
    # as before this parameter existed - the full run stays the canonical, unweakened gate
    # (AC-4). scripts/verify-incremental.ps1 is the only caller expected to
    # pass this, computed from scripts/lib/incremental-selection.ps1 off a git diff - nobody
    # else has the information to name a safe subset, and this parameter takes no diff
    # decision of its own (same "caller proves it, this script trusts it" split
    # -SkipInfraTests already uses).
    [string[]]$OnlyInfraFiles = @(),

    # The scripts/tests tier's own overall time budget - see
    # scripts/lib/infra-tests-watchdog.ps1's own header for why 3600s (60 minutes) is the
    # default and why AC-5 forbids picking something tighter. Exposed as a parameter (not just
    # an internal constant) so this file's own regression tests
    # (scripts/tests/infra-tests-watchdog.tests.ps1) can drive the real watchdog function with a
    # short budget instead of waiting out the real one.
    # Raised 3600 -> 4800 (80 min): a healthy full run on a slower surface can pass 3600s, and
    # killing it there is a false failure; 4800s stays inside verify.yml's 90-minute job limit
    # and above the infra-tests stage-budget threshold (scripts/verify-budget.md).
    [int]$InfraTestsTimeoutSeconds = 4800,

    # A SEPARATE, explicit argument to the auto-narrowing call below, never a
    # weakening of Get-VerifyAutoScope's own HEAD==merge-base(-BaseRef) guard -
    # that guard is untouched, byte-for-byte, by this parameter. Every existing caller (a bare
    # local run, .github/workflows/verify.yml's thin invocation, scripts/verify-incremental.ps1)
    # leaves this unset and keeps diffing against "origin/main" exactly as before; only
    # .github/workflows/verify-main.yml's own scheduled job passes an explicit value here - the
    # SHA of the last commit that carried a green `verify-main-hourly` status - so the SAME
    # guard now compares HEAD against THAT ancestor instead of origin/main, and (since that
    # ancestor is not HEAD itself whenever `main` has actually moved since the last green run)
    # narrows to the "last green..tip" range instead of falling through to a full run. Ignored
    # when either -SkipInfraTests or -OnlyInfraFiles is passed explicitly, same as every other
    # input to the auto-narrowing block (an explicit caller is trusted as-is, auto-detection
    # never runs at all in that case).
    [string]$AutoScopeBaseRef,

    # The scripts/tests tier (infra-tests) stays out of scope for
    # -SkipLightGates/-OnlyLightGates below - it already has its own dedicated skip surface
    # (-SkipInfraTests/-OnlyInfraFiles). The three harness canon gates (required-reading/links/
    # roblox-free) ALSO stay out of scope, for a different reason: they carry "no skip flag for
    # any of the three" as an existing, tested policy (scripts/tests/canon-gates.tests.ps1's
    # round-4 finding B5 pins their call sites to have zero conditional ancestors at all), which
    # this issue does not reopen - they keep running unconditionally on every invocation,
    # including pr-gates.yml's own `light-gates` job. What moves is the remaining block of cheap,
    # deterministic, no-network Invoke-Step gates (link check through context-size) - real work,
    # not waiting, but work that has no reason to queue behind infra-tests on the single-runner
    # `verify` lane when a separate `gates` lane already exists for exactly this shape of job
    # (pr-gates.yml).
    #
    # -SkipLightGates: this run does not execute that movable block. The ONLY caller is
    # .github/workflows/verify.yml's PR job - the movable gates now run instead as pr-gates.yml's
    # own `light-gates` job, on the `gates` lane, calling this same script with
    # -OnlyLightGates below so the gate BODIES stay byte-for-byte identical between the two
    # lanes ("the same gates, the same verdict, a different lane" - AC-1). A bare
    # local run or any other workflow never passes this: the full run stays the canonical,
    # unweakened gate everywhere else (AC-4), same guarantee -SkipInfraTests already
    # carries for its own tier.
    [switch]$SkipLightGates,

    # -OnlyLightGates: the mirror image, for pr-gates.yml's `light-gates` job specifically. Runs
    # the movable block above (plus the always-on harness canon gates, redundantly with the
    # `verify` job - see above for why those cannot be turned off); forces the scripts/tests tier
    # OFF for this invocation, since infra-tests stays fully covered by the `verify` job on the
    # `verify` lane, which this job does not duplicate. Implemented by forcing $SkipInfraTests,
    # not by a second execution path for the scripts/tests tier: see the top of the try block
    # below for why the auto-narrowing guards also had to learn about this flag.
    [switch]$OnlyLightGates,

    # -InfraLane (issue 4058): the part of the selected scripts/tests files this run executes.
    # 'template' runs only the rendered-template and update fixtures listed in
    # scripts/test-lanes.json, 'main' runs every other selected file, 'all' (the default) runs
    # both. verify-daily.yml and verify.yml run the lanes as separate jobs on separate runners, so
    # one oversubscribed 4-CPU host no longer carries the whole suite inside one time limit.
    [ValidateSet('all', 'main', 'template')][string]$InfraLane = 'all',

    # -InfraShard k/n (issue 4058): after -InfraLane, run only shard k of n of the lane's files
    # (scripts/lib/test-lanes.ps1 Select-InfraShardFiles). verify-daily.yml runs each lane as n
    # jobs, so no single job carries a whole lane through one time limit on a loaded host.
    [ValidatePattern('^$|^[1-9]\d*/[1-9]\d*$')][string]$InfraShard = ''
)

if ($SkipLightGates -and $OnlyLightGates) {
    throw "-SkipLightGates and -OnlyLightGates are mutually exclusive: the first runs everything except the light gates, the second runs only them."
}

$ErrorActionPreference = "Stop"

# A worker/reviewer session (ANWISA_WORKER_SESSION, set by its launcher) does not run the full verify;
# CI `verify` is the sole gate. The owner and CI have no marker and run as before. Only
# -OnlyLightGates passes in a worker session: scripts/test-changed.ps1 runs it as the local light
# gates (~50 s, the same code as CI's `light-gates` job).
. (Join-Path $PSScriptRoot "lib\worker-session.ps1")
if (-not $OnlyLightGates -and -not (Test-VerifyAllowedHere -ScriptName "verify.ps1")) { exit 1 }

$root = Split-Path -Parent $PSScriptRoot

# -OnlyLightGates forces the scripts/tests tier off for this invocation, set here -
# before the auto-narrowing block below ever runs - as a plain variable assignment, not via
# $PSBoundParameters (that dictionary only ever reflects what a caller literally bound, and
# -OnlyLightGates is a different parameter than -SkipInfraTests). Both auto-narrowing guards
# further down are widened to also check -not $OnlyLightGates, specifically so neither one
# overwrites this forced value with a diff-derived decision the caller never asked for.
if ($OnlyLightGates) {
    $SkipInfraTests = $true
}

# Push/Pop, not Set-Location: the script has no right to leave the calling shell in someone
# else's folder. Otherwise the next command runs somewhere other than where the human thinks
# it does, and fails with a confusing "No such file or directory" - confirmed 2026-08-04.
# publish.ps1 does the same.
Push-Location $root
try {
    $failures = @()
    # Per-stage budget exceedances - reported at the end, never a failure.
    $budgetWarnings = @()

    # Coverage report: a claim about scope has to be provable from what the run
    # ITSELF did, not from the flags a caller passed - one run crashed before this file ever
    # printed a single line about scope, and reading silence as "must have been the full run"
    # is exactly backwards (the safe reading of silence is "unknown", never "everything ran").
    # $script:coverage is created here, as close to the top of the try block as this file gets,
    # specifically so a throw from ANY later step - Resolve-Pwsh7 included - still leaves
    # something for the `finally` block at the bottom to report against, instead of a $null
    # this script never got around to creating. scripts/lib/verify-coverage.ps1 holds the pure
    # formatting/decision functions used below and by scripts/tests/run-tests.ps1 - see that
    # file's own header for the two line shapes and the reasoning behind each.
    . (Join-Path $PSScriptRoot "lib/verify-coverage.ps1")
    # The head-evidence stamp (`verify-head: <sha> dirty=<yes|no|unknown>`) - see
    # that file's own header for why a coverage claim also needs to name WHICH commit it is
    # about, and for the dirty-tree warning this same dot-source makes available below.
    . (Join-Path $PSScriptRoot "lib/verify-head-evidence.ps1")
    # The watchdog around the scripts/tests tier's own child process (AC-1/AC-2), and
    # the orphan-scratch sweep that tier's own killed run leaves behind (AC-3) - see each file's
    # own header for the mechanism and why it lives here rather than inside run-tests.ps1 itself.
    . (Join-Path $PSScriptRoot "lib/infra-tests-watchdog.ps1")
    # run-tests.ps1 also reads the selection below under its pre-3.1 names, so a
    # cleared selection clears both (scripts/lib/legacy-env.ps1).
    . (Join-Path $PSScriptRoot "lib/legacy-env.ps1")
    . (Join-Path $PSScriptRoot "lib/scratch-sweep.ps1")
    # A machine-wide slot semaphore (scripts/lib/host-test-semaphore.ps1, local
    # file-lock slots) around the heavy run-tests.ps1 spawn just below - see that file's own
    # header for why. Get-HostSlotPolicy decides whether a slot that stays busy past the wait
    # budget fails this run.
    . (Join-Path $PSScriptRoot "lib/host-test-semaphore.ps1")
    # Same mechanism as the run-tests.ps1 temp-file cleanup, one process-tree level up -
    # Remove-RedirectTempFile (scripts/lib/redirect-temp-cleanup.ps1) retries with backoff instead
    # of the bare Remove-Item -ErrorAction SilentlyContinue pair this file used to run directly on
    # $outFile/$errFile below, which silently swallowed the IOException a still-running detached
    # grandchild throws while it holds the inherited redirect handle open.
    . (Join-Path $PSScriptRoot "lib/redirect-temp-cleanup.ps1")
    # Anwisa's own recorded run-time budget (scripts/verify-budget.md), replacing
    # the game-inherited scripts/timings.md that was deleted with the game-layer
    # strip and never replaced - see that file's own header for why this lives separately from
    # the pure comparison function it also defines.
    . (Join-Path $PSScriptRoot "lib/verify-budget.ps1")
    $script:coverage = [pscustomobject]@{
        Printed              = $false  # guards against printing twice (normal end + finally)
        InfraStageEntered    = $false  # did execution reach the infra-tests section at all
        InfraStageCompleted  = $false  # did that section finish (run or explicit skip) without throwing
        GroundTruthConfirmed = $false  # was the reported scope actually read back from what happened, not merely asked for
        Mode                 = "unknown"  # "full" | "narrowed" | "tiered" | "skipped" | "unknown"
        TotalInfraFiles      = 0
        SelectedInfraFiles   = 0
        # How many files the layer manifest deferred to the daily run. $null for every
        # scope but "tiered" - Get-VerifyCoverageSummaryLine refuses the field on any other scope,
        # so this can never decorate a line the value would be meaningless on.
        DeferredInfraFiles   = $null
        # A lane shard job (-InfraLane/-InfraShard, issue 4058): its lane, shard, and the selected
        # files the other lane and shard jobs run. Lane stays "" on an unsplit run.
        Lane                 = ""
        Shard                = ""
        OtherLaneFiles       = $null
        Reason               = ""
    }
    . (Join-Path $PSScriptRoot "lib/transient-fixture.ps1")
    $infraTestsDir = Join-Path $root "scripts/tests"
    # Reuse the suite's file snapshot for the coverage denominator and the full-lane plan.
    $infraFiles = @(Get-ChildItem -LiteralPath $infraTestsDir -Filter "*.tests.ps1" -File -ErrorAction SilentlyContinue |
        Where-Object { -not (Test-TransientFixtureName -Name $_.Name) } | Select-Object -ExpandProperty Name)
    $script:coverage.TotalInfraFiles = $infraFiles.Count

    # Computed once, as close to the top of the try block as
    # $script:coverage itself, for the same reason - a throw anywhere below still leaves the
    # `finally` block something honest to report. The computation itself lives in
    # Get-CurrentVerifyHeadEvidence (scripts/lib/verify-head-evidence.ps1, dot-sourced above) -
    # shared with scripts/tests/run-tests.ps1 -OnlyFiles so both
    # callers agree on the exact git invocations and fallback; see that function's own header
    # for the full rationale (missing-tool fallback, docs/scripts-only scope, why untracked
    # files count as dirty).
    $evidenceNow = Get-CurrentVerifyHeadEvidence -RepoRoot $root
    $script:headEvidence = [pscustomobject]@{
        Printed = $false
        Sha     = $evidenceNow.Sha
        Dirty   = $evidenceNow.Dirty
    }

    # The run's own stamp of WHICH commit its gates describe, and
    # whether the tree they scanned was clean - printed from the true tail of a normal run
    # (below) AND, unconditionally, from this script's own top-level `finally`, same
    # "Printed guard + two call sites" shape Write-VerifyCoverageReport already uses just
    # below, for the identical reason: a throw anywhere in this file must not turn into
    # silence about which head this run was ever about.
    function Write-VerifyHeadEvidence {
        if ($script:headEvidence.Printed) { return }
        $script:headEvidence.Printed = $true
        $line = New-VerifyHeadStamp -Sha $script:headEvidence.Sha -Dirty $script:headEvidence.Dirty
        $color = if ($script:headEvidence.Dirty -eq "yes") { "Yellow" } else { "DarkCyan" }
        Write-Host $line -ForegroundColor $color
        foreach ($warningLine in @(Get-VerifyHeadDirtyWarningLines -Dirty $script:headEvidence.Dirty)) {
            Write-Host $warningLine -ForegroundColor Yellow
        }
    }

    # Called from the true tail of a normal run (after every gate's own
    # verdict, see the bottom of this try block) AND, unconditionally, from this script's own
    # top-level `finally` (below). The `Printed` guard above means a normal run only ever
    # prints this once, from the tail call - the `finally` call only ever fires FIRST, and only
    # when a throw skipped the tail call entirely, which is exactly the case this exists to
    # cover: an "incomplete" verdict where the old header printed nothing at all.
    function Write-VerifyCoverageReport {
        if ($script:coverage.Printed) { return }
        $script:coverage.Printed = $true
        $status = Get-VerifyCoverageStatus -InfraStageCompleted $script:coverage.InfraStageCompleted -GroundTruthConfirmed $script:coverage.GroundTruthConfirmed

        if ($status -eq "complete") {
            $reportMode = $script:coverage.Mode
            $reportSelected = $script:coverage.SelectedInfraFiles
            $reportTotal = $script:coverage.TotalInfraFiles
            # Keyed off the mode being REPORTED, not off what the plan recorded: the two can
            # only disagree if ground truth overrode the mode, and the formatter refuses a
            # deferred= field on any scope but tiered - so deriving it here keeps the line
            # printable in every case instead of turning a scope disagreement into a crash
            # inside the one report that exists to survive crashes.
            $reportDeferred = if ($reportMode -eq "tiered") { [int]$script:coverage.DeferredInfraFiles } else { $null }
            $reportLane = $script:coverage.Lane
            $reason = ""
        }
        else {
            # review N3: once ground truth is NOT confirmed, whatever $script:coverage.Mode/
            # SelectedInfraFiles is still holding is only ever a PLAN - either the flags-
            # derived plan set before the infra-tests stage even started (this file, above,
            # before $script:coverage.InfraStageEntered is set), or a selection that got its
            # own selection line read back but never a matching execution line (review B2's
            # fix: the tier was interrupted after choosing its files but before finishing
            # them). Reported live: an injected pre-tier throw used to print
            # "status=incomplete scope=full files=88/88" - reading as a coverage claim sitting
            # right next to "incomplete". Report scope=unknown and files=0/<real total on
            # disk> instead, and fold the plan numbers into `reason` as a "plan: ..." note so nothing
            # after "incomplete" can be mistaken for an achieved result - "incomplete" now
            # means what it says regardless of which of the two paths produced it.
            $reportMode = "unknown"
            $reportSelected = 0
            $reportTotal = $script:coverage.TotalInfraFiles
            # Scope=unknown carries no deferred= field either - the whole point of
            # the branch is that nothing about this run's composition was confirmed.
            $reportDeferred = $null
            $reportLane = ""
            $planNote = "plan: scope={0} files={1}/{2}" -f $script:coverage.Mode, $script:coverage.SelectedInfraFiles, $script:coverage.TotalInfraFiles
            if ($script:coverage.Lane) { $planNote = "{0} lane={1} shard={2}" -f $planNote, $script:coverage.Lane, $script:coverage.Shard }
            $baseReason =
                if ($script:coverage.Reason) { $script:coverage.Reason }
                elseif (-not $script:coverage.InfraStageEntered) { "the run did not reach the scripts/tests stage" }
                else { "the scripts/tests stage did not confirm its coverage" }
            $reason = "$baseReason; $planNote"
        }

        $line = Get-VerifyCoverageSummaryLine -Status $status -Mode $reportMode `
            -SelectedCount $reportSelected -TotalCount $reportTotal -Reason $reason `
            -DeferredCount $reportDeferred -Lane $reportLane -Shard $script:coverage.Shard -OtherLaneCount $script:coverage.OtherLaneFiles
        $color = if ($status -eq "complete") { "Green" } else { "Red" }
        Write-Host ""
        Write-Host $line -ForegroundColor $color

        # A bare local run that silently narrowed (no -SkipInfraTests/
        # -OnlyInfraFiles from the caller, no GITHUB_EVENT_NAME=pull_request) prints the exact
        # same Green as a full run above - this is the loud, hard-to-miss half of the fix an
        # agent skimming the tail cannot mistake for "all clear". See
        # Get-VerifyCoverageNarrowedWarningLines's own header for why only this one shape
        # qualifies.
        # A lane job reports the scope of the selection before the lane cut, so only a selection
        # that was itself narrowed warns here, never the lane split.
        foreach ($warningLine in @(Get-VerifyCoverageNarrowedWarningLines -Status $status -Mode $reportMode)) {
            Write-Host $warningLine -ForegroundColor Yellow
        }
    }

    # Verify.ps1 was the mandatory gate on every push and in CI, but had no
    # Stopwatch, no [timing] output, and no duration anywhere - the only source was a manual
    # one-off in scripts/timings.md that went stale, so the full run could slow down without
    # anyone seeing it. $overallSw covers the whole run
    # (including tool resolution below) so TOTAL reflects wall time, not a sum of per-stage
    # numbers - summing would double-count the scripts/tests tier against its own per-file
    # breakdown (AC-2). $script:timings collects every stage in run order for the single
    # summary block at the end (AC-4: one block, not scattered through the noisy step output).
    $overallSw = [System.Diagnostics.Stopwatch]::StartNew()
    $script:timings = [System.Collections.Generic.List[pscustomobject]]::new()

    function Add-Timing([string]$stage, [double]$seconds) {
        $script:timings.Add([pscustomobject]@{ Stage = $stage; Seconds = [math]::Round($seconds, 2) })
    }

    # Loaded once, early - Invoke-Step below needs it for every stage's own
    # per-stage measurement (scripts/lib/verify-budget.ps1's Invoke-VerifyBudgetedStage), not
    # only for the TOTAL comparison further down this file, which is why this moved up from
    # right before that TOTAL comparison to here.
    $script:verifyBudget = Get-VerifyBudget -RepoRoot $root

    # pwsh 7, not a rokit-managed tool - resolved separately from Resolve-Tool above (no rokit
    # bin fallback makes sense for it). Needed by exactly one step below: scripts/ps1-bom-
    # check.ps1 requires pwsh 7 itself (gate-canon.md Rule 1) and must be invoked
    # under it explicitly, not via $psExe further down - $psExe is "whatever engine is running
    # THIS verify.ps1 right now", which on a machine that has not yet switched its own default
    # invocation to pwsh 7 (in progress) would still be Windows PowerShell 5.1, and
    # a script starting with `#Requires -Version 7` refuses to run under that at all. verify.ps1
    # itself is deliberately NOT changed to require pwsh 7 for its own invocation here - only
    # this one step is pinned to it.
    function Resolve-Pwsh7 {
        $cmd = Get-Command pwsh -CommandType Application -ErrorAction SilentlyContinue |
            Select-Object -First 1
        if ($cmd) { return $cmd.Source }
        throw "pwsh (PowerShell 7) not found in PATH`nInstall it: winget install --id Microsoft.PowerShell (Windows) or brew install powershell (macOS)`nWithout it the scripts/ps1-bom-check.ps1 check is meaningless (skill dev-process §1.4)."
    }
    $pwsh7 = Resolve-Pwsh7

    # An environment fingerprint printed once at the top of every run - OS,
    # PowerShell engine - so a run on an unfamiliar machine (the self-hosted runner,
    # AC-1/AC-2) is diagnosable from its own log alone, without SSHing in to ask "what's
    # actually installed here". The per-tool version lines this block also used to print went
    # with the toolchain they reported on: this repository resolves no managed tool any more,
    # only git and pwsh 7, and both announce themselves through the failures they cause.
    Write-Host ""
    Write-Host "== environment" -ForegroundColor Cyan
    Write-Host "   OS: $([System.Runtime.InteropServices.RuntimeInformation]::OSDescription)"
    Write-Host "   PowerShell: $($PSVersionTable.PSVersion) ($($PSVersionTable.PSEdition))"

    # Auto-narrowing: a caller that passes NO explicit
    # -SkipInfraTests/-OnlyInfraFiles proves nothing about the diff itself, so
    # verify.ps1 proves it instead - the single place this decision belongs, reachable
    # by both entry points (the deliberately-thin CI workflow, and a bare local run) without
    # either one duplicating the diff logic. A caller that DOES pass an explicit flag is trusted
    # exactly as before (the now-deleted pre-push hook used to prove its own diff in bash;
    # scripts/verify-incremental.ps1 passes -OnlyInfraFiles from its own selection) - auto-
    # detection never overrides an explicit choice, checked via $PSBoundParameters rather than
    # the switch's truthiness so an explicit `-SkipInfraTests:$false` is trusted too, not just
    # `-SkipInfraTests`.
    # Auto-narrowing is DECLINED for the one
    # caller whose entire product is non-forgeable, complete evidence - the `verify` REQUIRED status
    # check, i.e. this script running inside GitHub Actions on a `pull_request` event.
    #
    # Why this is here and not in the workflow. .github/workflows/verify.yml invokes this script
    # bare, and must keep doing so: the rule puts EVERY scope decision
    # inside this file, and scripts/tests/verify-scope.tests.ps1 enforces that mechanically ("still
    # a bare, unflagged invocation of verify.ps1" / "no Skip/OnlyInfraFiles flag leaked into the
    # workflow"). The first attempt at this fix passed `-SkipInfraTests:$false` from the workflow
    # and was correctly rejected by that gate. So the decision is expressed here, in the one place
    # that owns it - which also keeps CI and a local run reading the same logic instead of drifting.
    #
    # Why the required check must not narrow. docs/roles/reviewer.md requires the reviewer to read
    # the hosted `verify` log of the current head; its last `[verify-coverage]` record must say
    # `status=complete` with `scope=tiered` or `scope=full`, and a narrowed run is not suite
    # evidence. A reviewer's own targeted local checks add to that record; they do not replace it.
    # Bare invocation + auto-narrowing meant the required check structurally could not produce
    # such a record: a bare PR run printed `scope=narrowed`. That left only two behaviours, both
    # wrong: reject every PR, or silently accept narrowed coverage and so repeal the anti-forgery
    # requirement that record exists for.
    #
    # Scope of the exception, deliberately narrow:
    #   - `GITHUB_EVENT_NAME -eq 'pull_request'` and not merely "running in Actions". verify-main.yml
    #     runs on `schedule`/`workflow_dispatch` and DEPENDS on narrowing (it passes
    #     -AutoScopeBaseRef to narrow to last-green..tip); keying on GITHUB_ACTIONS alone would break
    #     that design. `pull_request` is precisely and only the merge-gating check.
    #   - An explicit caller still wins: this sits inside the same `$PSBoundParameters` guard, so
    #     verify-incremental.ps1's own -OnlyInfraFiles selection is untouched, exactly as before.
    #   - A local run is untouched: a desktop run keeps its diff-narrowed scope.
    #
    # Cost: an un-narrowed required run takes longer than a narrowed one. The PR tier below bounds
    # it without narrowing by diff, and the job's configured `timeout-minutes` in
    # .github/workflows/verify.yml stays a limit a healthy run is well under: a run that exceeds it
    # is a real degradation worth going red over, not absorbing.
    # Replacing the "run absolutely everything" half of the paragraph above (its
    # reasoning about auto-narrowing is untouched and still holds: this run never narrows BY
    # DIFF). Rule: the required check runs the `pr` LAYER -
    # everything scripts/test-layers.json declares as `pr` - and the rest is deferred to
    # .github/workflows/verify-daily.yml. That makes the required run deliberately incomplete,
    # which is exactly why it may not print `scope=full`, and equally may not print
    # `scope=narrowed` (reviewer.md's standing reason to refuse a verdict). It prints
    # `scope=tiered` with the composition, and reviewer.md was taught that
    # value in this same change - a code/contract split at the one point the whole system uses as
    # its proof of coverage is worth more than the minutes the tiering saves.
    #
    # The manifest is read on EVERY run, not only this branch: a file with no entry is fatal
    # (AC-2) whatever triggered the run, so a new test cannot reach main without naming its layer.
    # Test-Path guard for the same reason the auto-scope dot-source has one: a
    # disposable fixture repo carrying a stub verify.ps1 and no lib/ must behave exactly as it
    # always has - full run, no tiering, no throw.
    $layersLib = Join-Path $PSScriptRoot "lib/test-layers.ps1"
    $prLayer = $null
    if (Test-Path $layersLib) {
        . $layersLib
        Write-Host ""
        Write-Host "== test layers" -ForegroundColor Cyan
        # Throws, naming the offending file(s), if the manifest and scripts/tests disagree.
        $prLayer = Get-TestLayerSelection -Root $root -Layer 'pr'
        Write-Host ("   manifest scripts/test-layers.json: pr layer = {0}, daily layer = {1}, total files {2}" -f `
                $prLayer.Files.Count, $prLayer.DeferredFiles.Count, $prLayer.TotalFiles)
    }

    # Verify.yml's workflow_dispatch run (scripts/expedite.ps1, reserved runner) is
    # the same required PR check and says so through ANWISA_REQUIRED_PR_CHECK=1.
    $isRequiredPrCheck = ($env:GITHUB_EVENT_NAME -eq 'pull_request') -or ($env:ANWISA_REQUIRED_PR_CHECK -eq '1')

    $tieredApplied = $false
    $prInfraSelectionApplied = $false
    $prSelectionReason = ""
    $autoScopeApplied = $false
    $autoScope = $null
    if ($isRequiredPrCheck -and
        -not $OnlyLightGates -and
        -not $PSBoundParameters.ContainsKey('SkipInfraTests') -and
        -not $PSBoundParameters.ContainsKey('OnlyInfraFiles')) {
        Write-Host ""
        Write-Host "== auto-narrowing" -ForegroundColor Cyan
        Write-Host "   required verify check (pull_request): tests selected by the diff - PR test-selection policy," -ForegroundColor Yellow
        Write-Host "   not the generic auto-narrowing; an unsure selection = the full set" -ForegroundColor Yellow
        # The required PR check runs
        # ZERO infra-test files. The `pr` layer took 25+ min per PR and dominated the conveyor
        # round; the full set still runs on main's own tip in .github/workflows/verify-daily.yml
        # (bare, unscoped run) and .github/workflows/verify-main.yml, neither of which sets
        # GITHUB_EVENT_NAME=pull_request, so neither reaches this branch. Correct selection by
        # changed files is out of scope here. The manifest above is
        # still read, so a test file with no layer entry stays fatal on PRs too. The coverage
        # line reports scope=skipped files=0/N - an honest skip, never scope=full.
        #
        # The required PR check runs the infra tests
        # tied to the diff instead of none. Rule: changed paths + ONE reverse-reference hop
        # (Expand-ReverseDependencies) select test files (Get-IncrementalTestSelection), plus
        # $prAlwaysTests on every PR (the selection mechanism's own tests, so a broken selection
        # cannot pass silently; the culture-invariant-dates lint, a whole-repo
        # scanner no diff selection can reach - a dated ToString in a cloud-route script once
        # passed its PR and reddened the daily run). Unsure (no base, no PR-shaped diff, scripts/
        # changed with no connected test) => the full set. Replay on 15-29.09:
        # docs/process/pr-test-selection-history-1339.md. The coverage line is scope=tiered
        # (selection BY POLICY, composition in deferred=), or scope=full on the fallback; both name
        # the count, so the run stays an honest witness.
        $prAlwaysTests = @(
            'incremental-selection.tests.ps1', 'verify-scope.tests.ps1', 'verify-selection-contract.tests.ps1',
            'culture-invariant-dates.tests.ps1'
        )
        # The repo-wide invariant tests of scripts/test-selection-links.json run on every PR too.
        $linksLib = Join-Path $PSScriptRoot "lib/test-selection-links.ps1"
        if (Test-Path -LiteralPath $linksLib) {
            . $linksLib
            $prAlwaysTests = @($prAlwaysTests + @(Get-InvariantTestNames) | Select-Object -Unique)
        }
        $scopeLib = Join-Path $PSScriptRoot "lib/verify-scope.ps1"
        $prScope = $null
        if (Test-Path $scopeLib) {
            . $scopeLib
            # The selection is capped ($script:PrInfraMaxSelected of ~250 files): above it
            # the direct guards only, and above that the first N, the rest deferred to daily.
            $prScope = Get-VerifyAutoScope -Root $root -ClosureDepth 1 -AlwaysTests $prAlwaysTests -MaxSelected $script:PrInfraMaxSelected -IncludeTemplateContracts
        }
        $prDecision = if ($prScope) { Get-PrInfraDecision -Scope $prScope } else { 'full' }
        if ($prDecision -eq 'skip') {
            # "confidently nothing to check" (empty diff, a duplicate of main) is not
            # "unsure" - the full set must not run for it.
            $SkipInfraTests = $true
            $prInfraSelectionApplied = $true
            $prSelectionReason = "nothing to check in infra-tests on this PR: $($prScope.Reason)"
            Write-Host "   $prSelectionReason" -ForegroundColor Yellow
        }
        elseif ($prDecision -eq 'select') {
            $OnlyInfraFiles = @($prScope.OnlyInfraFiles)
            $tieredApplied = $true
            $prSelectionReason = "PR test selection by the diff: $($prScope.Reason)"
            Write-Host "   $prSelectionReason" -ForegroundColor Yellow
            Write-Host ("   selected {0} of {1} infra-tests files; the rest run in the main/daily check" -f $OnlyInfraFiles.Count, $script:coverage.TotalInfraFiles) -ForegroundColor Yellow
        }
        else {
            $prFullReason = if ($prScope) { $prScope.Reason } else { "scripts/lib/verify-scope.ps1 unavailable" }
            $prSelectionReason = "selection unsure ($prFullReason) - the PR runs the full infra-tests set"
            Write-Host "   $prSelectionReason" -ForegroundColor Yellow
        }
        $prInfraSelectionApplied = $true
    }
    elseif (-not $OnlyLightGates -and
        -not $PSBoundParameters.ContainsKey('SkipInfraTests') -and
        -not $PSBoundParameters.ContainsKey('OnlyInfraFiles')) {
        $scopeLib = Join-Path $PSScriptRoot "lib/verify-scope.ps1"
        # Test-Path guard, same safety property scripts/lib/incremental-selection.ps1's own
        # dot-source already relies on: an environment without this file (a
        # disposable pre-push test fixture repo that only carries a logging-stub
        # scripts/verify.ps1, never the real one) narrows NOTHING and behaves byte-for-byte as
        # verify.ps1 always has - full run, every tier - rather than throwing or guessing.
        if (Test-Path $scopeLib) {
            . $scopeLib
            # -AutoScopeBaseRef, when a caller passes one, is forwarded to
            # Get-VerifyAutoScope's own -BaseRef parameter - the "other argument to the
            # already-written function", not a second scoping
            # mechanism. With no -AutoScopeBaseRef this call is byte-for-byte what it was before
            # (Get-VerifyAutoScope -Root $root, defaulting BaseRef to "origin/main" itself) - the
            # HEAD==merge-base guard inside that function is never touched by this file.
            $autoScope = if ($AutoScopeBaseRef) {
                Get-VerifyAutoScope -Root $root -BaseRef $AutoScopeBaseRef
            }
            else {
                Get-VerifyAutoScope -Root $root
            }
            Write-Host ""
            Write-Host "== auto-narrowing" -ForegroundColor Cyan
            if ($autoScope.Determined) {
                $SkipInfraTests = [bool]$autoScope.SkipInfra
                $OnlyInfraFiles = @($autoScope.OnlyInfraFiles)
                $autoScopeApplied = $true
                Write-Host "   $($autoScope.Reason)" -ForegroundColor Yellow
            }
            else {
                Write-Host "   SKIPPED: $($autoScope.Reason) - running everything" -ForegroundColor Yellow
            }
        }
    }

    # -InfraLane narrows whatever the selection above chose to one lane, -InfraShard to one
    # shard of it; see the parameters.
    $infraLaneReason = ""
    $laneCoverage = $null
    if (($InfraLane -ne 'all' -or $InfraShard) -and -not $SkipInfraTests) {
        . (Join-Path $PSScriptRoot "lib/test-lanes.ps1")
        # The selection's own scope, before the lane cut: what the coverage line keeps.
        $preLaneMode = if ($tieredApplied) { 'tiered' } elseif ($OnlyInfraFiles.Count -gt 0) { 'narrowed' } else { 'full' }
        $laneBase = if ($OnlyInfraFiles.Count -gt 0) { @($OnlyInfraFiles) } else { $infraFiles }
        $laneFiles = @(Select-InfraLaneFiles -Root $root -Files $laneBase -Lane $InfraLane)
        $OnlyInfraFiles = @(Select-InfraShardFiles -Files $laneFiles -Shard $InfraShard)
        $shardLabel = if ($InfraShard) { $InfraShard } else { '1/1' }
        $laneCoverage = Get-InfraLaneCoveragePlan -PreLaneMode $preLaneMode -LaneBaseCount $laneBase.Count `
            -SelectedCount $OnlyInfraFiles.Count -TotalCount $script:coverage.TotalInfraFiles -Lane $InfraLane -Shard $shardLabel
        Write-Host ""
        Write-Host "== infra lane" -ForegroundColor Cyan
        Write-Host ("   [verify-lane] lane={0} shard={1} files={2}/{3} lane-files={4} (scripts/test-lanes.json; the other lanes and shards run in their own jobs)" -f `
                $InfraLane, $shardLabel, $OnlyInfraFiles.Count, $laneBase.Count, $laneFiles.Count) -ForegroundColor Yellow
        if ($OnlyInfraFiles.Count -eq 0) {
            $SkipInfraTests = $true
            $infraLaneReason = "-InfraLane $InfraLane -InfraShard $shardLabel`: no selected scripts/tests file belongs to this lane shard"
        }
    }

    # Reason text for every per-step skip below: distinguishes an explicit-flag
    # skip (caller proved it) from an auto-detected one (verify.ps1 proved it itself), so no
    # skip line below ever claims a flag was passed when it was not - required by this file's
    # own rule that a skip is always visible, never silent, and always names its own basis.
    $skipInfraReason =
        if ($infraLaneReason) { $infraLaneReason }
        elseif ($autoScopeApplied) { "auto-narrowing by the diff: $($autoScope.Reason)" }
        elseif ($prInfraSelectionApplied) { $prSelectionReason }
        elseif ($OnlyLightGates) { "-OnlyLightGates (this run is only the light gates on the gates lane; full scripts/tests coverage stays with the verify run on the verify lane)" }
        else { "-SkipInfraTests (the caller itself made sure scripts/** did not change)" }

    # Plan half of the coverage report: computed from the SAME $SkipInfraTests/
    # $OnlyInfraFiles values the infra-tests step below actually acts on - whether they came
    # from an explicit caller or from Get-VerifyAutoScope just above - so this can never name a
    # scope the run does not also act on. Intent only: $script:coverage.GroundTruthConfirmed
    # stays $false until the infra-tests section itself confirms what actually happened (see
    # below) - a plan is not evidence of what ran (AC-4).
    # `tiered` is checked BEFORE the generic "a selection exists => narrowed" test,
    # because both are true at once on the required check - the distinction is which mechanism
    # produced the selection, and only this file knows that.
    $script:coverage.Mode =
    if ($SkipInfraTests) { "skipped" }
    elseif ($tieredApplied) { "tiered" }
    elseif ($OnlyInfraFiles.Count -gt 0) { "narrowed" }
    else { "full" }
    # tiered on the required PR check = the diff selection: deferred is everything not selected.
    $script:coverage.DeferredInfraFiles = if ($tieredApplied) { $script:coverage.TotalInfraFiles - $OnlyInfraFiles.Count } else { $null }
    $script:coverage.SelectedInfraFiles =
        if ($SkipInfraTests) { 0 }
        elseif ($OnlyInfraFiles.Count -gt 0) { $OnlyInfraFiles.Count }
        else { $script:coverage.TotalInfraFiles }
    # A lane shard job (issue 4058) keeps the selection's own scope (full or tiered, never
    # `narrowed` for the lane cut) and names its part: lane, shard, and the selected files the
    # other lane and shard jobs run. Also when its part is empty: the line still says what the
    # other jobs cover.
    if ($laneCoverage) {
        $script:coverage.Mode = $laneCoverage.Mode
        $script:coverage.SelectedInfraFiles = $laneCoverage.SelectedInfraFiles
        $script:coverage.DeferredInfraFiles = $laneCoverage.DeferredInfraFiles
        $script:coverage.Lane = $laneCoverage.Lane
        $script:coverage.Shard = $laneCoverage.Shard
        $script:coverage.OtherLaneFiles = $laneCoverage.OtherLaneFiles
    }

    # Stage id (short, stable, machine-parseable) is looked up from title, not
    # passed as a second Invoke-Step argument - a second argument would have changed every call
    # site's text, and scripts/tests/architecture-eval.tests.ps1 already greps this file for one
    # specific call site's exact wording (asserting AE006's sourcemap wiring, see that step's own
    # comment further down) - found by running the full suite after the first version of this
    # change (that regression went red on exactly that regex, matched against this very comment
    # once it started quoting the call site literally - moved to paraphrase for that reason).
    # Keying by title instead leaves every call site byte-for-byte as it was; only a title
    # missing from the map (a new step nobody registered) falls back to the raw title as its own
    # id.
    # The map is kept complete by scripts/verify-stage-id-map-check.ps1, itself a step below:
    # a step added here without an entry, or an entry left behind after its step is gone,
    # reddens the run.
    #
    # ADR-007 Decision item 8, AC-3: the map is no longer a hand-written literal
    # here. It is built below from scripts/gates.json's own "verify-stage" tier - each entry's
    # "verifyStageTitle" field is the left-hand key, its "id" field the right-hand value, exactly
    # the pairs this hashtable used to spell out by hand (see that file's own schema comment for
    # the field). The objection that used to keep this a literal - scripts/
    # gate-removal-notice-check.ps1 reads it via `git show <sha>:scripts/verify.ps1`, and a
    # generated map is absent from the file at any commit - does not survive per ADR-007's own
    # Decision text on this point: "the identical `git show` reads gates.json just as well, at
    # the same historical commit." That check now reads scripts/gates.json instead (see its own
    # header). scripts/verify-stage-id-map-check.ps1 is re-pointed the same way: it confirms
    # every Invoke-Step call below has a scripts/gates.json entry, and vice versa, reading
    # gates.json instead of parsing this assignment as a literal hashtable.
    #
    # One pair cannot live in scripts/gates.json at all: the harness canon's platform-name gate
    # (title/id ending in "-free", added by hand right after the loop) forbids writing its own
    # value down in any tracked file under scripts/ or docs/ other than this one
    # (scripts/lib/canon-gates.ps1's own $canonForbiddenTermExempt has exactly one entry, this
    # file) - scripts/gates.json is under scripts/ and carries no such exemption, so that one
    # entry stays hand-written here exactly as before, never in the loop below.
    $gatesManifest = Get-Content -LiteralPath (Join-Path $PSScriptRoot "gates.json") -Raw -Encoding UTF8 | ConvertFrom-Json
    $script:stageIdMap = @{}
    foreach ($gate in $gatesManifest.gates) {
        if ($gate.tiers -contains "verify-stage" -and $gate.verifyStageTitle) {
            $script:stageIdMap[$gate.verifyStageTitle] = $gate.id
        }
    }
    $script:stageIdMap["roblox-free (harness canon)"] = "roblox-free"

    # A step with -NonCode checks something the calendar or the host load can turn
    # red with no code change (GOALS.md date, run-time budget). Its failure is a separate
    # finding - printed as a `NONCODE-FINDING` line, filed as one task per check by
    # scripts/non-code-findings-to-issue.ps1 - and never reaches $failures, the verdict that
    # drives red `main`.
    $script:nonCodeFindings = @()
    function Invoke-Step([string]$title, [scriptblock]$body, [string]$NonCode) {
        Write-Host ""
        Write-Host "== $title" -ForegroundColor Cyan
        $stageId = if ($script:stageIdMap.ContainsKey($title)) { $script:stageIdMap[$title] } else { $title }

        # Invoke-VerifyBudgetedStage runs $body once and measures it; an exceeded
        # per-stage budget is a warning, never a red verdict - host load alone exceeded it on
        # correct PRs. Resolve-VerifyBudgetStageResult (scripts/lib/
        # verify-budget.ps1) is the one place that decides this.
        $result = Invoke-VerifyBudgetedStage -Stage $stageId -Body $body -Budget $script:verifyBudget
        Add-Timing $stageId $result.Seconds
        $outcome = Resolve-VerifyBudgetStageResult -Result $result -Title $title

        foreach ($warning in $outcome.Warnings) {
            Write-Host $result.Verdict.Line -ForegroundColor Yellow
            if ($env:GITHUB_ACTIONS -eq 'true') { Write-Host "::warning title=verify stage budget::$warning" }
            $script:budgetWarnings += $warning
        }

        if ($NonCode -and $outcome.Failures.Count -gt 0) {
            foreach ($f in $outcome.Failures) {
                $script:nonCodeFindings += "NONCODE-FINDING: $NonCode | $(($f -replace '\s+', ' '))"
            }
            Write-Host "   NON-CODE FINDING (does not redden the verdict): $title" -ForegroundColor Yellow
        }
        elseif ($outcome.Failures.Count -gt 0) {
            $script:failures += $outcome.Failures
            Write-Host "   FAIL: $title" -ForegroundColor Red
        }
        else {
            Write-Host "   ok" -ForegroundColor Green
        }
    }

    # Generated artifacts. We keep them out of Git, but the check requires them to exist.
    #
    # --- Harness canon gates ---------------------------------
    #
    # These three gates are this repository's own, not the game project's. They arrived with
    # commit baafa7d, were overwritten by the stage-1 snapshot of the game harness, and are
    # restored here deliberately rather than as a wholesale replacement of the runner around
    # them: the snapshot's steps still have work to do while the game layer is being removed.
    #
    #   required-reading  AGENTS.md carries a "Required Reading Order" section, and every link
    #                     in it points at a docs/roles/*.md file - no exemption for external
    #                     URLs (the violation this gate most needs to catch) and none for a
    #                     reference-style link, which hides the target away from the obligation.
    #   links             every relative markdown link in AGENTS.md and docs/**/*.md, inline or
    #                     reference-style, resolves to a file git actually tracks, case exact.
    #   roblox-free       no file under docs/ or scripts/ names the game platform. This is the
    #                     measuring instrument of stage 2: the harness is provider- and
    #                     product-neutral, and this gate goes green only when the last of the
    #                     product context is gone. This script is the one exemption, because it
    #                     has to name what it forbids; AGENTS.md sits outside the scanned roots
    #                     by construction, not by exemption.
    #
    # Existence is checked against `git ls-files`, not the filesystem: Test-Path is
    # case-insensitive on Windows and would pass a link to docs/ROLES/Reviewer.md that no other
    # checkout in the world can open.
    #
    # No skip flag for any of the three, same rule as every other step in this file.

    # The gate bodies themselves live in scripts/lib/canon-gates.ps1: an inline body
    # has no seam, so nothing could exercise these three short of a full verify.ps1 run - which is
    # why they were this repository's only untested gates. The logic there is the logic that was
    # here, moved unchanged.
    . (Join-Path $PSScriptRoot "lib/canon-gates.ps1")

    # Deliberately NOT gated behind -OnlyLightGates (or any other flag). "No skip
    # flag for any of the three" (comment above) is an existing, tested policy
    # (scripts/tests/canon-gates.tests.ps1's round-4 finding B5 pins the call site to have zero
    # If/While/For/Foreach/Switch ancestors between it and the script root - wrapping these three
    # steps in a condition, even "if (-not $OnlyLightGates)", is exactly the mutation that test
    # exists to catch) that this issue does not reopen. pr-gates.yml's own `light-gates` job
    # therefore also runs these three - redundant with the `verify` job's own run of them, but
    # cheap (they scan docs/+scripts/ text, no network) and never the source of this issue's
    # savings, which come entirely from the movable block below.
    $canonLsFiles = @(& git ls-files)
    if ($LASTEXITCODE -ne 0) { throw "'git ls-files' failed in $root - the canon gates cannot check anything without it" }
    $canonTracked = Get-CanonTrackedSet -Paths $canonLsFiles

    # The term(s) roblox-free forbids under docs/ and scripts/, and the one tracked file allowed
    # to carry them - this one, which cannot name what it forbids without writing it down. Both
    # stay here rather than move into the library, so that the exemption list remains a single
    # entry: a copy of any term inside scripts/lib/canon-gates.ps1 would be a second occurrence
    # under scripts/ and the gate would fail on its own implementation (the boundary: change the
    # test, never the gate).
    #
    # ONE ARRAY, N TERMS. The factory leads more than one target project, so
    # this gate has to know more than one forbidden name. Appending an entry here costs nothing on
    # $canonForbiddenTermExempt below: every pattern in this array lives only inside this one
    # already-exempted file, so the exemption list stays at one entry no matter how many terms this
    # array grows to - scripts/tests/canon-gates.tests.ps1 asserts both halves of that directly
    # (a second term is caught, and the exemption list is unchanged). Adding a term costs TWO
    # lines, not one, though: this array entry, and a matching digest in that same test file's
    # $script:ExpectedForbiddenTermSha256 (a review finding on AC-1/AC-4's original wording) - the
    # pin is a count- and order-sensitive comparison, so an unpinned addition here
    # reddens the AC-1 test until its digest list is updated to match.
    $canonForbiddenTermPatterns = @(
        '(?i)roblox'
    )
    $canonForbiddenTermExempt = @("scripts/verify.ps1")

    # Invoke-Step reads $LASTEXITCODE, so an in-process gate has to set it explicitly - a body
    # that leaves it alone would inherit whatever the previous native call left behind. Output
    # is capped: the stage-2 strip starts with hundreds of roblox-free findings, and a gate that
    # floods the terminal is a gate nobody reads.
    $canonMaxShown = 40
    function Set-CanonGateResult([string[]]$Problems) {
        if ($Problems.Count -eq 0) {
            $global:LASTEXITCODE = 0
            return
        }
        $shown = 0
        foreach ($p in $Problems) {
            if ($shown -ge $canonMaxShown) { break }
            Write-Host "   $p" -ForegroundColor Red
            $shown++
        }
        if ($Problems.Count -gt $canonMaxShown) {
            Write-Host ("   ... and {0} more (total {1})" -f ($Problems.Count - $canonMaxShown), $Problems.Count) -ForegroundColor Red
        }
        $global:LASTEXITCODE = 1
    }

    Invoke-Step "required-reading (harness canon)" {
        Set-CanonGateResult -Problems @(Get-CanonRequiredReadingProblems -Root $root -Tracked $canonTracked)
    }

    Invoke-Step "links (harness canon)" {
        Set-CanonGateResult -Problems @(Get-CanonLinkProblems -Root $root -Tracked $canonTracked)
    }

    Invoke-Step "roblox-free (harness canon)" {
        Set-CanonGateResult -Problems @(Get-CanonForbiddenTermProblems -Root $root -Tracked $canonTracked -Patterns $canonForbiddenTermPatterns -Exempt $canonForbiddenTermExempt)
    }

    # From here through context-size below, every Invoke-Step
    # is one of the 20 movable gates (verify-stage tier entries in scripts/gates.json, minus
    # infra-tests and minus the three harness canon gates just above, which are pinned in
    # place). This whole span is real, deterministic,
    # no-network work that was queuing behind (and inside) that same job for no reason: a
    # separate `gates` lane already exists (pr-gates.yml) for exactly this shape of
    # check. -SkipLightGates removes the whole span from THIS run; pr-gates.yml's own
    # `light-gates` job calls this same script with -OnlyLightGates so the gate bodies below are
    # the literal same code on both lanes ("the same gates, the same verdict, a different lane" -
    # AC-1) - nothing here is duplicated or reimplemented for the other lane. A bare local
    # run, and every other workflow's invocation, passes neither flag and runs this span exactly
    # as before (AC-4: the full run stays the canonical, unweakened gate everywhere
    # else).
    if (-not $SkipLightGates) {

    Invoke-Step "CI git history check" {
        $python = (Get-Command python3 -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
        $historyArgs = @('-IB', (Join-Path $PSScriptRoot 'ci-history-check.py'), '--templates', $root)
        if ($OnlyLightGates -and $env:GITHUB_ACTIONS -eq 'true' -and $env:GITHUB_EVENT_NAME -eq 'pull_request') {
            $historyArgs += @('--revision', $env:GITHUB_SHA)
        }
        Invoke-VerifyBudgetedGateProcess -Exe $python -ArgumentList $historyArgs
    }

    # Link check (TASK-013 AC-3): dangling references in AGENTS.md/CLAUDE.md/GAME.md/
    # PLATFORM.md/docs/decisions/**/docs/tasks/** are a build failure, same ratchet mechanic as
    # architecture eval above (baseline of pre-existing debt, red only on a fingerprint the
    # baseline does not already know). No -SkipLinkCheck flag, for the same reason
    # -SkipArchitectureEval does not exist: skill dev-process 1.4 applies here exactly as
    # it does to every other step.
    Invoke-Step "link check (TASK-013)" {
        $psExe = (Get-Process -Id $PID).Path
        Invoke-VerifyBudgetedGateProcess -Exe $psExe -ArgumentList @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", (Join-Path $PSScriptRoot "link-check.ps1"))
    }

    # Function duplication check: a function declared (`function <Name>`) in more
    # than one file under scripts/ (excluding scripts/tests/) is a build failure - see that
    # script's own header for the defect class (Resolve-GhExe in 26+ files, Invoke-Gh in 21+
    # at the time) and the baseline ratchet this repo carries until the
    # scripts/lib/gh.ps1 unification collapses the legacy copies for real. Same placement
    # rationale as link-check just above: deterministic, source-text-only, no network. No skip
    # flag, same reason as every other step here (skill dev-process 1.4).
    Invoke-Step "function duplication check" {
        $psExe = (Get-Process -Id $PID).Path
        Invoke-VerifyBudgetedGateProcess -Exe $psExe -ArgumentList @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", (Join-Path $PSScriptRoot "function-duplication-check.ps1"))
    }

    # Check the no-background/report-ends-session rules in the actual Sortie implementer
    # prompt, scripts/anwisa/mac/WORKFLOW.md. Source-only, no network.
    Invoke-Step "brief no-background/report-ends-session rule check" {
        $psExe = (Get-Process -Id $PID).Path
        Invoke-VerifyBudgetedGateProcess -Exe $psExe -ArgumentList @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", (Join-Path $PSScriptRoot "brief-background-ban-check.ps1"))
    }

    # Operational agent instructions must not name another project or carry a default project
    # hint. The checker owns its explicit scan list and proves refusal in Pester.
    Invoke-Step "operational project-name check" {
        $psExe = (Get-Process -Id $PID).Path
        Invoke-VerifyBudgetedGateProcess -Exe $psExe -ArgumentList @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", (Join-Path $PSScriptRoot "operational-project-name-check.ps1"))
    }

    # Publish scan: the tree this repository publishes carries no secret,
    # VPS address, owner home or workspace path, private repository slug outside a History
    # section, or personal e-mail. Tracked files only, so ignored runtime state (.state/,
    # .sortie/) on a runner or worker checkout cannot flip the verdict. Deterministic,
    # source-text-only, no network; exceptions live in scripts/publish-scan.json.
    Invoke-Step "publish scan" {
        Invoke-VerifyBudgetedGateProcess -Exe $pwsh7 -ArgumentList @("-NoProfile", "-File", (Join-Path $PSScriptRoot "publish-scan.ps1"), "-Root", $root, "-TrackedOnly")
    }

    # Factory version-chain sync check: docs/factory.md's "Version chain (short)"
    # section and docs/factory-version-chain.md's own copy of that payload (split apart earlier)
    # used to rely on prose alone ("keep the two in sync by hand") - nothing caught
    # one copy drifting from the other. Same placement/no-skip rationale as
    # operational-project-name-check just above: deterministic, source-text-only, no network.
    Invoke-Step "factory version-chain sync check" {
        Invoke-VerifyBudgetedGateProcess -Exe $pwsh7 -ArgumentList @("-NoProfile", "-File", (Join-Path $PSScriptRoot "factory-version-chain-sync-check.ps1"))
    }

    # Stale PR review visibility - removed: the step flagged a PR nobody had reviewed yet, the
    # missing half of the deleted `independent-approve` gate. Review is no longer a verify step;
    # docs/process/review-policy.md describes the current review policy.

    # Pin reachability check: a historical-commit pin in scripts/tests/**, or the pin of this
    # repository's own .anwisa/factory.json, that
    # -Ref (origin/main here, the default) cannot reach is a build failure - see
    # scripts/pin-reachability-check.ps1's own header for why this class of defect is worth a
    # dedicated gate. No -SkipPinReachabilityCheck flag exists, for the same reason
    # -SkipLinkCheck/-SkipArchitectureEval do not: skill dev-process §1.4 applies here
    # exactly as it does to every other step.
    Invoke-Step "pin reachability check" {
        $psExe = (Get-Process -Id $PID).Path
        $pinCheckArgs = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", (Join-Path $PSScriptRoot "pin-reachability-check.ps1"))
        if ($env:GITHUB_ACTIONS -eq 'true' -and (git rev-parse --is-shallow-repository) -eq 'true') {
            $pinCheckArgs += @('-GitHubRepo', $env:GITHUB_REPOSITORY)
        }
        Invoke-VerifyBudgetedGateProcess -Exe $psExe -ArgumentList $pinCheckArgs
    }

    # Mojibake check: a content-based round-trip detector over every tracked
    # non-binary file, catching UTF-8 text that was misdecoded through cp1251/cp1252 and
    # re-saved as UTF-8 (the mechanism behind both known real corruptions -
    # architecture/baseline.json and selene.toml's [lints] comment - neither of which any
    # existing gate had a reason to look at). Same placement rationale as link-check above:
    # deterministic, source-text-only, no product/network, belongs with the other structural
    # checks before the expensive tiers. No -SkipMojibakeCheck flag, for the same reason no
    # other step in this file has one (skill dev-process 1.4).
    Invoke-Step "mojibake check" {
        $psExe = (Get-Process -Id $PID).Path
        Invoke-VerifyBudgetedGateProcess -Exe $psExe -ArgumentList @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", (Join-Path $PSScriptRoot "mojibake-check.ps1"))
    }

    # PS1 BOM / non-ASCII string literal check: a machine-checkable form of the
    # historical "PowerShell .ps1 Scripts" pitfall - a BOM-less .ps1 with non-ASCII inside
    # a string literal (not a comment - see the gate's own header for why that distinction is
    # the whole point) can stop parsing entirely under Windows PowerShell 5.1. Invoked under
    # $pwsh7 explicitly, NOT $psExe like every other step here - scripts/ps1-bom-check.ps1
    # itself requires pwsh 7 (gate-canon.md Rule 1; see $pwsh7's own resolution comment above
    # for why $psExe would be the wrong choice for this one step). Same placement rationale as
    # mojibake-check just above: deterministic, source-text-only, no product/network, belongs
    # with the other structural checks before the expensive tiers. No -SkipPs1BomCheck flag,
    # for the same reason no other step in this file has one (skill dev-process 1.4).
    Invoke-Step "PS1 BOM / non-ASCII string literal check" {
        Invoke-VerifyBudgetedGateProcess -Exe $pwsh7 -ArgumentList @("-NoProfile", "-File", (Join-Path $PSScriptRoot "ps1-bom-check.ps1"))
    }

    # Windows-only calls in scripts/tests: a deny-list gate over the PowerShell
    # test tier catching an unguarded Windows-only construct (a CI finding -
    # `Start-Process -WindowStyle` is a hard bind error on pwsh's non-Windows edition) before it
    # reaches the Linux CI runner instead of after a ~31-minute run plus queue wait. Invoked
    # under $pwsh7 explicitly, same reason as ps1-bom-check.ps1 just above: the gate script
    # itself declares `#Requires -Version 7` (gate-canon.md Rule 1). Same placement rationale as
    # the other structural checks here: deterministic, source-text-only, no product/network,
    # before the expensive tiers - and specifically before the scripts/tests tier it protects,
    # so a class-of-mistake like this one is named before that tier spends real time running
    # (or, on a Windows dev machine, silently passing) the very file at fault. No
    # -SkipWindowsOnlyCallsCheck flag, for the same reason no other step in this file has one
    # (skill dev-process 1.4).
    Invoke-Step "Windows-only calls in scripts/tests check" {
        Invoke-VerifyBudgetedGateProcess -Exe $pwsh7 -ArgumentList @("-NoProfile", "-File", (Join-Path $PSScriptRoot "windows-only-calls-check.ps1"))
    }

    # Language check: every tracked text file is English.
    # Red on any Cyrillic character - code, comments, output strings, docs and data alike (an
    # earlier version read only selected source comments). The gate's allowlist is empty: fixtures that
    # prove legacy Russian parsing store \uXXXX escapes, decoded by the tests that unpack them. Same
    # placement rationale as link-check/mojibake-check above: deterministic, source-text-only, no
    # product/network, belongs with the other structural checks before the expensive tiers. No
    # -SkipCommentLanguageCheck flag, for the same reason no other step in this file has one (skill
    # dev-process 1.4).
    Invoke-Step "comment language check" {
        $psExe = (Get-Process -Id $PID).Path
        Invoke-VerifyBudgetedGateProcess -Exe $psExe -ArgumentList @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", (Join-Path $PSScriptRoot "comment-language-check.ps1"))
    }

    # Standalone docs check (plan 3.1, O8): the tree reads without the private tracker. Red on
    # a tracker reference ("#" + digits, issues/<n>, pull/<n>) outside a full link to the public
    # repository, and on a guillemet quote outside docs/decisions/. Archive paths and data files
    # are listed in scripts/standalone-docs.json. Same placement rationale as the language check
    # above: deterministic, source-text-only, no network.
    Invoke-Step "standalone docs check" {
        Invoke-VerifyBudgetedGateProcess -Exe $pwsh7 -ArgumentList @("-NoProfile", "-File", (Join-Path $PSScriptRoot "standalone-docs-check.ps1"))
    }

    # Execute bit on scripts/tests/helpers stand-ins: a mode this platform
    # cannot see (Windows checkouts have no POSIX x bit) but Linux CI enforces at run time -
    # exactly the gap that let two stand-ins land that ran nowhere but Windows-local
    # verify. Placed next to test-shim-selection-check above for the same reason: cheap,
    # text/metadata-only, before the expensive tiers, and protecting the same directory. No
    # -SkipExecBitCheck flag, for the same reason no other step in this file has one (skill
    # dev-process 1.4).
    Invoke-Step "execute bit check for scripts/tests/helpers" {
        $psExe = (Get-Process -Id $PID).Path
        Invoke-VerifyBudgetedGateProcess -Exe $psExe -ArgumentList @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", (Join-Path $PSScriptRoot "exec-bit-check.ps1"))
    }

    # Goals and KR checks are retired: they have no measured source.
    # Historical values must not block verification or emit freshness findings; a redesign is pending.

    # Stage-id map coverage: every step this file runs is declared in the stage-id
    # map above, and the map declares nothing else. The map is the list
    # scripts/gate-removal-notice-check.ps1 diffs across a PR's base and head, so a step missing
    # from it is a gate that can be deleted with nothing objecting - which is what had happened
    # to four of the fifteen steps, three of them the harness canon gates just above. The map
    # stays hand-written on purpose (a runtime-generated map is not in the file for
    # gate-removal-notice to read at all); this step is what keeps it honest. Same placement
    # rationale as the two steps above: deterministic, source-text only, no network. No skip
    # flag, same reason as every other step here (skill dev-process 1.4).
    Invoke-Step "verify stage-id map check" {
        Invoke-VerifyBudgetedGateProcess -Exe $pwsh7 -ArgumentList @("-NoProfile", "-File", (Join-Path $PSScriptRoot "verify-stage-id-map-check.ps1"))
    }

    # Declared paths: every path this repository's review machinery NAMES is a path
    # git actually tracks. The rule-file list inside scripts/rule-answer-check.ps1 and every exact
    # path in .gitattributes. A required gate had been printing docs/roles/coordinator.md
    # on every green run for eleven days after that file was deleted upstream - invisible to any
    # gate, because the canon `links` check reads markdown links and nothing
    # else. Same placement rationale as the steps above: deterministic, source-text and
    # `git ls-files` only, no network. No skip flag, same reason as every other step here (skill
    # dev-process 1.4).
    Invoke-Step "declared paths check" {
        Invoke-VerifyBudgetedGateProcess -Exe $pwsh7 -ArgumentList @("-NoProfile", "-File", (Join-Path $PSScriptRoot "declared-paths-check.ps1"))
    }

    # Workflow timeout check. Every job
    # in every .github/workflows/*.yml(/.yaml) file declares a job-level timeout-minutes (or is
    # a reusable-workflow call GitHub itself refuses one on), and none carries a job-level
    # continue-on-error: true. This step was ONLY reachable through
    # scripts/tests/workflow-timeout-check.tests.ps1, itself only reachable through the
    # scripts/tests tier - which auto-narrowing skips whenever a PR's diff
    # selects zero guard files for that tier, measured directly against a new workflow file
    # (Get-IncrementalTestSelection: selected=0, includes-timeout-gate=$false). A PR that adds a
    # workflow with no timeout-minutes and touches nothing under scripts/ would have gone green
    # with the gate never executing at all - precisely the "next added workflow" case AC-5 was
    # written to catch. Registered here instead: unconditional, before the narrowing decision
    # even runs, same placement rationale as the other structural checks above (deterministic,
    # source-text-only, no `gh`, sub-second - qualifies on this repository's own terms for a
    # step outside the narrowable tier). The Pester file remains this gate's unit coverage, not
    # its only trigger.
    Invoke-Step "workflow timeout check" {
        # $pwsh7, not $psExe: workflow-timeout-check.ps1 itself declares `#Requires -Version 7`
        # (gate-canon.md Rule 1), same reason ps1-bom-check.ps1/windows-only-calls-check.ps1/
        # declared-paths-check.ps1/verify-stage-id-map-check.ps1
        # above are all invoked under $pwsh7 explicitly - $psExe is "whatever engine is running
        # THIS verify.ps1 right now", which under Windows PowerShell 5.1 (verify.ps1 is itself
        # validated to run under 5.1, not just pwsh 7 - docs/roles/worker.md Boundaries) hard
        # -fails a v7-required script with ScriptRequiresUnmatchedPSVersion instead of running it
        # (caught live: this exact mistake reddened a 5.1 verify run on this PR, via the
        # now-deleted pre-push hook, which deterministically resolved 5.1 first).
        Invoke-VerifyBudgetedGateProcess -Exe $pwsh7 -ArgumentList @("-NoProfile", "-File", (Join-Path $PSScriptRoot "workflow-timeout-check.ps1"))
    }

    # Label dictionary (AC-2). scripts/label-dictionary.json is the canonical roster of every
    # process label the harness relies on (AC-1). This step fails the run if a script or workflow
    # references a label-shaped token the dictionary does not declare, if a declared label does not
    # exist as a real label in this repository, or if a label this project deliberately excluded
    # (AC-5 - lane:mac, lane:research) has reappeared, or a live label description contains Cyrillic.
    # Wired here as a hard stage,
    # not run only advisory from a dispatcher tick, because this issue's own point is that a
    # silently-skipped check is indistinguishable from a passing one - the exact failure mode
    # scripts/defect-triage-check.ps1's own advisory-only design (historical: tag anwisa-2.x-final)
    # accepts for a different, dispatcher-owned concern. Same placement rationale as
    # declared-paths-check.ps1 just above (a tree/tracker consistency check, no PR-specific context)
    # and same $pwsh7 invocation as that step (gate-canon.md Rule 1 - new gates target pwsh 7, see
    # scripts/pwsh7-gates.json). No skip flag, same reason as every other step here (skill
    # dev-process 1.4).
    Invoke-Step "label dictionary check" {
        & $pwsh7 -NoProfile -File (Join-Path $PSScriptRoot "label-dictionary-check.ps1")
    }

    # Worklog format: added/changed files under reviews/, proposals/
    # follow the format skill dev-process's session-logs.md documents (first line, no
    # BOM, ASCII dated filename, 8000-char ceiling). worklogs/ dropped from scope:
    # this repo never writes worklogs/ files, so that directory was
    # a permanent zero-target case, not an ordinary empty diff - see worklog-format-check.ps1's
    # own header for the full reasoning. The step id/title stay unchanged; only the scanned
    # directories narrowed. Same placement rationale as other structural checks
    # above (deterministic, source-text-only). No -SkipWorklogFormatCheck flag, same reason as
    # every other step here (skill dev-process 1.4).
    Invoke-Step "worklog format check" {
        $psExe = (Get-Process -Id $PID).Path
        Invoke-VerifyBudgetedGateProcess -Exe $psExe -ArgumentList @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", (Join-Path $PSScriptRoot "worklog-format-check.ps1"))
    }

    Invoke-Step "context-size (required context <= 16000 characters)" {
        $psExe = (Get-Process -Id $PID).Path
        Invoke-VerifyBudgetedGateProcess -Exe $psExe -ArgumentList @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", (Join-Path $PSScriptRoot "context-size.ps1"))
    }

    } # -not $SkipLightGates (movable gates)

    # Infrastructure tests may need build/ on a fresh checkout.
    #
    # Left unconditional (not folded into the -SkipLightGates span just above) -
    # the scripts/tests tier just below needs build/ to exist whether or not the light gates
    # ran in this same invocation, and pr-gates.yml's own `light-gates` job (-OnlyLightGates)
    # never reaches the scripts/tests tier at all, so creating an unused directory there costs
    # nothing.
    if (-not (Test-Path "build")) {
        New-Item -ItemType Directory -Path "build" | Out-Null
    }

    # Infrastructure checks (resource queue, publishing). They live here,
    # not in a session's scratch notes: scratch notes disappear along with the session, and
    # the next agent is forced to take it on faith. Regression coverage must grow together
    # with the code - the rule is recorded in skill dev-process §1.4.
    # A separate process: the checks fiddle with environment variables and child processes,
    # and that can't be shared with this session.
    # Marked BEFORE the branch below runs, not after - a throw inside either
    # branch (the skip branch is plain Write-Host and cannot throw in practice, but the run
    # branch spawns a whole process and parses its output) still leaves this $true, which is
    # exactly the signal the tail report needs to say "we got as far as the tier, but it did
    # not finish" instead of "we never even tried".
    $script:coverage.InfraStageEntered = $true

    if ($SkipInfraTests) {
        Write-Host ""
        Write-Host "== infra tests (scripts/tests)" -ForegroundColor Cyan
        Write-Host "   SKIPPED: $skipInfraReason" -ForegroundColor Yellow
        # A skip is a deliberate, synchronous decision with no subprocess to lose
        # track of - "planned" and "actual" cannot diverge here the way they can once a real
        # run-tests.ps1 process is launched below, so ground truth is confirmed immediately.
        # $script:coverage.Mode/SelectedInfraFiles were already set to "skipped"/0 by the plan
        # half above; TotalInfraFiles (computed from disk at the top of this file) is untouched.
        $script:coverage.GroundTruthConfirmed = $true
    }
    else {
        Invoke-Step "infra tests (scripts/tests)" {
            $hostTestSemaphoreState = [pscustomobject]@{ Lease = $null; LastConfirmedUtc = $null }
            $outFile = $null
            $errFile = $null
            $prevOnlyFilesEnv = $null
            try {
                # Acquire a machine-wide slot before spawning run-tests.ps1's own
                # heavy parallel pwsh fan-out. The short lease is renewed by the watchdog's
                # existing bounded foreground poll loop; an uncleanly terminated verify releases
                # its slot promptly by TTL instead of stalling later runs for an hour.
                #
                # -WaitTimeoutSeconds raised from the library's own 900s default (AC-2): a
                # third/fourth concurrent full verify.ps1 on this host must QUEUE for a
                # slot, not give up after 15 minutes and run unthrottled anyway - the library's
                # own default is a deliberate 15-minute give-up for storm-reduction callers in
                # general (see scripts/lib/host-test-semaphore.ps1's own header), but a full
                # verify run can exceed that window on a loaded host, which is exactly when NOT
                # bypassing the throttle matters most. 4h is a generous outer ceiling, not a claim that a run should ever actually take
                # that long - Enter-HostTestSemaphore still polls every 5s and returns the moment
                # a slot frees, same as before.
                #
                # The expedite lane skips the wait (a blocker fix must not queue
                # behind full runs), and on CI the wait is capped under the job's timeout and a
                # run that exhausts it fails visibly instead of running unthrottled/being cancelled.
                $slotPolicy = Get-HostSlotPolicy
                if ($slotPolicy.SkipWait) {
                    Write-Host "host-test-semaphore: expedite lane - not waiting for a heavy-check slot." -ForegroundColor Yellow
                }
                else {
                    $hostTestSemaphoreState.Lease = Enter-HostTestSemaphore -WaitTimeoutSeconds $slotPolicy.WaitSeconds
                    if (-not $hostTestSemaphoreState.Lease -and $slotPolicy.FailOnTimeout) {
                        throw "host-test-semaphore: no heavy-check slot within $($slotPolicy.WaitSeconds)s - failing visibly instead of running unthrottled or being cancelled by the job timeout. Re-run when the server is less busy."
                    }
                }
                if ($hostTestSemaphoreState.Lease) {
                    $hostTestSemaphoreState.LastConfirmedUtc = [DateTime]::UtcNow
                }
                $psExe = (Get-Process -Id $PID).Path
            # History: this step used to redirect via the native `*> file`
            # form and, under $ErrorActionPreference = "Stop", the very first stderr line from
            # the child would wrap into a terminating NativeCommandError at the moment it was
            # WRITTEN, before the redirect operator even chose a destination - losing exactly
            # the log AC-6 promised to preserve. A later fix replaced that whole native-capture
            # invocation with Invoke-InfraTestsWatchdog (below), which redirects through
            # Start-Process's own -RedirectStandardOutput/-RedirectStandardError to two separate
            # files instead - a .NET-level redirect that never runs stderr through PowerShell's
            # own error-stream/ErrorRecord machinery in the first place, so that trap does
            # not apply to this call at all any more (it stays real history for any OTHER native
            # capture in this file that still uses the `*>`/`2>&1` forms it was written about).
            $outFile = [System.IO.Path]::GetTempFileName()
            $errFile = [System.IO.Path]::GetTempFileName()
            # run-tests.ps1 runs in a SEPARATE process (spawned via -File just below), and a
            # [string[]] argument handed across that boundary was verified to silently keep
            # only its first element on this pwsh build (see run-tests.ps1's own -OnlyFiles
            # comment for the reproduction) - an environment variable is what actually crosses
            # a process boundary intact, the same convention this repo already uses for
            # ANWISA_AGENT/ANWISA_LOCK_ROOT. Saved and restored around the call so this step never
            # leaks its selection into anything that runs after it in the same session.
            $prevOnlyFilesEnv = $env:ANWISA_VERIFY_ONLY_FILES
            # The LABEL for that same selection, over the same channel and for the
            # same process-boundary reason. run-tests.ps1 cannot tell a policy layer from a diff
            # selection by looking at the file list, and its own coverage line is what this file
            # later reads back as ground truth - so the label has to travel with the selection.
            $prevSelectionModeEnv = $env:ANWISA_VERIFY_SELECTION_MODE
                if ($OnlyInfraFiles.Count -gt 0) {
                    $env:ANWISA_VERIFY_ONLY_FILES = ($OnlyInfraFiles -join "`n")
                }
                else {
                    Clear-AnwisaEnv -Name 'ANWISA_VERIFY_ONLY_FILES'
                }
                if ($tieredApplied) { $env:ANWISA_VERIFY_SELECTION_MODE = "tiered" } else { Clear-AnwisaEnv -Name 'ANWISA_VERIFY_SELECTION_MODE' }
                # Replaces the old `& $psExe ... *> $outFile` native
                # invocation (unconditionally blocking, no timeout, and the exact "handle
                # inheritance" hang shape scripts/tests/run-tests.ps1's own header already
                # documents as "mechanism 2" for its own nested calls) with a watched
                # Start-Process - see scripts/lib/infra-tests-watchdog.ps1's own header for the
                # full mechanism, why it fixes both ACs at once (AC-2 needs no separate branch
                # here - see that file's own header for why), and why it sits one process-tree
                # level up from where run-tests.ps1 already fixed the same class of hang for its
                # own children.
                $watchdog = Invoke-InfraTestsWatchdog `
                    -PsExe $psExe `
                    -ScriptPath (Join-Path $PSScriptRoot "tests\run-tests.ps1") `
                    -OutFile $outFile `
                    -ErrFile $errFile `
                    -TimeoutSeconds $InfraTestsTimeoutSeconds `
                    -ForwardProgress `
                    -OnPoll {
                        # A local file-lock lease cannot expire: nothing to renew or fence.
                        if ($hostTestSemaphoreState.Lease -and -not ($hostTestSemaphoreState.Lease.PSObject.Properties['Kind'] -and $hostTestSemaphoreState.Lease.Kind -eq 'local')) {
                            # A request that times out is not proof the server rejected it: the
                            # response can be lost after the server has renewed the lease. Make
                            # several short retries while the last confirmed TTL still has room
                            # for one more bounded request; fence only before that safety window
                            # closes, never on the first transient scheduling hiccup. The window
                            # arithmetic itself lives in Test-HostTestSemaphoreShouldFence
                            # (scripts/lib/host-test-semaphore.ps1) - not inline here -
                            # so it has its own unit coverage instead of only ever running inside a
                            # full end-to-end verify.ps1 pass.
                            $renewTimeoutSeconds = 15
                            $renewSafetySeconds = 5
                            $fenceCheck = Test-HostTestSemaphoreShouldFence `
                                -LastConfirmedUtc $hostTestSemaphoreState.LastConfirmedUtc `
                                -LeaseTtlSeconds $hostTestSemaphoreState.Lease.TtlSeconds `
                                -RenewTimeoutSeconds $renewTimeoutSeconds `
                                -RenewSafetySeconds $renewSafetySeconds
                            if ($fenceCheck.ShouldFence) {
                                Write-Host ("host-test-semaphore: no confirmed renewal with only ~{0:N1}s of TTL left - stopping the protected infra-tests tree before the slot can be reused." -f $fenceCheck.RemainingLeaseSeconds) -ForegroundColor Red
                                return $false
                            }
                            try {
                                Update-HostTestSemaphore -Lease $hostTestSemaphoreState.Lease -TimeoutSec $renewTimeoutSeconds
                                $hostTestSemaphoreState.LastConfirmedUtc = [DateTime]::UtcNow
                            }
                            catch {
                                Write-Host ("host-test-semaphore: transient lease renewal failed ({0}); retrying while ~{1:N1}s of confirmed TTL remain." -f $_.Exception.Message, $fenceCheck.RemainingLeaseSeconds) -ForegroundColor Yellow
                            }
                        }
                    }
                $infraExit = $watchdog.ExitCode
                # stderr BEFORE stdout, not the reverse (non-blocking finding):
                # Get-InfraTestsGroundTruth below trusts `-Last 1` to find the genuine execution
                # line specifically because run-tests.ps1 only ever writes its own
                # "[verify-coverage] scope=infra-tests ..." lines to STDOUT, always after every
                # child's own output has already been replayed into that same stream (that
                # file's own header). Concatenating stdout-then-stderr would let a line any child
                # writes to STDERR end up last in this combined array regardless of real
                # chronology, defeating that guarantee (not exploitable today - nothing forges
                # via stderr - but real). stderr-then-stdout keeps the genuine line last as long
                # as it is only ever written to stdout, which is the same assumption
                # Get-InfraTestsGroundTruth already depends on.
                $infraOutput = @(Get-Content -LiteralPath $errFile -Encoding UTF8) + @(Get-Content -LiteralPath $outFile -Encoding UTF8)

                if ($watchdog.StoppedByPoll) {
                    Write-Host "ERROR: the test semaphore lease was not renewed; the protected scripts/tests process was force-stopped before the slot was re-acquired." -ForegroundColor Red
                    $script:coverage.Reason = "the test semaphore lease was not renewed; the protected scripts/tests process was stopped before the slot was re-acquired"
                    $infraOutput | ForEach-Object { Write-Host (Protect-UntrustedOutputLine $_) }
                    $global:LASTEXITCODE = $infraExit
                }
                elseif ($watchdog.TimedOut) {
                    # AC-1: a loud, specific failure - never the silent, indistinguishable-from-
                    # slow hang once reported. $infraExit above is already the
                    # watchdog's own sentinel (-1, never 0/2), so Invoke-Step marks this step
                    # FAIL below without any further parsing of $infraOutput - a killed tier
                    # produced no genuine selection/execution line for Get-InfraTestsGroundTruth
                    # to read anyway, so GroundTruthConfirmed correctly stays $false (tail
                    # report: "incomplete").
                    Write-Host ("ERROR: the full scripts/tests run exceeded the time limit of {0}s - the process was force-killed." -f $InfraTestsTimeoutSeconds) -ForegroundColor Red
                    $script:coverage.Reason = "the scripts/tests run exceeded the time limit of {0}s and was force-stopped" -f $InfraTestsTimeoutSeconds
                    # Review (non-blocking finding): whatever the killed tier DID manage
                    # to print before it was force-terminated is exactly the diagnostic a timeout
                    # should produce (which file(s) were still running, how far the tier got) -
                    # printed here unconditionally, same as the full-log branch below prints on
                    # any other failure, instead of being silently discarded.
                    $infraOutput | ForEach-Object { Write-Host (Protect-UntrustedOutputLine $_) }
                    $global:LASTEXITCODE = $infraExit
                }
                else {

                # Run-tests.ps1 now prints one "[timing] stage=scripts/tests/
                # <file> seconds=<n>" line per *.tests.ps1 file. Pull those out of the capture
                # unconditionally (regardless of the collapse below) so the per-file breakdown
                # reaches the final summary block even on a green, non-verbose run - the whole
                # point of AC-2 was that this number used to be invisible unless someone asked.
                foreach ($line in $infraOutput) {
                    if ($line -match '^\[timing\]\s+stage=(?<stage>\S+)\s+seconds=(?<sec>[\d.]+)\s*$') {
                        Add-Timing $Matches['stage'] ([double]$Matches['sec'])
                    }
                }

                # AC-4, hardened per review (B1/B2, then round 3's B3): ground
                # truth for the tail coverage report - read back from what run-tests.ps1 ITSELF
                # reported having done, never re-derived from $SkipInfraTests/$OnlyInfraFiles
                # alone. Those two only ever describe what THIS process asked run-tests.ps1 to do.
                # Get-InfraTestsGroundTruth (scripts/lib/verify-coverage.ps1) owns the actual
                # parsing: it checks $infraExit - run-tests.ps1's own OS-assigned exit code, which
                # no child of that process can set - FIRST (B3's fix: a killed tier can no longer
                # be dressed up as complete by forging content, because completion is no longer
                # read from content at all), then matches the selection line with `-First 1` and
                # the execution line with `-Last 1` (also B3: replaces round 2's nonce, which
                # round 3 proved readable by any child through the very temp file this step
                # streams run-tests.ps1's own output into, just below) - see that function's own
                # header for the full reasoning and the three review findings that made each
                # check necessary. If run-tests.ps1's own process died before reaching even the
                # selection line (a crash entering the tier), never confirmed
                # finishing (any interruption after that), or simply did not exit 0/2,
                # GroundTruthConfirmed stays $false and the tail report says "incomplete" - never
                # the plan repeated as if it had been confirmed.
                $groundTruth = Get-InfraTestsGroundTruth -InfraOutput $infraOutput -ExitCode $infraExit
                # The label this file asked for must be the label that came back. The
                # two are produced independently (this process sets an environment variable; the
                # child prints what IT decided), so a disagreement means the tiering did not
                # actually reach run-tests.ps1 - the coverage line would then say `narrowed`
                # about a run reviewer.md rejects outright, or `tiered` about a set nobody
                # tiered. Neither is a scope worth printing, so ground truth is withheld and the
                # tail reports "incomplete" with the reason - the same direction every other
                # check in this block takes when two sources disagree.
                if ($groundTruth.GroundTruthConfirmed -and $tieredApplied -and $groundTruth.Mode -ne 'tiered') {
                    $groundTruth.GroundTruthConfirmed = $false
                    $groundTruth.Reason = "verify.ps1 ran the pr layer (scope=tiered), but run-tests.ps1 named its mode '$($groundTruth.Mode)' - the selection label did not reach the child process, the pair cannot be trusted"
                }
                # A lane job keeps its pre-lane scope; the child's label must only fit it.
                if ($groundTruth.GroundTruthConfirmed -and $script:coverage.Lane -and -not (Test-InfraLaneChildMode -PreLaneMode $script:coverage.Mode -ChildMode $groundTruth.Mode)) {
                    $groundTruth.GroundTruthConfirmed = $false
                    $groundTruth.Reason = "verify.ps1 ran lane $($script:coverage.Lane) of a scope=$($script:coverage.Mode) selection, but run-tests.ps1 named its mode '$($groundTruth.Mode)' - the pair cannot be trusted"
                }
                if ($groundTruth.GroundTruthConfirmed) {
                    if (-not $script:coverage.Lane) { $script:coverage.Mode = $groundTruth.Mode }
                    $script:coverage.SelectedInfraFiles = $groundTruth.SelectedInfraFiles
                    $script:coverage.TotalInfraFiles = $groundTruth.TotalInfraFiles
                    $script:coverage.GroundTruthConfirmed = $true
                }
                else {
                    $script:coverage.Reason = $groundTruth.Reason
                }

                # The full line-by-line log (hundreds of OK/FAIL lines) only on failure or
                # -Verbose. Otherwise retain the file names, check counts, infra coverage,
                # and template fixture phase records used with the daily host samples. The
                # [timing] lines are deliberately not added to the filter below: they're
                # already captured above and will appear once, in the final summary of the
                # whole run (AC-4), not a second time here line by line.
                #
                # "The fifth forgery": every line printed
                # in EITHER branch below now passes through Protect-UntrustedOutputLine first -
                # see that function's own header in scripts/lib/verify-coverage.ps1 for the full
                # reasoning. Short version: $infraOutput is run-tests.ps1's own captured
                # stdout+stderr with every child *.tests.ps1 file's own output folded in, and a
                # child can embed ANSI cursor/erase control sequences (ESC[2K, ESC[200D - a
                # plain `\r` does NOT reproduce this, reviewed and ruled out separately) in its
                # own text that, once rendered on a real terminal, repaint the line in place -
                # erasing the two-space indent this else-branch is about to add, so a forged
                # line renders unindented and visually indistinguishable from
                # scripts/verify.ps1's own genuine tail verdict. None of the three genuine
                # "[verify-coverage]" line formatters ever emit a control character, so stripping
                # the whole class from untrusted text is safe on every real line and removes the
                # forgery's actual mechanism, not merely today's two named sequences.
                # [timing] lines are deliberately not added to the filter below: they're
                # already captured above and would otherwise appear a second time here line by
                # line. The churner-orphan signal is NOT a line this
                # tier's captured $infraOutput ever carries at all (a review caught an
                # earlier draft of this comment claiming otherwise) - it lives entirely outside
                # run-tests.ps1, as the swept-churner-pids= field scripts/verify.ps1's own
                # infra-tests `finally` block already adds to the pre-existing [scratch-sweep]
                # line (see that block, further down this file, for the actual signal).
                if ($infraExit -ne 0 -or $VerbosePreference -eq 'Continue') {
                    $infraOutput | ForEach-Object { Write-Host (Protect-UntrustedOutputLine $_) }
                }
                else {
                    # Review round 4, B5: this used to match the bare prefix
                    # `^\[verify-coverage\]`, which passes on $infraOutput - the tier's WHOLE
                    # captured buffer, every child *.tests.ps1 file's own stdout included (same
                    # buffer B1/B3 forged). A test file that prints
                    # "[verify-coverage] status=complete scope=full files=85/85" - exactly the
                    # shape docs/roles/reviewer.md tells a reviewer to grep for - got that string
                    # re-printed into this collapsed display on an ordinary green run that
                    # covered 2 of 87 files (reproduced live by the reviewer). Anchoring on the
                    # tier's OWN shape - `scope=infra-tests ` right after the prefix, which only
                    # run-tests.ps1 itself ever prints (its lines are `scope=infra-tests mode=`
                    # and `scope=infra-tests executed=`; verify.ps1's own final verdict line is
                    # `status=... scope=...`, never `scope=infra-tests`) - keeps a child from
                    # ever getting `status=` echoed through this filter. Parsing
                    # (Get-InfraTestsGroundTruth) never used this filter or this Write-Host
                    # block - it reads $infraOutput directly - so this only ever affected what a
                    # human reviewer sees on screen, not what verify.ps1 itself concludes.
                    #
                    # Round 5: the bare-prefix match above (no trailing `$`) is
                    # exactly what "validates only the prefix" names - a line opening with the
                    # legitimate `scope=infra-tests ` prefix and then carrying anything at all
                    # after it, sanitized or not, still passed. Replaced with
                    # Test-IsGenuineInfraCoverageLine, matched against the SAME fully-anchored
                    # patterns Get-InfraTestsGroundTruth itself parses with (scripts/lib/
                    # verify-coverage.ps1), so this display can no longer drift from what parsing
                    # already treats as genuine - the drift B5 itself was a symptom of. Applied
                    # AFTER sanitizing (not before): a line only qualifies as genuine once its
                    # untrusted control characters are already gone, so the anchor check sees the
                    # same text a human eventually would.
                    $infraOutput |
                        ForEach-Object { Protect-UntrustedOutputLine $_ } |
                        Where-Object { $_ -match '^== |^checks: |^template fixture: ' -or (Test-IsGenuineInfraCoverageLine $_) } |
                        ForEach-Object { Write-Host "  $_" -ForegroundColor DarkGray }
                    Write-Host "  (full log: -Verbose or on failure)" -ForegroundColor DarkGray
                }

                # $LASTEXITCODE gets dragged through Write-Host/Get-Content above - restore it
                # explicitly so Invoke-Step sees the run's real exit code.
                $global:LASTEXITCODE = $infraExit
                } # else (watchdog completed normally)
            }
            finally {
                # Unconditionally, in `finally` - success, failure, or the AC-1
                # timeout above all reach here. A killed tier (AC-1) is the branch GUARANTEED to
                # have just orphaned some in-flight *.tests.ps1 child's scratch (see
                # scripts/lib/scratch-sweep.ps1's own header for why run-tests.ps1's own
                # in-process sweep cannot reach that case), but a plain crash inside
                # run-tests.ps1 itself can leave the same kind of orphan behind, and this is the
                # one place that runs regardless of which of those happened - the same
                # "cleaned up on any outcome" AC-3 itself asks for. $LASTEXITCODE is saved and
                # restored around it: this is a `finally` block, and Invoke-Step reads
                # $LASTEXITCODE the moment this whole step body returns.
                $savedExitForSweep = $global:LASTEXITCODE
                # Review (non-blocking finding): the sweep's own age-based net has to
                # stay ABOVE whatever timeout this call is actually configured with, not just
                # above its OWN 120-minute default in a comment - a caller that raises
                # -InfraTestsTimeoutSeconds past 90 minutes without this link would have the
                # sweep's age net start reclaiming a still-legitimate, merely-slow run's own
                # scratch before AC-1's own timeout ever gets a chance to. Computed from the
                # actual $InfraTestsTimeoutSeconds this call used, with a 30-minute margin on
                # top and never below the historical 120-minute default.
                $sweepMaxAgeMinutes = [Math]::Max(120, [Math]::Ceiling($InfraTestsTimeoutSeconds / 60.0) + 30)
                $sweep = Invoke-ScratchOrphanSweep -MaxAgeMinutes $sweepMaxAgeMinutes
                # $sweep.SweptChurnerPids is part of this same call's own return object -
                # see scripts/lib/scratch-sweep.ps1's own header for what that field counts
                # (orphaned verify-staged-batch-coverage-isolation.tests.ps1 churner processes,
                # an untracked external process shape). Surfaced here,
                # not as a second Write-Host line: it shares this exact sweep's own dead-owner-PID
                # detection, so keeping it on the same line is honest about that, not merely
                # convenient.
                Write-Host ("[scratch-sweep] swept-dead-pid={0} swept-stale={1} swept-churner-pids={2} remaining={3}" -f $sweep.SweptDeadPid, $sweep.SweptStale, $sweep.SweptChurnerPids, $sweep.Remaining) -ForegroundColor DarkCyan
                $global:LASTEXITCODE = $savedExitForSweep

                # Retry-with-backoff removal instead of a bare
                # Remove-Item -ErrorAction SilentlyContinue - a still-running detached
                # grandchild of the infra-tests child can hold this redirect handle open for a
                # short window after the direct child's own .WaitForExit() returns, and the bare
                # form used to swallow the resulting IOException without a trace (same mechanism
                # as the fix for run-tests.ps1's own children, one process-tree level down). A
                # still-failed removal after every retry is loud (a [warn] line), never silent.
                if ($outFile -and -not (Remove-RedirectTempFile -Path $outFile)) {
                    Write-Host "[warn] could not remove infra-tests redirect stdout temp file: $outFile" -ForegroundColor Yellow
                }
                if ($errFile -and -not (Remove-RedirectTempFile -Path $errFile)) {
                    Write-Host "[warn] could not remove infra-tests redirect stderr temp file: $errFile" -ForegroundColor Yellow
                }
                $env:ANWISA_VERIFY_ONLY_FILES = $prevOnlyFilesEnv
                $env:ANWISA_VERIFY_SELECTION_MODE = $prevSelectionModeEnv
                # Release unconditionally - success, failure, or the AC-1 timeout
                # above all reach here, same as the sweep just above it. A $null lease (fail-
                # open case) is a no-op (Exit-HostTestSemaphore's own header).
                Exit-HostTestSemaphore -Lease $hostTestSemaphoreState.Lease
            }
        }
    }

    # Reached only if the branch above (skip or run) finished without an
    # uncaught exception - a throw inside either one jumps straight past this line, to
    # `finally` at the bottom of this file, leaving $script:coverage.InfraStageCompleted
    # $false and the tail report honestly "incomplete".
    $script:coverage.InfraStageCompleted = $true

    # One block, printed once, at the end - not scattered across the
    # ~200-line run as a [timing] line per step. That would have been just as invisible as the
    # status quo it replaced (a check nobody reads proves nothing).
    # TOTAL comes from $overallSw (wall time for the whole run, tool resolution included), not
    # from summing $script:timings: summing would double-count the scripts/tests tier against
    # its own per-file breakdown (AC-2 entries are a subset of the infra-tests stage's time).
    $overallSw.Stop()
    Write-Host ""
    Write-Host "== Timings" -ForegroundColor Cyan
    foreach ($t in $script:timings) {
        Write-Host ("[timing] stage={0} seconds={1}" -f $t.Stage, $t.Seconds)
    }
    Write-Host ("[timing] stage=TOTAL seconds={0}" -f [math]::Round($overallSw.Elapsed.TotalSeconds, 2))

    # Compare the run's own TOTAL against the recorded budget
    # (scripts/verify-budget.md) - printed unconditionally, on both a passing and an
    # exceeding run, so the number is never silently absorbed the way it was before this
    # issue (measured, never compared). Get-VerifyBudget throws (not a silent default) if the
    # budget file itself is missing or unparseable - a missing budget is a failure of this
    # gate's own input, same "missing tool, not a skip" rule as every other verify.ps1 step
    # (skill dev-process 1.4), so it is deliberately NOT wrapped in its own try/catch here:
    # letting it propagate to this file's own top-level `finally` reports it the same honest
    # way any other crash mid-run already is.
    $budgetVerdict = Get-VerifyBudgetVerdict -ActualSeconds $overallSw.Elapsed.TotalSeconds -Budget $script:verifyBudget
    Write-Host $budgetVerdict.Line -ForegroundColor $(if ($budgetVerdict.Exceeded) { "Red" } else { "DarkCyan" })
    if ($budgetVerdict.Exceeded) {
        # A slow host is not a code verdict - a finding, never a failure.
        $script:nonCodeFindings += "NONCODE-FINDING: budget-total | verify.ps1 exceeded the recorded run budget: $($budgetVerdict.Line) (see scripts/verify-budget.md)"
    }
    foreach ($finding in $script:nonCodeFindings) { Write-Host $finding -ForegroundColor Yellow }

    # AC-4's per-stage comparison against the TOTAL check above - the TOTAL check
    # cannot see one stage going bad on its own (a gate growing from 30s to 300s moves TOTAL by
    # a fraction of its own 3x threshold, so a run can grow many times over with this gate
    # green the whole time). Each Invoke-Step call above already ran it right after that stage
    # finished; an exceeded stage is a warning
    # collected in $budgetWarnings, not a failure - see scripts/lib/verify-budget.ps1's
    # Resolve-VerifyBudgetStageResult. A stage with no recorded budget was already skipped there
    # the same way Get-VerifyBudgetStageVerdict's own header describes; the coverage test in
    # scripts/tests/verify-budget.tests.ps1 (asking gates.json, not this run's own selection)
    # is what turns a new, unbudgeted gate into a failure.

    Write-Host ""
    if ($budgetWarnings.Count -gt 0) {
        Write-Host "PER-STAGE BUDGET WARNINGS (do not fail the run):" -ForegroundColor Yellow
        $budgetWarnings | ForEach-Object { Write-Host "  - $_" -ForegroundColor Yellow }
    }
    if ($failures.Count -gt 0) {
        Write-Host "CHECKS FAILED:" -ForegroundColor Red
        $failures | ForEach-Object { Write-Host "  - $_" -ForegroundColor Red }
        $exitCode = 1
    }
    else {
        Write-Host "All checks passed." -ForegroundColor Green
        $exitCode = 0
    }

    # The run's own final word on its own coverage, printed here - the
    # true tail of a normal run, after every other verdict above - not only at the top the way
    # the auto-narrowing header used to be. Built from whatever was actually confirmed above
    # (ground truth read back from run-tests.ps1's own output, or the skip branch's own
    # synchronous confirmation), never from $SkipInfraTests/$OnlyInfraFiles directly - a crash
    # between the infra-tests step and this line is not possible on this path (nothing between
    # them can throw), but the `finally` block below covers every OTHER crash point in this
    # file the same way.
    Write-VerifyHeadEvidence
    Write-VerifyCoverageReport
}
finally {
    # Unconditional second call point. A throw ANYWHERE above - Resolve-
    # Pwsh7, any canon gate, the infra-tests step itself - skips straight past the call inside
    # the try block and lands here instead; Write-VerifyCoverageReport's own `Printed` guard
    # means this never prints a SECOND line on a normal run, only ever the FIRST line on a
    # crashed one - so the tail of an interrupted run still carries the honest "incomplete"
    # verdict $script:coverage was left holding the moment everything stopped, never silence
    # and never the original plan dressed up as a result. Wrapped in its own try/catch as a
    # last resort: if $script:coverage itself was never created (a throw before the very first
    # statement in the try block above, which not even Resolve-Pwsh7 predates) or the dot-
    # sourced library failed to load, this still leaves ONE explicit line rather than silently
    # falling through to nothing - the exact failure mode this whole issue exists to remove.
    try {
        Write-VerifyHeadEvidence
    }
    catch {
        # Same last-resort fallback as the coverage report just below - if
        # $script:headEvidence was never created (a throw before its own assignment, above
        # even the dot-source of scripts/lib/verify-head-evidence.ps1) or New-VerifyHeadStamp
        # itself is unavailable, this still leaves one explicit, machine-readable line instead
        # of silence about which head this run was ever about.
        Write-Host ""
        Write-Host "verify-head: unknown dirty=unknown" -ForegroundColor Red
    }
    try {
        Write-VerifyCoverageReport
    }
    catch {
        # review N2: this used to print `files=?/?`, which does not match the `files=\d+/\d+`
        # shape docs/roles/reviewer.md and every other branch of this report teach a reader to
        # grep for - reachable in practice (Write-VerifyCoverageReport is defined inside the
        # try block above, so a throw before its definition lands here) and hit during review
        # testing. `0/0` keeps the same honest "nothing confirmed" meaning while staying
        # machine-readable like every other line this file prints.
        Write-Host ""
        Write-Host "[verify-coverage] status=incomplete scope=unknown files=0/0 reason=`"coverage reporting itself failed: $($_.Exception.Message)`"" -ForegroundColor Red
    }
    # Runs even on a throw from Resolve-Pwsh7: a missing tool is still a failure, but the
    # calling shell's directory is restored regardless.
    Pop-Location
}

exit $exitCode
