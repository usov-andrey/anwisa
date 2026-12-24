# A loop worker runs no local verify. scripts/test-changed.ps1 runs
# only the tests of the changed files; scripts/verify.ps1 and scripts/verify-incremental.ps1
# refuse in a worker/reviewer session (ANWISA_WORKER_SESSION), and
# scripts/verify-evidence-check.ps1 accepts the `tests-head` stamp as local evidence.

. "$PSScriptRoot\_harness.ps1"
. (Join-Path $script:RepoRoot "scripts\lib\worker-session.ps1")
. (Join-Path $script:RepoRoot "scripts\lib\verify-head-evidence.ps1")

$script:TestChanged = Join-Path $script:RepoRoot "scripts\test-changed.ps1"
$script:Verify = Join-Path $script:RepoRoot "scripts\verify.ps1"
$script:VerifyIncremental = Join-Path $script:RepoRoot "scripts\verify-incremental.ps1"
$script:EvidenceCheck = Join-Path $script:RepoRoot "scripts\verify-evidence-check.ps1"
$script:Harness = Join-Path $script:RepoRoot "scripts\tests\_harness.ps1"

function Invoke-Script([string]$Command, [string]$Name, [hashtable]$Env = @{}) {
    $outFile = Get-OutPath $Name
    $prefix = ($Env.GetEnumerator() | ForEach-Object { "`$env:$($_.Key) = '$($_.Value)'; " }) -join ""
    $p = Start-Child ($prefix + $Command) $outFile
    $p.WaitForExit()
    return [pscustomobject]@{
        ExitCode = $p.ExitCode
        Output   = Get-Content -LiteralPath $outFile -Raw -ErrorAction SilentlyContinue
    }
}

# AC-1 / AC-2 / AC-3 ------------------------------------------------------------------------
Write-Case "AC-1: verify.ps1 with the worker-session marker refuses and names test-changed.ps1"
$r1 = Invoke-Script "& '$script:Verify'" "tc-verify-marked" @{ ANWISA_WORKER_SESSION = "1" }
Test-Case "exit code is non-zero" ($r1.ExitCode -ne 0) "exit=$($r1.ExitCode)"
Test-Case "message names test-changed.ps1" ($r1.Output -match "test-changed\.ps1") "out=[$($r1.Output)]"

Write-Case "AC-2: verify-incremental.ps1 with the marker refuses the same way"
$r2 = Invoke-Script "& '$script:VerifyIncremental'" "tc-incremental-marked" @{ ANWISA_WORKER_SESSION = "1" }
Test-Case "exit code is non-zero" ($r2.ExitCode -ne 0) "exit=$($r2.ExitCode)"
Test-Case "message names test-changed.ps1" ($r2.Output -match "test-changed\.ps1") "out=[$($r2.Output)]"

Write-Case "AC-3: without the marker verify.ps1 is not refused (it reaches its own argument check)"
$r3 = Invoke-Script "Remove-Item Env:ANWISA_WORKER_SESSION -ErrorAction SilentlyContinue; try { & '$script:Verify' -SkipLightGates -OnlyLightGates } catch { Write-Host `$_.Exception.Message }" "tc-verify-unmarked"
Test-Case "no refusal message" ($r3.Output -notmatch "verify runs in CI") "out=[$($r3.Output)]"
Test-Case "it got as far as the mutual-exclusion check" ($r3.Output -match "mutually exclusive") "out=[$($r3.Output)]"

Write-Case "AC-3: the shared guard allows an unmarked session and refuses a marked one"
$saved = $env:ANWISA_WORKER_SESSION
try {
    Remove-Item Env:ANWISA_WORKER_SESSION -ErrorAction SilentlyContinue
    Test-Case "unmarked: allowed" ((Test-VerifyAllowedHere -ScriptName "x.ps1" 6>$null) -eq $true) "expected true"
    $env:ANWISA_WORKER_SESSION = "1"
    Test-Case "marked: refused" ((Test-VerifyAllowedHere -ScriptName "x.ps1" 6>$null) -eq $false) "expected false"
}
finally {
    if ($null -eq $saved) { Remove-Item Env:ANWISA_WORKER_SESSION -ErrorAction SilentlyContinue } else { $env:ANWISA_WORKER_SESSION = $saved }
}

