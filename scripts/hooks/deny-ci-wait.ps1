#Requires -Version 7
# PreToolUse hook: mechanizes "an agent never waits on CI".
#
# Incident this closes (rule: tokens are not spent on waiting): a
# fix-worker subagent for one PR spent ~146k tokens / 58 tool calls / 17 minutes, almost all of
# it polling a GitHub check through Monitor and sleep loops, and ended with "waiting for the
# monitor". The prose ban in worker.md and the Stop/SubagentStop guard (stop-guard.ps1)
# did not fire, because the agent never ended its turn - it kept waiting INSIDE the turn. A
# PreToolUse hook is the only point that sees each wait before it starts.
#
# On 2026-09-30 it was widened to the MAIN session: the dispatcher and the PM both went
# silent for ~58 min while sitting inside a `sleep N && <check>` on CI verify - a turn that
# does not end cannot receive the owner's or a peer's message (queued "a turn is in progress
# there"). An earlier version optimised for tokens and allowed that one-call wait in the main session; the
# price was an agent nobody can reach for as long as CI runs. The timer is now OUTSIDE the
# agent: Sortie reads CI and re-dispatches the PR once CI completes (WAIT_CI), and a main session that needs a
# later look of its own arms ScheduleWakeup/cron and ends its turn. So, for main sessions and
# subagents alike (a subagent is `agent_id` in the hook input - contract verified against
# https://code.claude.com/docs/en/hooks.md on 2026-09-08; fallback: a transcript path under
# `subagents/agent-*`):
#   - `sleep`/`Start-Sleep`/`timeout /t`/`[Thread]::Sleep` of 20 s or more is denied;
#   - any loop that contains a sleep is denied, and a `while`/`until` loop that re-reads CI
#     (`gh run view|list`, `gh pr checks`, `gh pr view ... statusCheckRollup`, `gh api` runs or
#     checks) is denied even without a sleep;
#   - `gh run watch` / `gh pr checks --watch` are denied (they block for the whole run);
#   - `Wait-Process`/bash `wait` on something that is not the agent's own child (a literal PID,
#     `-Name`, a piped process) is denied;
#   - Monitor is denied inside a subagent, and in the main session when it watches anything
#     external (GitHub via `gh`, a web request, a remote git ref);
#   - ScheduleWakeup is denied inside a subagent (a worker/reviewer reports and ends); in the
#     main session it IS the sanctioned timer and stays allowed.
# Exempt everywhere: waiting on the agent's OWN child process - the wait targets a variable
# (`$p.HasExited`, `$p.WaitForExit(`, `Wait-Process -Id $p.Id`, `Wait-Job $j`, `wait $!`,
# `wait %1`) or the same command starts the process it waits on (`Start-Process`, `Start-Job`,
# `Process]::Start`, a bash `&`). docs/roles/reviewer.md's local verify.ps1 wait is exactly
# that and stays one tool call.
# Quoted string literals are blanked before any pattern runs, so `git commit -m "... sleep
# 300 ..."` or `grep "sleep 60" docs/` are not waits (minor 1) - unless the
# command names an interpreter (`bash -c "..."`, `pwsh -Command "..."`, `cmd /c`, `iex`), whose
# quoted text is scanned raw because it is run, not quoted. A Monitor's
# command is always scanned raw, and a `ws` Monitor is always external.
#
# Fail-open throughout (same posture as deny-main-checkout-writes.ps1 and stop-guard.ps1): a
# hook that cannot parse its input allows the call; it can only ever ADD a deny.
#
# Contract (verified, see deny-main-checkout-writes.ps1 header): JSON on stdin once; a deny is
# `{ hookSpecificOutput: { hookEventName, permissionDecision, permissionDecisionReason } }` on
# stdout with exit 0; printing nothing and exiting 0 allows.

$ErrorActionPreference = "Stop"
try { [Console]::InputEncoding = [System.Text.Encoding]::UTF8 } catch { }

