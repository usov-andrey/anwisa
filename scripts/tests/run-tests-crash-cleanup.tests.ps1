# Regression for scripts/tests/run-tests.ps1's post-exit scratch sweep
# (Remove-ChildTestScratch), the actual fix for the gap _harness.ps1's `trap` was
# supposed to close but does not.
#
# What direct reproduction found: a `trap` registered while _harness.ps1 is
# dot-sourced into a *.tests.ps1 file does NOT catch an unhandled terminating error that
# happens later in the CALLING file's own top-level body under `pwsh -File` invocation - only
# errors inside code lexically written in _harness.ps1 itself. That is exactly the shape a real
# crashing test file has (an assertion or a called command throwing at the file's own top
# level), so the crash-safe cleanup the trap's own comment claimed never actually ran for it -
# the scratch directory ($script:LockRoot, named "anwisa-tests-<PID>-<guid>") was left on disk.
#
# This file does NOT assert anything about the trap's source text (that trap-vs-text
# distinction is the exact trap to avoid here: a green test proving code
# LOOKS right, not that cleanup BEHAVES right). It proves the actual guarantee behaviorally:
# spawn run-tests.ps1 against a fixture file that crashes for real, the same way it crashes a
# genuine *.tests.ps1 file, and check the scratch directory is gone afterward - not by reading
# run-tests.ps1's source for a function name.
. "$PSScriptRoot\_harness.ps1"

$script:RunTestsScript = Join-Path $PSScriptRoot "run-tests.ps1"

# The fixtures below have to live directly in $PSScriptRoot (the only directory
# run-tests.ps1 scans), and this file's own `finally` blocks
# remove them on every ordinary pass/fail path - but not if THIS file's own process is killed
# outright (session death, Ctrl-C, host loss) mid-case, which skips `finally` entirely. From
# then on every subsequent run of the tier would pick up the orphaned transient-fixture file
# and go red for a reason that has nothing to do with whatever change is actually under test.
# Best-effort sweep of any such leftover from a PRIOR killed run, before this run creates any
# fixture of its own - cheap insurance, and it only ever removes files this exact naming
# scheme (scripts/lib/transient-fixture.ps1) owns.
#
# An unconditional sweep here is itself a race once two `verify.ps1`/`run-tests.ps1`
# processes share this working directory. Both processes execute THIS file, each as one of ~60
# siblings in run-tests.ps1's own parallel batch. Process A creates its own randomly-named
# crash fixture and hands it to a freshly spawned child (Invoke-RunTestsChild below); before
# that child gets around to running the fixture, process B starts its OWN pass through this
# file and hits this exact sweep line, which - being an unconditional wildcard match on the
# shared transient-fixture prefix - deletes A's still-live fixture right out from under it. A's
# child then reports "canary file exists but is empty" (Read-CanaryLockRoot's own guard,
# see below) - not because the fixture never ran, but because it never got the chance to.
# Reproduced directly: 8 concurrent copies of this file's own -OnlyFiles run, several rounds -
# 5 to 8 of 8 failed per round, all with that exact "canary exists but is empty" message.
#
# Fixed by age-gating the sweep instead of removing it (removing it outright would bring back
# the exact accumulation problem this sweep exists to prevent): only a fixture whose LastWriteTimeUtc
# is older than $script:StaleFixtureAge is swept. A genuine orphan from a killed run predates
# THIS run's own start by definition and has nothing racing to protect it - any reasonable
# margin catches it. A live sibling's fixture is at most a few seconds old (this file's own two
# cases run and clean up within single-digit seconds even under load) - $script:StaleFixtureAge
# is set well above that, so a fresh sibling fixture is never old enough to match.
$script:StaleFixtureAge = [TimeSpan]::FromMinutes(5)
$script:SweepCutoffUtc = [DateTime]::UtcNow - $script:StaleFixtureAge
# Filter comes from Get-TransientFixtureFilter, not a bare "$script:TransientFixturePrefix*"
# interpolation: an empty/unset prefix used to silently collapse that string to "*.tests.ps1",
# matching (and then deleting) every real test file in this directory. The function throws
# instead of returning a degraded filter.
Get-ChildItem -LiteralPath $PSScriptRoot -Filter (Get-TransientFixtureFilter) -File -ErrorAction SilentlyContinue |
    Where-Object { $_.LastWriteTimeUtc -lt $script:SweepCutoffUtc } |
    Remove-Item -Force -ErrorAction SilentlyContinue

