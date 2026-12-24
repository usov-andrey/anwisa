# Audit the non-secret App issuance journal; missing/malformed records fail, never SKIPPED.
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$JournalPath,
    [Parameter(Mandatory = $true)][string]$Repo
)
$ErrorActionPreference = 'Stop'
try {
    $count = 0
    foreach ($line in [IO.File]::ReadAllLines($JournalPath)) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        $entry = $line | ConvertFrom-Json
        $issued = [DateTimeOffset]::Parse($entry.issued_at, [Globalization.CultureInfo]::InvariantCulture)
        $ttl = [long]$entry.expires_at - $issued.ToUnixTimeSeconds()
        $permissions = $entry.permissions
        if ($entry.repository -ine $Repo -or [long]$entry.app_id -lt 1 -or
            -not $entry.run_id -or -not $entry.agent -or $ttl -le 0 -or $ttl -gt 3600 -or
            @($permissions.PSObject.Properties).Count -ne 4 -or
            $permissions.contents -ne 'read' -or $permissions.metadata -ne 'read' -or
            $permissions.pull_requests -ne 'write' -or $permissions.checks -ne 'write') {
            throw 'invalid reviewer issuance receipt'
        }
        $count++
    }
    if ($count -eq 0) { throw 'empty reviewer issuance journal' }
    Write-Host "reviewer-token-access: $count scoped issuance receipt(s) for $Repo; TTL at most one hour"
    exit 0
}
catch {
    # Do not print malformed journal data or exceptions that might include it.
    Write-Host 'reviewer-token-access: FAILED; journal must contain scoped, attributed one-hour issuance receipts'
    exit 1
}
