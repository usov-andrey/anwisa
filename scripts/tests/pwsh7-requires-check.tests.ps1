# Self-tests for scripts/pwsh7-requires-check.ps1: the machine-checkable form of
# gate-canon.md Rule 1 ("new/migrated gates only in pwsh 7"). Fixtures are built dynamically
# under the per-PID scratch lock root (same approach as mojibake-check.tests.ps1), so the
# check under test never has to be pointed at the real repository to be exercised -
# -RepoRoot and -ManifestPath are exactly the two override parameters that let it.
#
# This file itself runs under whatever engine invoked run-tests.ps1 (5.1 or pwsh 7 - the
# migration's Do Not Change list does not touch that runner), but every case that exercises AC-1/AC-2
# launches an explicit engine of its own choosing (pwsh 7, or Windows PowerShell 5.1 for the
# negative case), independent of that.

. "$PSScriptRoot\_harness.ps1"

$checkScript = Join-Path $script:RepoRoot "scripts\pwsh7-requires-check.ps1"
$realManifest = Join-Path $script:RepoRoot "scripts\gates.json"
$script:FixtureRoot = Join-Path $script:LockRoot "pwsh7-requires-check-scratch"

function New-Fixture([string]$name) {
    $root = Join-Path $script:FixtureRoot $name
    New-Item -ItemType Directory -Force -Path $root | Out-Null
    return $root
}

function Write-FixtureFile([string]$root, [string]$relPath, [string]$content) {
    $full = Join-Path $root $relPath
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $full) | Out-Null
    [System.IO.File]::WriteAllText($full, $content, [System.Text.UTF8Encoding]::new($false))
}

function Write-FixtureManifest([string]$root, [string[]]$entries) {
    # gates.json-shaped fixture (the old flat-array back-compat branch is dropped from
    # the check under test, so its own fixtures now write the real shape too): one gates[]
    # entry per path, each carrying pwsh7:true - the property Get-Pwsh7ManifestPaths filters on.
    $gates = @($entries | ForEach-Object { [ordered]@{ path = $_; pwsh7 = $true } })
    $doc = [ordered]@{ gates = $gates }
    $json = $doc | ConvertTo-Json -Depth 5
    Write-FixtureFile $root "manifest.json" $json
}

# AC-2's own proof that pwsh 7 is actually installed and runnable on this machine, not
# assumed - resolved once, thrown on if missing rather than skipped (skill dev-process
# 1.4: missing tool = failure, not skip). Deliberately independent of $script:PsExe from
# _harness.ps1 (whatever engine happens to be running THIS test file): AC-2 needs the check
# proven under pwsh 7 SPECIFICALLY.
function Resolve-Pwsh7 {
    $cmd = Get-Command pwsh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { return $cmd.Source }
    throw "pwsh (PowerShell 7) was not found on PATH - the pwsh 7 migration cannot be verified without it (skill dev-process 1.4)."
}

$script:Pwsh7Path = Resolve-Pwsh7

# Windows PowerShell 5.1 specifically - AC-1's negative case (the marker actually blocks
# execution, not just reads as a string). Resolved but not thrown on if absent: 5.1 simply
# does not exist as a binary on macOS, which is a real platform difference, not a missing
# tool that should have been installed (macOS is pwsh-7-only already).
#
# Test-IsWindowsPlatform gates the WHOLE computation, not just the result (review finding):
# $env:SystemRoot is a Windows-only variable ($null on macOS), and evaluating
# `Join-Path $env:SystemRoot ...` before checking the platform throws under this file's own
# $ErrorActionPreference = "Stop" (_harness.ps1) - the exact class of defect
# scripts/lib/platform.ps1 exists to remove. No mac was involved in either
# review round - the reproduction was done on this Windows machine, under real pwsh 7.6.5,
# by removing Env:\SystemRoot to simulate the platform-negative condition: the old
# (unguarded) shape then threw "Cannot bind argument to parameter 'Path' because it is
# null."; the fixed (guarded) shape did not. That macOS would hit the same $null the same
# way is a straightforward inference from $env:SystemRoot's own documented behavior there,
# not something measured on real mac hardware - mac parity for this series is not yet
# verified for real, and a future agent should not read
# this comment as if it were.
$script:Ps51Path = if (Test-IsWindowsPlatform) {
    $candidate = Join-Path $env:SystemRoot "System32\WindowsPowerShell\v1.0\powershell.exe"
    if (Test-Path -LiteralPath $candidate) { $candidate } else { $null }
}
else {
    $null
}