# Found running this file inside a REAL full run-tests.ps1 pass, not in isolation: the first version of this test identified "did the crash leave scratch behind?"
# by diffing a Get-ChildItem snapshot of the WHOLE %TEMP% directory for any "anwisa-tests-*"
# entry, before vs. after. That is unsafe once run-tests.ps1's ForEach-Object -Parallel is in the
# picture (which it always is here - run-tests.ps1 IS the file under test, and the outer
# verify.ps1/pre-push run that executes THIS file runs it alongside ~60 sibling
# *.tests.ps1 files at once, throttle=8): an unrelated sibling can create and still be using
# its own anwisa-tests-<itsOwnPid>-* directory at the exact moment this file's "after" snapshot
# is taken, which the diff then misreports as "leftover" from THIS test's own fixture -
# confirmed by hand: the four directories a real full-suite run flagged this way were already
# gone by the time anyone looked. A shared directory read as a private one, not a real leak.
#
# Fixed by never inspecting the shared directory for "any new entry" at all: each crash
# fixture below writes ITS OWN $script:LockRoot path to a private canary file (one per
# fixture, not shared with any sibling) right after creating it and before crashing - the
# test then checks the exact path named in that canary, nothing else in %TEMP%.
# The concurrent sweep test tags each copy so it can identify fixtures from a force-stopped copy.
function New-CrashCleanupFixtureName([string]$Suffix) {
    $owner = $env:ANWISA_TEST_SWEEP_COPY
    if ($owner) { $Suffix = "$owner-$Suffix" }
    return New-TransientFixtureName $Suffix
}

function New-CrashFixture([string]$Name, [string]$CanaryPath) {
    $path = Join-Path $PSScriptRoot $Name
    # Mirrors a real *.tests.ps1 file: dot-sources _harness.ps1 (which creates $script:RunId
    # and sets $ErrorActionPreference = "Stop"), then creates its own scratch directory the
    # same way a real check does (Initialize-TestLockRoot), records that directory's path to
    # its own private canary file (so the caller can check that ONE path specifically -
    # see the header above for why a directory-wide diff is unsafe under the parallel
    # run), then hits an unhandled terminating error in ITS OWN top-level body - after the
    # dot-source, exactly the position the trap was proven unable to reach. No
    # Complete-Tests call: this file must never reach its own happy-path cleanup, or the case
    # being tested (a genuine crash) would not exist.
    $body = @"
. `"`$PSScriptRoot\_harness.ps1`"
Initialize-TestLockRoot
[System.IO.File]::WriteAllText('$CanaryPath', `$script:LockRoot, [System.Text.Encoding]::UTF8)
Get-Item ("does-not-exist-" + [guid]::NewGuid().ToString("N") + ".nope") -ErrorAction Stop | Out-Null
"@
    Set-Content -LiteralPath $path -Value $body -Encoding UTF8
    return $path
}

function New-PassFixture([string]$Name) {
    $path = Join-Path $PSScriptRoot $Name
    # A single trivial Test-Case: without at least one recorded check,
    # Complete-Tests prints a check count of 0, and run-tests.ps1's own
    # Test-InfraTestFileReportedChecks now refuses to count a 0-check exit-0 file as a pass -
    # this fixture would stop meaning "well-behaved" the moment that guard shipped.
    $body = @'
. "$PSScriptRoot\_harness.ps1"
Initialize-TestLockRoot
Test-Case "trivially true" $true "n/a"
Complete-Tests
'@
    Set-Content -LiteralPath $path -Value $body -Encoding UTF8
    return $path
}

