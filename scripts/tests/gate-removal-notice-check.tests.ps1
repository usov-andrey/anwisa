# Regression for scripts/gate-removal-notice-check.ps1.
#
# Classic harness style (Test-Case/Write-Case), not Pester: this script's public interface is
# a single exit code driven off two git refs and a body string, exactly the shape
# scripts/tests/pester-gate-check.tests.ps1's own header argues justifies staying classic
# ("a classic-style regression test for a plain exit-code script is still exactly what skill
# dev-process 1.4 requires - it does not itself need to be Pester to do that job").
# No `gh` involved at all: the script under test accepts -BaseSha/-HeadSha/-Body overrides
# specifically so this file never needs a real PR, a real token, or a mock of `gh pr view` -
# it drives the real script as a real child process against a real throwaway git repo built
# under $script:LockRoot, the same "real git, real file, real process" style
# pre-push-stale-main.tests.ps1 uses for its own fixtures.

. "$PSScriptRoot\_harness.ps1"

$script:CheckScript = Join-Path $script:RepoRoot "scripts\gate-removal-notice-check.ps1"
$script:FixtureRoot = Join-Path $script:LockRoot "gate-removal-notice-check-fixture"
New-Item -ItemType Directory -Force -Path $script:FixtureRoot | Out-Null

function Invoke-GitQuiet([string]$WorkDir, [string[]]$GitArgs) {
    Push-Location $WorkDir
    try {
        $prevEap = $ErrorActionPreference
        $ErrorActionPreference = "Continue"
        $out = & git @GitArgs 2>&1
        $code = $LASTEXITCODE
        $ErrorActionPreference = $prevEap
        if ($code -ne 0) { throw "git $($GitArgs -join ' ') failed (exit $code): $($out -join "`n")" }
        return ($out -join "`n")
    }
    finally { Pop-Location }
}

# A minimal but real scripts/verify.ps1 stand-in - just enough of the real file's own
# $script:stageIdMap shape (see that file's header) for the regex the gate script under test
# reads to find something real to parse, not a fabricated format of its own.
function New-VerifyPs1([string[]]$StageIds) {
    $lines = $StageIds | ForEach-Object { "        `"title for $_`" = `"$_`"" }
    return @"
`$script:stageIdMap = @{
$($lines -join "`n")
    }
"@
}

# The REAL post-ADR-007 AC-3 shape: `$script:stageIdMap` is built as `@{}` plus a
# `foreach` loop reading scripts/gates.json's "verify-stage" tier (nothing hand-written for the
# gate script under test to find there - it reads gates.json itself for those ids instead), plus
# exactly one hand-written INDEXED assignment for the harness canon's platform-name gate (id
# ending in "-free", which can never live in scripts/gates.json - see verify.ps1's own comment on
# $canonForbiddenTermExempt; this fixture uses the placeholder id "platform-free" rather than the
# real one, since the real name itself is the one term scripts/lib/canon-gates.ps1 forbids
# writing under scripts/ outside verify.ps1). This is the shape a review found the gate script
# under test could not read at all: its original regex only matched the old `@{ ... }` literal
# body New-VerifyPs1 above still generates, and against THIS
# shape it stops at the first `}` in the file - an unrelated `if`-block's closing brace - and
# finds zero ids, every time. $ExtraIndexedIds lets a case add more than one hand-written indexed
# line, even though the real file only ever carries one today - proving the fix reads a general
# pattern, not "exactly one line at exactly one position".
function New-VerifyPs1Hybrid([string[]]$ExtraIndexedIds = @("platform-free")) {
    $indexedLines = $ExtraIndexedIds | ForEach-Object { "`$script:stageIdMap[`"title for $_ (harness canon)`"] = `"$_`"" }
    return @"
`$gatesManifest = Get-Content -LiteralPath (Join-Path `$PSScriptRoot "gates.json") -Raw -Encoding UTF8 | ConvertFrom-Json
`$script:stageIdMap = @{}
foreach (`$gate in `$gatesManifest.gates) {
    if (`$gate.tiers -contains "verify-stage" -and `$gate.verifyStageTitle) {
        `$script:stageIdMap[`$gate.verifyStageTitle] = `$gate.id
    }
}
$($indexedLines -join "`n")
"@
}

