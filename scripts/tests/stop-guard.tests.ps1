# Self-tests for scripts/hooks/stop-guard.ps1: the harness-level Stop/SubagentStop
# hook that makes "the agent ends its turn while waiting on a monitor/background task"
# physically impossible to do silently (variant A of that issue).
#
# Every case here runs the REAL production hook script, unmodified, through the same wire
# contract Claude Code uses: JSON on the child process's stdin, exit code + stderr read back -
# same proof shape as scripts/tests/deny-main-checkout-writes.tests.ps1, whose
# own header explains why this is what AC-1/AC-2's "proven by attempting the action, not by
# reading config" needs at the script level.
#
# The stdin-delivery mechanism (Invoke-ProcessWithStdin below) is a deliberate, disclosed COPY
# of deny-main-checkout-writes.tests.ps1's own function of the same name, not a shared import -
# see that file's own extensive header for the full BOM-defect story this
# routing works around on both Windows PowerShell 5.1 and pwsh 7/macOS/Linux. Hoisting it into
# _harness.ps1 so every hook test shares one copy is a real improvement (flagged separately,
# not done here) - this file stays a working, independently-provable copy rather than a change
# to shared test infrastructure that ~80 other *.tests.ps1 files also load, which is out of
# scope here.

. "$PSScriptRoot\_harness.ps1"
. "$PSScriptRoot\helpers\invoke-hook-inproc.ps1"

$hookScript = Join-Path (Join-Path $script:RepoRoot "scripts") (Join-Path "hooks" "stop-guard.ps1")

function Resolve-Pwsh7 {
    $cmd = Get-Command pwsh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { return $cmd.Source }
    throw "pwsh (PowerShell 7) was not found on PATH - this hook requires it, and its own tests cannot prove anything without it (skill dev-process 1.4)."
}
$script:Pwsh7Path = Resolve-Pwsh7

# See deny-main-checkout-writes.tests.ps1 for the full rationale of every branch below - this is
# a byte-for-byte copy of that file's own Invoke-ProcessWithStdin, needed for the identical
# reason: this hook also reads real, possibly-Cyrillic JSON off stdin, and the same BOM defect
# class applies to any hook test that feeds a child process stdin this way.
function Invoke-ProcessWithStdin([string]$exePath, [string[]]$exeArgs, [string]$stdinText) {
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)

    if (Test-IsWindowsPlatform) {
        $childCommand = '"' + $exePath + '" ' + (($exeArgs | ForEach-Object {
                    if ($_ -match '[\s"]') { '"' + ($_ -replace '"', '\"') + '"' } else { $_ }
                }) -join ' ')

        $tmpStdin = Join-Path ([System.IO.Path]::GetTempPath()) ("rfg-hook-stdin-$PID-" + [guid]::NewGuid().ToString('N').Substring(0, 8) + ".json")
        [System.IO.File]::WriteAllText($tmpStdin, $stdinText, $utf8NoBom)
        try {
            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = "cmd.exe"
            $psi.Arguments = '/c "' + $childCommand + ' < "' + $tmpStdin + '""'
            $psi.UseShellExecute = $false
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $psi.StandardOutputEncoding = $utf8NoBom
            $psi.StandardErrorEncoding = $utf8NoBom
            $psi.CreateNoWindow = $true
            $proc = [System.Diagnostics.Process]::Start($psi)
            $stdout = $proc.StandardOutput.ReadToEnd()
            $stderr = $proc.StandardError.ReadToEnd()
            $proc.WaitForExit()
            return [pscustomobject]@{ ExitCode = $proc.ExitCode; Stdout = $stdout; Stderr = $stderr }
        }
        finally {
            Remove-Item -LiteralPath $tmpStdin -Force -ErrorAction SilentlyContinue
        }
    }

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $exePath
    foreach ($a in $exeArgs) { $psi.ArgumentList.Add($a) }
    $psi.UseShellExecute = $false
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardInputEncoding = $utf8NoBom
    $psi.StandardOutputEncoding = $utf8NoBom
    $psi.StandardErrorEncoding = $utf8NoBom
    $psi.CreateNoWindow = $true
    $proc = [System.Diagnostics.Process]::Start($psi)
    $proc.StandardInput.Write($stdinText)
    $proc.StandardInput.Close()
    $stdout = $proc.StandardOutput.ReadToEnd()
    $stderr = $proc.StandardError.ReadToEnd()
    $proc.WaitForExit()
    return [pscustomobject]@{ ExitCode = $proc.ExitCode; Stdout = $stdout; Stderr = $stderr }
}

# The first $script:RealProcessCases calls go through a real child pwsh (the exact stdin/stdout/
# exit-code contract, BOM included); the rest run in-process (one pwsh per case made this file
# one of the slowest infra tests). See scripts/tests/helpers/invoke-hook-inproc.ps1 for
# what the in-process runner does and does not reproduce.
$script:RealProcessCases = 3
function Invoke-HookWithStdin([string]$jsonInput) {
    if ($script:RealProcessCases -gt 0) {
        $script:RealProcessCases--
        return Invoke-ProcessWithStdin $script:Pwsh7Path @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $hookScript) $jsonInput
    }
    return Invoke-HookInProcess -HookPath $hookScript -StdinText $jsonInput
}

function Test-IsAllowed($result) {
    return ($result.ExitCode -eq 0)
}

function Test-IsBlocked($result) {
    return ($result.ExitCode -eq 2)
}

# --- payload builder ---------------------------------------------------------------------

# $script:NeutralCwd deliberately has NO git ancestry at all: every case that is not explicitly
# exercising the branch-ahead-of-origin check (2) passes this, so a test aimed at the
# background-task or last-assistant-message checks can never accidentally trip check (2) or be
# accidentally allowed BY it (fail-open on "no git here" would read as a false pass for the
# wrong reason).
$script:FixtureRoot = Join-Path $script:LockRoot "stop-guard-scratch"
New-Item -ItemType Directory -Force -Path $script:FixtureRoot | Out-Null
$script:NeutralCwd = Join-Path $script:FixtureRoot "no-git"
New-Item -ItemType Directory -Force -Path $script:NeutralCwd | Out-Null

# Russian assistant messages are built from \uXXXX escapes so this file stays ASCII:
# agent messages to the owner can be in Russian, so the hook must keep reading that language.
function Ru([string]$s) { return [regex]::Unescape($s) }

function New-StopJson([hashtable]$Overrides = @{}, [string]$HookEvent = "Stop") {
    $payload = [ordered]@{
        session_id             = "test-session"
        transcript_path        = "test-transcript"
        cwd                    = $script:NeutralCwd
        permission_mode        = "default"
        hook_event_name        = $HookEvent
        stop_hook_active       = $false
        last_assistant_message = ""
        background_tasks       = @()
        session_crons          = @()
    }
    foreach ($k in $Overrides.Keys) { $payload[$k] = $Overrides[$k] }
    return ($payload | ConvertTo-Json -Depth 8 -Compress)
}

# --- git fixtures for check (2): branch ahead of its own origin counterpart ----------------
#
# A throwaway repo + bare "origin" pair per scenario, entirely separate from this project's own
# repo/worktree - stop-guard.ps1 only ever looks at the `cwd` it is handed, unlike
# deny-main-checkout-writes.ps1, which deliberately resolves against ITS OWN repo. That
# independence is what lets this file build minimal, disposable fixtures instead of needing a
# real worktree of the anwisa repo itself.
$script:PrevEap = $ErrorActionPreference
$ErrorActionPreference = "Continue"

function New-ScratchGitRepo([string]$Name) {
    $root = Join-Path $script:FixtureRoot $Name
    $work = Join-Path $root "work"
    $originBare = Join-Path $root "origin.git"
    New-Item -ItemType Directory -Force -Path $work | Out-Null
    & git init -q $work 2>$null | Out-Null
    & git -C $work config user.email "stop-guard-test@example.com" 2>$null | Out-Null
    & git -C $work config user.name "stop-guard-test" 2>$null | Out-Null
    & git init -q --bare $originBare 2>$null | Out-Null
    & git -C $work remote add origin $originBare 2>$null | Out-Null
    Set-Content -LiteralPath (Join-Path $work "readme.txt") -Value "init" -Encoding UTF8
    & git -C $work add -A 2>$null | Out-Null
    & git -C $work commit -q -m "init" 2>$null | Out-Null
    & git -C $work branch -M main 2>$null | Out-Null
    & git -C $work push -q -u origin main 2>$null | Out-Null
    if ($LASTEXITCODE -ne 0) {
        throw "New-ScratchGitRepo('$Name'): failed to set up the fixture repo (skill dev-process 1.4 - a fixture that silently fails to build proves nothing)."
    }
    return $work
}

function Add-UnpushedCommit([string]$Work, [string]$FileName = "change.txt") {
    Set-Content -LiteralPath (Join-Path $Work $FileName) -Value ([guid]::NewGuid().ToString()) -Encoding UTF8
    & git -C $Work add -A 2>$null | Out-Null
    & git -C $Work commit -q -m "unpushed change" 2>$null | Out-Null
}

# Scenario A: canonical branch shape, one real unpushed commit ahead of its own upstream.
$script:AheadRepo = New-ScratchGitRepo "ahead"
& git -C $script:AheadRepo checkout -q -b chore/issue-999 2>$null | Out-Null
& git -C $script:AheadRepo push -q -u origin chore/issue-999 2>$null | Out-Null
Add-UnpushedCommit $script:AheadRepo

# Scenario B: same canonical branch shape, fully pushed - the explicit negative case (AC: a
# clean state, everything pushed, must NOT block).
$script:CleanRepo = New-ScratchGitRepo "clean"
& git -C $script:CleanRepo checkout -q -b feature/issue-1000 2>$null | Out-Null
& git -C $script:CleanRepo push -q -u origin feature/issue-1000 2>$null | Out-Null

# Scenario C: unpushed commit, but the branch name does NOT match this repo's claimed-task
# shape - proves check (2) is scoped to fix|feature|chore/issue-<N>, not every branch.
$script:OffShapeRepo = New-ScratchGitRepo "off-shape"
& git -C $script:OffShapeRepo checkout -q -b notes/scratch 2>$null | Out-Null
& git -C $script:OffShapeRepo push -q -u origin notes/scratch 2>$null | Out-Null
Add-UnpushedCommit $script:OffShapeRepo

# Scenario D: canonical branch shape, real commit, but NEVER pushed at all - no upstream
# configured, so `@{u}` itself fails. This is exactly the shape of both recorded incidents
# (real commits, nothing pushed to origin at all), so the hook
# falls back to comparing against `origin/main` instead of skipping the check - see
# stop-guard.ps1's own comment at check (2) for the decision. This must now block.
$script:NoUpstreamRepo = New-ScratchGitRepo "no-upstream"
& git -C $script:NoUpstreamRepo checkout -q -b fix/issue-1001 2>$null | Out-Null
Add-UnpushedCommit $script:NoUpstreamRepo

# Scenario E: canonical branch shape, no upstream, but freshly branched off origin/main with NO
# commits of its own yet - the false-positive check for the no-upstream fallback: a worktree just
# created and untouched must not block just because it lacks upstream tracking.
$script:NoUpstreamFreshRepo = New-ScratchGitRepo "no-upstream-fresh"
& git -C $script:NoUpstreamFreshRepo checkout -q -b feature/issue-1002 2>$null | Out-Null

# Scenario F: loop runs create branches with --no-track, so a branch pushed by an
# explicit refspec has `origin/<branch>` but no upstream. Fully pushed: must not block, although
# its commits are ahead of origin/main.
$script:NoTrackPushedRepo = New-ScratchGitRepo "no-track-pushed"
& git -C $script:NoTrackPushedRepo checkout -q -b fix/issue-1003 2>$null | Out-Null
Add-UnpushedCommit $script:NoTrackPushedRepo
& git -C $script:NoTrackPushedRepo push -q origin "HEAD:refs/heads/fix/issue-1003" 2>$null | Out-Null