# This used to be a plain in-process `&` invocation with output discarded to `*> $null` and
# no time limit at all - the identical unbounded "spawn + blocking wait" shape (a spawned
# child waited on with no bound), just one call removed from a bare `.WaitForExit()` instead of being one. Rewritten around Start-Child
# + Wait-ChildBounded (both from _harness.ps1, the same pair Case 3 below already uses) - a
# real OS-level child process with its own `*>` redirect baked into the command string it
# runs, waited on with a bound instead of forever, and force-killed via Stop-ProcessTreeHard
# on expiry.
#
# The `$ErrorActionPreference = "Continue"` workaround this function used to need is gone with
# the `&` call it protected: that hazard was specific to a captured native child's stderr line
# crossing back INTO THIS process's own error stream via a plain `&` invocation - `$ErrorActionPreference =
# "Stop"` (set at script scope by _harness.ps1, dot-sourced above) turns that crossing into a
# terminating error the instant it happens, not when something reads the captured value, and
# redirecting to a file or `$null` does not prevent it by itself (verified by hand while
# writing this test originally: an earlier version without the workaround crashed THIS file
# itself the first time the crash fixture's own uncaught-exception text hit stderr, surfacing
# two process layers up as a mysterious NativeCommandError at verify.ps1's own call into
# run-tests.ps1). Start-Child never has that crossing: the redirect happens inside the CHILD's
# own process, via the command string's own `*> '$outFile'`, before anything comes back into
# this one - so there is nothing here for `$ErrorActionPreference` to catch.
function Invoke-RunTestsChild {
    param([string[]]$ExtraArgs = @())
    # Quoting delegated to ConvertTo-RunTestsArgString (_harness.ps1): only
    # run-tests.ps1's own named parameters stay unquoted so they still bind by name on the far
    # side; every other element - including one that happens to start with '-' - is a value
    # and gets single-quoted, with an embedded `'` doubled the way PowerShell's own
    # single-quoted literal escaping requires. A prior `-like '-*'` shape check here mistook
    # any dash-leading positional value for a parameter name.
    $cmd = "& '$script:RunTestsScript' $(ConvertTo-RunTestsArgString $ExtraArgs)"
    $outFile = Get-OutPath "invoke-run-tests-child-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
    $proc = Start-Child $cmd $outFile
    # 300s matches run-tests-wide-file-sequencing.tests.ps1's own Wait-ChildBounded budget for
    # the same call shape - generous for fixtures that normally finish in single-digit seconds.
    $wait = Wait-ChildBounded -Proc $proc -TimeoutSeconds 300
    if ($wait.TimedOut) {
        Write-Host ("[timeout] $script:RunTestsScript under test did not finish within {0}s - force-stopped" -f $wait.ElapsedSeconds) -ForegroundColor Red
    }
    $proc.Refresh()
    $exit = $proc.ExitCode
    Remove-Item -LiteralPath $outFile -ErrorAction SilentlyContinue
    # A Wait-ChildBounded timeout force-kills run-tests.ps1 under test and Windows
    # (and, per run-tests.ps1's own line 701 comment, sometimes Linux too) can then report that
    # kill's own exit code as -1 - a value that formally satisfies "-ne 0" the same as a real
    # crash-detection exit does. Returning $wait.TimedOut alongside $exit lets a caller tell
    # those two apart: "run-tests.ps1 saw the crash and exited on its own" from "this harness
    # gave up waiting and killed it", which the raw exit code alone cannot distinguish.
    return [pscustomobject]@{
        ExitCode = $exit
        TimedOut = $wait.TimedOut
    }
}

