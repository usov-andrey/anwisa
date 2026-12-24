#Requires -Version 7
# Dry run of anwisa's shared checks against a consumer checkout, driven by that consumer's
# `.anwisa/factory.json` v2. READ-ONLY: it never writes into the
# target tree (it snapshots `git status --porcelain` before and after and fails if they differ).
#
# What it reports, per check in requiredChecks:
#   - runnable checks (the table in $script:DryRunCheckTable, all take -RepoRoot): the number of
#     violations, parsed from the check's own summary line, run with an EMPTY baseline unless the
#     config's `baselines` names one - a baseline shipped inside anwisa describes anwisa's debt,
#     never the consumer's;
#   - every other required check: `not-runnable-offline` (needs a PR, the tracker or runner state).
# And for pathRules: how many tracked files each rule matches and how many match none (those run
# everything - the fallback of the format).
#
# Usage:
#   pwsh -File scripts/factory-config-dryrun.ps1 -ConfigPath <factory.json> -TargetRoot <checkout> [-OutJson <file>]
# Exit codes: 0 report produced (violations do not fail the run - it is a measurement),
#             1 config invalid or the target tree changed, 2 usage error.
[CmdletBinding()]
param(
    [string]$ConfigPath,
    [string]$TargetRoot,
    [string]$OutJson,
    [int]$CheckTimeoutSeconds = 600
)

$ErrorActionPreference = 'Stop'
# Dot-sourcing the validator re-runs its param() block in this scope and would blank our own
# parameters of the same names, so they are saved around it.
$argConfigPath = $ConfigPath
. (Join-Path $PSScriptRoot 'factory-config-check.ps1')
$ConfigPath = $argConfigPath

# id -> baseline argument name ('' = none), regexes whose first group is a violation count.
$script:DryRunCheckTable = [ordered]@{
    'mojibake'                   = @{ Baseline = '';              Counts = @('Mojibake[^:\r\n]*:\s*(\d+)') }
    'ps1-bom-check'              = @{ Baseline = '';              Counts = @('Non-ASCII inside a string literal, no BOM:\s*(\d+)') }
    'comment-language'           = @{ Baseline = '';              Counts = @('Cyrillic text in tracked files:\s*(\d+)') }
    'exec-bit-check'             = @{ Baseline = '';              Counts = @() }
    'link-check'                 = @{ Baseline = '-BaselinePath'; Counts = @('NEW dangling reference\(s\):\s*(\d+)') }
    'function-duplication-check' = @{ Baseline = '-BaselinePath'; Counts = @('NEW duplicate function\(s\):\s*(\d+)') }
    'windows-only-calls-check'   = @{ Baseline = '';              Counts = @() }
}

function ConvertTo-DryRunGlobRegex([string]$Glob) {
    $sb = [System.Text.StringBuilder]::new('^')
    $i = 0
    while ($i -lt $Glob.Length) {
        $c = $Glob[$i]
        if ($c -eq '*' -and $i + 1 -lt $Glob.Length -and $Glob[$i + 1] -eq '*') {
            if ($i + 2 -lt $Glob.Length -and $Glob[$i + 2] -eq '/') { [void]$sb.Append('(?:.*/)?'); $i += 3; continue }
            [void]$sb.Append('.*'); $i += 2; continue
        }
        if ($c -eq '*') { [void]$sb.Append('[^/]*') }
        elseif ($c -eq '?') { [void]$sb.Append('[^/]') }
        else { [void]$sb.Append([regex]::Escape([string]$c)) }
        $i++
    }
    [void]$sb.Append('$')
    return $sb.ToString()
}

# The script of a check comes from scripts/gates.json (single manifest), never from a copy here.
function Get-DryRunCheckScriptPath([string]$Id) {
    $gates = Get-Content -LiteralPath (Get-FactoryConfigDefaultPath 'gates') -Raw | ConvertFrom-Json
    $gate = @($gates.gates | Where-Object { $_.id -eq $Id }) | Select-Object -First 1
    if (-not $gate -or -not $gate.path) { throw "check '$Id' has no path in scripts/gates.json" }
    return Join-Path (Split-Path -Parent $PSScriptRoot) $gate.path
}

function Get-DryRunTreeState([string]$Root) {
    return (@(& git -C $Root status --porcelain) -join "`n")
}

