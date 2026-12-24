# Regression for scripts/lib/canon-probe-sweep.ps1: sweeps an orphaned
# `canon-probe-*` detached git worktree - the shape scripts/tests/canon-gates.tests.ps1's runtime
# probe `It` ("the gate is caught red-handed at runtime") creates and normally cleans up itself in
# its own `finally` block, which a force-kill of the HOSTING process (Stop-Process on the outer
# pwsh/Pester run, not the nested probe) skips entirely.
#
# Every case below runs against a throwaway, non-bare fixture repo AND a private sandbox
# "%TEMP%" directory (-TempPath), never the real, shared %TEMP% or this repository's own worktree
# list - the old worktree-prune tests established this same isolation for the identical
# reason: a regression in the sweep's own matching logic must never
# be able to reach a real sibling's in-progress worktree.
#
# Platform split (found on the self-hosted Linux CI runner): Cases 7 and
# 8b below lock a tracked file with `FileShare::None` to make `git worktree remove --force` fail
# for real. That only blocks removal on Windows (NTFS share-mode locking); POSIX `unlink()`
# removes a directory entry unconditionally regardless of any open file descriptor elsewhere, so
# on Linux the same lock never blocks anything and the removal succeeds instead. Both cases split
# on `Test-IsWindowsPlatform` (scripts/lib/platform.ps1, already sourced via _harness.ps1) and
# assert the honest, platform-correct outcome on each side - same pattern
# scripts/tests/redirect-temp-cleanup.tests.ps1 uses for the identical hazard.
. "$PSScriptRoot\_harness.ps1"
. (Join-Path (Split-Path $PSScriptRoot -Parent) "lib\canon-probe-sweep.ps1")

$script:FixtureRoot = Join-Path $script:LockRoot "canon-probe-sweep-fixture"
New-Item -ItemType Directory -Force -Path $script:FixtureRoot | Out-Null

function New-FixtureRepo {
    $path = Join-Path $script:FixtureRoot "repo-$([guid]::NewGuid().ToString('N'))"
    New-Item -ItemType Directory -Force -Path $path | Out-Null
    Push-Location $path
    try {
        & git init --quiet
        & git config user.email "fixture@example.com"
        & git config user.name "fixture"
        "base" | Set-Content -LiteralPath (Join-Path $path "base.txt") -Encoding UTF8
        & git add -A
        & git commit --quiet -m "base commit"
        & git branch --quiet -M main
    }
    finally { Pop-Location }
    return $path
}

function New-FixtureSandboxTemp {
    $path = Join-Path $script:FixtureRoot "temp-$([guid]::NewGuid().ToString('N'))"
    New-Item -ItemType Directory -Force -Path $path | Out-Null
    return (Resolve-Path -LiteralPath $path).Path
}

# Adds a DETACHED worktree directly under $sandboxTemp, named exactly the way the B4 `It` names
# one (canon-gates.tests.ps1:643: `"canon-probe-" + [guid]::NewGuid().ToString('N').Substring(0,
# 12)`), unless -Name overrides it for a negative case. Optionally backdates the directory's own
# CreationTime (the only signal the sweep has for "how long has this looked orphaned") and drops
# the two log files the B4 `It` writes next to it.
function Add-CanonProbeWorktree(
    [string]$repoPath,
    [string]$sandboxTemp,
    [string]$Name,
    [int]$AgeSeconds = 0,
    [switch]$WithLogs,
    [switch]$Branch
) {
    if (-not $Name) { $Name = "canon-probe-" + [guid]::NewGuid().ToString('N').Substring(0, 12) }
    $wtPath = Join-Path $sandboxTemp $Name
    Push-Location $repoPath
    try {
        if ($Branch) {
            & git worktree add --quiet $wtPath -b "wt-branch-$([guid]::NewGuid().ToString('N').Substring(0,8))"
        }
        else {
            $head = (& git rev-parse HEAD).Trim()
            & git worktree add --quiet --detach $wtPath $head
        }
        if ($LASTEXITCODE -ne 0) { throw "git worktree add failed for '$Name'" }
    }
    finally { Pop-Location }

    if ($AgeSeconds -gt 0) {
        $backdated = (Get-Date).ToUniversalTime().AddSeconds(-$AgeSeconds)
        (Get-Item -LiteralPath $wtPath).CreationTimeUtc = $backdated
    }

    if ($WithLogs) {
        Set-Content -LiteralPath "$wtPath.out.log" -Value "stdout" -Encoding UTF8
        Set-Content -LiteralPath "$wtPath.err.log" -Value "stderr" -Encoding UTF8
    }

    return (Resolve-Path -LiteralPath $wtPath).Path
}