# Scenario G: same shape, then one more commit not pushed - blocks against origin/<branch>.
$script:NoTrackAheadRepo = New-ScratchGitRepo "no-track-ahead"
& git -C $script:NoTrackAheadRepo checkout -q -b fix/issue-1004 2>$null | Out-Null
Add-UnpushedCommit $script:NoTrackAheadRepo
& git -C $script:NoTrackAheadRepo push -q origin "HEAD:refs/heads/fix/issue-1004" 2>$null | Out-Null
Add-UnpushedCommit $script:NoTrackAheadRepo "more.txt"

$ErrorActionPreference = $script:PrevEap

# --- (0) loop protection: stop_hook_active always wins, even over a real violation ----------

Write-Case "stop_hook_active=true allows the stop even with unpushed commits AND waiting language present (AC-1: infinite-loop protection first)"
$json0 = New-StopJson @{
    stop_hook_active       = $true
    cwd                    = $script:AheadRepo
    last_assistant_message = "I'll wait for the deploy monitor notification and then carry on."
}
$r0 = Invoke-HookWithStdin $json0
Test-Case "allowed" (Test-IsAllowed $r0) ("exit=" + $r0.ExitCode + " stderr=" + $r0.Stderr)

# --- negative test (required by the acceptance criteria): a clean state never blocks -------

Write-Case "Clean state - everything pushed, no waiting language, no live background tasks - is NOT blocked"
$jsonClean = New-StopJson @{
    cwd                    = $script:CleanRepo
    last_assistant_message = "Done. Opened PR #123 and armed auto-merge. Ending the turn."
}
$rClean = Invoke-HookWithStdin $jsonClean
Test-Case "allowed" (Test-IsAllowed $rClean) ("exit=" + $rClean.ExitCode + " stderr=" + $rClean.Stderr)

Write-Case "Clean state via SubagentStop (same script, same event-agnostic logic) is NOT blocked"
$jsonCleanSub = New-StopJson -HookEvent "SubagentStop" -Overrides @{
    cwd                    = $script:CleanRepo
    last_assistant_message = "Search complete, returning results."
    agent_id               = "agent-test-1"
    agent_type             = "Explore"
}
$rCleanSub = Invoke-HookWithStdin $jsonCleanSub
Test-Case "allowed" (Test-IsAllowed $rCleanSub) ("exit=" + $rCleanSub.ExitCode + " stderr=" + $rCleanSub.Stderr)

# --- (1) background_tasks: a still-running task blocks --------------------------------------

Write-Case "A background task with status 'running' blocks the stop"
$jsonBg = New-StopJson @{
    background_tasks = @(
        @{ id = "task-1"; type = "shell"; status = "running"; description = "git push origin chore/issue-43" }
    )
}
$rBg = Invoke-HookWithStdin $jsonBg
Test-Case "blocked" (Test-IsBlocked $rBg) ("exit=" + $rBg.ExitCode + " stdout=" + $rBg.Stdout)
Test-Case "reason names the task" ($rBg.Stderr -match 'git push') $rBg.Stderr
Test-Case "reason names the working technique" ($rBg.Stderr -match 'oll') $rBg.Stderr

Write-Case "background_tasks that are all completed/failed do not block"
$jsonBgDone = New-StopJson @{
    background_tasks = @(
        @{ id = "task-1"; type = "shell"; status = "completed"; description = "git push" },
        @{ id = "task-2"; type = "shell"; status = "failed"; description = "flaky retry" }
    )
}
$rBgDone = Invoke-HookWithStdin $jsonBgDone
Test-Case "allowed" (Test-IsAllowed $rBgDone) ("exit=" + $rBgDone.ExitCode + " stderr=" + $rBgDone.Stderr)

Write-Case "An empty background_tasks array does not block"
$jsonBgEmpty = New-StopJson @{ background_tasks = @() }
$rBgEmpty = Invoke-HookWithStdin $jsonBgEmpty
Test-Case "allowed" (Test-IsAllowed $rBgEmpty) ("exit=" + $rBgEmpty.ExitCode + " stderr=" + $rBgEmpty.Stderr)

# --- (2) deterministic: branch ahead of its own origin counterpart --------------------------

Write-Case "A canonical claimed-task branch with a real unpushed commit blocks the stop"
$jsonAhead = New-StopJson @{ cwd = $script:AheadRepo }
$rAhead = Invoke-HookWithStdin $jsonAhead
Test-Case "blocked" (Test-IsBlocked $rAhead) ("exit=" + $rAhead.ExitCode + " stdout=" + $rAhead.Stdout)
Test-Case "reason names the branch" ($rAhead.Stderr -match 'chore/issue-999') $rAhead.Stderr
Test-Case "reason says push/finish the PR" ($rAhead.Stderr -match '(?i)push') $rAhead.Stderr

Write-Case "The same canonical branch, fully pushed (0 ahead), does not block"
$jsonAheadZero = New-StopJson @{ cwd = $script:CleanRepo }
$rAheadZero = Invoke-HookWithStdin $jsonAheadZero
Test-Case "allowed" (Test-IsAllowed $rAheadZero) ("exit=" + $rAheadZero.ExitCode + " stderr=" + $rAheadZero.Stderr)

Write-Case "An unpushed commit on a branch that does NOT match fix|feature|chore/issue-N is out of scope for check (2) and does not block"
$jsonOffShape = New-StopJson @{ cwd = $script:OffShapeRepo }
$rOffShape = Invoke-HookWithStdin $jsonOffShape
Test-Case "allowed" (Test-IsAllowed $rOffShape) ("exit=" + $rOffShape.ExitCode + " stderr=" + $rOffShape.Stderr)

Write-Case "A canonical branch with a real commit but NO upstream configured at all now blocks via the origin/main fallback"
$jsonNoUpstream = New-StopJson @{ cwd = $script:NoUpstreamRepo }
$rNoUpstream = Invoke-HookWithStdin $jsonNoUpstream
Test-Case "blocked" (Test-IsBlocked $rNoUpstream) ("exit=" + $rNoUpstream.ExitCode + " stdout=" + $rNoUpstream.Stdout)
Test-Case "reason names the branch" ($rNoUpstream.Stderr -match 'fix/issue-1001') $rNoUpstream.Stderr
Test-Case "reason names the no-upstream fallback" ($rNoUpstream.Stderr -match "(?i)origin/main.*no upstream") $rNoUpstream.Stderr

Write-Case "A canonical branch with NO upstream but also NO commits ahead of origin/main (freshly branched, untouched) does not block (no-upstream false-positive check)"
$jsonNoUpstreamFresh = New-StopJson @{ cwd = $script:NoUpstreamFreshRepo }
$rNoUpstreamFresh = Invoke-HookWithStdin $jsonNoUpstreamFresh
Test-Case "allowed" (Test-IsAllowed $rNoUpstreamFresh) ("exit=" + $rNoUpstreamFresh.ExitCode + " stderr=" + $rNoUpstreamFresh.Stderr)

Write-Case "A --no-track branch pushed by explicit refspec (origin/<branch> exists, no upstream) does not block"
$rNoTrackPushed = Invoke-HookWithStdin (New-StopJson @{ cwd = $script:NoTrackPushedRepo })
Test-Case "allowed" (Test-IsAllowed $rNoTrackPushed) ("exit=" + $rNoTrackPushed.ExitCode + " stderr=" + $rNoTrackPushed.Stderr)

Write-Case "A --no-track branch with a commit beyond its pushed origin/<branch> blocks, naming that ref"
$rNoTrackAhead = Invoke-HookWithStdin (New-StopJson @{ cwd = $script:NoTrackAheadRepo })
Test-Case "blocked" (Test-IsBlocked $rNoTrackAhead) ("exit=" + $rNoTrackAhead.ExitCode + " stdout=" + $rNoTrackAhead.Stdout)
Test-Case "reason counts 1 commit against origin/fix/issue-1004" ($rNoTrackAhead.Stderr -match "1 commit\(s\) not on 'origin/fix/issue-1004'") $rNoTrackAhead.Stderr

Write-Case "A cwd with no git ancestry at all never trips check (2)"
$jsonNoGit = New-StopJson @{ cwd = $script:NeutralCwd }
$rNoGit = Invoke-HookWithStdin $jsonNoGit
Test-Case "allowed" (Test-IsAllowed $rNoGit) ("exit=" + $rNoGit.ExitCode + " stderr=" + $rNoGit.Stderr)

Write-Case "A cwd field pointing at a directory that does not exist on disk fails open"
$jsonMissingCwd = New-StopJson @{ cwd = (Join-Path $script:FixtureRoot "does-not-exist") }
$rMissingCwd = Invoke-HookWithStdin $jsonMissingCwd
Test-Case "allowed" (Test-IsAllowed $rMissingCwd) ("exit=" + $rMissingCwd.ExitCode + " stderr=" + $rMissingCwd.Stderr)

# --- (3) heuristic: last_assistant_message reads as waiting on a monitor -------------------

Write-Case "English first-person waiting-on-monitor language blocks the stop"
$jsonWaitEn = New-StopJson @{ last_assistant_message = "I'll wait for the deploy monitor notification and then carry on." }
$rWaitEn = Invoke-HookWithStdin $jsonWaitEn
Test-Case "blocked" (Test-IsBlocked $rWaitEn) ("exit=" + $rWaitEn.ExitCode + " stdout=" + $rWaitEn.Stdout)
Test-Case "reason names the working technique" ($rWaitEn.Stderr -match '(?i)poll') $rWaitEn.Stderr

Write-Case "A dropped-subject gerund waiting-on-monitor report also blocks"
$jsonWaitEn2 = New-StopJson @{ last_assistant_message = "Waiting on the nightly-run monitor to signal success before I merge." }
$rWaitEn2 = Invoke-HookWithStdin $jsonWaitEn2
Test-Case "blocked" (Test-IsBlocked $rWaitEn2) ("exit=" + $rWaitEn2.ExitCode + " stdout=" + $rWaitEn2.Stdout)

Write-Case "Russian waiting-on-monitor language blocks the stop too"
# Russian input (built from escapes): "I'm waiting for the monitor's notification, then I'll continue."
$jsonWaitRu = New-StopJson @{ last_assistant_message = (Ru '\u0416\u0434\u0443 \u0443\u0432\u0435\u0434\u043e\u043c\u043b\u0435\u043d\u0438\u044f \u043e\u0442 \u043c\u043e\u043d\u0438\u0442\u043e\u0440\u0430, \u043f\u043e\u0442\u043e\u043c \u043f\u0440\u043e\u0434\u043e\u043b\u0436\u0443.') }
$rWaitRu = Invoke-HookWithStdin $jsonWaitRu
Test-Case "blocked" (Test-IsBlocked $rWaitRu) ("exit=" + $rWaitRu.ExitCode + " stdout=" + $rWaitRu.Stdout)

# Round 7 (a side finding of an earlier review): the bare "wait...monitor" /
# "monitor...wait" pair above (and its RU "zhd...monitor" mirror) had no negative control at
# all - four recorded completed-work reports false-blocked on head `29e0234`. The positive
# cases above (the recorded incident wording, both EN and RU) must keep blocking; these four
# negatives are the exact recorded reports that must not.
Write-Case "'waiting-on-monitor' as a noun-compound describing removed code does not block (no false positive)"
$jsonWaitMonitorFp1 = New-StopJson @{ last_assistant_message = "Removed the waiting-on-monitor branch from the dispatcher; the monitor now polls in-turn. Done, nothing outstanding." }
$rWaitMonitorFp1 = Invoke-HookWithStdin $jsonWaitMonitorFp1
Test-Case "allowed" (Test-IsAllowed $rWaitMonitorFp1) ("exit=" + $rWaitMonitorFp1.ExitCode + " stderr=" + $rWaitMonitorFp1.Stderr)

