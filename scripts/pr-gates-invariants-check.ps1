#Requires -Version 7
# Gate: pr-gates-invariants-check.ps1
#
# .github/workflows/pr-gates.yml carried three invariants only as prose - a comment inside the
# file itself, never a machine check - and one of them had already been
# violated once by the time the comment was written to guard it. This gate turns the invariants
# that are STILL TRUE today into a standing, mutation-proof check:
#
#   AC-1: every job in the file runs on `runs-on: [gates]`, never
#   `[self-hosted, linux]` or anything else - a heavy label here would queue a 20-second gate
#   behind a 21-32 minute `verify` run on the shared VPS, the exact regression seen after
#   `review-required` landed with the wrong label.
#
#   AC-3: the top-level `concurrency.group` includes `github.event_name`. Without
#   it, a `pull_request_review` run and a `pull_request` run for the same PR share one
#   cancellation group; a review submitted mid-flight would cancel the in-progress `pull_request`
#   run, and that run's own "publish verdict" steps (guarded `if: ${{ !cancelled() }}`) would
#   skip - leaving `linked-issue`/`roadmap-link`/`rule-answer-check` stuck on the `pending`
#   their own first step wrote, with nothing left in flight to overwrite it. Three required
#   contexts blocking a PR forever is exactly the failure the split groups exist to avoid.
#
#   AC-5: a file that runs required contexts on `pull_request` keys its group on
#   the head SHA with an explicit `cancel-in-progress: false` and `queue: max`, so no run of a
#   head cancels another run of the same head, running or pending - see
#   Test-SameHeadCancelViolation below.
#
# AC-2 in its ORIGINAL text asked for the opposite of what this checks below - "every
# job but `review-required` must carry a job-level `if: github.event_name == 'pull_request'`".
# That invariant is not merely unchecked, it is now the FIXED defect: a job-level `if`
# evaluating false produces a completed check-run with conclusion `skipped`
# under the job's own name, and three of those names are branch-protection required contexts -
# a PR could stay BLOCKED forever after an otherwise-clean approval. The fix
# removed every job-level `if` in this file and moved the condition down to each job's
# individual steps instead; see this file's target - pr-gates.yml's own header, the section on
# the job-level `if` defect - for the full account. What this gate checks in AC-2's place is
# the NEW invariant that fix depends on: no job in this file may carry a JOB-level `if:` at all, ever again - the exact
# mechanism that produced the `skipped` check-runs, regardless of which event or which job it
# would guard. scripts/tests/pr-gates-review-skip.tests.ps1 already asserts
# this as a regression test with its own mutation-proof case; this gate re-asserts the identical
# invariant as part of the general, standing "form of this file" contract,
# with its own independent mutation-proof below (AC-4) - not a dependency on that file, so
# either one alone still catches a regression if the other is ever weakened or deleted.
#
# Parsing approach - text/regex against known indentation, not a general YAML library: same
# reasoning scripts/gate-removal-notice-check.ps1's Get-PrGatesJobs and
# scripts/tests/pr-gates-review-skip.tests.ps1's Get-JobLevelIfViolations already use on this
# exact file - the two-space job-name indent under `jobs:`, and the four-space indent for a
# job's own top-level keys before its `steps:` line, are THIS FILE's own convention throughout,
# not a general YAML assumption a real parser would have to honor for arbitrary indentation.
#
# Path-to-guard note, RESOLVED: this script used to hard-code
# ".github/workflows/pr-gates.yml" as the one file it guards, so a brand-new workflow file (or
# the already-existing pr-gates-review.yml) had zero guards
# connected to it. A review found this gap live: pr-gates-review.yml
# violated AC-3 for months with nothing catching it, because this script never
# looked at that file at all. Fixed by discovery instead of a literal name: with no explicit
# -Path, Get-GatesLaneWorkflowFiles below globs every ".github/workflows/*.yml" file in this
# repository and keeps the ones that declare at least one job with `runs-on: [gates]` - the same
# shared-lane membership test that label was introduced for in the first place.
# A brand-new workflow file joining that lane is picked up automatically, with no edit to this
# script - a path-class guard (a fixture with a new violating file in scope must go red
# without this script needing to learn its name).
#
# AC-3 applicability: a `gates`-lane workflow (the former
# rfg-review-required-publish.yml, since removed, was the example) that only ever triggers on
# `schedule` and `workflow_dispatch`, and whose own header documents a deliberate `cancel-in-progress: false` -
# two runs of different event types queue instead of one cancelling the other's in-flight
# `pending` write. AC-3's whole rationale (see the block above) is a
# cancellation race between two events sharing one group; with cancellation impossible, there is
# nothing left for `github.event_name` to disambiguate. Test-ConcurrencyAc3NotApplicable below
# encodes this as a structural rule - "cancel-in-progress: false" is present and explicit - not a
# hard-coded exception for this one filename, so it generalizes to any future `gates`-lane
# workflow that makes the same deliberate choice for the same reason. A file with no
# `cancel-in-progress` line at all (GitHub's own default, `false`) is deliberately NOT exempted
# by this rule - only an EXPLICIT `false` is; see that function's own comment for why.
#
# -Path stays as the single-file override this script always had - scripts/tests/pr-gates-
# invariants-check.tests.ps1's fixtures/mutants still pass exactly one synthetic file through it
# and expect exactly that file's violations back, nothing more.
#
# Not listed in scripts/pester-gates.json: this script never shells out to `gh` and never used
# the fake-gh PATH shim gate-canon.md Rule 1 item 2 exists to displace (same reasoning
# pr-gates-review-skip.tests.ps1's own header gives for the identical omission) - there is
# nothing here to migrate off of.
#
# Exit codes, same convention as every other gate script in this repo (skill dev-process
# 1.4 - a run that cannot determine the answer is a failure, not a silent pass): 0 - no
# violation of any invariant in any in-scope file; 1 - at least one violation found in at least
# one file (listed on stdout, one file's findings at a time); 2 - usage/parse/discovery error
# (a named file missing, a file's shape not even resembling a `jobs:`-bearing workflow, or - with
# no explicit -Path - no `.github/workflows/*.yml` file with a `runs-on: [gates]` job found at
# all, which would mean the discovery itself is broken, not that the lane is empty).
#
# Usage:
#   .\scripts\pr-gates-invariants-check.ps1                     # discovers and checks every
#                                                                 # gates-lane workflow file in
#                                                                 # this repo
#   .\scripts\pr-gates-invariants-check.ps1 -Path <file>         # checks exactly one arbitrary
#                                                                 # file - the seam scripts/tests/
#                                                                 # pr-gates-invariants-check.
#                                                                 # tests.ps1 uses for its
#                                                                 # fixtures/mutants

