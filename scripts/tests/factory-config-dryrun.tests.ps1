# Tests for scripts/factory-config-dryrun.ps1: the path-rule glob translation
# and a read-only run against a tiny throwaway git repository.

. "$PSScriptRoot\_harness.ps1"
. (Join-Path $script:RepoRoot "scripts\factory-config-dryrun.ps1")

Write-Case "glob translation"
$cases = @(
    @{ Glob = 'src/**';        Path = 'src/a/b.lua';   Want = $true },
    @{ Glob = 'src/**';        Path = 'other/a.lua';   Want = $false },
    @{ Glob = '**/*.md';       Path = 'README.md';     Want = $true },
    @{ Glob = '**/*.md';       Path = 'docs/x/y.md';   Want = $true },
    @{ Glob = '*.md';          Path = 'docs/y.md';     Want = $false },
    @{ Glob = 'a/?.txt';       Path = 'a/b.txt';       Want = $true },
    @{ Glob = 'a/?.txt';       Path = 'a/bc.txt';      Want = $false }
)
foreach ($c in $cases) {
    $got = [regex]::IsMatch($c.Path, (ConvertTo-DryRunGlobRegex $c.Glob))
    Test-Case "glob '$($c.Glob)' vs '$($c.Path)' = $($c.Want)" ($got -eq $c.Want) "got $got"
}

Write-Case "end-to-end on a throwaway repository, target stays unchanged"
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("dryrun-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tmp | Out-Null
try {
    & git -C $tmp init -q
    Set-Content -LiteralPath (Join-Path $tmp 'a.md') -Value 'hello'
    & git -C $tmp add -A
    & git -C $tmp -c user.email=t@example.invalid -c user.name=t commit -q -m init
    $cfg = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'contracts/fixtures/factory-config/minimal.json') -Raw | ConvertFrom-Json
    $cfg.requiredChecks = @('mojibake')
    $cfgPath = Join-Path $tmp '..\dryrun-cfg.json'
    $cfg | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $cfgPath
    $out = & (Get-Process -Id $PID).Path -NoProfile -File (Join-Path $script:RepoRoot 'scripts/factory-config-dryrun.ps1') -ConfigPath $cfgPath -TargetRoot $tmp
    Test-Case "exit 0" ($LASTEXITCODE -eq 0) "exit=$LASTEXITCODE; $($out -join ' | ')"
    Test-Case "reports mojibake pass" (($out -join "`n") -match 'mojibake\s+pass') ($out -join ' | ')
    Test-Case "target unchanged" (($out -join "`n") -match 'target tree unchanged: True') ($out -join ' | ')
    Remove-Item -LiteralPath $cfgPath -Force -ErrorAction SilentlyContinue
}
finally { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }

Complete-Tests