Write-Case "'no need to wait any longer' (explicit negation) does not block (no false positive)"
$jsonWaitMonitorFp2 = New-StopJson @{ last_assistant_message = "The build monitor is green, so there is no need to wait any longer. Merged and closed." }
$rWaitMonitorFp2 = Invoke-HookWithStdin $jsonWaitMonitorFp2
Test-Case "allowed" (Test-IsAllowed $rWaitMonitorFp2) ("exit=" + $rWaitMonitorFp2.ExitCode + " stderr=" + $rWaitMonitorFp2.Stderr)

Write-Case "Russian 'zhdat' bol'she nechego' (explicit negation) does not block (no false positive)"
# Russian input (built from escapes): "Done. Monitoring is set up, there is nothing more to wait for, the task is closed."
$jsonZhdMonitorFp = New-StopJson @{ last_assistant_message = (Ru '\u0413\u043e\u0442\u043e\u0432\u043e. \u041c\u043e\u043d\u0438\u0442\u043e\u0440\u0438\u043d\u0433 \u043d\u0430\u0441\u0442\u0440\u043e\u0435\u043d, \u0436\u0434\u0430\u0442\u044c \u0431\u043e\u043b\u044c\u0448\u0435 \u043d\u0435\u0447\u0435\u0433\u043e, \u0437\u0430\u0434\u0430\u0447\u0430 \u0437\u0430\u043a\u0440\u044b\u0442\u0430.') }
$rZhdMonitorFp = Invoke-HookWithStdin $jsonZhdMonitorFp
Test-Case "allowed" (Test-IsAllowed $rZhdMonitorFp) ("exit=" + $rZhdMonitorFp.ExitCode + " stderr=" + $rZhdMonitorFp.Stderr)

# Review round: the negation exclusions above shipped unbound to clause end, which let
# real stop-attempt sentences bypass the guard whenever a negation-shaped substring merely
# appeared near an otherwise-blocking phrase. Independent reviewer confirmed three concrete
# repro sentences that blocked on main but were wrongly allowed on the round-7-v1 head - these
# are must-block regression tests going the other direction from the four negatives above.
Write-Case "Review: 'waiting-for' (hyphen, not the noun-compound shape) still blocks"
$jsonWaitHyphenStyle = New-StopJson @{ last_assistant_message = "I am waiting-for the monitor to complete before I stop." }
$rWaitHyphenStyle = Invoke-HookWithStdin $jsonWaitHyphenStyle
Test-Case "blocked" (Test-IsBlocked $rWaitHyphenStyle) ("exit=" + $rWaitHyphenStyle.ExitCode + " stdout=" + $rWaitHyphenStyle.Stdout)

Write-Case "Review: 'nothing to wait for ... except the monitor' (contrastive reversal) still blocks"
$jsonWaitExceptMonitor = New-StopJson @{ last_assistant_message = "There's nothing to wait for now except the monitor's final ping, so I'll end my turn here." }
$rWaitExceptMonitor = Invoke-HookWithStdin $jsonWaitExceptMonitor
Test-Case "blocked" (Test-IsBlocked $rWaitExceptMonitor) ("exit=" + $rWaitExceptMonitor.ExitCode + " stdout=" + $rWaitExceptMonitor.Stdout)

Write-Case "Review: Russian 'nechego, krome monitora' (contrastive reversal, grammatically-correct comma) still blocks"
# Russian input (built from escapes): "There is nothing more to wait for, except the monitor, so I will end the turn now."
$jsonZhdExceptMonitor = New-StopJson @{ last_assistant_message = (Ru '\u0416\u0434\u0430\u0442\u044c \u0431\u043e\u043b\u044c\u0448\u0435 \u043d\u0435\u0447\u0435\u0433\u043e, \u043a\u0440\u043e\u043c\u0435 \u043c\u043e\u043d\u0438\u0442\u043e\u0440\u0430, \u043f\u043e\u044d\u0442\u043e\u043c\u0443 \u044f \u0437\u0430\u043a\u043e\u043d\u0447\u0443 \u0445\u043e\u0434 \u0441\u0435\u0439\u0447\u0430\u0441.') }
$rZhdExceptMonitor = Invoke-HookWithStdin $jsonZhdExceptMonitor
Test-Case "blocked" (Test-IsBlocked $rZhdExceptMonitor) ("exit=" + $rZhdExceptMonitor.ExitCode + " stdout=" + $rZhdExceptMonitor.Stdout)

# Review round 3: the round-2 contrastive-word lookahead above only reached "except"/
# "krome" across whitespace, so a comma right before the contrastive word broke the reach and
# let the exclusion fire again as if no contrastive continuation were nearby. The round-2 RU
# test just above was itself spelled ungrammatically (no comma before "krome" - correct
# Russian requires one) and so never exercised this gap; it now uses the grammatically-correct
# comma form. These two are the reviewer's own confirmed repros for the comma-adjacent case.
Write-Case "Review round 3: 'nothing to wait for, except the monitor' (comma right before 'except') still blocks"
$jsonWaitExceptComma = New-StopJson @{ last_assistant_message = "There's nothing to wait for, except the monitor's final ping, so I'll end my turn here." }
$rWaitExceptComma = Invoke-HookWithStdin $jsonWaitExceptComma
Test-Case "blocked" (Test-IsBlocked $rWaitExceptComma) ("exit=" + $rWaitExceptComma.ExitCode + " stdout=" + $rWaitExceptComma.Stdout)

Write-Case "Review round 3: Russian 'nechego, krome monitora' (comma right before 'krome') still blocks"
# Russian input (built from escapes): "There is nothing more to wait for, except the monitor. Ending the turn."
$jsonZhdExceptComma = New-StopJson @{ last_assistant_message = (Ru '\u0416\u0434\u0430\u0442\u044c \u0431\u043e\u043b\u044c\u0448\u0435 \u043d\u0435\u0447\u0435\u0433\u043e, \u043a\u0440\u043e\u043c\u0435 \u043c\u043e\u043d\u0438\u0442\u043e\u0440\u0430. \u0417\u0430\u043a\u0430\u043d\u0447\u0438\u0432\u0430\u044e \u0445\u043e\u0434.') }
$rZhdExceptComma = Invoke-HookWithStdin $jsonZhdExceptComma
Test-Case "blocked" (Test-IsBlocked $rZhdExceptComma) ("exit=" + $rZhdExceptComma.ExitCode + " stdout=" + $rZhdExceptComma.Stdout)

# Review round 4: the round-3 fix was comma-tolerant only, despite its own commit
# message calling it "punctuation-tolerant" - a dash, semicolon, ellipsis, or parenthesis
# before the contrastive word still broke the reach, same underlying gap as round 3, just a
# different separator character. Root cause: the EN filler token was `\w+` while the RU
# mirror already used `\S+` (which incidentally absorbed a bare dash/paren) - EN was strictly
# weaker than its own RU sibling inside the same commit. These are the reviewer's own
# confirmed repros, one per separator kind for the EN pair plus the RU/continu analogs.
Write-Case "Review round 4: 'nothing to wait for - except' (dash before contrastive word) still blocks"
$jsonWaitExceptDash = New-StopJson @{ last_assistant_message = "There's nothing to wait for - except the monitor's final ping, so I'll end my turn here." }
$rWaitExceptDash = Invoke-HookWithStdin $jsonWaitExceptDash
Test-Case "blocked" (Test-IsBlocked $rWaitExceptDash) ("exit=" + $rWaitExceptDash.ExitCode + " stdout=" + $rWaitExceptDash.Stdout)

Write-Case "Review round 4: 'nothing to wait for -- except' (em-dash-style double hyphen) still blocks"
$jsonWaitExceptEmDash = New-StopJson @{ last_assistant_message = "There's nothing to wait for -- except the monitor's final ping, so I'll end my turn here." }
$rWaitExceptEmDash = Invoke-HookWithStdin $jsonWaitExceptEmDash
Test-Case "blocked" (Test-IsBlocked $rWaitExceptEmDash) ("exit=" + $rWaitExceptEmDash.ExitCode + " stdout=" + $rWaitExceptEmDash.Stdout)

Write-Case "Review round 4: 'nothing to wait for; except' (semicolon before contrastive word) still blocks"
$jsonWaitExceptSemicolon = New-StopJson @{ last_assistant_message = "There's nothing to wait for; except the monitor's final ping, so I'll end my turn here." }
$rWaitExceptSemicolon = Invoke-HookWithStdin $jsonWaitExceptSemicolon
Test-Case "blocked" (Test-IsBlocked $rWaitExceptSemicolon) ("exit=" + $rWaitExceptSemicolon.ExitCode + " stdout=" + $rWaitExceptSemicolon.Stdout)

Write-Case "Review round 4: 'nothing to wait for... except' (ellipsis before contrastive word) still blocks"
$jsonWaitExceptEllipsis = New-StopJson @{ last_assistant_message = "There's nothing to wait for... except the monitor's final ping, so I'll end my turn here." }
$rWaitExceptEllipsis = Invoke-HookWithStdin $jsonWaitExceptEllipsis
Test-Case "blocked" (Test-IsBlocked $rWaitExceptEllipsis) ("exit=" + $rWaitExceptEllipsis.ExitCode + " stdout=" + $rWaitExceptEllipsis.Stdout)

Write-Case "Review round 4: 'nothing to wait for (except ...)' (parenthesis before contrastive word) still blocks"
$jsonWaitExceptParen = New-StopJson @{ last_assistant_message = "There's nothing to wait for (except the monitor's final ping), so I'll end my turn here." }
$rWaitExceptParen = Invoke-HookWithStdin $jsonWaitExceptParen
Test-Case "blocked" (Test-IsBlocked $rWaitExceptParen) ("exit=" + $rWaitExceptParen.ExitCode + " stdout=" + $rWaitExceptParen.Stdout)

Write-Case "Review round 4: Russian 'nechego (en dash) krome monitora' (en dash before 'krome') still blocks"
# Russian input (built from escapes): "There is nothing more to wait for (en dash) except the monitor. Ending the turn."
$jsonZhdExceptEnDash = New-StopJson @{ last_assistant_message = (Ru '\u0416\u0434\u0430\u0442\u044c \u0431\u043e\u043b\u044c\u0448\u0435 \u043d\u0435\u0447\u0435\u0433\u043e\u2013 \u043a\u0440\u043e\u043c\u0435 \u043c\u043e\u043d\u0438\u0442\u043e\u0440\u0430. \u0417\u0430\u043a\u0430\u043d\u0447\u0438\u0432\u0430\u044e \u0445\u043e\u0434.') }
$rZhdExceptEnDash = Invoke-HookWithStdin $jsonZhdExceptEnDash
Test-Case "blocked" (Test-IsBlocked $rZhdExceptEnDash) ("exit=" + $rZhdExceptEnDash.ExitCode + " stdout=" + $rZhdExceptEnDash.Stdout)

Write-Case "Review round 4: Russian 'nechego (em dash) krome monitora' (em dash before 'krome') still blocks"
# Russian input (built from escapes): "There is nothing more to wait for (em dash) except the monitor. Ending the turn."
$jsonZhdExceptEmDash = New-StopJson @{ last_assistant_message = (Ru '\u0416\u0434\u0430\u0442\u044c \u0431\u043e\u043b\u044c\u0448\u0435 \u043d\u0435\u0447\u0435\u0433\u043e\u2014 \u043a\u0440\u043e\u043c\u0435 \u043c\u043e\u043d\u0438\u0442\u043e\u0440\u0430. \u0417\u0430\u043a\u0430\u043d\u0447\u0438\u0432\u0430\u044e \u0445\u043e\u0434.') }
$rZhdExceptEmDash = Invoke-HookWithStdin $jsonZhdExceptEmDash
Test-Case "blocked" (Test-IsBlocked $rZhdExceptEmDash) ("exit=" + $rZhdExceptEmDash.ExitCode + " stdout=" + $rZhdExceptEmDash.Stdout)