[CmdletBinding()]
param(
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot),
    # Deliberately no default value: $PSBoundParameters.ContainsKey('Path') below is how the
    # entry point tells "explicit single-file mode" (a fixture/mutant from the test file, or a
    # caller who wants exactly one file) apart from "discover every gates-lane file" (every other
    # caller, including a bare run of this script with no arguments at all).
    [string]$Path
)

$ErrorActionPreference = "Stop"

# Returns one entry per job under the file's top-level `jobs:` key: { Name, Body }, where Body
# is everything between this job's own two-space-indented header and the next one (or EOF).
function Get-JobBlocks([string]$YamlText) {
    $jobsIdx = $YamlText.IndexOf("`njobs:")
    if ($jobsIdx -lt 0) { throw "no top-level 'jobs:' key found - not a pr-gates.yml-shaped file" }
    $jobsBlock = $YamlText.Substring($jobsIdx)

    $headers = [regex]::Matches($jobsBlock, '(?m)^  ([a-zA-Z0-9_-]+):\s*$')
    if ($headers.Count -eq 0) { throw "no two-space-indented job headers found under 'jobs:'" }

    $blocks = [System.Collections.Generic.List[pscustomobject]]::new()
    for ($i = 0; $i -lt $headers.Count; $i++) {
        $name = $headers[$i].Groups[1].Value
        $start = $headers[$i].Index + $headers[$i].Length
        $end = if ($i + 1 -lt $headers.Count) { $headers[$i + 1].Index } else { $jobsBlock.Length }
        $blocks.Add([pscustomobject]@{ Name = $name; Body = $jobsBlock.Substring($start, $end - $start) })
    }
    return @($blocks)
}

