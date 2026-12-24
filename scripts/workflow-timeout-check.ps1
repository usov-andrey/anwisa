#Requires -Version 7
# Gate: workflow-timeout-check.ps1.
#
# THE DEFECT CLASS. A GitHub Actions job with no `timeout-minutes` inherits the platform's own
# default of roughly six hours for a job with none set. `.github/workflows/verify.yml`'s `verify`
# job carried no limit at all: a stuck run held the repository's single `verify` slot (one
# self-hosted runner) for up to that default, and because `verify` is a required
# status check, every other PR is blocked behind it for that whole window - not just the PR whose
# run got stuck. The same gap existed in `pr-gates.yml` (seven jobs sharing the separate
# `gates` runner) and in a weekly workflow sharing `verify.yml`'s own
# runner. `verify-main.yml` already carries `timeout-minutes: 30` and is not a
# violation this gate has ever had to flag.
#
# WHAT THIS CHECKS. Every top-level job (two-space indent under `jobs:`) in
# every `.github/workflows/*.yml` or `*.yaml` file in this repository declares `timeout-minutes:`
# at the JOB level - a four-space-indent line that is a direct sibling of that job's own
# `runs-on:`, not a key nested inside one of its steps. A step-level `timeout-minutes` only
# bounds that one step; it does not bound the job's total wall time if some OTHER step in the
# same job hangs, and the job level is the one a reviewer named as "the only level
# that actually works" for a job carrying `continue-on-error: true` on a step (see
# verify-main.yml's own header comment for that finding) - so this gate looks for the job-level
# line specifically, never "a timeout-minutes somewhere in the job's text", which would pass a
# job whose only limit a step's own `continue-on-error` can defeat.
#
# Two shapes are exempt from the job-level `timeout-minutes` requirement, not treated as
# findings (notes N3): a job whose body is a reusable-workflow call (a job-level
# `uses:` line) - GitHub itself refuses `timeout-minutes` on that shape, so requiring it here
# would demand something no author can supply - and `timeout-minutes: ${{ ... }}`, a value
# resolved from a variable/expression rather than a literal integer, still counted as present.
#
# A job-level `continue-on-error` that is `true` - literal, or an expression (`${{ ... }}`) - is
# ALWAYS a finding (notes N2 and B-2), independent of whether `timeout-minutes` is
# also present: it is what actually defeats a job-level timeout for gating purposes - the job is
# still cancelled at the limit, but a job that fails by hitting it no longer fails the workflow
# run, which is precisely the class of "green check on a run that never finished" this gate
# exists to prevent. `continue-on-error` is a boolean-schema field resolved by GitHub's YAML 1.2
# core schema (`actions/runner`'s own `YamlObjectReader`/`BooleanDefinition`), which matches only
# the six literal spellings `true`/`True`/`TRUE`/`false`/`False`/`FALSE`; a quoted `"true"` or
# `'true'` is a STRING token, not a boolean one, and GitHub rejects the whole workflow file with
# "Unexpected value" before it ever runs - not the "GitHub accepts both" this comment used to
# claim (measured against GitHub's own `@actions/workflow-parser`). This gate still flags the quoted
# spellings below, which costs nothing: a file shaped that way cannot run either way. A STEP-level
# `continue-on-error` is not this shape and is not flagged: the job-level `timeout-minutes` still
# cancels the whole job outright when a lone hung step blows the budget, whatever that one step's
# own flag says (verified, not assumed - see the fixture `step-level-only.yml` in the Pester file
# next to this script).
#
# `${{ ... }}` is treated as OPPOSITE things on these two keys, deliberately (stated
# explicitly here so a reviewer does not read one of them as a mistake): on
# `timeout-minutes` an unevaluatable expression counts as DECLARED, because whatever it resolves
# to, some limit was intended and this gate has nothing better to demand than a literal number.
# On `continue-on-error` an unevaluatable expression counts as a FINDING, because this gate cannot
# tell whether it resolves to `true` - the one value that actually masks a failed job - and this
# gate's whole contract (see EXIT CODES below) is to refuse to bless what it cannot fully account
# for rather than assume the friendlier reading. The two keys are not the same question: one asks
# "is a limit set", the other asks "could a limit's own failure be silenced".
#
# WHY REGEX, NOT A YAML PARSER. Same choice scripts/gate-removal-notice-check.ps1 already made
# for this exact directory (its own `Get-PrGatesJobs` function, which this gate's job-header
# pattern mirrors): every workflow file here uses a fixed two-space indent per nesting level, so
# a job header is unambiguously "a line that is exactly two spaces, an identifier, a colon, and
# nothing else but an optional trailing comment" and a job-level key is unambiguously the same
# shape at four spaces. A full YAML parser buys nothing this repository's own convention does
# not already give for free, and would be new tooling for a structural check three other gate
# scripts in this directory already do without one. Known blind spot of this choice: a job
# written in JSON flow style on a single line (`job-name: {runs-on: ..., steps: [...]}`), or any
# other job-key-indent line this gate's header pattern cannot recognize, carries no line matching
# the header pattern - invisible to it and to the old runs-on/uses cross-check alike (for
# the flow-style shape specifically, verified silent - `OK` and exit 0 on the previous head. A YAML
# anchor on the header itself is a DIFFERENT unrecognized shape: on the previous head it exited 1, a
# misattributed FAILURE naming the job that actually had a limit (inherited via `<<: *base`), never
# a silent `OK`/exit 0 (measured, N-1); it is still closed by the same cross-check). Closing THAT
# does not need a YAML parser - it needs only to refuse to bless a `jobs:` section it could not
# fully account for, which is what the JOB-KEY-LINE CROSS-CHECK below does.
#
# INTEGRITY CROSS-CHECK. A job header can go missing from the
# regex above without `$jobsScanned` ever reflecting it - a quoted job key (`"my-job":`) is valid
# YAML this gate's header pattern does not recognize, and unlike a genuinely job-less file this
# does not throw the "declares no job" error, because OTHER jobs in the same file are still
# found. The fix: count job headers against an independent line class every real job also has -
# its own `runs-on:` or `uses:` line - and treat any mismatch as "the parser lost a job", exit 2,
# never a silent pass on a job this gate quietly never looked at.
#
# JOB-KEY-LINE CROSS-CHECK (B-1). The runs-on/uses cross-check above can
# itself be fooled: a job header the regex cannot recognize (YAML anchor, flow style, ...) drops
# that job's OWN runs-on/uses line out of any block, but the raw count of runs-on/uses lines in
# the whole `jobs:` section can still coincidentally equal the header count - measured on a
# fixture with a merge-key job (`<<: *base`) riding on an anchored sibling job whose header the
# regex misses: the anchored job's header disappears from `$headers`, its `runs-on:` line still
# counts toward `$runsOnOrUses`, and the merge-key job (no `runs-on:`/`uses:` of its own) supplies
# no compensating line - the two counts land equal by coincidence, and the old cross-check alone
# reports a clean parse it should not trust. The independent signal that is NOT fooled by this:
# every non-comment, non-blank line at job-key indent (two spaces) must be a line the header
# pattern recognized - a raw structural count that does not depend on what a job's BODY happens
# to contain. A mismatch here means the header regex lost or misjudged a line at job-key indent,
# for any reason, and the gate fails closed rather than trust a job list built on a coincidence.
#
# EXIT CODES, the convention every gate script here states in its own header (skill dev-process
# 1.4 - a run that cannot determine the answer is a failure, not a silent pass):
#   0 - every job in every scanned workflow file declares a job-level `timeout-minutes` (or is
#       exempt as a reusable-workflow call) and none carries a job-level `continue-on-error` that
#       is `true` (literal, quoted, or an unevaluatable `${{ ... }}` expression - see above).
#   1 - at least one job fails one of those two conditions (a gate finding, named
#       `<file>: job '<name>'`).
#   2 - usage/config error: no `.github/workflows/*.yml`/`*.yaml` file was found, a named file
#       does not exist, a scanned file has no `jobs:` section, a `jobs:` section declares no job,
#       the job-header count disagrees with the independent `runs-on`/`uses` count for a file, or
#       the job-header count disagrees with the raw count of lines at job-key indent (the two
#       cross-checks above - either means the parser silently lost, invented, or misjudged a
#       job). A workflow directory with nothing to check is not evidence of a clean one.
#
# Usage (default scans the real project's `.github/workflows`; -Path exists for
# scripts/tests/workflow-timeout-check.tests.ps1's own fixtures, same override-for-tests pattern
# every other gate script here uses; -WorkflowsDir is the same override for the discovery step
# itself, so a test can prove `.yaml` files are picked up without touching the real directory):
#   .\scripts\workflow-timeout-check.ps1
#   .\scripts\workflow-timeout-check.ps1 -Path .github/workflows/verify.yml,.github/workflows/pr-gates.yml

