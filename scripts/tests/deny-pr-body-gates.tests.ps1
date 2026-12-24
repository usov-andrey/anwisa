# Self-tests for scripts/hooks/deny-pr-body-gates.ps1 (second reopen): in a session marked
# ANWISA_WORKER_SESSION every hand-made publication - `git push`, `gh pr create|edit|merge|ready`, a `gh api` write
# to `pulls` - is denied by command NAME with the hint to check the body with pr-body-check.ps1 and
# publish from a Sortie session; outside a marked session nothing is denied. Every case runs the REAL hook
# through the Claude Code contract (JSON on stdin, JSON decision on stdout). The stdin routing is
# deny-part-of-closing-commit.tests.ps1's.

. "$PSScriptRoot\_harness.ps1"

$hookScript = Join-Path (Join-Path $script:RepoRoot "scripts") (Join-Path "hooks" "deny-pr-body-gates.ps1")

$pwshCmd = Get-Command pwsh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $pwshCmd) { throw "pwsh (PowerShell 7) was not found on PATH - the hook requires it (#Requires -Version 7)." }
$script:Pwsh7Path = $pwshCmd.Source

function Invoke-ProcessWithStdin([string]$exePath, [string[]]$exeArgs, [string]$stdinText) {
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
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

function Invoke-Hook([string]$command, [string]$tool = "Bash") {
    $json = [ordered]@{ session_id = "test-session"; cwd = $script:RepoRoot; hook_event_name = "PreToolUse"; tool_name = $tool; tool_input = @{ command = $command } } | ConvertTo-Json -Depth 5 -Compress
    return Invoke-ProcessWithStdin $script:Pwsh7Path @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $hookScript) $json
}
function Get-Decision($result) {
    if ([string]::IsNullOrWhiteSpace($result.Stdout)) { return "allow" }
    try { return [string](($result.Stdout | ConvertFrom-Json).hookSpecificOutput.permissionDecision) } catch { return "allow" }
}
function Get-Reason($result) {
    try { return [string](($result.Stdout | ConvertFrom-Json).hookSpecificOutput.permissionDecisionReason) } catch { return "" }
}

$hint = "scripts/pr-body-check.ps1 -BodyFile <file>"
$denied = @(
    "git push origin HEAD",
    "git push --force-with-lease origin HEAD:refs/heads/fix/issue-1",
    "git -C wt push origin HEAD",
    "git -c core.x=y push",
    "gh pr create --title t --body-file b.md",
    "gh pr create -B main --title t --body-file b.md",
    "gh pr create --title t --body 'Closes #7'",
    "gh pr edit 5 --body-file b.md",
    "gh pr edit 5 --add-label overlap-ok",
    "gh pr merge 5 --auto --squash",
    "gh pr ready 5",
    "gh api -X PATCH repos/o/r/pulls/5 -f body=x",
    "gh api repos/o/r/pulls/5 --method PATCH --input b.json",
    "gh api repos/o/r/pulls/5/merge -X PUT",
    "echo hi; gh pr create --title t -b x",
    "cat > f.md <<'EOF' && gh pr create --title t --body x`nhello`nEOF",
    "echo `"<<'EOF'`"`ngit push origin HEAD`nEOF",
    "echo '<<`"EOF`"'`ngh pr create --title t --body x`nEOF"
)
$allowed = @(
    "git commit -m 'run gh pr create and git push later'",
    "git status",
    "git fetch origin main",
    "gh pr view 5 --repo o/r --json body",
    "gh pr list --head fix/issue-1",
    "gh pr checks 5",
    "gh api repos/o/r/pulls/5/files --paginate",
    "gh issue comment 5 --body-file c.md",
    "pwsh -NoProfile -File scripts/pr-body-check.ps1 -BodyFile b.md",
    "cat > v.md <<'EOF'`ngh pr create -B main --body x; git push`nEOF",
    "cat > a.md <<'EOF'`ndon't`nEOF`ncat > b.md <<'EOF'`nlater: git push`nEOF",
    "pwsh scripts/gh-reviewer.ps1 -Action approve -Repo o/r -PR 5 -BodyFile b.md -ReviewedSha abc"
)

$saved = $env:ANWISA_WORKER_SESSION
try {
    $env:ANWISA_WORKER_SESSION = "1"

    Write-Case "AC-12: with the worker marker each hand-made publication is denied with the publish hint"
    foreach ($c in $denied) {
        $r = Invoke-Hook $c
        Test-Case "denied: $($c -replace '\r?\n', ' | ')" ((Get-Decision $r) -eq "deny" -and (Get-Reason $r) -match [regex]::Escape($hint)) "exit=$($r.ExitCode) out=$($r.Stdout) err=$($r.Stderr)"
    }
    $r = Invoke-Hook "git push origin HEAD" "PowerShell"
    Test-Case "the PowerShell tool is covered too" ((Get-Decision $r) -eq "deny") "out=$($r.Stdout)"

    Write-Case "neighbour: reads, commits, the reviewer verdict script and heredoc prose are not publications"
    foreach ($c in $allowed) {
        $r = Invoke-Hook $c
        Test-Case "allowed: $($c -replace '\r?\n', ' | ')" ((Get-Decision $r) -eq "allow" -and $r.ExitCode -eq 0) "exit=$($r.ExitCode) out=$($r.Stdout) err=$($r.Stderr)"
    }

    Write-Case "AC-12: without the worker marker none of them is denied"
    Remove-Item -LiteralPath 'Env:ANWISA_WORKER_SESSION' -ErrorAction SilentlyContinue
    foreach ($c in $denied) {
        $r = Invoke-Hook $c
        Test-Case "no marker, allowed: $($c -replace '\r?\n', ' | ')" ((Get-Decision $r) -eq "allow" -and $r.ExitCode -eq 0) "exit=$($r.ExitCode) out=$($r.Stdout)"
    }

    Write-Case "the hook reads no body and keeps no copy of the body checks"
    $hookText = Get-Content -LiteralPath $hookScript -Raw
    Test-Case "no body-file parsing in the hook" ($hookText -notmatch "body-file\)" -and $hookText -notmatch "Test-PrBodyGates") ""
}
finally {
    if ($null -eq $saved) { Remove-Item -LiteralPath 'Env:ANWISA_WORKER_SESSION' -ErrorAction SilentlyContinue } else { $env:ANWISA_WORKER_SESSION = $saved }
}

Complete-Tests
