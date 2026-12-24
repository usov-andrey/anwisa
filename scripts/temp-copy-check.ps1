# A temporary copy is the one allowed exception to "no copies" (ADR-011 section 1). The header is a comment line near the top of the file:
#
#   <marker> from <repo>@<sha> <path>; expires <YYYY-MM-DD>; issue #N
#
# where <marker> is the two words TEMP and COPY in capitals. Red when any field is missing or when
# the expiry date is in the past (the date itself is still green).
#
# Moved up from the game repos' kit copies (a root kit, vendor/kit/tools in golden),
# ADR-012; a game runs it from anwisa@pin against its own root.
#
#   pwsh scripts/temp-copy-check.ps1 [-Root <repo root>] [-Today 2026-10-12]    # exit 0 / 1
[CmdletBinding()]
param(
    [string]$Root = (Get-Location).Path,
    [string]$Today = ''
)
$ErrorActionPreference = 'Stop'

$marker = 'TEMP' + ' COPY'
$todayDate = if ($Today) { [DateTime]::ParseExact($Today, 'yyyy-MM-dd', [cultureinfo]::InvariantCulture) } else { [DateTime]::UtcNow.Date }
$headerLines = 20
$skipDirs = @('.git', '.claude', 'node_modules', 'build', 'docs/evidence')
$markerLine = '^\s*(?:--|//|#|\*|/\*|<!--)*\s*' + [regex]::Escape($marker) + '\b'

$rootFull = (Resolve-Path -LiteralPath $Root).Path.TrimEnd('/', '\')
$files = @()
if (Test-Path -LiteralPath (Join-Path $rootFull '.git')) {
    $files = @(& git -C $rootFull ls-files --cached --others --exclude-standard)
}
if ($files.Count -eq 0) {
    $files = @(Get-ChildItem -LiteralPath $rootFull -Recurse -File -Force | ForEach-Object { $_.FullName.Substring($rootFull.Length + 1) -replace '\\', '/' })
}

$problems = [System.Collections.Generic.List[string]]::new()
$found = 0
foreach ($rel in $files) {
    if ($skipDirs | Where-Object { $rel -eq $_ -or $rel.StartsWith("$_/") }) { continue }
    $full = Join-Path $rootFull $rel
    if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { continue }
    $info = Get-Item -LiteralPath $full -ErrorAction SilentlyContinue
    if (-not $info -or $info.Length -gt 2MB) { continue }
    $lines = [System.Collections.Generic.List[string]]::new()
    try {
        $reader = [System.IO.StreamReader]::new($full)
        try { while ($lines.Count -lt $headerLines -and -not $reader.EndOfStream) { $lines.Add($reader.ReadLine()) } }
        finally { $reader.Dispose() }
    }
    catch { continue }
    $line = $lines | Where-Object { $_ -match $markerLine } | Select-Object -First 1
    if (-not $line) { continue }
    $found++

    $missing = @()
    if ($line -notmatch 'from\s+[^\s@;]+@[0-9A-Za-z]+') { $missing += 'from <repo>@<sha>' }
    elseif ($line -notmatch 'from\s+[^\s@;]+@[0-9A-Za-z]+\s+[^;\s][^;]*;') { $missing += '<path>' }
    $date = $null
    if ($line -match 'expires\s+(\d{4}-\d{2}-\d{2})') {
        try { $date = [DateTime]::ParseExact($Matches[1], 'yyyy-MM-dd', [cultureinfo]::InvariantCulture) }
        catch { $missing += 'expires <YYYY-MM-DD> (not a real date)' }
    }
    else { $missing += 'expires <YYYY-MM-DD>' }
    if ($line -notmatch 'issue\s+#\d+') { $missing += 'issue #N' }

    if ($missing.Count -gt 0) {
        $problems.Add("${rel}: header is missing $($missing -join ', ')")
    }
    elseif ($date -lt $todayDate) {
        $problems.Add("${rel}: temporary copy expired on $($date.ToString('yyyy-MM-dd', [cultureinfo]::InvariantCulture)) - replace it with the anwisa@pin source or renew by owner decision")
    }
}

if ($problems.Count -gt 0) {
    Write-Host "temp-copy-check RED ($($problems.Count)):"
    $problems | ForEach-Object { Write-Host "  $_" }
    exit 1
}
Write-Host "temp-copy-check OK: $found temporary copies, none expired or incomplete"
exit 0
