#Requires -Version 7
# Label dictionary gate: a canonical, machine-checkable roster of every process
# label the harness relies on, plus a check that goes red the moment code and the real
# repository drift apart from it.
#
# ---------------------------------------------------------------------------------------------
# THE DEFECT CLASS (measured, not this file's invention). anwisa's own gate
# scripts and workflows reference process labels - `status:next`, `overlap-ok`, `needs-owner`,
# `wave:3` and the rest - as bare string literals scattered across ~20 files, with nothing
# checking that a referenced label actually exists as a real label in the repository, or that
# the repository's label set does not silently drift away from what the gates expect. "A label
# that does not exist cannot be applied": the day a gate needs
# `overlap-ok` and the label was never created, the PR it should have exempted has nothing to
# remove the red with except `--no-verify`. This is the same class of defect as a mapping
# between a path and its guarding test that is blind to a rename or a new file, and a term
# that can be swapped with nothing going red - a measuring instrument narrower
# than the thing it is supposed to measure.
#
# ---------------------------------------------------------------------------------------------
# WHAT THIS SCRIPT CHECKS. Five independent conditions against scripts/label-dictionary.json
# (AC-1's canonical dictionary, kept as data - one entry per label, its purpose, and the
# gate(s) that read it - not as prose in this file or in docs/roles/*.md):
#
#   (a) UNDECLARED REFERENCE - a label-shaped token appears, quoted, in scripts/*.ps1,
#       scripts/lib/*.ps1 or .github/workflows/*.yml (the exact scope the original
#       reproduction command used), but is not one of the dictionary's declared `labels[]`
#       entries. Two sub-patterns are recognized (see EXTRACTION below): a colon-prefixed
#       family token (`status:`, `type:`, `area:`, `wave:`, `lane:`, `debt:`, `found-by:`) is
#       matched generically, by SHAPE, so a brand-new value under one of those prefixes is
#       caught automatically, forever, without this script's own source changing. A bare
#       (non-colon) label - `blocked`, `needs-owner`, `no-issue`, `no-roadmap`, `overlap-ok`,
#       `frozen`, `digest` - cannot be told apart from ordinary English prose by shape alone
#       (this project's own comments use "blocked", "frozen" and "digest" constantly as plain
#       words, not label names), so that half is a fixed, hand-maintained vocabulary
#       ($script:KnownBareLabelWords below) - the same "declared, not inferred" trade-off
#       scripts/gate-scan-declared.json already makes for "which script is a scanning gate". A
#       genuinely new bare-word label needs one line added to that list AND a dictionary entry,
#       in the same PR that introduces it - this script cannot discover it on its own, and says
#       so in its own findings if the count of bare words ever looks suspiciously stale (it does
#       not attempt to - a false "looks stale" heuristic would be worse than silence here).
#       A THIRD extraction path, independent of both the colon-family shape and the fixed bare
#       word list, feeds condition (a): `Get-LabelMutationFlagTokens` reads the value immediately following an `--add-label`/`-AddLabel` flag
#       anywhere in a scanned file's raw text, whatever that value's text is - a retired label
#       word does not need to be re-added to `$script:KnownBareLabelWords` for a live
#       `--add-label 'blocked'` call to be caught; it only needs to appear right after one of
#       those two flags. This is deliberately narrower than "scan every quoted string for the
#       bare word" (which is what `$script:KnownBareLabelWords` still does for the words on that
#       list) - a flag-anchored scan does not collide with `blocked` appearing as an unrelated
#       status value (a run-result status in the old launcher's brief code) or inside
#       human-facing prose (scripts/gh-reviewer.ps1, scripts/verify-main-status-check.ps1), (Historical: tag anwisa-2.x-final.)
#       neither of which sits next to an `--add-label`/`-AddLabel` flag.
#
#   (b) MISSING FROM REPO - a `labels[]` entry in the dictionary does not exist as a real label
#       in the target repository (read over REST: `gh api repos/{owner}/{repo}/labels
#       --paginate`; see the REST section below for why not `gh label list`). This is the exact
#       failure this gate exists for: the dictionary can say a label exists, but the
#       tracker itself might not have caught up (or might have had it renamed/deleted by hand
#       outside this dictionary).
#
#   A third condition guards AC-5 specifically: an `excluded[]` entry (a label this project
#   deliberately does NOT create - see that section of the dictionary) that has reappeared as a
#   real label in the repository is also a finding. `excluded[]` entries are never required to
#   exist, and are never allowed to be referenced from code (any code reference to one already
#   fails condition (a), since excluded labels are not in `labels[]`); this condition catches
#   the other direction - someone recreating a retired label by hand in GitHub's own label UI,
#   bypassing this script's source-code check entirely. An entry may opt out of THIS ONE
#   condition with `"repoLabelRetained": true` (plus its own `repoLabelRetainedReason`) - a
#   deliberate, per-entry statement that the real repo label is allowed to keep existing
#   (deleting `blocked` once silently stripped it off every issue still wearing it,
#   a worse failure than an idle label). The opt-out narrows nothing else: a code reference to
#   a retained-but-excluded label still fails condition (a) exactly as before, since it is still
#   absent from `labels[]` - AND this now holds for a bare
#   word like `blocked` too, even though `blocked` itself was dropped from
#   `$script:KnownBareLabelWords` (see that removal's own comment below): condition (a)'s token
#   set is fed not only by the colon-family/bare-word quoted-span scan but also by
#   `Get-LabelMutationFlagTokens` below, which reads any value immediately following an
#   `--add-label`/`-AddLabel` flag in a file's RAW text, regardless of whether that value is one
#   of the hand-maintained bare words. A live `--add-label 'blocked'` (or `-AddLabel blocked`)
#   added to any in-scope script is therefore still an undeclared/excluded reference and still
#   fails condition (a) - `repoLabelRetained` was only ever meant to silence "the label object
#   still exists in GitHub", never "code is quietly re-wiring something to apply it again".
#
#   A fourth condition covers a gap (a)/(b) cannot see at all - confirmed live on this
#   repository (a dispatcher tick, 2026-08-27): a gate can require SOME
#   member of a colon-prefixed family to exist by testing a PATTERN
#   (`scripts/defect-triage-check.ps1`'s `$labelNames -match '^wave:'`), never quoting a (Historical: tag anwisa-2.x-final.)
#   concrete value anywhere in its own source. (a)'s scan only sees literal quoted tokens, so it
#   is structurally blind to this dependency - and until this script's own fix, anwisa had ZERO
#   `wave:*` labels while `defect-triage-check.ps1` required one on every open `type:defect` (Historical: tag anwisa-2.x-final.)
#   issue: an unclearable required flag, the mirror image of an unclearable exemption
#   (`no-issue`/`overlap-ok` with no label to apply). `families[]` in the dictionary names each
#   prefix a gate depends on this way, with `requiredNonEmpty` marking whether the family must
#   have at least one real member (`wave`, `status`, `type`, `area`) or may legitimately have
#   none (`lane` - both labels ever named under it are retired, AC-5). Condition (d) fails when
#   a `requiredNonEmpty` family has no repo label matching `<prefix>:*` at all.
#
#   (e) CYRILLIC DESCRIPTION - any live label description contains Cyrillic, including
#       labels outside the dictionary and retained/excluded labels. Tracker text is English
#       (AGENTS.md); tracked-file language checks cannot see GitHub label settings. Use the
#       same Unicode ranges as comment-language-check.ps1, including supplementary letters.
#       Empty/null descriptions are allowed; descriptions need not equal dictionary purposes.
#
# ---------------------------------------------------------------------------------------------
# EXTRACTION - deliberately scoped to QUOTED STRING CONTENT, not raw file text. Both PowerShell
# comments and this project's own prose-heavy header comments mention label names constantly
# for illustration ("No `type:docs` / `type:test` label exists today" - scripts/lib/
# branch-name.ps1; "`lane:research` was a sixth exception here until it was removed" -
# scripts/defect-triage-check.ps1) without those mentions being a live reference a gate acts (Historical: tag anwisa-2.x-final.)
# on. A raw-text scan (the shape of the original reproduction grep) over-counts: run
# unmodified, it also flags `type:docs`/`type:test` (explicitly documented as never-created)
# and `wave:3`/`area:game` (mentioned only in a historical code comment, never as a literal a
# script reads) as if they were live gate dependencies - verified by direct reproduction while
# building this script, not assumed. Restricting extraction to the content of single- or
# double-quoted string literals removes essentially all of that noise for free: real label
# usage in this codebase is always a `gh` CLI argument, an array element, or a `-match`/`-like`
# pattern string - all quoted - while illustrative comment mentions overwhelmingly use markdown
# backticks, never PowerShell quote characters, to name a label. A quoted comment example
# ("a label like `"x-no-issue"` merely CONTAINS `"no-issue"`" - scripts/linked-issue-check.ps1)
# can still surface a token this way, but only ever one that is ALSO a real, already-declared
# label - harmless by construction, not lucky.
#
# Word-boundary guards on both token classes prevent a declared token from matching as a
# substring of something else entirely quoted in this codebase - `--json ...,blockedBy` (a JSON
# field name) must not read as a reference to the label `blocked`, and `"subtype:defect"` (were
# it ever written) must not read as a reference to `type:defect`.
#
# ---------------------------------------------------------------------------------------------
# SCOPE. `scripts/*.ps1`, `scripts/lib/*.ps1`, `.github/workflows/*.yml` - exactly the original
# reproduction scope, not `scripts/**` recursively: `scripts/tests/**` fixtures invent
# label-shaped strings on purpose to drive negative-path tests, and counting those as "code
# referencing a label" would make this gate's own test suite a source of false findings.
# `scripts/hooks/**` (and the VPS scripts, now in the private ops repository) are also out of this scope for the
# same reason the original repro left them out - widening the scope later is a deliberate,
# separate decision (same "declared, not silently everything" shape as gate-scan-declared.json),
# not something this script infers.
#
# This script excludes its own two files (itself and scripts/label-dictionary.json) from the
# scan: this file's source necessarily contains every bare-word label as a literal (the
# vocabulary list above), and the dictionary is all quoted JSON strings by construction - both
# would otherwise "reference" every label in existence, which proves nothing.
#
# ---------------------------------------------------------------------------------------------
# EXIT CODES (same convention as every other gate script here - see pr-size-check.ps1's own
# header for the canonical statement): 0 - every declared label exists in the repo, no excluded
# label has reappeared, every label-shaped token found in scope is declared, and no live
# description contains Cyrillic. 1 - at least
# one of the findings above (a real gate finding, named). 2 - usage/config error: the
# dictionary is missing, unparseable, or declares zero labels; `gh`/the target repo could not be
# resolved; the label-list call failed for a reason that is NOT transport-shaped (see below).
# 3 - transport failure: the label-list call failed for a reason that IS transport-shaped
# (see below), and retrying did not recover it. A missing tool is a failure, not a skip (skill
# dev-process 1.4) - this script is wired into scripts/verify.ps1 as a hard stage, not run only
# advisory from a dispatcher tick, precisely because this gate's whole point is that a
# silently-skipped check is indistinguishable from a passing one.
#
# ---------------------------------------------------------------------------------------------
# AC-1: which scripts/tests/*.tests.ps1 files call a LIVE external service (not the
# scripts/tests/helpers/fake-gh* PATH shim, not a Pester Mock, not a local loopback port).
# Measured, not recalled from memory: `grep -rn "Get-Command gh -CommandType Application\|
# Get-Command curl\|Invoke-RestMethod\|Invoke-WebRequest\|api\.github\.com" scripts/tests/`
# (2026-08-28, this issue's own worker session) matched exactly two call sites in the whole
# suite: a loopback Invoke-RestMethod in a test file since deleted (tag anwisa-2.x-final),
# not a live EXTERNAL dependency, and:
#   - scripts/tests/label-dictionary-check.tests.ps1's "AC-2/AC-3: the production dictionary
#     ... passes against the real repository" case (below) - the ONLY call in the suite that
#     unmocks Invoke-Gh and calls the real `gh` binary against the real, live
#     Anwisa repository on api.github.com. Cross-checked against every other
#     `gh`-dependent test file: all 30+ of them either Mock Invoke-Gh directly or drive the
#     scripts/tests/helpers/fake-gh* PATH shim (a local script, no network) - confirmed by
#     `grep -l "fake-gh\|Mock Invoke-Gh\|Mock gh " scripts/tests/*.tests.ps1`, same session. This
#     file's own retry/classification logic below is therefore the complete fix for AC-1's
#     enumerated set, not one instance of a wider pattern this repository's test suite has today.
#
# ---------------------------------------------------------------------------------------------
# WHY REST, NOT `gh label list`. Condition (b) needs one thing from GitHub: the set
# of label names that really exist in the target repository. It used to ask for it with
# `gh label list --json name --limit 300`, which - measured, not recalled - is a GraphQL call:
#
#   $env:GH_DEBUG='api'; gh label list --repo <owner/repo> --json name --limit 1
#   > POST /graphql HTTP/1.1
#
# The Claude Code cloud environment hands its session a `gh` token that serves only
# a pinned set of PR-review operations over REST and answers every GraphQL request with
# `HTTP 403: This GraphQL query is not enabled for this session ... Use REST via
# `gh api repos/{owner}/{repo}/...` instead` - so this gate, and with it the whole of
# `scripts/verify.ps1`, was unconditionally red in a cloud session for a reason that had nothing
# to do with the tree under check. `gh api repos/{owner}/{repo}/labels --paginate` returns the
# same information over REST (`> GET /repos/.../labels`), and the two were compared directly on
# the real repository before the switch: 31 labels from each, identical name sets. That
# equivalence is what makes this a transport swap rather than a behavior change - condition (b),
# (c) and (d) all read exactly the same `$realLabelNames` set as before.
#
# `--paginate` rather than a `--limit`: the REST endpoint pages at 100 by default, and this gate
# must never silently see a truncated label set (a label past the cut would read as "missing from
# repo", a false finding, which is worse than the transport flake removed below). `--paginate` walks
# every page and merges the arrays, so the count is the repository's real count, not a cap.
#
# This does NOT make the whole worker chain cloud-capable - most `gh` subcommands this repository
# calls are GraphQL-backed too, and they are not all convertible (GraphQL is not served in a
# cloud session). The per-call enumeration lived with the cloud route (since deleted; tag
# anwisa-2.x-final); this file was one entry in it, not the general fix.
#
# ---------------------------------------------------------------------------------------------
# TRANSPORT FAILURE HANDLING. Provenance: within one 24h window, this gate (via its
# own Pester regression, "AC-2/AC-3: the production dictionary ... passes against the real
# repository") went red twice for reasons that had nothing to do with the diff under review -
# once from `gh label list --repo <owner/repo>` itself returning
# `Post "https://api.github.com/graphql": EOF`, network transport dying mid-call, not a real
# content mismatch. A reviewer had to reproduce by hand each time to tell "the diff broke this"
# from "the network broke this" - the exact failure mode to remove: a mandatory check that
# goes red from something other than the diff, often enough, teaches its reader to stop trusting
# its red.
#
# The fix here is NOT "retry until green" (that would turn a real content mismatch that happens
# to also look network-shaped into a silent pass, the opposite failure) and NOT "catch every
# error and mark it transport" (AC-5: a marker any error can claim is not a marker at all). It is
# narrower:
#
#   1. Get-RepoLabelsWithRetry calls the label-list endpoint up to $MaxGhAttempts times (default 3,
#      short delay between attempts) ONLY WHILE each failure's own output text matches
#      Test-TransportShapedFailure below - a fixed, hand-maintained vocabulary of known
#      transport-layer error signatures (EOF mid-request, i/o timeout, TLS handshake failure,
#      DNS resolution failure, connection reset/refused, HTTP 502/503/504). This is the same
#      "declared, not inferred" trade-off this file's own EXTRACTION section already uses for
#      bare-word labels: a real, content-shaped `gh` failure (bad auth, unknown repo, malformed
#      flag) never matches this vocabulary, so it is never retried and never gets the
#      transport-failure exit code - it exits 2 immediately, unchanged from before this issue.
#   2. If a transport-shaped failure recovers within $MaxGhAttempts, the run proceeds exactly as
#      if the first call had succeeded - no marker, nothing left behind: the mandatory check
#      simply does its job on the second or third try instead of the first.
#   3. If it does not recover, this is NOT a silent skip (AC-3's explicit prohibition) and NOT
#      folded into the generic exit-2 usage-error bucket. The run exits 3, with its own
#      "TRANSPORT FAILURE" banner naming the exhausted attempt count and the last error text
#      verbatim - loud, distinct from both "0 clean" and "1 real finding" and "2 usage/config
#      error", and still red: a check that stops going red on a real defect merely because the
#      network is also down would be worse than the flake it replaces (AC-4's own framing).
#
# AC-5, answered directly: the marker (exit code 3) cannot be set by hand and is not decided by a
# vague heuristic - it is produced only when every one of $MaxGhAttempts consecutive calls to the
# real `gh` binary returned output matching one of the fixed transport-error substrings in
# $script:TransportFailureSignatures. Nothing this script's own caller passes in (no flag, no env
# var) can force exit 3 on a run that actually found a real drift; scripts/tests/
# label-dictionary-check.tests.ps1 proves both directions (a genuine mismatch is never reclassified
# as transport, and a plain non-network `gh` error is never retried into a false green).
#
# Usage: .\scripts\label-dictionary-check.ps1 [-Repo owner/repo] [-DictionaryPath ...]