function Test-WorktreeStillListed([string]$repoPath, [string]$wtPath) {
    Push-Location $repoPath
    try { $lines = & git worktree list --porcelain 2>&1 } finally { Pop-Location }
    return [bool](($lines -join "`n") -match [regex]::Escape($wtPath))
}

# git (and this sweep's own diagnostics, which echo git's own path text) always print worktree
# paths with forward slashes on Windows too. $wtPath as returned by Add-CanonProbeWorktree comes
# from Resolve-Path, which is backslash-style - normalize both sides before matching one against
# the other's output text, or a real match reads as a false "path not named" failure.
function ConvertTo-ForwardSlashPath([string]$path) {
    return ($path -replace '\\', '/')
}

# N1 (review round 1): the entry point (scripts/canon-probe-sweep.ps1) has its own logic B1's
# actual bug lived in - it captures Invoke-CanonProbeSweep's return value with `$result = ...`,
# exactly the assignment that turned a polluted Write-Output stream into the wrong return shape.
# Run it as a CHILD process: the real script ends with `exit 0`/`exit 1`, so calling it
# in-process via `&` would tear down this whole test file's own PowerShell session on its first
# `exit`, not just return a value.
$script:EntryScript = Join-Path (Split-Path $PSScriptRoot -Parent) "canon-probe-sweep.ps1"
$script:EntryCallIndex = 0
function Invoke-CanonProbeSweepEntry([string]$repoPath, [string]$tempPath, [int]$maxAgeSeconds = 300) {
    $script:EntryCallIndex++
    $outFile = Get-OutPath "canon-probe-sweep-entry-$script:EntryCallIndex"
    $cmd = "& '$script:EntryScript' -RepoRoot '$repoPath' -TempPath '$tempPath' -MaxAgeSeconds $maxAgeSeconds"
    $p = Start-Child $cmd $outFile
    $wait = Wait-ChildBounded $p 60 1
    $output = if (Test-Path $outFile) { Get-Content -LiteralPath $outFile -Raw } else { "" }
    Remove-Item -LiteralPath $outFile -ErrorAction SilentlyContinue
    if ($wait.TimedOut) { throw "canon-probe-sweep.ps1 entry point did not exit within the test's own bound" }
    return [pscustomobject]@{ ExitCode = $p.ExitCode; Output = $output }
}