# Runs scripts/pwsh7-requires-check.ps1 under a specific engine, via .NET-level process
# start with redirected streams - not `2>&1` inside an ErrorActionPreference=Stop script
# (the class of defect this whole migration exists to remove).
function Invoke-CheckUnder([string]$exePath, [string[]]$CheckArgs) {
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $checkScript) + $CheckArgs
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $exePath
    $psi.Arguments = ($argList | ForEach-Object {
            if ($_ -match '[\s"]') { '"' + ($_ -replace '"', '\"') + '"' } else { $_ }
        }) -join ' '
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $proc = [System.Diagnostics.Process]::Start($psi)
    $stdout = $proc.StandardOutput.ReadToEnd()
    $stderr = $proc.StandardError.ReadToEnd()
    $proc.WaitForExit()
    return [pscustomobject]@{ ExitCode = $proc.ExitCode; Output = ($stdout + $stderr) }
}

function Invoke-CheckUnderPwsh7([string]$root, [string]$manifest) {
    return Invoke-CheckUnder $script:Pwsh7Path @('-RepoRoot', $root, '-ManifestPath', $manifest)
}

# --- AC-1 positive: a file that declares the marker as its literal first line passes -------

Write-Case "AC-1: a migrated fixture file (first line '#Requires -Version 7') passes under pwsh 7"
$r1 = New-Fixture "positive"
Write-FixtureFile $r1 "gate-a.ps1" "#Requires -Version 7`nWrite-Host 'hi'`n"
Write-FixtureManifest $r1 @("gate-a.ps1")
$res1 = Invoke-CheckUnderPwsh7 $r1 (Join-Path $r1 "manifest.json")
Test-Case "exit 0 for a correctly-marked file" ($res1.ExitCode -eq 0) $res1.Output
Test-Case "reports the count of migrated gates" ($res1.Output -match '1 migrated gate') $res1.Output

# --- AC-1 negative: missing/wrong marker is caught, by name -------------------------------

Write-Case "AC-1: a fixture file with no marker is caught and named"
$r2 = New-Fixture "negative-missing-marker"
Write-FixtureFile $r2 "gate-b.ps1" "Write-Host 'no marker here'`n"
Write-FixtureManifest $r2 @("gate-b.ps1")
$res2 = Invoke-CheckUnderPwsh7 $r2 (Join-Path $r2 "manifest.json")
Test-Case "exit 1 - missing marker fails the gate" ($res2.ExitCode -eq 1) $res2.Output
Test-Case "names the offending file" ($res2.Output -match 'gate-b\.ps1') $res2.Output

Write-Case "AC-1: a fixture file with the marker NOT on the first line is caught"
$r2b = New-Fixture "negative-marker-not-first"
Write-FixtureFile $r2b "gate-c.ps1" "# a comment before it`n#Requires -Version 7`n"
Write-FixtureManifest $r2b @("gate-c.ps1")
$res2b = Invoke-CheckUnderPwsh7 $r2b (Join-Path $r2b "manifest.json")
Test-Case "exit 1 - marker not on line 1 still fails" ($res2b.ExitCode -eq 1) $res2b.Output
Test-Case "names the offending file" ($res2b.Output -match 'gate-c\.ps1') $res2b.Output

# --- manifest pointing at a missing file --------------------------------------------------

Write-Case "a manifest entry pointing at a file that does not exist is caught, not silently ignored"
$r3 = New-Fixture "missing-file"
Write-FixtureManifest $r3 @("no-such-gate.ps1")
$res3 = Invoke-CheckUnderPwsh7 $r3 (Join-Path $r3 "manifest.json")
Test-Case "exit 1 - missing target file fails the gate" ($res3.ExitCode -eq 1) $res3.Output
Test-Case "names the missing file" ($res3.Output -match 'no-such-gate\.ps1') $res3.Output