# A minimal but real scripts/gates.json stand-in - just enough of the real file's own schema
# (see that file's own schema comment, and verify.ps1's loop above) for a "verify-stage" tier
# entry to be read back out by both verify.ps1's own loop and Get-VerifyStageIds's source 2.
function New-GatesManifestJson([string[]]$VerifyStageIds) {
    $gates = $VerifyStageIds | ForEach-Object {
        [pscustomobject]@{
            id               = $_
            tiers            = @("verify-stage")
            verifyStageTitle = "title for $_"
        }
    }
    return (([pscustomobject]@{ gates = @($gates) }) | ConvertTo-Json -Depth 5)
}

# A minimal but real .github/workflows/pr-gates.yml stand-in - same two-space job-name
# indentation under `jobs:` the real file uses (see this repo's own .github/workflows/pr-gates.yml).
function New-PrGatesYml([string[]]$JobNames) {
    $jobBlocks = $JobNames | ForEach-Object {
        "  ${_}:`n    runs-on: [self-hosted, linux]`n    steps: []"
    }
    return @"
name: pr-gates
on:
  pull_request:
jobs:
$($jobBlocks -join "`n")
"@
}

function New-Fixture([string]$name) {
    $root = Join-Path $script:FixtureRoot $name
    New-Item -ItemType Directory -Force -Path $root | Out-Null
    # $null = ..., not a bare call: Invoke-GitQuiet's own return value (the captured git
    # output) would otherwise join $root in this function's own output stream - PowerShell
    # collects every unassigned statement's output as part of a function's return, not just
    # the final `return` (confirmed by reproduction: without this, $root came back as a
    # multi-element array and every Join-Path callsite below failed on "Cannot find drive").
    $null = Invoke-GitQuiet $root @("init", "--quiet")
    $null = Invoke-GitQuiet $root @("config", "user.email", "test@example.com")
    $null = Invoke-GitQuiet $root @("config", "user.name", "Test")
    return $root
}

function Write-FixtureFile([string]$root, [string]$relPath, [string]$content) {
    $full = Join-Path $root $relPath
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $full) | Out-Null
    [System.IO.File]::WriteAllText($full, $content, [System.Text.UTF8Encoding]::new($false))
}

function Invoke-CheckScript([string]$RepoRoot, [string]$BaseSha, [string]$HeadSha, [string]$Body) {
    $outFile = Get-OutPath "gate-removal-notice-check"
    $cmd = "& '$script:CheckScript' -PRNumber 999 -RepoRoot '$RepoRoot' -BaseSha '$BaseSha' -HeadSha '$HeadSha' -Body '$($Body -replace "'", "''")'"
    $p = Start-Child $cmd $outFile
    $p.WaitForExit()
    return [pscustomobject]@{
        ExitCode = $p.ExitCode
        Output   = Get-Content -LiteralPath $outFile -Raw -ErrorAction SilentlyContinue
    }
}

# ================================================================================================
Write-Case "No gate disappeared - green, regardless of the PR body"
# ================================================================================================

$fx1 = New-Fixture "no-removal"
Write-FixtureFile $fx1 "scripts/verify.ps1" (New-VerifyPs1 @("stylua", "selene", "lune-tests"))
Write-FixtureFile $fx1 ".github/workflows/pr-gates.yml" (New-PrGatesYml @("linked-issue", "roadmap-link"))
Invoke-GitQuiet $fx1 @("add", "-A")
Invoke-GitQuiet $fx1 @("commit", "--quiet", "-m", "base")
$base1 = (Invoke-GitQuiet $fx1 @("rev-parse", "HEAD")).Trim()

# HEAD adds a stage instead of removing one - a pure addition must never trip this gate.
Write-FixtureFile $fx1 "scripts/verify.ps1" (New-VerifyPs1 @("stylua", "selene", "lune-tests", "mojibake"))
Invoke-GitQuiet $fx1 @("add", "-A")
Invoke-GitQuiet $fx1 @("commit", "--quiet", "-m", "add a stage")
$head1 = (Invoke-GitQuiet $fx1 @("rev-parse", "HEAD")).Trim()