try {
    # ---------------------------------------------------------------------------------------
    # Case 1: an orphaned canon-probe-* worktree, older than the bound, WITH its two log files -
    # the exact reproduction of the orphan (force-kill the hosting process, `finally` never
    # runs). Proves the sweep removes the worktree, its git registration,
    # and both log files.
    # ---------------------------------------------------------------------------------------
    Write-Case "an orphaned canon-probe-* worktree older than the bound is swept, logs included"

    $repo1 = New-FixtureRepo
    $temp1 = New-FixtureSandboxTemp
    $wt1 = Add-CanonProbeWorktree -repoPath $repo1 -sandboxTemp $temp1 -AgeSeconds 600 -WithLogs

    $result1 = Invoke-CanonProbeSweep -RepoRoot $repo1 -TempPath $temp1 -MaxAgeSeconds 300

    Test-Case "the worktree directory is removed" (-not (Test-Path -LiteralPath $wt1)) "worktree dir still present: $wt1"
    Test-Case "git no longer lists the worktree" (-not (Test-WorktreeStillListed $repo1 $wt1)) "git worktree list still shows $wt1"
    Test-Case "both log files are removed" ((-not (Test-Path -LiteralPath "$wt1.out.log")) -and (-not (Test-Path -LiteralPath "$wt1.err.log"))) "log files survived the sweep"
    Test-Case "the sweep counts this as a swept worktree" ($result1.SweptWorktrees -eq 1) "SweptWorktrees=$($result1.SweptWorktrees)"
    Test-Case "the sweep counts both swept logs" ($result1.SweptLogs -eq 2) "SweptLogs=$($result1.SweptLogs)"
    Test-Case "the sweep reports no errors" ($result1.Errors.Count -eq 0) "Errors=$($result1.Errors -join '; ')"

    # ---------------------------------------------------------------------------------------
    # Case 2 (control): a canon-probe-* worktree YOUNGER than the bound must survive - this is
    # the direct proof the sweep cannot delete a genuinely in-flight B4 probe out from under
    # itself (the nested verify.ps1 has its own 180s ceiling; a worktree created seconds ago is
    # exactly what a live probe looks like).
    # ---------------------------------------------------------------------------------------
    Write-Case "control: a canon-probe-* worktree younger than the bound is left alone"

    $repo2 = New-FixtureRepo
    $temp2 = New-FixtureSandboxTemp
    $wt2 = Add-CanonProbeWorktree -repoPath $repo2 -sandboxTemp $temp2 -AgeSeconds 0 -WithLogs

    $result2 = Invoke-CanonProbeSweep -RepoRoot $repo2 -TempPath $temp2 -MaxAgeSeconds 300

    Test-Case "the young worktree survives" (Test-Path -LiteralPath $wt2) "worktree was removed even though it is within the age bound"
    Test-Case "its log files survive too" ((Test-Path -LiteralPath "$wt2.out.log") -and (Test-Path -LiteralPath "$wt2.err.log")) "log files were removed for a young worktree"
    Test-Case "the sweep counts it as skipped-young, not swept" (($result2.SkippedYoung -eq 1) -and ($result2.SweptWorktrees -eq 0)) "SkippedYoung=$($result2.SkippedYoung) SweptWorktrees=$($result2.SweptWorktrees)"

    # ---------------------------------------------------------------------------------------
    # Case 3 (control, the actual F1/F2 hazard this file exists to rule out): an OLD, DETACHED
    # worktree under the SAME sandbox temp directory, but whose name does NOT match the exact
    # canon-probe-<12-hex> shape - a live reviewer's or worker's own detached worktree parked
    # under a temp-like path must never be swept just because it happens to be old and detached.
    # This is the old worktree pruner's "clean and unclaimed is not evidence of abandoned" lesson,
    # applied here from the opposite direction (this sweep is narrower than "any detached
    # worktree", not wider).
    # ---------------------------------------------------------------------------------------
    Write-Case "control: an old detached worktree with a DIFFERENT name is never touched"

    $repo3 = New-FixtureRepo
    $temp3 = New-FixtureSandboxTemp
    $wt3 = Add-CanonProbeWorktree -repoPath $repo3 -sandboxTemp $temp3 -Name "some-other-detached-worktree" -AgeSeconds 600 -WithLogs

    $result3 = Invoke-CanonProbeSweep -RepoRoot $repo3 -TempPath $temp3 -MaxAgeSeconds 300

    Test-Case "the differently-named worktree survives" (Test-Path -LiteralPath $wt3) "a non-matching detached worktree was removed"
    Test-Case "the sweep touches nothing for it" ($result3.SweptWorktrees -eq 0) "SweptWorktrees=$($result3.SweptWorktrees), expected 0"

    # ---------------------------------------------------------------------------------------
    # Case 4 (control): a canon-probe-* NAMED worktree that carries an actual BRANCH (not
    # detached) - a shape the real B4 probe never produces (it always uses `--detach`), but the
    # matcher must reject it on name alone rather than assume detachment. Proves the sweep checks
    # detachment, not just the name pattern.
    # ---------------------------------------------------------------------------------------
    Write-Case "control: a canon-probe-*-named worktree that carries a branch is never touched"

    $repo4 = New-FixtureRepo
    $temp4 = New-FixtureSandboxTemp
    $wt4 = Add-CanonProbeWorktree -repoPath $repo4 -sandboxTemp $temp4 -AgeSeconds 600 -Branch

    $result4 = Invoke-CanonProbeSweep -RepoRoot $repo4 -TempPath $temp4 -MaxAgeSeconds 300

    Test-Case "the branch-carrying worktree survives" (Test-Path -LiteralPath $wt4) "a branch-carrying worktree was removed by a sweep meant only for detached probes"
    Test-Case "the sweep touches nothing for it" ($result4.SweptWorktrees -eq 0) "SweptWorktrees=$($result4.SweptWorktrees), expected 0"

    # ---------------------------------------------------------------------------------------
    # Case 5: two old canon-probe-* worktrees in the same sweep, one WITHOUT its log files (they
    # were already cleaned up some other way, or never written because the nested run never got
    # that far) - proves the sweep does not require the logs to exist, and does not error out on
    # one record because a sibling's logs are missing.
    # ---------------------------------------------------------------------------------------
    Write-Case "a worktree with no log files is still swept, and does not block a sibling"

    $repo5 = New-FixtureRepo
    $temp5 = New-FixtureSandboxTemp
    $wt5a = Add-CanonProbeWorktree -repoPath $repo5 -sandboxTemp $temp5 -AgeSeconds 600
    $wt5b = Add-CanonProbeWorktree -repoPath $repo5 -sandboxTemp $temp5 -AgeSeconds 600 -WithLogs

    $result5 = Invoke-CanonProbeSweep -RepoRoot $repo5 -TempPath $temp5 -MaxAgeSeconds 300

    Test-Case "the log-less worktree is removed" (-not (Test-Path -LiteralPath $wt5a)) "worktree dir still present: $wt5a"
    Test-Case "the worktree with logs is removed, logs included" ((-not (Test-Path -LiteralPath $wt5b)) -and (-not (Test-Path -LiteralPath "$wt5b.out.log")) -and (-not (Test-Path -LiteralPath "$wt5b.err.log"))) "second worktree or its logs survived"
    Test-Case "both count as swept" ($result5.SweptWorktrees -eq 2) "SweptWorktrees=$($result5.SweptWorktrees), expected 2"
    Test-Case "no errors from the missing-logs record" ($result5.Errors.Count -eq 0) "Errors=$($result5.Errors -join '; ')"

    # ---------------------------------------------------------------------------------------
    # Case 6 (finding B1 - direct proof of the fix): Invoke-CanonProbeSweep
    # must return EXACTLY ONE [pscustomobject], never an array. The bug this proves against: every
    # Write-Output call INSIDE the function used to become part of its own return value once a
    # caller captured it with `$result = ...` - `$result.SweptWorktrees` still resolved by
    # accident, through PowerShell's array member-enumeration fallback, which is exactly why the
    # bug went unnoticed until measured directly, as this case now does on every run.
    # ---------------------------------------------------------------------------------------
    Write-Case "the sweep's return value is a single object, never an array"

    $repo6 = New-FixtureRepo
    $temp6 = New-FixtureSandboxTemp
    Add-CanonProbeWorktree -repoPath $repo6 -sandboxTemp $temp6 -AgeSeconds 600 -WithLogs | Out-Null

    $result6 = Invoke-CanonProbeSweep -RepoRoot $repo6 -TempPath $temp6 -MaxAgeSeconds 300

    Test-Case "the return value is a PSCustomObject" ($result6 -is [System.Management.Automation.PSCustomObject]) "got type $($result6.GetType().FullName)"
    Test-Case "the return value is NOT an array" (-not ($result6 -is [array])) "return value was an array - Write-Output inside the function is leaking into its own return value again (B1)"
    Test-Case "SweptWorktrees is a real, single integer" (($result6.SweptWorktrees -is [int]) -and ($result6.SweptWorktrees -eq 1)) "SweptWorktrees=$($result6.SweptWorktrees) (type $($result6.SweptWorktrees.GetType().FullName))"

    # ---------------------------------------------------------------------------------------
    # Case 7 (finding B1's own blocking consequence - direct reproduction):
    # an old canon-probe-* worktree whose `git worktree remove --force` is made to fail for real,
    # by holding an exclusive handle on a tracked file inside it - the same shape the reviewer's
    # own reproduction used, standing in for the orphan's third artifact (an orphaned nested
    # verify.ps1 still holding file handles open inside the worktree it was launched in). Proves
    # the failure reason survives into $result.Errors with real text, not just a count, and that
    # the worktree is left alone (never partially removed) when this happens.
    #
    # Platform split (found on CI - the self-hosted Linux runner reddened 6 of 32 checks here and
    # in Case 8b below, an immediate successful removal where a blocked one was expected): `FileShare::None` only makes `git worktree remove`/`Remove-Item` FAIL on
    # Windows, where NTFS enforces share-mode locking at the handle level. POSIX `unlink()`
    # removes a directory entry unconditionally, regardless of any open file descriptor elsewhere
    # (the inode's storage is reclaimed once every descriptor closes, but the NAME is gone
    # immediately - exactly what `git worktree remove` and `Test-Path` both observe) - there is no
    # OS-level way for an unprivileged process to make a file genuinely undeletable by another
    # process the way NTFS does. So on Linux this job's own exclusive lock never blocks the
    # removal at all: `git worktree remove --force` succeeds on its first attempt, correctly, with
    # zero errors. Same reasoning and pattern as scripts/tests/redirect-temp-cleanup.tests.ps1: assert the honest, platform-correct outcome
    # on each side (skill dev-process 1.4 - an assertion that always passes regardless of the code
    # under test is the same class of gap as one that never runs), not a skip on non-Windows.
    # ---------------------------------------------------------------------------------------
    Write-Case "a git worktree remove failure surfaces a real error, not just a count"

    $repo7 = New-FixtureRepo
    $temp7 = New-FixtureSandboxTemp
    $wt7 = Add-CanonProbeWorktree -repoPath $repo7 -sandboxTemp $temp7 -AgeSeconds 600 -WithLogs
    $lockedFile7 = Join-Path $wt7 "base.txt"
    $handle7 = [System.IO.File]::Open($lockedFile7, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::None)
    try {
        $result7 = Invoke-CanonProbeSweep -RepoRoot $repo7 -TempPath $temp7 -MaxAgeSeconds 300

        if (Test-IsWindowsPlatform) {
            Test-Case "the worktree survives the failed removal" (Test-Path -LiteralPath $wt7) "worktree dir gone even though its own removal failed: $wt7"
            Test-Case "the sweep reports exactly one error" ($result7.Errors.Count -eq 1) "Errors.Count=$($result7.Errors.Count)"
            Test-Case "the error names the worktree's own path" (($result7.Errors.Count -gt 0) -and ($result7.Errors[0] -match [regex]::Escape((ConvertTo-ForwardSlashPath $wt7)))) "error text did not name the path: $($result7.Errors -join '; ')"
            Test-Case "nothing is counted as swept" ($result7.SweptWorktrees -eq 0) "SweptWorktrees=$($result7.SweptWorktrees), expected 0"
        }
        else {
            # POSIX unlink is unconditional (see header comment above) - the exclusive handle
            # never blocks `git worktree remove --force`, so the removal is expected to succeed,
            # not fail. Still real coverage of the same code path (git worktree remove is invoked
            # with a live, held-open file inside the tree), just not the "give up cleanly" branch
            # this case was written to exercise on Windows.
            Test-Case "the worktree is actually removed - POSIX unlink does not block on another process's open handle" (-not (Test-Path -LiteralPath $wt7)) "worktree dir still present: $wt7"
            Test-Case "the sweep reports no errors" ($result7.Errors.Count -eq 0) "Errors.Count=$($result7.Errors.Count), Errors=$($result7.Errors -join '; ')"
            Test-Case "the worktree counts as swept" ($result7.SweptWorktrees -eq 1) "SweptWorktrees=$($result7.SweptWorktrees), expected 1"
        }
    }
    finally {
        $handle7.Dispose()
    }
    # Cleanup: now that the handle is released, remove the worktree the normal way (a no-op, with
    # its error suppressed, if the sweep itself already removed it above) so nothing lingers as a
    # real orphan for the rest of this file's own fixture root.
    & git -C $repo7 worktree remove --force $wt7 2>$null | Out-Null

    # ---------------------------------------------------------------------------------------
    # Case 8 (N1): the ENTRY POINT itself (scripts/canon-probe-sweep.ps1), run as a real child
    # process - exactly where B1 actually manifested (`$result = Invoke-CanonProbeSweep ...` lives
    # in this script, not in the library's own tests). Reproduces the SAME locked-file failure as
    # Case 7, through the entry point this time, and checks the entry point's own stdout - not the
    # library's return value - actually names the failure, matching the reviewer's own
    # reproduction (`[canon-probe-sweep] swept-worktrees=0 ... errors=1` with no further text was
    # the blocking finding).
    # ---------------------------------------------------------------------------------------
    Write-Case "the entry point itself sweeps a real orphan and exits 0"

    $repo8 = New-FixtureRepo
    $temp8 = New-FixtureSandboxTemp
    $wt8 = Add-CanonProbeWorktree -repoPath $repo8 -sandboxTemp $temp8 -AgeSeconds 600 -WithLogs

    $entryResult8 = Invoke-CanonProbeSweepEntry $repo8 $temp8 300

    Test-Case "the entry point exits 0 for a clean sweep" ($entryResult8.ExitCode -eq 0) "ExitCode=$($entryResult8.ExitCode) Output=$($entryResult8.Output)"
    Test-Case "the entry point's own summary line reports one swept worktree" ($entryResult8.Output -match 'swept-worktrees=1') "Output: $($entryResult8.Output)"
    Test-Case "the worktree is actually gone" (-not (Test-Path -LiteralPath $wt8)) "worktree dir still present: $wt8"

    Write-Case "the entry point's own stdout names a real removal failure, not just a count"

    $repo8b = New-FixtureRepo
    $temp8b = New-FixtureSandboxTemp
    $wt8b = Add-CanonProbeWorktree -repoPath $repo8b -sandboxTemp $temp8b -AgeSeconds 600 -WithLogs
    $lockedFile8b = Join-Path $wt8b "base.txt"
    $handle8b = [System.IO.File]::Open($lockedFile8b, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::None)
    try {
        $entryResult8b = Invoke-CanonProbeSweepEntry $repo8b $temp8b 300

        if (Test-IsWindowsPlatform) {
            Test-Case "the entry point exits non-zero when a removal fails" ($entryResult8b.ExitCode -ne 0) "ExitCode=$($entryResult8b.ExitCode)"
            Test-Case "the entry point's own stdout names the failed path, not just a count" ($entryResult8b.Output -match [regex]::Escape((ConvertTo-ForwardSlashPath $wt8b))) "Output did not name the path: $($entryResult8b.Output)"
            Test-Case "the entry point's summary line still reports errors=1" ($entryResult8b.Output -match 'errors=1') "Output: $($entryResult8b.Output)"
        }
        else {
            # Same POSIX unlink reasoning as Case 7 above: the exclusive handle never blocks the
            # removal on Linux, so the entry point is expected to succeed cleanly here, not
            # report a failure.
            Test-Case "the entry point exits 0 - POSIX unlink does not block the removal" ($entryResult8b.ExitCode -eq 0) "ExitCode=$($entryResult8b.ExitCode), Output=$($entryResult8b.Output)"
            Test-Case "the entry point's own stdout reports the worktree as removed" ($entryResult8b.Output -match [regex]::Escape((ConvertTo-ForwardSlashPath $wt8b))) "Output did not name the path: $($entryResult8b.Output)"
            Test-Case "the entry point's summary line reports zero errors" ($entryResult8b.Output -match 'errors=0') "Output: $($entryResult8b.Output)"
        }
    }
    finally {
        $handle8b.Dispose()
    }
    & git -C $repo8b worktree remove --force $wt8b 2>$null | Out-Null

    # ---------------------------------------------------------------------------------------
    # Case 9 (N2): the "direct child of $TempPath" depth guard is load-bearing (every positive
    # case above places its worktree ONE level under the sandbox temp dir, same as the real B4
    # probe does under the real %TEMP%) but was never itself exercised by a NEGATIVE case. A
    # canon-probe-* worktree nested one level DEEPER (under a subdirectory of $TempPath, not
    # $TempPath itself) must never be swept - matching only on the leaf name, without the parent
    # check, would let this sweep reach into an arbitrary subdirectory a live process might be
    # using for something else entirely.
    # ---------------------------------------------------------------------------------------
    Write-Case "a canon-probe-* worktree nested one level too deep under TempPath is never touched"

    $repo9 = New-FixtureRepo
    $temp9 = New-FixtureSandboxTemp
    $subdir9 = Join-Path $temp9 "nested"
    New-Item -ItemType Directory -Force -Path $subdir9 | Out-Null
    $wt9 = Add-CanonProbeWorktree -repoPath $repo9 -sandboxTemp $subdir9 -AgeSeconds 600 -WithLogs

    $result9 = Invoke-CanonProbeSweep -RepoRoot $repo9 -TempPath $temp9 -MaxAgeSeconds 300

    Test-Case "the too-deep worktree survives" (Test-Path -LiteralPath $wt9) "a worktree nested one level below TempPath was removed - the depth guard is not narrowing to a DIRECT child any more"
    Test-Case "the sweep touches nothing for it" ($result9.SweptWorktrees -eq 0) "SweptWorktrees=$($result9.SweptWorktrees), expected 0"

    # ---------------------------------------------------------------------------------------
    # Case 10: the actual reproduction - a canon-probe-* directory that is STILL ON
    # DISK, with both log files, but that git no longer lists at all (the real-world shape: a
    # first sweep's `git worktree remove --force` failed on a live handle, exit 255, but git
    # deregistered the worktree from `.git/worktrees` anyway; simulated directly here by never
    # registering it with git in the first place - the resulting on-disk shape is identical, and
    # is exactly what the fix has to key on: a directory git does not know about, not "how it got
    # that way"). Without the filesystem fallback this directory would be permanently invisible
    # to every sweep, because Get-CanonProbeWorktreeRecords only ever returns what
    # `git worktree list` still remembers. Proves the filesystem fallback reaches it, sweeps it AND its logs, and
    # reports it as swept.
    # ---------------------------------------------------------------------------------------
    Write-Case "a canon-probe-* directory git no longer lists at all is still swept via the filesystem fallback"

    $repo10 = New-FixtureRepo
    $temp10 = New-FixtureSandboxTemp
    $name10 = "canon-probe-" + [guid]::NewGuid().ToString('N').Substring(0, 12)
    $wt10 = Join-Path $temp10 $name10
    New-Item -ItemType Directory -Force -Path $wt10 | Out-Null
    (Get-Item -LiteralPath $wt10).CreationTimeUtc = (Get-Date).ToUniversalTime().AddSeconds(-600)
    Set-Content -LiteralPath "$wt10.out.log" -Value "stdout" -Encoding UTF8
    Set-Content -LiteralPath "$wt10.err.log" -Value "stderr" -Encoding UTF8

    Test-Case "the directory is not git-tracked to begin with" (-not (Test-WorktreeStillListed $repo10 $wt10)) "fixture setup itself registered the directory with git - test is not exercising the filesystem-only shape"

    $result10 = Invoke-CanonProbeSweep -RepoRoot $repo10 -TempPath $temp10 -MaxAgeSeconds 300

    Test-Case "the filesystem-only orphan directory is removed" (-not (Test-Path -LiteralPath $wt10)) "directory still present: $wt10"
    Test-Case "both of its log files are removed" ((-not (Test-Path -LiteralPath "$wt10.out.log")) -and (-not (Test-Path -LiteralPath "$wt10.err.log"))) "log files survived the sweep"
    Test-Case "the sweep counts this as a swept worktree" ($result10.SweptWorktrees -eq 1) "SweptWorktrees=$($result10.SweptWorktrees)"
    Test-Case "the sweep counts both swept logs" ($result10.SweptLogs -eq 2) "SweptLogs=$($result10.SweptLogs)"
    Test-Case "the sweep reports no errors" ($result10.Errors.Count -eq 0) "Errors=$($result10.Errors -join '; ')"

    # ---------------------------------------------------------------------------------------
    # Case 11 (filesystem fallback control): the same filesystem-only shape as Case 10, but YOUNGER than
    # the age bound. Proves the fallback still honors -MaxAgeSeconds - it must never sweep a
    # directory that merely looks orphaned because it has no git registration; a probe still
    # mid-setup (before its own `git worktree add` has even run, or in the instant between that
    # and the outer It reaching its `finally`) could look identical on disk.
    # ---------------------------------------------------------------------------------------
    Write-Case "control: a filesystem-only canon-probe-* directory younger than the bound is left alone"

    $repo11 = New-FixtureRepo
    $temp11 = New-FixtureSandboxTemp
    $name11 = "canon-probe-" + [guid]::NewGuid().ToString('N').Substring(0, 12)
    $wt11 = Join-Path $temp11 $name11
    New-Item -ItemType Directory -Force -Path $wt11 | Out-Null

    $result11 = Invoke-CanonProbeSweep -RepoRoot $repo11 -TempPath $temp11 -MaxAgeSeconds 300

    Test-Case "the young filesystem-only directory survives" (Test-Path -LiteralPath $wt11) "directory was removed even though it is within the age bound"
    Test-Case "the sweep counts it as skipped-young, not swept" (($result11.SkippedYoung -eq 1) -and ($result11.SweptWorktrees -eq 0)) "SkippedYoung=$($result11.SkippedYoung) SweptWorktrees=$($result11.SweptWorktrees)"
}
finally {
    if (Test-Path -LiteralPath $script:FixtureRoot) {
        Remove-Item -Recurse -Force -LiteralPath $script:FixtureRoot -ErrorAction SilentlyContinue
    }
}

Complete-Tests
