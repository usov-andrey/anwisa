# Shared PreToolUse decision helpers for scripts/hooks/*.ps1 (one copy, every hook
# dot-sources it, so the function duplication gate stays green).
#
# Claude Code's PreToolUse contract (verified against the shipped CLI, see
# scripts/hooks/deny-main-checkout-writes.ps1's header): the decision goes to stdout as
# `{ hookSpecificOutput: { hookEventName, permissionDecision, permissionDecisionReason } }`
# with exit 0. "allow" is never emitted explicitly - printing nothing and exiting 0 lets
# Claude Code's normal permission flow decide, so a hook can only ever ADD a deny, never widen
# a permission a human or another rule already narrowed.
#
# `exit` inside these functions ends the hook process itself (they are dot-sourced into a
# script run with `pwsh -File`), which is the intended behaviour: a decision is final.

function Write-Decision([string]$decision, [string]$reason) {
    $out = [ordered]@{
        hookSpecificOutput = [ordered]@{
            hookEventName            = "PreToolUse"
            permissionDecision       = $decision
            permissionDecisionReason = $reason
        }
    }
    $json = $out | ConvertTo-Json -Depth 5 -Compress
    [Console]::Out.Write($json)
}

function Exit-Deny([string]$reason) {
    Write-Decision "deny" $reason
    exit 0
}

function Exit-Allow {
    exit 0
}

# Blanks quoted string literals so words inside commit messages, grep patterns and echo/comment
# text are not misread as an attempt to RUN the thing they merely quote (deny-ci-wait.ps1's own
# original reasoning; shared by the command hooks).
function Get-ScanText([string]$cmd) {
    $t = [regex]::Replace($cmd, '"(?:[^"\\]|\\.)*"', '""')
    return [regex]::Replace($t, "'[^']*'", "''")
}

# True when character offset $index of $cmd sits outside any '...' / "..." span.
# A heredoc operator inside quotes (`echo "<<'EOF'"`) is plain text: masking "its body" would
# erase real command lines. Backslash (Bash) / backtick (PowerShell) escapes outside single
# quotes; an unterminated quote counts as quoted to the end. $skip lists [start, end) spans of
# heredocs already accepted as real: their bodies are data, so an apostrophe in prose (`don't`)
# must not flip the quote state for a later opener.
function Test-OutsideQuotes([string]$cmd, [int]$index, [string]$toolName, $skip = @()) {
    $escape = if ($toolName -eq 'PowerShell') { [char]96 } else { [char]92 }
    $quote = [char]0
    for ($i = 0; $i -lt $index -and $i -lt $cmd.Length; $i++) {
        $span = $skip | Where-Object { $i -ge $_[0] -and $i -lt $_[1] } | Select-Object -First 1
        if ($span) { $i = $span[1] - 1; continue }
        $c = $cmd[$i]
        if ($quote -eq [char]39) {
            if ($c -eq [char]39) { $quote = [char]0 }
        } elseif ($c -eq $escape) {
            $i++
        } elseif ($quote -eq [char]34) {
            if ($c -eq [char]34) { $quote = [char]0 }
        } elseif ($c -eq [char]39 -or $c -eq [char]34) {
            $quote = $c
        }
    }
    return ($quote -eq [char]0)
}
