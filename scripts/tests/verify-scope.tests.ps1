# Regressions for Get-VerifyAutoScope (scripts/lib/verify-scope.ps1): verify.ps1's
# own auto-narrowing, under the rule that "every decision this workflow could make...
# belongs in scripts/verify.ps1 itself". Two halves, same split as
# verify-incremental.tests.ps1:
#
#   1. Structural canaries proving verify.ps1 actually wires the function in, guarded the same
#      way scripts/lib/incremental-selection.ps1's own dot-source already is -
#      an environment missing this file must narrow NOTHING, never guess.
#   2. Behavioral tests of Get-VerifyAutoScope itself against small, real, disposable git
#      repositories - not mocked git output - covering every branch: docs-only diff (both tiers
#      skip), a scripts/** diff (infra tier stays, narrowed via the real selector), a game-
#      surface diff (game tier stays), and the two safety fallbacks this issue's own body calls
#      out by name: no determinable base (full run) and HEAD == merge-base (the verify-main.yml
#      hourly full-repo safety net must never be narrowed to nothing).

. "$PSScriptRoot\_harness.ps1"
. (Join-Path $script:RepoRoot "scripts\lib\verify-scope.ps1")
# The invariant table near the end asks the selector the same question
# Get-VerifyAutoScope asks it, independently, so the assertion is about the two answers
# agreeing rather than about one of them alone.
. (Join-Path $script:RepoRoot "scripts\lib\incremental-selection.ps1")

function Strip-PsLineComments([string]$text) {
    $lines = $text -split "`r`n|`n"
    $codeLines = $lines | Where-Object { $_.TrimStart() -notmatch '^#' }
    return ($codeLines -join "`n")
}

# ---------------------------------------------------------------------------------------
# Part 1: structural canaries
# ---------------------------------------------------------------------------------------

Write-Case "verify.ps1: auto-narrowing wired in, guarded, and never overrides an explicit flag"
$verifyText = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot "scripts\verify.ps1"), [System.Text.Encoding]::UTF8)
$verifyCode = Strip-PsLineComments $verifyText
Test-Case "checks both explicit params via `$PSBoundParameters before auto-detecting" ($verifyCode -match "PSBoundParameters\.ContainsKey\('SkipInfraTests'\)" -and $verifyCode -match "PSBoundParameters\.ContainsKey\('OnlyInfraFiles'\)") "verify.ps1 no longer checks both explicit flags before auto-detecting - an explicit caller (pre-push, verify-incremental.ps1) could get silently overridden"
Test-Case "dot-sources scripts/lib/verify-scope.ps1 behind a Test-Path guard" ($verifyCode -match "Test-Path\s+\`$scopeLib" -and $verifyCode -match "lib/verify-scope\.ps1") "no Test-Path guard around verify-scope.ps1 - a fixture repo missing this file would throw or silently misbehave instead of falling back to a full run"
Test-Case "calls Get-VerifyAutoScope, not a re-implementation" ($verifyCode -match 'Get-VerifyAutoScope') "verify.ps1 does not call the real function - two scope-detection logics could drift apart, the exact defect this issue exists to remove"
Test-Case "every auto-narrowed skip prints its own reason, distinct from the explicit-flag text" ($verifyCode -match 'auto-narrowing') "no distinguishable 'auto-narrowing' reason text - a skip line would falsely claim an explicit flag was passed"

Write-Case ".github/workflows/verify.yml stays thin: no decision logic added here"
$workflowText = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot ".github\workflows\verify.yml"), [System.Text.Encoding]::UTF8)
# Verify.yml now passes exactly one flag, -SkipLightGates, so the `verify` job
# on the `verify` lane no longer duplicates the 20 movable gates that pr-gates.yml's own
# `light-gates` job runs on the `gates` lane instead. This is NOT the "decision logic in the workflow"
# violation the two assertions below still guard against: what -SkipLightGates SKIPS, and the "same gates,
# same verdict" invariant behind it, are both decided inside scripts/verify.ps1 itself (its own
# movable-gates block and $skipLightGatesReason text) - the workflow only toggles a switch whose
# meaning lives entirely in the script, exactly like verify-main.yml's own -AutoScopeBaseRef
# (tested lower in this file). A bare, diff-based narrowing flag (SkipInfraTests/OnlyInfraFiles/
# SkipGameTests) would still be the forbidden shape - that is what the second assertion guards.
# The lane and shard flags describe fixed job allocations. Selection by changed path
# remains inside verify.ps1.
$verifyRunLines = @([regex]::Matches($workflowText, '(?m)^\s*(run:\s*)?pwsh \./scripts/verify\.ps1 [^\r\n]*$') | ForEach-Object { $_.Value.Trim() })
$mainShape = '^(run:\s*)?pwsh \./scripts/verify\.ps1 -SkipLightGates -InfraLane main( \|\| RC=\$\?)?$'
$templateShape = '^(run:\s*)?pwsh \./scripts/verify\.ps1 -SkipLightGates -InfraLane template -InfraShard "\$\{\{ matrix\.shard \}\}/[1-9]\d*"( \|\| RC=\$\?)?$'
Test-Case "exactly one main invocation and one template shard invocation" (
    $verifyRunLines.Count -eq 2 -and @($verifyRunLines -match $mainShape).Count -eq 1 -and
    @($verifyRunLines -match $templateShape).Count -eq 1
) ($verifyRunLines -join ' | ')
Test-Case "no diff-based narrowing flag leaked into the workflow" ($workflowText -notmatch 'Skip(Game|Infra)Tests|OnlyInfraFiles|OnlyLightGates') "verify.yml now passes a diff-based narrowing flag (or -OnlyLightGates, which belongs to pr-gates.yml's light-gates job, not here) - that decision must stay inside verify.ps1, never in the workflow"

Write-Case "the required PR check (GITHUB_EVENT_NAME=pull_request) never auto-narrows"
# Worth stating because the two are easy to confuse: the required check does not narrow BY
# DIFF (this case), but it does select the `pr` LAYER by policy (scripts/test-layers.json). The layer's own regressions - including the
# canaries that keep this branch and the tiering from drifting apart - live in
# scripts/tests/test-layers.tests.ps1, not here.
# The `verify` required status check's coverage line is what docs/roles/reviewer.md accepts as
# verify evidence, read from CI's own run instead of executing a PR's own code locally.
# reviewer.md rejects `scope=narrowed`
# outright, so a required check that structurally cannot emit `scope=full` leaves only "reject every
# PR" or "silently accept narrowed coverage". The decision has to live in verify.ps1 (the two cases
# directly above forbid putting it in the workflow - and they are what caught the first attempt at
# this fix, which did exactly that).
Test-Case "the exemption is keyed to GITHUB_EVENT_NAME" ($verifyCode -match "GITHUB_EVENT_NAME\s*-eq\s*'pull_request'") "verify.ps1 no longer keys the no-narrowing rule to GITHUB_EVENT_NAME=pull_request - the required check could silently go back to emitting scope=narrowed, which reviewer.md rejects"
Test-Case "it is keyed to the pull_request EVENT, not merely to running in Actions" ($verifyCode -notmatch '(?m)^\s*\$isRequiredPrCheck\s*=.*\$env:GITHUB_ACTIONS' -and $verifyCode -notmatch '(?m)^\s*if\s*\(\s*\$env:GITHUB_ACTIONS[^\r\n]*(PSBoundParameters|SkipInfraTests|AutoScope)') "verify.ps1 keys off GITHUB_ACTIONS rather than the event name - that would also disable verify-main.yml's own deliberate last-green..tip narrowing, which is a different caller with the opposite requirement"
Test-Case "an explicit caller still wins over the exemption (guard kept inside the PSBoundParameters check)" ($verifyCode -match "(?s)GITHUB_EVENT_NAME.*?PSBoundParameters\.ContainsKey\('SkipInfraTests'\)") "the pull_request exemption is no longer paired with the explicit-flag guard - verify-incremental.ps1's own -OnlyInfraFiles selection could be overridden, and an explicit flag must always win"

