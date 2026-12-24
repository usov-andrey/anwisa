# On macOS, invoke through /bin/sh scripts/gh-reviewer.sh so a pre-script pwsh
# assembly-parser abort is protected and retryable once.
# Single entry point for acting as the reviewer account (-ExpectedLogin) on a pull request.
# Before this script existed, the coordinator re-typed the whole procedure into every
# reviewer's prompt: read the token out of reviewer.env, set GH_CONFIG_DIR, verify identity,
# verify repo access, only then review. Every re-typing was a fresh chance to get it wrong,
# and one already did: reviewer.env has exactly one line, so `Get-Content` (no -Raw) returned
# a bare [string] instead of a 1-element array; the manual procedure's `-match` then ran its
# SCALAR overload (returns [bool]) instead of its array-filter overload (returns matching
# lines); indexing that boolean at [0] handed back the boolean itself, and its ToString() -
# the literal word "True" - is what ended up in GH_TOKEN. The token was fine; the procedure
# was not (see Read-ReviewerToken below for the actual fix).
#
# AC-8 (harness-warning comment): the reviewer's prompt now contains only the call
# to this script. Nothing about "why it's now OK to take the token" needs to travel through
# the prompt at all - there is nothing left in the protocol for an injected message to forge.
#
# What this script does NOT do, on purpose (AC-3): it exposes exactly three review verdicts
# (-Action approve|request-changes|comment, enforced by [ValidateSet] below - not a
# convention, a hard parameter constraint) and nothing else. No push, no merge, no arbitrary
# git or gh invocation runs under the reviewer identity. If review work ever needs a fourth
# verb, it gets added here deliberately, not smuggled in through a generic passthrough.
#
# Deliberately NOT the finish-pipeline's own merge trigger, from when this
# script's approve verdict fed a worker- or sweep-driven merge step. A successful -Action
# approve here did not call scripts/merge-pr.ps1 itself: that call would have run as part of
# the REVIEWER's own invocation - the exact role this script existed to isolate (skill
# dev-process §2's Reviewer role: "NOT: push, merge") - even with the reviewer's
# GH_TOKEN/GH_CONFIG_DIR already restored by the time it happened.
#
# Historical: for a period the separate reviewer role was retired and a worker armed
# GitHub's native auto-merge on its own PR, so a green `verify` completed the merge with no
# reviewer invocation (the old chain - `docs/roles/worker.md` step 6 and the scheduled
# `scripts/auto-merge-sweep.ps1`, now deleted - is not current guidance). The current
# boundary is the reviewer App's head-bound `anwisa/review-required` check described in
# docs/process/review-policy.md. Either way this file contains no merge invocation at all,
# which scripts/tests/gh-reviewer.tests.ps1 asserts by scanning the whole file text.
#
# Exit codes: 0 - review posted; 1 - a REFUSAL,
# i.e. an expected business-level "no" (wrong identity, no repo access, token expired,
# GitHub rejected the review) with a human-readable reason; 2 - a config/usage error (missing
# tool, missing/malformed secret file, bad parameters, an unexpected gh failure). The
# distinction matters for callers: 1 means "the procedure worked and correctly said no", 2
# means "the procedure itself could not run".
#
# Secret handling (docs/SECRETS.md, AC-1): the token is read from
# %LOCALAPPDATA%\agent-secrets\reviewer.env (outside the repo, matching this project's one
# rule for anything that must never be readable by an IDE/agent "file changed" notification -
# see docs/SECRETS.md's "Why the key is kept outside the project folder"). It is handed to `gh` only
# through the GH_TOKEN environment variable of THIS process - never as a command-line
# argument (would land in process listings/shell history) and never written to any file. A
# separate GH_CONFIG_DIR is set for every invocation, unconditionally, so nothing this script
# does can touch the primary account's `gh` config even if some future `gh` subcommand were
# to write to its config directory as a side effect (today's flow never calls `gh auth
# login`, so nothing should write there, but the isolation does not depend on that staying
# true). Whatever GH_TOKEN/GH_CONFIG_DIR the calling process had BEFORE this script ran are
# restored after it returns, success or failure - this script can be
# `&`-invoked inside a caller's own session, and clearing those variables outright used to
# silently take away a caller's own pre-existing `gh` auth along with the reviewer's. The
# per-invocation GH_CONFIG_DIR directory itself is removed in the same `finally`, success or
# failure: otherwise every call would leave a directory behind in the secrets folder.
#
# That `finally` alone is not enough: no `finally` runs when the process is killed rather than
# returned from, and a killed reviewer session is ordinary here, not exotic. So every invocation
# also sweeps the leftovers of previous ones before creating its own directory - see
# Clear-StaleGhReviewerConfigDirs below for what it will and, more importantly, will not delete
# inside a directory that also holds the token file.
#
# Second secret path: -TokenFromEnv (see that switch's own parameter comment below for the
# full reasoning). It does not touch the reviewer.env-file path described above at all, which remains exactly as it was for
# local human/agent review. -TokenFromEnv instead reads the token straight from the calling
# process's own $env:GH_TOKEN, for a caller running on a GitHub-hosted runner with no
# reviewer.env to read, where the token arrives as a repository secret (e.g. REVIEWER_GH_TOKEN)
# and never touches any agent-reachable disk at all.

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet("approve", "request-changes", "comment")]
    [string]$Action,

    # owner/repo of the PR to review. Deliberately not defaulted from `git remote get-url
    # origin` the way review-independence-check.ps1 defaults -Repo: the
    # reviewer account is a collaborator on more than one repo, and this script has no way to know
    # which one a given review call is for.
    [Parameter(Mandatory = $true)]
    [string]$Repo,

    [Parameter(Mandatory = $true)]
    [int]$PR,

    # Required for request-changes/comment (GitHub's review API rejects an empty body for
    # those verdicts); optional for approve (a bare approve needs no comment). Literal review
    # text ONLY - see Test-BodyLooksLikeExistingFile below: a -Body that itself
    # names a file on disk is refused rather than posted as the verdict's text, because it
    # almost certainly means the caller meant -BodyFile.
    [string]$Body = "",

    # AC-2: the explicit way to source a review body from a file - named so the
    # call site itself says "this reads a file", not "this is the text". Added alongside the
    # refusal below (not instead of it) because a caller pointed at the OLD -Body-as-path
    # convention gets a clear error either way, and a caller who genuinely wants file content
    # has an unambiguous parameter to reach for.
    [string]$BodyFile = "",

    # -Action comment only. Appends the
    # `pending-ci-only: yes` marker (scripts/lib/review-verdict.ps1's Add-CiOnlyPendingMarker) to
    # the body this script posts, the same way -Action approve always gets its
    # rfg-review-head: stamp below - a script-emitted line, not something the reviewer types by
    # hand into -Body/-BodyFile. Use it exactly when every acceptance criterion has been checked
    # against the diff and nothing was found to flag, and the ONLY reason this verdict is not
    # APPROVED yet is that required CI has no result on this head - never as a substitute for
    # actually reviewing the diff, and never while still waiting in-turn for that CI result
    # (docs/roles/reviewer.md): post this COMMENTED verdict and end the turn:
    # the PR route picks the marker up once CI turns green and either publishes the
    # approval itself or reports the same WAIT_CI/RERUN_GATES/ESCALATE facts an ordinary poll
    # would.
    [switch]$PendingCiOnly,

    # Head-bound COMMENTED verdict used by the Actions evidence deferral script.
    [string]$PendingEvidenceRun = "",

    # -Action comment only. Appends the script-emitted `ci-red-from-main: yes` marker
    # (Add-CiRedFromMainMarker) - the diff is clean and the only thing between this head and APPROVED
    # is a required check that is red because of a cause on main. The PR route then waits for main
    # (or updates the branch once main has the fix) instead of launching this reviewer on the same head.
    [switch]$CiRedFromMain,

    # -Action comment only. Publishes the
    # "question" verdict - not approve, not request-changes, but "the owner must answer" - and
    # appends the script-emitted `review-question: <N>` line (scripts/lib/review-verdict.ps1's
    # Add-ReviewQuestionMarker) naming issue N, which must be an OPEN issue
    # (checked before posting; no owner label needed). Use it when the reviewer disputes a
    # recorded owner decision: file the separate question issue, post this, and rule on the PR by
    # its remaining content.
    [int]$QuestionIssue = 0,

    # The head commit the reviewer actually examined. Mandatory for -Action
    # approve: an approval is pinned to this sha (posted through the reviews API with
    # `commit_id`), and refused when the PR's head has moved past it. Any other action may pass
    # it too and gets the same head-moved refusal.
    [string]$ReviewedSha = "",

    # The account this script is only ever allowed to act as: the install's reviewer_login
    # (rendered review prompts pass it). No built-in account: without it, and without
    # -TokenFromApp (which reads the App's own login), the script refuses before any gh call.
    [string]$ExpectedLogin = "",

    # Days before expiration this script starts warning (AC-5). 14 was picked as: this
    # project's tasks are claimed and closed on the order of hours to a few days (see
    # worklogs/), so two weeks of advance notice comfortably survives a owner being away for a
    # few days without ever silently crossing into "expired mid-task". Executor's call, not
    # the owner's - flagged here for PR review rather than buried without comment.
    [int]$WarnDays = 14,

    # Test seams below (-GhPath and the rest): production callers
    # never pass these, tests point them at temp files/dirs and a fake `gh`.
    [string]$SecretPath,
    [string]$GhConfigDir,
    [string]$GhPath,

    # A GitHub-Actions-run caller has no %LOCALAPPDATA%\agent-secrets\reviewer.env to
    # read - a GitHub-hosted runner has no such directory, and the whole point of running the
    # token that way is that it lives ONLY as a repository secret (e.g. REVIEWER_GH_TOKEN),
    # never on any machine an agent process can reach. Passing this switch skips
    # Read-ReviewerToken/-SecretPath entirely and takes the token straight from the calling
    # process's own $env:GH_TOKEN instead - a workflow step invoking this script would set that
    # variable from `secrets.REVIEWER_GH_TOKEN` in its own `env:` block, the same way every other
    # gate script in this repo already receives its `GH_TOKEN` from a workflow step (see
    # .github/workflows/pr-gates.yml). Deliberately a
    # separate, explicit switch rather than "fall back to $env:GH_TOKEN if -SecretPath's file is
    # missing": an implicit fallback would silently start trusting whatever GH_TOKEN a CALLER's
    # own session happened to have set (a worker's own `gh` auth, say) as if it were the reviewer
    # identity, defeating the whole point of Get-IdentityInfo's account check below. Requiring
    # this switch makes "use the env token" a decision the CALLER states, not a guess this script
    # makes.
    [switch]$TokenFromEnv,

    # A cloud reviewer session in the reviewer-only cloud environment. That
    # environment's proxy attaches the reviewer account's credential to every api.github.com
    # request outside the session VM, so there is no token for this script to read: it neither
    # reads reviewer.env nor sets GH_TOKEN, and leaves the session's own (placeholder) GH_TOKEN in
    # place. The identity check below is unchanged and is what keeps a worker session (whose
    # environment attaches a different account) from posting as the reviewer. The session's
    # token serves REST only, so this mode also reads the
    # PR, the claim and the question issue, and posts every verdict, through REST.
    # Mutually exclusive with -TokenFromEnv.
    [switch]$TokenFromProxy,

    # Set only by pwsh-startup.py after a scoped, journaled reviewer App mint.
    [switch]$TokenFromApp,

    # The name of the SESSION posting this verdict. Defaults to the ANWISA_AGENT
    # environment variable every session in this project already sets (skill
    # dev-process section 2, no fallback). Two uses, both described in full in
    # scripts/lib/claim-holder.ps1's header - do not restate the reasoning here, read it
    # there before changing anything below:
    #   - it is stamped into the verdict body, so a verdict on GitHub names a session and not
    #     just an account;
    #   - for -Action approve it is compared against the session holding the claim on the
    #     PR's linked issue, and an exact match is REFUSED - the shape where the
    #     worker that wrote the code posted the approve itself.
    # Self-declared and therefore forgeable: this refuses the honest shortcut, it does not
    # stop anyone who decides to lie about who they are. That limit is stated as a limit,
    # not papered over.
    [string]$ReviewerAgent = $env:ANWISA_AGENT,

    # The MODEL this reviewing session runs on: `sonnet`, `opus`, whatever the
    # dispatcher put in the `Agent model:` field of the call that launched it. Stamped into the
    # verdict body as `rfg-reviewer-model:`, next to `rfg-review-session:`, so a verdict on
    # GitHub names not only WHO reviewed but WHAT reviewed - the input
    # scripts/model-regression-report.ps1 needs to compare defect rates across models. (Historical: tag anwisa-2.x-final.)
    #
    # Unset is NOT a refusal, unlike -ReviewerAgent above for an approve: the verdict posts
    # stamped `unattributed`. The distinction is deliberate and is the same one
    # scripts/lib/claim-holder.ps1's header draws - an unnamed SESSION defeats the independence
    # check the gate depends on, while an unnamed MODEL only costs one row of a statistics
    # table. Blocking a merge over the second would trade a shift for a bookkeeping slip.
    [string]$ReviewerModel = $env:ANWISA_AGENT_MODEL
)

