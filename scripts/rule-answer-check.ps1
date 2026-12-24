# Checks that a PR adding/changing lines in a TEXT-RULE file also answers, in its own body,
# whether a deterministic check for that rule is possible.
#
# Why this exists: fourteen occurrences of one failure class (an implementer ending
# a turn waiting on a background run) produced fourteen rule-text additions across
# docs/roles/coordinator.md and this skill, and not one deterministic check - because writing a
# rule costs two minutes and a check costs a review slot, and the agent that finds the class is
# each time locally right to take the cheap path. The fix is not a fifteenth rule ("remember to
# think about automation") - it is making the cheap path non-free: this gate's verdict
# publishes as the `rule-answer-check` commit status from `.github/workflows/pr-gates.yml`
# if a PR adds lines to a text-rule file without also stating, in the PR body,
# whether a deterministic check for that rule exists.
#
# Scope - the files the originating task named, no more, no fewer. The list is written down exactly
# once, as $script:TargetFiles below; every message this script prints is built from it. It used
# to be repeated in this header and again in the success message, which is how the entry
# discussed next stayed wrong on every green run for eleven days.
# scripts/declared-paths-check.ps1 compares that list against `git ls-files` on every verify run,
# so a fourth phantom cannot appear the way the third did.
#
# ONE OF THE THREE ORIGINAL FILES IS GONE, and this is the record of what happened to it. The
# original list was docs/roles/coordinator.md, .claude/skills/dev-process/SKILL.md and
# AGENTS.md. `docs/roles/coordinator.md` was named by this gate on 2026-08-14 and
# was deleted upstream on 2026-08-16 - three days after the gate
# started guarding it. It was not renamed: the deleting commit states that the file had been
# "superseded by dispatcher.md", that its one still-unique rule (owner-decision
# provenance) moved into AGENTS.md's Documentation Discipline, and that "everything else was
# already distilled into worker.md/dispatcher.md/SKILL.md". It has never existed in this
# repository, which was split off later.
#
# WHAT THAT MEANS FOR THE GATE'S REACH, stated rather than left as it was. Of
# the places coordinator.md's content went, two are still covered here (AGENTS.md and the skill's
# SKILL.md) and two are not: docs/roles/worker.md and docs/roles/dispatcher.md. So the answer to
# "did the gate lose coverage on 2026-08-16" is yes, partially - not because anyone widened or
# narrowed it, but because the text moved out from under it. Those two files read like rule files
# and the dispatcher is the role that in practice does the coordinator's job, so the case for
# adding them is real - but the original list does not include them, and widening the list here
# would be this script deciding something the owner decision behind this gate left elsewhere.
# Removing the dead entry is the change this gate can make on its own; adding the two live ones
# is a proposal, not a quiet edit.
#
# Trigger heuristic - deliberately blunt, not semantic (AC-4: this mechanism does not decide
# what counts as "a rule" inside a line, and does not try to). ANY added, non-blank line in one
# of the target files counts as "adds/changes a rule": those files exist to carry process
# rules and nothing else, so there is no cheap, honest way to tell "this addition is a rule" from
# "this addition is not" without reading it - and reading-and-judging is exactly the step AC-4
# says this mechanism does not take on. The cost of that bluntness is a PR that only fixes a typo
# in one of these files still has to add the answer section; that friction is the point (the
# whole argument for this gate is that the cheap path must stop being free), not a bug to route around.
#
# What this gate does NOT do (AC-4, stated here as well as in the PR that adds it): it does not
# decide whether a failure class is a REPEAT of an earlier one, and it does not count how many
# times a class has occurred - both are judgment calls on free-text history that a diff-shaped
# script cannot make honestly. It does exactly one thing: refuse a rule-file addition that never
# named its alternative (a deterministic check, or a stated reason none exists).
#
# Detecting the answer in the PR body: looks for a "Deterministic check" heading/label
# (case-insensitive, any heading level or a bold line - same freedom the issue template gives
# authors) followed by non-empty text that itself contains the word "possible" or "impossible"
# as a whole word. Word-boundary matching is safe for this pair specifically: "impossible" is one
# contiguous run of letters with no boundary between "im" and "possible", so `\bpossible\b`
# cannot match inside `impossible` and the two alternatives never cross-match.
#
# English only: anwisa's own PR bodies carry the English form, so the
# legacy Russian heading and possible/impossible pair are no longer accepted. The heading must
# open its line (optionally after a markdown heading marker, a quote marker or bold markers),
# because the English phrase also occurs in ordinary prose ("no mention of a deterministic
# check ..."), which must not count as the answer label.
#
# Case-insensitive: the word match itself used to be case-sensitive, so an answer
# sentence that started with a capital letter - ordinary sentence-start capitalization - was
# invisible to this check and wrongly redded a correct PR. IgnoreCase is combined with
# CultureInvariant so the fold does not depend on the host's OS locale (the .NET default for
# IgnoreCase alone is culture-sensitive - harmless for this alphabet in practice, but pinning it
# removes the variable rather than trusting that). This only widens which CASING of the two
# answer words already named above matches, not which WORDS do: a different, unrelated real word
# sharing the same stem but missing that final letter still does not match under IgnoreCase, same
# as before - scripts/tests/rule-answer-check.tests.ps1 carries that as an explicit regression
# case next to the three case-variant ones, so a future change that widens the word list, not
# just its casing, is still caught red.
#
# Exit codes: 0 - PR does not add lines to any target file, OR it does and the body names
# a deterministic-check answer; 1 - it adds lines to a target file and the body has no
# such answer; 2 - usage/config error (missing tool, PR not found, a `gh` call failed, or a
# target file's patch could not be read while the file is not simply removed). Same convention
# as every other gate script here (skill dev-process 1.4: a run that cannot determine the
# answer is a failure, not a silent pass).

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [int]$PRNumber,

    # owner/repo. Defaults to parsing `git remote get-url origin`, same contract as every other
    # gate script here (e.g. scripts/roadmap-link-check.ps1's -Repo).
    [string]$Repo,

    # Path to the `gh` executable (or a stand-in for tests). Same contract as every other gate
    # script: defaults to resolving `gh` from PATH; a missing tool is a failure, not a skip.
    [string]$GhPath
)