$r1 = Invoke-CheckScript $fx1 $base1 $head1 "no marker here"
Test-Case "exit 0 when the gate list did not shrink" ($r1.ExitCode -eq 0) "exit=$($r1.ExitCode) out=[$($r1.Output)]"

# ================================================================================================
Write-Case "A gate removed from scripts/verify.ps1, no acknowledgement in the PR body - red"
# ================================================================================================

$fx2 = New-Fixture "removal-no-ack"
Write-FixtureFile $fx2 "scripts/verify.ps1" (New-VerifyPs1 @("stylua", "selene", "independent-approve"))
Write-FixtureFile $fx2 ".github/workflows/pr-gates.yml" (New-PrGatesYml @("linked-issue"))
Invoke-GitQuiet $fx2 @("add", "-A")
Invoke-GitQuiet $fx2 @("commit", "--quiet", "-m", "base")
$base2 = (Invoke-GitQuiet $fx2 @("rev-parse", "HEAD")).Trim()

Write-FixtureFile $fx2 "scripts/verify.ps1" (New-VerifyPs1 @("stylua", "selene"))
Invoke-GitQuiet $fx2 @("add", "-A")
Invoke-GitQuiet $fx2 @("commit", "--quiet", "-m", "remove independent-approve")
$head2 = (Invoke-GitQuiet $fx2 @("rev-parse", "HEAD")).Trim()

$r2 = Invoke-CheckScript $fx2 $base2 $head2 "just a plain PR body, nothing special"
Test-Case "exit 1 when a gate disappeared and the body has no acknowledgement" ($r2.ExitCode -eq 1) "exit=$($r2.ExitCode) out=[$($r2.Output)]"
Test-Case "the output names exactly the missing gate" ($r2.Output -match "independent-approve") "out=[$($r2.Output)]"

# ================================================================================================
Write-Case "The same diff, but the PR body acknowledges the removal - green"
# ================================================================================================

$r3 = Invoke-CheckScript $fx2 $base2 $head2 "Closes #699.`n`ngate-removed: independent-approve retired with review role"
Test-Case "exit 0 when the PR body has a gate-removed: line" ($r3.ExitCode -eq 0) "exit=$($r3.ExitCode) out=[$($r3.Output)]"

# Case-insensitive and mid-body, not just exact/first-line - matches the "spot the marker
# anywhere" contract linked-issue-check.ps1's own no-issue label exemption uses.
$r3b = Invoke-CheckScript $fx2 $base2 $head2 "some text before`nGATE-REMOVED: independent-approve, see PR body`nmore text after"
Test-Case "the marker is case-insensitive and need not be the first line" ($r3b.ExitCode -eq 0) "exit=$($r3b.ExitCode) out=[$($r3b.Output)]"

# ================================================================================================
Write-Case "A job removed from .github/workflows/pr-gates.yml - the same red/green transition"
# ================================================================================================

$fx4 = New-Fixture "removal-workflow-job"
Write-FixtureFile $fx4 "scripts/verify.ps1" (New-VerifyPs1 @("stylua"))
Write-FixtureFile $fx4 ".github/workflows/pr-gates.yml" (New-PrGatesYml @("linked-issue", "roadmap-link", "pr-overlap"))
Invoke-GitQuiet $fx4 @("add", "-A")
Invoke-GitQuiet $fx4 @("commit", "--quiet", "-m", "base")
$base4 = (Invoke-GitQuiet $fx4 @("rev-parse", "HEAD")).Trim()

Write-FixtureFile $fx4 ".github/workflows/pr-gates.yml" (New-PrGatesYml @("linked-issue", "roadmap-link"))
Invoke-GitQuiet $fx4 @("add", "-A")
Invoke-GitQuiet $fx4 @("commit", "--quiet", "-m", "drop pr-overlap job")
$head4 = (Invoke-GitQuiet $fx4 @("rev-parse", "HEAD")).Trim()