# Job-level properties (runs-on, a job-level if) sit before that job's own `steps:` line - cut
# there so a step-level `if:`/other step property (always indented deeper, under a `- name:`
# list item) is never mistaken for a job-level one. Same cut point
# pr-gates-review-skip.tests.ps1's own Get-JobLevelIfViolations uses.
function Get-JobLevelBody([string]$Body) {
    $stepsIdx = $Body.IndexOf("`n    steps:")
    if ($stepsIdx -ge 0) { return $Body.Substring(0, $stepsIdx) }
    return $Body
}

# AC-1: every job's `runs-on` must be exactly `[gates]`, or the public-CI
# switch (lib/hosted-runners.ps1) whose fallback is `'gates'`. Returns one
# [pscustomobject]@{Job; Found} entry per job that fails this - Found is $null when the job has
# no `runs-on:` line at all (still a violation: an absent runs-on is not "gates" either).
function Get-RunsOnViolations([string]$YamlText) {
    $violations = [System.Collections.Generic.List[pscustomobject]]::new()
    foreach ($block in (Get-JobBlocks $YamlText)) {
        $jobLevel = Get-JobLevelBody $block.Body
        $m = [regex]::Match($jobLevel, '(?m)^    runs-on:\s*(.+?)\s*$')
        $found = if ($m.Success) { $m.Groups[1].Value } else { $null }
        if ($null -eq $found -or (ConvertTo-SelfHostedRunsOn $found) -ne '[gates]') {
            $violations.Add([pscustomobject]@{ Job = $block.Name; Found = $found })
        }
    }
    return @($violations)
}

# Required contexts: the names scripts/required-checks-manifest.json marks
# `required: true`. Returns $null when the manifest is absent or unreadable - the caller then
# grants no AC-2 exemption at all (unknown is treated as "every name may be required").
function Get-ManifestRequiredContextNames([string]$ManifestPath) {
    if (-not $ManifestPath -or -not (Test-Path -LiteralPath $ManifestPath -PathType Leaf)) { return $null }
    try { $manifest = Get-Content -LiteralPath $ManifestPath -Raw -Encoding UTF8 | ConvertFrom-Json }
    catch { return $null }
    return @($manifest.PSObject.Properties | Where-Object { $_.Value -is [pscustomobject] -and $_.Value.required -eq $true } | ForEach-Object Name)
}

# Revised AC-2 (superseding the original ask - see header comment above):
# no job may carry a JOB-level `if:`. Returns the list of offending job names.
#
# One narrow exemption: a job-level `if:` that is false skips the job WITHOUT taking a
# runner, which is the only way a workflow can ignore most events of a busy trigger (expedite.yml
# fires on every label change) without queueing a no-op job on the shared `gates` lane. The
# defect's harm is a `skipped` check-run under a REQUIRED context's name, which branch protection reads as
# passed. So a job is exempt only when BOTH hold:
#   1. its job-level section carries an explicit `# job-level-if-ok: <reason>` comment line - an
#      `if:` added by accident or copied from elsewhere stays a violation;
#   2. neither its job id nor its job-level `name:` is a required context in
#      scripts/required-checks-manifest.json - the marker never excuses a required name, and an
#      unreadable manifest ($RequiredNames = $null) excuses nothing.
function Get-JobLevelIfViolations([string]$YamlText, [object]$RequiredNames = $null) {
    $violations = [System.Collections.Generic.List[string]]::new()
    foreach ($block in (Get-JobBlocks $YamlText)) {
        $jobLevel = Get-JobLevelBody $block.Body
        if ($jobLevel -match '(?m)^    if:\s') {
            $nameMatch = [regex]::Match($jobLevel, '(?m)^    name:\s*(.+?)\s*$')
            $checkNames = @($block.Name) + @(if ($nameMatch.Success) { $nameMatch.Groups[1].Value.Trim('"', "'") })
            $marked = $jobLevel -match '(?m)^    # job-level-if-ok:\s*\S'
            $notRequired = ($null -ne $RequiredNames) -and -not @($checkNames | Where-Object { @($RequiredNames) -contains $_ }).Count
            if (-not ($marked -and $notRequired)) {
                $violations.Add($block.Name)
            }
        }
    }
    return @($violations)
}