function Read-CanaryLockRoot([string]$CanaryPath) {
    # The crash fixture writes its canary right before crashing; run-tests.ps1's own sweep
    # (Remove-ChildTestScratch) only removes the LOCK ROOT DIRECTORY, never the canary file
    # itself (a plain temp file outside that directory, deliberately) - so the canary always
    # survives to be read back here regardless of whether the sweep worked.
    #
    # `Test-Path` alone is NOT enough to confirm the fixture wrote anything: this repo's own
    # $CanaryPath comes from [System.IO.Path]::GetTempFileName(), which CREATES an empty
    # 0-byte file the moment it's called - before the fixture has run at all. Found by hand
    # while chasing a false green here: a bug elsewhere (a
    # ForEach-Object -Parallel limitation - see run-tests.ps1's own comment on
    # $RemoveChildTestScratch) made the crash fixture never run in the parallel case, so its
    # canary stayed the empty file GetTempFileName() pre-created. `Read-CanaryLockRoot` then
    # returned an empty string, `Test-Path -LiteralPath ""` is false, and "the scratch
    # directory does not survive" read as TRUE for a fixture that never even started - a green
    # result proving nothing, exactly the shape this issue exists to eliminate. An empty
    # (or missing) canary is now a hard failure of the TEST's own setup, never silently read
    # as "already clean".
    if (-not (Test-Path -LiteralPath $CanaryPath)) {
        throw "canary file '$CanaryPath' was never written - the crash fixture did not reach Initialize-TestLockRoot before crashing, this test's own setup is broken"
    }
    $content = [System.IO.File]::ReadAllText($CanaryPath, [System.Text.Encoding]::UTF8).Trim()
    if (-not $content) {
        throw "canary file '$CanaryPath' exists but is empty - the crash fixture never reached its own WriteAllText line (it likely never ran at all), this test's own setup is broken, not a pass"
    }
    return $content
}

# ---------------------------------------------------------------------------------------
# Case 1: a single crashing fixture, run through -OnlyFiles with exactly one name. With one
# file selected, run-tests.ps1's own $canParallel is false (its own condition is
# "$files.Count -gt 1") - this exercises the SEQUENTIAL branch, the shape of the repro in the
# issue body itself.
# ---------------------------------------------------------------------------------------
Write-Case "a crashing child's scratch is swept by run-tests.ps1 (sequential branch, one file)"

$crashName1 = New-CrashCleanupFixtureName "crash-seq-$([guid]::NewGuid().ToString('N').Substring(0, 8)).tests.ps1"
$canary1 = [System.IO.Path]::GetTempFileName()
$crashPath1 = New-CrashFixture $crashName1 $canary1
try {
    $runner1 = Invoke-RunTestsChild -ExtraArgs @("-OnlyFiles", $crashName1)
    $lockRoot1 = Read-CanaryLockRoot $canary1

    # A timed-out (force-killed) run-tests.ps1 can also exit non-zero via the kill
    # itself (e.g. sentinel -1), which would satisfy the exit-code check below for the wrong
    # reason - it never means run-tests.ps1 detected and reported the crash on its own. Assert
    # "did not time out" first so a hang here fails LOUDLY on its own Test-Case, distinct from
    # the exit-code assertion it would otherwise silently rubber-stamp.
    Test-Case "run-tests.ps1 itself exited on its own (was not force-killed by this test's own timeout)" (-not $runner1.TimedOut) "run-tests.ps1 under test did not exit within the Wait-ChildBounded budget and was force-killed - its exit code is a kill artifact, not a real crash-detection result"
    Test-Case "run-tests.ps1 itself reports the crash (non-zero exit)" ($runner1.ExitCode -ne 0) "expected a non-zero exit from run-tests.ps1 after the fixture crashed, got $($runner1.ExitCode)"
    Test-Case "the crashed child's OWN scratch directory does not survive" (-not (Test-Path -LiteralPath $lockRoot1)) "scratch directory still on disk after run-tests.ps1 returned: $lockRoot1"
}
finally {
    Remove-Item -LiteralPath $crashPath1 -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $canary1 -ErrorAction SilentlyContinue
}