$ErrorActionPreference = "Stop"

$root = Split-Path -Parent $PSScriptRoot

# THE SINGLE DECLARATION of this gate's scope - repo-relative, forward-slash, matching the
# `filename` field `gh api .../pulls/{n}/files` returns. Nothing below repeats these paths: the
# success and failure messages join this array, and scripts/declared-paths-check.ps1 reads this
# array out of this file's syntax tree and fails the verify run if a path in it is not tracked.
# The third of the original files, docs/roles/coordinator.md, was
# deleted upstream in 2026-08 and is dropped here - this file's header carries the full account.
$script:TargetFiles = @(
    ".claude/skills/dev-process/SKILL.md",
    "AGENTS.md"
)

# Set-GhOutputEncoding moved to scripts/lib/gh-encoding.ps1 (same "moves, not copies" rule
# already applied to Register-LegacyCodePagesIfNeeded).
. "$PSScriptRoot\lib\gh-encoding.ps1"

# Resolve-GhExe/Resolve-Repo/Invoke-Gh moved to scripts/lib/gh.ps1 (shared
# `gh` CLI layer, "moves, not copies").
. "$PSScriptRoot\lib\gh.ps1"

# Counts added (`+`) lines in a unified-diff patch that are not purely whitespace. `gh api
# .../pulls/{n}/files`'s per-file `patch` field starts at the first `@@` hunk header - it does
# not carry `--- a/... / +++ b/...` file-identity lines the way a full `git diff`/`gh pr diff`
# does, but a `+++`/`---` guard is kept anyway in case a caller (or a future `gh` version) ever
# hands this a fuller diff shape.
function Get-AddedNonBlankLineCount([string]$patch) {
    if ([string]::IsNullOrEmpty($patch)) { return 0 }
    $count = 0
    foreach ($line in ($patch -split "`r?`n")) {
        if ($line.StartsWith("+++") -or $line.StartsWith("---")) { continue }
        if ($line.StartsWith("+")) {
            $content = $line.Substring(1)
            if ($content.Trim().Length -gt 0) { $count++ }
        }
    }
    return $count
}

# Looks for the answer described in this file's header. Matches a heading/label line containing
# "Deterministic check" (any heading depth, or a bold/plain label
# line - same shape the issue template's own field uses), captures everything up to the next
# heading (or end of body), and requires that captured text to contain "possible" or
# "impossible" as a whole word. The separator after the label matches spaces
# and tabs only, not line breaks: with `\s*` there, an empty section swallowed the line
# break the next-heading lookahead needs, so the capture ran on into the following section and
# a "possible" written there counted as this section's answer.
function Test-AnswerSection([string]$body) {
    if ([string]::IsNullOrEmpty($body)) { return $false }
    $m = [regex]::Match(
        $body,
        '(?ims)^[ \t>]*(?:#{1,6}[ \t]*)?(?:\*\*|__)?Deterministic check[ \t]*[:\-]?[ \t]*(?:\*\*|__)?(.*?)(?=\r?\n\s*#{1,6}\s|\z)'
    )
    if (-not $m.Success) { return $false }
    $answer = $m.Groups[1].Value.Trim()
    if ($answer.Length -eq 0) { return $false }
    $wordOptions = [System.Text.RegularExpressions.RegexOptions]'IgnoreCase, CultureInvariant'
    return [bool]([regex]::IsMatch($answer, '\b(possible|impossible)\b', $wordOptions))
}