$r4 = Invoke-CheckScript $fx4 $base4 $head4 "no marker"
Test-Case "exit 1 when a job disappeared from pr-gates.yml without acknowledgement" ($r4.ExitCode -eq 1) "exit=$($r4.ExitCode) out=[$($r4.Output)]"
Test-Case "the output names pr-gates.yml:pr-overlap" ($r4.Output -match "pr-gates\.yml:pr-overlap") "out=[$($r4.Output)]"

$r4b = Invoke-CheckScript $fx4 $base4 $head4 "gate-removed: pr-overlap folded into pr-overlap-gate.ps1 (example)"
Test-Case "an acknowledgement in the body clears this case too" ($r4b.ExitCode -eq 0) "exit=$($r4b.ExitCode) out=[$($r4b.Output)]"

# ================================================================================================
Write-Case "A job header with a trailing comment is no longer invisible to the gate"
# ================================================================================================

# `  trailing-comment-job: # newly added` is ordinary, valid YAML GitHub Actions accepts as a job
# header. Before this fix, Get-PrGatesJobs's `\s*$` anchor made this job invisible on both sides
# of the diff - not a false positive, a false negative: a job carrying this shape could be removed
# later while still commented and this gate would never notice. New-PrGatesYml (above) never
# produces a trailing comment, so this fixture writes the workflow file by hand.
function New-PrGatesYmlWithComment([string[]]$PlainJobNames, [string]$CommentedJobName) {
    # @(...) forces an array even when $PlainJobNames has exactly one element - without it,
    # ForEach-Object over a single-element input returns a bare [string], and the `+=` below
    # would silently become string concatenation (no separating newline) instead of an array
    # append, corrupting the very job header this fixture exists to construct correctly.
    $jobBlocks = @($PlainJobNames | ForEach-Object {
            "  ${_}:`n    runs-on: [self-hosted, linux]`n    steps: []"
        })
    $jobBlocks += "  ${CommentedJobName}: # newly added`n    runs-on: [self-hosted, linux]`n    steps: []"
    return @"
name: pr-gates
on:
  pull_request:
jobs:
$($jobBlocks -join "`n")
"@
}

$fx4c = New-Fixture "trailing-comment-job-header"
Write-FixtureFile $fx4c "scripts/verify.ps1" (New-VerifyPs1 @("stylua"))
Write-FixtureFile $fx4c ".github/workflows/pr-gates.yml" (New-PrGatesYmlWithComment @("linked-issue") "trailing-comment-job")
Invoke-GitQuiet $fx4c @("add", "-A")
Invoke-GitQuiet $fx4c @("commit", "--quiet", "-m", "base")
$base4c = (Invoke-GitQuiet $fx4c @("rev-parse", "HEAD")).Trim()

# HEAD leaves the commented job untouched - a pure no-op on this job must never trip the gate,
# which it could only do correctly if the job was actually seen at both ends of the diff.
Write-FixtureFile $fx4c "README.md" "unrelated change"
Invoke-GitQuiet $fx4c @("add", "-A")
Invoke-GitQuiet $fx4c @("commit", "--quiet", "-m", "unrelated change, commented job untouched")
$head4c = (Invoke-GitQuiet $fx4c @("rev-parse", "HEAD")).Trim()

$r4c = Invoke-CheckScript $fx4c $base4c $head4c "no marker"
Test-Case "exit 0 when the job with a trailing comment is untouched" ($r4c.ExitCode -eq 0) "exit=$($r4c.ExitCode) out=[$($r4c.Output)]"

# HEAD actually removes the commented job - this is the real regression: before the fix, this
# job was invisible to Get-PrGatesJobs on both base and head, so its removal produced no diff at
# all and this gate stayed silently green.
Write-FixtureFile $fx4c ".github/workflows/pr-gates.yml" (New-PrGatesYml @("linked-issue"))
Invoke-GitQuiet $fx4c @("add", "-A")
Invoke-GitQuiet $fx4c @("commit", "--quiet", "-m", "remove the commented job")
$head4d = (Invoke-GitQuiet $fx4c @("rev-parse", "HEAD")).Trim()

