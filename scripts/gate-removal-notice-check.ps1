# Gate: gate-removal-notice-check.ps1
#
# Nothing in this project's gate set reacted to a PR removing a gate. One PR deleted four
# gates (independent-approve, gate-self-touch-notice, ac4-mutation-proof, the merge-result
# verify re-run) in one commit and went green - the one mechanism designed to notice a gate
# file being touched (gate-self-touch-notice itself) was one of the four things deleted, so
# nothing was left to object. Another PR separately deleted nine fake-gh shim files clean. Both
# landed with no reviewer and nothing on the PR raised a flag before merge.
#
# What this checks (the first three are concrete, already-existing lists, the cheapest real
# signal - not a new abstraction, just a diff of what already exists; the fourth was added later
# on the same criterion):
#   1. The ~19-entry set of verify-stage ids that Add-Timing keys the summary block on
#      (verify.ps1's own comment: "id missing from the map ... falls back to the raw title").
#      Before ADR-007 AC-3 this lived only as verify.ps1's own hand-written
#      $script:stageIdMap literal; since then, verify.ps1 builds that map from
#      scripts/gates.json's "verify-stage" tier at runtime (a `foreach` loop, `@{}` plus loop
#      body - see verify.ps1's own comment), plus one id that has to stay hand-written there as a
#      single indexed assignment (the harness canon's platform-name gate, id ending in "-free",
#      which scripts/gates.json can never carry - see $canonForbiddenTermExempt). Get-VerifyStageIds
#      below reads all three shapes: the gates.json tier (the real, current source for the loop-
#      built ids), that one hand-written indexed assignment in verify.ps1 (added after the
#      original literal-only regex was found to match zero ids against the current file), and
#      whatever a $script:stageIdMap literal still spells out (this script's own test fixtures,
#      still written in the old literal shape, plus any historical commit predating ADR-007
#      AC-3). An id present at the PR's base and missing at its
#      head, on any source, means a step was removed from the mandatory local/CI run.
#   2. .github/workflows/pr-gates.yml's own job names - the second, independent, pre-review
#      invocation point built for linked-issue/roadmap-link/pr-overlap/rule-answer-
#      check (see that file's own header). A job present at base and missing at head means a
#      gate's CI-visible commit status stopped being published.
#   3. scripts/gates.json's "hook" tier entries and "pesterTests" arrays (ADR-007 Decision
#      item 8 - folds in what used to be the separate scripts/hook-gates.json and
#      scripts/pester-gates.json, both deleted). Both append-only in
#      spirit (a hook wired into .claude/settings.json, or a *.tests.ps1 file migrated to
#      Pester). An entry present at base and missing at head means a wired hook or a migrated
#      gate test silently lost its manifest entry - hook-gates-check.ps1/pester-gate-check.ps1
#      only ever check the manifest against itself, never notice the manifest shrinking.
#   4. (Removed.) The review-required path manifest was the fourth list. It
#      was deleted with the review-required gate (tag anwisa-2.x-final).
#      The reviewer App reads review-policy.json and publishes anwisa/review-required.
#
# What this deliberately does NOT do (scope: the ask is a notice, not a fix and not a full
# census): it does not parse scripts/merge-pr.ps1's own $results.Add(...) gate list (PowerShell
# call-site parsing has a much higher false-positive rate than the three declarative lists above;
# merge-pr.ps1 itself has since been deleted, so this particular exclusion is now moot rather
# than a live scope boundary); it does not try to detect a gate SCRIPT FILE being deleted while its manifest/map
# entry is edited to match in the same commit (that is a deliberate, visible edit to the exact
# list this script reads, not a silent one - the class this check is about is a list shrinking
# unnoticed, not a list edited honestly).
#
# The verdict is advisory, never a hard block (not "forbid", but "require explicit
# acknowledgment" - deletion is often legitimate, four of the gates named
# above were deleted by deliberate owner-adjacent decision the same day). A PR that removes a
# gate is NOT failed here if its own body contains an explicit acknowledgment line starting
# with `gate-removed:` (case-insensitive, same "spot the marker, do not demand a specific
# reason" shape linked-issue-check.ps1 uses for its `no-issue` label and
# roadmap-link-check.ps1 for `no-roadmap` - the difference here is a body LINE, not a label,
# because the PR is asked to say so in its own body, not merely be tagged).
#
# Comparison point: "base" here means the merge-base of the PR's base and
# head refs - the commit the branch actually diverged from - never the base ref's literal SHA.
# A branch that diverged from `main` before a gate was added there does not carry that gate at
# its own branch point, so comparing against $BaseSha as given (the base ref's CURRENT tip, which
# keeps moving as `main` advances) misread every such lagging branch as having removed every gate
# `main` gained since - one worker's branch hit this for real
# with `verify.ps1:label-dictionary-check` and a review-scope pattern for
# scripts/label-dictionary.json, neither of which that branch ever touched. See
# Resolve-MergeBase's own comment below for the mechanism.
#
# Exit codes, same convention as every other gate script in this repo (skill dev-process
# 1.4 - a run that cannot determine the answer is a failure, not a silent pass): 0 - no gate
# identifiers disappeared between the branch point and head, OR some did and the body carries the
# `gate-removed:` marker; 1 - at least one gate identifier disappeared and the body does not
# carry the marker; 2 - usage/config error (missing tool, unresolvable repo/PR, a `gh` call,
# or `git merge-base` failed).
#
# Encoding: plain UTF-8, no BOM (the ".ps1 Scripts" pitfall - BOM only when the file carries
# non-ASCII, plain otherwise). This file has none. A BOM once added here with nothing explaining
# why was removed rather than justified - there was no reason to justify.

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [int]$PRNumber,

    # owner/repo. Defaults to parsing `git remote get-url origin`, same contract as every other
    # gate script here (e.g. scripts/linked-issue-check.ps1's -Repo).
    [string]$Repo,

    # Path to the `gh` executable (or a stand-in for tests). Same contract as every other gate
    # script: defaults to resolving `gh` from PATH; a missing tool is a failure, not a skip.
    [string]$GhPath,
    [switch]$ApiRefs,

    # Test seams (scripts/tests/gate-removal-notice-check.tests.ps1): when all three are given,
    # no `gh pr view` call happens at all - the check runs purely off two git refs and a body
    # string, the same "caller supplies it, this script trusts it" split -Sha overrides use in
    # scripts/local-ci-run.ps1 and scripts/publish-ci-status.ps1.
    [string]$BaseSha,
    [string]$HeadSha,
    [string]$Body,

    # Repo root the two git refs are read against via `git show <sha>:<path>`. Defaults to this
    # script's own repo; overridable so tests can point this at a throwaway fixture repo instead
    # (same pattern as scripts/hook-gates-check.ps1's -RepoRoot).
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot)
)

