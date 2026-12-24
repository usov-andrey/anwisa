# Self-tests for scripts/hooks/deny-ci-wait.ps1: the machine form of "an agent
# never waits on CI". Every case runs the REAL hook through the exact Claude Code contract (JSON
# on the child's stdin, exit code + JSON-on-stdout back), the same way
# deny-main-checkout-writes.tests.ps1 does; the stdin routing below is that file's
# Invoke-ProcessWithStdin (cmd.exe redirection on Windows so no BOM ever
# reaches the hook, ProcessStartInfo elsewhere).

. "$PSScriptRoot\_harness.ps1"
. "$PSScriptRoot\helpers\invoke-hook-inproc.ps1"

$hookScript = Join-Path (Join-Path $script:RepoRoot "scripts") (Join-Path "hooks" "deny-ci-wait.ps1")

function Resolve-Pwsh7 {
    $cmd = Get-Command pwsh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { return $cmd.Source }
    throw "pwsh (PowerShell 7) was not found on PATH - the hook requires it (#Requires -Version 7)."
}
$script:Pwsh7Path = Resolve-Pwsh7

function Invoke-ProcessWithStdin([string]$exePath, [string[]]$exeArgs, [string]$stdinText) {
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    if (Test-IsWindowsPlatform) {
        $childCommand = '"' + $exePath + '" ' + (($exeArgs | ForEach-Object {
                    if ($_ -match '[\s"]') { '"' + ($_ -replace '"', '\"') + '"' } else { $_ }
                }) -join ' ')
        $tmpStdin = Join-Path ([System.IO.Path]::GetTempPath()) ("ci-wait-hook-stdin-$PID-" + [guid]::NewGuid().ToString('N').Substring(0, 8) + ".json")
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
# exit-code contract, BOM included); the rest run in-process (one pwsh per case made
# this file one of the slowest infra tests). See scripts/tests/helpers/invoke-hook-inproc.ps1 for
# what the in-process runner does and does not reproduce.
$script:RealProcessCases = 3
function Invoke-Hook([string]$jsonInput) {
    if ($script:RealProcessCases -gt 0) {
        $script:RealProcessCases--
        return Invoke-ProcessWithStdin $script:Pwsh7Path @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $hookScript) $jsonInput
    }
    return Invoke-HookInProcess -HookPath $hookScript -StdinText $jsonInput
}

function New-ToolUseJson([string]$toolName, [hashtable]$toolInput, [string]$agentId = "", [string]$transcript = "test-transcript.jsonl") {
    $payload = [ordered]@{
        session_id      = "test-session"
        transcript_path = $transcript
        cwd             = $script:RepoRoot
        hook_event_name = "PreToolUse"
        tool_name       = $toolName
        tool_input      = $toolInput
        tool_use_id     = "toolu_test"
    }
    if ($agentId) { $payload.agent_id = $agentId; $payload.agent_type = "general-purpose" }
    return ($payload | ConvertTo-Json -Depth 5 -Compress)
}

function Test-IsDenied($result) {
    if ($result.ExitCode -ne 0) { return $false }
    if ([string]::IsNullOrWhiteSpace($result.Stdout)) { return $false }
    try { return (($result.Stdout | ConvertFrom-Json).hookSpecificOutput.permissionDecision -eq "deny") } catch { return $false }
}
function Test-IsAllowed($result) {
    if ($result.ExitCode -ne 0) { return $false }
    if ([string]::IsNullOrWhiteSpace($result.Stdout)) { return $true }
    try { return (($result.Stdout | ConvertFrom-Json).hookSpecificOutput.permissionDecision -ne "deny") } catch { return $true }
}
function Get-Reason($result) { try { return ($result.Stdout | ConvertFrom-Json).hookSpecificOutput.permissionDecisionReason } catch { return "" } }

$sub = "a0123456789abcdef"

Write-Case "AC-1: Monitor is denied in a subagent, and in the main session when it watches CI/GitHub"
$r = Invoke-Hook (New-ToolUseJson "Monitor" @{ command = "gh run view 1 --json status" })
Test-Case "main: Monitor on gh run view denied" (Test-IsDenied $r) $r.Stdout
Test-Case "main: reason says do not wait, WAIT_CI is the timer" ((Get-Reason $r) -match 'Do not wait' -and (Get-Reason $r) -match 'WAIT_CI') $r.Stdout
Test-Case "main: reason names ScheduleWakeup for a later look" ((Get-Reason $r) -match 'ScheduleWakeup') $r.Stdout
$r = Invoke-Hook (New-ToolUseJson "Monitor" @{ command = "tail -f .state/verify.out.log" })
Test-Case "main: Monitor on a local log allowed" (Test-IsAllowed $r) $r.Stdout
$r = Invoke-Hook (New-ToolUseJson "Monitor" @{ command = "gh run view 1 --json status" } $sub)
Test-Case "subagent: denied" (Test-IsDenied $r) $r.Stdout
Test-Case "subagent: reason says do not wait and to report ids" ((Get-Reason $r) -match 'Do not wait' -and (Get-Reason $r) -match 'CI run id') $r.Stdout

Write-Case "AC-1: ScheduleWakeup is denied only inside a subagent"
$r = Invoke-Hook (New-ToolUseJson "ScheduleWakeup" @{ delaySeconds = 600 } $sub)
Test-Case "subagent: denied" (Test-IsDenied $r) $r.Stdout
$r = Invoke-Hook (New-ToolUseJson "ScheduleWakeup" @{ delaySeconds = 600 })
Test-Case "main: allowed (the /loop skill lives there)" (Test-IsAllowed $r) $r.Stdout

Write-Case "AC-1: gh run watch / gh pr checks --watch are denied everywhere"
$r = Invoke-Hook (New-ToolUseJson "Bash" @{ command = "gh run watch 34208206754 --repo o/r" })
Test-Case "main: gh run watch denied" (Test-IsDenied $r) $r.Stdout
Test-Case "main: reason no longer recommends a one-call sleep" (-not ((Get-Reason $r) -match 'sleep <seconds>') -and (Get-Reason $r) -match 'Do not wait') $r.Stdout
$r = Invoke-Hook (New-ToolUseJson "PowerShell" @{ command = "gh pr checks 876 --repo o/r --watch" } $sub)
Test-Case "subagent: gh pr checks --watch denied" (Test-IsDenied $r) $r.Stdout
$r = Invoke-Hook (New-ToolUseJson "Bash" @{ command = "gh pr checks 876 --repo o/r" })
Test-Case "gh pr checks without --watch allowed" (Test-IsAllowed $r) $r.Stdout

Write-Case "AC-1: neither a subagent nor the main session may sleep 20 s or more"
$r = Invoke-Hook (New-ToolUseJson "Bash" @{ command = "sleep 300; gh run view 1" } $sub)
Test-Case "subagent: sleep 300 denied" (Test-IsDenied $r) $r.Stdout
Test-Case "reason names the seconds" ((Get-Reason $r) -match '300 s') $r.Stdout
$r = Invoke-Hook (New-ToolUseJson "PowerShell" @{ command = "Start-Sleep -Seconds 45; gh run view 1" } $sub)
Test-Case "subagent: Start-Sleep -Seconds 45 denied" (Test-IsDenied $r) $r.Stdout
$r = Invoke-Hook (New-ToolUseJson "PowerShell" @{ command = "Start-Sleep -Milliseconds 60000" } $sub)
Test-Case "subagent: Start-Sleep -Milliseconds 60000 denied" (Test-IsDenied $r) $r.Stdout
$r = Invoke-Hook (New-ToolUseJson "Bash" @{ command = "sleep 5m && gh run view 1" } $sub)
Test-Case "subagent: sleep 5m denied" (Test-IsDenied $r) $r.Stdout
$r = Invoke-Hook (New-ToolUseJson "Bash" @{ command = "sleep 5; gh run view 1" } $sub)
Test-Case "subagent: sleep 5 allowed" (Test-IsAllowed $r) $r.Stdout
$r = Invoke-Hook (New-ToolUseJson "Bash" @{ command = "sleep 25; gh run view 1" } $sub)
Test-Case "subagent: sleep 25 denied (threshold is 20 s now)" (Test-IsDenied $r) $r.Stdout
$r = Invoke-Hook (New-ToolUseJson "Bash" @{ command = "sleep 420; gh run view 1" })
Test-Case "main: sleep 420 denied (the turn cannot hear the owner while it sleeps)" (Test-IsDenied $r) $r.Stdout
$r = Invoke-Hook (New-ToolUseJson "Bash" @{ command = "sleep 90 && gh run view 1 --json status" })
Test-Case "main: sleep 90 && gh run view denied" (Test-IsDenied $r) $r.Stdout
Test-Case "main: reason names the seconds and the 20 s limit" ((Get-Reason $r) -match '90 s' -and (Get-Reason $r) -match '20 s') $r.Stdout
$r = Invoke-Hook (New-ToolUseJson "PowerShell" @{ command = "Start-Sleep -Seconds 20; gh pr checks 1" })
Test-Case "main: Start-Sleep -Seconds 20 denied (boundary)" (Test-IsDenied $r) $r.Stdout
$r = Invoke-Hook (New-ToolUseJson "Bash" @{ command = "sleep 5" })
Test-Case "main: sleep 5 allowed" (Test-IsAllowed $r) $r.Stdout
$r = Invoke-Hook (New-ToolUseJson "Bash" @{ command = "sleep 19; git status" })
Test-Case "main: sleep 19 allowed" (Test-IsAllowed $r) $r.Stdout
$r = Invoke-Hook (New-ToolUseJson "PowerShell" @{ command = "timeout /t 60; gh run view 1" })
Test-Case "main: cmd timeout /t 60 denied" (Test-IsDenied $r) $r.Stdout
$r = Invoke-Hook (New-ToolUseJson "PowerShell" @{ command = "[System.Threading.Thread]::Sleep(60000)" })
Test-Case "main: Thread::Sleep(60000) denied" (Test-IsDenied $r) $r.Stdout

Write-Case "AC-1: a polling loop is denied in a subagent and in the main session"
$r = Invoke-Hook (New-ToolUseJson "Bash" @{ command = 'while true; do gh run view 1 --json status; sleep 10; done' } $sub)
Test-Case "subagent: while+sleep denied" (Test-IsDenied $r) $r.Stdout
$r = Invoke-Hook (New-ToolUseJson "Bash" @{ command = 'while true; do gh run view 1 --json status; sleep 10; done' })
Test-Case "main: while+sleep denied" (Test-IsDenied $r) $r.Stdout
$r = Invoke-Hook (New-ToolUseJson "PowerShell" @{ command = 'foreach ($i in 1..30) { gh pr view 1 --json statusCheckRollup; Start-Sleep -Seconds 10 }' })
Test-Case "main: foreach + Start-Sleep 10 denied" (Test-IsDenied $r) $r.Stdout
$r = Invoke-Hook (New-ToolUseJson "PowerShell" @{ command = 'while ((gh pr view 1 --json statusCheckRollup -q .statusCheckRollup[0].status) -ne ''COMPLETED'') { }' })
Test-Case "main: while loop re-reading CI without a sleep denied" (Test-IsDenied $r) $r.Stdout
$r = Invoke-Hook (New-ToolUseJson "Bash" @{ command = 'for f in *.md; do wc -l $f; done' } $sub)
Test-Case "subagent: loop without sleep allowed" (Test-IsAllowed $r) $r.Stdout
$r = Invoke-Hook (New-ToolUseJson "Bash" @{ command = 'for n in 1401 1402; do gh pr checks $n --repo o/r; done' })
Test-Case "main: one-pass snapshot over several PRs (for, no sleep) allowed" (Test-IsAllowed $r) $r.Stdout
$r = Invoke-Hook (New-ToolUseJson "Bash" @{ command = 'gh pr checks 1402 --repo o/r' })
Test-Case "main: a single CI snapshot allowed" (Test-IsAllowed $r) $r.Stdout

Write-Case "AC-1: waiting on a process that is not the agent's own child is denied"
$r = Invoke-Hook (New-ToolUseJson "PowerShell" @{ command = 'Wait-Process -Id 4242' })
Test-Case "main: Wait-Process on a literal PID denied" (Test-IsDenied $r) $r.Stdout
$r = Invoke-Hook (New-ToolUseJson "PowerShell" @{ command = 'Get-Process pwsh | Wait-Process' } $sub)
Test-Case "subagent: piped Wait-Process denied" (Test-IsDenied $r) $r.Stdout
$r = Invoke-Hook (New-ToolUseJson "PowerShell" @{ command = 'Wait-Process -Name claude' })
Test-Case "main: Wait-Process -Name denied" (Test-IsDenied $r) $r.Stdout
$r = Invoke-Hook (New-ToolUseJson "PowerShell" @{ command = '$p = Start-Process pwsh -ArgumentList ''-File'',''scripts/verify.ps1'' -PassThru; $p.WaitForExit(); Get-Content out.log' })
Test-Case "main: own Start-Process child + WaitForExit allowed" (Test-IsAllowed $r) $r.Stdout
$r = Invoke-Hook (New-ToolUseJson "PowerShell" @{ command = '$p = Start-Process pwsh -ArgumentList ''-File'',''scripts/verify.ps1'' -PassThru; $p.WaitForExit(); gh pr comment 1 --body-file out.md' })
Test-Case "main: own child wait followed by one gh call (no sleep, no loop) allowed" (Test-IsAllowed $r) $r.Stdout

Write-Case "Review F1: an own-child wait does not whitelist a CI poll in the same command"
foreach ($agent in @("", $sub)) {
    $label = if ($agent) { "subagent" } else { "main" }
    $r = Invoke-Hook (New-ToolUseJson "PowerShell" @{ command = 'Wait-Job $j; while ($true) { gh run view 1 --json status; Start-Sleep 60 }' } $agent)
    Test-Case "${label}: Wait-Job + while CI poll with sleep denied" (Test-IsDenied $r) $r.Stdout
    $r = Invoke-Hook (New-ToolUseJson "PowerShell" @{ command = 'while (-not $p.HasExited) { gh run view 1; Start-Sleep 60 }' } $agent)
    Test-Case "${label}: HasExited loop that also reads CI denied" (Test-IsDenied $r) $r.Stdout
    $r = Invoke-Hook (New-ToolUseJson "PowerShell" @{ command = 'Wait-Job $j; while ((gh pr view 1 --json statusCheckRollup -q .statusCheckRollup[0].status) -ne ''COMPLETED'') { }' } $agent)
    Test-Case "${label}: Wait-Job + while CI re-read without sleep denied" (Test-IsDenied $r) $r.Stdout
}

Write-Case "Review F2: a variable holding a looked-up process is not the agent's own child"
foreach ($agent in @("", $sub)) {
    $label = if ($agent) { "subagent" } else { "main" }
    $r = Invoke-Hook (New-ToolUseJson "PowerShell" @{ command = '$x = Get-Process -Id 4242; while (-not $x.HasExited) { Start-Sleep 60 }' } $agent)
    Test-Case "${label}: Get-Process -Id + HasExited loop denied" (Test-IsDenied $r) $r.Stdout
    $r = Invoke-Hook (New-ToolUseJson "PowerShell" @{ command = '$p = Get-Process claude; $p.WaitForExit()' } $agent)
    Test-Case "${label}: Get-Process by name + WaitForExit denied" (Test-IsDenied $r) $r.Stdout
    $r = Invoke-Hook (New-ToolUseJson "PowerShell" @{ command = '$p = [System.Diagnostics.Process]::GetProcessById(4242); $p.WaitForExit()' } $agent)
    Test-Case "${label}: Process::GetProcessById + WaitForExit denied" (Test-IsDenied $r) $r.Stdout
    $r = Invoke-Hook (New-ToolUseJson "PowerShell" @{ command = '$p = gps claude; Wait-Process -Id $p.Id' } $agent)
    Test-Case "${label}: gps alias + Wait-Process -Id `$p.Id denied" (Test-IsDenied $r) $r.Stdout
}

Write-Case "Review B1/B2: a quoted wrapper or a ws Monitor does not escape the main-session Monitor deny"
$r = Invoke-Hook (New-ToolUseJson "Monitor" @{ command = 'pwsh -NoProfile -Command "gh pr checks 1418 --repo o/r"' })
Test-Case "main: Monitor pwsh -Command `"gh pr checks`" denied" (Test-IsDenied $r) $r.Stdout
$r = Invoke-Hook (New-ToolUseJson "Monitor" @{ command = "bash -c 'gh run view 1 --json status'" })
Test-Case "main: Monitor bash -c 'gh run view' denied" (Test-IsDenied $r) $r.Stdout
$r = Invoke-Hook (New-ToolUseJson "Monitor" @{ persistent = $true; ws = @{ url = "wss://events.example.com/gh" } })
Test-Case "main: persistent ws Monitor denied" (Test-IsDenied $r) $r.Stdout
Test-Case "main: ws deny says do not wait" ((Get-Reason $r) -match 'Do not wait') $r.Stdout
$r = Invoke-Hook (New-ToolUseJson "Monitor" @{ command = 'python poll.py https://api.example.com/status' })
Test-Case "main: Monitor on a command fed a URL denied" (Test-IsDenied $r) $r.Stdout
$r = Invoke-Hook (New-ToolUseJson "Monitor" @{ command = 'tail -f ".state/verify out.log"' })
Test-Case "main: Monitor on a quoted local log path still allowed" (Test-IsAllowed $r) $r.Stdout

Write-Case "Review B3: an interpreter wrapper does not hide the loop or the sleep it runs"
foreach ($agent in @("", $sub)) {
    $label = if ($agent) { "subagent" } else { "main" }
    $r = Invoke-Hook (New-ToolUseJson "Bash" @{ command = 'bash -c "while true; do gh run view 1; sleep 60; done"' } $agent)
    Test-Case "${label}: bash -c `"while ...; sleep 60; done`" denied" (Test-IsDenied $r) $r.Stdout
    $r = Invoke-Hook (New-ToolUseJson "PowerShell" @{ command = 'pwsh -NoProfile -Command "Start-Sleep 600; gh run view 1"' } $agent)
    Test-Case "${label}: pwsh -Command `"Start-Sleep 600; ...`" denied" (Test-IsDenied $r) $r.Stdout
    $r = Invoke-Hook (New-ToolUseJson "Bash" @{ command = 'bash -c "sleep 600" && gh run view 1' } $agent)
    Test-Case "${label}: bash -c `"sleep 600`" && gh run view denied" (Test-IsDenied $r) $r.Stdout
    $r = Invoke-Hook (New-ToolUseJson "Bash" @{ command = "bash -lc 'sleep 90 && gh pr checks 1'" } $agent)
    Test-Case "${label}: fused-flag bash -lc 'sleep 90 && ...' denied" (Test-IsDenied $r) $r.Stdout
    $r = Invoke-Hook (New-ToolUseJson "PowerShell" @{ command = 'cmd /c "timeout /t 120 && gh run view 1"' } $agent)
    Test-Case "${label}: cmd /c `"timeout /t 120 ...`" denied" (Test-IsDenied $r) $r.Stdout
    $r = Invoke-Hook (New-ToolUseJson "PowerShell" @{ command = 'Invoke-Expression "while (1) { gh pr checks 1; Start-Sleep 30 }"' } $agent)
    Test-Case "${label}: Invoke-Expression `"while ... Start-Sleep 30`" denied" (Test-IsDenied $r) $r.Stdout
    $r = Invoke-Hook (New-ToolUseJson "Bash" @{ command = 'bash -c "git status && sleep 2"' } $agent)
    Test-Case "${label}: bash -c with a short sleep and no loop allowed" (Test-IsAllowed $r) $r.Stdout
}