[CmdletBinding()]
param(
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot),
    [string]$DictionaryPath = (Join-Path $PSScriptRoot "label-dictionary.json"),
    [string]$Repo,
    [string]$GhPath,
    [string]$StartDir
)

$ErrorActionPreference = "Stop"

. "$PSScriptRoot\lib\gh-encoding.ps1"
. "$PSScriptRoot\lib\gate-scan.ps1"
. "$PSScriptRoot\lib\cyrillic.ps1"
Set-GhOutputEncoding

# Bare (non-colon) label vocabulary this scan can recognize by exact word - see the header's
# EXTRACTION section for why this cannot be a pattern instead. Widen this list, together with a
# scripts/label-dictionary.json `labels[]` entry, in the same PR that introduces a genuinely new
# bare-word label; this script cannot discover one on its own.
$script:KnownBareLabelWords = @(
    "no-issue", "no-roadmap", "overlap-ok", "needs-owner", "digest", "journal", "needs-judgment", "waiting"
)
# "waiting": the loop reads it (Get-TaskWaitLabel), so a dictionary without it must fail.
# "blocked" removed: the label itself is gone, and the bare English word
# collides with unrelated code/prose that was never a label reference in the first place -
# the old launcher's brief code carried a "blocked" status VALUE
# unconnected to any GitHub label, and several scripts quote the plain word "blocked" in
# human-facing message text (scripts/gh-reviewer.ps1, scripts/verify-main-status-check.ps1). (Historical: tag anwisa-2.x-final.)
# Scanning for it here would flag all of that as an undeclared/excluded label reference, which
# it never was - unlike a colon-prefixed family (`lane:*` etc.), a retired bare word is simply
# dropped from this list rather than kept and exempted, since nothing else in this list's
# vocabulary is reused for non-label purposes the way this one plain English word is.
# "frozen" removed the same way: the
# label itself is retired - waiting is now `status:backlog` plus a wake-condition first line in
# the issue body, not a label - and the plain English word "frozen" is even more heavily reused
# as unrelated prose in this repository than "blocked" ever was (a frozen v1.5 build in
# docs/process/bootstrap-mode.md, a frozen policy/invariant in ADR-007, frozen test archives in (Historical: tag anwisa-2.x-final.)
# gate-split-inventory.md, a `$script:FrozenNowUtc` test seam in
# an old status-script test) - scanning for it here would flag all of that too.
#
# This removal does NOT reopen the hole it looks like it would: a live `--add-label 'blocked'` (or `-AddLabel blocked`) added to any in-scope
# script is still caught, by `Get-LabelMutationFlagTokens` below - a separate, flag-anchored
# extraction path that has never depended on this list. That function does not scan every
# quoted string for the bare word (which is what caused the collisions above); it only looks at
# the token immediately following an `--add-label`/`-AddLabel` flag, so it does not re-trigger
# on `$script:ResultStatuses` or on prose that merely contains the word "blocked".