[CmdletBinding()]
param(
    # Explicit file list, for scripts/tests fixtures. Left empty for the real run, which
    # discovers every *.yml/*.yaml directly under -WorkflowsDir itself (see below).
    [string[]]$Path,

    # Override for the discovery directory, for scripts/tests/workflow-timeout-check.tests.ps1's
    # own fixtures (proving the *.yaml widening without touching the real .github/workflows).
    # Left empty for the real run, which resolves the real project's own directory.
    [string]$WorkflowsDir
)

$ErrorActionPreference = "Stop"

# Splits the text of one workflow file into its top-level jobs. Each job's `Body` runs from its
# own two-space-indent header line up to (but not including) the next job's header, or to the end
# of the `jobs:` section for the last job in the file.
function Get-JobBlocks {
    param([string]$Text, [string]$FileLabel)

    # Trailing comment allowed after the colon (B-2): `jobs:  # note` is
    # ordinary valid YAML GitHub accepts, and the previous `\s*$` anchor made this whole file
    # invisible to the gate (exit 2, "no top-level 'jobs:' section found") - the same shape the
    # job-header pattern below was already fixed for one indent level down,
    # just never carried up to this line. `\r?` before the anchor for the same CRLF reason as
    # that fix.
    $jobsMatch = [regex]::Match($Text, '(?m)^jobs:[ \t]*(#.*)?\r?$')
    if (-not $jobsMatch.Success) {
        throw "${FileLabel}: no top-level 'jobs:' section found"
    }

    $jobsBlock = $Text.Substring($jobsMatch.Index + $jobsMatch.Length)

    # Bound the jobs: section at the next top-level key (B-1), not at end
    # of file. A column-0 line that starts with a non-blank, non-'#' character - `permissions:`,
    # `concurrency:`, `env:`, `on:`, or any other key GitHub allows as a sibling of `jobs:` at the
    # workflow's own top level - ends the jobs: section; YAML mappings are unordered, so a file
    # with `jobs:` in the middle is exactly as legal as one with it last, and GitHub reads both the
    # same way. Without this bound, `$jobsBlock` ran to end of file, so a legal top-level key
    # placed after `jobs:` had its own two-space children counted as job-key lines by the
    # JOB-KEY-LINE CROSS-CHECK below, which then rejected an ordinary file as unparseable - a real
    # regression, not a hardening. A block scalar (`run: |`) can never contain a column-0 line -
    # YAML requires its content indented past the parent key - so this bound cannot land in the
    # middle of a step's script.
    $sectionEnd = [regex]::Match($jobsBlock, '(?m)^[^\s#]')
    if ($sectionEnd.Success) {
        $jobsBlock = $jobsBlock.Substring(0, $sectionEnd.Index)
    }

    # Trailing comment allowed after the colon: `  bad-job: # note` is
    # ordinary valid YAML GitHub accepts, and the previous `\s*$` anchor made that job invisible
    # to this gate - not a finding, not even counted, with nothing downstream noticing.
    # `\r?` before the anchor (not folded into `\s`) is deliberate: this repository's own
    # workflow files are CRLF (`.github/workflows/pr-gates.yml` among them), and `[ \t]*` alone
    # does not consume a trailing `\r` the way the previous `\s*$` did - missed on the first
    # version of this fix, caught by the "the real repository" Context below going from a green
    # 10-job scan to "declares no job" the moment CRLF hit this pattern.
    $headers = [regex]::Matches($jobsBlock, '(?m)^  ([a-zA-Z0-9_-]+):[ \t]*(#.*)?\r?$')
    if ($headers.Count -eq 0) {
        throw "${FileLabel}: 'jobs:' section declares no job (no line matching a two-space-indent 'name:')"
    }

    # Cross-check: every real job has exactly one job-level
    # `runs-on:` or `uses:` line at four-space indent. If that count disagrees with the header
    # count above, the header regex missed a job (e.g. a quoted job key) or something else is
    # off - either way this gate cannot trust its own job list, so it fails closed rather than
    # silently scanning a partial set.
    $runsOnOrUses = [regex]::Matches($jobsBlock, '(?m)^ {4}(?:runs-on|uses):')
    if ($runsOnOrUses.Count -ne $headers.Count) {
        throw ("${FileLabel}: found {0} job header(s) but {1} job-level 'runs-on:'/'uses:' line(s) - " +
            "the job list cannot be trusted (a job header this gate cannot recognize, such as a " +
            "quoted key, is the known cause)") -f $headers.Count, $runsOnOrUses.Count
    }

    # Job-key-line cross-check (B-1, tightened round 3, B-1): every line at
    # job-key indent (two spaces) that is not blank and not a comment must be a line the header
    # pattern above recognized. "Blank" is a YAML-blank line - one containing only whitespace - at
    # ANY length, not just a line with fewer than two leading spaces: a line of exactly two spaces
    # and nothing else is blank in YAML's own sense whether it sits between two jobs or inside a
    # `run: |` block scalar (YAML ignores indentation on a fully-whitespace line), and the previous
    # regex only rejected a THIRD character of space or `#` - a two-space blank line has no third
    # character at all, so it was counted as a job-key line and crashed this check on an ordinary
    # file (round-3 regression, fixed by requiring a non-whitespace, non-'#' character immediately
    # after the two-space indent). This is the signal the runs-on/uses cross-check above cannot
    # supply on its own - see the header comment "JOB-KEY-LINE CROSS-CHECK" for the fixture where
    # the two counts coincidentally agree even though a job header was lost. A mismatch here means
    # a line at job-key indent has a shape this gate cannot account for - flow style, a YAML
    # anchor, or anything else - so it fails closed rather than silently omit that job from every
    # check below.
    $allJobKeyLines = [regex]::Matches($jobsBlock, '(?m)^  (?!#)\S.*$')
    if ($allJobKeyLines.Count -ne $headers.Count) {
        throw ("${FileLabel}: found {0} line(s) at job-key indent but only {1} recognized job " +
            "header(s) - unparseable job shape (e.g. flow style or an anchor on the header " +
            "line); the job list cannot be trusted") -f $allJobKeyLines.Count, $headers.Count
    }

    $blocks = [System.Collections.Generic.List[pscustomobject]]::new()
    for ($i = 0; $i -lt $headers.Count; $i++) {
        $start = $headers[$i].Index
        $end = if ($i + 1 -lt $headers.Count) { $headers[$i + 1].Index } else { $jobsBlock.Length }
        $blocks.Add([pscustomobject]@{
                Name = $headers[$i].Groups[1].Value
                Body = $jobsBlock.Substring($start, $end - $start)
            })
    }
    return $blocks
}

