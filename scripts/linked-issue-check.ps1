# Checks whether a pull request's body closes at least one tracked, still-OPEN issue, or names a
# partial contribution to a still-OPEN umbrella issue.
#
# Ported from the `linked-issue` job in `.github/workflows/pr-hygiene.yml` (inline bash) - not
# rewritten from scratch. The extraction regex, the no-issue label exemption, and the reasoning
# for both are copied over unchanged; only the language changed (bash -> PowerShell) and the
# output sink changed (GitHub Actions annotations -> plain console; console output is the main
# product). GitHub Actions is
# not used in this project and `pr-hygiene.yml` itself was deleted;
# the job named above is where this code came from, not something that still runs. This script
# ran from `scripts/merge-pr.ps1` until that script was deleted; its
# verdict now publishes as the `linked-issue` commit status from the `linked-issue` job in
# `.github/workflows/pr-gates.yml`.
#
# Why the label/keyword logic is copied verbatim rather than "improved": the two subtleties in
# the original bash were both found the hard way and are still true here -
#   - the extraction regex accepts close/closes/closed/fix/fixes/fixed/resolve/resolves/resolved
#     before "#N", case-insensitive, because that is the exact keyword set GitHub itself
#     recognizes for auto-closing an issue on merge - anything narrower would make a green
#     result here lie about what GitHub is about to do.
#   - label matching is anchored on comma/string boundaries (`(^|,)no-issue(,|$)`), not a bare
#     substring or `-w` word-boundary test: a label like "x-no-issue" merely CONTAINS "no-issue"
#     and must NOT match (the original defect this anchoring fixed).
#
# A closing keyword only proves GitHub WILL close something on merge if the issue
# it names is still OPEN. A sentence can contain the keyword without the
# meaning: "Closes #N's own migration-progress gap ..." for an #N that is already closed - the
# PR does not and cannot close it again, and the tracker does not move. Such phrasing spreads
# by being copied from one PR body into the next. Two changes close the gap:
#   - a closing keyword pointing at a non-OPEN tracker item is now a HARD failure,
#     unconditionally -
#     independent of whatever else the body says (a legitimate `Fixes-partial` elsewhere does
#     NOT rescue a body that also carries a bad closing-keyword reference; the specific abuse
#     pattern above must stop being green, not merely become optional to route around).
#   - `Fixes-partial #N` is recognized as a legitimate way to say "this PR is one tranche of a
#     still-open umbrella issue, not the thing that closes it" - conditioned on #N being OPEN,
#     same live-tracker requirement as an ordinary closing keyword. Without it, a body
#     that already said this had to append a ritual `Closes #N...` sentence just to satisfy a
#     gate that did not understand the form already there.
#
# `Fixes-partial #N` is NOT safe to write in a PR body, even though this gate
# script correctly treats it as non-closing above - GitHub's OWN closing-keyword parser is a
# separate system from this gate and matches the bare keyword `Fixes` regardless of the
# `-partial` suffix, so a PR body containing `Fixes-partial #N` makes GitHub close the
# umbrella on merge. `Get-FixesPartialIssueNumbers` below is kept only for compatibility: this
# gate re-runs on old, already-merged PRs that used the form, and dropping it would fail them
# retroactively. Do not recommend it for new PRs.
# The safe recommendation (this gate's own guidance strings, and .github/pull_request_template.md)
# is: never put a fix/close/resolve keyword near `#N` for a partial-progress reference at all -
# write `part of #N` / `progress on #N` / `see #N` and label the PR no-issue instead.
#
# Exit codes: 0 - the PR closes at least one OPEN tracked issue, references an OPEN umbrella via
# `Fixes-partial #N`, or is labeled no-issue (intentional exception); 1 - none of those, a
# closing keyword pointed at an issue that is already CLOSED, or the body
# declares some #N as NOT closed while the PR title, a branch commit, or GitHub's own
# `closingIssuesReferences` carries a closing keyword for that same #N; 2 - usage/config error
# (missing tool, unresolvable repo, or a `gh` call failed for a reason other than the specific
# "issue does not resolve" case below). Same convention as every other gate script in this repo
# (skill dev-process 1.4: a run that cannot determine the answer is a failure, not a silent pass).
#
# The extraction regex above matches the KEYWORD+#N *form*, not its meaning - it
# cannot tell "Closes #N" from "does not fix #N" inside a negated sentence, and never will
# without a much bigger rewrite (out of scope here; accepted as a known gap rather than fixed).
# What broke once was a SECOND, independently fixable problem
# stacked on top of that known gap: the number the regex grabbed out of "does not fix #N" was
# an issue from a DIFFERENT repository (mentioned in prose with no repo prefix) that
# does not exist under that number in THIS repository at all - `gh issue view <N>` here answers
# with a GraphQL "Could not resolve to an issue or pull request" error, which the code used to
# treat exactly like any other `gh` failure (missing tool, bad token, network) and hard-fail the
# whole run with exit 2. That conflated two different situations: "the tool couldn't answer" is
# a real configuration error worth stopping on, but "the number named isn't a real issue here"
# is information the check already knows how to use - it is exactly the same shape as a
# non-OPEN tracker item (above): a matched number that turns out not to name a live,
# resolvable closing reference. `Get-IssueState` now recognizes that one specific `gh` error
# text and returns $null for it instead of throwing; every caller treats a $null state as "skip
# this number, it is not a real closing/partial reference" - the same tolerant handling the
# state check already gives a stale/foreign reference, just one step earlier (before a state can
# even be read, not after). A real `gh` failure (auth, network, rate limit, unknown flag) still
# throws and still exits 2, unchanged - only the one specific "the issue number does not resolve"
# response is downgraded to "not a real reference" instead of "the check is broken".
#
# The checks above only ever look at whether the PR BODY itself closes something.
# Two confirmed cases in a 14-day sweep (121 merged PRs, 35 carrying a `Refs`/`part of`/
# `progress on` reference, 2 of them a real recurrence) show GitHub closing an issue this gate
# never saw coming, because the closing keyword was never in the body at all:
#   - body said `Refs #N`, this gate was green - but the PR TITLE
#     ("Fix #N: ...") and a branch COMMIT ("Closes #N", written before the body's intent
#     changed to `Refs`) both carried the keyword. GitHub's squash-merge commit message is built
#     from the title plus every branch commit, so the issue closed anyway.
#   - body said `Refs #N`, title was `fix(#N): ...` - keyword
#     directly followed by `(#N)`, no colon or space at all. The existing regex (colon/space
#     gap only) missed this form outright, so the issue self-closed at merge with nobody the wiser.
#     Fixed here by widening the keyword/`#N` gap to also accept a literal `(` (see
#     Get-ClosingKeywordIssueNumbers below) - the same "found the hard way, then widened"
#     pattern as the earlier colon and newline fixes.
# A third, reviewer-found case sits at the opposite end: a PR body opened with `Refs #N` and
# the PR carried the `no-issue` label - but the body
# ALSO had a markdown heading, "why this PR does not close #N or #M yet", whose negated
# "close #N" is still keyword+#N to GitHub's real parser (`gh pr view <pr> --json
# closingIssuesReferences` returned that number). The `no-issue` label made the
# OLD code skip the whole check before ever looking - Invoke-LinkedIssueCheckMain now runs the
# title/commit/GitHub-ground-truth cross-check below unconditionally, before the `no-issue`
# short-circuit, so a label can no longer hide this class of mismatch.
#
# Design: `Get-NonClosingReferenceNumbers` reads the body's own declared "not closing"
# intent (`Refs`/`Part of`/`see`/`progress on` + `#N`). For each such #N, three independent
# signals are cross-checked - any one of them contradicting the declared intent is a hard,
# unconditional failure naming exactly where the contradiction sits:
#   1. GitHub's own `closingIssuesReferences` for the PR (ground truth for what the body itself
#      will close on merge - catches the negated-heading case above, and any other gap
#      between GitHub's real body parser and this gate's regex approximation of it);
#   2. the PR title, scanned with the same (now widened) closing-keyword regex - catches both
#      title-only forms above;
#   3. every commit on the branch, scanned the same way - catches the branch-commit form,
#      which is exactly what a squash merge folds into the merge commit message.
# Title and commit text are run through Remove-MarkdownCodeSpans first: this repository's own
# PRs routinely quote a keyword+#N pair in backticks while discussing this very gate (e.g. a
# commit message quoting `` `Closes #N` `` verbatim as an example, which
# would otherwise self-trigger this exact check) - GitHub's body parser is already known not to
# count a backtick-wrapped keyword (this file's own header), so stripping code
# spans before scanning keeps this gate's false-positive rate no worse than GitHub's.

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [int]$PRNumber,

    # owner/repo. Defaults to parsing `git remote get-url origin`, same contract as every other
    # gate script here (e.g. scripts/review-independence-check.ps1's -Repo).
    [string]$Repo,

    # Path to the `gh` executable (or a stand-in for tests). Same contract as every other gate
    # script: defaults to resolving `gh` from PATH; a missing tool is a failure, not a skip.
    [string]$GhPath
)