$ErrorActionPreference = "Stop"

# Where the secret and the isolated gh config live, without %LOCALAPPDATA%.
. "$PSScriptRoot/lib/platform.ps1"

# Set-GhOutputEncoding moved to scripts/lib/gh-encoding.ps1 (the same "moves, not copies" rule
# already applied to Register-LegacyCodePagesIfNeeded). The fix: `gh`
# writes UTF-8 (JSON bodies, review comment text that may itself be Cyrillic); on a host whose
# console codepage is not UTF-8 (GitHub Actions windows-latest defaults to codepage 437) that
# decode step can corrupt output before this script's own parsing ever sees it. Full rationale
# lives at the shared definition now.
. "$PSScriptRoot\lib\gh-encoding.ps1"

. "$PSScriptRoot/lib/reviewer-app-check.ps1"
. "$PSScriptRoot/lib/repository-inputs.ps1"

# Resolve-GhExe/Invoke-Gh moved to scripts/lib/gh.ps1 (a shared definition
# dot-sourced here, not a 27th copy; see that file's own header for the full provenance of
# which contract shape won and why). gh-reviewer.ps1 has no Resolve-Repo call - -Repo is a
# required parameter here, deliberately never defaulted from `git remote get-url origin` (see
# this file's own -Repo parameter comment above).
. "$PSScriptRoot\lib\gh.ps1"

# Session-identity stamping and claim-holder parsing. Pure functions only - every
# `gh` call this needs is made here, in this file, through Invoke-Gh below.
. "$PSScriptRoot\lib\claim-holder.ps1"
. "$PSScriptRoot\lib\model-stamp.ps1"
# Process-registry reader used to derive the CALLER's session identity from its
# own process ancestry instead of from $env:ANWISA_AGENT.
. "$PSScriptRoot\lib\owned-process.ps1"
# The session and model names are also read under their pre-3.1 variable names,
# which a live session or hook may still set; an explicit -ReviewerAgent/-ReviewerModel wins.
. "$PSScriptRoot\lib\legacy-env.ps1"
if (-not $PSBoundParameters.ContainsKey('ReviewerAgent')) { $ReviewerAgent = Get-AnwisaEnv -Name 'ANWISA_AGENT' }
if (-not $PSBoundParameters.ContainsKey('ReviewerModel')) { $ReviewerModel = Get-AnwisaEnv -Name 'ANWISA_AGENT_MODEL' }

# Add-ReviewHeadStamp - the same predicate library the "approval stands at head"
# READERS use, dot-sourced here too so the writer and the readers share one definition of the
# stamp's shape.
. "$PSScriptRoot\lib\review-verdict.ps1"

# Structured remediation classification for a CHANGES_REQUESTED verdict:
# Test-ValidRemediation/Get-ReviewRemediation. docs/protocol.md and docs/roles/reviewer.md
# make the `rfg-remediation: FIX_CODE|RETRY_REVIEW|FIX_ENV` stamp mandatory on every
# request-changes body; this file is the sole funnel every verdict passes through
# (scripts/gh-reviewer.ps1's own header), so it is where that rule is enforced, not left as
# prose a reviewer could forget - see the request-changes check below.
. "$PSScriptRoot\lib\review-remediation.ps1"

# A REFUSAL is an expected, human-readable "no" - wrong identity, no repo access, expired
# token, GitHub itself rejecting the review call. Marked with a prefix (stripped again in the
# top-level catch below) so the single top-level try/catch can tell "the procedure correctly
# refused" (exit 1) apart from "the procedure itself broke" (exit 2) without a second
# machinery of dedicated exception types.
function Deny([string]$msg) {
    throw "REFUSAL: $msg"
}

# `-Body` used to be handed straight to `--body-file` as literal text with no
# check at all. A coordinator prompt that said "-Body <path>" (wrong, but that is exactly
# what happened) meant the reviewer passed a file PATH, and the path string itself - not the
# file's content - became the posted verdict text on a PR, three times, silently: the
# review posted fine, the gate stayed green, nothing caught it.
#
# AC-1's choice: refuse, don't guess-and-read. A -Body that happens to name a real file on
# disk is refused rather than silently treated as either "text" (the old, broken behavior)
# or "read this file" (would resurrect the exact ambiguity AC-1 rules out - a caller who
# meant literal text containing what looks like a path would get silently misread the other
# way). The single-line check is deliberate and cheap, per the issue: "A line starting with a
# drive letter and containing no line breaks is never a review body" - real review prose
# is always multi-line-shaped OR simply is not, byte for byte, the path of a file that exists
# on this machine.
function Test-BodyLooksLikeExistingFile([string]$text) {
    if ([string]::IsNullOrEmpty($text)) { return $false }
    if ($text -match "`r" -or $text -match "`n") { return $false }
    return (Test-Path -LiteralPath $text)
}

# AC-2: the explicit, unambiguous way to source a body from a file. Named -BodyFile so the
# call site itself carries the intent - no reader has to know the convention to see what will
# happen. Returns the file's content with a leading BOM stripped, same treatment
# Read-ReviewerToken gives the secret file, for the same reason: a BOM surviving as a literal
# leading character would land inside the posted review text.
function Read-BodyFile([string]$path) {
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        throw "-BodyFile '$path' does not exist or is not a file."
    }
    $text = Get-Content -LiteralPath $path -Raw -Encoding UTF8
    if ($null -eq $text) { $text = "" }
    if ($text.Length -gt 0 -and [int]$text[0] -eq 0xFEFF) { $text = $text.Substring(1) }
    # An existing but EMPTY (or whitespace-only) body file is refused rather
    # than resolved to "". A caller that passed -BodyFile stated an intent - "the verdict text
    # lives in this file" - and an empty result never satisfies it; it means the file was
    # truncated, half-written, or written by a step that failed. For -Action approve the old
    # behavior was the dangerous one: an empty $Body is legal there (a bare approve needs no
    # comment), so an empty file silently produced a content-free APPROVED verdict that looked
    # deliberate. For request-changes/comment it merely reported as the generic "-Body is
    # required" error further down, which names the wrong problem - the caller DID pass a body
    # source, and what it needs to hear is that the file it named is empty.
    if ([string]::IsNullOrWhiteSpace($text)) {
        throw "-BodyFile '$path' exists but is empty (or contains only whitespace) - refusing to post a verdict with no text. Write the review body to that path before calling, or pass the text via -Body."
    }
    return $text
}