Write-Case "verify.ps1 forwards -AutoScopeBaseRef to Get-VerifyAutoScope's own -BaseRef, never relaxes the HEAD==merge-base guard itself"
Test-Case "-AutoScopeBaseRef is a real parameter" ($verifyCode -match '\[string\]\$AutoScopeBaseRef') "scripts/verify.ps1 has no -AutoScopeBaseRef parameter - verify-main.yml's own range-narrowing call has nothing to pass"
Test-Case "forwarded as -BaseRef to Get-VerifyAutoScope, only when set" ($verifyCode -match 'Get-VerifyAutoScope\s+-Root\s+\$root\s+-BaseRef\s+\$AutoScopeBaseRef') "verify.ps1 does not forward -AutoScopeBaseRef into Get-VerifyAutoScope's own -BaseRef - the parameter would be accepted but silently do nothing"
Test-Case "the no-override call path (every other caller) still calls with no -BaseRef override" ($verifyCode -match 'Get-VerifyAutoScope\s+-Root\s+\$root\s*\}') "the unconditional 'else' branch (no -AutoScopeBaseRef given) no longer calls Get-VerifyAutoScope with its own default -BaseRef - every caller besides verify-main.yml (a bare local run, verify.yml, verify-incremental.ps1) must diff against origin/main exactly as before"
Test-Case "scripts/lib/verify-scope.ps1's own HEAD==merge-base guard text is untouched by this file's change" ((Get-Content (Join-Path $script:RepoRoot "scripts\lib\verify-scope.ps1") -Raw) -match 'HEAD == merge-base\(\$BaseRef\)') "the guard's own reason text changed shape - this guard must stay untouched; only a new explicit argument may reach it"

Write-Case ".github/workflows/verify-main.yml finds the last green tip and narrows scripts/verify.ps1 with it"
$verifyMainWorkflowText = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot ".github\workflows\verify-main.yml"), [System.Text.Encoding]::UTF8)
# The interval is a trade-off, not asserted here: narrowing does not make an hourly interval free
# (docs/process/verify-main-schedule.md's "Range narrowing and the interval" section); this test
# only asserts the cron line is still a well-formed, present schedule, not which one.
Test-Case "a schedule cron is still configured" ($verifyMainWorkflowText -match 'cron:\s*"[^"]+"') "verify-main.yml lost its cron schedule entirely"
Test-Case "the unchanged-tip guard step is still there, unmodified in shape" ($verifyMainWorkflowText -match 'skip if this tip was already checked') "the guard step's own name changed or disappeared - the 'empty range still skipped' half depends on it staying exactly as it was"
$guardBlockMatch = [regex]::Match($verifyMainWorkflowText, '(?ms)^      - name: skip if this tip was already checked.*?^        run: \|\r?\n(?<script>.*?)(?=^        env:)')
$guardScriptBody = if ($guardBlockMatch.Success) {
    (($guardBlockMatch.Groups["script"].Value -split "\r?\n" | ForEach-Object { $_ -replace '^ {10}', '' }) -join "`n").TrimEnd()
} else { "" }
Test-Case "verify-main guard step exposes its actual run block to behavioral tests" ($guardScriptBody -match 'sort_by\(\.created_at\) \| last' -and $guardScriptBody -match 'gh run cancel "\$GITHUB_RUN_ID"') "the guard step is missing its latest-status selection or cancellation call, or its run block cannot be extracted for executable regression tests"
Test-Case "a 'find last green tip' step exists and only runs when the guard did not already skip" ($verifyMainWorkflowText -match 'find last green tip' -and $verifyMainWorkflowText -match "if:\s*steps\.guard\.outputs\.skip\s*!=\s*'true'") "no step computes the last green tip that scripts/verify.ps1 -AutoScopeBaseRef needs, or it is not gated on the unchanged-tip guard"
Test-Case "the verify step passes -AutoScopeBaseRef when a last-green sha was found, and runs unscoped otherwise" ($verifyMainWorkflowText -match '-AutoScopeBaseRef\s+"\$\{\{\s*steps\.lastgreen\.outputs\.sha\s*\}\}"' -and $verifyMainWorkflowText -match 'pwsh \./scripts/verify\.ps1[ \t]*(\|[^\r\n]*)?\r?\n') "verify-main.yml's own verify step does not conditionally forward the last-green sha, or lost its no-override fallback branch"

