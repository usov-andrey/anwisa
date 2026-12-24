#Requires -Version 7

# Return the repository-relative hook script paths referenced by a hook command.
# Keep this parser shared by the Claude and Codex parity checks so both treat the
# supported command wrappers and path separators the same way.
function Get-HookScriptPaths([string]$command) {
    if ([string]::IsNullOrWhiteSpace($command)) { return @() }
    $normalized = $command -replace '\\', '/'
    return @([regex]::Matches($normalized, '(?<![A-Za-z0-9_.-])scripts/hooks/[^/"''\s]+\.ps1(?=$|["''\s)])') |
        ForEach-Object { $_.Value.TrimStart('/') })
}