# Wrapped in a callable function (gate-canon.md Rule 1 item 2 / Rule 2 -
# migration by displacement, wiring only) so scripts/tests/rule-answer-check.tests.ps1 can
# dot-source this file, `Mock Invoke-Gh`, and call the function directly - same shape as
# scripts/roadmap-link-check.ps1's own Invoke-RoadmapLinkCheckMain. Body is
# unchanged from the previous top-level try/catch: `exit N` became `return N`, nothing else.
function Invoke-RuleAnswerCheckMain {
    [CmdletBinding()]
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

        $prResult = Invoke-Gh -GhExe $script:GhExe -GhArgs @("pr", "view", "$PRNumber", "--repo", $script:Repo, "--json", "body")
        if ($prResult.ExitCode -ne 0) {
            throw "gh pr view #$PRNumber failed: $($prResult.Output) $($prResult.StdErr)"
        }
        $prData = $prResult.Output | ConvertFrom-Json

        $filesResult = Invoke-Gh -GhExe $script:GhExe -GhArgs @("api", "repos/$script:Repo/pulls/$PRNumber/files", "--paginate")
        if ($filesResult.ExitCode -ne 0) {
            throw "gh api repos/$script:Repo/pulls/$PRNumber/files failed: $($filesResult.Output) $($filesResult.StdErr)"
        }
        # `| ForEach-Object { $_ }` before the @() wrap, not just @($filesResult.Output |
        # ConvertFrom-Json) - Windows PowerShell 5.1's ConvertFrom-Json writes a JSON array of 2+
        # elements to the pipeline as ONE object (the whole .NET array), not one object per element;
        # @() around that then wraps it in an outer 1-element array whose single element IS the
        # inner array (reproduced live while writing this script - a PR touching exactly one target
        # file would not have shown it, which is why it is easy to miss). ForEach-Object explicitly
        # enumerates its input regardless of how `gh api` and ConvertFrom-Json wrote it, restoring
        # one pipeline object per file before @() collects them.
        $filesData = @($filesResult.Output | ConvertFrom-Json | ForEach-Object { $_ })

        $touchedRuleFiles = New-Object System.Collections.Generic.List[string]
        foreach ($f in $filesData) {
            if (-not ($script:TargetFiles -contains $f.filename)) { continue }
            if ($f.status -eq "removed") { continue }

            if ($null -eq $f.patch) {
                throw "PR #$PRNumber touches rule file '$($f.filename)' (status: $($f.status)) but 'gh api .../files' returned no patch for it - cannot determine whether it adds rule lines. This is inconclusive, not a pass (skill dev-process 1.4)."
            }

            $added = Get-AddedNonBlankLineCount $f.patch
            if ($added -gt 0) { $touchedRuleFiles.Add($f.filename) }
        }

        if ($touchedRuleFiles.Count -eq 0) {
            Write-Host "OK: PR #$PRNumber adds no lines to a text-rule file ($($script:TargetFiles -join ', ')) - rule-answer-check does not apply." -ForegroundColor Green
            return 0
        }

        if (Test-AnswerSection $prData.body) {
            Write-Host "OK: PR #$PRNumber adds lines to $($touchedRuleFiles -join ', ') and its body names a deterministic-check answer." -ForegroundColor Green
            return 0
        }

        Write-Host ""
        Write-Host "::error::PR #$PRNumber adds lines to $($touchedRuleFiles -join ', ') but its body has no 'Deterministic check: possible (which check) / impossible (why not)' answer. A text rule is not accepted without naming whether a deterministic check for it exists." -ForegroundColor Red
        return 1
    }
    catch {
        Write-Host ""
        Write-Host "rule-answer-check.ps1 failed: $($_.Exception.Message)" -ForegroundColor Red
        return 2
    }
}

# Runs only when this file is executed directly, never when dot-sourced - same guard as
# scripts/roadmap-link-check.ps1 (whose own comment explains the mechanism in full).
# Every current caller runs this file as a child process, never dot-sourced, so this is not a
# behavior change for any of them.
if ($MyInvocation.InvocationName -ne '.') {
    exit (Invoke-RuleAnswerCheckMain -PRNumber $PRNumber -Repo $Repo -GhPath $GhPath)
}