$r4d = Invoke-CheckScript $fx4c $base4c $head4d "no marker"
Test-Case "exit 1 when the job with a trailing comment is really removed" ($r4d.ExitCode -eq 1) "exit=$($r4d.ExitCode) out=[$($r4d.Output)]"
Test-Case "the output names exactly pr-gates.yml:trailing-comment-job" ($r4d.Output -match "pr-gates\.yml:trailing-comment-job") "out=[$($r4d.Output)]"

# ================================================================================================
Write-Case "A job header the regex does not recognise fails the check closed, not silently (header/runs-on cross-check)"
# ================================================================================================

# A quoted job key (`  "weird-job":`) is legal YAML the header regex above cannot match, so the
# header count and the runs-on/uses count disagree - Get-PrGatesJobs must throw rather than
# silently return a job list it cannot trust.
$fx4e = New-Fixture "unrecognized-job-header"
Write-FixtureFile $fx4e "scripts/verify.ps1" (New-VerifyPs1 @("stylua"))
Write-FixtureFile $fx4e ".github/workflows/pr-gates.yml" @"
name: pr-gates
on:
  pull_request:
jobs:
  linked-issue:
    runs-on: [self-hosted, linux]
    steps: []
  "weird-job":
    runs-on: [self-hosted, linux]
    steps: []
"@
Invoke-GitQuiet $fx4e @("add", "-A")
Invoke-GitQuiet $fx4e @("commit", "--quiet", "-m", "base with a quoted job key")
$base4e = (Invoke-GitQuiet $fx4e @("rev-parse", "HEAD")).Trim()

Write-FixtureFile $fx4e "README.md" "unrelated change"
Invoke-GitQuiet $fx4e @("add", "-A")
Invoke-GitQuiet $fx4e @("commit", "--quiet", "-m", "unrelated change")
$head4e = (Invoke-GitQuiet $fx4e @("rev-parse", "HEAD")).Trim()

$r4e = Invoke-CheckScript $fx4e $base4e $head4e "no marker"
Test-Case "exit 2 (not 0) when the header regex cannot trust its own job list" ($r4e.ExitCode -eq 2) "exit=$($r4e.ExitCode) out=[$($r4e.Output)]"

# ================================================================================================
Write-Case "The deleted review-required manifest is no longer a gate list"
# ================================================================================================

# The review-required manifest and its reader were deleted. A PR that deletes the file must not
# be read as removing gates: the check no longer treats it as a gate
# list, so only the remaining lists can produce a removal.
$legacyManifest = "scripts/review-required-paths.json"  # deleted, tag anwisa-2.x-final
$fx5 = New-Fixture "legacy-review-manifest-deleted"
Write-FixtureFile $fx5 "scripts/verify.ps1" (New-VerifyPs1 @("stylua"))
Write-FixtureFile $fx5 ".github/workflows/pr-gates.yml" (New-PrGatesYml @("linked-issue"))
Write-FixtureFile $fx5 $legacyManifest '{"gatesAndCi":[".github/workflows/*"],"syncOwnership":["scripts/sync-owned-example.ps1"],"mergeCleanup":[],"decisions":[],"requiredReadingChain":[]}'
Invoke-GitQuiet $fx5 @("add", "-A")
Invoke-GitQuiet $fx5 @("commit", "--quiet", "-m", "base")
$base5 = (Invoke-GitQuiet $fx5 @("rev-parse", "HEAD")).Trim()

Invoke-GitQuiet $fx5 @("rm", "--quiet", $legacyManifest)
Invoke-GitQuiet $fx5 @("commit", "--quiet", "-m", "delete the legacy manifest")
$head5 = (Invoke-GitQuiet $fx5 @("rev-parse", "HEAD")).Trim()

$r5 = Invoke-CheckScript $fx5 $base5 $head5 "no marker"
Test-Case "exit 0 when only the legacy review-required manifest is deleted" ($r5.ExitCode -eq 0) "exit=$($r5.ExitCode) out=[$($r5.Output)]"
Test-Case "the output names none of its patterns" ($r5.Output -notmatch "sync-owned-example") "out=[$($r5.Output)]"

# ================================================================================================
Write-Case "The branch is behind main by a gate addition - stays silent (a worker branch's real case)"
# ================================================================================================