Write-Case "verify-main guard behavior for neighboring statuses"
$bashExe = if ($IsWindows) {
    $candidate = Join-Path (Split-Path (Split-Path (Get-Command git).Source -Parent) -Parent) "bin\bash.exe"
    if (Test-Path $candidate) { $candidate } else { $null }
} else {
    (Get-Command bash -ErrorAction SilentlyContinue).Source
}
if ($bashExe) {
    function Invoke-GuardFixture([string]$status, [string]$caseName) {
        $fixture = Join-Path ([System.IO.Path]::GetTempPath()) "verify-main-guard-$([guid]::NewGuid().ToString('N'))"
        $bin = Join-Path $fixture "bin"
        New-Item -ItemType Directory -Force -Path $bin | Out-Null
        $guardScript = Join-Path $fixture "guard.sh"
        $outputFile = Join-Path $fixture "github-output"
        $callsFile = Join-Path $fixture "gh-calls"
        $mockGh = @'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$MOCK_GH_CALLS"
if [[ "$1" == "api" ]]; then
  printf '%s' "$MOCK_VERIFY_MAIN_STATE"
elif [[ "$1" == "run" && "$2" == "cancel" ]]; then
  exit 0
else
  exit 91
fi
'@
        [System.IO.File]::WriteAllText($guardScript, $guardScriptBody + "`n", [System.Text.UTF8Encoding]::new($false))
        $mockGhPath = Join-Path $bin "gh"
        [System.IO.File]::WriteAllText($mockGhPath, $mockGh.Replace("`r`n", "`n"), [System.Text.UTF8Encoding]::new($false))
        if (-not $IsWindows) {
            $executableMode = [System.IO.UnixFileMode]::UserRead -bor [System.IO.UnixFileMode]::UserWrite -bor [System.IO.UnixFileMode]::UserExecute -bor [System.IO.UnixFileMode]::GroupRead -bor [System.IO.UnixFileMode]::GroupExecute -bor [System.IO.UnixFileMode]::OtherRead -bor [System.IO.UnixFileMode]::OtherExecute
            [System.IO.File]::SetUnixFileMode($mockGhPath, $executableMode)
        }
        [System.IO.File]::WriteAllText($outputFile, "", [System.Text.UTF8Encoding]::new($false))
        [System.IO.File]::WriteAllText($callsFile, "", [System.Text.UTF8Encoding]::new($false))

        $saved = @{
            PATH = $env:PATH
            GITHUB_REPOSITORY = $env:GITHUB_REPOSITORY
            GITHUB_SHA = $env:GITHUB_SHA
            GITHUB_RUN_ID = $env:GITHUB_RUN_ID
            GITHUB_OUTPUT = $env:GITHUB_OUTPUT
            MOCK_VERIFY_MAIN_STATE = $env:MOCK_VERIFY_MAIN_STATE
            MOCK_GH_CALLS = $env:MOCK_GH_CALLS
        }
        try {
            $env:PATH = "$bin$([System.IO.Path]::PathSeparator)$($saved.PATH)"
            $env:GITHUB_REPOSITORY = "owner/repo"
            $env:GITHUB_SHA = "abc123"
            $env:GITHUB_RUN_ID = "456"
            $env:GITHUB_OUTPUT = $outputFile
            $env:MOCK_VERIFY_MAIN_STATE = $status
            $env:MOCK_GH_CALLS = $callsFile
            $transcript = @(& $bashExe $guardScript 2>&1)
            $exitCode = $LASTEXITCODE
            $emitted = [System.IO.File]::ReadAllText($outputFile).Trim()
            $calls = [System.IO.File]::ReadAllText($callsFile)
            return [pscustomobject]@{ ExitCode = $exitCode; Output = ($transcript -join "`n"); Emitted = $emitted; Calls = $calls; Case = $caseName }
        }
        finally {
            foreach ($key in $saved.Keys) {
                if ($null -eq $saved[$key]) { Remove-Item "Env:$key" -ErrorAction SilentlyContinue }
                else { Set-Item "Env:$key" $saved[$key] }
            }
            Remove-Item -LiteralPath $fixture -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    $successGuard = Invoke-GuardFixture "success" "success"
    Test-Case "success emits skip=true and cancels this no-op run" ($successGuard.ExitCode -eq 0 -and $successGuard.Emitted -eq "skip=true" -and $successGuard.Calls -match '(?m)^run cancel 456$' -and $successGuard.Output -match 'successful verify-main-hourly status - cancelling') "a previously successful tip must emit skip=true and call gh run cancel so the no-op run cannot appear as success"

    $failureGuard = Invoke-GuardFixture "failure" "failure"
    Test-Case "failure emits skip=false and does not cancel" ($failureGuard.ExitCode -eq 0 -and $failureGuard.Emitted -eq "skip=false" -and $failureGuard.Calls -notmatch '(?m)^run cancel') "a failed status must rerun verification and must not cancel the workflow"
    Test-Case "failure branch says verification is being retried" ($failureGuard.Output -match 'failed verify-main-hourly status - rerunning verify-main') "the failure branch must record why the full verification runs again"

    $missingGuard = Invoke-GuardFixture "" "missing"
    Test-Case "missing status emits skip=false and does not cancel" ($missingGuard.ExitCode -eq 0 -and $missingGuard.Emitted -eq "skip=false" -and $missingGuard.Calls -notmatch '(?m)^run cancel' -and $missingGuard.Output -match 'has no verify-main-hourly status - running verify-main') "an absent status means the tip is unknown and verification must run"

    $pendingGuard = Invoke-GuardFixture "pending" "pending"
    Test-Case "non-success status emits skip=false and does not cancel" ($pendingGuard.ExitCode -eq 0 -and $pendingGuard.Emitted -eq "skip=false" -and $pendingGuard.Calls -notmatch '(?m)^run cancel' -and $pendingGuard.Output -match "status 'pending', not success - running verify-main") "pending/error states must be treated as unknown and verification must run"
} else {
    Test-Case "bash is available to execute verify-main guard regression cases" $false "bash is required for executable coverage of the workflow's guard branches"
}

# ---------------------------------------------------------------------------------------
# Part 2: behavioral tests against real, disposable git repositories
# ---------------------------------------------------------------------------------------

function New-ScopeFixtureRepo {
    $root = Join-Path ([System.IO.Path]::GetTempPath()) "rfg-vscope-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
    New-Item -ItemType Directory -Force -Path $root | Out-Null
    Push-Location $root
    try {
        & git init --quiet -b main .
        & git config user.email "test@example.invalid"
        & git config user.name "verify-scope test"

        New-Item -ItemType Directory -Force -Path (Join-Path $root "docs") | Out-Null
        New-Item -ItemType Directory -Force -Path (Join-Path $root "src") | Out-Null
        New-Item -ItemType Directory -Force -Path (Join-Path $root "scripts\tests") | Out-Null
        Set-Content -LiteralPath (Join-Path $root "docs\README.md") -Value "hello" -Encoding UTF8
        Set-Content -LiteralPath (Join-Path $root "src\Init.client.lua") -Value "-- init" -Encoding UTF8
        Set-Content -LiteralPath (Join-Path $root "scripts\widget.ps1") -Value "# widget" -Encoding UTF8
        Set-Content -LiteralPath (Join-Path $root "scripts\tests\widget.tests.ps1") -Value "# tests widget.ps1" -Encoding UTF8

        # A guarded path OUTSIDE scripts/ - the fixture shape of the real
        # .github/workflows/pr-gates.yml <-> scripts/tests/pr-gates-invariants-check.tests.ps1
        # pair. The guard names the file it guards in its own text, which is all
        # Get-IncrementalTestSelection's content-reference match needs, and all the real pair
        # does either. src/Init.client.lua, already in this fixture, is the opposite case:
        # outside scripts/ and named by no test at all.
        New-Item -ItemType Directory -Force -Path (Join-Path $root ".github\workflows") | Out-Null
        Set-Content -LiteralPath (Join-Path $root ".github\workflows\pr-gates.yml") -Value "name: pr-gates" -Encoding UTF8
        Set-Content -LiteralPath (Join-Path $root "scripts\tests\pr-gates-invariants-check.tests.ps1") -Value "# guards .github/workflows/pr-gates.yml" -Encoding UTF8

        & git add -A
        & git commit --quiet -m "base"

        # A fake 'origin/main' remote-tracking ref, exactly what a real clone/fetch produces -
        # Get-VerifyAutoScope diffs against this name (its default -BaseRef), not against a
        # local 'main' branch, matching how both real callers (pre-push's isolated clone, CI's
        # actions/checkout) name it.
        & git update-ref refs/remotes/origin/main refs/heads/main

        return $root
    }
    finally {
        Pop-Location
    }
}

function Add-FixtureCommit([string]$repo, [string]$path, [string]$content) {
    Push-Location $repo
    try {
        $full = Join-Path $repo $path
        New-Item -ItemType Directory -Force -Path (Split-Path $full -Parent) | Out-Null
        Set-Content -LiteralPath $full -Value $content -Encoding UTF8
        & git add -A
        & git commit --quiet -m "change $path"
        # A caller that hands this helper the content the file ALREADY has gets
        # "nothing to commit", an empty diff, and every assertion below it passing or failing
        # for a reason that has nothing to do with the code under test - found live while
        # writing this issue's own workflow-only case, which reused the fixture's initial
        # pr-gates.yml text verbatim and silently produced no commit at all. A fixture that
        # did not do what it says is worse than a missing one, so it fails loudly here.
        if ($LASTEXITCODE -ne 0) { throw "Add-FixtureCommit: git commit produced nothing for '$path' - the content handed in is identical to what is already committed, so the case below would test an empty diff" }
    }
    finally {
        Pop-Location
    }
}

Write-Case "PR workflow prepares scope from the checked-out merge's base parent in a shallow checkout"
$scopeStep = [regex]::Match($workflowText, '(?m)^        run: bash (scripts/prepare-pr-verify-scope\.sh)$').Groups[1].Value
Test-Case "both PR lanes prepare scope" (
    [regex]::Matches($workflowText, 'run: bash scripts/prepare-pr-verify-scope\.sh').Count -eq 2
) "both lanes need the base of the exact test tree"
if ($bashExe -and $scopeStep) {
    $source = New-ScopeFixtureRepo
    $clone = "$source-shallow"
    $old = @{ PR_HEAD_SHA = $env:PR_HEAD_SHA; PR_BASE_REF = $env:PR_BASE_REF; PR_NUMBER = $env:PR_NUMBER }
    try {
        $baseSha = & git -C $source rev-parse main
        & git -C $source checkout -qb topic
        Add-FixtureCommit $source 'scripts/widget.ps1' '# topic change'
        $env:PR_HEAD_SHA = & git -C $source rev-parse HEAD
        & git -C $source checkout -q main
        & git -C $source merge --no-ff -qm 'synthetic PR merge' topic
        $env:PR_NUMBER = '42'
        $env:PR_BASE_REF = 'main'
        & git clone --quiet --no-local --no-tags --depth=2 $source $clone
        Push-Location $clone
        try {
            $log = & $bashExe (Join-Path $script:RepoRoot $scopeStep) 2>&1
            $selected = Get-VerifyAutoScope -Root $clone
            $prepared = & git rev-parse --verify origin/main
            Test-Case "scope compares the base and merged tree" (
                $prepared -eq $baseSha -and $selected.Determined -and -not $selected.SkipInfra -and $selected.ChangedCount -eq 1
            ) "$log | $($selected.Reason)"
            $env:PR_BASE_REF = 'release'
            $log = & $bashExe (Join-Path $script:RepoRoot $scopeStep) 2>&1
            $fallback = Get-VerifyAutoScope -Root $clone
            Test-Case "no proven base yields full selection even after a prior run set origin/main" (
                -not $fallback.Determined -and (Get-PrInfraDecision -Scope $fallback) -eq 'full'
            ) "$log | $($fallback.Reason)"
        }
        finally { Pop-Location }
    }
    finally {
        foreach ($key in $old.Keys) { Set-Item "Env:$key" $old[$key] }
        Remove-Item -LiteralPath $source, $clone -Recurse -Force -ErrorAction SilentlyContinue
    }
}

$repo = New-ScopeFixtureRepo
try {
    Write-Case "docs-only diff: the infra tier skips"
    & git -C $repo checkout --quiet -b docs-only
    Add-FixtureCommit $repo "docs\README.md" "updated docs"
    $r = Get-VerifyAutoScope -Root $repo
    Test-Case "determined a scope" ($r.Determined) "Reason: $($r.Reason)"
    Test-Case "skips the infra tier" ($r.SkipInfra) "SkipInfra was `$false for a docs-only diff. Reason: $($r.Reason)"
    Test-Case "the reason line names what was found" ($r.Reason -match 'changed paths') "Reason: $($r.Reason)"
    & git -C $repo checkout --quiet main
    & git -C $repo branch -D docs-only --quiet 2>$null | Out-Null

    Write-Case "scripts/** diff: the infra tier stays, narrowed via the real selector"
    & git -C $repo checkout --quiet -b scripts-only
    Add-FixtureCommit $repo "scripts\widget.ps1" "# widget changed"
    $r = Get-VerifyAutoScope -Root $repo
    Test-Case "does not skip infra" (-not $r.SkipInfra) "Reason: $($r.Reason)"
    Test-Case "narrows to widget.tests.ps1 via the real Get-IncrementalTestSelection, not a re-implementation" ($r.OnlyInfraFiles -contains "widget.tests.ps1") "OnlyInfraFiles was: $($r.OnlyInfraFiles -join ', ')"
    & git -C $repo checkout --quiet main
    & git -C $repo branch -D scripts-only --quiet 2>$null | Out-Null

    # The game-surface case that used to sit here (a src/** change keeps the game tier and
    # still skips infra) lost its subject: there is no game tier, and Get-VerifyAutoScope no
    # longer computes a SkipGame half at all. The infra half it also asserted is covered by the
    # docs-only case above, which skips infra for the same reason.

    Write-Case "safety fallback: HEAD == merge-base(origin/main) - the verify-main.yml hourly full-repo run must not narrow to nothing"
    # No new commit on top of main: HEAD IS origin/main here, the same shape verify-main.yml's
    # hourly job produces (checks out main itself). This is the specific risk - a full-repo
    # safety check whose HEAD already equals its own
    # base must never be silently treated as "nothing changed".
    $r = Get-VerifyAutoScope -Root $repo
    Test-Case "NOT determined (falls back to a full run, not a false 'skip everything')" (-not $r.Determined) "Determined was `$true with SkipInfra=$($r.SkipInfra) - a full-repo safety run would have narrowed to nothing. Reason: $($r.Reason)"

    Write-Case "an explicit -BaseRef pointed at an ancestor commit narrows via the SAME function, never a weakening of the guard just proven above"
    # verify-main.yml's own "find last green tip" step never passes origin/main itself as
    # -BaseRef - it passes the SHA of an ancestor commit that already carried a green
    # verify-main-hourly status. Modeled here with a small, self-contained two-commit branch:
    # the first commit stands in for "the last green tip", the second (this branch's own HEAD)
    # for "the current, moved main tip" - deliberately NOT reusing origin/main for either side,
    # so this case cannot be satisfied by accidentally relying on the guard case just above.
    & git -C $repo checkout --quiet -b explicit-baseref
    Add-FixtureCommit $repo "scripts\lastgreen-marker.ps1" "# stand-in for the last green verify-main-hourly tip"
    $lastGreenSha = (& git -C $repo rev-parse HEAD)
    Add-FixtureCommit $repo "scripts\widget.ps1" "# widget changed since the last green tip"
    $r = Get-VerifyAutoScope -Root $repo -BaseRef $lastGreenSha
    Test-Case "determined a scope (the guard did not fire for this explicit ancestor -BaseRef)" ($r.Determined) "Reason: $($r.Reason)"
    Test-Case "does NOT skip the infra tier - the range since the last green tip touched scripts/" (-not $r.SkipInfra) "SkipInfra was `$true. Reason: $($r.Reason)"
    Test-Case "narrows to the guard for the file actually changed since the last green tip, not its own marker commit" ($r.OnlyInfraFiles -contains "widget.tests.ps1") "OnlyInfraFiles was: $($r.OnlyInfraFiles -join ', ')"
    & git -C $repo checkout --quiet main
    & git -C $repo branch -D explicit-baseref --quiet 2>$null | Out-Null

    Write-Case "a diff containing ONLY .github/workflows/*.yml does not narrow that file's own guards away"
    # The recorded defect (this repository's first pull request): the skip decision was
    # taken from a bare '^scripts/' match while the SELECTION naming which tests to run was fed a
    # different, wider path set. A workflow-only diff therefore answered "scripts/ was not touched",
    # the whole scripts/tests tier was skipped (24.7 s on CI against 197 s for the same commit's
    # full local run), and the selector - which names pr-gates-invariants-check.tests.ps1 and
    # pr-gates-review-skip.tests.ps1 for exactly this path - was never consulted. Those two files
    # are what keeps out a job-level `if:` publishing a `skipped` check run under a
    # required context's own name, blocking a pull request forever, so the one change class they
    # exist to guard was the one class that drove past them.
    & git -C $repo checkout --quiet -b workflow-only
    Add-FixtureCommit $repo ".github\workflows\pr-gates.yml" "name: pr-gates (a job-level if: would land right here)"
    $r = Get-VerifyAutoScope -Root $repo
    Test-Case "determined a scope" ($r.Determined) "Reason: $($r.Reason)"
    Test-Case "does NOT skip the infra tier" (-not $r.SkipInfra) "SkipInfra was `$true for a workflow-only diff - the old behavior, in which .github/workflows/pr-gates.yml's own guards never ran on the pull request that changed it. Reason: $($r.Reason)"
    Test-Case "narrows to the guard that names that workflow" ($r.OnlyInfraFiles -contains "pr-gates-invariants-check.tests.ps1") "OnlyInfraFiles was: $($r.OnlyInfraFiles -join ', ')"
    Test-Case "does not drag in an unrelated test - this is a narrowing, not a full-tier fallback" (-not ($r.OnlyInfraFiles -contains "widget.tests.ps1")) "OnlyInfraFiles was: $($r.OnlyInfraFiles -join ', ')"
    & git -C $repo checkout --quiet main
    & git -C $repo branch -D workflow-only --quiet 2>$null | Out-Null

    Write-Case "renaming the guarded workflow file (git mv) does not lose its guard"
    # Reproduced on a throwaway repo: `git diff --name-only`, even
    # with -M, reports ONLY the new name of a renamed file - `git mv pr-gates.yml
    # pr-gates2.yml` then diffing gives just "pr-gates2.yml". Before this fix, that meant the
    # rename's own diff carried no seed matching the literal text
    # "pr-gates-invariants-check.tests.ps1" already contains (".github/workflows/pr-gates.yml"),
    # zero guards were found, and the infra tier - the guard's OWN sole execution path in this
    # repository, per the issue - was skipped by the exact commit that renamed its target. This
    # is the negative-proof case: reverting scripts/lib/verify-scope.ps1's
    # --name-status -M change back to a bare --name-only diff makes the "does NOT skip" assertion
    # below fail (verified by hand while writing this fix).
    & git -C $repo checkout --quiet -b rename-guarded
    & git -C $repo mv ".github/workflows/pr-gates.yml" ".github/workflows/pr-gates-renamed.yml"
    & git -C $repo commit --quiet -m "rename guarded workflow file"
    $r = Get-VerifyAutoScope -Root $repo
    Test-Case "determined a scope" ($r.Determined) "Reason: $($r.Reason)"
    Test-Case "does NOT skip the infra tier" (-not $r.SkipInfra) "SkipInfra was `$true for a diff that only renames the guarded workflow file - the guard's own sole execution path would be skipped by the exact commit that renamed its target. Reason: $($r.Reason)"
    Test-Case "narrows to the guard that names the OLD filename (found only via the rename's old-path seed)" ($r.OnlyInfraFiles -contains "pr-gates-invariants-check.tests.ps1") "OnlyInfraFiles was: $($r.OnlyInfraFiles -join ', ')"
    & git -C $repo checkout --quiet main
    & git -C $repo branch -D rename-guarded --quiet 2>$null | Out-Null

    Write-Case "a STAGED but uncommitted rename (git mv, no commit) does not lose its guard either"
    # Same class of defect as the committed rename case above, one layer over: that fix covered
    # the COMMITTED-range loop (`git diff --name-status -M`); this fixture reproduces it for the
    # working-tree fold-in loop a few lines below it in verify-scope.ps1 (`git status --porcelain`),
    # which - before this fix - took only the NEW name off a "R  old -> new" porcelain line
    # (`($p -split '->')[-1]`), dropping the old path from the seed set. A staged-but-uncommitted
    # `git mv` of a guarded file reproduces exactly the same hole for the one code path the
    # committed-range fix left untouched. Negative-proof case: reverting the
    # `if ($p -match '->')` branch below back to keeping only the split's last element makes the
    # "does NOT skip" assertion fail (verified by hand while writing this fix).
    & git -C $repo checkout --quiet -b rename-guarded-staged
    # A real committed change first, unrelated to the rename: Get-VerifyAutoScope's own
    # HEAD-==-merge-base safety fallback (tested above) short-circuits before the working-tree
    # fold-in loop ever runs, so without this commit the case below would prove nothing about the
    # loop under test.
    Add-FixtureCommit $repo "docs\README.md" "touched so HEAD differs from merge-base"
    & git -C $repo mv ".github/workflows/pr-gates.yml" ".github/workflows/pr-gates-staged.yml"
    # No commit for the rename itself: it sits staged-but-uncommitted, exactly the shape
    # `git status --porcelain` reports as "R  old -> new" and `git diff --name-status -M HEAD`
    # (the committed-range loop) cannot see at all - only the working-tree fold-in loop folds
    # this rename in.
    $r = Get-VerifyAutoScope -Root $repo
    Test-Case "determined a scope" ($r.Determined) "Reason: $($r.Reason)"
    Test-Case "does NOT skip the infra tier" (-not $r.SkipInfra) "SkipInfra was `$true for a staged-but-uncommitted rename of the guarded workflow file. Reason: $($r.Reason)"
    Test-Case "narrows to the guard that names the OLD filename (found only via the staged rename's old-path seed)" ($r.OnlyInfraFiles -contains "pr-gates-invariants-check.tests.ps1") "OnlyInfraFiles was: $($r.OnlyInfraFiles -join ', ')"
    & git -C $repo reset --quiet --hard HEAD
    & git -C $repo checkout --quiet main
    & git -C $repo branch -D rename-guarded-staged --quiet 2>$null | Out-Null

    Write-Case "renaming the GUARD (test) file itself stays safe - it is still picked up as a changed test file (Case 1), not lost to a stale filename"
    # The reverse case the issue calls out as already safe: renaming the guard file itself is
    # exactly a change to a file matching `scripts/tests/*.tests.ps1`, so
    # Get-IncrementalTestSelection's Case 1 ("the changed path is itself an existing test file")
    # selects it directly under its new name via Test-Path - the same path every other renamed
    # test file takes. This does NOT exercise Case 3
    # (content-reference match): Case 1's own `continue` (scripts/lib/incremental-selection.ps1)
    # skips content-seed collection entirely for a path that already matched Case 1, so
    # content-match is never reached here. Case 3 has its own direct coverage at the
    # Get-IncrementalTestSelection level in scripts/tests/incremental-selection.tests.ps1
    # ("content-reference match: a lib file with no direct test, but dot-sourced by another
    # test file").
    #
    # Forward slashes, not backslashes (reviewer finding B1 on this PR): `git mv` with a
    # backslash-separated source path fails on a POSIX runner ("bad source, source=scripts\
    # tests\..."), the following commit produces nothing, HEAD stays == merge-base, and the
    # case's own first assertion (Determined) fails instead of the one it means to test - the
    # N1 case above this one already used forward slashes, this one had not.
    & git -C $repo checkout --quiet -b rename-guard-file
    & git -C $repo mv "scripts/tests/pr-gates-invariants-check.tests.ps1" "scripts/tests/pr-gates-invariants-check-renamed.tests.ps1"
    & git -C $repo commit --quiet -m "rename the guard file itself"
    $r = Get-VerifyAutoScope -Root $repo
    Test-Case "determined a scope" ($r.Determined) "Reason: $($r.Reason)"
    Test-Case "does NOT skip the infra tier (renaming the guard is still a scripts/tests change to a real test file)" (-not $r.SkipInfra) "Reason: $($r.Reason)"
    # Reviewer finding B1b: `-not $r.SkipInfra` alone is forced true by `$touchesScripts`
    # before Get-IncrementalTestSelection ever runs (the changed path itself is under
    # scripts/), so that assertion alone cannot fail for the reason its own comment claims -
    # it says nothing about whether the guard is actually still being selected under its new
    # name. This asserts the thing the case is actually about.
    Test-Case "the guard is still selected, now under its NEW filename" ($r.OnlyInfraFiles -contains "pr-gates-invariants-check-renamed.tests.ps1") "OnlyInfraFiles was: $($r.OnlyInfraFiles -join ', ')"
    & git -C $repo checkout --quiet main
    & git -C $repo branch -D rename-guard-file --quiet 2>$null | Out-Null

    Write-Case "the rule is 'no guard, no run', not 'never skip' - an UNGUARDED path outside scripts/ still skips the whole tier"
    # The other half, and the reason this fix is not a return to running everything on every pull
    # request: nothing in the tier names src/Init.client.lua, so nothing in the tier guards it.
    # Without this case the case above could be satisfied by never skipping again, which would
    # hand back the whole saving the narrowing exists for (~190 s of tier time, measured).
    & git -C $repo checkout --quiet -b unguarded-only
    Add-FixtureCommit $repo "src\Init.client.lua" "-- changed"
    $r = Get-VerifyAutoScope -Root $repo
    Test-Case "determined a scope" ($r.Determined) "Reason: $($r.Reason)"
    Test-Case "skips the infra tier" ($r.SkipInfra) "SkipInfra was `$false - the narrowing stopped narrowing anything. Reason: $($r.Reason)"
    Test-Case "and narrows nothing alongside the skip - the two answers never travel together" ($r.OnlyInfraFiles.Count -eq 0) "OnlyInfraFiles was: $($r.OnlyInfraFiles -join ', ')"
    & git -C $repo checkout --quiet main
    & git -C $repo branch -D unguarded-only --quiet 2>$null | Out-Null

    Write-Case "the invariant behind both cases - a skipped tier and a non-empty selection are never both true"
    # Stated as an invariant rather than a third example, because the defect was precisely two
    # answers computed from two different path sets and allowed to disagree. Checked over every
    # path class this fixture can produce, so a future path (a new top-level file, a new .github/
    # directory) is covered by adding one line to this table rather than by rediscovering the
    # class from another blocked pull request.
    foreach ($case in @(
            @{ Path = ".github\workflows\pr-gates.yml"; Body = "name: pr-gates (touched again)" },
            @{ Path = "docs\README.md"; Body = "docs touched" },
            @{ Path = "src\Init.client.lua"; Body = "-- touched again" },
            @{ Path = "scripts\widget.ps1"; Body = "# widget touched" },
            @{ Path = "top-level-note.txt"; Body = "nothing in the tier names this" }
        )) {
        $branch = "inv-" + ([guid]::NewGuid().ToString('N').Substring(0, 6))
        & git -C $repo checkout --quiet -b $branch
        Add-FixtureCommit $repo $case.Path $case.Body
        $r = Get-VerifyAutoScope -Root $repo
        # The rule stated directly, not by example: a skip is legitimate only when the selector
        # - asked independently here, about the very same changed path - finds nothing in the
        # tier that guards it. Any path class whose guards exist but were never consulted fails
        # this line, which is exactly what the workflow row does against the old prefix-based code.
        # Assigned bare, NOT wrapped in @(...): Get-IncrementalTestSelection returns its result
        # through a leading unary comma precisely so an empty answer survives as an empty array,
        # and wrapping the call in @() re-wraps that array inside another one - every count then
        # reads 1 and this assertion fails on paths nothing guards (reproduced while writing it).
        $independentSel = Get-IncrementalTestSelection -ChangedScriptsPaths @($case.Path -replace '\\', '/') -TestsDir (Join-Path $repo "scripts/tests")
        $independent = if ($null -eq $independentSel) { @() } else { $independentSel }
        Test-Case "$($case.Path): a skipped tier never carries a selection" (-not ($r.SkipInfra -and $r.OnlyInfraFiles.Count -gt 0)) "SkipInfra=$($r.SkipInfra) OnlyInfraFiles=$($r.OnlyInfraFiles -join ', ')"
        Test-Case "$($case.Path): the tier is skipped only when nothing in it guards that path" ((-not $r.SkipInfra) -or $independent.Count -eq 0) "SkipInfra=$($r.SkipInfra) while these tests name that path: $($independent -join ', ')"
        & git -C $repo checkout --quiet main
        & git -C $repo branch -D $branch --quiet 2>$null | Out-Null
    }

    Write-Case "PR selection - one reverse-reference hop, always-run tests, full set when unsure"
    $savedBase = (& git -C $repo rev-parse refs/remotes/origin/main)
    & git -C $repo checkout --quiet -b sel1339
    Add-FixtureCommit $repo "scripts\wrapper.ps1" ". `$PSScriptRoot\widget.ps1"
    Add-FixtureCommit $repo "scripts\tests\wrapper.tests.ps1" "# tests wrapper.ps1"
    Add-FixtureCommit $repo "scripts\tests\always.tests.ps1" "# mechanism test"
    Add-FixtureCommit $repo "scripts\orphan.ps1" "# nothing guards this"
    & git -C $repo update-ref refs/remotes/origin/main HEAD
    $always = @("always.tests.ps1", "missing.tests.ps1")

    Add-FixtureCommit $repo "scripts\widget.ps1" "# widget changed again"
    $r0 = Get-VerifyAutoScope -Root $repo
    Test-Case "depth 0 (default): wrapper's test is not selected" ($r0.OnlyInfraFiles -notcontains "wrapper.tests.ps1" -and $r0.OnlyInfraFiles -notcontains "always.tests.ps1") "default call changed behaviour: $($r0.OnlyInfraFiles -join ', ')"
    $r1 = Get-VerifyAutoScope -Root $repo -ClosureDepth 1 -AlwaysTests $always
    Test-Case "depth 1: the dependent script's test is selected (transitive miss of 36045481130)" ($r1.OnlyInfraFiles -contains "wrapper.tests.ps1" -and $r1.OnlyInfraFiles -contains "widget.tests.ps1") "OnlyInfraFiles: $($r1.OnlyInfraFiles -join ', ')"
    Test-Case "always-run test is added, a missing one is ignored" ($r1.OnlyInfraFiles -contains "always.tests.ps1" -and $r1.OnlyInfraFiles -notcontains "missing.tests.ps1") "OnlyInfraFiles: $($r1.OnlyInfraFiles -join ', ')"
    Test-Case "the reason names the hop and the always-run count" ($r1.Reason -match 'reverse links' -and $r1.Reason -match '\+1 always-run') "Reason: $($r1.Reason)"

    & git -C $repo update-ref refs/remotes/origin/main HEAD
    Add-FixtureCommit $repo "docs\README.md" "docs only, third"
    $r2 = Get-VerifyAutoScope -Root $repo -ClosureDepth 1 -AlwaysTests $always
    Test-Case "docs-only PR still runs the always-run tests, never zero" ((-not $r2.SkipInfra) -and ($r2.OnlyInfraFiles -contains "always.tests.ps1")) "SkipInfra=$($r2.SkipInfra) OnlyInfraFiles=$($r2.OnlyInfraFiles -join ', ')"

    & git -C $repo update-ref refs/remotes/origin/main HEAD
    Add-FixtureCommit $repo "scripts\orphan.ps1" "# orphan changed"
    $r3 = Get-VerifyAutoScope -Root $repo -ClosureDepth 1 -AlwaysTests $always
    Test-Case "scripts/ change no test is connected to: full set, not the always-run three (unsure => everything)" ((-not $r3.SkipInfra) -and $r3.OnlyInfraFiles.Count -eq 0) "SkipInfra=$($r3.SkipInfra) OnlyInfraFiles=$($r3.OnlyInfraFiles -join ', ')"

    # Ceiling on the reverse hop, and "empty diff" is determined-and-skipped.
    & git -C $repo update-ref refs/remotes/origin/main HEAD
    Add-FixtureCommit $repo "scripts\widget.ps1" "# widget changed, cap case"
    $rc = Get-VerifyAutoScope -Root $repo -ClosureDepth 1 -AlwaysTests $always -MaxSelected 1
    Test-Case "1853: selection above the ceiling falls back to depth 0 (direct guards only)" ($rc.OnlyInfraFiles -contains "widget.tests.ps1" -and $rc.OnlyInfraFiles -notcontains "wrapper.tests.ps1" -and $rc.Reason -match 'selection by direct links') "OnlyInfraFiles: $($rc.OnlyInfraFiles -join ', ') Reason: $($rc.Reason)"
    $rn = Get-VerifyAutoScope -Root $repo -ClosureDepth 1 -AlwaysTests $always -MaxSelected 50
    Test-Case "1853: selection under the ceiling keeps the reverse hop" ($rn.OnlyInfraFiles -contains "wrapper.tests.ps1") "OnlyInfraFiles: $($rn.OnlyInfraFiles -join ', ')"
    # Depth 0 itself above the ceiling: two directly-guarded scripts changed, cap 1 -> a hard bound.
    Add-FixtureCommit $repo "scripts\wrapper.ps1" "# wrapper changed, depth-0 cap case"
    $rd = Get-VerifyAutoScope -Root $repo -ClosureDepth 1 -AlwaysTests $always -MaxSelected 1
    $rdGuards = @($rd.OnlyInfraFiles | Where-Object { $_ -ne "always.tests.ps1" })
    Test-Case "1853: depth 0 above the ceiling is cut to the ceiling and labelled deferred" ($rdGuards.Count -eq 1 -and $rd.Reason -match 'deferred' -and (Get-PrInfraDecision -Scope $rd) -eq 'select') "OnlyInfraFiles: $($rd.OnlyInfraFiles -join ', ') Reason: $($rd.Reason)"
    $rdFull = Get-VerifyAutoScope -Root $repo -ClosureDepth 1 -AlwaysTests $always -MaxSelected 60
    Test-Case "1853: the same diff under the ceiling keeps both direct guards" ($rdFull.OnlyInfraFiles -contains "widget.tests.ps1" -and $rdFull.OnlyInfraFiles -contains "wrapper.tests.ps1" -and $rdFull.Reason -notmatch 'deferred') "OnlyInfraFiles: $($rdFull.OnlyInfraFiles -join ', ')"
    # The cut keeps the diff's own test file first, though it sorts after widget.tests.ps1.
    & git -C $repo update-ref refs/remotes/origin/main HEAD
    Add-FixtureCommit $repo "scripts\tests\aaa.tests.ps1" "# names scripts/cfg2231.json"
    & git -C $repo update-ref refs/remotes/origin/main HEAD
    Add-FixtureCommit $repo "scripts\cfg2231.json" "{}"
    Add-FixtureCommit $repo "scripts\tests\zzz.tests.ps1" "# names scripts/cfg2231.json"
    $rp = Get-VerifyAutoScope -Root $repo -ClosureDepth 1 -MaxSelected 1
    Test-Case "2231: above the ceiling the diff's own new test file survives the cut" ($rp.OnlyInfraFiles.Count -eq 1 -and $rp.OnlyInfraFiles -contains "zzz.tests.ps1" -and $rp.Reason -match 'deferred') "OnlyInfraFiles: $($rp.OnlyInfraFiles -join ', ') Reason: $($rp.Reason)"
    # Neighbour (a): the changed script's own <script>.tests.ps1 survives though it sorts after another direct guard.
    & git -C $repo update-ref refs/remotes/origin/main HEAD
    Add-FixtureCommit $repo "scripts\tests\aaa2231s.tests.ps1" "# names scripts/foo2231.ps1"
    Add-FixtureCommit $repo "scripts\tests\foo2231.tests.ps1" "# names scripts/foo2231.ps1"
    Add-FixtureCommit $repo "scripts\foo2231.ps1" "# foo"
    & git -C $repo update-ref refs/remotes/origin/main HEAD
    Add-FixtureCommit $repo "scripts\foo2231.ps1" "# foo changed"
    $rs = Get-VerifyAutoScope -Root $repo -ClosureDepth 1 -MaxSelected 1
    Test-Case "2231: above the ceiling the changed script's <script>.tests.ps1 survives the cut" ($rs.OnlyInfraFiles.Count -eq 1 -and $rs.OnlyInfraFiles -contains "foo2231.tests.ps1" -and $rs.Reason -match 'deferred') "OnlyInfraFiles: $($rs.OnlyInfraFiles -join ', ') Reason: $($rs.Reason)"
    # Neighbour (b): a MODIFIED (not new) test file survives the cut.
    & git -C $repo update-ref refs/remotes/origin/main HEAD
    Add-FixtureCommit $repo "scripts\cfg2231b.json" "{}"
    Add-FixtureCommit $repo "scripts\tests\aaa2231m.tests.ps1" "# names scripts/cfg2231b.json"
    Add-FixtureCommit $repo "scripts\tests\zzz2231m.tests.ps1" "# names scripts/cfg2231b.json"
    & git -C $repo update-ref refs/remotes/origin/main HEAD
    Add-FixtureCommit $repo "scripts\cfg2231b.json" "{ }"
    Add-FixtureCommit $repo "scripts\tests\zzz2231m.tests.ps1" "# names scripts/cfg2231b.json (modified)"
    $rm = Get-VerifyAutoScope -Root $repo -ClosureDepth 1 -MaxSelected 1
    Test-Case "2231: above the ceiling a modified (not new) test file survives the cut" ($rm.OnlyInfraFiles.Count -eq 1 -and $rm.OnlyInfraFiles -contains "zzz2231m.tests.ps1" -and $rm.Reason -match 'deferred') "OnlyInfraFiles: $($rm.OnlyInfraFiles -join ', ') Reason: $($rm.Reason)"
    # A learned link survives the cut though another guard of the same path sorts first.
    & git -C $repo update-ref refs/remotes/origin/main HEAD
    Add-FixtureCommit $repo "scripts\tests\aaa3292.tests.ps1" "# names docs/roles/worker.md"
    Add-FixtureCommit $repo "scripts\tests\pr-overlap-gate.tests.ps1" "# names docs/roles/worker.md"
    & git -C $repo update-ref refs/remotes/origin/main HEAD
    Add-FixtureCommit $repo "docs\roles\worker.md" "# worker changed"
    $rl = Get-VerifyAutoScope -Root $repo -ClosureDepth 1 -MaxSelected 1
    Test-Case "3292: above the ceiling a learned-link test survives the cut" ($rl.OnlyInfraFiles.Count -eq 1 -and $rl.OnlyInfraFiles -contains "pr-overlap-gate.tests.ps1" -and $rl.Reason -match 'deferred') "OnlyInfraFiles: $($rl.OnlyInfraFiles -join ', ') Reason: $($rl.Reason)"
    & git -C $repo update-ref refs/remotes/origin/main HEAD
    & git -C $repo commit --quiet --allow-empty -m "empty diff"
    $re = Get-VerifyAutoScope -Root $repo -ClosureDepth 1 -AlwaysTests $always -MaxSelected 60
    Test-Case "1853: nothing differs from base is determined and SkipInfra, not unsure" ($re.Determined -and $re.SkipInfra) "Determined=$($re.Determined) SkipInfra=$($re.SkipInfra) Reason: $($re.Reason)"
    # Behavioural: the decision verify.ps1's PR path acts on (empty != unsure, for both scopes).
    Test-Case "1853: PR decision on an empty diff is skip, not full" ((Get-PrInfraDecision -Scope $re) -eq 'skip') "decision: $(Get-PrInfraDecision -Scope $re)"
    Test-Case "1853: PR decision on a mapped diff is select" ((Get-PrInfraDecision -Scope $rc) -eq 'select') "decision: $(Get-PrInfraDecision -Scope $rc)"
    Test-Case "1853: PR decision on an undetermined or missing scope is full" ((Get-PrInfraDecision -Scope ([pscustomobject]@{ Determined = $false; SkipInfra = $false; OnlyInfraFiles = @() })) -eq 'full' -and (Get-PrInfraDecision -Scope $null) -eq 'full') "undetermined/null scope did not give full"
    Test-Case "1853: PR decision on scripts/ touched with nothing mapped is full" ((Get-PrInfraDecision -Scope $r3) -eq 'full') "decision: $(Get-PrInfraDecision -Scope $r3)"
    $verifyText = Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot "..\verify.ps1")
    Test-Case "1853: verify.ps1 PR path routes through Get-PrInfraDecision and passes the ceiling" ($verifyText -match 'Get-PrInfraDecision -Scope \$prScope' -and $verifyText -match '-MaxSelected \$script:PrInfraMaxSelected' -and $script:PrInfraMaxSelected -eq 60) "verify.ps1 does not call Get-PrInfraDecision or lacks the ceiling"

    & git -C $repo update-ref refs/remotes/origin/main $savedBase
    & git -C $repo checkout --quiet main
    & git -C $repo branch -D sel1339 --quiet 2>$null | Out-Null

    Write-Case "PR diffs matching anwisa-template's actual trigger select the five moved contracts"
    Test-Case "required verify enables the template contract selection" (
        $verifyCode -match '(?m)^\s*\$prScope = Get-VerifyAutoScope [^\r\n]+ -IncludeTemplateContracts$'
    ) "the required verify call did not opt in"
    $contracts = @(
        'anwisa-game-main-red.tests.ps1', 'anwisa-install-update.tests.ps1',
        'anwisa-template.tests.ps1'
    )
    & git -C $repo checkout --quiet -b template-contracts
    foreach ($config in @('.github/workflows/anwisa-template.yml', 'scripts/test-lanes.json')) {
        Copy-Item -LiteralPath (Join-Path $script:RepoRoot $config) -Destination (Join-Path $repo $config)
    }
    foreach ($contract in $contracts) {
        Set-Content -LiteralPath (Join-Path $repo "scripts/tests/$contract") -Value '# stand-in contract'
    }
    & git -C $repo add -A
    & git -C $repo commit --quiet -m 'Set up template contracts'
    $contractBase = (& git -C $repo rev-parse HEAD)
    & git -C $repo update-ref refs/remotes/origin/main $contractBase
    foreach ($path in @('scripts/anwisa/mac/hooks/reaction-triage.sh', 'README.md', 'scripts/anwisa-other/widget.ps1')) {
        & git -C $repo checkout --quiet --detach $contractBase
        Add-FixtureCommit $repo $path '# changed'
        $scope = Get-VerifyAutoScope -Root $repo -ClosureDepth 1 -MaxSelected 1 -IncludeTemplateContracts
        $selectedContracts = @($scope.OnlyInfraFiles | Where-Object { $_ -in $contracts })
        if ($path -like 'scripts/anwisa-other/*') {
            Test-Case "a similarly named directory keeps ordinary diff selection" (
                (Get-PrInfraDecision -Scope $scope) -eq 'select' -and
                ($scope.OnlyInfraFiles -join ',') -eq 'widget.tests.ps1'
            ) "$($scope.Reason). Selected: $($scope.OnlyInfraFiles -join ', ')"
        }
        else {
            Test-Case "$path selects all five contracts beyond the ordinary selection ceiling" (
                (Get-PrInfraDecision -Scope $scope) -eq 'select' -and $selectedContracts.Count -eq $contracts.Count
            ) "$($scope.Reason). Selected contracts: $($selectedContracts -join ', ')"
        }
    }
    & git -C $repo checkout --quiet main
    & git -C $repo update-ref refs/remotes/origin/main $savedBase

    Write-Case "safety fallback: origin/main does not resolve at all - unknown base, full run"
    & git -C $repo update-ref -d refs/remotes/origin/main
    $r = Get-VerifyAutoScope -Root $repo
    Test-Case "NOT determined" (-not $r.Determined) "Determined was `$true with no origin/main to diff against. Reason: $($r.Reason)"

    Complete-Tests
}
finally {
    Remove-Item -Recurse -Force -LiteralPath $repo -ErrorAction SilentlyContinue
}
