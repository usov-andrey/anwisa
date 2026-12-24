# Self-check for scripts/temp-copy-check.ps1 (moved from the games' kit copies).

. "$PSScriptRoot\_harness.ps1"

$script:Check = Join-Path $script:RepoRoot 'scripts/temp-copy-check.ps1'
$script:Fx = Join-Path $script:LockRoot 'temp-copy-check'
$script:Marker = 'TEMP' + ' COPY'

function New-Repo([string]$Name, [string]$Header) {
    $root = Join-Path $script:Fx $Name
    New-Item -ItemType Directory -Force -Path $root | Out-Null
    $body = "-- $Header`nreturn {}`n"
    [System.IO.File]::WriteAllText((Join-Path $root 'copied.lua'), $body, [System.Text.UTF8Encoding]::new($false))
    return $root
}
function Invoke-Check([string]$Root, [string]$Name, [string]$Today = '2026-10-12') {
    $outFile = Get-OutPath $Name
    $p = Start-Child "& '$script:Check' -Root '$Root' -Today '$Today'" $outFile
    $p.WaitForExit()
    $text = if (Test-Path $outFile) { Get-Content -LiteralPath $outFile -Raw -Encoding UTF8 } else { '' }
    return [pscustomobject]@{ ExitCode = $p.ExitCode; Output = $text }
}
$full = "$script:Marker from owner/repo@abc1234 src/x/Y.lua; expires 2026-11-01; issue #2329"

Write-Case 'a complete, unexpired header is green'
$r = Invoke-Check (New-Repo 'ok' $full) 'ok'
Test-Case 'exit 0' ($r.ExitCode -eq 0) $r.Output

Write-Case 'the expiry day itself is still green, the day after is red'
$r = Invoke-Check (New-Repo 'edge' $full) 'edge-same' '2026-11-01'
Test-Case 'on the date: exit 0' ($r.ExitCode -eq 0) $r.Output
$r = Invoke-Check (New-Repo 'edge2' $full) 'edge-after' '2026-11-02'
Test-Case 'after the date: exit 1' ($r.ExitCode -eq 1) $r.Output
Test-Case 'after the date: names file and says expired' ($r.Output -match 'copied\.lua' -and $r.Output -match 'expired') $r.Output

Write-Case 'a header missing any one field is red'
$cases = @(
    @{ n = 'no-source'; h = "$script:Marker src/x/Y.lua; expires 2026-11-01; issue #2329"; field = 'from' },
    @{ n = 'no-sha'; h = "$script:Marker from owner/repo src/x/Y.lua; expires 2026-11-01; issue #2329"; field = 'from' },
    @{ n = 'no-path'; h = "$script:Marker from owner/repo@abc1234; expires 2026-11-01; issue #2329"; field = 'path' },
    @{ n = 'no-expires'; h = "$script:Marker from owner/repo@abc1234 src/x/Y.lua; issue #2329"; field = 'expires' },
    @{ n = 'bad-date'; h = "$script:Marker from owner/repo@abc1234 src/x/Y.lua; expires 2026-13-45; issue #2329"; field = 'expires' },
    @{ n = 'no-issue'; h = "$script:Marker from owner/repo@abc1234 src/x/Y.lua; expires 2026-11-01"; field = 'issue' },
    @{ n = 'bare'; h = $script:Marker; field = 'from' }
)
foreach ($c in $cases) {
    $r = Invoke-Check (New-Repo $c.n $c.h) $c.n
    Test-Case "$($c.n): exit 1" ($r.ExitCode -eq 1) $r.Output
    Test-Case "$($c.n): names the file and the field" ($r.Output -match 'copied\.lua' -and $r.Output -match $c.field) $r.Output
}

Write-Case 'a file without a header is ignored; the marker deep in the file is not a header'
$plain = Join-Path $script:Fx 'plain'
New-Item -ItemType Directory -Force -Path $plain | Out-Null
$late = (1..30 | ForEach-Object { "-- line $_" }) -join "`n"
[System.IO.File]::WriteAllText((Join-Path $plain 'a.lua'), "return {}`n$late`n-- $script:Marker`n")
$r = Invoke-Check $plain 'plain'
Test-Case 'exit 0' ($r.ExitCode -eq 0) $r.Output

Complete-Tests