# Colon-prefixed families this scan recognizes GENERICALLY - any value after one of these
# prefixes counts as a label reference, declared or not, so a brand-new value (a new
# `wave:N`, a new `area:*`) is caught by shape alone, with no change needed here.
$script:ColonLabelPrefixes = @("status", "type", "area", "wave", "lane", "debt", "found-by")

$script:LabelRegexOptions = [System.Text.RegularExpressions.RegexOptions]::Compiled
$script:LabelMutationPattern = [regex]::new('(?:--add-label|-AddLabel)[^A-Za-z0-9]{1,10}?([A-Za-z][A-Za-z0-9:_,-]*)',
    $script:LabelRegexOptions)

# Exactly the original reproduction scope - see the header's SCOPE section. A function of
# $RepoRoot, not a script-scope constant computed once at dot-source time (the
# "explicit param, not outer scope" reason - scripts/tests/label-dictionary-check.tests.ps1
# dot-sources this file once with the real repo root, then calls
# Invoke-LabelDictionaryCheckMain repeatedly with different -RepoRoot fixture values; a
# constant captured at dot-source time would silently keep scanning the real repo for every
# later call).
function Get-ScanGlobs([string]$RepoRoot) {
    return @(
        (Join-Path $RepoRoot "scripts\*.ps1"),
        (Join-Path $RepoRoot "scripts\lib\*.ps1"),
        (Join-Path $RepoRoot ".github\workflows\*.yml")
    )
}

