#Requires -Version 7
# Secret redaction for child-process output kept on disk.
#
# The claude CLI echoes the whole OAuth token back on a failed login:
#   API Error: Header 'Authorization' has invalid value: 'Bearer <token>'
# and the token may be split across lines, so a line-based mask lets the tail through.
# Dot-sourced: . "$PSScriptRoot/secret-redact.ps1"

# Pure: $Text with every secret replaced by ***. A `Bearer` value is cut up to the closing
# quote (across line breaks); without a quote, the run of token characters and line breaks.
function Protect-SecretText {
    param([AllowNull()][AllowEmptyString()][string]$Text)
    if ([string]::IsNullOrEmpty($Text)) { return $Text }
    # The quoted branch never consumes a backslash that precedes a quote (a JSON-escaped quote
    # must survive, or the stream-json line stops parsing); an escaped \n is still consumed.
    $bearer = '(?i)Bearer\s+(?:(?:[^''"`\\]|\\[^''"`\\]){1,600}?(?=[''"`])|[A-Za-z0-9._~+/=\r\n-]+)'
    $t = [regex]::Replace($Text, $bearer, '***')
    $t = [regex]::Replace($t, 'sk-ant-[A-Za-z0-9_\-]+', '***')
    $t = [regex]::Replace($t, 'gh[pousr]_[A-Za-z0-9_]+', '***')
    return $t
}

# Rewrites one file in place (content only). Returns $true when something was redacted.
# A file another process still holds open is skipped (returns $false), never an error.
function Protect-SecretFile {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $false }
    try {
        $raw = [System.IO.File]::ReadAllText($Path)
        $clean = Protect-SecretText -Text $raw
        if ($clean -ceq $raw) { return $false }
        [System.IO.File]::WriteAllText($Path, $clean, [System.Text.UTF8Encoding]::new($false))
        return $true
    }
    catch { return $false }
}

# One-time/idempotent sweep: every file under the given directories. Returns the redacted paths.
function Protect-SecretDirectory {
    param([string[]]$Directory)
    $hit = @()
    foreach ($d in $Directory) {
        if (-not (Test-Path -LiteralPath $d -PathType Container)) { continue }
        foreach ($f in Get-ChildItem -LiteralPath $d -File -Recurse -ErrorAction SilentlyContinue) {
            if (Protect-SecretFile -Path $f.FullName) { $hit += $f.FullName }
        }
    }
    return $hit
}