$ErrorActionPreference = "Stop"

$root = Split-Path -Parent $PSScriptRoot

# Set-GhOutputEncoding moved to scripts/lib/gh-encoding.ps1 (same "moves, not copies" rule
# already applied to Register-LegacyCodePagesIfNeeded).
. "$PSScriptRoot\lib\gh-encoding.ps1"

# Resolve-GhExe/Resolve-Repo/Invoke-Gh moved to scripts/lib/gh.ps1 (a shared
# definition dot-sourced here, not a 27th copy; see that file's own header for the full
# provenance of which contract shape won and why, including the fixes this
# file's own copies used to carry inline).
. "$PSScriptRoot\lib\gh.ps1"

# Identical expression to pr-hygiene.yml's `linked-issue`/`roadmap-link` label anchor, and to
# scripts/pr-overlap-gate.ps1's Test-OverlapOkLabel (the same function used to live in
# scripts/pr-overlap-check.ps1, since deleted) - comma/string-boundary anchored so a label
# like "x-no-issue" does not match.
function Test-NoIssueLabel([string[]]$labels) {
    $joined = ($labels -join ',')
    return ($joined -match '(^|,)no-issue(,|$)')
}

# Get-ClosingKeywordIssueNumbers/Get-NonClosingReferenceNumbers moved to
# scripts/lib/issue-references.ps1 (shared with the commit-message guard hook).
. "$PSScriptRoot\lib\issue-references.ps1"