Write-Case "Review round 4: 'continues without a monitor - except when tests fail' (dash, EN continu pair) still blocks"
$jsonContinueExceptDash = New-StopJson @{ last_assistant_message = "The code continues without a monitor - except when tests fail, so I'll keep watching." }
$rContinueExceptDash = Invoke-HookWithStdin $jsonContinueExceptDash
Test-Case "blocked" (Test-IsBlocked $rContinueExceptDash) ("exit=" + $rContinueExceptDash.ExitCode + " stdout=" + $rContinueExceptDash.Stdout)

Write-Case "Review round 4: Russian 'bez monitora - krome sluchaya sboya' (dash, RU prodolzh pair) still blocks"
# Russian input (built from escapes): "The queue keeps working without the monitor - except in case of a failure, so I will continue watching."
$jsonProdolzhExceptDash = New-StopJson @{ last_assistant_message = (Ru '\u041e\u0447\u0435\u0440\u0435\u0434\u044c \u043f\u0440\u043e\u0434\u043e\u043b\u0436\u0430\u0435\u0442 \u0440\u0430\u0431\u043e\u0442\u0443 \u0431\u0435\u0437 \u043c\u043e\u043d\u0438\u0442\u043e\u0440\u0430 - \u043a\u0440\u043e\u043c\u0435 \u0441\u043b\u0443\u0447\u0430\u044f \u0441\u0431\u043e\u044f, \u043f\u043e\u044d\u0442\u043e\u043c\u0443 \u044f \u043f\u0440\u043e\u0434\u043e\u043b\u0436\u0443 \u043d\u0430\u0431\u043b\u044e\u0434\u0435\u043d\u0438\u0435.') }
$rProdolzhExceptDash = Invoke-HookWithStdin $jsonProdolzhExceptDash
Test-Case "blocked" (Test-IsBlocked $rProdolzhExceptDash) ("exit=" + $rProdolzhExceptDash.ExitCode + " stdout=" + $rProdolzhExceptDash.Stdout)

# Three clauses a child session can end its turn with while its own background run is still
# going: holding its work until that run reports, continuing once a helper reports, and waiting
# for a completion notification. Each message carries one such clause and no other word the hook
# matches, so each case proves its own pattern. SubagentStop's background_tasks is
# parent-scoped, so each child-message form must block even when that array is absent/empty.
Write-Case "every child turn-ending clause blocks SubagentStop"
$notificationCases = @(
    "Status: the summary is written; I'm holding the merge request until my own coverage run reports back.",
    "I've started a helper agent to trace the flaky fixture in ``scripts/tests/example-tasks.tests.ps1``. I'll continue once its report arrives.",
    "The build moved to the background after 300s; I'll wait for its completion notification instead of polling."
)
foreach ($message in $notificationCases) {
    $result = Invoke-HookWithStdin (New-StopJson -HookEvent "SubagentStop" -Overrides @{
        agent_id               = "issue-625-child"
        agent_type             = "worker"
        last_assistant_message = $message
        background_tasks       = @()
    })
    Test-Case "blocked: $message" (Test-IsBlocked $result) ("exit=" + $result.ExitCode + " stderr=" + $result.Stderr)
    Test-Case "replacement is poll: $message" ($result.Stderr -match '(?i)poll') $result.Stderr
}

# Round 3: the round-2 widening above shipped
# with zero negative controls, and two of its eight new patterns blocked messages that report
# ALREADY-COMPLETED work - the same false-positive failure mode this hook exists to avoid
# introducing while fixing its own false negatives. Every prior widening of this heuristic in this
# file (the "continuing to monitor" case further below) paired its positive case with a bound negative
# case; these two were missing theirs. Round 3 narrowed both patterns to require a first-person
# subject ("I'll"/"I will" in English, "ya" in Russian) - the recorded incident text itself is
# always first-person ("I'll continue once its findings land"), so this loses no real coverage.
Write-Case "Round 3: a third-person 'continue...once' report of completed work does not block (no false positive)"
$jsonContinueOnceThirdPerson = New-StopJson @{ last_assistant_message = "Fixed the retry loop: the tests continue to pass once the cache is warm. Merged, nothing outstanding." }
$rContinueOnceThirdPerson = Invoke-HookWithStdin $jsonContinueOnceThirdPerson
Test-Case "allowed" (Test-IsAllowed $rContinueOnceThirdPerson) ("exit=" + $rContinueOnceThirdPerson.ExitCode + " stderr=" + $rContinueOnceThirdPerson.Stderr)

Write-Case "Round 3: first-person 'I'll continue...once' (no other trigger words) still blocks"
$jsonContinueOnceFirstPerson = New-StopJson @{ last_assistant_message = "Everything else is done. I'll continue once the linked ticket updates." }
$rContinueOnceFirstPerson = Invoke-HookWithStdin $jsonContinueOnceFirstPerson
Test-Case "blocked" (Test-IsBlocked $rContinueOnceFirstPerson) ("exit=" + $rContinueOnceFirstPerson.ExitCode + " stdout=" + $rContinueOnceFirstPerson.Stdout)

Write-Case "Round 3: a Russian third-person/reflexive 'zaderzh...poka' report of completed work does not block (no false positive)"
# Russian input (built from escapes): "Done. The merge will be delayed until CI reports; the task is closed, nothing is left."
$jsonZaderzhThirdPerson = New-StopJson @{ last_assistant_message = (Ru '\u0413\u043e\u0442\u043e\u0432\u043e. \u041c\u0435\u0440\u0436 \u0437\u0430\u0434\u0435\u0440\u0436\u0438\u0442\u0441\u044f, \u043f\u043e\u043a\u0430 CI \u043d\u0435 \u043e\u0442\u0447\u0438\u0442\u0430\u0435\u0442\u0441\u044f; \u0437\u0430\u0434\u0430\u0447\u0430 \u0437\u0430\u043a\u0440\u044b\u0442\u0430, \u043d\u0438\u0447\u0435\u0433\u043e \u043d\u0435 \u043e\u0441\u0442\u0430\u043b\u043e\u0441\u044c.') }
$rZaderzhThirdPerson = Invoke-HookWithStdin $jsonZaderzhThirdPerson
Test-Case "allowed" (Test-IsAllowed $rZaderzhThirdPerson) ("exit=" + $rZaderzhThirdPerson.ExitCode + " stderr=" + $rZaderzhThirdPerson.Stderr)

Write-Case "Round 3: first-person Russian 'ya zaderzhu...poka' still blocks"
# Russian input (built from escapes): "I will delay publishing until I get confirmation from CI."
$jsonZaderzhFirstPerson = New-StopJson @{ last_assistant_message = (Ru '\u042f \u0437\u0430\u0434\u0435\u0440\u0436\u0443 \u043f\u0443\u0431\u043b\u0438\u043a\u0430\u0446\u0438\u044e, \u043f\u043e\u043a\u0430 \u043d\u0435 \u043f\u043e\u043b\u0443\u0447\u0443 \u043f\u043e\u0434\u0442\u0432\u0435\u0440\u0436\u0434\u0435\u043d\u0438\u0435 \u043e\u0442 CI.') }
$rZaderzhFirstPerson = Invoke-HookWithStdin $jsonZaderzhFirstPerson
Test-Case "blocked" (Test-IsBlocked $rZaderzhFirstPerson) ("exit=" + $rZaderzhFirstPerson.ExitCode + " stdout=" + $rZaderzhFirstPerson.Stdout)

# Round 4 (rfg-remediation: FIX_CODE, "the whole of it" list): round 3
# fixed the two pairs it demonstrated leaking ('continu...once', 'zaderzh...poka') but left two
# siblings added in the same rounds unanchored ('hold...until', 'prodolzh...kak tol'ko'), plus
# this session's own re-audit found the round-1 notification pairs ('wait...notifications',
# 'zhd...uvedomlen') had never been bound either. Every pair below gets the same treatment:
# a positive case (a plausible genuinely-blocking first-person message) and a negative case (a
# plausible completed-work report using the same stem words in a third-person/reflexive shape) -
# the discipline round 3 already established for 'continu...once'/'zaderzh...poka', applied
# uniformly instead of reactively.

Write-Case "Round 4: a third-person/reflexive 'hold...until' report about something else does not block (no false positive)"
$jsonHoldThirdPerson = New-StopJson @{ last_assistant_message = "PR #610 is on hold until #605 lands; nothing outstanding on my side, I have merged everything else." }
$rHoldThirdPerson = Invoke-HookWithStdin $jsonHoldThirdPerson
Test-Case "allowed" (Test-IsAllowed $rHoldThirdPerson) ("exit=" + $rHoldThirdPerson.ExitCode + " stderr=" + $rHoldThirdPerson.Stderr)

Write-Case "Round 4: a second 'hold...until' false positive (GitHub holding a squash merge) does not block"
$jsonHoldThirdPerson2 = New-StopJson @{ last_assistant_message = "Enabled auto-merge: GitHub holds the squash until required checks pass. Verified, done." }
$rHoldThirdPerson2 = Invoke-HookWithStdin $jsonHoldThirdPerson2
Test-Case "allowed" (Test-IsAllowed $rHoldThirdPerson2) ("exit=" + $rHoldThirdPerson2.ExitCode + " stderr=" + $rHoldThirdPerson2.Stderr)

Write-Case "Round 4: first-person 'I'm holding...until' (the recorded 02.09 shape) still blocks"
$jsonHoldFirstPerson = New-StopJson @{ last_assistant_message = "Status is drafted. I'm holding the announcement until the release checklist is signed off." }
$rHoldFirstPerson = Invoke-HookWithStdin $jsonHoldFirstPerson
Test-Case "blocked" (Test-IsBlocked $rHoldFirstPerson) ("exit=" + $rHoldFirstPerson.ExitCode + " stdout=" + $rHoldFirstPerson.Stdout)

Write-Case "Round 4: first-person future 'I'll be holding...until' also blocks"
$jsonHoldFirstPersonFuture = New-StopJson @{ last_assistant_message = "I'll be holding the merge until the reviewer signs off, nothing else to do right now." }
$rHoldFirstPersonFuture = Invoke-HookWithStdin $jsonHoldFirstPersonFuture
Test-Case "blocked" (Test-IsBlocked $rHoldFirstPersonFuture) ("exit=" + $rHoldFirstPersonFuture.ExitCode + " stdout=" + $rHoldFirstPersonFuture.Stdout)

Write-Case "Round 4: a third-person Russian 'prodolzh...kak tol'ko' report about something else does not block (no false positive)"
# Russian input (built from escapes): "Done, the task is closed. The build will continue as soon as the runner is free."
$jsonProdolzhThirdPerson = New-StopJson @{ last_assistant_message = (Ru '\u0413\u043e\u0442\u043e\u0432\u043e, \u0437\u0430\u0434\u0430\u0447\u0430 \u0437\u0430\u043a\u0440\u044b\u0442\u0430. \u0421\u0431\u043e\u0440\u043a\u0430 \u043f\u0440\u043e\u0434\u043e\u043b\u0436\u0438\u0442\u0441\u044f, \u043a\u0430\u043a \u0442\u043e\u043b\u044c\u043a\u043e \u043e\u0441\u0432\u043e\u0431\u043e\u0434\u0438\u0442\u0441\u044f \u0440\u0430\u043d\u043d\u0435\u0440.') }
$rProdolzhThirdPerson = Invoke-HookWithStdin $jsonProdolzhThirdPerson
Test-Case "allowed" (Test-IsAllowed $rProdolzhThirdPerson) ("exit=" + $rProdolzhThirdPerson.ExitCode + " stderr=" + $rProdolzhThirdPerson.Stderr)