# Write-Decision / Exit-Deny / Exit-Allow / Get-ScanText live in scripts/lib/hook-decision.ps1
# (one copy for every hook). A missing lib is a broken checkout, not a reason to block
# a tool call.
try { . (Join-Path $PSScriptRoot "../lib/hook-decision.ps1") } catch { exit 0 }

# One instruction for every deny, plus a role-specific tail.
$Advice = "Do not wait. Take one snapshot now, report it, write when you will check next, end the turn. Sortie reads CI and re-dispatches once it completes (WAIT_CI) - that is the timer."
$SubagentTail = " A subagent puts branch / PR number / CI run id in its final message."
$MainTail = " A later look of your own is a ScheduleWakeup/cron, never a sleep."
$MaxWaitSeconds = 20

# Longest sleep, in seconds, requested anywhere in a shell command; 0 when none.
function Get-MaxSleepSeconds([string]$cmd) {
    $max = 0.0
    foreach ($m in [regex]::Matches($cmd, '(?<![\w.-])sleep\s+(\d+(?:\.\d+)?)([smhd]?)\b')) {
        $v = [double]$m.Groups[1].Value
        switch ($m.Groups[2].Value) { 'm' { $v *= 60 } 'h' { $v *= 3600 } 'd' { $v *= 86400 } }
        if ($v -gt $max) { $max = $v }
    }
    foreach ($m in [regex]::Matches($cmd, '(?i)Start-Sleep\s+(?:-s(?:econds)?\s+)?(\d+(?:\.\d+)?)\b')) {
        $v = [double]$m.Groups[1].Value
        if ($v -gt $max) { $max = $v }
    }
    foreach ($m in [regex]::Matches($cmd, '(?i)Start-Sleep\s+-m(?:illiseconds)?\s+(\d+)\b')) {
        $v = [double]$m.Groups[1].Value / 1000.0
        if ($v -gt $max) { $max = $v }
    }
    # cmd.exe `timeout /t N` and .NET `[Threading.Thread]::Sleep(ms)`.
    foreach ($m in [regex]::Matches($cmd, '(?i)(?<![\w.-])timeout(?:\.exe)?\s+/t\s+(\d+)\b')) {
        $v = [double]$m.Groups[1].Value
        if ($v -gt $max) { $max = $v }
    }
    foreach ($m in [regex]::Matches($cmd, '(?i)\bThread\]::Sleep\(\s*(\d+)\s*\)')) {
        $v = [double]$m.Groups[1].Value / 1000.0
        if ($v -gt $max) { $max = $v }
    }
    return $max
}

# The agent waits on its OWN child: the wait targets a variable, or this same command starts the
# process it waits on. A literal PID, `-Name` or a piped process is someone else's.
# A variable is not proof on its own: when the same command obtains the target by lookup
# (`Get-Process`/`gps`, `[Diagnostics.Process]::GetProcessById`/`GetProcessesByName`/
# `GetProcesses`), the variable holds someone else's process. The
# two-call reviewer pattern (`Start-Process -PassThru` in one call, `$p.HasExited` in the next)
# has no lookup and stays exempt.
function Test-OwnChildWait([string]$scan) {
    if ($scan -match '(?i)((?<![\w-])Get-Process\b|(?<![\w-])gps\b|Process\]::GetProcess(es|esByName|ById)\()') { return $false }
    if ($scan -match '(?i)(\$[\w:]+(?:\.\w+)*\.(HasExited\b|WaitForExit\()|Wait-Process\s+(-Id\s+)?\$|Wait-Job\b|(?<![\w-])wait\s+(\$|%))') { return $true }
    $launches = $scan -match '(?i)(Start-Process\b|Start-Job\b|Process\]::Start\(|&\s*(;|$|\r?\n|pid=|\w+=\$!))'
    $waits = $scan -match '(?i)(\.HasExited\b|Wait-Process\b|\.WaitForExit\(|(?<![\w-])wait(\s+\d+)?\s*(;|&&|\||$|\r?\n))'
    return ($launches -and $waits)
}