function Invoke-DryRunCheck {
    param([string]$Id, [hashtable]$Entry, [string]$Root, [string]$BaselineFile, [int]$TimeoutSeconds)
    $scriptPath = Get-DryRunCheckScriptPath $Id
    $outFile = [System.IO.Path]::GetTempFileName()
    $errFile = [System.IO.Path]::GetTempFileName()
    try {
        $argList = @('-NoProfile', '-File', $scriptPath, '-RepoRoot', $Root)
        if ($Entry.Baseline) { $argList += @($Entry.Baseline, $BaselineFile) }
        $proc = Start-Process -FilePath (Get-Process -Id $PID).Path -ArgumentList $argList -NoNewWindow -PassThru `
            -RedirectStandardOutput $outFile -RedirectStandardError $errFile
        if (-not $proc.WaitForExit($TimeoutSeconds * 1000)) {
            try { $proc.Kill($true) } catch { }
            return [pscustomobject]@{ Id = $Id; Status = 'timeout'; Exit = $null; Violations = $null }
        }
        $proc.WaitForExit()
        $text = (Get-Content -LiteralPath $outFile -Raw -ErrorAction SilentlyContinue) + "`n" + (Get-Content -LiteralPath $errFile -Raw -ErrorAction SilentlyContinue)
        $count = 0
        $parsed = $false
        foreach ($rx in $Entry.Counts) {
            foreach ($m in [regex]::Matches($text, $rx)) { $count += [int]$m.Groups[1].Value; $parsed = $true }
        }
        if ($proc.ExitCode -eq 0) { return [pscustomobject]@{ Id = $Id; Status = 'pass'; Exit = 0; Violations = 0 } }
        if ($proc.ExitCode -eq 1 -and $parsed) { return [pscustomobject]@{ Id = $Id; Status = 'violations'; Exit = 1; Violations = $count } }
        if ($proc.ExitCode -eq 1) { return [pscustomobject]@{ Id = $Id; Status = 'violations-uncounted'; Exit = 1; Violations = $null } }
        return [pscustomobject]@{ Id = $Id; Status = 'error'; Exit = $proc.ExitCode; Violations = $null }
    }
    finally { Remove-Item -LiteralPath $outFile, $errFile -Force -ErrorAction SilentlyContinue }
}

if ($MyInvocation.InvocationName -ne '.') {
    if (-not $ConfigPath -or -not $TargetRoot) { Write-Host 'usage: factory-config-dryrun.ps1 -ConfigPath <factory.json> -TargetRoot <checkout> [-OutJson <file>]'; exit 2 }
    if (-not (Test-Path -LiteralPath $ConfigPath) -or -not (Test-Path -LiteralPath $TargetRoot)) { Write-Host 'config or target not found'; exit 2 }
    $TargetRoot = (Resolve-Path -LiteralPath $TargetRoot).Path
    $cfgText = Get-Content -LiteralPath $ConfigPath -Raw
    $valid = Test-FactoryConfig -Json $cfgText
    if (-not $valid.Valid) { $valid.Errors | ForEach-Object { Write-Host "error: $_" }; exit 1 }
    $cfg = $cfgText | ConvertFrom-Json

    $before = Get-DryRunTreeState $TargetRoot
    $emptyBaseline = [System.IO.Path]::GetTempFileName()
    Set-Content -LiteralPath $emptyBaseline -Value '[]'
    $rows = @()
    try {
        foreach ($id in @($cfg.requiredChecks)) {
            if (-not $script:DryRunCheckTable.Contains($id)) {
                $rows += [pscustomobject]@{ Id = $id; Status = 'not-runnable-offline'; Exit = $null; Violations = $null }
                continue
            }
            $baselineFile = $emptyBaseline
            if ($cfg.baselines -and $cfg.baselines.PSObject.Properties[$id]) { $baselineFile = Join-Path $TargetRoot $cfg.baselines.$id }
            Write-Host "running $id ..."
            $rows += Invoke-DryRunCheck -Id $id -Entry $script:DryRunCheckTable[$id] -Root $TargetRoot -BaselineFile $baselineFile -TimeoutSeconds $CheckTimeoutSeconds
        }
    }
    finally { Remove-Item -LiteralPath $emptyBaseline -Force -ErrorAction SilentlyContinue }

    $files = @(& git -C $TargetRoot ls-files)
    $ruleRows = @()
    $matchedAny = [System.Collections.Generic.HashSet[string]]::new()
    foreach ($rule in @($cfg.pathRules | Where-Object { $_ })) {
        $rxs = @($rule.paths | ForEach-Object { [regex](ConvertTo-DryRunGlobRegex $_) })
        $n = 0
        foreach ($f in $files) { if (@($rxs | Where-Object { $_.IsMatch($f) }).Count -gt 0) { $n++; [void]$matchedAny.Add($f) } }
        $ruleRows += [pscustomobject]@{ Rule = $rule.id; Files = $n }
    }
    $unmatched = @($files | Where-Object { -not $matchedAny.Contains($_) }).Count

    $after = Get-DryRunTreeState $TargetRoot
    $report = [pscustomobject]@{
        config = $ConfigPath; target = $TargetRoot; trackedFiles = $files.Count
        checks = $rows; pathRules = $ruleRows; filesMatchingNoRule = $unmatched
        targetTreeUnchanged = ($before -eq $after)
    }
    Write-Host ''
    Write-Host "== Dry run: $($cfg.targetRepo), $($files.Count) tracked files"
    $rows | Format-Table Id, Status, Violations, Exit -AutoSize | Out-String | Write-Host
    $ruleRows | Format-Table Rule, Files -AutoSize | Out-String | Write-Host
    Write-Host "files matching no rule (fallback = run everything): $unmatched"
    Write-Host "target tree unchanged: $($report.targetTreeUnchanged)"
    if ($OutJson) { $report | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $OutJson -Encoding utf8 }
    if (-not $report.targetTreeUnchanged) { Write-Host 'FAIL: the dry run changed the target tree'; exit 1 }
    exit 0
}