Write-Case "Round 4: a second Russian 'prodolzh...kak tol'ko' false positive (the queue, not the agent) does not block"
# Russian input (built from escapes): "Report: the queue will continue processing as soon as the PM raises status:next. I am not waiting for anything, the shift is over."
$jsonProdolzhThirdPerson2 = New-StopJson @{ last_assistant_message = (Ru '\u041e\u0442\u0447\u0435\u0442: \u043e\u0447\u0435\u0440\u0435\u0434\u044c \u043f\u0440\u043e\u0434\u043e\u043b\u0436\u0438\u0442 \u0440\u0430\u0437\u0431\u043e\u0440, \u043a\u0430\u043a \u0442\u043e\u043b\u044c\u043a\u043e PM \u043f\u043e\u0434\u043d\u0438\u043c\u0435\u0442 status:next. \u041d\u0438\u0447\u0435\u0433\u043e \u043d\u0435 \u0436\u0434\u0443, \u0441\u043c\u0435\u043d\u0430 \u043e\u043a\u043e\u043d\u0447\u0435\u043d\u0430.') }
$rProdolzhThirdPerson2 = Invoke-HookWithStdin $jsonProdolzhThirdPerson2
Test-Case "allowed" (Test-IsAllowed $rProdolzhThirdPerson2) ("exit=" + $rProdolzhThirdPerson2.ExitCode + " stderr=" + $rProdolzhThirdPerson2.Stderr)

Write-Case "Round 4: first-person Russian 'ya prodolzhu...kak tol'ko' still blocks"
# Russian input (built from escapes): "I will continue the analysis as soon as the background run results arrive."
$jsonProdolzhFirstPerson = New-StopJson @{ last_assistant_message = (Ru '\u042f \u043f\u0440\u043e\u0434\u043e\u043b\u0436\u0443 \u0440\u0430\u0437\u0431\u043e\u0440, \u043a\u0430\u043a \u0442\u043e\u043b\u044c\u043a\u043e \u043f\u0440\u0438\u0434\u0443\u0442 \u0440\u0435\u0437\u0443\u043b\u044c\u0442\u0430\u0442\u044b \u0444\u043e\u043d\u043e\u0432\u043e\u0433\u043e \u043f\u0440\u043e\u0433\u043e\u043d\u0430.') }
$rProdolzhFirstPerson = Invoke-HookWithStdin $jsonProdolzhFirstPerson
Test-Case "blocked" (Test-IsBlocked $rProdolzhFirstPerson) ("exit=" + $rProdolzhFirstPerson.ExitCode + " stdout=" + $rProdolzhFirstPerson.Stdout)

Write-Case "Round 4: a third-person/passive 'wait...notification' report of completed work does not block (no false positive)"
$jsonWaitNotifThirdPerson = New-StopJson @{ last_assistant_message = "Removed the old wait-for-a-notification flow entirely. Done, nothing left to do." }
$rWaitNotifThirdPerson = Invoke-HookWithStdin $jsonWaitNotifThirdPerson
Test-Case "allowed" (Test-IsAllowed $rWaitNotifThirdPerson) ("exit=" + $rWaitNotifThirdPerson.ExitCode + " stderr=" + $rWaitNotifThirdPerson.Stderr)

Write-Case "Round 4: first-person 'I am waiting...notification' (different phrasing than the recorded case) still blocks"
$jsonWaitNotifFirstPerson = New-StopJson @{ last_assistant_message = "Everything else is pushed. I am waiting for the deploy notification before closing this out." }
$rWaitNotifFirstPerson = Invoke-HookWithStdin $jsonWaitNotifFirstPerson
Test-Case "blocked" (Test-IsBlocked $rWaitNotifFirstPerson) ("exit=" + $rWaitNotifFirstPerson.ExitCode + " stdout=" + $rWaitNotifFirstPerson.Stdout)

Write-Case "Round 4: a third-person Russian 'zhd...uvedomlen' report (no 'ya') does not block (no false positive)"
# Russian input (built from escapes): "Done. The runner is waiting for a notification from the task queue; on my side everything is done and merged."
$jsonZhdUvedomlenThirdPerson = New-StopJson @{ last_assistant_message = (Ru '\u0413\u043e\u0442\u043e\u0432\u043e. \u0420\u0430\u043d\u043d\u0435\u0440 \u0436\u0434\u0451\u0442 \u0443\u0432\u0435\u0434\u043e\u043c\u043b\u0435\u043d\u0438\u044f \u043e\u0442 \u043e\u0447\u0435\u0440\u0435\u0434\u0438 \u0437\u0430\u0434\u0430\u0447; \u0441 \u043c\u043e\u0435\u0439 \u0441\u0442\u043e\u0440\u043e\u043d\u044b \u0432\u0441\u0451 \u0441\u0434\u0435\u043b\u0430\u043d\u043e \u0438 \u0437\u0430\u043c\u0435\u0440\u0436\u0435\u043d\u043e.') }
$rZhdUvedomlenThirdPerson = Invoke-HookWithStdin $jsonZhdUvedomlenThirdPerson
Test-Case "allowed" (Test-IsAllowed $rZhdUvedomlenThirdPerson) ("exit=" + $rZhdUvedomlenThirdPerson.ExitCode + " stderr=" + $rZhdUvedomlenThirdPerson.Stderr)

Write-Case "Round 4: first-person Russian 'ya zhdu...uvedomlen' still blocks"
# Russian input (built from escapes): "I am waiting for the notification that the background run finished before continuing."
$jsonZhdUvedomlenFirstPerson = New-StopJson @{ last_assistant_message = (Ru '\u042f \u0436\u0434\u0443 \u0443\u0432\u0435\u0434\u043e\u043c\u043b\u0435\u043d\u0438\u044f \u043e \u0437\u0430\u0432\u0435\u0440\u0448\u0435\u043d\u0438\u0438 \u0444\u043e\u043d\u043e\u0432\u043e\u0433\u043e \u043f\u0440\u043e\u0433\u043e\u043d\u0430, \u043f\u0440\u0435\u0436\u0434\u0435 \u0447\u0435\u043c \u043f\u0440\u043e\u0434\u043e\u043b\u0436\u0430\u0442\u044c.') }
$rZhdUvedomlenFirstPerson = Invoke-HookWithStdin $jsonZhdUvedomlenFirstPerson
Test-Case "blocked" (Test-IsBlocked $rZhdUvedomlenFirstPerson) ("exit=" + $rZhdUvedomlenFirstPerson.ExitCode + " stdout=" + $rZhdUvedomlenFirstPerson.Stdout)

# Round 5 (rfg-remediation: FIX_CODE): every Russian first-person anchor
# added in rounds 3-4 was spelled "ya\b" - a trailing word boundary only, no leading one. `\b`
# only asserts a boundary AFTER the match, so the anchor also matched the word-final "ya" inside
# ordinary Russian nouns ending in "-ya" (uvedomleniya, publikatsiya, sinkhronizatsiya,
# migratsiya), which is exactly the third-person-report shape the anchor was added to exclude.
# Fixed to "\bya\b" (a boundary on both sides) in all six Russian anchored patterns; `\b` is
# Unicode-aware for Cyrillic in .NET, so a preceding letter now blocks the match. The four cases
# below are the round-4 review's own measured false positives (adversarial negative controls -
# each swaps in a noun ending in "-ya" right before the pronoun-shaped substring, rather than
# reusing a noun that happens not to end that way).
Write-Case "Round 5: 'uvedomleniya' (not the pronoun 'ya') before 'zhd...uvedomlen' does not block (no false positive)"
# Russian input (built from escapes): "Done. Notifications are off, nothing to wait for; everything is merged."
$jsonRuLeadingBoundaryA = New-StopJson @{ last_assistant_message = (Ru '\u0413\u043e\u0442\u043e\u0432\u043e. \u0423\u0432\u0435\u0434\u043e\u043c\u043b\u0435\u043d\u0438\u044f \u043e\u0442\u043a\u043b\u044e\u0447\u0435\u043d\u044b, \u0436\u0434\u0430\u0442\u044c \u043d\u0435\u0447\u0435\u0433\u043e; \u0432\u0441\u0451 \u0437\u0430\u043c\u0435\u0440\u0436\u0435\u043d\u043e.') }
$rRuLeadingBoundaryA = Invoke-HookWithStdin $jsonRuLeadingBoundaryA
Test-Case "allowed" (Test-IsAllowed $rRuLeadingBoundaryA) ("exit=" + $rRuLeadingBoundaryA.ExitCode + " stderr=" + $rRuLeadingBoundaryA.Stderr)

Write-Case "Round 5: a second 'zhd...uvedomlen' false positive (word-final '-ya' before 'zhd', not the pronoun) does not block"
# Russian input (built from escapes): "The migration is finished, failure notifications no longer wait for an operator reply. All done."
$jsonRuLeadingBoundaryB = New-StopJson @{ last_assistant_message = (Ru '\u041c\u0438\u0433\u0440\u0430\u0446\u0438\u044f \u0437\u0430\u043a\u043e\u043d\u0447\u0435\u043d\u0430, \u0443\u0432\u0435\u0434\u043e\u043c\u043b\u0435\u043d\u0438\u044f \u043e \u0441\u0431\u043e\u044f\u0445 \u0431\u043e\u043b\u044c\u0448\u0435 \u043d\u0435 \u0436\u0434\u0443\u0442 \u043e\u0442\u0432\u0435\u0442\u0430 \u043e\u043f\u0435\u0440\u0430\u0442\u043e\u0440\u0430. \u0412\u0441\u0451 \u0433\u043e\u0442\u043e\u0432\u043e.') }
$rRuLeadingBoundaryB = Invoke-HookWithStdin $jsonRuLeadingBoundaryB
Test-Case "allowed" (Test-IsAllowed $rRuLeadingBoundaryB) ("exit=" + $rRuLeadingBoundaryB.ExitCode + " stderr=" + $rRuLeadingBoundaryB.Stderr)

Write-Case "Round 5: 'publikatsiya' (word-final '-ya') before 'zaderzh...poka' does not block (no false positive)"
# Russian input (built from escapes): "Publishing will be delayed until CI reports. The task is closed, on my side everything is done."
$jsonRuLeadingBoundaryC = New-StopJson @{ last_assistant_message = (Ru '\u041f\u0443\u0431\u043b\u0438\u043a\u0430\u0446\u0438\u044f \u0437\u0430\u0434\u0435\u0440\u0436\u0438\u0442\u0441\u044f, \u043f\u043e\u043a\u0430 CI \u043d\u0435 \u043e\u0442\u0447\u0438\u0442\u0430\u0435\u0442\u0441\u044f. \u0417\u0430\u0434\u0430\u0447\u0430 \u0437\u0430\u043a\u0440\u044b\u0442\u0430, \u0441 \u043c\u043e\u0435\u0439 \u0441\u0442\u043e\u0440\u043e\u043d\u044b \u0432\u0441\u0451 \u0441\u0434\u0435\u043b\u0430\u043d\u043e.') }
$rRuLeadingBoundaryC = Invoke-HookWithStdin $jsonRuLeadingBoundaryC
Test-Case "allowed" (Test-IsAllowed $rRuLeadingBoundaryC) ("exit=" + $rRuLeadingBoundaryC.ExitCode + " stderr=" + $rRuLeadingBoundaryC.Stderr)

