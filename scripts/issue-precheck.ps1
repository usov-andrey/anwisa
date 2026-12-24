#Requires -Version 7
# One-call worker precondition check (candidate 1).
#
# THE PROBLEM THIS CLOSES. docs/roles/worker.md step 1 has always read: "Re-check `gh issue
# view N --json state,stateReason,labels` and any plausible covering PR before editing." That
# sentence describes zero branching by judgment - closed/covered means stop, open-and-uncovered
# means proceed - yet every worker session re-typed it as two-to-four separate raw `gh` calls
# (`gh issue view`, then a `gh pr list`/`gh search prs` guess at "any plausible covering PR").
# Identical reads like these carry no judgment - they are state reads - so repeating them by
# hand costs calls and invites drift between sessions. This
# script wraps both reads into one call, one table row, no judgment left for the caller to
# reimplement by hand each time.
#
# WHAT IT PRINTS, one line, plain text:
#   ISSUE #<n> state=<OPEN|CLOSED> stateReason=<...|-> labels=<a,b,c|-> coveringPR=<none|#<m> state=<OPEN|MERGED|CLOSED>[,...]>
# "Covering PR" candidates are found the same way a worker would by hand - every PR (any
# state) whose body text contains the issue number - via `gh search prs --repo <repo> <n>
# in:body`, GitHub's own body-text search rather than a second reimplementation of it. This is
# a FINDER, not a linker: it does not trust closing-keyword semantics (scripts/lib in
# linked-issue-check.ps1 already owns that, for the PR's own required check) - it is deliberately
# looser ("any plausible covering PR", worker.md's own wording), for a human/agent to read and
# judge, same as the raw calls it replaces.
#
# WHAT IT DOES NOT DO. It does not decide "release this claim" or "proceed" - that judgment
# stays in worker.md step 1, exactly where the criterion "no branching on
# judgment means it is a script" puts the line: the deterministic READ is code, the ONE
# remaining branch (release vs proceed) stays the caller's call.
#
# EXIT CODES: 0 - assembled and printed (even when the issue is closed or covered - this is a
# report, the caller decides). 2 - `gh` itself failed (missing tool, bad repo, network), or an
# -IssueNumbers argument did not parse as an integer - printed to stderr, never a silently
# incomplete read (dev-process skill 1.1: missing tool is a failure, not a skip). In BATCH mode,
# every requested issue still gets its own printed line even after a per-issue `gh` failure (see
# Invoke-IssuePrecheckBatch below), but the process exit code is still 2 if ANY issue in the
# batch errored - "some lines printed" is not "the read was complete" (review finding, head
# 3ad620ae: the batch form used to always exit 0, even when every issue failed).
#
# -IssueNumbers (the "broader consolidation across roles" the first version deferred):
# a dispatcher/PM session scanning several queue issues otherwise re-types this exact
# per-issue read as a hand-written `for n in <numbers>; do gh issue view $n ...; done` shell
# loop. Same read, same zero branching -
# only the issue count differs - so it takes the same one-call shape, just looped internally
# instead of by the caller. -IssueNumbers prints one precheck line per issue number given, in
# one script call instead of N hand-typed `gh issue view` calls.

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true, ParameterSetName = "Single")][int]$IssueNumber,
    # [string[]], not [int[]]: under `pwsh -File` (how Bash-tool agents and this repo's own
    # docs invoke this script - never `& ./issue-precheck.ps1` in-process), a comma-joined
    # CLI argument like `-IssueNumbers 983,1119` arrives as ONE string "983,1119", which
    # PowerShell's [int[]] binder silently accepts by treating the comma as a thousands
    # separator - producing the single wrong issue number 9831119 with exit 0 (review
    # finding, head 3ad620ae). ConvertTo-IssueNumberList below does the actual
    # comma-splitting and strict int parsing for this exact `-File` trap.
    [Parameter(Mandatory = $true, ParameterSetName = "Batch")][string[]]$IssueNumbers,
    [string]$Repo,
    [string]$GhPath,
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot)
)