try {
    $files = if ($Path -and $Path.Count -gt 0) {
        @($Path)
    }
    else {
        # -WorkflowsDir override for scripts/tests fixtures; the real run always resolves the
        # real project's own directory, same "caller cannot override the real target, only tests
        # can" split every -Path fixture in this file already relies on.
        $workflowsDir = if ($WorkflowsDir) { $WorkflowsDir } else {
            $repoRoot = Split-Path -Parent $PSScriptRoot
            Join-Path $repoRoot ".github/workflows"
        }
        if (-not (Test-Path -LiteralPath $workflowsDir -PathType Container)) {
            throw "no .github/workflows directory found at $workflowsDir"
        }
        # *.yml AND *.yaml: GitHub Actions reads both extensions from this
        # directory. The previous `-Filter "*.yml"` made a `*.yaml` file invisible to this gate -
        # not a finding, not even scanned - while GitHub would run it with no limit at all.
        @(Get-ChildItem -LiteralPath $workflowsDir -File |
            Where-Object { $_.Extension -in ".yml", ".yaml" } |
            Sort-Object Name | ForEach-Object { $_.FullName })
    }

    if ($files.Count -eq 0) {
        throw "no .github/workflows/*.yml or *.yaml file found to check"
    }

    $findings = [System.Collections.Generic.List[string]]::new()
    $jobsScanned = 0

    foreach ($file in $files) {
        if (-not (Test-Path -LiteralPath $file -PathType Leaf)) {
            throw "workflow file not found: $file"
        }
        $label = Split-Path -Leaf $file
        $text = Get-Content -LiteralPath $file -Raw -Encoding UTF8
        $blocks = Get-JobBlocks -Text $text -FileLabel $label
        foreach ($job in $blocks) {
            $jobsScanned++

            # Reusable-workflow call: a job-level `uses:` line means GitHub
            # itself refuses `timeout-minutes` on this job - it is governed by the CALLED
            # workflow's own limit, out of this gate's reach and not this job's to declare.
            # Exempt from the requirement below, not a finding.
            $isReusableWorkflowCall = $job.Body -match '(?m)^ {4}uses:\s*\S+'

            if (-not $isReusableWorkflowCall) {
                # A literal integer, or `${{ ... }}` resolved from a variable/expression - both
                # count as "declared", since a fixed literal is not the only legitimate way to set this.
                if ($job.Body -notmatch '(?m)^ {4}timeout-minutes:\s*(?:\d+|\$\{\{[^\r\n]*\}\})[ \t]*(#.*)?\r?$') {
                    $findings.Add("${label}: job '$($job.Name)' has no job-level timeout-minutes")
                }
            }

            # Job-level `continue-on-error` (N2, widened round 3, B-2): always a
            # finding when it is `true` - literal, quoted (`"true"`/`'true'`), or an expression
            # (`${{ ... }}`, which this gate cannot evaluate and therefore cannot clear - see the
            # header comment on why this is the opposite call from `timeout-minutes`'s own
            # expression exemption) - whether or not `timeout-minutes` is also present. It does
            # not stop the job-level timeout from cancelling the job, but it does stop that
            # cancellation from failing the workflow run - the exact "green check on a run that
            # never finished" shape this gate exists to prevent. `-match` is case-insensitive by
            # default, so `True`/`TRUE` are already covered without a separate branch. A
            # STEP-level `continue-on-error` is a different line (indented six or more spaces
            # under a step, never four) and is not matched here.
            if ($job.Body -match '(?m)^ {4}continue-on-error:\s*(?:''true''|"true"|true|\$\{\{[^\r\n]*\}\})[ \t]*(#.*)?\r?$') {
                $findings.Add("${label}: job '$($job.Name)' has a job-level continue-on-error that is (or may evaluate to) true, which can mask a timed-out job as a passing check")
            }
        }
    }

    Write-Host ("Scanned {0} job(s) across {1} workflow file(s)." -f $jobsScanned, $files.Count)

    if ($jobsScanned -eq 0) {
        throw "scanned $($files.Count) workflow file(s) but found zero jobs - cannot determine anything"
    }

    if ($findings.Count -eq 0) {
        Write-Host ("OK: every job declares a job-level timeout-minutes.") -ForegroundColor Green
        exit 0
    }

    Write-Host ""
    Write-Host "FAIL: job(s) with no job-level timeout-minutes:" -ForegroundColor Red
    foreach ($f in $findings) { Write-Host "  - $f" -ForegroundColor Red }
    exit 1
}
catch {
    Write-Host ""
    Write-Host "workflow-timeout-check.ps1 failed: $($_.Exception.Message)" -ForegroundColor Red
    exit 2
}
