# Runs git and returns { ExitCode; Lines } without throwing on a non-zero exit.
# Shared by scripts/test-changed.ps1 and scripts/verify-incremental.ps1.
function Get-GitOutput([string[]]$GitArgs, [string]$RepoRoot) {
    $prev = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    if ($RepoRoot) { $out = & git -C $RepoRoot @GitArgs 2>&1 } else { $out = & git @GitArgs 2>&1 }
    $code = $LASTEXITCODE
    $ErrorActionPreference = $prev
    return [pscustomobject]@{ ExitCode = $code; Lines = @($out) }
}