$ErrorActionPreference = "Stop"

. "$PSScriptRoot\lib\gh-encoding.ps1"
. "$PSScriptRoot\lib\gh.ps1"

# Wrapped as a callable function (same shape as every sibling check script) so
# scripts/tests/issue-precheck.tests.ps1 can dot-source this file, mock Invoke-Gh, and call it
# directly - no child `gh`/child process per test case.
function Invoke-IssuePrecheckMain {
    param(
        [Parameter(Mandatory = $true)][int]$IssueNumber,
        [string]$Repo,
        [string]$GhPath,
        [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot)
    )

    Set-GhOutputEncoding
    $ghExe = Resolve-GhExe -GhPath $GhPath
    $repoSlug = Resolve-Repo -Repo $Repo -StartDir $RepoRoot

    $issueResult = Invoke-Gh -GhExe $ghExe -GhArgs @(
        "issue", "view", "$IssueNumber", "--repo", $repoSlug,
        "--json", "state,stateReason,labels"
    )
    if ($issueResult.ExitCode -ne 0) {
        throw "gh issue view $IssueNumber failed: $($issueResult.Output) $($issueResult.StdErr)"
    }
    $issue = $issueResult.Output | ConvertFrom-Json
    $state = [string]$issue.state
    $stateReason = if ($issue.PSObject.Properties.Name -contains 'stateReason' -and $issue.stateReason) { [string]$issue.stateReason } else { '-' }
    $labelNames = @()
    if ($issue.PSObject.Properties.Name -contains 'labels' -and $issue.labels) {
        $labelNames = @($issue.labels | ForEach-Object { [string]$_.name })
    }
    $labelsText = if ($labelNames.Count -gt 0) { $labelNames -join ',' } else { '-' }

    # "Any plausible covering PR" (worker.md's own wording): a GitHub body-text search for the
    # issue number, any PR state - deliberately not restricted to open/closing-keyword PRs, the
    # same looseness a hand-typed `gh pr list`/`gh search prs` guess already had.
    # --limit 10: `gh search prs` does not report a total/hasMore flag, so a result at exactly
    # this count could be truncated. Marked explicitly below rather than silently presented as
    # complete (no false negatives, same posture as the search-failure branch just below).
    $searchLimit = 10
    $searchResult = Invoke-Gh -GhExe $ghExe -GhArgs @(
        "search", "prs", "--repo", $repoSlug, "$IssueNumber in:body",
        "--json", "number,state", "--limit", "$searchLimit"
    )
    $coveringText = "none"
    if ($searchResult.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($searchResult.Output)) {
        $prs = @($searchResult.Output | ConvertFrom-Json)
        if ($prs.Count -gt 0) {
            # `gh search prs --json state` returns lowercase (open/closed/merged); upper-cased
            # here so the printed line matches this script's own documented contract
            # (state=<OPEN|MERGED|CLOSED>) instead of leaking gh's raw casing.
            $coveringText = ($prs | ForEach-Object { "#$($_.number) state=$($_.state.ToString().ToUpperInvariant())" }) -join ','
            if ($prs.Count -ge $searchLimit) {
                $coveringText += " (>=$searchLimit, list may be truncated)"
            }
        }
    }
    # A search failure (e.g. `gh search` unsupported/rate-limited) degrades to "unavailable",
    # never a silent "none" that would read as "confirmed no covering PR" (no false negatives,
    # same posture as digest-tokens.ps1's own "no false zeros"). (Historical: tag anwisa-2.x-final.)
    elseif ($searchResult.ExitCode -ne 0) {
        $coveringText = "unavailable ($($searchResult.StdErr.Trim()))"
    }

    $line = "ISSUE #$IssueNumber state=$state stateReason=$stateReason labels=$labelsText coveringPR=$coveringText"
    return $line
}