Write-Case "Exempt: a subagent waiting on its OWN child process (reviewer.md local verify) is allowed"
$r = Invoke-Hook (New-ToolUseJson "PowerShell" @{ command = 'while (-not $p.HasExited) { Start-Sleep -Seconds 60 }; Get-Content $out' } $sub)
Test-Case "while HasExited + Start-Sleep 60 allowed" (Test-IsAllowed $r) $r.Stdout
$r = Invoke-Hook (New-ToolUseJson "PowerShell" @{ command = 'Wait-Process -Id $p.Id -Timeout 1800' } $sub)
Test-Case "Wait-Process allowed" (Test-IsAllowed $r) $r.Stdout
$r = Invoke-Hook (New-ToolUseJson "Bash" @{ command = 'pwsh -File scripts/verify.ps1 > out.log 2>&1 & pid=$!; wait $pid; tail out.log' } $sub)
Test-Case "bash wait on own pid allowed" (Test-IsAllowed $r) $r.Stdout

Write-Case "Quoted text is not a wait: commit messages and grep patterns mentioning sleep are allowed in a subagent"
$r = Invoke-Hook (New-ToolUseJson "Bash" @{ command = 'git commit -m "fix: handle sleep 300 in the runner loop"' } $sub)
Test-Case "git commit -m with sleep in the message allowed" (Test-IsAllowed $r) $r.Stdout
$r = Invoke-Hook (New-ToolUseJson "Bash" @{ command = 'grep -rn "sleep 60" docs/ scripts/' } $sub)
Test-Case "grep for sleep allowed" (Test-IsAllowed $r) $r.Stdout
$r = Invoke-Hook (New-ToolUseJson "Bash" @{ command = 'echo "waiting"; sleep 90; gh run view 1' } $sub)
Test-Case "a real sleep 90 next to a quoted string is still denied" (Test-IsDenied $r) $r.Stdout