# A body that both references AND affirmatively closes the same #N - e.g. a stray mid-body
# "Refs #N." followed later by a standalone, legitimate "Closes #N" - is not a contradiction;
# it is this gate's OWN consistent case ("Closes in body and commit -> green") with one extra
# `Refs` line. A legitimate body often has that shape, so leaving it unhandled would red
# correct PRs for no reason.
#
# This is intentionally NOT `Get-ClosingKeywordIssueNumbers $body` minus `$nonClosingNums`:
# that plain keyword+#N scan also matches the negated heading of the `no-issue` case in the
# header ("...why this PR does not close #N...") and would silently re-hide exactly the
# contradiction the cross-check exists to catch. Anchoring on "the keyword is the first token
# on its own line" is narrow enough to match real, standalone `Closes #N` declarations while
# still missing a negated heading (whose first token is a Markdown `#`/list marker or "why",
# not the keyword itself).
function Get-AffirmativeClosingLineIssueNumbers([string]$body) {
    if ([string]::IsNullOrEmpty($body)) { return @() }
    $matches = [regex]::Matches($body, '(?im)^[^\S\r\n]*(?:close[sd]?|fix(?:e[sd])?|resolve[sd]?)\b[^\S\r\n]*[:(]?[^\S\r\n]*#([0-9]+)')
    return @($matches | ForEach-Object { [int]$_.Groups[1].Value } | Select-Object -Unique)
}

# Remove-MarkdownCodeSpans moved to scripts/lib/issue-references.ps1 - shared with
# scripts/lib/commit-message-guard.ps1, which also needs it on the
# closing-keyword side only. Dot-sourced above.

# `Fixes-partial #N`: the legitimate form for "this PR is one tranche of a
# still-open umbrella, not the thing that closes it" - same keyword/number/optional-colon
# shape as the closing-keyword regex above, so it also accepts `Fixes-partial: #N` etc. Kept as
# a wholly separate function/regex rather than folded into the closing-keyword list: this form
# is never a GitHub auto-close keyword (GitHub itself does not recognize "fixes-partial"), so it
# must never be treated as one - it is validated against "#N is OPEN" for a different reason
# (naming a live umbrella), not "GitHub is about to close #N".
function Get-FixesPartialIssueNumbers([string]$body) {
    if ([string]::IsNullOrEmpty($body)) { return @() }
    $matches = [regex]::Matches($body, '(?im)\bfixes-partial\b\s*:?\s*#([0-9]+)')
    return @($matches | ForEach-Object { [int]$_.Groups[1].Value } | Select-Object -Unique)
}