# ---------------------------------------------------------------------------------------
# Case 2: a crashing fixture alongside a passing one, forcing run-tests.ps1's PARALLEL branch
# (ForEach-Object -Parallel needs $files.Count -gt 1 and PowerShell 7+ - both already true for
# this repo, see run-tests.ps1's own header). The parallel branch is the one that actually
# runs in a real verify.ps1 pass, so proving the crash-safe sweep only in the
# sequential branch above would leave the far more common path unproven.
# ---------------------------------------------------------------------------------------
Write-Case "a crashing child's scratch is swept by run-tests.ps1 (parallel branch, two files)"

if ($PSVersionTable.PSVersion.Major -lt 7) {
    Test-Case "skipped: this engine ($($PSVersionTable.PSVersion)) falls back to the sequential loop, same as run-tests.ps1 itself - not a silent pass, an honest skip" $true "PowerShell 7+ required for ForEach-Object -Parallel"
}
else {
    $suffix = [guid]::NewGuid().ToString('N').Substring(0, 8)
    $crashName2 = New-CrashCleanupFixtureName "crash-par-$suffix.tests.ps1"
    $passName2 = New-CrashCleanupFixtureName "pass-par-$suffix.tests.ps1"
    $canary2 = [System.IO.Path]::GetTempFileName()
    $crashPath2 = New-CrashFixture $crashName2 $canary2
    $passPath2 = New-PassFixture $passName2
    $savedOnlyFiles = $env:ANWISA_VERIFY_ONLY_FILES
    try {
        # NOT `-OnlyFiles @($crashName2, $passName2)`: run-tests.ps1's own header documents,
        # and direct reproduction while writing this test confirmed, that a [string[]] handed
        # to a SEPARATE process this way silently keeps only the array's first element - the
        # second element leaks into the next positional parameter (-MaxParallel here), which
        # then fails to parse it as an int and the run never starts a single child. That would
        # have made this case a false green (non-zero exit for the wrong reason, trivially "no
        # leftover" because nothing ran) - exactly the kind of green-without-behavior this
        # test exists to avoid. $env:ANWISA_VERIFY_ONLY_FILES is the same cross-process path
        # verify.ps1 itself uses for this reason.
        $env:ANWISA_VERIFY_ONLY_FILES = "$crashName2`n$passName2"
        $runner2 = Invoke-RunTestsChild
        $lockRoot2 = Read-CanaryLockRoot $canary2

        # Same reasoning as Case 1 above - a force-killed run-tests.ps1's own exit
        # code (e.g. sentinel -1) can satisfy "non-zero" without run-tests.ps1 ever having
        # detected the crash itself, so the timeout is asserted separately, not folded into the
        # exit-code check.
        Test-Case "run-tests.ps1 itself exited on its own (was not force-killed by this test's own timeout)" (-not $runner2.TimedOut) "run-tests.ps1 under test did not exit within the Wait-ChildBounded budget and was force-killed - its exit code is a kill artifact, not a real crash-detection result"
        Test-Case "run-tests.ps1 itself reports the crash (non-zero exit)" ($runner2.ExitCode -ne 0) "expected a non-zero exit from run-tests.ps1 after the fixture crashed, got $($runner2.ExitCode)"
        Test-Case "the crashed child's OWN scratch directory does not survive (parallel branch)" (-not (Test-Path -LiteralPath $lockRoot2)) "scratch directory still on disk after run-tests.ps1 returned: $lockRoot2"
    }
    finally {
        $env:ANWISA_VERIFY_ONLY_FILES = $savedOnlyFiles
        Remove-Item -LiteralPath $crashPath2 -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $passPath2 -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $canary2 -ErrorAction SilentlyContinue
    }
}