# Matches the top-level 'concurrency:' key (column 0) and every line indented under it, stopping
# at the next column-0 line (the next top-level key, e.g. 'permissions:') or EOF - this does not
# hardcode what that next key is named, only that it starts at column 0. Returns $null when the
# file has no top-level 'concurrency:' key at all.
function Get-ConcurrencyBody([string]$YamlText) {
    $m = [regex]::Match($YamlText, '(?m)^concurrency:\r?\n((?:[ \t].*\r?\n?)*)')
    if (-not $m.Success) { return $null }
    return $m.Groups[1].Value
}

# AC-3: the top-level `concurrency.group` value must contain `github.event_name`.
# Returns $true (a violation) when the top-level `concurrency:` key, or its nested `group:`
# line, is missing, OR when `group:` is present but does not mention `github.event_name`.
function Test-ConcurrencyGroupViolation([string]$YamlText) {
    $body = Get-ConcurrencyBody $YamlText
    if ($null -eq $body) { return $true }
    $groupMatch = [regex]::Match($body, '(?m)^\s*group:\s*(.+?)\s*$')
    if (-not $groupMatch.Success) { return $true }
    return ($groupMatch.Groups[1].Value -notmatch [regex]::Escape('github.event_name'))
}

# AC-3 applicability (see this file's own header, "AC-3 applicability" section, for
# the full reasoning): AC-3 exists to stop two DIFFERENT triggering events from sharing one
# `concurrency.group` and cancelling each other's in-flight run. That can only happen when
# `cancel-in-progress: true` - a file that explicitly opts OUT of cancellation
# (`cancel-in-progress: false`) has already removed the entire failure mode, so
# `github.event_name` in its group would be defensive decoration, not a fix for anything real.
# Returns $true when AC-3 does NOT apply - i.e. the file has a `group:` line (so there is a
# concurrency group to reason about at all) AND explicitly declares `cancel-in-progress: false`
# on it. Both are required: a MISSING `cancel-in-progress` line (which defaults to GitHub's own
# `false`) does NOT count, only an explicit one - an omission is not evidence anyone made this
# call on purpose, so it stays covered by AC-3 the same as before this exemption (see scripts/tests/
# pr-gates-invariants-check.tests.ps1's "deleting the whole concurrency: key is caught" case,
# which this rule must not silently exempt). And a `cancel-in-progress: false` next to a
# GENUINELY MISSING `group:` line is not "opted out of the race, on purpose" either - it is a
# different, unrelated defect (no group to guard at all) that this exemption must not paper over.
function Test-ConcurrencyAc3NotApplicable([string]$YamlText) {
    $body = Get-ConcurrencyBody $YamlText
    if ($null -eq $body) { return $false }
    if ($body -notmatch '(?m)^\s*group:\s*\S') { return $false }
    return [bool]($body -match '(?m)^\s*cancel-in-progress:\s*false\s*$')
}