# AC-4 --------------------------------------------------------------------------------------
$fixture = Join-Path ([IO.Path]::GetTempPath()) ("test-changed-fixture-" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $fixture | Out-Null
try {
    $header = ". '$($script:Harness -replace "'", "''")'"
    Set-Content -LiteralPath (Join-Path $fixture "alpha-demo.tests.ps1") -Value @($header, 'Write-Case "alpha"', 'Test-Case "alpha ok" $true ""', 'Complete-Tests')
    Set-Content -LiteralPath (Join-Path $fixture "beta-demo.tests.ps1") -Value @($header, 'Write-Case "beta"', 'Test-Case "beta must fail" $false "beta-marker-detail"', 'Complete-Tests')
    Set-Content -LiteralPath (Join-Path $fixture "gamma-demo.tests.ps1") -Value @($header, 'Write-Case "gamma"', 'Test-Case "gamma ok" $true ""', 'Complete-Tests')
    Set-Content -LiteralPath (Join-Path $fixture "delta-demo.tests.ps1") -Value @($header, 'Write-Case "delta"', 'Test-Case "delta must fail" $false "delta-marker-detail"', 'Complete-Tests')
    Set-Content -LiteralPath (Join-Path $fixture "epsilon-demo.tests.ps1") -Value @($header, 'Write-Case "epsilon"', 'Test-Case "epsilon must fail" $false "epsilon-marker-detail"', 'Complete-Tests')

    function Invoke-TestChanged([string[]]$Paths, [string]$Name) {
        $list = ($Paths | ForEach-Object { "'$_'" }) -join ","
        return (Invoke-Script "& '$script:TestChanged' -ChangedPaths $list -TestsRoot '$fixture'" $Name)
    }

    Write-Case "AC-4: a changed script with a matching test runs exactly that test file"
    $a = Invoke-TestChanged @("scripts/alpha-demo.ps1") "tc-mapped"
    Test-Case "exit 0" ($a.ExitCode -eq 0) "exit=$($a.ExitCode) out=[$($a.Output)]"
    Test-Case "runs alpha-demo.tests.ps1 only" ($a.Output -match "running 1 test file\(s\): alpha-demo\.tests\.ps1") "out=[$($a.Output)]"
    Test-Case "prints the stamp with passed 1 failed 0" ($a.Output -match "(?m)^tests-head \S+ passed 1 failed 0\s*$") "out=[$($a.Output)]"
    $stampLine = @($a.Output -split "\r?\n" | Where-Object { $_ -match "^tests-head " })[0]
    Test-Case "the stamp is accepted by the evidence check lib at its own sha" ((Test-VerifyEvidenceFresh -Body $stampLine -ActualHeadSha ((Get-TestsHeadStamp -Body $stampLine).Sha)).Status -eq "fresh") "stamp=[$stampLine]"

    Write-Case "AC-4: a change with no mapped test prints no-mapped-tests and exits 0"
    $n = Invoke-TestChanged @("scripts/zzz-unrelated-thing.ps1") "tc-unmapped"
    Test-Case "exit 0" ($n.ExitCode -eq 0) "exit=$($n.ExitCode) out=[$($n.Output)]"
    Test-Case "prints no-mapped-tests stamp" ($n.Output -match "(?m)^tests-head \S+ no-mapped-tests\s*$") "out=[$($n.Output)]"

    Write-Case "AC-4: no changed path under scripts/ is also no-mapped-tests"
    $e = Invoke-Script "& '$script:TestChanged' -ChangedPaths @() -TestsRoot '$fixture'" "tc-empty"
    Test-Case "exit 0 and stamp" ($e.ExitCode -eq 0 -and $e.Output -match "no-mapped-tests") "exit=$($e.ExitCode) out=[$($e.Output)]"

    # The real repo's selection - a docs-only change selects the role-size ceiling.
    Write-Case "Learned links AC-4: a change of only docs/roles/pm.md selects context-size.tests.ps1"
    $realTests = Join-Path $script:RepoRoot "scripts\tests"
    . (Join-Path $script:RepoRoot "scripts\lib\test-selection-links.ps1")
    Test-Case "context-size is an invariant test, run for any change" (@(Get-InvariantTestNames) -contains "context-size.tests.ps1") "invariants=[$(@(Get-InvariantTestNames) -join ',')]"
    $dryTests = Join-Path ([IO.Path]::GetTempPath()) ("tc-selftests-" + [guid]::NewGuid().ToString("N"))
    New-Item -ItemType Directory -Path $dryTests | Out-Null
    try {
        Set-Content -LiteralPath (Join-Path $dryTests "context-size.tests.ps1") -Value @($header, 'Write-Case "ctx"', 'Test-Case "ctx ok" $true ""', 'Complete-Tests')
        $d = Invoke-Script "& '$script:TestChanged' -ChangedPaths 'docs/roles/pm.md' -TestsRoot '$dryTests'" "tc-docs-only"
        Test-Case "runs context-size.tests.ps1" ($d.Output -match "running 1 test file\(s\): context-size\.tests\.ps1") "out=[$($d.Output)]"

        Write-Case "Learned links AC-5: a test file missing from the layers manifest fails before any Pester run"
        $manifest = Join-Path $dryTests "layers.json"
        Set-Content -LiteralPath $manifest -Value '{"tests":[]}'
        $m = Invoke-Script "& '$script:TestChanged' -ChangedPaths 'docs/roles/pm.md' -TestsRoot '$dryTests' -ManifestPath '$manifest'" "tc-manifest"
        Test-Case "exit non-zero" ($m.ExitCode -ne 0) "exit=$($m.ExitCode) out=[$($m.Output)]"
        Test-Case "names the missing file" ($m.Output -match "context-size\.tests\.ps1") "out=[$($m.Output)]"
        Test-Case "no test ran" ($m.Output -notmatch "ctx ok|running \d+ test file") "out=[$($m.Output)]"
    }
    finally { Remove-Item -LiteralPath $dryTests -Recurse -Force -ErrorAction SilentlyContinue }

    # End to end: a worker session (the marker set) runs the REAL
    # `verify.ps1 -OnlyLightGates` through test-changed.ps1 (no -TestsRoot, so the light gates run).
    # On origin/main's verify.ps1 the guard refuses -OnlyLightGates, so both cases below fail there.
    # The red case tracks (intent-to-add) a BOM-less .ps1 with a non-ASCII string literal, which
    # scripts/ps1-bom-check.ps1 flags; it is untracked and deleted again in the finally.
    $badRel = "scripts/zz-tc-lg-fixture-" + [guid]::NewGuid().ToString("N") + ".ps1"
    $badAbs = Join-Path $script:RepoRoot $badRel
    try {
        [IO.File]::WriteAllBytes($badAbs, [Text.Encoding]::UTF8.GetBytes("`$x = '" + [char]0x0416 + "'`n"))
        & git -C $script:RepoRoot add -N -- $badRel 2>&1 | Out-Null
        Write-Case "reopened AC-5: worker session, a real non-ASCII BOM-less .ps1 makes test-changed.ps1 exit non-zero"
        $r = Invoke-Script "& '$script:TestChanged' -ChangedPaths @()" "tc-lg-red" @{ ANWISA_WORKER_SESSION = "1" }
        Test-Case "exit non-zero" ($r.ExitCode -ne 0) "exit=$($r.ExitCode) out=[$($r.Output)]"
        Test-Case "the guard did not refuse -OnlyLightGates" ($r.Output -notmatch "verify runs in CI") "out=[$($r.Output)]"
        Test-Case "the failing gate is named" ($r.Output -match "FAIL: PS1 BOM / non-ASCII") "out=[$($r.Output)]"
        Test-Case "no passing stamp" ($r.Output -notmatch "(?m)^tests-head ") "out=[$($r.Output)]"
    }
    finally {
        & git -C $script:RepoRoot rm --cached -q --ignore-unmatch -- $badRel 2>&1 | Out-Null
        Remove-Item -LiteralPath $badAbs -Force -ErrorAction SilentlyContinue
    }

    Write-Case "reopened AC-1/2/5: worker session, clean change, no mapped test: light gates run and exit 0 with the stamp"
    $g = Invoke-Script "& '$script:TestChanged' -ChangedPaths @()" "tc-lg-ok" @{ ANWISA_WORKER_SESSION = "1" }
    Test-Case "exit 0" ($g.ExitCode -eq 0) "exit=$($g.ExitCode) out=[$($g.Output)]"
    Test-Case "light gates passed, not refused" ($g.Output -match "light gates passed" -and $g.Output -notmatch "verify runs in CI") "out=[$($g.Output)]"
    Test-Case "no-mapped-tests stamp" ($g.Output -match "(?m)^tests-head \S+ no-mapped-tests\s*$") "out=[$($g.Output)]"

    Write-Case "Issue 4091: redirected output receives progress while a fixture is running"
    $release = Join-Path $fixture "release"
    $slow = Join-Path $fixture "slow-stream.tests.ps1"
    $escapedRelease = $release -replace "'", "''"
    Set-Content -LiteralPath $slow -Value @(
        $header,
        "`$deadline = [DateTime]::UtcNow.AddSeconds(40)",
        "while (-not (Test-Path -LiteralPath '$escapedRelease') -and [DateTime]::UtcNow -lt `$deadline) { Start-Sleep -Milliseconds 100 }",
        "Test-Case 'released before deadline' (Test-Path -LiteralPath '$escapedRelease') 'release timed out'",
        'Complete-Tests'
    )
    $streamOut = Get-OutPath "tc-stream"
    $stream = Start-Child "& '$script:TestChanged' -ChangedPaths 'scripts/tests/slow-stream.tests.ps1' -TestsRoot '$fixture'" $streamOut
    try {
        $deadline = [DateTime]::UtcNow.AddSeconds(20)
        $seen = $false
        while ([DateTime]::UtcNow -lt $deadline -and -not $stream.HasExited) {
            $snapshot = Get-Content -LiteralPath $streamOut -Raw -ErrorAction SilentlyContinue
            if ($snapshot -match '(?m)^== slow-stream\.tests\.ps1\s*$') { $seen = $true; break }
            Start-Sleep -Milliseconds 100
        }
        Test-Case "start line reaches redirected stdout before the run exits" ($seen -and -not $stream.HasExited) "out=[$snapshot]"
    }
    finally {
        Set-Content -LiteralPath $release -Value 'release'
        if (-not $stream.WaitForExit(30000)) { $stream.Kill(); $stream.WaitForExit() }
    }
    Test-Case "released fixture succeeds" ($stream.ExitCode -eq 0) "exit=$($stream.ExitCode)"
    $streamOutput = Get-Content -LiteralPath $streamOut -Raw
    Test-Case "finish timing is visible" ($streamOutput -match '\[timing\].*slow-stream\.tests\.ps1') "out=[$streamOutput]"

    Write-Case "AC-4: a failing mapped test exits non-zero and shows the failure"
    $f = Invoke-TestChanged @("scripts/tests/beta-demo.tests.ps1") "tc-failing"
    Test-Case "exit non-zero" ($f.ExitCode -ne 0) "exit=$($f.ExitCode) out=[$($f.Output)]"
    Test-Case "red summary names the file and exits 1" ($f.ExitCode -eq 1 -and $f.Output -match '(?m)^test-changed: FAILED 1: beta-demo\.tests\.ps1\s*$') "out=[$($f.Output)]"
    Test-Case "failure detail appears once" (([regex]::Matches($f.Output, "beta-marker-detail")).Count -eq 1) "out=[$($f.Output)]"
    Test-Case "failure detail is shown" ($f.Output -match "beta-marker-detail") "out=[$($f.Output)]"
    Test-Case "stamp reports failed 1" ($f.Output -match "(?m)^tests-head \S+ passed 0 failed 1\s*$") "out=[$($f.Output)]"
    Test-Case "the unrelated gamma test did not run" ($f.Output -notmatch "gamma ok") "out=[$($f.Output)]"

    Write-Case "Issue 3840: the real runner's English summary reports every failed file"
    $multi = Invoke-TestChanged @("scripts/alpha-demo.ps1", "scripts/beta-demo.ps1", "scripts/delta-demo.ps1", "scripts/epsilon-demo.ps1") "tc-three-failing"
    Test-Case "wrapper exits 1" ($multi.ExitCode -eq 1) "exit=$($multi.ExitCode) out=[$($multi.Output)]"
    Test-Case "real runner emitted the English summary" ($multi.Output -match '(?m)^INFRA TESTS FAILED:\s*$') "out=[$($multi.Output)]"
    Test-Case "wrapper names all three failed files" ($multi.Output -match '(?m)^test-changed: FAILED 3: beta-demo\.tests\.ps1, delta-demo\.tests\.ps1, epsilon-demo\.tests\.ps1\s*$') "out=[$($multi.Output)]"
    Test-Case "stamp counts one passed and three failed files" ($multi.Output -match '(?m)^tests-head \S+ passed 1 failed 3\s*$') "out=[$($multi.Output)]"
    Test-Case "no synthetic runner failure" ($multi.Output -notmatch 'test-changed: FAILED 1: run-tests\.ps1 exit') "out=[$($multi.Output)]"
}
finally {
    Remove-Item -LiteralPath $fixture -Recurse -Force -ErrorAction SilentlyContinue
}

# AC-5 --------------------------------------------------------------------------------------
Write-Case "AC-5: verify-evidence-check.ps1 accepts a PR body carrying the tests-head stamp"
function Invoke-Evidence([string]$HeadSha, [string]$Body, [string]$Name) {
    return (Invoke-Script "& '$script:EvidenceCheck' -PRNumber 999 -HeadSha '$HeadSha' -Body '$($Body -replace "'", "''")'" $Name)
}
$ok = Invoke-Evidence "abc123" "tests-head abc123 passed 3 failed 0" "tc-ev-ok"
Test-Case "passed stamp at the head: exit 0" ($ok.ExitCode -eq 0) "exit=$($ok.ExitCode) out=[$($ok.Output)]"
$none = Invoke-Evidence "abc123" "tests-head abc123 no-mapped-tests" "tc-ev-none"
Test-Case "no-mapped-tests stamp at the head: exit 0" ($none.ExitCode -eq 0) "exit=$($none.ExitCode) out=[$($none.Output)]"
$stale = Invoke-Evidence "new999" "tests-head abc123 passed 3 failed 0" "tc-ev-stale"
Test-Case "stamp of another sha: exit 2 (stale)" ($stale.ExitCode -eq 2) "exit=$($stale.ExitCode) out=[$($stale.Output)]"
$bad = Invoke-Evidence "abc123" "tests-head abc123 passed 2 failed 1" "tc-ev-failed"
Test-Case "stamp with failures: exit 5" ($bad.ExitCode -eq 5) "exit=$($bad.ExitCode) out=[$($bad.Output)]"
$miss = Invoke-Evidence "abc123" "no evidence" "tc-ev-missing"
Test-Case "no stamp at all: still exit 1" ($miss.ExitCode -eq 1) "exit=$($miss.ExitCode) out=[$($miss.Output)]"

Complete-Tests