# This file and the dictionary itself are never scanned - see the header for why. Also a
# function of its inputs for the same per-call reason as Get-ScanGlobs above.
function Get-SelfExcludePaths([string]$DictionaryPath) {
    return @(
        (Join-Path $PSScriptRoot "label-dictionary-check.ps1"),
        $DictionaryPath
    ) | ForEach-Object { (Resolve-Path -LiteralPath $_ -ErrorAction SilentlyContinue).ProviderPath } | Where-Object { $_ }
}

# Resolve-GhExe/Get-GithubSlugFromUrl/Get-OriginUrl/Resolve-RepoSlug/Invoke-Gh moved to
# scripts/lib/gh.ps1 (a shared definition dot-sourced here, not a 27th copy; see
# that file's own header for the full provenance of which contract shape won and why). This
# file's own Resolve-RepoSlug was already the hop-following contract (identical behavior to
# the canonical one, just with -RepoRoot/-StartDir split into two optional params instead of
# one Mandatory -StartDir) - not the single-hop Resolve-Repo trap found on other files during
# this migration.
. "$PSScriptRoot\lib\gh.ps1"

# Fixed, hand-maintained vocabulary of transport-layer error signatures - see the
# header's TRANSPORT FAILURE HANDLING section for why this is a fixed list, not a broad
# heuristic. Each is a literal substring `gh`'s own Go HTTP client is observed (or documented) to
# emit for that failure class; matched case-sensitively against the raw command output. Widen
# this list only when a real, reproduced transport failure's exact text does not match any entry
# here - never to make an unrelated content failure "go through" the retry path.
$script:TransportFailureSignatures = @(
    "EOF"
    "i/o timeout"
    "context deadline exceeded"
    "TLS handshake"
    "connection reset"
    "connection refused"
    "no such host"
    "network is unreachable"
    "timeout awaiting response headers"
    "HTTP 502"
    "HTTP 503"
    "HTTP 504"
)