# AC-5: two `pull_request` runs created on the same head in the same second can
# be admitted to a cancel-in-progress group in either order, so the NEWER one (the check suite
# branch protection reads) was cancelled in a live run and blocked the PR. Applies to a file that
# triggers on `pull_request` and runs a job named as a required context (an unreadable
# manifest counts every job as required). Returns $true (a violation) unless the top-level
# `concurrency.group` contains `github.event.pull_request.head.sha`, `cancel-in-progress:
# false` is explicit AND `queue: max` is set: same-head runs then queue, and a run for another
# head is in its own group. Without `queue: max` GitHub keeps one pending run per group and
# cancels it when the next arrives, so a same-second pair landing behind a running run of the
# head still loses one member, possibly the newer suite.
function Test-SameHeadCancelViolation([string]$YamlText, [object]$RequiredNames = $null) {
    $on = [regex]::Match($YamlText, '(?m)^on:(.*)\r?\n((?:[ \t].*\r?\n?)*)')
    if (-not $on.Success) { return $false }
    $onPullRequest = ($on.Groups[1].Value -match '\bpull_request\b(?!_)') -or ($on.Groups[2].Value -match '(?m)^  pull_request:')
    if (-not $onPullRequest) { return $false }
    $jobNames = @(Get-JobBlocks $YamlText | ForEach-Object Name)
    $runsRequired = ($null -eq $RequiredNames) -or @($jobNames | Where-Object { @($RequiredNames) -contains $_ }).Count
    if (-not $runsRequired) { return $false }
    $body = Get-ConcurrencyBody $YamlText
    if ($null -eq $body) { return $true }
    $groupMatch = [regex]::Match($body, '(?m)^\s*group:\s*(.+?)\s*$')
    if (-not $groupMatch.Success) { return $true }
    if ($groupMatch.Groups[1].Value -notmatch [regex]::Escape('github.event.pull_request.head.sha')) { return $true }
    if ($body -notmatch '(?m)^\s*queue:\s*max\s*$') { return $true }
    return -not ($body -match '(?m)^\s*cancel-in-progress:\s*false\s*$')
}

# With no explicit -Path, this is how the entry point below finds every file this
# script guards, instead of the single hard-coded ".github/workflows/pr-gates.yml" it used before.
# "Gates lane" membership is the same test the label was introduced for: any
# job anywhere in the file declares `runs-on: [gates]`. A file where every job is wrongly on a
# different runner (the exact AC-1 violation this script exists to catch) would therefore never
# even be discovered - acceptable: AC-1 is a property of jobs that claim the `gates` label, and a
# job not on `[gates]` yet is arguably not this script's file to guard at all; anything currently
# on the lane already declares the literal string this scan matches on, everywhere in this repo.
# Verify.yml is the one file that is on the verify lane BY DESIGN - its `verify` job
# picks `verify`/`expedite`/`gates` by expression and its concurrency group is per PR. Its
# helper job `reuse` is on `[gates]`, which would otherwise pull the whole file in
# and flag the `verify` job under AC-1/AC-3. The lane rules do not apply to it; named explicitly so
# a new file cannot slip out of discovery by accident.
$script:VerifyLaneWorkflowFiles = @('verify.yml')

. "$PSScriptRoot/lib/hosted-runners.ps1"

function Get-GatesLaneWorkflowFiles([string]$WorkflowsDir) {
    if (-not (Test-Path -LiteralPath $WorkflowsDir -PathType Container)) {
        throw "workflows directory not found: $WorkflowsDir"
    }
    $candidates = Get-ChildItem -LiteralPath $WorkflowsDir -Filter "*.yml" -File | Sort-Object -Property Name
    $inScope = [System.Collections.Generic.List[string]]::new()
    foreach ($candidate in $candidates) {
        if ($script:VerifyLaneWorkflowFiles -contains $candidate.Name) { continue }
        $text = Get-Content -LiteralPath $candidate.FullName -Raw -Encoding UTF8
        $onGates = [regex]::Matches($text, '(?m)^    runs-on:\s*(.+?)\s*$') | Where-Object { (ConvertTo-SelfHostedRunsOn $_.Groups[1].Value) -eq '[gates]' }
        if ($onGates) {
            $inScope.Add($candidate.FullName)
        }
    }
    if ($inScope.Count -eq 0) {
        throw "no '*.yml' file under $WorkflowsDir declares a job with 'runs-on: [gates]' - discovery itself looks broken, not that the lane is empty"
    }
    return @($inScope)
}

