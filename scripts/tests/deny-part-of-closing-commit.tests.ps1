# Self-tests for scripts/hooks/deny-part-of-closing-commit.ps1: a `git commit`
# whose message says "part of #N" and closes the same #N is denied before it lands (two PRs
# went red on linked-issue for a `fix(#N): ... (part of #N)` subject). Every
# case runs the REAL hook through the Claude Code contract (JSON on stdin, JSON decision on
# stdout); the stdin routing is deny-ci-wait.tests.ps1's Invoke-ProcessWithStdin.

. "$PSScriptRoot\_harness.ps1"

$hookScript = Join-Path (Join-Path $script:RepoRoot "scripts") (Join-Path "hooks" "deny-part-of-closing-commit.ps1")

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
        $tmpStdin = Join-Path ([System.IO.Path]::GetTempPath()) ("part-of-hook-stdin-$PID-" + [guid]::NewGuid().ToString('N').Substring(0, 8) + ".json")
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

function Invoke-Hook([string]$jsonInput) {
    return Invoke-ProcessWithStdin $script:Pwsh7Path @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $hookScript) $jsonInput
}
function New-CommandJson([string]$toolName, [string]$command) {
    return ([ordered]@{ session_id = "test-session"; cwd = $script:RepoRoot; hook_event_name = "PreToolUse"; tool_name = $toolName; tool_input = @{ command = $command } } | ConvertTo-Json -Depth 5 -Compress)
}
function Get-Decision($result) {
    if ([string]::IsNullOrWhiteSpace($result.Stdout)) { return "allow" }
    try { return [string](($result.Stdout | ConvertFrom-Json).hookSpecificOutput.permissionDecision) } catch { return "allow" }
}

Write-Case "the exact failing commit is denied"
$heredoc = "git commit -F - <<'EOF'`nfix(#1335): factory loop starts agents via hidden pwsh (part of #1335)`n`nCo-Authored-By: x`nEOF"
$r = Invoke-Hook (New-CommandJson "Bash" $heredoc)
Test-Case "Bash heredoc fix(#N) ... (part of #N) is denied" ((Get-Decision $r) -eq "deny") "exit=$($r.ExitCode) out=$($r.Stdout) err=$($r.Stderr)"
$r = Invoke-Hook (New-CommandJson "PowerShell" "git commit -m 'fix(#1335): x (part of #1335)'")
Test-Case "PowerShell -m fix(#N) ... (part of #N) is denied" ((Get-Decision $r) -eq "deny") "exit=$($r.ExitCode) out=$($r.Stdout)"
$msgFile = Join-Path ([System.IO.Path]::GetTempPath()) ("part-of-msg-$PID.txt")
Set-Content -LiteralPath $msgFile -Value "closes #77`n`npart of #77" -Encoding utf8
try {
    $r = Invoke-Hook (New-CommandJson "Bash" "git commit -F `"$msgFile`"")
    Test-Case "message read from a -F file is checked" ((Get-Decision $r) -eq "deny") "exit=$($r.ExitCode) out=$($r.Stdout)"
} finally { Remove-Item -LiteralPath $msgFile -Force -ErrorAction SilentlyContinue }

Write-Case "allowed"
$r = Invoke-Hook (New-CommandJson "Bash" "git commit -m 'chore(#1335): x (part of #1335)'")
Test-Case "chore(#N) ... (part of #N) is allowed" ((Get-Decision $r) -eq "allow" -and $r.ExitCode -eq 0) "exit=$($r.ExitCode) out=$($r.Stdout)"
$r = Invoke-Hook (New-CommandJson "Bash" "gh pr comment 5 --body 'fix(#9) part of #9'")
Test-Case "a non-commit command is allowed" ((Get-Decision $r) -eq "allow" -and $r.ExitCode -eq 0) "exit=$($r.ExitCode) out=$($r.Stdout)"
$r = Invoke-Hook (New-CommandJson "Bash" "git commit -m 'fix(#12): x'")
Test-Case "a fully closing commit is allowed" ((Get-Decision $r) -eq "allow" -and $r.ExitCode -eq 0) "exit=$($r.ExitCode) out=$($r.Stdout)"

Complete-Tests