# Branch point: verify.ps1 has two stages, no pr-gates.yml yet.
$fx6 = New-Fixture "lagging-branch-gate-added-after-divergence"
Write-FixtureFile $fx6 "scripts/verify.ps1" (New-VerifyPs1 @("stylua", "selene"))
Invoke-GitQuiet $fx6 @("add", "-A")
Invoke-GitQuiet $fx6 @("commit", "--quiet", "-m", "branch point")
$branchPoint6 = (Invoke-GitQuiet $fx6 @("rev-parse", "HEAD")).Trim()

# The branch itself never touches the gate lists at all - untouched, just old.
Write-FixtureFile $fx6 "README.md" "unrelated branch work"
Invoke-GitQuiet $fx6 @("add", "-A")
Invoke-GitQuiet $fx6 @("commit", "--quiet", "-m", "unrelated branch commit")
$head6 = (Invoke-GitQuiet $fx6 @("rev-parse", "HEAD")).Trim()

# main, meanwhile, gains a brand-new gate (mirrors a gate landing on main after a worker's
# branch had already diverged) - a real addition on
# `main`, nothing this branch removed.
Invoke-GitQuiet $fx6 @("checkout", "--quiet", $branchPoint6)
Write-FixtureFile $fx6 "scripts/verify.ps1" (New-VerifyPs1 @("stylua", "selene", "label-dictionary-check"))
Invoke-GitQuiet $fx6 @("add", "-A")
Invoke-GitQuiet $fx6 @("commit", "--quiet", "-m", "main gains a gate after the branch point")
$mainTip6 = (Invoke-GitQuiet $fx6 @("rev-parse", "HEAD")).Trim()

# `gh pr view`'s baseRefOid is the base ref's CURRENT tip, i.e. $mainTip6 - not $branchPoint6 -
# by the time the check runs; that gap between "where the branch actually forked" and "where
# main is now" is exactly what used to read as a false removal.
$r6 = Invoke-CheckScript $fx6 $mainTip6 $head6 "no marker, nothing removed on this branch"
Test-Case "exit 0 - a gate added to main after the branch point does not count as a removal" ($r6.ExitCode -eq 0) "exit=$($r6.ExitCode) out=[$($r6.Output)]"
Test-Case "a gate added after the branch point is not named as missing" ($r6.Output -notmatch "label-dictionary-check") "out=[$($r6.Output)]"

# ================================================================================================
Write-Case "The same lagging branch, but a gate is really removed on it - still red"
# ================================================================================================

# Same branch point as above, but this time the branch's own commit removes a gate it had at
# the branch point - a genuine removal must still be caught even though `main` has also moved
# on independently (main gaining label-dictionary-check must not mask the branch's own removal,
# and must not appear in the removed list either).
Invoke-GitQuiet $fx6 @("checkout", "--quiet", $branchPoint6)
Write-FixtureFile $fx6 "scripts/verify.ps1" (New-VerifyPs1 @("stylua"))
Invoke-GitQuiet $fx6 @("add", "-A")
Invoke-GitQuiet $fx6 @("commit", "--quiet", "-m", "branch removes selene")
$head6b = (Invoke-GitQuiet $fx6 @("rev-parse", "HEAD")).Trim()

$r6b = Invoke-CheckScript $fx6 $mainTip6 $head6b "no marker"
Test-Case "exit 1 - a removal on a lagging branch still turns red" ($r6b.ExitCode -eq 1) "exit=$($r6b.ExitCode) out=[$($r6b.Output)]"
Test-Case "names exactly the gate removed on the branch (selene), not the main gate" ($r6b.Output -match "verify\.ps1:selene") "out=[$($r6b.Output)]"
Test-Case "a gate added to main does not get into the removed list" ($r6b.Output -notmatch "label-dictionary-check") "out=[$($r6b.Output)]"

# ================================================================================================
Write-Case "The hybrid post-ADR-007 AC-3 form - removing platform-free (the only hand-written line) turns the gate red"
# ================================================================================================

