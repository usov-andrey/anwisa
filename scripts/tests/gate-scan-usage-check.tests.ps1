# Self-tests for scripts/gate-scan-usage-check.ps1: the machine-checkable form of
# docs/process/gate-empty-scan.md's "Adding a scanning gate later" rule ("emit the [gate-scan]
# line"). Fixtures are built dynamically under the per-PID scratch lock root, same pattern as
# pwsh7-requires-check.tests.ps1 (the closest existing analog) - -RepoRoot and -ManifestPath are
# exactly the two override parameters that let the check under test run against a throwaway tree
# instead of the real repository.

. "$PSScriptRoot\_harness.ps1"

$checkScript = Join-Path $script:RepoRoot "scripts\gate-scan-usage-check.ps1"
$realManifest = Join-Path $script:RepoRoot "scripts\gates.json"
$script:FixtureRoot = Join-Path $script:LockRoot "gate-scan-usage-check-scratch"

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

# Wraps a flat list of gate script paths (the shape every case below still passes) into
# scripts/gates.json's unified schema: one synthetic "pester-only" gate per file,
# each flagged scanUsage:true. gate-scan-usage-check.ps1 reads back exactly those paths.
function Write-FixtureManifest([string]$root, [string[]]$entries) {
    $gates = [System.Collections.Generic.List[object]]::new()
    foreach ($e in $entries) {
        $gates.Add([pscustomobject]@{
                id        = [System.IO.Path]::GetFileNameWithoutExtension($e)
                path      = $e
                tiers     = @("pester-only")
                scanUsage = $true
            })
    }
    $doc = [pscustomobject]@{ gates = @($gates) }
    $json = $doc | ConvertTo-Json -Depth 6
    Write-FixtureFile $root "manifest.json" $json
}

function Invoke-Check([string]$root, [string]$manifest) {
    $outFile = Get-OutPath ("gate-scan-usage-check-" + [guid]::NewGuid().ToString("N").Substring(0, 8))
    $cmd = "& '$checkScript' -RepoRoot '$root' -ManifestPath '$manifest'"
    $p = Start-Child $cmd $outFile
    $p.WaitForExit()
    $text = if (Test-Path $outFile) { Get-Content -LiteralPath $outFile -Raw -Encoding UTF8 } else { "" }
    Remove-Item -LiteralPath $outFile -Force -ErrorAction SilentlyContinue
    return [pscustomobject]@{ ExitCode = $p.ExitCode; Output = $text }
}

Initialize-TestLockRoot

# --- AC-1 positive: a declared gate that calls Write-GateScanCount passes -------------------

Write-Case "AC-1: a declared gate calling Write-GateScanCount passes"
$r1 = New-Fixture "positive-write"
Write-FixtureFile $r1 "gate-a.ps1" "Write-GateScanCount -Gate 'gate-a' -Scanned 5 -What 'file(s)'`n"
Write-FixtureManifest $r1 @("gate-a.ps1")
$res1 = Invoke-Check $r1 (Join-Path $r1 "manifest.json")
Test-Case "exit 0 for a gate that calls Write-GateScanCount" ($res1.ExitCode -eq 0) $res1.Output
Test-Case "reports the count of declared gates" ($res1.Output -match '1 declared scanning gate') $res1.Output

Write-Case "AC-1 positive: a declared gate calling Assert-GateScanNonEmpty passes"
$r1b = New-Fixture "positive-assert"
Write-FixtureFile $r1b "gate-b.ps1" "Assert-GateScanNonEmpty -Gate 'gate-b' -Scanned 5 -What 'file(s)'`n"
Write-FixtureManifest $r1b @("gate-b.ps1")
$res1b = Invoke-Check $r1b (Join-Path $r1b "manifest.json")
Test-Case "exit 0 for a gate that calls Assert-GateScanNonEmpty" ($res1b.ExitCode -eq 0) $res1b.Output

# --- AC-1/AC-2 negative: a declared gate with neither call is caught, by name ---------------

Write-Case "AC-1: a declared gate calling neither function is caught and named"
$r2 = New-Fixture "negative-no-call"
Write-FixtureFile $r2 "gate-c.ps1" "Write-Host 'ok: nothing to see here'`n"
Write-FixtureManifest $r2 @("gate-c.ps1")
$res2 = Invoke-Check $r2 (Join-Path $r2 "manifest.json")
Test-Case "exit 1 - missing call fails the gate" ($res2.ExitCode -eq 1) $res2.Output
Test-Case "names the offending file" ($res2.Output -match 'gate-c\.ps1') $res2.Output

# --- AC-2's own shape: a call that USED to be there and was removed ------------------------
# (mirrors the mutation-proof entry: the same fixture content before/after a call is deleted,
# proven here as a fast, deterministic unit test rather than only via git-apply replay.)

