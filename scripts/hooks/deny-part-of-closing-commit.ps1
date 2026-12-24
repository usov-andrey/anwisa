#Requires -Version 7
# PreToolUse hook (Bash|PowerShell): denies a `git commit` whose message says "part of #N" and
# also carries a closing keyword for the same #N (e.g. `fix(#N): ... (part of #N)`).
# Such a commit turns linked-issue red on the PR and would close #N on merge. It happened twice
# on one issue; the prose rule did not stop it, so this is the mechanism.
# The message is read from the command text itself (-m / heredoc) and from a -F/--file path.
# Logic: scripts/lib/commit-message-guard.ps1 (pure, tested in commit-message-guard.tests.ps1).

$ErrorActionPreference = "Stop"
try { [Console]::InputEncoding = [System.Text.Encoding]::UTF8 } catch { }

try {
    . (Join-Path $PSScriptRoot "../lib/hook-decision.ps1")
    . (Join-Path $PSScriptRoot "../lib/commit-message-guard.ps1")
} catch { exit 0 }

try {
    $raw = [Console]::In.ReadToEnd()
    if ([string]::IsNullOrWhiteSpace($raw)) { Exit-Allow }
    $in = $raw | ConvertFrom-Json
    if ([string]$in.tool_name -notin @('Bash', 'PowerShell')) { Exit-Allow }
    $cmd = [string]$in.tool_input.command
    if ($cmd -notmatch '(?<![\w-])git\b[^\r\n]*\bcommit\b') { Exit-Allow }

    $text = $cmd
    foreach ($m in [regex]::Matches($cmd, '(?:-F|--file)[=\s]+(?:"([^"]+)"|''([^'']+)''|(\S+))')) {
        $path = @($m.Groups[1].Value, $m.Groups[2].Value, $m.Groups[3].Value) | Where-Object { $_ } | Select-Object -First 1
        if ($path -and $path -ne '-' -and -not [System.IO.Path]::IsPathRooted($path) -and $in.cwd) { $path = Join-Path ([string]$in.cwd) $path }
        if ($path -and $path -ne '-' -and (Test-Path -LiteralPath $path -PathType Leaf)) { $text += "`n" + (Get-Content -LiteralPath $path -Raw) }
    }

    $conflict = @(Get-PartOfClosingConflict -Text $text)
    if ($conflict.Count -gt 0) {
        $nums = ($conflict | ForEach-Object { "#$_" }) -join ', '
        Exit-Deny ("Commit message says 'part of' $nums and also uses a closing keyword (fix/close/resolve) for it - linked-issue will fail and GitHub would close the issue on merge. Use a non-closing type, e.g. 'chore(#N): ... (part of #N)'.")
    }
    Exit-Allow
}
catch { exit 0 }