# Any wait on a process at all, own or not.
function Test-AnyProcessWait([string]$scan) {
    return ($scan -match '(?i)(\.HasExited\b|Wait-Process\b|\.WaitForExit\(|Wait-Job\b|(?<![\w-])wait\s+(\$|\d|%))')
}

# A command that re-reads CI state.
$CiReadPattern = '(?<![\w-])gh\s+(run\s+(view|list)\b|pr\s+checks\b|pr\s+view\b[^\r\n|;&]*statusCheckRollup|api\b[^\r\n|;&]*(check-runs|check-suites|actions/runs|/status\b))'
# Anything outside this machine: GitHub, a web request, a remote git ref.
$ExternalPattern = '(?i)((?<![\w-])gh\s|(?<![\w-])curl\b|(?<![\w-])wget\b|Invoke-WebRequest|Invoke-RestMethod|(?<![\w-])git\s+(fetch|ls-remote|pull)\b)'
# A Monitor additionally counts any URL as external (a `ws` Monitor, a script fed a URL) - found
# in review.
$MonitorExternalPattern = $ExternalPattern + '|(?i)\b(wss?|https?)://'
# The command hands text to an interpreter, so quoted text in it may be RUN, not merely quoted
# (found in review: `bash -c "while ...; sleep 60; done"`,
# `pwsh -Command "Start-Sleep 600; ..."`, `bash -c "sleep 600" && gh run view 1`). Deliberately
# coarse - the interpreter's NAME anywhere outside quotes, not an enumeration of its `-c`/`-Command`
# spellings: scripts/lib/hook-decision.ps1 records that enumerating wrapper
# flags lost three review rounds in a row to new spellings. The price is that a quoted `sleep 300`
# next to an interpreter name (`pwsh -File x.ps1 -Note "sleep 300"`) is scanned too - a rare false
# deny, against a missed wait that silences a main session for a whole CI run.
$InterpreterPattern = '(?i)((?<![\w.-])(bash|sh|zsh|dash|ksh|fish|pwsh|powershell|cmd|wsl|python[\d.]*|py|node|perl|ruby)(\.exe)?\b|Invoke-Expression\b|(?<![\w.-])(iex|eval)\b)'