# The defect this exists to stop: a stale verdict body published under a different action,
# even though the -BodyFile it came from exists.
#
# A missing -BodyFile is not the hazard: Read-BodyFile above throws on a missing path, and
# scripts/tests/gh-reviewer-bodyfile.tests.ps1 asserts exit 2 with no publish for that case.
# The hazard is a body file that EXISTS but holds an earlier round's text. A reviewer that
# reuses a conventional body-file path and writes its new verdict somewhere else hands this
# script the previous round's body - for example a `CHANGES_REQUESTED` verdict with its
# blocking finding - while asking it to post `--approve`. Add-ReviewSessionStamp at the bottom
# of Invoke-GhReviewerMain then stamps that stale text with the current session, so the
# published review differs from the earlier one only in its session line. No cache or default
# body exists anywhere in this file; the stale text comes only from the file handed in. Every
# other check here passes, correctly, because each asks a question whose answer is genuinely
# fine: the file exists, it is not empty, it is not itself a path, the identity is right, the
# session is not the claim holder.
#
# Nothing here can know which file the caller MEANT. What it can know is that the text it is
# holding contradicts the verdict it was told to post. A `review-verdict-v1` body (docs/protocol.md)
# carries its own `verdict:` line, and the stale body's said `CHANGES_REQUESTED` while -Action
# said approve. That contradiction is free to detect, needs no network call, and is decisive:
# a body declaring one verdict must never be published as another. Checking it is the difference
# between "the verdict body came from the source you named" (already true, and not enough) and
# "the verdict body says what you are actually posting".
#
# Scope, deliberately narrow, three ways:
#   - Only -Action approve and request-changes. A -Action comment is not a verdict and routinely
#     quotes other verdicts' text verbatim; enforcing there would refuse legitimate bodies.
#   - Only when the body declares a verdict at all. Plenty of real bodies have no such line
#     (a one-line approve), and inventing a requirement for one is a different, bigger change
#     than this defect asks for - it would reject bodies that are not wrong.
#   - A body may contain SEVERAL verdict lines: a round-3 approve legitimately quotes the
#     round-2 CHANGES_REQUESTED block it is superseding. So the rule is "at least one declared
#     verdict must match the action", not "every one must" - a stale body with exactly one
#     declared verdict, the wrong one, is caught; a body that both quotes the
#     old verdict and declares the new one passes, which is the behavior real reviewers need.
function Get-DeclaredVerdicts([string]$text) {
    if ([string]::IsNullOrWhiteSpace($text)) { return @() }
    $found = New-Object System.Collections.Generic.List[string]
    foreach ($line in ($text -split "`r`n|`n|`r")) {
        # Tolerates the real shapes seen on GitHub: the line sits inside a ```yaml fence, may be
        # indented, and may be wrapped in markdown emphasis or backticks by a reviewer writing
        # prose around it. Value is normalized so APPROVE/approved/`APPROVED` all compare equal.
        # Only the first word after the colon is the verdict. Cloud reviewers write
        # "Verdict: approve at head <sha>." and "**Verdict: approve** at head `<sha>`"; taking the
        # whole rest of the line read those as "APPROVE AT HEAD ..." and refused the publish (exit 2).
        if ($line -match '^\s*[`*_>\s]*verdict\s*:[\s`*_"'']*([A-Za-z][A-Za-z_-]*)') {
            $value = $Matches[1]
            if ($value) {
                # Parenthesized and assigned first, deliberately: an inline
                # `$found.Add($v.ToUpperInvariant() -replace '-','_')` is parsed as a
                # THREE-argument Add call, not as one argument built by -replace, and fails at
                # runtime with "cannot find an overload for Add and the argument count 2".
                $normalized = ($value.ToUpperInvariant() -replace '-', '_')
                $found.Add($normalized)
            }
        }
    }
    return @($found)
}

# The verdict names each -Action is allowed to publish. Both spellings are accepted on purpose:
# docs/protocol.md's schema says APPROVED, and real reviewer bodies in this project write
# `verdict: APPROVE` (the corrective round-3 body of that incident does). A check that refused half
# the spellings actually in use would be a new false-positive source, not a safety gain.
function Get-VerdictsAllowedForAction([string]$action) {
    switch ($action) {
        "approve" { return @("APPROVE", "APPROVED") }
        "request-changes" { return @("CHANGES_REQUESTED", "REQUEST_CHANGES", "REQUESTED_CHANGES") }
        default { return @() }
    }
}

# Never prints, logs, or returns the token itself (AC-1). This is defense in depth on top of
# "never pass it as an argument, never write it to a file" - `gh`'s own error text should
# never contain the token it was just handed via GH_TOKEN, but redacting it out of anything
# this script echoes back costs nothing and removes the need to trust that assumption.
function Protect-Secret([string]$text) {
    if ([string]::IsNullOrEmpty($script:Token) -or [string]::IsNullOrEmpty($text)) { return $text }
    return $text -replace [regex]::Escape($script:Token), "<redacted>"
}

# The fix for the bug this script exists to prevent (see the header comment for the full
# story). Two properties make this robust the way the old manual procedure was not:
#
#   1. -Raw always returns ONE [string], for a file with any number of lines (0, 1, or many).
#      The old procedure's bug existed only because Get-Content's return type silently changes
#      shape ([string] vs [string[]]) depending on line count, and the code downstream assumed
#      one shape. Splitting that single string ourselves, unconditionally, on our own regex
#      means no code path here ever depends on Get-Content's line-count-dependent behavior.
#   2. `-match` below is only ever applied to a single already-known-scalar $line inside a
#      foreach loop - never to the whole multi-line blob. Scalar `-match` returning [bool] and
#      populating $Matches is exactly the behavior this function wants at that point; the old
#      bug came from applying array-filter semantics to what could turn out to be a scalar,
#      not from `-match` itself.
function Read-ReviewerToken([string]$path) {
    if (-not (Test-Path -LiteralPath $path)) {
        throw "secret file not found: $path (expected a line 'GH_TOKEN=...' - see docs/SECRETS.md)"
    }

    $raw = Get-Content -LiteralPath $path -Raw -Encoding UTF8

    # Strip a UTF-8 BOM if it survived as a literal leading character. Get-Content -Encoding
    # UTF8 usually strips it already; this is cheap insurance for a file saved by a different
    # tool/editor that left it in.
    if ($raw.Length -gt 0 -and [int]$raw[0] -eq 0xFEFF) { $raw = $raw.Substring(1) }

    $lines = $raw -split "`r`n|`n|`r"
    $token = $null
    foreach ($line in $lines) {
        $trimmed = $line.Trim()
        if (-not $trimmed -or $trimmed.StartsWith("#")) { continue }
        if ($trimmed -match '^GH_TOKEN\s*=\s*(.*)$') {
            $value = $Matches[1].Trim()
            # Strip one layer of matching surrounding quotes, if present.
            if ($value.Length -ge 2 -and (
                    ($value[0] -eq '"' -and $value[$value.Length - 1] -eq '"') -or
                    ($value[0] -eq "'" -and $value[$value.Length - 1] -eq "'")
                )) {
                $value = $value.Substring(1, $value.Length - 2)
            }
            $token = $value
            break
        }
    }

    if ([string]::IsNullOrWhiteSpace($token)) {
        throw "no 'GH_TOKEN=...' line found (or its value was empty) in $path - see docs/SECRETS.md"
    }
    return $token
}

# `gh api ... --include` prints the HTTP status line and response headers, a blank line, then
# the body - the same shape curl -i produces. Splitting on the first blank line, rather than
# assuming a fixed number of header lines, is what makes this independent of exactly which
# headers GitHub decides to send back.
function Split-GhIncludeOutput([string]$raw) {
    $lines = $raw -split "`r`n|`n"
    $blankIdx = -1
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i].Trim() -eq "") { $blankIdx = $i; break }
    }
    if ($blankIdx -lt 0) {
        return [pscustomobject]@{ Headers = @{}; Body = ($lines -join "`n") }
    }
    $headers = @{}
    for ($i = 0; $i -lt $blankIdx; $i++) {
        if ($lines[$i] -match '^([A-Za-z0-9-]+):\s*(.*)$') { $headers[$Matches[1]] = $Matches[2].Trim() }
    }
    $bodyText = ($lines[($blankIdx + 1)..($lines.Count - 1)] -join "`n")
    return [pscustomobject]@{ Headers = $headers; Body = $bodyText }
}