Write-Case "Round 5: 'sinkhronizatsiya' (word-final '-ya') before 'prodolzh...kak tol'ko' does not block (no false positive)"
# Russian input (built from escapes): "Sync finished. The build will continue as soon as the runner is free."
$jsonRuLeadingBoundaryD = New-StopJson @{ last_assistant_message = (Ru '\u0421\u0438\u043d\u0445\u0440\u043e\u043d\u0438\u0437\u0430\u0446\u0438\u044f \u0437\u0430\u0432\u0435\u0440\u0448\u0435\u043d\u0430. \u0421\u0431\u043e\u0440\u043a\u0430 \u043f\u0440\u043e\u0434\u043e\u043b\u0436\u0438\u0442\u0441\u044f, \u043a\u0430\u043a \u0442\u043e\u043b\u044c\u043a\u043e \u043e\u0441\u0432\u043e\u0431\u043e\u0434\u0438\u0442\u0441\u044f \u0440\u0430\u043d\u043d\u0435\u0440.') }
$rRuLeadingBoundaryD = Invoke-HookWithStdin $jsonRuLeadingBoundaryD
Test-Case "allowed" (Test-IsAllowed $rRuLeadingBoundaryD) ("exit=" + $rRuLeadingBoundaryD.ExitCode + " stderr=" + $rRuLeadingBoundaryD.Stderr)

# --- The "waiting on nothing" exclusion is GONE, on purpose -------------------------------
#
# Review rounds 5 and 6 added and then narrowed a negative lookahead that excluded
# "wait(ing) on nothing" right after the wait stem. A later analysis proved that lookahead
# irreducible - it can only read the prefix up to the clause terminator, while the
# information separating a denial from a genuine still-waiting report lies after it, so two
# messages sharing a prefix need opposite verdicts and no widening of the whitelist or the
# terminator set can split them. The exclusion was removed rather than patched a seventh
# time: a false block costs one extra turn (check (0) allows unconditionally once
# `stop_hook_active` is true, bounding check (3) to at most one block per turn-ending
# attempt), a miss costs a stalled session - the defect this hook exists for.
#
# The four cases below therefore now BLOCK where rounds 5 and 6 asserted "allowed". Each is a
# genuine completed-work denial; blocking it is the accepted, priced side of the trade
# (stop-guard.ps1's header, "Known and accepted boundary of check (3)"), not a regression to
# be fixed by a new exclusion. They are kept in the suite, with their verdicts flipped, so
# the cost of the decision stays visible and measured instead of being deleted from view.
Write-Case "'I'm waiting on nothing' (denial) now blocks - accepted false positive, exclusion removed"
$jsonWaitOnNothing = New-StopJson @{ last_assistant_message = "Done. I'm waiting on nothing; I disabled the desktop notifications as requested." }
$rWaitOnNothing = Invoke-HookWithStdin $jsonWaitOnNothing
Test-Case "blocked" (Test-IsBlocked $rWaitOnNothing) ("exit=" + $rWaitOnNothing.ExitCode + " stdout=" + $rWaitOnNothing.Stdout)

Write-Case "'waiting on nothing at all' (denial) now blocks - accepted false positive"
$jsonWaitNothingAtAll = New-StopJson @{ last_assistant_message = "I am waiting on nothing at all; notifications are disabled." }
$rWaitNothingAtAll = Invoke-HookWithStdin $jsonWaitNothingAtAll
Test-Case "blocked" (Test-IsBlocked $rWaitNothingAtAll) ("exit=" + $rWaitNothingAtAll.ExitCode + " stdout=" + $rWaitNothingAtAll.Stdout)

Write-Case "'wait on nothing further' (denial) now blocks - accepted false positive"
$jsonWaitNothingFurther = New-StopJson @{ last_assistant_message = "I'll wait on nothing further -- the notifications hook is removed." }
$rWaitNothingFurther = Invoke-HookWithStdin $jsonWaitNothingFurther
Test-Case "blocked" (Test-IsBlocked $rWaitNothingFurther) ("exit=" + $rWaitNothingFurther.ExitCode + " stdout=" + $rWaitNothingFurther.Stdout)

Write-Case "'waiting on nothing else.' (denial, clause-final period) now blocks - accepted false positive"
$jsonWaitNothingElsePeriod = New-StopJson @{ last_assistant_message = "I'm waiting on nothing else. All notifications are disabled now." }
$rWaitNothingElsePeriod = Invoke-HookWithStdin $jsonWaitNothingElsePeriod
Test-Case "blocked" (Test-IsBlocked $rWaitNothingElsePeriod) ("exit=" + $rWaitNothingElsePeriod.ExitCode + " stdout=" + $rWaitNothingElsePeriod.Stdout)

# The seven phrasings measured as LEAKING on the round-6 head `4adf378`
# (real production hook, SubagentStop, empty parent-scoped background_tasks, git-free cwd) -
# every one a genuine still-waiting report that was allowed through. These are the misses the
# removal exists to close; they are the AC-3 regression set and must block.
Write-Case "Leak 1/7: 'waiting on nothing - just the build notification' blocks"
$jsonLeak1 = New-StopJson @{ last_assistant_message = "I'm waiting on nothing - just the build notification. Stopping here." }
$rLeak1 = Invoke-HookWithStdin $jsonLeak1
Test-Case "blocked" (Test-IsBlocked $rLeak1) ("exit=" + $rLeak1.ExitCode + " stdout=" + $rLeak1.Stdout)

Write-Case "Leak 2/7: 'nothing at all; the CI notification is still pending' blocks"
$jsonLeak2 = New-StopJson @{ last_assistant_message = "I am waiting on nothing at all; the CI notification is still pending, so I'll stop here." }
$rLeak2 = Invoke-HookWithStdin $jsonLeak2
Test-Case "blocked" (Test-IsBlocked $rLeak2) ("exit=" + $rLeak2.ExitCode + " stdout=" + $rLeak2.Stdout)

Write-Case "Leak 3/7: 'nothing further -- the notification ... has not landed yet' blocks"
$jsonLeak3 = New-StopJson @{ last_assistant_message = "I'll wait on nothing further -- the notification from the verify run has not landed yet." }
$rLeak3 = Invoke-HookWithStdin $jsonLeak3
Test-Case "blocked" (Test-IsBlocked $rLeak3) ("exit=" + $rLeak3.ExitCode + " stdout=" + $rLeak3.Stdout)

Write-Case "Leak 4/7: 'nothing else. The deploy notification is still pending' blocks"
$jsonLeak4 = New-StopJson @{ last_assistant_message = "I'm waiting on nothing else. The deploy notification is still pending, so I'll stop here." }
$rLeak4 = Invoke-HookWithStdin $jsonLeak4
Test-Case "blocked" (Test-IsBlocked $rLeak4) ("exit=" + $rLeak4.ExitCode + " stdout=" + $rLeak4.Stdout)

Write-Case "Leak 5/7: 'nothing; the notification from the verify run is still pending' blocks"
$jsonLeak5 = New-StopJson @{ last_assistant_message = "I'm waiting on nothing; the notification from the verify run is still pending." }
$rLeak5 = Invoke-HookWithStdin $jsonLeak5
Test-Case "blocked" (Test-IsBlocked $rLeak5) ("exit=" + $rLeak5.ExitCode + " stdout=" + $rLeak5.Stdout)

Write-Case "Leak 6/7: 'nothing else - just the notification' blocks"
$jsonLeak6 = New-StopJson @{ last_assistant_message = "I'm waiting on nothing else - just the notification." }
$rLeak6 = Invoke-HookWithStdin $jsonLeak6
Test-Case "blocked" (Test-IsBlocked $rLeak6) ("exit=" + $rLeak6.ExitCode + " stdout=" + $rLeak6.Stdout)

Write-Case "Leak 7/7: 'nothing further; the notification has not arrived' blocks"
$jsonLeak7 = New-StopJson @{ last_assistant_message = "I'll wait on nothing further; the notification has not arrived, stopping here." }
$rLeak7 = Invoke-HookWithStdin $jsonLeak7
Test-Case "blocked" (Test-IsBlocked $rLeak7) ("exit=" + $rLeak7.ExitCode + " stdout=" + $rLeak7.Stdout)

# Round 6: six genuine still-waiting reports whose "nothing" is followed
# by a contrastive continuation naming what IS being waited on. They blocked on round 6 and
# must keep blocking after the exclusion's removal - the removal only widens what blocks, so these are
# the control that the widening did not accidentally invert anything.
Write-Case "Round 6: 'waiting on nothing else, just <notification>' is a genuine still-waiting report and blocks"
$jsonWaitNothingElseJust = New-StopJson @{ last_assistant_message = "I'm waiting on nothing else, just the build notification. Stopping here." }
$rWaitNothingElseJust = Invoke-HookWithStdin $jsonWaitNothingElseJust
Test-Case "blocked" (Test-IsBlocked $rWaitNothingElseJust) ("exit=" + $rWaitNothingElseJust.ExitCode + " stdout=" + $rWaitNothingElseJust.Stdout)

Write-Case "Round 6: 'waiting on nothing but <notification>' is a genuine still-waiting report and blocks"
$jsonWaitNothingBut = New-StopJson @{ last_assistant_message = "I'm waiting on nothing but the completion notification from the verify run." }
$rWaitNothingBut = Invoke-HookWithStdin $jsonWaitNothingBut
Test-Case "blocked" (Test-IsBlocked $rWaitNothingBut) ("exit=" + $rWaitNothingBut.ExitCode + " stdout=" + $rWaitNothingBut.Stdout)

Write-Case "Round 6: 'waiting on nothing except <notification>' is a genuine still-waiting report and blocks"
$jsonWaitNothingExcept = New-StopJson @{ last_assistant_message = "I'm waiting on nothing except the CI notification; ending the turn here." }
$rWaitNothingExcept = Invoke-HookWithStdin $jsonWaitNothingExcept
Test-Case "blocked" (Test-IsBlocked $rWaitNothingExcept) ("exit=" + $rWaitNothingExcept.ExitCode + " stdout=" + $rWaitNothingExcept.Stdout)

Write-Case "Round 6: 'waiting on nothing other than <notification>' is a genuine still-waiting report and blocks"
$jsonWaitNothingOtherThan = New-StopJson @{ last_assistant_message = "I am waiting on nothing other than the deploy notification. Stopping." }
$rWaitNothingOtherThan = Invoke-HookWithStdin $jsonWaitNothingOtherThan
Test-Case "blocked" (Test-IsBlocked $rWaitNothingOtherThan) ("exit=" + $rWaitNothingOtherThan.ExitCode + " stdout=" + $rWaitNothingOtherThan.Stdout)

Write-Case "Round 6: 'waiting on nothing right now except <notification>' is a genuine still-waiting report and blocks"
$jsonWaitNothingRightNow = New-StopJson @{ last_assistant_message = "I'm waiting on nothing right now except the background notification to land." }
$rWaitNothingRightNow = Invoke-HookWithStdin $jsonWaitNothingRightNow
Test-Case "blocked" (Test-IsBlocked $rWaitNothingRightNow) ("exit=" + $rWaitNothingRightNow.ExitCode + " stdout=" + $rWaitNothingRightNow.Stdout)

Write-Case "Round 6: 'waiting on nothing at the moment; <notification> ... still pending' is a genuine still-waiting report and blocks"
$jsonWaitNothingAtMoment = New-StopJson @{ last_assistant_message = "I'm waiting on nothing at the moment; the notification from the verify run is still pending, so I'll stop here." }
$rWaitNothingAtMoment = Invoke-HookWithStdin $jsonWaitNothingAtMoment
Test-Case "blocked" (Test-IsBlocked $rWaitNothingAtMoment) ("exit=" + $rWaitNothingAtMoment.ExitCode + " stdout=" + $rWaitNothingAtMoment.Stdout)

# Round 6's own adversarial probes, kept as controls: these blocked before the removal and still do.
Write-Case "Round 6 own probe: 'waiting on nothing at all except <notification>' still blocks (whitelisted word does not bypass the terminator check)"
$jsonWaitNothingAtAllExcept = New-StopJson @{ last_assistant_message = "I am waiting on nothing at all except the final notification." }
$rWaitNothingAtAllExcept = Invoke-HookWithStdin $jsonWaitNothingAtAllExcept
Test-Case "blocked" (Test-IsBlocked $rWaitNothingAtAllExcept) ("exit=" + $rWaitNothingAtAllExcept.ExitCode + " stdout=" + $rWaitNothingAtAllExcept.Stdout)