$ErrorActionPreference = "Stop"

# Set-GhOutputEncoding moved to scripts/lib/gh-encoding.ps1.
. "$PSScriptRoot\lib\gh-encoding.ps1"

# Resolve-GhExe/Resolve-Repo moved to scripts/lib/gh.ps1 (shared `gh` CLI layer, "moves, not
# copies").
. "$PSScriptRoot\lib\gh.ps1"
. "$PSScriptRoot/lib/github-revisions.ps1"

# Resolves the merge-base of $BaseSha and $HeadSha: a PR's base ref keeps moving as
# `main` advances after the PR's branch point, so comparing against $BaseSha literally means
# every gate `main` gained after the branch diverged reads as "removed" on that branch - the
# branch never had it to remove. The merge-base is the actual point of divergence: gate
# identifiers that exist there and are missing at $HeadSha are a real removal on this branch;
# gate identifiers `main` gained after that point are additions this branch simply hasn't merged
# yet, not removals. The CI path asks GitHub for the merge base of the two live SHAs.
function Resolve-MergeBase([string]$sha1, [string]$sha2) {
    Push-Location $RepoRoot
    try {
        $prevPref = $ErrorActionPreference
        $ErrorActionPreference = "Continue"
        $out = & git merge-base $sha1 $sha2 2>&1
        $code = $LASTEXITCODE
        $ErrorActionPreference = $prevPref
        if ($code -ne 0 -or -not $out) {
            throw "git merge-base $sha1 $sha2 failed (exit $code): $($out -join "`n")"
        }
        $result = ($out -join "`n").Trim()
        if ($result -notmatch '^[0-9a-f]{7,40}$') {
            throw "git merge-base $sha1 $sha2 exited 0 but did not return a plausible SHA (got: '$result') - stderr may have been folded into stdout by the 2>&1 above"
        }
        return $result
    }
    finally { Pop-Location }
}

# Reads one file at one git ref via `git show <sha>:<path>`, tolerating "file did not exist at
# that ref" (a brand-new manifest is not a removal signal) and "ref not reachable" the same way -
# both come back as $null, not a thrown error; only the CALLER decides whether a $null at HEAD
# next to a non-$null at BASE means something disappeared.
function Get-FileAtRef([string]$sha, [string]$relPath) {
    if ($ApiRefs) {
        $bytes = Get-GhRevisionFileBytes -GhExe $script:GhExe -Repo $script:Repo -Sha $sha -Path $relPath -AllowMissing
        if ($null -eq $bytes) { return $null }
        return [Text.Encoding]::UTF8.GetString($bytes)
    }
    Push-Location $RepoRoot
    try {
        $prevPref = $ErrorActionPreference
        $ErrorActionPreference = "Continue"
        $out = & git show "${sha}:${relPath}" 2>$null
        $code = $LASTEXITCODE
        $ErrorActionPreference = $prevPref
        if ($code -ne 0 -or -not $out) { return $null }
        return ($out -join "`n")
    }
    finally { Pop-Location }
}

# The verify-stage ids at one git ref, unioned from THREE sources (ADR-007 AC-3; widened after
# a review found the second regex below missing entirely):
#
#   1. scripts/verify.ps1's own $script:stageIdMap, if it is still a hand-written literal
#      `$script:stageIdMap = @{ ... }` assignment there. Singleline so `.` crosses the map's
#      internal newlines; the closing brace is matched as "a line that is just whitespace then a
#      closing brace" so a `}` appearing inside one of the Russian-language keys (none do today,
#      but nothing stops one) would not truncate the match early. Before ADR-007 AC-3 this was the
#      ONLY source: verify.ps1 carried the whole title=>id map as a literal, and this regex read
#      it the same way at any historical commit `git show` could reach. Since ADR-007 AC-3,
#      verify.ps1's own $script:stageIdMap is built as `@{}` plus a `foreach` loop over
#      scripts/gates.json (nothing hand-written there for this regex to find - source 2 below
#      covers it instead), so on the live repository this regex now matches nothing; it stays
#      only for a historical commit predating ADR-007 AC-3 and for this script's own test
#      fixtures that still generate the old literal shape.
#   2. scripts/gates.json's own "gates" entries whose "tiers" contains "verify-stage" - this
#      repository's real, current source for every id built by the loop since ADR-007 AC-3.
#      ADR-007's own Decision text settles the standing objection to reading a manifest instead
#      of a literal here: "the identical `git show` reads gates.json just as well, at the same
#      historical commit" - so a gate removed from this file's verify-stage tier is exactly as
#      visible to a base-vs-head diff as a removed hashtable entry used to be.
#   3. scripts/verify.ps1's one remaining hand-written INDEXED assignment,
#      `$script:stageIdMap["Title"] = "id"` (singular today: the harness canon's platform-name
#      gate, id ending in "-free" - see verify.ps1's own comment on why that one id cannot live
#      in scripts/gates.json at all, $canonForbiddenTermExempt). This is a distinct regex from
#      source 1: since ADR-007 AC-3, verify.ps1 no longer has a `@{ ... }` literal body at all, so
#      the source-1 regex's non-greedy `.*?` stops at the FIRST `}` in the file (an unrelated
#      `if`-block's closing brace, long before this assignment), matching zero ids every time.
#      Missing this source entirely was a review finding: without it, that
#      platform-name gate - one gates.json can never carry - silently dropped out of the id set
#      on every real run once verify.ps1 took the hybrid shape, and no future PR deleting the
#      Invoke-Step for it would ever redden this check again.
#
# Unioning all three keeps every era honest: a fixture (or a historical commit) that still
# carries only the old literal gets a real answer from source 1; the live repository's loop-built
# ids come from source 2; and the one id that can never appear in either gets read straight off
# its own hand-written line by source 3.
function Get-VerifyStageIds([string]$sha) {
    $ids = [System.Collections.Generic.List[string]]::new()

    $verifyText = Get-FileAtRef $sha "scripts/verify.ps1"
    if ($verifyText) {
        # Pre-ADR-007 AC-3 shape: the whole map was one hand-written `@{ ... }` literal. Kept for
        # any historical commit predating ADR-007 AC-3 (a lagging branch's own history) and for
        # this script's own test fixtures, which still generate that
        # shape (scripts/tests/gate-removal-notice-check.tests.ps1's New-VerifyPs1).
        $m = [regex]::Match($verifyText, '\$script:stageIdMap\s*=\s*@\{(?<body>.*?)\r?\n\s*\}', 'Singleline')
        if ($m.Success) {
            [regex]::Matches($m.Groups['body'].Value, '=\s*"(?<id>[a-zA-Z0-9_-]+)"') |
                ForEach-Object { $ids.Add($_.Groups['id'].Value) }
        }

        # Post-ADR-007 AC-3 hybrid shape: the map is built with `$script:stageIdMap = @{}` plus a
        # `foreach` loop over scripts/gates.json (nothing hand-written to parse there - the
        # gates.json read below already covers it), plus exactly one hand-written indexed
        # assignment for the harness canon's platform-name gate (id ending in "-free"), which
        # cannot live in scripts/gates.json at all (see verify.ps1's own comment on
        # $canonForbiddenTermExempt). That line has the shape
        # `$script:stageIdMap["Title"] = "id"` - single-line, no closing `@{ ... }` brace to
        # (mis)match, found independently of the literal-map regex above so both shapes are read
        # from the same file without either one masking the other.
        [regex]::Matches($verifyText, '\$script:stageIdMap\[[^\]]*\]\s*=\s*"(?<id>[a-zA-Z0-9_-]+)"') |
            ForEach-Object { $ids.Add($_.Groups['id'].Value) }
    }

    $gatesText = Get-FileAtRef $sha "scripts/gates.json"
    if ($gatesText) {
        try {
            $manifest = $gatesText | ConvertFrom-Json
            foreach ($gate in @($manifest.gates)) {
                if ($gate.tiers -contains "verify-stage" -and $gate.id) { $ids.Add($gate.id) }
            }
        }
        catch {
            # A gates.json this old or this broken cannot be trusted for ids - not a reason to
            # throw the whole check away, since the verify.ps1-literal source above may still
            # have found something real (a lagging branch's own history).
        }
    }

    return @($ids | Sort-Object -Unique)
}

# .github/workflows/pr-gates.yml's top-level job names (two-space indent under `jobs:`, same
# indentation this repo's own workflow file uses throughout).
function Get-PrGatesJobs([string]$sha) {
    $text = Get-FileAtRef $sha ".github/workflows/pr-gates.yml"
    if (-not $text) { return @() }
    $jobsIdx = $text.IndexOf("`njobs:")
    if ($jobsIdx -lt 0) { return @() }
    $jobsBlock = $text.Substring($jobsIdx)
    # Trailing comment allowed after the colon (same class as the fix to
    # workflow-timeout-check.ps1's own job-header regex): `  bad-job: # note`
    # is ordinary, valid YAML that GitHub Actions accepts as a job header. The previous `\s*$`
    # anchor required nothing but whitespace after the colon, so a trailing comment broke the
    # match and the job silently disappeared from this function's returned set - no error, no
    # warning, just absent, which made a gate hidden behind a commented header invisible to this
    # very check's base-vs-head diff. `\r?` before the anchor (not folded into `\s`) is
    # deliberate, same reason as that fix: this repo's workflow files are CRLF, and
    # `[ \t]*` alone does not consume a trailing `\r` the way `\s*$` did.
    $headers = [regex]::Matches($jobsBlock, '(?m)^  ([a-zA-Z0-9_-]+):[ \t]*(#.*)?\r?$')
    $names = $headers | ForEach-Object { $_.Groups[1].Value }
    # Cross-check (same class as the matching follow-up in workflow-timeout-check.ps1): every
    # real job has exactly one job-level `runs-on:` or `uses:` line at four-space indent. If that
    # count disagrees with the header count above, the header regex missed a job (e.g. a quoted
    # job key) or something else is off - either way this function cannot trust its own job list,
    # so it fails closed rather than silently returning a partial set that would make a removed
    # gate invisible to the diff this check exists to run.
    $runsOnOrUses = [regex]::Matches($jobsBlock, '(?m)^ {4}(?:runs-on|uses):')
    if ($runsOnOrUses.Count -ne $headers.Count) {
        throw ("pr-gates.yml@${sha}: found {0} job header(s) but {1} job-level 'runs-on:'/'uses:' " +
            "line(s) - the job list cannot be trusted (a job header this function cannot recognize, " +
            "such as a quoted key, is the known cause)") -f $headers.Count, $runsOnOrUses.Count
    }
    return @($names | Sort-Object -Unique)
}

# scripts/gates.json's "hook" tier entries (ADR-007 Decision item 8 - folds in what
# used to be the separate scripts/hook-gates.json, deleted in the same PR that adds this
# function). Reading scripts/gates.json unconditionally at both $BaseSha and $HeadSha - rather
# than branching on which file existed when - means the migration commit itself compares "file
# did not exist yet" (base) against "file exists with N entries" (head): additions only,
# nothing this check treats as a removal. A real future removal from scripts/gates.json is
# still caught, base and head both reading the same manifest path.
function Get-GatesManifestHookIds([string]$sha) {
    $text = Get-FileAtRef $sha "scripts/gates.json"
    if (-not $text) { return @() }
    try {
        $doc = $text | ConvertFrom-Json
    }
    catch { return @() }
    $ids = [System.Collections.Generic.List[string]]::new()
    foreach ($gate in @($doc.gates | Where-Object { $_.tiers -contains 'hook' })) {
        foreach ($h in @($gate.hooks | ForEach-Object { $_ })) {
            $ids.Add("$($gate.path):$($h.hookEvent)")
        }
    }
    return @($ids | Sort-Object -Unique)
}

# scripts/gates.json's "pesterTests" arrays (ADR-007 Decision item 8 - folds in what
# used to be the separate scripts/pester-gates.json, deleted in the same commit that adds this
# function). Same "read gates.json unconditionally at both refs" treatment as
# Get-GatesManifestHookIds above, and for the identical reason: the fold-in commit itself then
# compares "file did not exist yet" (base) against "file exists with N entries" (head) -
# additions only - while a real future removal from scripts/gates.json is still caught.
function Get-GatesManifestPesterIds([string]$sha) {
    $text = Get-FileAtRef $sha "scripts/gates.json"
    if (-not $text) { return @() }
    try {
        $doc = $text | ConvertFrom-Json
    }
    catch { return @() }
    $paths = @($doc.gates | Where-Object { $_.pesterTests } | ForEach-Object { $_.pesterTests } | ForEach-Object { $_ })
    return @($paths | Sort-Object -Unique)
}

function Get-GateIdentifiers([string]$sha) {
    $ids = [System.Collections.Generic.List[string]]::new()
    (Get-VerifyStageIds $sha) | ForEach-Object { $ids.Add("verify.ps1:$_") }
    (Get-PrGatesJobs $sha) | ForEach-Object { $ids.Add("pr-gates.yml:$_") }
    (Get-GatesManifestHookIds $sha) | ForEach-Object { $ids.Add("gates.json:hook:$_") }
    (Get-GatesManifestPesterIds $sha) | ForEach-Object { $ids.Add("gates.json:pester:$_") }
    return @($ids)
}

try {
    Set-GhOutputEncoding

    $haveAllOverrides = $BaseSha -and $HeadSha -and ($PSBoundParameters.ContainsKey('Body'))
    if (-not $haveAllOverrides) {
        $script:GhExe = Resolve-GhExe -GhPath $GhPath
        $script:Repo = Resolve-Repo -Repo $Repo -StartDir $RepoRoot

        $prevPref = $ErrorActionPreference
        $ErrorActionPreference = "Continue"
        # Reset first - a non-terminating native-launch
        # failure never touches $LASTEXITCODE, so without this reset a stale exit code from
        # whatever gh call ran last could read as success here.
        $global:LASTEXITCODE = $null
        $json = & $script:GhExe pr view $PRNumber --repo $script:Repo --json baseRefOid,headRefOid,body 2>&1
        $code = $LASTEXITCODE
        $ErrorActionPreference = $prevPref
        if ($null -eq $code) {
            throw "gh pr view $PRNumber --repo $script:Repo produced no exit code - the launch itself may have failed (missing/invalid gh path): $($json -join "`n")"
        }
        if ($code -ne 0) {
            throw "gh pr view $PRNumber --repo $script:Repo failed (exit $code): $($json -join "`n")"
        }
        $pr = $json | ConvertFrom-Json
        if (-not $BaseSha) { $BaseSha = $pr.baseRefOid }
        if (-not $HeadSha) { $HeadSha = $pr.headRefOid }
        if (-not $PSBoundParameters.ContainsKey('Body')) { $Body = $pr.body }
    }

    if (-not $BaseSha -or -not $HeadSha) {
        throw "Could not resolve base/head SHA for PR #$PRNumber."
    }

    # Compare against the branch point, not against $BaseSha literally: a branch
    # that diverged from `main` before a gate was added there must not read that later addition
    # as its own removal. See Resolve-MergeBase's own comment above for why.
    $mergeBaseSha = if ($ApiRefs) {
        (Get-GhCommitComparison -GhExe $script:GhExe -Repo $script:Repo -BaseSha $BaseSha -HeadSha $HeadSha).merge_base_commit.sha
    } else {
        Resolve-MergeBase $BaseSha $HeadSha
    }

    $baseIds = Get-GateIdentifiers $mergeBaseSha
    $headIds = @(Get-GateIdentifiers $HeadSha)
    $headSet = [System.Collections.Generic.HashSet[string]]::new([string[]]$headIds)
    $removed = @($baseIds | Where-Object { -not $headSet.Contains($_) })

    if ($removed.Count -eq 0) {
        Write-Host "OK: no gate identifiers disappeared between $mergeBaseSha (branch point) and $HeadSha." -ForegroundColor Green
        exit 0
    }

    Write-Host "Gate identifier(s) present at base, missing at head:" -ForegroundColor Yellow
    foreach ($id in $removed) { Write-Host "  - $id" -ForegroundColor Yellow }

    $ack = [regex]::IsMatch([string]$Body, '(?im)^\s*gate-removed:\s*\S')
    if ($ack) {
        Write-Host "OK: PR body carries a 'gate-removed:' line - removal acknowledged, not blocked." -ForegroundColor Green
        exit 0
    }

    Write-Host ""
    Write-Host "FAIL: gate(s) removed above with no 'gate-removed:' line in the PR body." -ForegroundColor Red
    Write-Host "Add a line starting with 'gate-removed:' to the PR body naming what was removed and why." -ForegroundColor Red
    exit 1
}
catch {
    Write-Host ""
    Write-Host "gate-removal-notice-check.ps1 failed: $($_.Exception.Message)" -ForegroundColor Red
    exit 2
}
