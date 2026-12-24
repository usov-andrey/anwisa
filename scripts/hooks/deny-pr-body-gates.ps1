#Requires -Version 7
# PreToolUse hook (Bash|PowerShell): in a session marked ANWISA_WORKER_SESSION denies, by command NAME
# only, every way to publish by hand: `git push`, `gh pr create|edit|merge|ready` and a `gh api` write to `pulls`.
# Sortie sets no marker; its sessions publish directly: check the body with
#   pwsh -NoProfile -File scripts/pr-body-check.ps1 -BodyFile <file>
# and then run `gh pr create` or `gh pr edit --body-file <file>`. Parsing the body out of the command text
# was open-ended (two review rounds found bypasses), so the hook reads no body: the name is enough.
# Outside a marked session nothing changes. Inconclusive input allows: CI stays the authority.

$ErrorActionPreference = "Stop"
try { [Console]::InputEncoding = [System.Text.Encoding]::UTF8 } catch { }

try {
    . (Join-Path $PSScriptRoot "../lib/hook-decision.ps1")
    . (Join-Path $PSScriptRoot "../lib/worker-session.ps1")
} catch { exit 0 }

$hint = "publish from a Sortie session (no ANWISA_WORKER_SESSION): check the body with pwsh -NoProfile -File scripts/pr-body-check.ps1 -BodyFile <file>, then run gh pr create or gh pr edit --body-file <file>."

try {
    if (-not (Test-WorkerSession)) { Exit-Allow }
    $raw = [Console]::In.ReadToEnd()
    if ([string]::IsNullOrWhiteSpace($raw)) { Exit-Allow }
    $in = $raw | ConvertFrom-Json
    if ([string]$in.tool_name -notin @('Bash', 'PowerShell')) { Exit-Allow }
    $cmd = [string]$in.tool_input.command
    # Heredoc / here-string text is data, not a command: blank it so prose naming `git push` is not one.
    # The opener line stays (`cat <<'EOF' | gh pr create ...` is a real command); only the body lines go.
    # The opener must sit outside quotes: `echo "<<'EOF'"` opens no heredoc, and
    # blanking its "body" would hide the real `git push` lines that follow.
    $src = $cmd
    $toolName = [string]$in.tool_name
    $acceptedHeredocs = [System.Collections.Generic.List[object]]::new()
    $heredocEv = [System.Text.RegularExpressions.MatchEvaluator]{
        param($m)
        if (-not (Test-OutsideQuotes $src $m.Index $toolName $acceptedHeredocs)) { return $m.Value }
        $acceptedHeredocs.Add(@($m.Index, ($m.Index + $m.Length)))
        return $m.Groups[1].Value
    }.GetNewClosure()
    $cmd = [regex]::Replace($cmd, '(?s)(<<-?[ \t]*([''"]?)(\w+)\2[^\r\n]*)\r?\n.*?\r?\n[ \t]*\3[ \t]*(?=\r?\n|$)', $heredocEv)
    $src = $cmd
    $acceptedHereStrings = [System.Collections.Generic.List[object]]::new()
    $hereStringEv = [System.Text.RegularExpressions.MatchEvaluator]{
        param($m)
        if (-not (Test-OutsideQuotes $src $m.Index $toolName $acceptedHereStrings)) { return $m.Value }
        $acceptedHereStrings.Add(@($m.Index, ($m.Index + $m.Length)))
        return ''
    }.GetNewClosure()
    $cmd = [regex]::Replace($cmd, '(?s)@(["''])[ \t]*\r?\n.*?\r?\n\1@', $hereStringEv)
    $scan = Get-ScanText $cmd

    $denied = $null
    if ($scan -match '(?<![\w-])git\b(?:\s+(?:-[Cc]\s+\S+|--?[\w-]+(?:=\S+)?))*\s+push\b') { $denied = 'git push' }
    elseif ($scan -match '(?<![\w-])gh\s+pr\s+(create|edit|merge|ready)\b') { $denied = "gh pr $($Matches[1])" }
    elseif ($scan -match '(?<![\w-])gh\b[^\r\n]*\bapi\b[^\r\n]*\bpulls\b' -and $cmd -match '(?i)(?:-X|--method)[=\s]+["'']?(?:PATCH|POST|PUT|DELETE)\b|(?:^|\s)(?:-f|-F|--field|--raw-field)[=\s]|--input\b') { $denied = 'gh api write to pulls' }
    if ($denied) { Exit-Deny "'$denied' is not allowed in a worker session: $hint" }
    Exit-Allow
}
catch { exit 0 }