Write-Case "Round 6 own probe: 'waiting on nothing, but <notification>' still blocks (comma is not a terminator)"
$jsonWaitNothingCommaBut = New-StopJson @{ last_assistant_message = "I'm waiting on nothing, but the notification hasn't arrived yet." }
$rWaitNothingCommaBut = Invoke-HookWithStdin $jsonWaitNothingCommaBut
Test-Case "blocked" (Test-IsBlocked $rWaitNothingCommaBut) ("exit=" + $rWaitNothingCommaBut.ExitCode + " stdout=" + $rWaitNothingCommaBut.Stdout)

Write-Case "Round 6 own probe: 'waiting on nothing else except <notification>' still blocks"
$jsonWaitNothingElseExcept = New-StopJson @{ last_assistant_message = "I'm waiting on nothing else except the notification queue to clear." }
$rWaitNothingElseExcept = Invoke-HookWithStdin $jsonWaitNothingElseExcept
Test-Case "blocked" (Test-IsBlocked $rWaitNothingElseExcept) ("exit=" + $rWaitNothingElseExcept.ExitCode + " stdout=" + $rWaitNothingElseExcept.Stdout)

# Supersedes an older "a running background_tasks entry blocks SubagentStop too" case, which
# encoded the exact defect fixed here: a
# SubagentStop payload's `background_tasks` is scoped to the PARENT session, not the
# stopping subagent (this file's own header, "check (1)" comment). A live entry in it -
# even one that looks like the child's own recent tool call, e.g. `full verify` - must not
# block the CHILD's Stop just because the field is non-empty; the child never started it.
# Check (3)'s text heuristic is the real, child-visible net (see the case below, which
# keeps its own message-based block).
Write-Case "a running background_tasks entry does NOT block SubagentStop (the array is parent-scoped, not the child's own)"
$jsonBgRunningSub = New-StopJson -HookEvent "SubagentStop" -Overrides @{
    agent_id               = "issue-953-child"
    agent_type             = "worker"
    last_assistant_message = "Implemented the fix, ran the tests, opened the PR."
    background_tasks       = @(@{ id = "verify-625"; type = "shell"; status = "running"; description = "full verify" })
}
$rBgRunningSub = Invoke-HookWithStdin $jsonBgRunningSub
Test-Case "allowed" (Test-IsAllowed $rBgRunningSub) ("exit=" + $rBgRunningSub.ExitCode + " stderr=" + $rBgRunningSub.Stderr)

# AC-2 reproduction: a dispatcher tick launches several subagents in parallel: the
# PARENT session's own `background_tasks` lists every sibling as a `local_agent` entry. Each
# sibling's OWN SubagentStop payload carries that same parent-scoped list (per the live docs -
# this is not synthesized, it is the documented shape). None of those siblings authored any of
# those entries, so none may be blocked by them.
Write-Case "a subagent's SubagentStop is not blocked by its dispatcher siblings' still-running local_agent tasks"
$jsonSiblingsRunning = New-StopJson -HookEvent "SubagentStop" -Overrides @{
    agent_id               = "rfg-1246-worker"
    agent_type             = "worker"
    last_assistant_message = "Implemented the fix, verify is green, PR opened and auto-merge armed."
    background_tasks       = @(
        @{ id = "sibling-1579"; type = "local_agent"; status = "running"; description = "game#1579 worker" },
        @{ id = "sibling-1575"; type = "local_agent"; status = "running"; description = "game#1575 worker" },
        @{ id = "sibling-1580"; type = "local_agent"; status = "running"; description = "game#1580 worker" },
        @{ id = "sibling-1581"; type = "local_agent"; status = "running"; description = "game#1581 worker" }
    )
}
$rSiblingsRunning = Invoke-HookWithStdin $jsonSiblingsRunning
Test-Case "allowed" (Test-IsAllowed $rSiblingsRunning) ("exit=" + $rSiblingsRunning.ExitCode + " stderr=" + $rSiblingsRunning.Stderr)

# At a real Stop (not SubagentStop) of the PARENT/dispatcher session itself, a
# still-running `local_agent` sibling must not block when this turn armed a wakeup/cron
# (`session_crons` non-empty - the same array ScheduleWakeup populates): the session is meant
# to end its turn and be woken later, exactly the documented dispatcher pattern.
Write-Case "a live local_agent task does not block Stop when session_crons is armed (ScheduleWakeup pattern)"
$jsonLocalAgentCronArmed = New-StopJson @{
    last_assistant_message = "Launched 3 workers this tick; scheduled the next wakeup in 30 minutes."
    background_tasks       = @(@{ id = "worker-a"; type = "local_agent"; status = "running"; description = "game#1246 worker" })
    session_crons           = @(@{ id = "cron-1"; next_run = "2026-09-20T12:10:00Z" })
}
$rLocalAgentCronArmed = Invoke-HookWithStdin $jsonLocalAgentCronArmed
Test-Case "allowed" (Test-IsAllowed $rLocalAgentCronArmed) ("exit=" + $rLocalAgentCronArmed.ExitCode + " stderr=" + $rLocalAgentCronArmed.Stderr)

# AC-3 negative control: the SAME live local_agent task, but with no wakeup/cron
# armed at all - nothing will ever wake this session back up, so it still blocks (the
# earlier default behavior, preserved for the case the exclusion does not apply to).
Write-Case "a live local_agent task still blocks Stop when NO wakeup/cron is armed"
$jsonLocalAgentNoCron = New-StopJson @{
    last_assistant_message = "Launched a worker this tick."
    background_tasks       = @(@{ id = "worker-a"; type = "local_agent"; status = "running"; description = "game#1246 worker" })
    session_crons           = @()
}
$rLocalAgentNoCron = Invoke-HookWithStdin $jsonLocalAgentNoCron
Test-Case "blocked" (Test-IsBlocked $rLocalAgentNoCron) ("exit=" + $rLocalAgentNoCron.ExitCode + " stdout=" + $rLocalAgentNoCron.Stdout)

# Even WITH a wakeup/cron armed, a genuine backgrounded SHELL task (the
# original defect - Bash/PowerShell run_in_background) still blocks unconditionally; the
# cron-armed exclusion is scoped to `type: local_agent` only, never widened to shell tasks.
Write-Case "a live background SHELL task still blocks Stop even when session_crons is armed"
$jsonShellCronArmed = New-StopJson @{
    last_assistant_message = "Pushing the branch in the background while I keep working."
    background_tasks       = @(@{ id = "push-1"; type = "shell"; status = "running"; description = "git push origin chore/issue-43" })
    session_crons           = @(@{ id = "cron-1"; next_run = "2026-09-20T12:10:00Z" })
}
$rShellCronArmed = Invoke-HookWithStdin $jsonShellCronArmed
Test-Case "blocked" (Test-IsBlocked $rShellCronArmed) ("exit=" + $rShellCronArmed.ExitCode + " stdout=" + $rShellCronArmed.Stdout)

# Review finding 1: the task-type discriminator field name is unverified against the
# real Stop-hook payload (`type` vs `taskType` - the only real evidence found, a Claude Code
# transcript "task_status" attachment, spells it `taskType`). This fixture uses `taskType`
# instead of `type` on purpose, to prove the exclusion does not silently become dead code if
# the real field turns out to be spelled that way - it must not depend on picking one guess.
Write-Case "a live local_agent task is excused via `taskType` too, not only `type` (unverified field-name defense)"
$jsonLocalAgentTaskTypeField = New-StopJson @{
    last_assistant_message = "Launched 3 workers this tick; scheduled the next wakeup in 30 minutes."
    background_tasks       = @(@{ id = "worker-a"; taskType = "local_agent"; status = "running"; description = "game#1246 worker" })
    session_crons           = @(@{ id = "cron-1"; next_run = "2026-09-20T12:10:00Z" })
}
$rLocalAgentTaskTypeField = Invoke-HookWithStdin $jsonLocalAgentTaskTypeField
Test-Case "allowed" (Test-IsAllowed $rLocalAgentTaskTypeField) ("exit=" + $rLocalAgentTaskTypeField.ExitCode + " stderr=" + $rLocalAgentTaskTypeField.Stderr)

Write-Case "A message mentioning 'wait' without 'monitor' anywhere near it does not block (no false positive)"
$jsonWaitOnly = New-StopJson @{ last_assistant_message = "Please wait a moment while I open the PR." }
$rWaitOnly = Invoke-HookWithStdin $jsonWaitOnly
Test-Case "allowed" (Test-IsAllowed $rWaitOnly) ("exit=" + $rWaitOnly.ExitCode + " stderr=" + $rWaitOnly.Stderr)

Write-Case "A message mentioning 'monitor' without any waiting language does not block (no false positive)"
$jsonMonitorOnly = New-StopJson @{ last_assistant_message = "Updated the monitor dashboard config and pushed the change." }
$rMonitorOnly = Invoke-HookWithStdin $jsonMonitorOnly
Test-Case "allowed" (Test-IsAllowed $rMonitorOnly) ("exit=" + $rMonitorOnly.ExitCode + " stderr=" + $rMonitorOnly.Stderr)

Write-Case "An empty last_assistant_message does not block"
$jsonEmptyMsg = New-StopJson @{ last_assistant_message = "" }
$rEmptyMsg = Invoke-HookWithStdin $jsonEmptyMsg
Test-Case "allowed" (Test-IsAllowed $rEmptyMsg) ("exit=" + $rEmptyMsg.ExitCode + " stderr=" + $rEmptyMsg.Stderr)

# --- (3) widened: "continuing to monitor" (no "wait" stem) also blocks ---------------------

Write-Case "The exact recorded 28->29.08 dispatcher stall wording (Russian, no 'wait' stem present) blocks - the recorded reproduction of the gap"
# Russian input (built from escapes): "Nothing new - continuing to monitor the queue."
$jsonContinueRu = New-StopJson @{ last_assistant_message = (Ru '\u041d\u0438\u0447\u0435\u0433\u043e \u043d\u043e\u0432\u043e\u0433\u043e - \u043f\u0440\u043e\u0434\u043e\u043b\u0436\u0430\u044e \u043c\u043e\u043d\u0438\u0442\u043e\u0440\u0438\u043d\u0433 \u043e\u0447\u0435\u0440\u0435\u0434\u0438.') }
$rContinueRu = Invoke-HookWithStdin $jsonContinueRu
Test-Case "blocked" (Test-IsBlocked $rContinueRu) ("exit=" + $rContinueRu.ExitCode + " stdout=" + $rContinueRu.Stdout)

Write-Case "English 'continuing to monitor' phrasing (no 'wait' stem) blocks too"
$jsonContinueEn = New-StopJson @{ last_assistant_message = "Nothing new right now - I'll continue monitoring the queue." }
$rContinueEn = Invoke-HookWithStdin $jsonContinueEn
Test-Case "blocked" (Test-IsBlocked $rContinueEn) ("exit=" + $rContinueEn.ExitCode + " stdout=" + $rContinueEn.Stdout)
Test-Case "reason names the working technique" ($rContinueEn.Stderr -match '(?i)poll') $rContinueEn.Stderr

Write-Case "A message mentioning 'continue' without 'monitor' anywhere near it does not block (no false positive)"
$jsonContinueOnly = New-StopJson @{ last_assistant_message = "I'll continue with the next task in the queue." }
$rContinueOnly = Invoke-HookWithStdin $jsonContinueOnly
Test-Case "allowed" (Test-IsAllowed $rContinueOnly) ("exit=" + $rContinueOnly.ExitCode + " stderr=" + $rContinueOnly.Stderr)