try {
    $raw = [Console]::In.ReadToEnd()
    if ([string]::IsNullOrWhiteSpace($raw)) { Exit-Allow }
    $in = $raw | ConvertFrom-Json
    $tool = [string]$in.tool_name
    $inSubagent = -not [string]::IsNullOrWhiteSpace([string]$in.agent_id)
    if (-not $inSubagent -and ([string]$in.transcript_path) -match '[\\/]subagents[\\/]agent-') { $inSubagent = $true }
    $tail = if ($inSubagent) { $SubagentTail } else { $MainTail }
    $who = if ($inSubagent) { "A subagent" } else { "The main session" }

    switch ($tool) {
        'Monitor' {
            if ($inSubagent) { Exit-Deny ("Monitor is banned inside a subagent. " + $Advice + $tail) }
            # A `ws` Monitor is a WebSocket to somewhere else - external by construction, and with
            # `persistent: true` the longest wait the runtime offers.
            if ($null -ne $in.tool_input.ws) {
                Exit-Deny ("A WebSocket Monitor waits on an external event and keeps the main session's turn open, so the owner and peers cannot reach it. " + $Advice + $tail)
            }
            # The command a Monitor runs is itself the watched thing and is never prose, so it is
            # scanned RAW - quote-blanking would hide `pwsh -Command "gh pr checks 1"` or
            # `bash -c 'gh run view 1'`. Without a command field the whole
            # tool_input is scanned.
            $monitorCmd = [string]$in.tool_input.command
            $monitorText = if ([string]::IsNullOrWhiteSpace($monitorCmd)) { [string]($in.tool_input | ConvertTo-Json -Depth 5 -Compress) } else { $monitorCmd }
            if ($monitorText -match $MonitorExternalPattern) {
                Exit-Deny ("A Monitor on CI/GitHub or another external event keeps the main session's turn open, so the owner and peers cannot reach it. " + $Advice + $tail)
            }
            Exit-Allow
        }
        'ScheduleWakeup' {
            if ($inSubagent) { Exit-Deny ("ScheduleWakeup is banned inside a subagent. " + $Advice + $tail) }
            Exit-Allow
        }
        { $_ -in @('Bash', 'PowerShell') } {
            # A worker/reviewer never starts a background shell task -
            # the turn ends, the task is orphaned, and the agent "waits" on it. Mechanical, not prose.
            $bg = $in.tool_input.run_in_background
            $workerSession = $false
            try { . (Join-Path $PSScriptRoot "../lib/worker-session.ps1"); $workerSession = [bool](Test-WorkerSession) } catch { }
            if (($bg -eq $true -or [string]$bg -eq 'true') -and ($inSubagent -or $workerSession)) {
                Exit-Deny ("run_in_background is banned for a subagent: the task outlives the turn and the agent ends up waiting on it. Run the command synchronously, stdout/stderr to files. " + $Advice + $tail)
            }
            $cmd = [string]$in.tool_input.command
            if ([string]::IsNullOrWhiteSpace($cmd)) { Exit-Allow }
            $scan = Get-ScanText $cmd
            # A command that feeds text to an interpreter is scanned raw: its quoted text may be
            # the very loop or sleep it runs.
            if ($scan -match $InterpreterPattern) { $scan = $cmd }
            if ($scan -match '(?<![\w-])gh\s+run\s+watch\b' -or $scan -match '(?<![\w-])gh\s+pr\s+checks\b[^\r\n|;&]*--watch\b') {
                Exit-Deny ("gh ... --watch blocks a tool call for the whole CI run. " + $Advice + $tail)
            }
            # Waiting on the agent's own child process is its own work, not an external event.
            # The exemption covers that wait only: a command that also reads CI or anything
            # external is not whitelisted wholesale - it skips only the not-own-child deny and
            # still goes through the sleep/loop/CI checks below.
            $ownChild = Test-OwnChildWait $scan
            if ($ownChild -and $scan -notmatch $CiReadPattern -and $scan -notmatch $ExternalPattern) { Exit-Allow }
            if (-not $ownChild -and (Test-AnyProcessWait $scan)) {
                Exit-Deny ("Waiting on a process that is not this command's own child (a literal PID, -Name or a piped process) is waiting on something outside the agent's own work. " + $Advice + $tail)
            }
            $maxSleep = Get-MaxSleepSeconds $scan
            if ($maxSleep -ge $MaxWaitSeconds) {
                Exit-Deny ("$who may not sleep $([int]$maxSleep) s ($MaxWaitSeconds s or more is denied) - that is waiting on something outside its own work. " + $Advice + $tail)
            }
            $hasLoop = $scan -match '(?<![\w-])(while|until|for|foreach|do)\b'
            if ($hasLoop -and $scan -match '(?i)((?<![\w.-])(sleep|Start-Sleep)\b|Thread\]::Sleep\(|(?<![\w.-])timeout(?:\.exe)?\s+/t\b)') {
                Exit-Deny ("A polling loop (loop keyword + sleep) is a wait on an external event. " + $Advice + $tail)
            }
            if ($scan -match '(?<![\w-])(while|until)\b' -and $scan -match $CiReadPattern) {
                Exit-Deny ("A while/until loop that re-reads CI is a wait on CI even without a sleep. " + $Advice + $tail)
            }
            Exit-Allow
        }
        default { Exit-Allow }
    }
}
catch {
    exit 0
}