# --- Entry point -------------------------------------------------------------------------------

Write-Host "== gates-lane workflow invariants check ==" -ForegroundColor Cyan

try {
    $targetPaths = if ($PSBoundParameters.ContainsKey('Path')) {
        @($Path)
    }
    else {
        Get-GatesLaneWorkflowFiles -WorkflowsDir (Join-Path $RepoRoot ".github/workflows")
    }
}
catch {
    Write-Host "pr-gates-invariants-check: DISCOVERY ERROR: $($_.Exception.Message)" -ForegroundColor Red
    exit 2
}

$hasViolation = $false
$requiredNames = Get-ManifestRequiredContextNames (Join-Path $RepoRoot "scripts/required-checks-manifest.json")

foreach ($targetPath in $targetPaths) {
    if (-not (Test-Path -LiteralPath $targetPath -PathType Leaf)) {
        Write-Host "pr-gates-invariants-check: FILE NOT FOUND: $targetPath" -ForegroundColor Red
        exit 2
    }
    $yamlText = Get-Content -LiteralPath $targetPath -Raw -Encoding UTF8

    try {
        $runsOnViolations = Get-RunsOnViolations $yamlText
        $jobLevelIfViolations = Get-JobLevelIfViolations $yamlText $requiredNames
        $ac3Applicable = -not (Test-ConcurrencyAc3NotApplicable $yamlText)
        $concurrencyViolation = $ac3Applicable -and (Test-ConcurrencyGroupViolation $yamlText)
        $sameHeadCancelViolation = Test-SameHeadCancelViolation $yamlText $requiredNames
    }
    catch {
        Write-Host "pr-gates-invariants-check: PARSE ERROR ($targetPath): $($_.Exception.Message)" -ForegroundColor Red
        exit 2
    }

    $fileHasViolation = $false

    if ($runsOnViolations.Count -gt 0) {
        $fileHasViolation = $true
        Write-Host "AC-1 violated in ${targetPath} - job(s) not on 'runs-on: [gates]':" -ForegroundColor Red
        foreach ($v in $runsOnViolations) {
            $shown = if ($null -eq $v.Found) { "<missing>" } else { $v.Found }
            Write-Host ("  {0}: runs-on = {1}" -f $v.Job, $shown) -ForegroundColor Red
        }
    }

    if ($jobLevelIfViolations.Count -gt 0) {
        $fileHasViolation = $true
        Write-Host "AC-2 (revised) violated in ${targetPath} - job(s) carrying a job-level 'if:':" -ForegroundColor Red
        foreach ($name in $jobLevelIfViolations) {
            Write-Host ("  {0}" -f $name) -ForegroundColor Red
        }
    }

    if ($concurrencyViolation) {
        $fileHasViolation = $true
        Write-Host "AC-3 violated in ${targetPath} - top-level 'concurrency.group' is missing or does not contain 'github.event_name'" -ForegroundColor Red
    }
    elseif (-not $ac3Applicable) {
        Write-Host "AC-3 not applicable to ${targetPath} - 'cancel-in-progress: false' means no run of this file can cancel another, so there is no cross-event race for 'github.event_name' to disambiguate" -ForegroundColor Yellow
    }

    if ($sameHeadCancelViolation) {
        $fileHasViolation = $true
        Write-Host "AC-5 violated in ${targetPath} - required contexts run on 'pull_request', but 'concurrency' lets two runs of the same head cancel each other: the group must contain 'github.event.pull_request.head.sha', and 'cancel-in-progress: false' and 'queue: max' must be explicit" -ForegroundColor Red
    }

    if ($fileHasViolation) {
        $hasViolation = $true
    }
    else {
        Write-Host ("pr-gates-invariants-check: OK - {0}" -f $targetPath) -ForegroundColor Green
    }
}

if ($hasViolation) {
    Write-Host "pr-gates-invariants-check: FAILED" -ForegroundColor Red
    exit 1
}

exit 0