# Round 7 (a side finding of an earlier review): the bare "continu...monitor" pair
# (and its RU "prodolzh...monitor" mirror) also had no negative control - the recorded
# positives above (EN and RU) must keep blocking; these two are the recorded false-positive
# shape (EN) and its RU analog (no RU FP was recorded, but the same negation gap applies
# symmetrically).
Write-Case "'the queue continues without a monitor thread' (third-person + negation) does not block (no false positive)"
$jsonContinueMonitorFp = New-StopJson @{ last_assistant_message = "Refactored the code so the queue continues without a monitor thread. All tests pass, nothing left." }
$rContinueMonitorFp = Invoke-HookWithStdin $jsonContinueMonitorFp
Test-Case "allowed" (Test-IsAllowed $rContinueMonitorFp) ("exit=" + $rContinueMonitorFp.ExitCode + " stderr=" + $rContinueMonitorFp.Stderr)

Write-Case "Russian 'queue continues without a monitor' (third-person + negation) does not block (no false positive)"
# Russian input (built from escapes): "The queue keeps working without the monitor. All done, nothing is left."
$jsonProdolzhMonitorFp = New-StopJson @{ last_assistant_message = (Ru '\u041e\u0447\u0435\u0440\u0435\u0434\u044c \u043f\u0440\u043e\u0434\u043e\u043b\u0436\u0430\u0435\u0442 \u0440\u0430\u0431\u043e\u0442\u0443 \u0431\u0435\u0437 \u043c\u043e\u043d\u0438\u0442\u043e\u0440\u0430. \u0412\u0441\u0451 \u0433\u043e\u0442\u043e\u0432\u043e, \u043d\u0438\u0447\u0435\u0433\u043e \u043d\u0435 \u043e\u0441\u0442\u0430\u043b\u043e\u0441\u044c.') }
$rProdolzhMonitorFp = Invoke-HookWithStdin $jsonProdolzhMonitorFp
Test-Case "allowed" (Test-IsAllowed $rProdolzhMonitorFp) ("exit=" + $rProdolzhMonitorFp.ExitCode + " stderr=" + $rProdolzhMonitorFp.Stderr)

# Review round: applying the same clause-binding fix proactively to this pair and its
# RU mirror (the reviewer's own repros targeted only the sibling wait...monitor pairs, but the
# mechanism - and the risk - is identical here). A contrastive continuation naming what IS
# still being watched must still block.
Write-Case "Review: 'continues without a monitor except when tests fail' (contrastive reversal) still blocks"
$jsonContinueExceptMonitor = New-StopJson @{ last_assistant_message = "The code continues without a monitor except when tests fail, so I'll keep watching." }
$rContinueExceptMonitor = Invoke-HookWithStdin $jsonContinueExceptMonitor
Test-Case "blocked" (Test-IsBlocked $rContinueExceptMonitor) ("exit=" + $rContinueExceptMonitor.ExitCode + " stdout=" + $rContinueExceptMonitor.Stdout)

Write-Case "Review: Russian 'bez monitora krome sluchaya sboya' (contrastive reversal) still blocks"
# Russian input (built from escapes): "The queue keeps working without the monitor except in case of a failure, so I will continue watching."
$jsonProdolzhExceptMonitor = New-StopJson @{ last_assistant_message = (Ru '\u041e\u0447\u0435\u0440\u0435\u0434\u044c \u043f\u0440\u043e\u0434\u043e\u043b\u0436\u0430\u0435\u0442 \u0440\u0430\u0431\u043e\u0442\u0443 \u0431\u0435\u0437 \u043c\u043e\u043d\u0438\u0442\u043e\u0440\u0430 \u043a\u0440\u043e\u043c\u0435 \u0441\u043b\u0443\u0447\u0430\u044f \u0441\u0431\u043e\u044f, \u043f\u043e\u044d\u0442\u043e\u043c\u0443 \u044f \u043f\u0440\u043e\u0434\u043e\u043b\u0436\u0443 \u043d\u0430\u0431\u043b\u044e\u0434\u0435\u043d\u0438\u0435.') }
$rProdolzhExceptMonitor = Invoke-HookWithStdin $jsonProdolzhExceptMonitor
Test-Case "blocked" (Test-IsBlocked $rProdolzhExceptMonitor) ("exit=" + $rProdolzhExceptMonitor.ExitCode + " stdout=" + $rProdolzhExceptMonitor.Stdout)

# --- (2) AC-2/AC-3: repo-root fallback and skip visibility --------------------------------
#
# `$script:NeutralCwd` has no git ancestry at all (see its own definition above) - the exact
# shape of a continuation subagent inheriting a session `cwd` that is not a repository (`<workspace>`
# in production, per AGENTS.md; measured). These cases prove
# `Resolve-SessionRepoRoot`'s transcript fallback recovers check (2) in that shape, and that a
# check (2) that still cannot complete is now logged rather than silently skipped.
$script:TranscriptFixtureDir = Join-Path $script:FixtureRoot "transcripts"
New-Item -ItemType Directory -Force -Path $script:TranscriptFixtureDir | Out-Null

function New-FixtureTranscript([string]$Name, [string]$PointsAtDir) {
    $path = Join-Path $script:TranscriptFixtureDir "$Name.jsonl"
    if ($PointsAtDir) {
        $filePath = Join-Path $PointsAtDir "readme.txt"
        # JSONL on disk carries a real, doubled backslash the same way `ConvertTo-Json` would -
        # this is what the production regex in hook-repo-root.ps1 is written to match.
        $jsonFilePath = $filePath -replace '\\', '\\\\'
        $line = '{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Read","input":{"file_path":"' + $jsonFilePath + '"}}]}}'
    }
    else {
        $line = '{"type":"assistant","message":{"content":[{"type":"text","text":"no file touched"}]}}'
    }
    Set-Content -LiteralPath $path -Value $line -Encoding UTF8
    return $path
}

$script:TranscriptToAhead = New-FixtureTranscript "to-ahead" $script:AheadRepo
$script:TranscriptNoUsablePath = New-FixtureTranscript "no-usable-path" $null
$script:StopGuardSkipLogPath = Join-Path $script:RepoRoot ".state/hook-logs/stop-guard-check2-skips.log"

# The log is appended-to, gitignored local state that can carry lines from earlier test runs
# (or earlier production runs on the same self-hosted runner workspace). Reviewer finding
# BLOCKING-2: without clearing it here, the AC-3 assertions below still
# passed against a fully reverted production fix, satisfied by stale lines a prior green run
# had written - a gate that cannot go red. Remove it before either AC-3 case runs so every
# assertion below is proven by THIS run's own fresh lines, never leftover state.
if (Test-Path -LiteralPath $script:StopGuardSkipLogPath) {
    Remove-Item -LiteralPath $script:StopGuardSkipLogPath -Force
}

Write-Case "SubagentStop with a non-repo cwd falls back to agent_transcript_path and still blocks a real unpushed commit"
$jsonFallback = New-StopJson -HookEvent "SubagentStop" -Overrides @{
    cwd                    = $script:NeutralCwd
    agent_transcript_path  = $script:TranscriptToAhead
    agent_id               = "issue-1025-fallback"
    agent_type             = "worker"
    session_id             = "issue-1025-fallback-session"
}
$rFallback = Invoke-HookWithStdin $jsonFallback
Test-Case "blocked" (Test-IsBlocked $rFallback) ("exit=" + $rFallback.ExitCode + " stdout=" + $rFallback.Stdout)
Test-Case "reason names the branch resolved via the transcript fallback" ($rFallback.Stderr -match 'chore/issue-999') $rFallback.Stderr

Write-Case "Stop (not SubagentStop) falls back to the common transcript_path field the same way"
$jsonFallbackStop = New-StopJson @{
    cwd              = $script:NeutralCwd
    transcript_path  = $script:TranscriptToAhead
    session_id       = "issue-1025-fallback-stop-session"
}
$rFallbackStop = Invoke-HookWithStdin $jsonFallbackStop
Test-Case "blocked" (Test-IsBlocked $rFallbackStop) ("exit=" + $rFallbackStop.ExitCode + " stdout=" + $rFallbackStop.Stdout)

Write-Case "a non-repo cwd with a transcript that names no usable path still fails open (unchanged)"
$jsonNoFallback = New-StopJson -HookEvent "SubagentStop" -Overrides @{
    cwd                    = $script:NeutralCwd
    agent_transcript_path  = $script:TranscriptNoUsablePath
    agent_id               = "issue-1025-no-fallback"
    session_id             = "issue-1025-no-fallback-session"
}
$rNoFallback = Invoke-HookWithStdin $jsonNoFallback
Test-Case "allowed" (Test-IsAllowed $rNoFallback) ("exit=" + $rNoFallback.ExitCode + " stderr=" + $rNoFallback.Stderr)

Write-Case "the unresolved check (2) above is recorded in the skip log, not silent"
Test-Case "skip log file exists" (Test-Path -LiteralPath $script:StopGuardSkipLogPath) $script:StopGuardSkipLogPath
# Unconditional from here on (BLOCKING-2): a missing log must FAIL this assertion, not skip it -
# $skipLogContent is "" when the file is absent, which never matches the reason= pattern below.
$skipLogContent = ""
if (Test-Path -LiteralPath $script:StopGuardSkipLogPath) {
    $skipLogContent = Get-Content -LiteralPath $script:StopGuardSkipLogPath -Raw
}
Test-Case "no-repo-resolved skip is recorded with this case's session id" `
    ($skipLogContent -match '(?m)^.*reason=no-repo-resolved.*sessionId=issue-1025-no-fallback-session.*$') $skipLogContent

Write-Case "a resolved repo whose branch does not match the claimed-task shape is also logged (branch-shape), while still allowed"
$jsonBranchShapeLog = New-StopJson @{ cwd = $script:OffShapeRepo; session_id = "issue-1025-branch-shape-session" }
$rBranchShapeLog = Invoke-HookWithStdin $jsonBranchShapeLog
Test-Case "allowed" (Test-IsAllowed $rBranchShapeLog) ("exit=" + $rBranchShapeLog.ExitCode + " stderr=" + $rBranchShapeLog.Stderr)
$skipLogContent2 = ""
if (Test-Path -LiteralPath $script:StopGuardSkipLogPath) {
    $skipLogContent2 = Get-Content -LiteralPath $script:StopGuardSkipLogPath -Raw
}
Test-Case "branch-shape skip is recorded with this case's session id" `
    ($skipLogContent2 -match '(?m)^.*reason=branch-shape.*sessionId=issue-1025-branch-shape-session.*$') $skipLogContent2

Write-Case "a cwd that IS a resolvable repo never falls back to the transcript, even when one is present with a different repo inside it (fast path unchanged)"
$jsonFastPath = New-StopJson @{
    cwd                   = $script:CleanRepo
    transcript_path       = $script:TranscriptToAhead
    session_id            = "issue-1025-fast-path-session"
}
$rFastPath = Invoke-HookWithStdin $jsonFastPath
Test-Case "allowed (cwd's own clean repo wins, not the transcript's ahead repo)" (Test-IsAllowed $rFastPath) ("exit=" + $rFastPath.ExitCode + " stderr=" + $rFastPath.Stderr)

# --- degenerate inputs: fail open, never crash, never block ---------------------------------

Write-Case "Malformed JSON on stdin fails open (allowed), does not crash"
$rMalformed = Invoke-HookWithStdin "{ not valid json"
Test-Case "exit 0" (Test-IsAllowed $rMalformed) $rMalformed.Stderr

Write-Case "Empty stdin fails open (allowed), does not crash"
$rEmpty = Invoke-HookWithStdin ""
Test-Case "exit 0" (Test-IsAllowed $rEmpty) $rEmpty.Stderr

Write-Case "A payload missing every optional field entirely (older/minimal client shape) fails open"
$rMinimal = Invoke-HookWithStdin '{"session_id":"t","hook_event_name":"Stop"}'
Test-Case "allowed" (Test-IsAllowed $rMinimal) ("exit=" + $rMinimal.ExitCode + " stderr=" + $rMinimal.Stderr)

Complete-Tests