# This is the mutation proof the review round asked for: scripts/verify.ps1 in its REAL
# post-ADR-007 AC-3 shape (New-VerifyPs1Hybrid, not the old-literal New-VerifyPs1 every other case
# above uses), with scripts/gates.json supplying the loop-built ids and exactly one hand-written
# indexed line for "platform-free" - the one id gates.json can never carry. HEAD removes only that
# one hand-written line, leaving the gates.json-sourced ids untouched. Before the fix, source 1's
# regex found zero ids on this file shape (matched against the first unrelated `}` in the `if`
# block) and there was no source reading the indexed-assignment shape at all, so "platform-free"
# was invisible on both sides of the diff and its removal produced no signal whatsoever - exactly
# the review's reported bug, reproduced here as a real base-vs-head git diff, not just a regex
# unit check.
$fx7 = New-Fixture "hybrid-post-119-platform-free-removed"
Write-FixtureFile $fx7 "scripts/verify.ps1" (New-VerifyPs1Hybrid @("platform-free"))
Write-FixtureFile $fx7 "scripts/gates.json" (New-GatesManifestJson @("stylua", "selene"))
Write-FixtureFile $fx7 ".github/workflows/pr-gates.yml" (New-PrGatesYml @("linked-issue"))
Invoke-GitQuiet $fx7 @("add", "-A")
Invoke-GitQuiet $fx7 @("commit", "--quiet", "-m", "base: hybrid stageIdMap with platform-free")
$base7 = (Invoke-GitQuiet $fx7 @("rev-parse", "HEAD")).Trim()

# HEAD deletes exactly the platform-free Invoke-Step and its one hand-written indexed-map line -
# the gates.json-sourced ids (stylua, selene) are untouched, so a fix that only re-reads
# gates.json correctly (source 2) but still cannot read the indexed line (source 3 missing) would
# wrongly report this as "nothing removed".
Write-FixtureFile $fx7 "scripts/verify.ps1" (New-VerifyPs1Hybrid @())
Invoke-GitQuiet $fx7 @("add", "-A")
Invoke-GitQuiet $fx7 @("commit", "--quiet", "-m", "remove the platform-free Invoke-Step and its map entry")
$head7 = (Invoke-GitQuiet $fx7 @("rev-parse", "HEAD")).Trim()

$r7 = Invoke-CheckScript $fx7 $base7 $head7 "no marker"
Test-Case "exit 1 when platform-free disappeared from the hybrid form without acknowledgement" ($r7.ExitCode -eq 1) "exit=$($r7.ExitCode) out=[$($r7.Output)]"
Test-Case "the output names exactly verify.ps1:platform-free" ($r7.Output -match "verify\.ps1:platform-free") "out=[$($r7.Output)]"
# The gates.json-sourced ids must stay silent - only the hand-written line moved.
Test-Case "gates from gates.json (stylua/selene) do not count as missing" ($r7.Output -notmatch "verify\.ps1:stylua" -and $r7.Output -notmatch "verify\.ps1:selene") "out=[$($r7.Output)]"

$r7b = Invoke-CheckScript $fx7 $base7 $head7 "gate-removed: platform-free retired, platform pivot (example)"
Test-Case "an acknowledgement in the body clears this case" ($r7b.ExitCode -eq 0) "exit=$($r7b.ExitCode) out=[$($r7b.Output)]"

# A pure addition on the gates.json side of the hybrid form must not trip it either.
Write-FixtureFile $fx7 "scripts/gates.json" (New-GatesManifestJson @("stylua", "selene", "mojibake"))
Invoke-GitQuiet $fx7 @("add", "-A")
Invoke-GitQuiet $fx7 @("commit", "--quiet", "-m", "add a verify-stage gate to gates.json")
$head7c = (Invoke-GitQuiet $fx7 @("rev-parse", "HEAD")).Trim()

$r7c = Invoke-CheckScript $fx7 $base7 $head7c "no marker"
Test-Case "still exit 1 - platform-free is still missing, an addition to gates.json does not mask it" ($r7c.ExitCode -eq 1) "exit=$($r7c.ExitCode) out=[$($r7c.Output)]"
Test-Case "a new gate from gates.json does not count as missing" ($r7c.Output -notmatch "verify\.ps1:mojibake") "out=[$($r7c.Output)]"

Complete-Tests