# True only if $output contains one of the fixed transport-error signatures above. Deliberately
# NOT "any gh failure" and NOT settable by a caller - see the header's AC-5 answer.
function Test-TransportShapedFailure([string]$output) {
    if (-not $output) { return $false }
    foreach ($sig in $script:TransportFailureSignatures) {
        if ($output.Contains($sig)) { return $true }
    }
    return $false
}

# Calls the label-list endpoint up to $MaxAttempts times, retrying ONLY while the failure is
# transport-shaped (Test-TransportShapedFailure). A non-transport-shaped failure (bad auth,
# unknown repo, malformed flag - anything that is not one of the fixed signatures above) returns
# immediately on the first attempt, unretried: retrying a real error would only slow the run down
# before it correctly reports it. Returns the last Invoke-Gh result plus whether every failed
# attempt was transport-shaped and the run still never recovered (the exit-3 condition).
#
# REST (`gh api repos/{owner}/{repo}/labels --paginate`), not `gh label list` - see the header's
# "WHY REST" section: the latter is a GraphQL call, and a Claude Code cloud
# session's `gh` token answers GraphQL with a hard 403. Both return one JSON array of objects
# carrying `name`, so the caller's parsing is unchanged.
function Get-RepoLabelsWithRetry {
    param(
        [string]$Repo,
        [int]$MaxAttempts = 3,
        [int[]]$RetryDelaySeconds = @(2, 5)
    )

    $lastResult = $null
    for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
        $result = Invoke-Gh -GhExe $script:GhExe -GhArgs @("api", "repos/$Repo/labels?per_page=100", "--paginate")
        if ($result.ExitCode -eq 0) {
            return [pscustomobject]@{ Result = $result; TransportFailureExhausted = $false }
        }
        $lastResult = $result
        # Canonical Invoke-Gh (scripts/lib/gh.ps1) splits a captured stderr banner out of
        # Output into its own StdErr field - a real transport-layer error
        # signature (EOF, TLS handshake, ...) from gh's own Go HTTP client normally lands on
        # stderr, so it must be checked here too or a genuine transport failure would no
        # longer be recognized as one after this file stopped merging stdout/stderr itself.
        if (-not (Test-TransportShapedFailure "$($result.Output) $($result.StdErr)")) {
            # Not transport-shaped: fail fast, do not retry a real error.
            return [pscustomobject]@{ Result = $result; TransportFailureExhausted = $false }
        }
        if ($attempt -lt $MaxAttempts) {
            $delayIndex = [Math]::Min($attempt - 1, $RetryDelaySeconds.Count - 1)
            if ($delayIndex -ge 0 -and $RetryDelaySeconds.Count -gt 0) {
                Start-Sleep -Seconds $RetryDelaySeconds[$delayIndex]
            }
        }
    }
    return [pscustomobject]@{ Result = $lastResult; TransportFailureExhausted = $true }
}