# -File CLI trap fix (head 3ad620ae): a comma-joined argument
# such as `-IssueNumbers 983,1119` arrives at this script, invoked via `pwsh -File`, as the
# single string "983,1119" - PowerShell's own [int[]] parameter binder then treats the comma
# as a thousands separator and silently produces ONE int, 9831119, not two. The fix:
# accept [string[]], split every element on ',', trim, and parse each surviving piece as an
# int strictly - a piece that is not a plain integer throws (caller sees exit 2, never a
# quietly wrong issue number).
function ConvertTo-IssueNumberList {
    param([Parameter(Mandatory = $true)][string[]]$Raw)

    $out = New-Object System.Collections.Generic.List[int]
    foreach ($item in $Raw) {
        if ($null -eq $item) { continue }
        foreach ($piece in ($item -split ',')) {
            $p = $piece.Trim()
            if (-not $p) { continue }
            $parsed = 0
            if (-not [int]::TryParse($p, [System.Globalization.NumberStyles]::Integer, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$parsed)) {
                throw "-IssueNumbers argument '$p' is not an integer issue number."
            }
            $out.Add($parsed)
        }
    }
    if ($out.Count -eq 0) {
        throw "-IssueNumbers was given but no usable issue number survived parsing."
    }
    return $out.ToArray()
}

# Batch form (candidate 1 - broader consolidation): one line per issue number,
# same per-issue read as Invoke-IssuePrecheckMain, looped here so the CALLER makes one script
# call instead of N. A single issue's `gh` failure is reported as its own line (never aborts
# the rest of the batch) - the caller still gets every other requested issue's state, same "no
# silent partial read" posture Invoke-IssuePrecheckMain already has for a single issue. Return
# shape is unchanged (a plain array of strings, one per issue - a per-issue error is still just
# a line matching "ERROR="): the entry point below decides the process exit code by scanning
# the returned lines for that marker, so this function's contract (and existing tests calling
# it directly) is not disturbed by the exit-code fix.
function Invoke-IssuePrecheckBatch {
    param(
        [Parameter(Mandatory = $true)][int[]]$IssueNumbers,
        [string]$Repo,
        [string]$GhPath,
        [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot)
    )

    $lines = foreach ($n in $IssueNumbers) {
        try {
            Invoke-IssuePrecheckMain -IssueNumber $n -Repo $Repo -GhPath $GhPath -RepoRoot $RepoRoot
        }
        catch {
            "ISSUE #$n ERROR=$($_.Exception.Message)"
        }
    }
    return @($lines)
}

if ($MyInvocation.InvocationName -ne '.') {
    try {
        if ($PSCmdlet.ParameterSetName -eq 'Batch') {
            $parsedNumbers = ConvertTo-IssueNumberList -Raw $IssueNumbers
            $result = Invoke-IssuePrecheckBatch -IssueNumbers $parsedNumbers -Repo $Repo -GhPath $GhPath -RepoRoot $RepoRoot
            Write-Output $result
            # "Some lines printed" is not "the read was complete" (review finding,
            # head 3ad620ae): a per-issue `gh` failure still gets its own ERROR= line above (so
            # the caller keeps every other requested issue's state), but the process exit code
            # must say the batch was incomplete, same EXIT CODES contract the single-issue form
            # already has for a `gh` failure - never a silent, misleading exit 0.
            $anyError = @($result | Where-Object { $_ -match ' ERROR=' })
            if ($anyError.Count -gt 0) {
                foreach ($e in $anyError) { Write-Host $e -ForegroundColor Red }
                exit 2
            }
            exit 0
        }
        else {
            $result = Invoke-IssuePrecheckMain -IssueNumber $IssueNumber -Repo $Repo -GhPath $GhPath -RepoRoot $RepoRoot
            Write-Output $result
            exit 0
        }
    }
    catch {
        Write-Host $_.Exception.Message -ForegroundColor Red
        exit 2
    }
}