# The `part of`/`progress on`/`see` + `#N` references of a body (Refs is a citation and
# stays out). The number must follow the phrase directly, so `part of owner/repo#N` is not matched.
function Get-TaskTrancheReferenceNumbers([string]$body) {
    if ([string]::IsNullOrEmpty($body)) { return @() }
    $matches = [regex]::Matches($body, '(?im)\b(?:part\s+of|progress\s+on|see)\b[^\S\r\n]*:?[^\S\r\n]*#([0-9]+)')
    return @($matches | ForEach-Object { [int]$_.Groups[1].Value } | Select-Object -Unique)
}

# Returns the tracker's state (normally "OPEN"/"CLOSED" for an issue, but e.g. "MERGED" for a
# pull request), or $null when the number does not resolve to a
# real issue in this repository at all - GitHub's GraphQL error for that case is
# always this exact text regardless of the reason (typo, an issue from another repository named
# without its repo prefix, a deleted issue): "Could not resolve to an issue or pull request with
# the number of <N>. (repository.issue)". Matched narrowly on that phrase, not on ExitCode alone
# - every OTHER `gh issue view` failure (auth, network, rate limit, unknown repo) still throws
# below, unchanged, and still surfaces as exit 2.
function Get-IssueState([int]$issueNumber) {
    $info = Get-IssueInfo $issueNumber
    if ($null -eq $info) { return $null }
    return $info.State
}

# State plus label names of one issue, $null when the number does not resolve.
function Get-IssueInfo([int]$issueNumber) {
    $r = Invoke-Gh -GhExe $script:GhExe -GhArgs @("issue", "view", "$issueNumber", "--repo", $script:Repo, "--json", "state,labels,url")
    if ($r.ExitCode -ne 0) {
        $combined = "$($r.Output) $($r.StdErr)"
        if ($combined -match '(?i)Could not resolve to an issue or pull request') {
            return $null
        }
        throw "gh issue view #$issueNumber failed: $($r.Output) $($r.StdErr)"
    }
    $data = $r.Output | ConvertFrom-Json
    # Defensive read: an unknown/missing
    # value must not silently read as "open" and let a stale reference through.
    if (-not $data.state) { throw "gh issue view #$issueNumber returned no 'state' field." }
    return [pscustomobject]@{
        State  = $data.state.ToString().ToUpperInvariant()
        Labels = @(@($data.labels) | Where-Object { $_ } | ForEach-Object { [string]$_.name })
        # `gh issue view` also resolves a pull request number; its url has /pull/ in it.
        IsPullRequest = ([string]$data.url -match '/pull/\d+')
    }
}

# True when the `umbrella` label of issue #N was added at or after the PR was
# opened. A worker that met the 'part of' refusal and then labeled the task umbrella itself must
# not pass: the exemption is for a task that was an umbrella before the PR existed.
function Test-UmbrellaLabeledAfter([int]$issueNumber, [string]$prCreatedAt) {
    if (-not $prCreatedAt) { return $false }
    $prOpened = [datetimeoffset]::Parse($prCreatedAt, [Globalization.CultureInfo]::InvariantCulture)
    $r = Invoke-Gh -GhExe $script:GhExe -GhArgs @("api", "repos/$($script:Repo)/issues/$issueNumber/events", "--paginate", "--slurp")
    if ($r.ExitCode -ne 0) {
        throw "gh api issues/$issueNumber/events failed: $($r.Output) $($r.StdErr)"
    }
    $events = @(@($r.Output | ConvertFrom-Json) | ForEach-Object { $_ } | Where-Object { $_ })
    foreach ($e in $events) {
        if ($e.event -ne "labeled" -or $e.label.name -ne "umbrella") { continue }
        if ([datetimeoffset]::Parse([string]$e.created_at, [Globalization.CultureInfo]::InvariantCulture) -ge $prOpened) { return $true }
    }
    return $false
}