# Label-shaped token(s) immediately following an `--add-label`/`-AddLabel` flag anywhere in a
# file's RAW text - deliberately NOT restricted to
# quoted-span content, because the real call shape in this
# codebase quotes the flag and its value as SEPARATE array elements
# (`@("issue", "edit", "$N", "--add-label", "status:in-progress")`), so a single quoted span never contains both the flag and the label
# together. The separator between flag and value is therefore matched loosely (any 1-10
# non-identifier characters: `", "`, a bare space, `=`, ...) rather than assumed to be exactly
# one space. A comma-separated value list (`--add-label 'a,b'`) is split into its members.
# Anchoring on the flag, not on a hand-maintained word list, is what lets this catch a bare
# label word that condition (a)'s other two paths cannot see any more once it is retired from
# `$script:KnownBareLabelWords` (see that list's own comment) - `blocked` specifically, but any
# future retired bare word too, with no vocabulary to keep in sync.
function Get-LabelMutationFlagTokens([string]$text) {
    $tokens = [System.Collections.Generic.List[string]]::new()
    foreach ($m in $script:LabelMutationPattern.Matches($text)) {
        foreach ($part in ($m.Groups[1].Value -split ',')) {
            $t = $part.Trim()
            if ($t) { $tokens.Add($t) }
        }
    }
    return $tokens
}