# GitHub's own format for this header is "YYYY-MM-DD HH:MM:SS UTC" (confirmed against a
# real value: "2026-11-08 02:59:56 UTC"). Trimming a trailing "UTC" and
# parsing the rest as an invariant-culture, assume-universal timestamp avoids relying on
# [datetime]::Parse recognizing the "UTC" word itself, which is not guaranteed across hosts.
function ConvertTo-ExpirationDate([string]$raw) {
    $s = $raw.Trim() -replace '\s*UTC$', ''
    $style = [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal
    return [datetime]::Parse($s, [System.Globalization.CultureInfo]::InvariantCulture, $style)
}

# Single call does double duty for AC-2 (identity) and AC-5 (expiration): both come off the
# same `gh api user --include` response, so there is exactly one place that reads the
# expiration header, matching AC-5's "read from the header, not stored in code" - nothing
# here ever hardcodes a date.
function Get-IdentityInfo {
    $r = Invoke-Gh -GhExe $script:GhExe -GhArgs @("api", "user", "--include")
    if ($r.ExitCode -ne 0) {
        Deny "identity check failed: 'gh api user' returned exit $($r.ExitCode). This usually means the token is invalid, revoked, or expired. Details: $(Protect-Secret "$($r.Output) $($r.StdErr)")"
    }

    $parsed = Split-GhIncludeOutput $r.Output
    $login = $null
    try {
        $bodyJson = $parsed.Body | ConvertFrom-Json
        $login = $bodyJson.login
    }
    catch {
        throw "could not parse 'gh api user' response as JSON: $($_.Exception.Message)"
    }
    if ([string]::IsNullOrWhiteSpace($login)) {
        throw "'gh api user' response had no 'login' field - unexpected response shape."
    }

    $expHeaderName = @($parsed.Headers.Keys) | Where-Object { $_ -ieq "Github-Authentication-Token-Expiration" } | Select-Object -First 1
    $expirationDate = $null
    if ($expHeaderName) {
        try {
            $expirationDate = ConvertTo-ExpirationDate $parsed.Headers[$expHeaderName]
        }
        catch {
            Write-Warning "could not parse Github-Authentication-Token-Expiration header value '$($parsed.Headers[$expHeaderName])': $($_.Exception.Message)"
        }
    }

    return [pscustomobject]@{ Login = $login; ExpirationDate = $expirationDate }
}

# AC-4: for a private repo, GitHub's API returns 404 (not 403) to a token with no access - the
# same response as "this repo does not exist", by design, so it never confirms a private
# repo's existence to someone who can't see it. `gh api repos/{owner}/{repo}` succeeding is
# therefore a reliable "this identity can at least read the repo" signal without needing the
# elevated permission the collaborators-listing endpoint would require.
function Test-AccessToRepo([string]$repo) {
    $r = Invoke-Gh -GhExe $script:GhExe -GhArgs @("api", "repos/$repo")
    return ($r.ExitCode -eq 0)
}

# AC-4: before this, a typo'd -Repo (missing slash, empty, extra segment) reached
# `gh api repos/$repo` and came back as a bare 404/failure from Test-AccessToRepo -
# indistinguishable from "this exact identity genuinely has no access to a validly-shaped
# repo". Checking the shape first, before any network call, lets a malformed -Repo report as
# what it is - a usage mistake, exit 2 - instead of pretending to be a permissions REFUSAL.
# Deliberately permissive on allowed characters (GitHub owner/repo names allow alphanumerics,
# `-`, `_`, `.`; owner additionally cannot start or end with a hyphen) - this only needs to
# catch the obviously-wrong shapes (no slash, empty owner/name, extra slashes), not replicate
# GitHub's full validation.
function Test-RepoShape([string]$repo) {
    # `\z` here, not `$`: in .NET regex (non-multiline, the default), `$`
    # matches both at the absolute end of the string AND immediately before a single trailing
    # `\n` - so "owner/name`n" passed this check even though it is not a valid -Repo value.
    # Harmless today only because -Repo reaches `gh` as an array element (scripts/lib/gh.ps1's
    # Invoke-Gh), never through a shell that could act on an embedded newline - but a shape
    # check that accepts a shape it does not mean to accept is a latent bug regardless of
    # today's blast radius. `\z` matches only the true end of the string, with no exception for
    # a trailing newline.
    return $repo -match '^[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?/[A-Za-z0-9._-]+\z'
}

# Best-effort lookup of the session holding the claim on whatever issue this PR closes.
# Returns a hashtable with a Status field, never a bare $null - the previous $null-for-everything
# return conflated two different things under one value: "checked, and legitimately nobody holds
# this issue" and "could not check at all". A fail-open default is fine for the first and was silently applying to the second too,
# which let the self-approval refusal below be defeated for free by anything that made the
# lookup itself fail (a `gh` hiccup, a malformed comment, a transient API error) - no different
# in effect from an attacker inducing that failure on purpose, except nothing recorded that it
# had happened. Three statuses, always one of exactly these:
#
#   'Found'        - a live claim holder was read off a linked issue. @{ IssueNumber; Agent }
#                    are populated.
#   'NoClaim'      - every `gh` call needed to answer the question succeeded, and none of the
#                    PR's linked issues (zero or more) has a live claim comment on it. This is
#                    the legitimate "nothing to compare against" case BEST-EFFORT IS THE
#                    CONTRACT (below) is about - still not a refusal.
#   'LookupFailed' - at least one `gh` call needed to answer the question did NOT succeed (bad
#                    exit code, malformed JSON, an exception), so the question was never
#                    actually answered; that is not the same fact as 'NoClaim'.
#
# The decision, and the price of each option considered for 'LookupFailed':
#   - Refuse (fail-closed) - would extend the claim parser's fail-closed direction (quoted in
#     scripts/lib/claim-holder.ps1's header: "fail-open is not an acceptable default") from the
#     comment-parsing predicates to this whole-lookup case too. Rejected here specifically,
#     because the failure surface is different in kind: those predicates fail on adversarial or
#     ambiguous COMMENT TEXT already fetched; this lookup fails on the `gh` CALLS themselves -
#     network blips, GitHub rate limits, a stale token on the machine running the reviewer - none
#     of which the PR under review controls. Refusing here would block real, uninvolved PRs on
#     infrastructure the reviewer doesn't own, which is exactly the cost BEST-EFFORT IS THE
#     CONTRACT (below) already named as unacceptable for the narrower "no comments" case; it
#     applies with more force here because a whole-lookup failure is more likely transient than a
#     single bad comment is.
#   - Silent skip (the former behavior) - zero signal, indistinguishable from 'NoClaim'. This
#     is the one option positively ruled out: it is what let earlier bypasses go unnoticed until
#     someone read the code, not merely a theoretical gap.
#   - Warn, proceed (chosen) - matches the existing precedent two lines below this function's
#     caller for an unset $ReviewerAgent: a verdict still posts (no PR is blocked on tooling it
#     doesn't control), but a distinct, greppable `Write-Warning` names the fact that the
#     self-approval check could not run, rather than staying silent about it the way 'NoClaim'
#     legitimately does. Price: a session that wants to defeat the refusal can still do so by
#     making this lookup fail (same ceiling `Test-SameSessionAgent`'s header already documents
#     for a forged `$env:ANWISA_AGENT`) - but it now leaves a visible trace on every occurrence;
#     it does not claim to make the bypass impossible.
#
# The backstop for everything this still misses is scripts/self-approval-notice-check.ps1, which (Historical: tag anwisa-2.x-final.)
# reads the same two facts back off a PR AFTER the fact, from the stamp this script writes. A
# refusal here is still reserved for the one case that is positively known: the reviewer's own
# declared session name is character-for-character the session that claimed the issue.
#
# Also returns the PR's CURRENT head sha, so the one `gh pr view` call this
# function already makes doubles as the source for the rfg-review-head: stamp every verdict now
# carries - no second `gh pr view` invocation is added just to learn the head. Called
# unconditionally for every -Action now (not just approve): request-changes and
# comment verdicts get a trustworthy head stamp too, even though only the self-approval check
# below still reads IssueNumber/Agent and only for -Action approve.
function Get-ClaimHolderForPr {
    param([string]$Repo, [int]$PR)

    try {
        if ($script:RestOnly) {
            # -TokenFromProxy: REST has no closingIssuesReferences, so the closing
            # keywords in the PR's own title and body name the issues instead.
            $prResult = Invoke-Gh -GhExe $script:GhExe -GhArgs @("api", "repos/$Repo/pulls/$PR")
            if ($prResult.ExitCode -ne 0) { return @{ Status = 'LookupFailed' } }
            $prJson = $prResult.Output | ConvertFrom-Json
            $headSha = if ($prJson.head) { [string]$prJson.head.sha } else { "" }
            $prAuthor = if ($prJson.user) { [string]$prJson.user.login } else { "" }
            if ($script:ReviewerApp) {
                # Sortie owns claims; its PR session stamp replaces the retired issue-comment
                # claim protocol. The reviewer App deliberately has no Issues permission.
                $agent = [string](Get-ImplementerSessionAgent -Body $prJson.body)
                return @{ Status = $(if ($agent) { 'Found' } else { 'NoClaim' }); IssueNumber = 0;
                    Agent = $agent; HeadSha = $headSha; BaseSha = [string]$prJson.base.sha;
                    PrAuthor = $prAuthor; HolderAuthor = $prAuthor }
            }
            $issueNumbers = @(Get-ClosingIssueNumbersFromText -Text "$($prJson.title)`n$($prJson.body)" -Repo $Repo)
        }
        else {
            $prResult = Invoke-Gh -GhExe $script:GhExe -GhArgs @("pr", "view", "$PR", "--repo", $Repo, "--json", "closingIssuesReferences,headRefOid,author")
            if ($prResult.ExitCode -ne 0) { return @{ Status = 'LookupFailed' } }
            $prJson = $prResult.Output | ConvertFrom-Json
            $headSha = $prJson.headRefOid
            $prAuthor = if ($prJson.author) { [string]$prJson.author.login } else { "" }
            $issueNumbers = @(Get-ClosingIssueNumbers -PrJson $prJson)
        }

        $anyIssueLookupFailed = $false
        foreach ($n in $issueNumbers) {
            if ($script:RestOnly) {
                # One JSON object per line, reshaped to what `gh issue view --json comments` gives.
                $issueResult = Invoke-Gh -GhExe $script:GhExe -GhArgs @("api", "repos/$Repo/issues/$n/comments", "--paginate", "--jq", '.[] | {id, body, url: .html_url, author: {login: .user.login}} | tojson')
                if ($issueResult.ExitCode -ne 0) { $anyIssueLookupFailed = $true; continue }
                $comments = @(([string]$issueResult.Output) -split "`r?`n" | Where-Object { $_.Trim() } | ForEach-Object { $_ | ConvertFrom-Json })
            }
            else {
                $issueResult = Invoke-Gh -GhExe $script:GhExe -GhArgs @("issue", "view", "$n", "--repo", $Repo, "--json", "comments")
                if ($issueResult.ExitCode -ne 0) { $anyIssueLookupFailed = $true; continue }
                $issueJson = $issueResult.Output | ConvertFrom-Json
                # ForEach-Object before @(): Windows PowerShell 5.1's ConvertFrom-Json collapses a
                # 2+ element JSON array into a single pipeline object.
                $comments = @($issueJson.comments | ForEach-Object { $_ })
            }
            $agent = Get-ClaimHolderAgent -Comments $comments
            if ($agent) {
                $holderComment = Find-ClaimHolderComment -Comments $comments
                $holderAuthor = if ($holderComment -and $holderComment.author) { [string]$holderComment.author.login } else { "" }
                return @{ Status = 'Found'; IssueNumber = $n; Agent = $agent; HeadSha = $headSha; PrAuthor = $prAuthor; HolderAuthor = $holderAuthor }
            }
        }
        if ($anyIssueLookupFailed) { return @{ Status = 'LookupFailed'; HeadSha = $headSha; PrAuthor = $prAuthor } }
        return @{ Status = 'NoClaim'; HeadSha = $headSha; PrAuthor = $prAuthor }
    }
    catch {
        return @{ Status = 'LookupFailed' }
    }
}

# The calling session's identity read from the PROCESS TABLE, not from
# $env:ANWISA_AGENT (which the caller sets itself and can set to anything). Every session registers
# its own top-level process under its agent id (docs/roles/worker.md, Startup), so a registered
# record for the claim holder's agent id sitting anywhere in this process's ancestry means the
# holder's own session is the one posting - whatever name it declares.
function Get-CallerAncestorProcesses {
    $result = @()
    try {
        $cur = [int]$PID
        for ($i = 0; $i -lt 32 -and $cur -gt 0; $i++) {
            $proc = Get-Process -Id $cur -ErrorAction SilentlyContinue
            if ($proc) { $result += [pscustomobject]@{ Pid = $cur; StartTicks = $proc.StartTime.Ticks } }
            $cim = Get-CimInstance -ClassName Win32_Process -Filter "ProcessId=$cur" -ErrorAction Stop
            if (-not $cim -or [int]$cim.ParentProcessId -eq $cur) { break }
            $cur = [int]$cim.ParentProcessId
        }
    }
    catch { }
    return $result
}

function Get-RegisteredAgentIdsInCallerAncestry {
    param([string]$RepoRoot)
    $ancestors = @(Get-CallerAncestorProcesses)
    if ($ancestors.Count -eq 0) { return @() }
    $ids = @()
    foreach ($rec in @(Get-OwnedProcessRecords -RepoRoot $RepoRoot)) {
        foreach ($a in $ancestors) {
            if ([int]$rec.pid -eq [int]$a.Pid -and [int64]$rec.startTimeTicks -eq [int64]$a.StartTicks -and $rec.agentId) { $ids += [string]$rec.agentId }
        }
    }
    return @($ids | Select-Object -Unique)
}

function Invoke-ReviewAction {
    param([string]$Action, [string]$Repo, [int]$PR, [string]$Body, [string]$CommitId = "", [switch]$PinComment)

    $flag = switch ($Action) {
        "approve" { "--approve" }
        "request-changes" { "--request-changes" }
        "comment" { "--comment" }
    }

    $ghArgs = @("pr", "review", "$PR", "--repo", $Repo, $flag)
    if (($script:RestOnly -and $Action -ne "approve") -or $PinComment) {
        # The REST API supports proxy credentials and comments tied to an explicit commit.
        $ghArgs = @("api", "-X", "POST", "repos/$Repo/pulls/$PR/reviews", "-f", "event=$(if ($Action -eq 'request-changes') { 'REQUEST_CHANGES' } else { 'COMMENT' })")
        if (-not [string]::IsNullOrWhiteSpace($CommitId)) { $ghArgs += @("-f", "commit_id=$CommitId") }
    }
    if ($Action -eq "approve") {
        # `gh pr review` cannot name the commit, so it would attach the approval
        # to whatever the head is at posting time. The reviews API with `commit_id` pins it to the
        # sha the reviewer examined (a sha that is no longer the head is rejected by GitHub too).
        if ([string]::IsNullOrWhiteSpace($CommitId)) { Deny "approve without a reviewed commit sha is not posted." }
        $ghArgs = @("api", "-X", "POST", "repos/$Repo/pulls/$PR/reviews", "-f", "event=APPROVE", "-f", "commit_id=$CommitId")
    }
    $tmp = $null
    try {
        if (-not [string]::IsNullOrWhiteSpace($Body)) {
            # --body-file, not --body <string>: the review text can be multi-line and can
            # itself contain quotes - a temp file sidesteps shell quoting/escaping entirely.
            $tmp = [System.IO.Path]::GetTempFileName()
            [System.IO.File]::WriteAllText($tmp, $Body, (New-Object System.Text.UTF8Encoding $false))
            if ($ghArgs[0] -eq "api") { $ghArgs += @("-F", "body=@$tmp") } else { $ghArgs += @("--body-file", $tmp) }
        }
        $r = Invoke-Gh -GhExe $script:GhExe -GhArgs $ghArgs
    }
    finally {
        if ($tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    }

    if ($r.ExitCode -ne 0) {
        Deny "'gh pr review'/reviews API failed (exit $($r.ExitCode)): $(Protect-Secret "$($r.Output) $($r.StdErr)")"
    }
    return $r.Output
}

# Sweep away per-PID GH_CONFIG_DIR directories that an EARLIER invocation left behind, before
# this one creates its own.
#
# Why this is needed on top of the `finally` cleanup in Invoke-GhReviewerMain below. That
# `finally` is correct and covers every exit path the PROCESS itself can take - success, a
# REFUSAL, an unhandled exception. It cannot cover the one path where no PowerShell code runs at
# all: the process being killed (Stop-Process, a reaped agent session, a host reboot, a CI job
# cancelled mid-review). With the `finally` alone, the directory count went from 41 back up to
# 260 in eight days - empirical proof that abnormal termination, not the normal
# paths, is where these come from. A process cannot clean up after being killed; the only design
# that closes this is the NEXT invocation cleaning up after the previous one, which is what this
# function does. It is the same self-healing shape the `finally` comment below already assumed
# ("a directory that survives one call is caught by the next one's own cleanup") - that sentence
# described an intent no code implemented until now.
#
# What it will and will not delete, deliberately narrow because $Root is a SECRETS directory
# (%LOCALAPPDATA%\agent-secrets, holding reviewer.env alongside these):
#
# - Directories only. `reviewer.env` and any other file in $Root is never even a candidate -
#   -Directory is the enumeration filter, not a check applied afterwards that a later edit could
#   drop. Two token files in that directory must survive untouched: the reviewer's own, and a second one belonging to another product. Neither is
#   named here beyond `reviewer.env`, because this repository's harness canon forbids the other
#   product's name in docs/scripts - the test suite covers both files under neutral placeholder
#   names, since what is under test is "a FILE is never a candidate", not any particular name.
# - Name must match `gh-reviewer-config-<digits>` EXACTLY. A bare, un-suffixed
#   `gh-reviewer-config` is therefore skipped: it predates the per-PID scheme, its owner is
#   unknown and something may still read it, so this sweep has no basis to delete it.
# - The current process's own directory is skipped - this runs BEFORE $configDir is created, but
#   an explicit skip means a future caller that reorders the two cannot make this delete the
#   directory the call is about to use.
# - A PID that still resolves to a running process is skipped. PID reuse makes this conservative
#   in one direction only: an unrelated live process holding a recycled PID means one stale
#   directory survives this sweep and is collected by a later one. The opposite error - deleting
#   the config directory of a reviewer call running right now in another process - is the one
#   that would actually break something, and this check is what prevents it.
#
# Best effort throughout: a directory locked by an AV scanner must not turn a review into a
# failure. Returns the paths it removed, which is what the Pester cases assert on.
function Clear-StaleGhReviewerConfigDirs {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Root
    )

    $removed = @()
    if ([string]::IsNullOrWhiteSpace($Root) -or -not (Test-Path -LiteralPath $Root)) { return $removed }

    $candidates = @()
    try {
        $candidates = @(Get-ChildItem -LiteralPath $Root -Directory -ErrorAction Stop)
    }
    catch {
        return $removed
    }

    foreach ($dir in $candidates) {
        if ($dir.Name -notmatch '^gh-reviewer-config-(\d+)$') { continue }

        # TryParse, not [int]$Matches[1]: the regex accepts a digit
        # run of any length, and a cast would THROW on one that overflows Int32 - turning a
        # directory nobody can explain into a failed review, which is exactly what this function's
        # header promises it will never do. A run too long to be an Int32 is not a PID any OS
        # issued, so failing to parse means "leave it alone", the same conservative answer this
        # function gives for every other entry it cannot positively identify as collectable.
        $dirPid = 0
        if (-not [int]::TryParse($Matches[1], [ref]$dirPid)) { continue }
        if ($dirPid -eq $PID) { continue }
        if (Get-Process -Id $dirPid -ErrorAction SilentlyContinue) { continue }

        Remove-Item -LiteralPath $dir.FullName -Recurse -Force -ErrorAction SilentlyContinue
        if (-not (Test-Path -LiteralPath $dir.FullName)) { $removed += $dir.FullName }
    }

    return $removed
}

# The whole procedure, as a function returning an exit code instead of calling `exit` itself -
# same shape as scripts/pr-overlap-gate.ps1's Invoke-PROverlapGateMain and the old claim
# script's main function. Two reasons this shape exists instead of the plain top-level try/catch this file used to have:
#
# - `exit` inside a function called from a Pester `It` block terminates the WHOLE test host
#   process, not just the mock scenario under test - so a function meant to be dot-sourced and
#   unit-tested cannot call it. Returning an int and letting the one real entry point below
#   translate it to `exit` keeps the CLI contract (0/1/2, see the header comment) identical
#   while making the logic callable in-process.
# - scripts/tests/gh-reviewer.tests.ps1, scripts/tests/gh-reviewer-bodyfile.tests.ps1 and
#   scripts/tests/gh-reviewer-self-approval.tests.ps1 (Pester, `Mock Invoke-Gh`) all dot-source
#   this file and call this function directly, many times, with different arguments - no PATH
#   shim, no child process per scenario (gate-canon.md Rule 1 item 2 / Rule 2). Before this, none of the three could use Pester+Mock at all - each said so
#   in its own header - because this file had no in-process seam; every scenario paid for a
#   fresh child `powershell.exe`/`pwsh` process instead. Parameter names and defaults below are
#   unchanged from the top-level param block above; [ValidateSet]/[Mandatory] are repeated here
#   (not inherited from it) because a caller dot-sources the file - which only runs the
#   top-level param block once, at dot-source time, satisfied by whatever placeholder values the
#   test harness passes in (see this file's own bottom guard) - and then calls THIS function
#   directly, so this function's own parameter attributes are what actually constrain each
#   individual scenario's arguments (AC-3's "-Action outside the ValidateSet is refused" case
#   depends on this: it calls Invoke-GhReviewerMain with -Action "merge" directly).
function Invoke-GhReviewerMain {
    param(
        [Parameter(Mandatory = $true)]
        [ValidateSet("approve", "request-changes", "comment")]
        [string]$Action,

        [Parameter(Mandatory = $true)]
        [string]$Repo,

        [Parameter(Mandatory = $true)]
        [int]$PR,

        [string]$Body = "",
        [string]$BodyFile = "",
        [switch]$PendingCiOnly,
        [string]$PendingEvidenceRun = "",
        [switch]$CiRedFromMain,
        [int]$QuestionIssue = 0,
        [string]$ReviewedSha = "",
        [string]$ExpectedLogin = "",
        [int]$WarnDays = 14,
        [string]$SecretPath,
        [string]$GhConfigDir,
        [string]$GhPath,
        [switch]$TokenFromEnv,
        [switch]$TokenFromProxy,
        [switch]$TokenFromApp,
        [string]$ReviewerAgent = (Get-AnwisaEnv -Name 'ANWISA_AGENT'),
        [string]$ReviewerModel = (Get-AnwisaEnv -Name 'ANWISA_AGENT_MODEL')
    )

    $script:Token = $null
    # REST-only reads and posts (see -TokenFromProxy).
    $script:RestOnly = [bool]($TokenFromProxy -or $TokenFromApp)
    $script:ReviewerApp = [bool]$TokenFromApp

    try {
        Set-GhOutputEncoding
        $script:GhExe = Resolve-GhExe -GhPath $GhPath

        # AC-4: cheap, no-network check before anything else touches the secret file
        # or `gh` - a malformed -Repo is a usage mistake (exit 2), not something worth spending a
        # secret-file read and a round-trip to discover as an opaque "no access" REFUSAL.
        if (-not (Test-RepoShape $Repo)) {
            throw "-Repo '$Repo' does not look like 'owner/name' - pass the exact GitHub repo slug (e.g. 'example/project')."
        }

        # -PendingCiOnly only means anything on a COMMENTED verdict - APPROVED/
        # CHANGES_REQUESTED are decisive on their own and the PR route never looks
        # for the marker on either of those states (Get-LatestCiOnlyPendingReviewAtHead only
        # matches state='COMMENTED'). A no-op switch on the wrong action is a caller mistake worth
        # catching here rather than posting a verdict with a marker nothing will ever read.
        if ($PendingCiOnly -and $Action -ne "comment") {
            throw "-PendingCiOnly only applies to -Action comment (scripts/lib/review-verdict.ps1's Get-LatestCiOnlyPendingReviewAtHead only looks for the marker on a COMMENTED verdict) - -Action was '$Action'."
        }

        if ($PendingEvidenceRun -and ($PendingEvidenceRun -cnotmatch '\A[1-9][0-9]*\z' -or
                $Action -ne 'comment' -or $PendingCiOnly -or $CiRedFromMain -or $QuestionIssue -ne 0 -or
                [string]::IsNullOrWhiteSpace($ReviewedSha))) {
            throw "-PendingEvidenceRun requires a numeric run ID, -ReviewedSha and a plain -Action comment."
        }

        if ($CiRedFromMain -and ($Action -ne "comment" -or $PendingCiOnly -or $QuestionIssue -gt 0)) {
            throw "-CiRedFromMain only applies to a plain -Action comment; it is a different verdict from -PendingCiOnly and -QuestionIssue - -Action was '$Action'."
        }

        if ($QuestionIssue -lt 0 -or ($QuestionIssue -gt 0 -and $Action -ne "comment")) {
            throw "-QuestionIssue only applies to -Action comment with a positive issue number (the question verdict is a COMMENTED review naming a question issue) - -Action was '$Action', -QuestionIssue was $QuestionIssue."
        }
        if ($QuestionIssue -gt 0 -and $PendingCiOnly) {
            throw "-QuestionIssue and -PendingCiOnly are different verdicts - post them as two separate comments."
        }

        # Resolve -Body/-BodyFile into the one literal string that will
        # become the posted verdict text, refusing anything ambiguous before any network call
        # happens - a bad body is a usage/config problem, not something worth spending a `gh api`
        # round-trip (and a secret-file read) to discover.
        if (-not [string]::IsNullOrWhiteSpace($BodyFile) -and -not [string]::IsNullOrWhiteSpace($Body)) {
            throw "-Body and -BodyFile are mutually exclusive - pass literal review text via -Body, or a file to read via -BodyFile, not both."
        }

        if (-not [string]::IsNullOrWhiteSpace($BodyFile)) {
            $Body = Read-BodyFile $BodyFile
        }
        elseif (Test-BodyLooksLikeExistingFile $Body) {
            Deny "-Body '$Body' is the path of a file that exists on this machine, on a single line with no line breaks - that is never real review text, it is what happens when a caller means -BodyFile '$Body' but passes -Body instead (this exact mistake once silently ate three review verdicts' content, gate green throughout). Pass -BodyFile to read the file's content, or pass the actual review text via -Body."
        }

        if ($Action -in @("request-changes", "comment") -and [string]::IsNullOrWhiteSpace($Body)) {
            throw "-Body is required for -Action $Action (or pass -BodyFile instead) - GitHub's review API rejects an empty body for this verdict."
        }

        # The marker is appended here, script-emitted, after the
        # reviewer's own text is required to be non-empty above - -PendingCiOnly is additive to a
        # real review body, never a substitute for one.
        if ($QuestionIssue -gt 0) {
            $Body = Add-ReviewQuestionMarker -Body $Body -IssueNumber $QuestionIssue
        }
        if ($PendingCiOnly) {
            $Body = Add-CiOnlyPendingMarker -Body $Body
        }
        if ($PendingEvidenceRun) {
            # Triage counts this prefix even when the body has text after it.
            $startsWithRejection = $Body.StartsWith('verdict: CHANGES_REQUESTED', [StringComparison]::Ordinal)
            if ($startsWithRejection -or (Get-DeclaredVerdicts $Body) -contains 'CHANGES_REQUESTED') {
                throw "An evidence deferral body cannot declare CHANGES_REQUESTED."
            }
            $Body = Add-PendingEvidenceRunMarker -Body $Body -RunId $PendingEvidenceRun
        }
        if ($CiRedFromMain) {
            $Body = Add-CiRedFromMainMarker -Body $Body
        }

        # Refuse a body whose own declared verdict contradicts the verdict being
        # posted - the defect where a stale round-2 CHANGES_REQUESTED body was
        # published under --approve. Full diagnosis and the reasoning behind this check's
        # deliberately narrow scope are at Get-DeclaredVerdicts above; read that before
        # changing anything here. Placed with the other body checks, before the secret file is
        # read and before any `gh` call: a body that contradicts its own action is a caller
        # mistake, catchable with no network round-trip, and the whole point is that nothing
        # reaches GitHub.
        $allowedVerdicts = Get-VerdictsAllowedForAction $Action
        if ($allowedVerdicts.Count -gt 0) {
            $declaredVerdicts = Get-DeclaredVerdicts $Body
            if ($declaredVerdicts.Count -gt 0) {
                $matched = @($declaredVerdicts | Where-Object { $allowedVerdicts -contains $_ })
                if ($matched.Count -eq 0) {
                    $source = if (-not [string]::IsNullOrWhiteSpace($BodyFile)) { "-BodyFile '$BodyFile'" } else { "-Body" }
                    throw "the review body from $source declares 'verdict: $($declaredVerdicts -join "', 'verdict: ")' but -Action is '$Action' (which publishes $($allowedVerdicts -join '/')). Refusing to post a verdict whose own text contradicts it - this has happened before: a body file left over from the previous round was passed by mistake, and an APPROVED review was published carrying the earlier CHANGES_REQUESTED text, blocking finding and all. Check that the path you passed is the body you just wrote, not a previous round's."
                }
            }
        }

        # Docs/protocol.md and docs/roles/reviewer.md make a machine-parseable
        # `rfg-remediation: FIX_CODE|RETRY_REVIEW|FIX_ENV` stamp REQUIRED on every
        # CHANGES_REQUESTED verdict - without it, the PR route fails closed to
        # NEEDS_TRIAGE (correct, but the cost lands on a human noticing later, not on the
        # reviewer one second before posting). This is a usage/config check, same tier as the
        # -Body-required check just above: no network call needed to catch a reviewer who
        # forgot the stamp.
        if ($Action -eq "request-changes") {
            $remediation = Get-ReviewRemediation -Body $Body
            if (-not (Test-ValidRemediation $remediation)) {
                $validValues = (Get-ValidRemediations) -join '|'
                throw "-Body for -Action request-changes has no valid 'rfg-remediation:' stamp (docs/protocol.md, docs/roles/reviewer.md require one on every CHANGES_REQUESTED verdict; scripts/lib/review-remediation.ps1 is authoritative). Add a line 'rfg-remediation: $validValues' to the review body before requesting changes."
            }
            if ((@('UPDATE_TASK_SCOPE', 'ARCHITECTURE_REVIEW', 'OWNER_DECISION') -contains $remediation) -and -not (Get-TaskScopeEscalation -Body $Body)) {
                throw "-Body for task-scope remediation '$remediation' requires valid 'rfg-remediation-reason:' and 'rfg-remediation-evidence:' lines."
            }
        }

        # Two mutually exclusive ways to obtain the reviewer's token. -TokenFromEnv
        # (a GitHub-Actions caller's path) never touches $secretPath at all - not "try the
        # file, fall back to the env var" but a caller-stated choice (see this switch's own
        # top-of-file comment for why the distinction matters).
        $profile = Get-AnwisaRepositoryProfile -InputDirectory $env:ANWISA_REPOSITORY_INPUTS -Repo $Repo
        if ($profile.appRequired -and -not $TokenFromApp) {
            Deny 'Reviews for this repository require the reviewer App; invoke gh-reviewer.sh or pwsh-startup.py --reviewer. No PAT fallback is allowed.'
        }
        if ($TokenFromApp -and ($TokenFromEnv -or $TokenFromProxy -or $SecretPath)) {
            throw '-TokenFromApp cannot be combined with another credential source.'
        }
        if ($TokenFromEnv -and $TokenFromProxy) {
            throw "-TokenFromEnv and -TokenFromProxy are mutually exclusive - pass the one that names where the reviewer credential comes from."
        }
        if (-not $TokenFromApp -and [string]::IsNullOrWhiteSpace($ExpectedLogin)) {
            throw "-ExpectedLogin is required: pass the reviewer account login (the install's reviewer_login)."
        }
        if ($TokenFromApp) {
            $app = Get-ReviewerAppContext -Repo $Repo
            $ExpectedLogin = $app.Login
            $script:Token = $env:GH_TOKEN
            $tokenSourceDescription = 'the scoped reviewer App installation token'
            $configDir = if ($GhConfigDir) { $GhConfigDir } else { Join-Path ([System.IO.Path]::GetTempPath()) "gh-reviewer-config-$PID" }
        }
        elseif ($TokenFromProxy) {
            $configDir = if ($GhConfigDir) { $GhConfigDir } else { Join-Path ([System.IO.Path]::GetTempPath()) "gh-reviewer-config-$PID" }
            $tokenSourceDescription = "the cloud environment's api.github.com credential (-TokenFromProxy mode) - only the reviewer-only cloud environment attaches the reviewer account"
        }
        elseif ($TokenFromEnv) {
            if ([string]::IsNullOrWhiteSpace($env:GH_TOKEN)) {
                throw "-TokenFromEnv was passed but `$env:GH_TOKEN is not set. A workflow step invoking this in that mode must set it from the workflow step's own 'env:' block (GH_TOKEN: `${{ secrets.REVIEWER_GH_TOKEN }}`) - this script deliberately does not read reviewer.env in this mode."
            }
            $script:Token = $env:GH_TOKEN
            # No %LOCALAPPDATA% on a GitHub-hosted runner - isolate by PID under the
            # OS temp directory instead, same "per-PID, not a fixed path" reasoning as the
            # file-backed branch below, just rooted somewhere that exists in both environments.
            $configDir = if ($GhConfigDir) { $GhConfigDir } else { Join-Path ([System.IO.Path]::GetTempPath()) "gh-reviewer-config-$PID" }
            # Used only in error text below (identity mismatch / expiry) - -TokenFromEnv has no
            # file to point a caller at, so name the actual source instead of an undefined
            # $secretPath.
            $tokenSourceDescription = "the REVIEWER_GH_TOKEN repository secret (env var GH_TOKEN, -TokenFromEnv mode)"
        }
        else {
            $secretPath = if ($SecretPath) { $SecretPath } else { Join-Path (Get-LocalAppDataDir) "agent-secrets\reviewer.env" }
            $tokenSourceDescription = $secretPath
            # Per-PID, not a fixed "gh-reviewer-config": $env:GH_CONFIG_DIR below
            # is process-scoped, but the DIRECTORY `gh` writes hosts.yml/config.yml into was a single
            # fixed path shared by every gh-reviewer.ps1 invocation on the machine - two reviewer calls
            # running at once (two workers each finishing a PR review around the same time is ordinary,
            # not exotic) raced `gh`'s own config writes in that directory. Same class as other
            # shared-path races: nothing here
            # needs the directory's content to survive between invocations (New-Item -Force below
            # already recreates it every call, and $Token is re-read from $secretPath every time), so
            # isolating by PID is a complete fix, not a lease candidate.
            $configDir = if ($GhConfigDir) { $GhConfigDir } else { Join-Path (Get-LocalAppDataDir) "agent-secrets\gh-reviewer-config-$PID" }

            $script:Token = Read-ReviewerToken $secretPath
        }

        # Collect what earlier invocations could not clean up after
        # themselves because they were killed rather than returned from. Runs on BOTH token
        # branches above, because both create a per-PID directory that a kill leaks - the
        # -TokenFromEnv one under the OS temp directory, the file-backed one inside the secrets
        # directory. Deliberately before New-Item, so a sweep can never race this call's own
        # directory into existence-then-deletion, and outside the inner try/finally, because a
        # failure to tidy up someone else's leftovers must not be reported as this review failing
        # (Clear-StaleGhReviewerConfigDirs swallows its own errors for the same reason).
        Clear-StaleGhReviewerConfigDirs -Root (Split-Path -Parent $configDir) | Out-Null

        New-Item -ItemType Directory -Force -Path $configDir | Out-Null

        # AC-2: this script can run `&`-invoked inside a caller's own PowerShell
        # session (a coordinator's), not just as a spawned child process - environment variables
        # are process-global, not scope-local, so setting $env:GH_TOKEN/$env:GH_CONFIG_DIR below
        # mutates the CALLER's environment for the rest of that session. The old code cleared both
        # unconditionally in `finally`, which silently wiped out a caller's own pre-existing
        # GH_TOKEN/GH_CONFIG_DIR (if it had any) rather than giving them back - the caller lost its
        # own `gh` auth and found out only on its next command. Snapshotting "did it exist, and
        # what was it" before overwriting is what makes the `finally` below able to restore
        # instead of merely erase.
        $hadPriorToken = Test-Path Env:\GH_TOKEN
        $priorToken = if ($hadPriorToken) { $env:GH_TOKEN } else { $null }
        $hadPriorConfigDir = Test-Path Env:\GH_CONFIG_DIR
        $priorConfigDir = if ($hadPriorConfigDir) { $env:GH_CONFIG_DIR } else { $null }

        try {
            # AC-1: unconditional, every call, regardless of -Repo/-Action - not something a
            # future branch here could accidentally skip.
            $env:GH_CONFIG_DIR = $configDir
            # -TokenFromProxy: the session's own GH_TOKEN stays; the proxy swaps the credential.
            if (-not $TokenFromProxy) { $env:GH_TOKEN = $script:Token }

            # Installation tokens have no /user identity. The check creation response below
            # confirms the authenticated App id before any verdict is posted.
            $identity = if ($TokenFromApp) { @{ Login = $app.Login; ExpirationDate = $null } } else { Get-IdentityInfo }

            # AC-3: identity checked BEFORE expiration. An expired token that also
            # belongs to the wrong account used to report "token expired" first - technically true,
            # but the actionable problem is "wrong account", and a caller who rotated in the
            # expired-token's replacement would still be looking at the wrong identity next time.
            # Checking identity first means a wrong-account token that also happens to be expired
            # is always diagnosed as wrong-account, never masked by the expiry message.
            if ($identity.Login.ToLowerInvariant() -ne $ExpectedLogin.ToLowerInvariant()) {
                Deny "identity check failed: 'gh api user' returned '$($identity.Login)', expected '$ExpectedLogin'. Refusing to act under the wrong account - check the token in $tokenSourceDescription."
            }

            # Reachability boundary (honestly named, not silently assumed): the
            # branch right below fires only when `gh api user` already SUCCEEDED (Get-IdentityInfo
            # above would have thrown "identity check failed" otherwise, exiting before this line)
            # but the Github-Authentication-Token-Expiration header it returned already names a
            # past date. GitHub's own docs
            # (https://docs.github.com/en/authentication/keeping-your-account-and-data-secure/token-expiration-and-revocation,
            # fetched 2026-08-15: "the token is automatically revoked" at expiration, and "it can no
            # longer be used to authenticate ... API requests") say a genuinely expired token should
            # instead fail the `gh api user` call itself, landing in the identity-check-failed
            # REFUSAL above - never reaching this branch. That is documentation-level evidence, not
            # a live reproduction: no genuinely expired classic PAT was available to confirm or rule
            # out a revocation-propagation delay (a token past its listed expiration that GitHub
            # hasn't yet enforced server-side). Only a real expired token in front of this script
            # settles it either way. Kept as defense-in-depth rather than
            # deleted as confirmed-dead: the cost of a branch that never fires is one unreachable
            # code path, the cost of deleting a branch that does fire in some window is a caller
            # told "you're authenticated" while running on a token GitHub is about to cut off
            # mid-review. Do not reorder this after the identity check above - only remove or
            # rewrite this comment once a real expired token has settled the question.
            if ($identity.ExpirationDate) {
                $now = [datetime]::UtcNow
                if ($identity.ExpirationDate -le $now) {
                    Deny "reviewer token expired at $($identity.ExpirationDate.ToString('u')) - ask the owner to issue a new PAT and update $tokenSourceDescription (see docs/SECRETS.md)."
                }
                elseif ($identity.ExpirationDate -le $now.AddDays($WarnDays)) {
                    $daysLeft = [math]::Ceiling(($identity.ExpirationDate - $now).TotalDays)
                    Write-Warning "reviewer token expires $($identity.ExpirationDate.ToString('u')) (~$daysLeft day(s) left, warn threshold is $WarnDays) - remind the owner to rotate it (docs/SECRETS.md)."
                }
            }
            elseif (-not $TokenFromApp) {
                Write-Warning "'gh api user' response did not include a Github-Authentication-Token-Expiration header - cannot warn ahead of expiry. Expected for a classic PAT; if this token is not a classic PAT, AC-5's expiry check has nothing to read and will never fire."
            }

            if (-not (Test-AccessToRepo $Repo)) {
                Deny "reviewer account '$ExpectedLogin' has no access to '$Repo' ('gh api repos/$Repo' failed). Owner action: add '$ExpectedLogin' as a collaborator at https://github.com/$Repo/settings/access, then '$ExpectedLogin' must accept the invitation."
            }

            # Fetched unconditionally now, not only for -Action approve as before:
            # every verdict this script posts needs $holder.HeadSha for the rfg-review-head:
            # stamp below, and this is the one `gh pr view` call that provides it.
            $holder = Get-ClaimHolderForPr -Repo $Repo -PR $PR

            # The self-approval refusal. Only -Action approve: a request-changes or a comment from
            # the author's own session is not a gate-closing act, and refusing it would stop an
            # implementer from recording a finding on its own PR for no gain.
            # The verdict is bound to the commit the reviewer examined. The head
            # moving past it (a push after the review started, a main merge) refuses instead of
            # attaching the verdict to a commit nobody looked at.
            if ($TokenFromApp -and [string]::IsNullOrWhiteSpace($ReviewedSha)) {
                Deny '-ReviewedSha is required for every reviewer App verdict and check.'
            }
            if ($TokenFromApp -and ($holder.PrAuthor -ieq $ExpectedLogin -or -not $holder.PrAuthor)) {
                Deny 'self-approval refused: the PR author must be visible and different from the reviewer App.'
            }
            if ($Action -eq "approve" -and [string]::IsNullOrWhiteSpace($ReviewedSha)) {
                Deny "-ReviewedSha is required for -Action approve: pass the head commit you actually reviewed. An approval without it would attach to whatever the head is when this script runs."
            }
            if (-not [string]::IsNullOrWhiteSpace($ReviewedSha)) {
                if ([string]::IsNullOrWhiteSpace($holder.HeadSha)) {
                    Deny "the PR's current head could not be read, so -ReviewedSha $ReviewedSha cannot be confirmed as the head - refused (fail-closed)."
                }
                if (-not ($holder.HeadSha -ieq $ReviewedSha.Trim())) {
                    Deny "head moved: reviewed $ReviewedSha but $Repo#$PR is now at $($holder.HeadSha) - refused. Review the new head and pass it as -ReviewedSha."
                }
            }

            if ($Action -eq "approve") {
                if ($holder.Status -eq 'Found' -and (Test-SameSessionAgent -ReviewerAgent $ReviewerAgent -ClaimHolderAgent $holder.Agent)) {
                    Deny ("self-approval refused: this session declares itself as '$ReviewerAgent', which is the same session holding the claim on issue #$($holder.IssueNumber) - the issue this PR closes. The reviewer ACCOUNT ('$ExpectedLogin') being separate is not independence; independence is a property of the session, and here it is absent. Have a session with a different agent-id post the verdict; waiting will not help because this is an identity barrier, not a TTL lease. If delegating that call is blocked in your client, do not work around it - report the block to the dispatcher and leave the PR unapproved; a blocked delegation is a recorded finding, a self-approval is not.")
                }
                # Identity from the account and the process, not the environment.
                # (a) the account posting the approval must be neither the PR's author nor the
                # author of the claim comment; (b) no registered process of the claim holder may
                # sit in this call's ancestry, whatever $env:ANWISA_AGENT says.
                if ($holder.Status -eq 'Found') {
                    foreach ($other in @($holder.PrAuthor, $holder.HolderAuthor)) {
                        if (-not [string]::IsNullOrWhiteSpace($other) -and $other.ToLowerInvariant() -eq $identity.Login.ToLowerInvariant()) {
                            Deny "self-approval refused: the approving account '$($identity.Login)' is the same account that wrote this PR or holds the claim on issue #$($holder.IssueNumber). Identity here is read from the account, not from ANWISA_AGENT."
                        }
                    }
                    $ancestryIds = @(Get-RegisteredAgentIdsInCallerAncestry -RepoRoot (Split-Path -Parent $PSScriptRoot))
                    if (@($ancestryIds | Where-Object { Test-SameSessionAgent -ReviewerAgent $_ -ClaimHolderAgent $holder.Agent }).Count -gt 0) {
                        Deny "self-approval refused: this call runs inside a process registered to '$($holder.Agent)', the session holding the claim on issue #$($holder.IssueNumber) - whatever ANWISA_AGENT declares. Have a separate reviewer session post the verdict."
                    }
                }
                # 'LookupFailed' is not 'NoClaim' - the
                # lookup did not run to completion, so the self-approval check could not see the
                # holder. Fail-closed for an approve: a verdict that cannot be checked is not posted.
                if ($holder.Status -eq 'LookupFailed') {
                    Deny "claim-holder lookup failed (a 'gh pr view'/'gh issue view' call needed to find this PR's linked-issue claim holder did not succeed), so the self-approval check could not run - approve refused (fail-closed). Retry once GitHub answers; request-changes/comment are unaffected."
                }
                # An unset ANWISA_AGENT used to be a Write-Warning here, not a Deny -
                # the comment this replaced called it "not a refusal (see
                # scripts/lib/claim-holder.ps1's header for why)". That header explains the
                # comparison's honest ceiling (a lying session walks past a name match
                # regardless), not this specific case: an APPROVE that names NO session at all
                # is strictly less informative than either a name match or a name mismatch, and
                # it was live on `main`, not hypothetical - a review-required PR (2026-08-26)
                # carries an APPROVED verdict stamped exactly
                # `rfg-review-session: (unset)`, which neither this script's own refusal above
                # nor scripts/self-approval-notice-check.ps1's SELF-APPROVAL/UNATTRIBUTED (Historical: tag anwisa-2.x-final.)
                # findings caught at the time - Test-SameSessionAgent deliberately treats the
                # unknown marker as "not a match" (correct for the name comparison it does), and
                # Get-ReviewSessionAgent deliberately treats a present-but-unknown stamp as "a
                # stamp exists" (also correct in isolation), so the two correct-in-isolation
                # behaviors combined to let a verdict naming nobody pass every existing check.
                # Refusing it here closes that path for every future -Action approve. Kept as an
                # unconditional refusal independent of branch protection (a worker
                # who reads reviewer.env can still post as the reviewer account regardless of
                # what an account-level platform check does - such protection has no way to
                # see, and therefore cannot substitute for, this session-attribution requirement).
                if ([string]::IsNullOrWhiteSpace($ReviewerAgent)) {
                    Deny "ANWISA_AGENT is not set, so this approve cannot be attributed to a named session at all - refused (an APPROVE stamped 'rfg-review-session: (unset)' once passed every existing check silently). Set `$env:ANWISA_AGENT before calling this script, or have the session that is actually reviewing set it for itself. -Action request-changes/comment are unaffected - only an approve closes the gate."
                }
            }

            # Every verdict this script posts names the session that posted it. This
            # is the ONLY thing that ties a verdict on GitHub back to anything finer-grained than
            # the shared reviewer account, and it is what the post-factum notice check reads.
            $Body = Add-ReviewSessionStamp -Body $Body -Agent $ReviewerAgent

            # And WHICH MODEL reviewed. Applied unconditionally, to every
            # action, for the same reason the session stamp above is: a verdict that carries the
            # field only sometimes is a data set with a hole in exactly the rows a reader would
            # most want to explain.
            $Body = Add-ReviewerModelStamp -Body $Body -Model $ReviewerModel

            # Names the exact head commit this verdict was actually submitted
            # against, in the review BODY - which GitHub never rewrites, unlike the review's own
            # `commit_id` metadata field (see scripts/lib/review-verdict.ps1's header for the
            # empirical `commit_id` mutation this exists to survive). Best-effort: a lookup
            # failure ($holder.HeadSha absent) still posts the verdict, just without this stamp -
            # the reader (Test-ReviewStandsAtHead) then falls back to the old, mutable `commit_id`
            # comparison for it, same as any review posted before this fix existed. Refusing to
            # post over a lookup failure would block a merge for `gh`/network flakiness having
            # nothing to do with the verdict's own content, which is the opposite of what this
            # gate exists to check.
            if (-not [string]::IsNullOrWhiteSpace($holder.HeadSha)) {
                $Body = Add-ReviewHeadStamp -Body $Body -Head $holder.HeadSha
            }
            else {
                Write-Warning "could not learn the PR's current head sha ('gh pr view' lookup failed or returned none), so this verdict was posted without the rfg-review-head: stamp - every reader of the shared review-verdict predicate will fall back to the older, mutable commit_id comparison for it."
            }

            if ($QuestionIssue -gt 0) {
                # The question must point at a real, open issue - a marker naming
                # anything else would be a verdict nobody is asked to answer. The
                # issue carries no "waits for the owner" label; the PM takes the question to the
                # owner.
                $qArgs = if ($script:RestOnly) { @("api", "repos/$Repo/issues/$QuestionIssue") } else { @("issue", "view", "$QuestionIssue", "--repo", $Repo, "--json", "state,labels") }
                $qResult = Invoke-Gh -GhExe $script:GhExe -GhArgs $qArgs
                if ($qResult.ExitCode -ne 0) { Deny "-QuestionIssue $QuestionIssue could not be read on $Repo ($($qResult.Output)) - refusing a question verdict that names no verifiable issue." }
                $qIssue = $qResult.Output | ConvertFrom-Json
                if ($qIssue.state -ne "OPEN") {
                    Deny "-QuestionIssue $QuestionIssue on $Repo must be an OPEN issue (state=$($qIssue.state)) - file the question first."
                }
            }

            if ($TokenFromApp) {
                $check = Start-ReviewerAppCheck -Repo $Repo -Head $ReviewedSha -App $app
                try {
                    $supplierPolicy = $profile.policy -and $profile.ci -ne 'protection'
                    $historyBase = $null
                    $historySummary = ''
                    if ($Action -eq 'approve' -and ($supplierPolicy -or $profile.ciHistory)) {
                        # Both policy code and parser come from the controller pin.
                        $historyArgs = @('-IB', (Join-Path $PSScriptRoot 'ci-history-check.py'), '--revision', $ReviewedSha, (Get-Location).Path)
                        if ($supplierPolicy) {
                            $historyBase = $holder.BaseSha
                            if ($historyBase -cnotmatch '^[0-9a-f]{40}$') { Deny 'CI Git history policy needs the current PR base SHA.' }
                            $historyArgs += @('--templates', '--base-revision', $historyBase)
                            $historySummary = ". Pinned CI Git history policy passed for the merge with base $historyBase."
                        }
                        & python3 @historyArgs | Out-Host
                        if ($LASTEXITCODE -ne 0) { Deny 'CI Git history policy failed for the reviewed revision.' }
                    }
                    $result = Invoke-ReviewAction -Action $Action -Repo $Repo -PR $PR -Body $Body -CommitId $ReviewedSha
                    $review = $result | ConvertFrom-Json
                    $expectedState = switch ($Action) { 'approve' { 'APPROVED' }; 'request-changes' { 'CHANGES_REQUESTED' }; 'comment' { 'COMMENTED' } }
                    if ($review.user.login -ine $app.Login -or $review.commit_id -ine $ReviewedSha -or $review.state -ne $expectedState) {
                        Deny 'review response did not confirm the reviewer App, examined SHA and verdict.'
                    }
                    # Recheck after posting: a concurrent push never receives a green check.
                    $current = Get-ClaimHolderForPr -Repo $Repo -PR $PR
                    if ($current.HeadSha -ine $ReviewedSha) { Deny 'head moved while publishing the reviewer verdict.' }
                    if ($historyBase -and $current.BaseSha -cne $historyBase) { Deny 'base moved while publishing the reviewer verdict.' }
                    $conclusion = switch ($Action) { 'approve' { 'success' }; 'request-changes' { 'failure' }; 'comment' { 'action_required' } }
                    Complete-ReviewerAppCheck -Repo $Repo -Id $check -Conclusion $conclusion -Summary "Review #$($review.id): $expectedState on $ReviewedSha$historySummary"
                }
                catch {
                    # A failed/partial publication must never leave a previous green verdict
                    # as the latest check from this App on this SHA.
                    Complete-ReviewerAppCheck -Repo $Repo -Id $check -Conclusion failure -Summary 'Review publication failed; a fresh verdict is required.'
                    throw
                }
            }
            else {
                $result = Invoke-ReviewAction -Action $Action -Repo $Repo -PR $PR -Body $Body -CommitId $ReviewedSha -PinComment:([bool]$PendingEvidenceRun)
            }

            Write-Host ""
            Write-Host "OK: $Action posted on $Repo#$PR as $($identity.Login)" -ForegroundColor Green
            # AC-5: both refusal paths above run their output through Protect-Secret;
            # the success path used not to, for no reason tied to today's actual risk (`gh pr
            # review`'s own stdout never echoes the token) - fixed for symmetry so no future output
            # source on this path has to be individually audited for whether it might.
            if ($result) { Write-Host "  $(Protect-Secret $result)" -ForegroundColor Green }
        }
        finally {
            # AC-2: restore the caller's own prior value if it had one, remove the variable
            # entirely only if the caller genuinely had none - either way, nothing outside this
            # block ever sees the reviewer's GH_TOKEN/GH_CONFIG_DIR after this point, but a
            # caller's own pre-existing auth is no longer collateral damage.
            if ($hadPriorToken) { $env:GH_TOKEN = $priorToken } else { Remove-Item Env:\GH_TOKEN -ErrorAction SilentlyContinue }
            if ($hadPriorConfigDir) { $env:GH_CONFIG_DIR = $priorConfigDir } else { Remove-Item Env:\GH_CONFIG_DIR -ErrorAction SilentlyContinue }

            # $configDir (created above, per-PID under the secrets directory) is
            # never read again once this call returns - nothing here relies on its content
            # surviving between invocations (the comment at $configDir's own assignment above
            # already says so: "isolating by PID is a complete fix, not a lease candidate"), so
            # leaving it on disk after a successful or failed call was pure leak, not a deferred
            # need. Removed unconditionally, in the same `finally` that already restores
            # GH_TOKEN/GH_CONFIG_DIR, so the cleanup runs on every exit path this function has -
            # success, a REFUSAL, or an unexpected exception - not only the happy path. Best
            # effort (-ErrorAction SilentlyContinue): a locked file inside it (AV scanner, a
            # stray `gh` child process not yet exited) must never turn a completed review action
            # into a reported failure; a directory that survives one call is caught by the next
            # one's own cleanup, not left to accumulate silently the way 41 of them once did.
            if ($configDir -and (Test-Path -LiteralPath $configDir)) {
                Remove-Item -LiteralPath $configDir -Recurse -Force -ErrorAction SilentlyContinue
            }
        }

        return 0
    }
    catch {
        Write-Host ""
        $msg = Protect-Secret $_.Exception.Message
        if ($msg -like "REFUSAL: *") {
            Write-Host $msg.Substring(9) -ForegroundColor Red
            return 1
        }
        Write-Host "gh-reviewer.ps1 failed: $msg" -ForegroundColor Red
        return 2
    }
}

# Runs only when this file is executed directly (`& gh-reviewer.ps1 ...`), never when
# dot-sourced (`. gh-reviewer.ps1 -Action approve -Repo x/x -PR 0`,
# `$MyInvocation.InvocationName -eq '.'`) - the guard is what lets the three test files named
# above dot-source this file, `Mock Invoke-Gh`, and call Invoke-GhReviewerMain directly without
# also running a live top-level review attempt against real state on every dot-source. Every
# current caller (docs/roles/worker.md step 5, scripts/gh-reviewer.ps1's own header) runs this
# file as a child process, never dot-sourced, so this is not a behavior change for any of them.
if ($MyInvocation.InvocationName -ne '.') {
    exit (Invoke-GhReviewerMain -Action $Action -Repo $Repo -PR $PR -Body $Body -BodyFile $BodyFile `
            -PendingCiOnly:$PendingCiOnly -PendingEvidenceRun $PendingEvidenceRun -CiRedFromMain:$CiRedFromMain -QuestionIssue $QuestionIssue -ReviewedSha $ReviewedSha `
            -ExpectedLogin $ExpectedLogin -WarnDays $WarnDays -SecretPath $SecretPath `
            -GhConfigDir $GhConfigDir -GhPath $GhPath -TokenFromEnv:$TokenFromEnv -TokenFromProxy:$TokenFromProxy -TokenFromApp:$TokenFromApp `
            -ReviewerAgent $ReviewerAgent -ReviewerModel $ReviewerModel)
}