# The whole check, as a function returning an exit code instead of calling `exit` itself
# (same displacement as scripts/roadmap-link-check.ps1's own
# Invoke-RoadmapLinkCheckMain). Two reasons this shape exists instead of the plain
# top-level try/catch this file used to have:
#
# - `exit` inside a function called from a Pester `It` block terminates the WHOLE test host
#   process, not just the mock scenario under test - so a function this is meant to be
#   dot-sourced and unit-tested cannot call it. Returning an int and letting the one real
#   entry point below translate it to `exit` keeps the CLI contract identical while making
#   the logic callable in-process.
# - scripts/tests/linked-issue-check.tests.ps1 (Pester, `Mock Invoke-Gh`) dot-sources this
#   file and calls this function directly, many times, with different arguments - no PATH
#   shim, no child process per case (gate-canon.md Rule 1 item 2).
function Invoke-LinkedIssueCheckMain {
    param(
        [Parameter(Mandatory = $true)]
        [int]$PRNumber,

        [string]$Repo,

        [string]$GhPath
    )

    try {
        Set-GhOutputEncoding
        $script:GhExe = Resolve-GhExe -GhPath $GhPath
        $script:Repo = Resolve-Repo -Repo $Repo -StartDir $root

        $prResult = Invoke-Gh -GhExe $script:GhExe -GhArgs @("pr", "view", "$PRNumber", "--repo", $script:Repo, "--json", "body,labels,title,closingIssuesReferences,commits,createdAt")
        if ($prResult.ExitCode -ne 0) {
            throw "gh pr view #$PRNumber failed: $($prResult.Output) $($prResult.StdErr)"
        }
        $prData = $prResult.Output | ConvertFrom-Json

        $labels = @($prData.labels | ForEach-Object { $_.name })

        # This cross-check runs UNCONDITIONALLY, before the `no-issue` label
        # short-circuit below - the reviewer-found case in this file's header was labeled
        # no-issue specifically because its body's declared
        # `Refs #N` made the OLD check believe there was nothing to verify; the label must not
        # be able to hide a real title/commit/GitHub-ground-truth contradiction of that same
        # declared intent. See this file's header for the full case list.
        # A body that both references AND affirmatively
        # closes the same #N (see Get-AffirmativeClosingLineIssueNumbers) is this gate's own consistent
        # case, not a contradiction - subtract those numbers before the cross-check runs at all.
        $affirmativeClosingNums = Get-AffirmativeClosingLineIssueNumbers $prData.body
        $nonClosingNums = @(Get-NonClosingReferenceNumbers $prData.body | Where-Object { $affirmativeClosingNums -notcontains $_ })
        if ($nonClosingNums.Count -gt 0) {
            $ghGroundTruthNums = @($prData.closingIssuesReferences | ForEach-Object { [int]$_.number })
            $titleClosingNums = Get-ClosingKeywordIssueNumbers (Remove-MarkdownCodeSpans $prData.title)
            # GitHub's real parser DOES close on "Fixes-partial #N" despite the "-partial"
            # suffix (an umbrella self-closed twice on it - see this file's header). The body
            # was already gated against it, but the title/commits were not, until now.
            $titlePartialNums = Get-FixesPartialIssueNumbers (Remove-MarkdownCodeSpans $prData.title)

            # Map of issue number -> list of commit short-SHAs whose message carries a closing
            # keyword (or a Fixes-partial reference) for that number, built once so the
            # per-number loop below does not re-scan every commit for every declared reference.
            $commitClosingBySha = @{}
            foreach ($commit in @($prData.commits)) {
                $commitText = "$($commit.messageHeadline)`n`n$($commit.messageBody)"
                $strippedCommitText = Remove-MarkdownCodeSpans $commitText
                $commitClosingNums = @(Get-ClosingKeywordIssueNumbers $strippedCommitText) + @(Get-FixesPartialIssueNumbers $strippedCommitText)
                foreach ($n in ($commitClosingNums | Select-Object -Unique)) {
                    if (-not $commitClosingBySha.ContainsKey($n)) { $commitClosingBySha[$n] = @() }
                    $shortSha = if ($commit.oid) { $commit.oid.Substring(0, [Math]::Min(7, $commit.oid.Length)) } else { "?" }
                    $commitClosingBySha[$n] += $shortSha
                }
            }

            foreach ($n in $nonClosingNums) {
                $locations = @()
                if ($ghGroundTruthNums -contains $n) {
                    $locations += "GitHub's own closingIssuesReferences for this PR (a keyword pointing at #$n is present somewhere GitHub's real parser counts, even if this gate's own body scan would not have flagged it)"
                }
                if (($titleClosingNums -contains $n) -or ($titlePartialNums -contains $n)) {
                    $locations += "the PR title ('$($prData.title)')"
                }
                if ($commitClosingBySha.ContainsKey($n)) {
                    $locations += "branch commit(s) $($commitClosingBySha[$n] -join ', ')"
                }

                if ($locations.Count -gt 0) {
                    Write-Host ""
                    Write-Host "::error::PR #$PRNumber's body declares #$n as NOT closed (a Refs/Part of/see/progress-on reference), but a closing keyword for #$n was found in: $($locations -join '; '). GitHub will close #$n on merge regardless of the body's declared intent - either remove the closing keyword from wherever it is, or change the body's reference to an actual 'Closes #$n' if closing #$n really is intended. Fix: for the title, edit it (gh pr edit --title); for branch commits, reword them to 'part of #$n' (git rebase -i is unavailable to agents - replay with commit-tree or amend the unpushed tip, then push --force-with-lease=refs/heads/<br>:<sha from git ls-remote origin refs/heads/<br>, empty if absent - never the bare form, a stale remote-tracking ref rejects it - your own unmerged branch), or put 'Closes #$n' in the body when the task is done in full. This is a move for the PR step or the worker, not a wait for merge." -ForegroundColor Red
                    return 1
                }
            }
        }

        if (Test-NoIssueLabel $labels) {
            # A merged PR resolves its task: `part of`/`progress on`/
            # `see` + no-issue is for a tranche of an UMBRELLA only. A PR that closes nothing and names
            # an OPEN non-umbrella task that way would merge and leave the task open. `owner/repo#N`
            # and `Refs #N` are not matched (a citation), a CLOSED or unresolvable number is skipped.
            $strippedForTranche = Remove-MarkdownCodeSpans $prData.body
            if ((Get-ClosingKeywordIssueNumbers $strippedForTranche).Count -eq 0) {
                $notUmbrella = @()
                foreach ($n in (Get-TaskTrancheReferenceNumbers $strippedForTranche)) {
                    $info = Get-IssueInfo $n
                    if ($null -eq $info -or $info.State -ne "OPEN") { continue }
                    if ($info.IsPullRequest) { continue }
                    if ((@($info.Labels) -contains "umbrella") -and -not (Test-UmbrellaLabeledAfter $n ([string]$prData.createdAt))) { continue }
                    $notUmbrella += $n
                }
                if ($notUmbrella.Count -gt 0) {
                    Write-Host ""
                    Write-Host "::error::PR #$PRNumber is labeled no-issue and names OPEN non-umbrella task(s) $(($notUmbrella | ForEach-Object { "#$_" }) -join ', ') with 'part of'/'progress on'/'see' instead of a closing keyword - the task would stay open after the merge. Write 'Closes #N' and file a follow-up issue for the remainder through scripts/issue-intake.ps1 (same repo, body links 'remainder of #N'), or, if #N is only a citation, write 'Refs #N'. A worker never adds the umbrella, journal or digest label to a task; an umbrella label added after this PR was opened does not count either." -ForegroundColor Red
                    return 1
                }
            }
            Write-Host "OK: PR #$PRNumber is labeled no-issue - linked-issue check intentionally skipped." -ForegroundColor Green
            return 0
        }

        # The widened separator (`[:(]?`, added for the paren-adjacent title gap in this file's
        # header) makes this body scan match a code-span-quoted conventional-commit subject too -
        # e.g. a PR body quoting `` `fix(#N): ...` `` as an example - and #N being CLOSED
        # then makes an otherwise-clean PR fail the non-OPEN check for a citation, not a real
        # closing reference. GitHub's body-parser itself does not count a backtick-wrapped keyword
        # (this file's header), so strip code spans here too, matching that premise
        # - not just for the title/commit cross-check above.
        $strippedBody = Remove-MarkdownCodeSpans $prData.body
        $closingNums = Get-ClosingKeywordIssueNumbers $strippedBody

        # Hard failure, unconditional: ANY closing keyword pointing at a
        # non-OPEN tracker item is rejected even if the body also carries a valid
        # `Fixes-partial` elsewhere - the ritual "Closes #<old, closed decision>" sentence
        # must stop being green outright, not just become avoidable. `gh issue view` also
        # resolves a pull request at the same number: a merged PR reports `MERGED`, which is
        # not an OPEN issue GitHub can close when this PR merges.
        #
        # $openClosingNums collects only the numbers that actually resolved to a live, OPEN
        # issue - a $null state (the number does not resolve to a real issue here at
        # all, e.g. a different repository's issue named without its repo prefix inside a
        # negated sentence like "does not fix #N") is skipped outright: not a real closing
        # link, but not a reason to abort the whole check either.
        $openClosingNums = @()
        foreach ($n in $closingNums) {
            $state = Get-IssueState $n
            if ($null -eq $state) {
                continue
            }
            if ($state -ne "OPEN") {
                Write-Host ""
                Write-Host "::error::PR #$PRNumber's closing keyword points to #$n, whose tracker state is $state rather than OPEN - merging this PR will not close an open issue, and the tracker will not move. Remove the reference (or replace it with a keyword pointing at a real, OPEN issue). For a PR that is one partial tranche of a still-open umbrella, do NOT use a fix/close/resolve keyword near '#N' at all - GitHub's own closing-keyword parser matches on the bare keyword regardless of any suffix like '-partial' (an umbrella self-closed twice on 'Fixes-partial #N'). Write 'part of #N' / 'progress on #N' / 'see #N' instead and label the PR no-issue." -ForegroundColor Red
                return 1
            }
            $openClosingNums += $n
        }

        if ($openClosingNums.Count -gt 0) {
            Write-Host "OK: PR #$PRNumber closes tracked, open issue #$($openClosingNums[0])." -ForegroundColor Green
            return 0
        }

        $partialNums = Get-FixesPartialIssueNumbers $strippedBody
        $closedPartialNums = @()
        foreach ($n in $partialNums) {
            $state = Get-IssueState $n
            if ($null -eq $state) {
                continue
            }
            if ($state -eq "OPEN") {
                Write-Host "OK: PR #$PRNumber is a partial contribution to open umbrella issue #$n (Fixes-partial)." -ForegroundColor Green
                return 0
            }
            $closedPartialNums += $n
        }

        Write-Host ""
        if ($closedPartialNums.Count -gt 0) {
            Write-Host "::error::PR #$PRNumber's 'Fixes-partial' names issue(s) $($closedPartialNums -join ', '), which are already CLOSED - a partial contribution needs a live, OPEN umbrella, not a closed one." -ForegroundColor Red
        }
        else {
            Write-Host "::error::PR #$PRNumber does not close any issue. Add 'Closes #N' (with #N still OPEN) to the PR body - then the issue closes together with the merge. For a tranche of a still-open umbrella, do NOT write a fix/close/resolve keyword near '#N' (GitHub's real closing-keyword parser still matches 'Fixes-partial #N' and self-closes the umbrella despite the '-partial' suffix) - write 'part of #N' / 'progress on #N' / 'see #N' instead and label the PR no-issue. If there genuinely is no issue (typo fix, urgent revert), label the PR no-issue." -ForegroundColor Red
        }
        return 1
    }
    catch {
        Write-Host ""
        Write-Host "linked-issue-check.ps1 failed: $($_.Exception.Message)" -ForegroundColor Red
        return 2
    }
}

# Runs only when this file is executed directly (`& linked-issue-check.ps1 ...`), never when
# dot-sourced (`. linked-issue-check.ps1`, `$MyInvocation.InvocationName -eq '.'`) - the guard
# is what lets scripts/tests/linked-issue-check.tests.ps1 dot-source this file, `Mock
# Invoke-Gh`, and call Invoke-LinkedIssueCheckMain directly without also running a live
# top-level check against real state on every dot-source. Same guard shape as
# scripts/roadmap-link-check.ps1. Every current caller
# (`.github/workflows/pr-gates.yml`'s `linked-issue` job runs `pwsh
# ./scripts/linked-issue-check.ps1 ...`; scripts/merge-pr.ps1's Invoke-GateScript did the same
# before that script was deleted) runs this file as a child process, never dot-sourced,
# so this is not a behavior change for any of them.
if ($MyInvocation.InvocationName -ne '.') {
    exit (Invoke-LinkedIssueCheckMain -PRNumber $PRNumber -Repo $Repo -GhPath $GhPath)
}