function Get-ScannedLabelReferences {
    param([string[]]$Globs, [string[]]$ExcludePaths, [string]$RepoRoot)

    $files = [System.Collections.Generic.List[string]]::new()
    foreach ($glob in $Globs) {
        $matched = @(Get-ChildItem -LiteralPath (Split-Path -Parent $glob) -Filter (Split-Path -Leaf $glob) -File -ErrorAction SilentlyContinue)
        foreach ($f in $matched) {
            if ($ExcludePaths -contains $f.FullName) { continue }
            $files.Add($f.FullName)
        }
    }

    # Token -> list of "relativePath" it was found in (deduplicated per file, for a readable
    # finding - "found in N files" matters more here than "found on N lines").
    $refs = @{}
    $quotedPattern = [regex]::new("'[^'\r\n]*'|`"[^`"\r\n]*`"", $script:LabelRegexOptions)
    $prefixAlternation = $script:ColonLabelPrefixes -join '|'
    $colonPattern = [regex]::new("(?<![A-Za-z0-9-])(?:$prefixAlternation):[a-z0-9-]+", $script:LabelRegexOptions)
    $bareAlternation = $(foreach ($word in $script:KnownBareLabelWords) { [regex]::Escape($word) }) -join '|'
    $barePattern = [regex]::new("(?<![A-Za-z0-9-])(?:$bareAlternation)(?![A-Za-z0-9-])", $script:LabelRegexOptions)
    $possibleQuotedLabel = [regex]::new("(?:$prefixAlternation):|$bareAlternation", $script:LabelRegexOptions)
    foreach ($path in $files) {
        $content = [System.IO.File]::ReadAllText($path)
        $hasQuotedCandidate = $possibleQuotedLabel.IsMatch($content)
        $hasMutationCandidate = $script:LabelMutationPattern.IsMatch($content)
        if (-not ($hasQuotedCandidate -or $hasMutationCandidate)) { continue }
        # [IO.Path]::GetRelativePath, not manual Substring($RepoRoot.Length): a caller-supplied
        # -RepoRoot need not be the exact resolved provider path Get-ChildItem hands back for
        # $f.FullName (short-name/8.3 expansion, a trailing separator, a symlinked TEMP root -
        # all observed in scripts/tests fixtures under Windows' temp directory) - a length-based
        # Substring silently produces the wrong slice, or throws outright when the two disagree
        # by more than a few characters. GetRelativePath compares the two paths structurally
        # instead of by raw character count.
        $rel = ([System.IO.Path]::GetRelativePath($RepoRoot, $path)) -replace '\\', '/'
        $seenInFile = [System.Collections.Generic.HashSet[string]]::new()
        # Ordinary references must be inside quotes. These patterns treat the enclosing
        # quotes as token boundaries, so there is no need to copy the interior of each span.
        if ($hasQuotedCandidate) {
            foreach ($span in $quotedPattern.Matches($content)) {
                $quoted = $span.Value
                if (-not $possibleQuotedLabel.IsMatch($quoted)) { continue }
                foreach ($m in $colonPattern.Matches($quoted)) { [void]$seenInFile.Add($m.Value) }
                foreach ($m in $barePattern.Matches($quoted)) { [void]$seenInFile.Add($m.Value) }
            }
        }
        if ($hasMutationCandidate) {
            foreach ($tok in (Get-LabelMutationFlagTokens $content)) {
                [void]$seenInFile.Add($tok)
            }
        }
        foreach ($tok in $seenInFile) {
            if (-not $refs.ContainsKey($tok)) { $refs[$tok] = [System.Collections.Generic.List[string]]::new() }
            $refs[$tok].Add($rel)
        }
    }

    return @{ Refs = $refs; ScannedFileCount = $files.Count }
}

function Read-LabelDictionary([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) {
        throw "dictionary not found: $Path"
    }
    $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
    $parsed = $raw | ConvertFrom-Json

    # ForEach-Object before @() wrap - same Windows PowerShell 5.1 single-element-array
    # collapse this project's other manifest readers already guard against (see
    # scripts/gate-scan-usage-check.ps1's own comment for the full writeup); pwsh 7 does not
    # need the guard, but this script is invoked under pwsh 7 either way (its own #Requires),
    # so the guard costs nothing and keeps the reading idiom identical to its siblings.
    $labels = @($parsed.labels | ForEach-Object { $_ })
    $excluded = @($parsed.excluded | ForEach-Object { $_ })
    $families = @($parsed.families | ForEach-Object { $_ })

    if ($labels.Count -eq 0) {
        throw "$Path declares zero labels in 'labels[]' - a dictionary that declares nothing to check is a failure, not a pass (skill dev-process 1.4)."
    }

    return [pscustomobject]@{ Labels = $labels; Excluded = $excluded; Families = $families }
}

function Invoke-LabelDictionaryCheckMain {
    [CmdletBinding()]
    param(
        [string]$RepoRoot,
        [string]$DictionaryPath,
        [string]$Repo,
        [string]$GhPath,
        [string]$StartDir,
        # How many times to call `gh label list` while its failure keeps looking
        # transport-shaped (Test-TransportShapedFailure), and how long to wait between attempts.
        # Overridable so tests can drive this with zero delay - production callers (verify.ps1,
        # a worker/reviewer running this by hand) get the real defaults.
        [int]$MaxGhAttempts = 3,
        [int[]]$RetryDelaySeconds = @(2, 5)
    )

    try {
        $dict = Read-LabelDictionary -Path $DictionaryPath
        # A 'renameTo' entry declares both names of a 3.1 rename pair (release A): code may
        # reference either, and the repository may hold either until the controller renames it.
        $declaredNames = [System.Collections.Generic.HashSet[string]]::new([string[]]@($dict.Labels | ForEach-Object { $_.label; if ($_.renameTo) { $_.renameTo } }), [System.StringComparer]::Ordinal)
        $excludedNames = [System.Collections.Generic.HashSet[string]]::new([string[]]@($dict.Excluded | ForEach-Object { $_.label }), [System.StringComparer]::Ordinal)
        $excludedReasons = @{}
        foreach ($e in $dict.Excluded) { $excludedReasons[$e.label] = $e.reason }

        $script:GhExe = Resolve-GhExe -GhPath $GhPath
        $repoSlugStartDir = if ($StartDir) { $StartDir } else { $RepoRoot }
        $script:Repo = Resolve-RepoSlug -Repo $Repo -StartDir $repoSlugStartDir

        $scanGlobs = Get-ScanGlobs -RepoRoot $RepoRoot
        $selfExcludePaths = Get-SelfExcludePaths -DictionaryPath $DictionaryPath
        $scan = Get-ScannedLabelReferences -Globs $scanGlobs -ExcludePaths $selfExcludePaths -RepoRoot $RepoRoot
        Write-GateScanCount -Gate "label-dictionary-check" -What "scripts/workflow file(s)" -Scanned $scan.ScannedFileCount

        $listOutcome = Get-RepoLabelsWithRetry -Repo $script:Repo -MaxAttempts $MaxGhAttempts -RetryDelaySeconds $RetryDelaySeconds
        $listResult = $listOutcome.Result
        if ($listResult.ExitCode -ne 0) {
            if ($listOutcome.TransportFailureExhausted) {
                # Distinct from both a real finding (1) and a usage/config error (2) -
                # see the header's TRANSPORT FAILURE HANDLING section. Not a silent skip: this
                # still exits non-zero and says so loudly, it just tells the reader WHY in a way
                # a machine (and a human) can act on differently than "the diff is wrong".
                Write-Host ""
                Write-Host "TRANSPORT FAILURE: 'gh api repos/$($script:Repo)/labels --paginate' did not complete after $MaxGhAttempts attempt(s) - every failure looked transport-shaped, none looked like a real content mismatch. Last error: $($listResult.Output) $($listResult.StdErr)" -ForegroundColor Red
                Write-Host "This is NOT a content finding: the dictionary was never actually checked against the repository this run. Re-run once network access to api.github.com is restored." -ForegroundColor Red
                Write-Host ""
                return 3
            }
            throw "gh api repos/$($script:Repo)/labels --paginate failed: $($listResult.Output) $($listResult.StdErr)"
        }
        $realLabels = @(($listResult.Output | Out-String | ConvertFrom-Json) | ForEach-Object { $_ })
        $realLabelNames = [System.Collections.Generic.HashSet[string]]::new(
            [string[]]@($realLabels | ForEach-Object { $_.name }),
            [System.StringComparer]::Ordinal
        )

        $findings = New-Object System.Collections.Generic.List[string]

        # (e) inspect the complete REST response, not just dictionary members.
        foreach ($label in $realLabels) {
            if ([string]$label.description -match $script:CyrillicPattern) {
                $findings.Add("Cyrillic description: label '$($label.name)' in $($script:Repo) must have an English description - update the repository label settings")
            }
        }

        # (a) undeclared reference
        foreach ($tok in ($scan.Refs.Keys | Sort-Object)) {
            if ($declaredNames.Contains($tok)) { continue }
            $files = ($scan.Refs[$tok] | Sort-Object) -join ", "
            if ($excludedNames.Contains($tok)) {
                $findings.Add("undeclared reference: '$tok' is referenced in $files but is deliberately EXCLUDED from scripts/label-dictionary.json ($($excludedReasons[$tok])) - remove the reference, do not add the label back to the dictionary")
            }
            else {
                $findings.Add("undeclared reference: '$tok' is referenced in $files but has no entry in scripts/label-dictionary.json 'labels[]' - add a dictionary entry, or remove the reference if it was a mistake")
            }
        }

        # (b) dictionary label missing from the real repo
        foreach ($entry in $dict.Labels) {
            if ($realLabelNames.Contains($entry.label)) { continue }
            if ($entry.renameTo) {
                if ($realLabelNames.Contains($entry.renameTo)) { continue }
                $findings.Add("missing from repo: neither '$($entry.label)' nor its declared rename '$($entry.renameTo)' (scripts/label-dictionary.json) exists as a label in $($script:Repo) - run 'gh label create $($entry.label) ...', or the renamed one after the controller's rename")
                continue
            }
            $findings.Add("missing from repo: '$($entry.label)' is declared in scripts/label-dictionary.json but does not exist as a label in $($script:Repo) - run 'gh label create $($entry.label) ...'")
        }

        # (c) excluded label reappeared in the repo (AC-5 guard) - skipped for an entry
        # deliberately marked repoLabelRetained:true (see the header's condition-(c) note and
        # scripts/label-dictionary.json's own 'blocked' entry).
        foreach ($entry in $dict.Excluded) {
            if ($entry.repoLabelRetained) { continue }
            if ($realLabelNames.Contains($entry.label)) {
                $findings.Add("excluded label exists in repo: '$($entry.label)' was deliberately excluded from scripts/label-dictionary.json ($($entry.reason)) but exists as a real label in $($script:Repo) - this may be reviving a retired decision; confirm deliberately before either deleting the label or moving it into 'labels[]'")
            }
        }

        # (d) a family a gate depends on via PATTERN (e.g. `-match '^wave:'`), not a literal
        # token, has zero real members - the "unclearable required flag" shape (the
        # dispatcher-tick finding in the header, distinct from (a)'s "undeclared reference" and (b)'s
        # "missing declared label"): a gate can require SOME member of a colon family to exist
        # without any script ever quoting a concrete value, so (a)/(b) alone cannot see this
        # dependency at all. requiredNonEmpty:false families (e.g. lane) are exempt on purpose -
        # see scripts/label-dictionary.json's own comment on that entry (AC-5).
        foreach ($fam in $dict.Families) {
            if (-not $fam.requiredNonEmpty) { continue }
            $hasMember = [bool]($realLabelNames | Where-Object { $_ -like "$($fam.prefix):*" })
            if (-not $hasMember) {
                $findings.Add("required family has no real member: prefix '$($fam.prefix):*' is declared requiredNonEmpty in scripts/label-dictionary.json ($($fam.purpose)) but $($script:Repo) has no label matching '$($fam.prefix):*' - a gate reading this family by pattern can never be satisfied until at least one concrete '$($fam.prefix):N' label is created")
            }
        }

        if ($findings.Count -gt 0) {
            Write-Host ""
            Write-Host "LABEL DICTIONARY CHECK FAILED:" -ForegroundColor Red
            foreach ($f in $findings) { Write-Host "  - $f" -ForegroundColor Red }
            Write-Host ""
            return 1
        }

        $requiredFamilyCount = @($dict.Families | Where-Object { $_.requiredNonEmpty }).Count
        $retainedExcludedCount = @($dict.Excluded | Where-Object { $_.repoLabelRetained }).Count
        $absentExcludedCount = $dict.Excluded.Count - $retainedExcludedCount
        Write-Host ("OK: $($dict.Labels.Count) dictionary label(s) all exist in $($script:Repo); $($scan.Refs.Keys.Count) label-shaped token(s) found across $($scan.ScannedFileCount) file(s), all declared; $absentExcludedCount excluded label(s) confirmed absent, $retainedExcludedCount excluded but deliberately retained in the repo; $requiredFamilyCount required famil$(if ($requiredFamilyCount -eq 1) {'y'} else {'ies'}) confirmed non-empty; $($realLabels.Count) live label description(s) checked, no Cyrillic.") -ForegroundColor Green
        return 0
    }
    catch {
        Write-Host ""
        Write-Host "label-dictionary-check.ps1 failed: $($_.Exception.Message)" -ForegroundColor Red
        return 2
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    exit (Invoke-LabelDictionaryCheckMain -RepoRoot $RepoRoot -DictionaryPath $DictionaryPath -Repo $Repo -GhPath $GhPath -StartDir $StartDir)
}