Write-Case "AC-1: subagent detected from the transcript path when agent_id is absent"
$r = Invoke-Hook (New-ToolUseJson "Bash" @{ command = "sleep 120" } "" "C:\Users\user\.claude\projects\p\sess\subagents\agent-a1b2.jsonl")
Test-Case "denied via subagents/agent-* path" (Test-IsDenied $r) $r.Stdout

Write-Case "run_in_background is denied in a subagent, allowed in the main session"
$r = Invoke-Hook (New-ToolUseJson "Bash" @{ command = "pwsh -File scripts/x.ps1"; run_in_background = $true } $sub)
Test-Case "Bash run_in_background denied in subagent" (Test-IsDenied $r) $r.Stdout
$r = Invoke-Hook (New-ToolUseJson "PowerShell" @{ command = "git status"; run_in_background = $true } $sub)
Test-Case "PowerShell run_in_background denied in subagent" (Test-IsDenied $r) $r.Stdout
$r = Invoke-Hook (New-ToolUseJson "Bash" @{ command = "git status"; run_in_background = $false } $sub)
Test-Case "run_in_background false allowed in subagent" (Test-IsAllowed $r) $r.Stdout
$savedWorkerSession = $env:ANWISA_WORKER_SESSION
try {
    $env:ANWISA_WORKER_SESSION = $null
    $r = Invoke-Hook (New-ToolUseJson "Bash" @{ command = "git status"; run_in_background = $true })
    Test-Case "run_in_background allowed in the main session" (Test-IsAllowed $r) $r.Stdout
    $env:ANWISA_WORKER_SESSION = "1"
    $r = Invoke-Hook (New-ToolUseJson "Bash" @{ command = "git status"; run_in_background = $true } "" "C:\x\sess.jsonl")
    Test-Case "run_in_background denied in a top-level worker/reviewer session" (Test-IsDenied $r) $r.Stdout
    $r = Invoke-Hook (New-ToolUseJson "PowerShell" @{ command = "git status"; run_in_background = $true } "" "C:\x\sess.jsonl")
    Test-Case "PowerShell run_in_background denied in a worker session" (Test-IsDenied $r) $r.Stdout
    $r = Invoke-Hook (New-ToolUseJson "Bash" @{ command = "git status" } "" "C:\x\sess.jsonl")
    Test-Case "foreground command allowed in a worker session" (Test-IsAllowed $r) $r.Stdout
}
finally { $env:ANWISA_WORKER_SESSION = $savedWorkerSession }

Write-Case "Fail-open: unrelated tools and malformed input are allowed"
$r = Invoke-Hook (New-ToolUseJson "Edit" @{ file_path = "x.md" } $sub)
Test-Case "Edit allowed" (Test-IsAllowed $r) $r.Stdout
$r = Invoke-Hook "this is not json {"
Test-Case "malformed stdin allowed" (Test-IsAllowed $r) $r.Stdout
$r = Invoke-Hook (New-ToolUseJson "Bash" @{ command = "git status" } $sub)
Test-Case "ordinary subagent command allowed" (Test-IsAllowed $r) $r.Stdout

Complete-Tests