# --- degenerate inputs: caught loudly, not skipped (skill dev-process 1.4) ---------

Write-Case "an empty manifest is a failure, not a silent pass"
$r4 = New-Fixture "empty-manifest"
Write-FixtureManifest $r4 @()
$res4 = Invoke-CheckUnderPwsh7 $r4 (Join-Path $r4 "manifest.json")
Test-Case "exit 2 - empty manifest is refused" ($res4.ExitCode -eq 2) $res4.Output

Write-Case "a missing manifest file is a failure, not a silent pass"
$r5 = New-Fixture "no-manifest"
$res5 = Invoke-CheckUnderPwsh7 $r5 (Join-Path $r5 "does-not-exist.json")
Test-Case "exit 2 - missing manifest is refused" ($res5.ExitCode -eq 2) $res5.Output

# --- AC-1's mechanical proof: the marker actually blocks execution under 5.1 --------------

if ($script:Ps51Path) {
    Write-Case "AC-1 mechanical proof: a file declaring '#Requires -Version 7' refuses to run at all under Windows PowerShell 5.1"
    $res6 = Invoke-CheckUnder $script:Ps51Path @('-RepoRoot', $r1, '-ManifestPath', (Join-Path $r1 "manifest.json"))
    Test-Case "non-zero exit under 5.1 - #Requires blocks it before any check logic runs" ($res6.ExitCode -ne 0) $res6.Output
}
else {
    Write-Case "AC-1 mechanical proof (5.1-refuses-to-run) skipped: no Windows PowerShell 5.1 binary on this platform"
    Test-Case "platform is non-Windows or has no 5.1 - not a missing tool, a real platform difference" (-not (Test-IsWindowsPlatform) -or $null -eq $script:Ps51Path) "Test-IsWindowsPlatform=$(Test-IsWindowsPlatform)"
}

# --- AC-2: the REAL production manifest, run against the REAL repo, under pwsh 7 ----------
#
# This is the part of the suite that stays true every time verify.ps1 runs, not just at
# implementation time: scripts/pwsh7-requires-check.ps1 is itself listed in
# scripts/pwsh7-gates.json ("at least one new or migrated gate script"), so this
# case is a standing, re-run-every-push proof that the production check keeps declaring
# '#Requires -Version 7' and keeps passing its own rule - not a one-off manual confirmation
# that could go stale unnoticed.

Write-Case "AC-2: the production check (scripts/pwsh7-requires-check.ps1 + scripts/gates.json) passes against the real repo, under pwsh 7"
$resReal = Invoke-CheckUnder $script:Pwsh7Path @()
Test-Case "exit 0 - the real gate/manifest pair is self-consistent" ($resReal.ExitCode -eq 0) $resReal.Output
# Count read from the real manifest itself, not hardcoded: Rule 2 (gate-canon.md, "migration by
# displacement") means this list grows one gate at a time as each future gate migrates
# (scripts/ps1-bom-check.ps1 became the second entry) - a literal "1" here would go stale
# at the very next migration instead of continuing to prove the real pair stays self-consistent.
# Fold-in: the real manifest is scripts/gates.json now, not a flat
# scripts/pwsh7-gates.json - count the gates[] entries carrying pwsh7:true.
$realManifestCount = if (Test-Path -LiteralPath $realManifest) {
    $realGatesDoc = Get-Content -LiteralPath $realManifest -Raw | ConvertFrom-Json
    @($realGatesDoc.gates | Where-Object { $_.pwsh7 -eq $true }).Count
}
else { 0 }
Test-Case "the real manifest's own scripts are all named as migrated" (
    $resReal.Output -match "$realManifestCount migrated gate"
) $resReal.Output

Test-Case "the real manifest is valid, non-empty JSON with at least one pwsh7:true entry" ($realManifestCount -ge 1) "scripts/gates.json"

Complete-Tests