Write-Case "AC-2 shape: removing the call from a previously-compliant gate flips it to a failure"
$r3 = New-Fixture "removed-call"
Write-FixtureFile $r3 "gate-d.ps1" "Write-GateScanCount -Gate 'gate-d' -Scanned 3 -What 'file(s)'`n"
Write-FixtureManifest $r3 @("gate-d.ps1")
$resBefore = Invoke-Check $r3 (Join-Path $r3 "manifest.json")
Test-Case "before removal: exit 0" ($resBefore.ExitCode -eq 0) $resBefore.Output
Write-FixtureFile $r3 "gate-d.ps1" "Write-Host 'the call used to be here'`n"
$resAfter = Invoke-Check $r3 (Join-Path $r3 "manifest.json")
Test-Case "after removal: exit 1" ($resAfter.ExitCode -eq 1) $resAfter.Output
Test-Case "names the file whose call disappeared" ($resAfter.Output -match 'gate-d\.ps1') $resAfter.Output

# --- a manifest entry pointing at a missing file --------------------------------------------

Write-Case "a manifest entry pointing at a file that does not exist is caught, not silently ignored"
$r4 = New-Fixture "missing-file"
Write-FixtureManifest $r4 @("no-such-gate.ps1")
$res4 = Invoke-Check $r4 (Join-Path $r4 "manifest.json")
Test-Case "exit 1 - missing target file fails the gate" ($res4.ExitCode -eq 1) $res4.Output
Test-Case "names the missing file" ($res4.Output -match 'no-such-gate\.ps1') $res4.Output

# --- degenerate inputs: caught loudly, not skipped (skill dev-process 1.4) -----------

Write-Case "an empty manifest is a failure, not a silent pass"
$r5 = New-Fixture "empty-manifest"
Write-FixtureManifest $r5 @()
$res5 = Invoke-Check $r5 (Join-Path $r5 "manifest.json")
Test-Case "exit 2 - empty manifest is refused" ($res5.ExitCode -eq 2) $res5.Output

Write-Case "a missing manifest file is a failure, not a silent pass"
$r6 = New-Fixture "no-manifest"
$res6 = Invoke-Check $r6 (Join-Path $r6 "does-not-exist.json")
Test-Case "exit 2 - missing manifest is refused" ($res6.ExitCode -eq 2) $res6.Output

# --- mixed: one compliant, one not - the compliant one does not hide the other -------------

Write-Case "two declared gates, one compliant one not: only the non-compliant one is named"
$r7 = New-Fixture "mixed"
Write-FixtureFile $r7 "good.ps1" "Assert-GateScanNonEmpty -Gate 'good' -Scanned 1 -What 'x'`n"
Write-FixtureFile $r7 "bad.ps1" "Write-Host 'no marker'`n"
Write-FixtureManifest $r7 @("good.ps1", "bad.ps1")
$res7 = Invoke-Check $r7 (Join-Path $r7 "manifest.json")
Test-Case "exit 1 - the one non-compliant gate fails the check" ($res7.ExitCode -eq 1) $res7.Output
Test-Case "names the non-compliant file" ($res7.Output -match 'bad\.ps1') $res7.Output
Test-Case "does not also name the compliant file as failing" ($res7.Output -notmatch 'good\.ps1:') $res7.Output

# --- AC-2: the REAL production manifest, run against the REAL repo -------------------------
#
# Standing, re-run-every-verify proof that the seven gates docs/process/gate-empty-scan.md
# declares (and any future addition to scripts/gate-scan-declared.json) still call
# Write-GateScanCount/Assert-GateScanNonEmpty - same reasoning as pwsh7-requires-check.tests.ps1's
# own "AC-2: the production check ... passes against the real repo" case.

Write-Case "AC-2: the production check (scripts/gate-scan-usage-check.ps1 + scripts/gates.json) passes against the real repo"
$resReal = Invoke-Check $script:RepoRoot $realManifest
Test-Case "exit 0 - the real gate/manifest pair is self-consistent" ($resReal.ExitCode -eq 0) $resReal.Output
$realDoc = if (Test-Path -LiteralPath $realManifest) { Get-Content -LiteralPath $realManifest -Raw | ConvertFrom-Json } else { $null }
$realManifestCount = if ($realDoc) { @($realDoc.gates | Where-Object { $_.scanUsage -eq $true }).Count } else { 0 }
Test-Case "the real manifest's own gates are all named as compliant" (
    $resReal.Output -match "$realManifestCount declared scanning gate"
) $resReal.Output
Test-Case "the real manifest is valid, non-empty JSON" (@($realDoc.gates).Count -ge 1) "scripts/gates.json"

Complete-Tests