# ---------------------------------------------------------------------------------------
# Case 3: nested-output regression (AC-1). Cases 1/2 above
# prove the crash-safe SWEEP via exit code and scratch-directory survival, and
# they do that correctly - but neither one runs run-tests.ps1 the way the actual lost-output
# incident ran it: THIS file always has a real console of its own (it is invoked directly, under an
# interactive session or a normal CI console), so a crash fixture's total absence of Write-Host
# output between Case 1/2's crash and its own timing line was never actually exercised - the
# bug AC-1 fixed (the sequential branch's `Start-Process -NoNewWindow -Wait`, with no explicit
# redirect, silently loses a nested child's entire Write-Host output the moment run-tests.ps1
# ITSELF has no real console to share) needs run-tests.ps1 to be spawned the same way the real
# incident spawned it: as a child of a CreateNoWindow=$true parent, exactly what _harness.ps1's
# own Start-Child does. Revert the AC-1 fix (drop -RedirectStandardOutput/-RedirectStandardError
# from run-tests.ps1's sequential Start-Process call) and this case is the only one in this file
# that goes red - Cases 1/2 above stay green throughout, because they never inspect a nested
# child's TEXT output, only the exit code and the scratch-sweep side effect, neither of which
# the AC-1 bug touches (confirmed by hand while writing this case).
#
# Asserting against the CAPTURED file, not the console, is load-bearing: a Write-Host call that reaches a REAL inherited console handle still lands
# on screen even when nothing captures it to a file, so a console-reading assertion would stay
# green on the broken code too. $outFile3 below is the only place the fixed and the reverted
# code actually differ - reproduced by hand: with the fix reverted, $outFile3 has 0 matching
# lines for either sentinel; with the fix in place, both sentinels appear exactly once.
$suffix3 = [guid]::NewGuid().ToString('N').Substring(0, 8)
$sentinel3a = "sentinel3a-$suffix3"
$sentinel3b = "sentinel3b-$suffix3"
# sentinel3c: sentinels 3a/3b above only ever wrote to stdout, so they detect a dropped -RedirectStandardOutput but say nothing if -RedirectStandardError
# is dropped instead - measured: with only the stderr redirect removed, this file stayed 7/7 green.
# This sentinel goes to [Console]::Error, the same stream a nested file's own unhandled terminating
# error lands on (pwsh -File writes that to stderr) - the half of the fix that reading a nested
# file's crash diagnostic depends on.
$sentinel3c = "sentinel3c-$suffix3"
$passName3 = New-CrashCleanupFixtureName "nested137-pass-$suffix3.tests.ps1"
$passPath3 = Join-Path $PSScriptRoot $passName3
$body3 = @"
. `"`$PSScriptRoot\_harness.ps1`"
Initialize-TestLockRoot
Write-Case "sentinel"
Test-Case "$sentinel3a" `$true "n/a"
Test-Case "$sentinel3b" `$true "n/a"
[Console]::Error.WriteLine("$sentinel3c")
Complete-Tests
"@
Set-Content -LiteralPath $passPath3 -Value $body3 -Encoding UTF8

Write-Case "AC-1: a nested child's OK lines survive in the CAPTURED file when run-tests.ps1 itself has no real console (sequential branch)"

$savedOnlyFiles3 = $env:ANWISA_VERIFY_ONLY_FILES
$outFile3 = Get-OutPath ("issue137-nested-$suffix3")
try {
    # Exactly one file selected -> run-tests.ps1's own $canParallel is false (its condition is
    # "$files.Count -gt 1") -> this exercises the SEQUENTIAL branch AC-1 actually fixed, same
    # as Case 1 above. $env:ANWISA_VERIFY_ONLY_FILES, not -OnlyFiles, for the same cross-process
    # binding reason Case 2 above documents.
    $env:ANWISA_VERIFY_ONLY_FILES = $passName3
    # Start-Child (CreateNoWindow=$true, output reaching this test only through its own `*>`
    # redirect into $outFile3) is exactly the shape _harness.ps1's real callers use to spawn
    # run-tests.ps1 as a child with no real console of its own - the precondition the actual
    # incident needed. Start-Child is the right choice here for that reason: it closes the
    # console-escape channel outright, so this assertion cannot be satisfied by accident. It is
    # NOT because a plain `&` fails to reproduce the bug - review measured a plain `& $script:RunTestsScript *> $outFile3` variant and it also goes red with
    # the AC-1 fix reverted, for a different reason: with `&` the nested lines escape onto THIS
    # file's own real console instead of landing in `$outFile3`, so the capture this case reads
    # is empty either way. A foreground `&` reddens too, but leaves the lines on a real console,
    # so that case would depend on the caller having none - Start-Child removes that dependency.
    $p3 = Start-Child "& '$script:RunTestsScript'" $outFile3
    # Bounded, not a bare `.WaitForExit()` - see Wait-ChildBounded's own
    # header in _harness.ps1 for why. This fixture is a single trivial pass-through file, so
    # 120s is generous; a real hang here (this test going red for any reason after this issue's
    # own fix ships) would previously have blocked the whole run-tests.ps1 tier under test
    # forever instead of failing this one Test-Case below.
    $wait3 = Wait-ChildBounded -Proc $p3 -TimeoutSeconds 120
    if ($wait3.TimedOut) {
        Write-Host ("[timeout] $script:RunTestsScript under test did not finish within {0}s - force-stopped" -f $wait3.ElapsedSeconds) -ForegroundColor Red
    }
    $captured3 = if (Test-Path -LiteralPath $outFile3) { Get-Content -LiteralPath $outFile3 -Raw -Encoding UTF8 } else { "" }

    # On a nonzero exit, the ONLY way anyone could previously tell what the nested
    # run-tests.ps1 actually ran into was a fresh reproduction with ad hoc instrumentation - the
    # captured transcript itself (which already contains the nested child's own full output,
    # thanks to the AC-1 visibility fix) was thrown away right after the match checks
    # below read it. Folded into THIS Test-Case's own `$detail` instead of a separate temp file:
    # verify.ps1's own capture pipeline (the same one AC-1 fixed to stop losing nested output)
    # already carries a Test-Case's `$detail` through to the pre-push log, so this needs no new
    # file for a future investigator to go looking for - and unlike a side file, it cannot become
    # an orphan of its own (the class of defect where a redirect temp file nobody removes
    # while a descendant is still alive). Tail-bounded to 4000 chars, same convention
    # run-tests-crash-cleanup-sweep-isolation.tests.ps1 already uses for the identical reason.
    $tailChars3 = 4000
    $captured3Tail = if ($captured3.Length -gt $tailChars3) { $captured3.Substring($captured3.Length - $tailChars3) } else { $captured3 }
    Test-Case "run-tests.ps1 itself reports success (zero exit)" ($p3.ExitCode -eq 0) "expected a zero exit from run-tests.ps1 for an all-passing fixture, got $($p3.ExitCode), captured tail: $captured3Tail"
    Test-Case "the nested child's first OK line is in the CAPTURED file" ($captured3 -match [regex]::Escape("OK   $sentinel3a")) "captured output did not contain the nested fixture's own '$sentinel3a' OK line - captured length $($captured3.Length) chars"
    Test-Case "the nested child's second OK line is in the CAPTURED file" ($captured3 -match [regex]::Escape("OK   $sentinel3b")) "captured output did not contain the nested fixture's own '$sentinel3b' OK line - captured length $($captured3.Length) chars"
    Test-Case "the nested child's stderr line is in the CAPTURED file" ($captured3 -match [regex]::Escape($sentinel3c)) "captured output did not contain the nested fixture's stderr sentinel - captured length $($captured3.Length) chars"
}
finally {
    $env:ANWISA_VERIFY_ONLY_FILES = $savedOnlyFiles3
    Remove-Item -LiteralPath $passPath3 -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $outFile3 -ErrorAction SilentlyContinue
}

Complete-Tests
