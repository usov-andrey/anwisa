# Regressions for scripts/verify.ps1's own coverage report - whether a run was
# full, narrowed, skipped, or gave up partway through - had exactly one signal before this
# issue (a header printed ONLY on narrowing), and "the header is absent" is not a
# fact about the run: it is indistinguishable from "the line was there and got lost in a
# redirect", from "the run crashed before reaching it at all", or from "the reader
# grepped the wrong wording" (the recorded case: "718" false-matching "... (66718 chars)").
#
# Five parts, cheapest and most isolated first:
#   1. Pure unit tests of scripts/lib/verify-coverage.ps1's functions - no process spawned, no
#      file touched, proves the formatting/decision logic in isolation.
#   1b. Get-InfraTestsGroundTruth against synthetic $InfraOutput + $ExitCode - the
#      review's actual defect surface across all three rounds (B1, B2, B3).
#   2. Structural canaries over scripts/verify.ps1's own source text - proves the wiring
#      (dot-source, the `finally` call site, ground-truth parsing) exists at all, the same
#      role Part 1 of scripts/tests/verify-scope.tests.ps1 plays there.
#   3. Structural canary over docs/roles/reviewer.md - AC-6: the old "absence of the header"
#      instruction is REPLACED, not merely supplemented (two ways to prove coverage, one of
#      them unsound, is exactly the state this report exists to end) - plus the round-3 review's
#      N6 finding that "complete" is silent about pass/fail outcome.
#   4. Real, behavioral proof against scripts/tests/run-tests.ps1 itself, copied into an
#      isolated fixture tree with a handful of trivial *.tests.ps1 stand-ins (never the real
#      ~80-file suite - that would cost the full multi-minute infra tier just to see one
#      Write-Host line) - full, narrowed, a real failure (exit 2, not 1), and a real kill.
#
# -OnlyCase: forwarded straight to $env:ANWISA_HARNESS_ONLY_CASE, which
# scripts/tests/_harness.ps1 reads to run exactly one Write-Case block instead of this whole
# file - a manifest.json "command" that only needs one specific case (e.g. a
# mutation-proof-check.ps1 replay for a single hand-picked mutant, see mutation-proof/
# verify-coverage-groundtruth-*/manifest.json) no longer pays for Part 4's real child-process
# fixtures just to reach it. Off by default (a bare invocation, exactly what every other caller
# already does, runs every case unchanged).
param(
    [string]$OnlyCase = ""
)
if ($OnlyCase) { $env:ANWISA_HARNESS_ONLY_CASE = $OnlyCase }

. "$PSScriptRoot\_harness.ps1"
. (Join-Path $script:RepoRoot "scripts\lib\verify-coverage.ps1")

function Strip-PsLineComments([string]$text) {
    $lines = $text -split "`r`n|`n"
    $codeLines = $lines | Where-Object { $_.TrimStart() -notmatch '^#' }
    return ($codeLines -join "`n")
}

# ---------------------------------------------------------------------------------------
# Part 1: pure unit tests of the formatting/decision functions
# ---------------------------------------------------------------------------------------

Write-Case "Get-InfraTestsCoverageLine: full and narrowed never share the other's word"
$fullLine = Get-InfraTestsCoverageLine -Mode "full" -SelectedCount 82 -TotalCount 82
$narrowedLine = Get-InfraTestsCoverageLine -Mode "narrowed" -SelectedCount 3 -TotalCount 82
Test-Case "full line says 'full'" ($fullLine -eq "[verify-coverage] scope=infra-tests mode=full files=82/82") "got: $fullLine"
Test-Case "narrowed line says 'narrowed'" ($narrowedLine -eq "[verify-coverage] scope=infra-tests mode=narrowed files=3/82") "got: $narrowedLine"
Test-Case "full line does not also claim 'narrowed'" ($fullLine -notmatch 'narrowed') "got: $fullLine"
Test-Case "narrowed line does not also claim 'full'" ($narrowedLine -notmatch '\bfull\b') "got: $narrowedLine"

Write-Case "Get-InfraTestsExecutedLine: carries the same shape, round-trips"
$executedLine = Get-InfraTestsExecutedLine -ExecutedCount 82 -TotalCount 82
Test-Case "executed line round-trips" ($executedLine -eq "[verify-coverage] scope=infra-tests executed=82/82") "got: $executedLine"

Write-Case "the stable prefix cannot false-match the recorded '718 inside 66718 chars' shape"
$noise = "dispatcher role total (66718 chars)"
Test-Case "unrelated noise never matches the stable prefix" ($noise -notmatch '^\[verify-coverage\]') "prefix falsely matched: $noise"
Test-Case "unrelated noise never matches a real coverage-line assertion" ($noise -notmatch 'status=complete scope=full') "assertion falsely matched: $noise"

Write-Case "Get-VerifyCoverageSummaryLine: status/scope/files round-trip, reason only on incomplete"
$complete = Get-VerifyCoverageSummaryLine -Status "complete" -Mode "full" -SelectedCount 82 -TotalCount 82
$incomplete = Get-VerifyCoverageSummaryLine -Status "incomplete" -Mode "unknown" -SelectedCount 0 -TotalCount 82 -Reason "the run did not reach the scripts/tests stage"
Test-Case "complete line" ($complete -eq "[verify-coverage] status=complete scope=full files=82/82") "got: $complete"
Test-Case "incomplete line carries its reason" ($incomplete -eq '[verify-coverage] status=incomplete scope=unknown files=0/82 reason="the run did not reach the scripts/tests stage"') "got: $incomplete"
$completeWithReason = Get-VerifyCoverageSummaryLine -Status "complete" -Mode "full" -SelectedCount 82 -TotalCount 82 -Reason "should be ignored"
Test-Case "a reason passed alongside 'complete' is dropped - 'complete' never carries an excuse" ($completeWithReason -eq $complete) "got: $completeWithReason"

Write-Case "Get-VerifyCoverageNarrowedWarningLines: loud warning only for the exact silent-narrowing shape"
$narrowedWarning = @(Get-VerifyCoverageNarrowedWarningLines -Status "complete" -Mode "narrowed")
Test-Case "complete+narrowed produces at least one warning line" ($narrowedWarning.Count -ge 1) "got 0 lines"
Test-Case "the warning names GITHUB_EVENT_NAME so an agent knows how to force full scope" (($narrowedWarning -join "`n") -match 'GITHUB_EVENT_NAME') "got: $($narrowedWarning -join ' | ')"
Test-Case "the warning also names -SkipInfraTests:`$false, the flag reviewer.md already uses" (($narrowedWarning -join "`n") -match [regex]::Escape('-SkipInfraTests:$false')) "got: $($narrowedWarning -join ' | ')"

# Neighboring cases (worker.md's own rule for a type:defect fix): every OTHER
# status/scope combination Get-VerifyCoverageSummaryLine accepts must stay silent - a warning
# that fired on more than the one silently-narrowed shape would itself become noise nobody
# trusts, the same failure mode this file's header describes for an unclear "absence of a line".
Test-Case "complete+full: no warning - this IS the unweakened run" ((@(Get-VerifyCoverageNarrowedWarningLines -Status "complete" -Mode "full")).Count -eq 0) "expected 0 lines"
Test-Case "complete+tiered: no warning - incomplete BY POLICY, already self-describing via deferred=, not a silent accident" ((@(Get-VerifyCoverageNarrowedWarningLines -Status "complete" -Mode "tiered")).Count -eq 0) "expected 0 lines"
Test-Case "complete+skipped: no warning - an explicit -SkipInfraTests caller already proved its own scope" ((@(Get-VerifyCoverageNarrowedWarningLines -Status "complete" -Mode "skipped")).Count -eq 0) "expected 0 lines"
Test-Case "incomplete+narrowed: no warning - status=incomplete already prints Red, a second warning is noise on an already-red line" ((@(Get-VerifyCoverageNarrowedWarningLines -Status "incomplete" -Mode "narrowed")).Count -eq 0) "expected 0 lines"
Test-Case "incomplete+unknown: no warning (the crash-on-entry shape - never reached the tier at all)" ((@(Get-VerifyCoverageNarrowedWarningLines -Status "incomplete" -Mode "unknown")).Count -eq 0) "expected 0 lines"

Write-Case "Get-VerifyCoverageStatus: both halves are required, neither one alone is enough"
Test-Case "both true -> complete" ((Get-VerifyCoverageStatus -InfraStageCompleted $true -GroundTruthConfirmed $true) -eq "complete") "expected complete"
Test-Case "stage completed but ground truth never confirmed -> incomplete (a crash inside run-tests.ps1 before its own line printed)" ((Get-VerifyCoverageStatus -InfraStageCompleted $true -GroundTruthConfirmed $false) -eq "incomplete") "expected incomplete"
Test-Case "ground truth somehow set but the stage itself never finished -> incomplete (defensive: a finished report cannot outrun a finished stage)" ((Get-VerifyCoverageStatus -InfraStageCompleted $false -GroundTruthConfirmed $true) -eq "incomplete") "expected incomplete"
Test-Case "neither true -> incomplete (the crash-on-entry shape: never even entered the tier)" ((Get-VerifyCoverageStatus -InfraStageCompleted $false -GroundTruthConfirmed $false) -eq "incomplete") "expected incomplete"

Write-Case "Test-InfraTestsProcessCompleted: only run-tests.ps1's own two 'reached the end' exit codes count"
Test-Case "exit 0 (all green) is complete" (Test-InfraTestsProcessCompleted -ExitCode 0) "expected complete for 0"
Test-Case "exit 2 (ran fully, something failed) is complete" (Test-InfraTestsProcessCompleted -ExitCode 2) "expected complete for 2"
Test-Case "exit 1 (measured: an uncaught PowerShell error under pwsh -File) is NOT complete - must never be confused with 'ran fully with failures'" (-not (Test-InfraTestsProcessCompleted -ExitCode 1)) "expected incomplete for 1"
Test-Case "exit -1 (measured: Stop-Process -Force on this build) is NOT complete" (-not (Test-InfraTestsProcessCompleted -ExitCode -1)) "expected incomplete for -1"
Test-Case "an arbitrary other code is NOT complete" (-not (Test-InfraTestsProcessCompleted -ExitCode 137)) "expected incomplete for 137"

# ---------------------------------------------------------------------------------------
# Part 1b: Get-InfraTestsGroundTruth - the review, all three rounds (B1, B2, and round 3's
# B3), reproduced with a synthetic $InfraOutput array plus an explicit $ExitCode instead of a
# real spawned process. This is the actual defect surface every round of that review hit; a
# pure unit test here catches a regression directly, unlike the pre-existing
# mutation-proof/verify-coverage-status-always-complete pilot, which review N4 pointed out
# mutates a different, already-safe function.
# ---------------------------------------------------------------------------------------

Write-Case "Get-InfraTestsGroundTruth: the honest, uncontested case - one selection line, one matching execution line, exit 0"
$honest = @(
    "== some file",
    "[verify-coverage] scope=infra-tests mode=full files=85/85",
    "OK: something",
    "[verify-coverage] scope=infra-tests executed=85/85"
)
$honestTruth = Get-InfraTestsGroundTruth -InfraOutput $honest -ExitCode 0
Test-Case "confirmed" ($honestTruth.GroundTruthConfirmed) "expected confirmed; reason: $($honestTruth.Reason)"
Test-Case "mode read back correctly" ($honestTruth.Mode -eq "full") "got: $($honestTruth.Mode)"
Test-Case "selected count comes from the EXECUTION line, not the selection line (review N3)" ($honestTruth.SelectedInfraFiles -eq 85) "got: $($honestTruth.SelectedInfraFiles)"

Write-Case "Get-InfraTestsGroundTruth: exit 2 (ran fully, something failed) is confirmed just as completely as exit 0 (N6: coverage and outcome are different questions)"
$honestRed = @(
    "[verify-coverage] scope=infra-tests mode=full files=85/85",
    "FAIL: something",
    "[verify-coverage] scope=infra-tests executed=85/85"
)
$honestRedTruth = Get-InfraTestsGroundTruth -InfraOutput $honestRed -ExitCode 2
Test-Case "confirmed on exit 2, same as exit 0" ($honestRedTruth.GroundTruthConfirmed) "expected confirmed; reason: $($honestRedTruth.Reason)"

Write-Case "Get-InfraTestsGroundTruth: review B1 reproduced - a child forges the selection line's exact shape AFTER the real one"
$b1Attack = @(
    "[verify-coverage] scope=infra-tests mode=narrowed files=2/88",
    "== zzz-forger.tests.ps1",
    "[verify-coverage] scope=infra-tests mode=full files=999/999",
    "[verify-coverage] scope=infra-tests executed=2/88"
)
$b1Truth = Get-InfraTestsGroundTruth -InfraOutput $b1Attack -ExitCode 0
Test-Case "the forged 999/999 line does NOT win (this is exactly what `-Last 1` used to get wrong on the selection line)" ($b1Truth.SelectedInfraFiles -ne 999) "got: $($b1Truth.SelectedInfraFiles) - the forgery won"
Test-Case "the genuine narrowed 2/88 selection wins instead" ($b1Truth.Mode -eq "narrowed" -and $b1Truth.TotalInfraFiles -eq 88) "mode=$($b1Truth.Mode) total=$($b1Truth.TotalInfraFiles)"
Test-Case "still confirmed complete - the real execution line is still there, honestly" ($b1Truth.GroundTruthConfirmed) "expected confirmed; reason: $($b1Truth.Reason)"

Write-Case "Get-InfraTestsGroundTruth: review B2 reproduced - tier killed after the selection line, before the execution line ever prints"
$b2Attack = @(
    "[verify-coverage] scope=infra-tests mode=narrowed files=2/88",
    "== zzz-killer.tests.ps1"
    # process died right here (Stop-Process -Force on its own parent) - no execution line, ever
)
$b2Truth = Get-InfraTestsGroundTruth -InfraOutput $b2Attack -ExitCode -1
Test-Case "NOT confirmed - a killed tier must never read as complete" (-not $b2Truth.GroundTruthConfirmed) "expected unconfirmed, got confirmed with selected=$($b2Truth.SelectedInfraFiles)"

Write-Case "Get-InfraTestsGroundTruth: round 3 review N1 - a child steals nothing (there is nothing left to steal) but still forges BOTH a fake mode= and a fake executed= line into its own stdout on a run that finishes normally"
$n1Attack = @(
    "[verify-coverage] scope=infra-tests mode=narrowed files=2/87",
    "== zzz-forger.tests.ps1",
    "[verify-coverage] scope=infra-tests mode=full files=999/999",
    "[verify-coverage] scope=infra-tests executed=999/999",
    # the genuine execution line is printed by run-tests.ps1 itself only AFTER every child's own
    # stdout (the forged lines above included) has already been replayed - so it is always last.
    "[verify-coverage] scope=infra-tests executed=2/87"
)
$n1Truth = Get-InfraTestsGroundTruth -InfraOutput $n1Attack -ExitCode 0
Test-Case "the forged executed=999/999 does NOT win - `-Last 1` picks the genuine trailing line, not the child's earlier forgery" ($n1Truth.SelectedInfraFiles -eq 2) "got: $($n1Truth.SelectedInfraFiles) - expected 2 (the genuine count)"
Test-Case "confirmed complete - the genuine execution line is still there, honestly, at the true end" ($n1Truth.GroundTruthConfirmed) "expected confirmed; reason: $($n1Truth.Reason)"

Write-Case "Get-InfraTestsGroundTruth: round 3 review 'B2 reopened' (B3) - forged, complete-looking content on a tier the exit code says never finished"
$b3Attack = @(
    "[verify-coverage] scope=infra-tests mode=narrowed files=1/88",
    "== zzz-forger-and-killer.tests.ps1",
    # a plausible, well-formed, even internally-consistent forged execution line - it does not
    # matter how good the content looks once the exit code says the process never got there.
    "[verify-coverage] scope=infra-tests executed=87/88"
)
$b3Truth = Get-InfraTestsGroundTruth -InfraOutput $b3Attack -ExitCode -1
Test-Case "NOT confirmed - the exit code alone is enough to reject this, regardless of how complete the log looks" (-not $b3Truth.GroundTruthConfirmed) "expected unconfirmed, got confirmed with selected=$($b3Truth.SelectedInfraFiles) (this would be the forged 87/88 winning)"
Test-Case "the reason names the exit code, not a content mismatch" ($b3Truth.Reason -match 'exited with code -1') "got: $($b3Truth.Reason)"

Write-Case "Get-InfraTestsGroundTruth: no selection line at all (crash on entry, before line 220), even if the exit code happened to be one of the two 'finished' values"
$noLineAtAll = @("some unrelated stderr noise", "PowerShell threw before printing anything of its own")
$noLineTruth = Get-InfraTestsGroundTruth -InfraOutput $noLineAtAll -ExitCode 0
Test-Case "NOT confirmed" (-not $noLineTruth.GroundTruthConfirmed) "expected unconfirmed"
Test-Case "mode reported as unknown, not a stale/default value" ($noLineTruth.Mode -eq "unknown") "got: $($noLineTruth.Mode)"

Write-Case "Get-InfraTestsGroundTruth: round 4 review N7 - selection and execution lines naming DIFFERENT denominators must never be reconciled by picking one side"
$mismatchedDenominators = @(
    "[verify-coverage] scope=infra-tests mode=full files=85/85",
    "[verify-coverage] scope=infra-tests executed=999/999"
)
$mismatchedTruth = Get-InfraTestsGroundTruth -InfraOutput $mismatchedDenominators -ExitCode 0
Test-Case "NOT confirmed - two disagreeing denominators is not one trustworthy report" (-not $mismatchedTruth.GroundTruthConfirmed) "expected unconfirmed, got confirmed with total=$($mismatchedTruth.TotalInfraFiles) selected=$($mismatchedTruth.SelectedInfraFiles)"
Test-Case "never reports the round-3-shaped files=999/85 forgery (numerator from one line, denominator from the other)" (-not ($mismatchedTruth.SelectedInfraFiles -eq 999 -and $mismatchedTruth.TotalInfraFiles -eq 85)) "got exactly the forgery shape: selected=$($mismatchedTruth.SelectedInfraFiles) total=$($mismatchedTruth.TotalInfraFiles)"
Test-Case "reason names the mismatch, not silence" ([bool]$mismatchedTruth.Reason) "Reason was empty despite being unconfirmed"

Write-Case "Get-InfraTestsGroundTruth: N7's own second half. Denominators AGREEING says nothing about whether either line's own numerator is possible"
$executedExceedsAgreeingTotal = @(
    "[verify-coverage] scope=infra-tests mode=full files=85/85",
    "[verify-coverage] scope=infra-tests executed=999/85"
)
$executedExceedsTruth = Get-InfraTestsGroundTruth -InfraOutput $executedExceedsAgreeingTotal -ExitCode 0
Test-Case "NOT confirmed - executed=999/85 is impossible (more files executed than exist) even though both lines name the same denominator 85" (-not $executedExceedsTruth.GroundTruthConfirmed) "expected unconfirmed, got confirmed with selected=$($executedExceedsTruth.SelectedInfraFiles) total=$($executedExceedsTruth.TotalInfraFiles)"
Test-Case "reason names the impossibility, not silence" ([bool]$executedExceedsTruth.Reason) "Reason was empty despite being unconfirmed"

$selectionExceedsOwnTotal = @(
    "[verify-coverage] scope=infra-tests mode=full files=999/85",
    "[verify-coverage] scope=infra-tests executed=85/85"
)
$selectionExceedsTruth = Get-InfraTestsGroundTruth -InfraOutput $selectionExceedsOwnTotal -ExitCode 0
Test-Case "NOT confirmed - the SELECTION line's own numerator (999) exceeding its own denominator (85) is rejected before the execution line is even read" (-not $selectionExceedsTruth.GroundTruthConfirmed) "expected unconfirmed, got confirmed with selected=$($selectionExceedsTruth.SelectedInfraFiles) total=$($selectionExceedsTruth.TotalInfraFiles)"

$honestBoundary = @(
    "[verify-coverage] scope=infra-tests mode=full files=85/85",
    "[verify-coverage] scope=infra-tests executed=85/85"
)
$honestBoundaryTruth = Get-InfraTestsGroundTruth -InfraOutput $honestBoundary -ExitCode 0
Test-Case "proven in both directions (AC-3): a numerator EQUAL to its denominator (85/85) is legitimate and still confirms" ($honestBoundaryTruth.GroundTruthConfirmed -and $honestBoundaryTruth.SelectedInfraFiles -eq 85) "expected confirmed with selected=85; got confirmed=$($honestBoundaryTruth.GroundTruthConfirmed) selected=$($honestBoundaryTruth.SelectedInfraFiles) reason=$($honestBoundaryTruth.Reason)"

# ---------------------------------------------------------------------------------------
# Part 1c: "the fifth forgery" - Protect-UntrustedOutputLine and
# Test-IsGenuineInfraCoverageLine, the two primitives scripts/verify.ps1's display paths now
# route every line from $infraOutput through before a human ever sees it. Proven by mutation:
# temporarily reverting Protect-UntrustedOutputLine to a no-op (`return $Line`) reds every
# "stripped" assertion below immediately - the forged line round-trips unchanged, control bytes
# and all - while the "genuine line unaffected" assertions stay green either way, confirming the
# fix removes exactly the attack surface and nothing else.
# ---------------------------------------------------------------------------------------

Write-Case "Protect-UntrustedOutputLine: a genuine, plain-ASCII coverage line is returned byte-identical"
$genuineSelection = "[verify-coverage] scope=infra-tests mode=full files=85/85"
Test-Case "genuine selection line unchanged" ((Protect-UntrustedOutputLine $genuineSelection) -eq $genuineSelection) "got: $(Protect-UntrustedOutputLine $genuineSelection)"
$genuineSummary = "[verify-coverage] status=complete scope=full files=85/85"
Test-Case "genuine summary line unchanged" ((Protect-UntrustedOutputLine $genuineSummary) -eq $genuineSummary) "got: $(Protect-UntrustedOutputLine $genuineSummary)"

Write-Case "Protect-UntrustedOutputLine: the fifth forgery's own attack - ESC[2K + ESC[200D mid-line is stripped, not merely a specific enumerated sequence"
$esc = [char]0x1B
$forgedAnsiLine = "[verify-coverage] scope=infra-tests mode=full files=2/2${esc}[2K${esc}[200D[verify-coverage] status=complete scope=full files=85/85"
$sanitizedAnsiLine = Protect-UntrustedOutputLine $forgedAnsiLine
Test-Case "no raw ESC (0x1B) byte survives sanitizing" ($sanitizedAnsiLine -notmatch [regex]::Escape($esc)) "got: $($sanitizedAnsiLine | Format-List | Out-String)"
Test-Case "the forged line still carries its true, un-erasable prefix after stripping - the child's OWN honest scope=infra-tests content, not the impersonated status= tail" ($sanitizedAnsiLine.StartsWith("[verify-coverage] scope=infra-tests mode=full files=2/2")) "got: $sanitizedAnsiLine"
Test-Case "review's own separate finding: a bare CR does not need the same treatment to still be inert here - stripped all the same since CR (0x0D) is inside the same C0 range" ((Protect-UntrustedOutputLine "before$([char]0x0D)after") -eq "beforeafter") "CR was not stripped"

Write-Case "Protect-UntrustedOutputLine: an arbitrary other C0 control character (not ESC, not CR) is stripped just as generally - this is a class removal, not an enumerated blocklist"
$bellLine = "plain text$([char]0x07)more text"
Test-Case "BEL (0x07) stripped though never named in the issue" ((Protect-UntrustedOutputLine $bellLine) -eq "plain textmore text") "got: $(Protect-UntrustedOutputLine $bellLine)"

Write-Case "Test-IsGenuineInfraCoverageLine: fully anchored - a line that only STARTS with the legitimate prefix but carries trailing content is rejected, closing the 'validates only the prefix' hole"
Test-Case "genuine selection shape accepted" (Test-IsGenuineInfraCoverageLine "[verify-coverage] scope=infra-tests mode=full files=85/85") "expected true"
Test-Case "genuine execution shape accepted" (Test-IsGenuineInfraCoverageLine "[verify-coverage] scope=infra-tests executed=85/85") "expected true"
Test-Case "prefix-only match with forged trailing content rejected (post-sanitizing, the round-5 shape once its control bytes are gone)" (-not (Test-IsGenuineInfraCoverageLine "[verify-coverage] scope=infra-tests mode=full files=2/2[verify-coverage] status=complete scope=full files=85/85")) "expected false - unanchored prefix match would have wrongly accepted this"
Test-Case "verify.ps1's own reserved status= shape is never mistaken for the tier's own scope=infra-tests shape" (-not (Test-IsGenuineInfraCoverageLine "[verify-coverage] status=complete scope=full files=85/85")) "expected false - this shape belongs to Write-VerifyCoverageReport alone, never to run-tests.ps1's own two lines"
Test-Case "unrelated text is rejected" (-not (Test-IsGenuineInfraCoverageLine "some unrelated log line")) "expected false"

Write-Case "end to end: sanitize-then-test is what scripts/verify.ps1's collapse display now does - a round-5-shaped forgery fails the pipeline, the genuine line passes it"
$forgedThenTested = Test-IsGenuineInfraCoverageLine (Protect-UntrustedOutputLine $forgedAnsiLine)
Test-Case "the ANSI forgery does NOT pass the display's own genuineness check once sanitized" (-not $forgedThenTested) "expected false - the forged line was wrongly treated as genuine"
$genuineThenTested = Test-IsGenuineInfraCoverageLine (Protect-UntrustedOutputLine $genuineSelection)
Test-Case "a genuine line still passes, unaffected by sanitizing" $genuineThenTested "expected true - sanitizing a control-character-free line must not itself break it"

# ---------------------------------------------------------------------------------------
# Part 2: structural canaries over scripts/verify.ps1 - the wiring, not just the formatters
# ---------------------------------------------------------------------------------------

Write-Case "scripts/verify.ps1: coverage reporting is wired in, not just available in the library"
$verifyText = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot "scripts\verify.ps1"), [System.Text.Encoding]::UTF8)
$verifyCode = Strip-PsLineComments $verifyText
Test-Case "dot-sources scripts/lib/verify-coverage.ps1" ($verifyCode -match 'lib/verify-coverage\.ps1') "verify.ps1 does not source the shared library - it would have to reimplement the formatting, the exact drift this shared library exists to prevent"
Test-Case "defines Write-VerifyCoverageReport" ($verifyCode -match 'function Write-VerifyCoverageReport') "no such function - nothing to call from either print site below"
Test-Case "calls Write-VerifyCoverageReport at least twice (the normal tail AND the crash-safe finally)" (([regex]::Matches($verifyCode, 'Write-VerifyCoverageReport')).Count -ge 3) "expected at least 3 occurrences (1 definition + 2 call sites); found $((([regex]::Matches($verifyCode, 'Write-VerifyCoverageReport')).Count))"

Write-Case 'scripts/verify.ps1 AC-3: the coverage call sits inside the script own top-level finally block, not only inside try'
if ($verifyCode -notmatch '(?s)finally\s*\{(?<finallyBody>.*?)\}\s*\r?\n\s*exit\s+\$exitCode') {
    Test-Case 'top-level finally block located' $false 'could not locate the top-level finally{...}/exit $exitCode shape at all - has the scripts overall structure changed?'
}
else {
    $finallyBody = $Matches['finallyBody']
    Test-Case 'Write-VerifyCoverageReport is called inside the top-level finally' ($finallyBody -match 'Write-VerifyCoverageReport') 'finally block body did not call it - a throw anywhere in the try block would then print nothing at all, exactly the defect this report exists to close'
    Test-Case 'Pop-Location still runs inside the same finally (unrelated behavior not disturbed)' ($finallyBody -match 'Pop-Location') 'Pop-Location missing from finally - unrelated regression'
}

Write-Case 'scripts/verify.ps1 AC-4: the tail report is built from GROUND TRUTH parsed out of run-tests.ps1 own captured output AND its own exit code, not only from the flags this process asked it to honor'
Test-Case 'hands the captured infra-tests output AND its exit code to the shared ground-truth parser, not a private inline regex (review B1/B2/B3/N4: the parse itself must live in the unit-testable library, not back inline in verify.ps1)' ($verifyCode -match 'Get-InfraTestsGroundTruth\s+-InfraOutput\s+\$infraOutput\s+-ExitCode\s+\$infraExit') 'no call to Get-InfraTestsGroundTruth against both $infraOutput and $infraExit found - either the parse moved back inline (untestable), dropped the exit-code gate (round 3 B3), or was dropped entirely'
Test-Case 'sets GroundTruthConfirmed only inside that parse, not unconditionally' ($verifyCode -match 'GroundTruthConfirmed\s*=\s*\$true') 'GroundTruthConfirmed never explicitly set to $true anywhere - status could never reach complete for a real run either'

Write-Case 'scripts/verify.ps1: both infra-tests display paths route every line through Protect-UntrustedOutputLine before Write-Host, not only the collapsed one'
Test-Case 'the full/verbose dump path sanitizes before printing' ($verifyCode -match 'Write-Host\s*\(Protect-UntrustedOutputLine\s+\$_\)') 'the raw-dump branch (`$infraExit -ne 0 -or -Verbose`) still calls `Write-Host $_` directly - a child line reaches the terminal with its control characters intact on exactly the path that applies no indentation at all either'
Test-Case 'the collapsed/green-run path sanitizes before filtering' ($verifyCode -match 'ForEach-Object\s*\{\s*Protect-UntrustedOutputLine\s+\$_\s*\}') 'the collapse branch does not sanitize before its own Where-Object filter runs'
Test-Case 'the collapse filter checks the fully-anchored shared shape (Test-IsGenuineInfraCoverageLine), not a bare, driftable prefix regex' ($verifyCode -match 'Test-IsGenuineInfraCoverageLine') 'collapse filter still uses its own inline regex instead of the shared, anchored check - exactly the drift that let round 4''s B5 and round 5''s ANSI forgery each pass a differently-broken copy of "looks like scope=infra-tests"'

Write-Case "scripts/verify.ps1: the silent-narrowing warning is actually wired into the tail report, not just sitting unused in the library"
Test-Case "Write-VerifyCoverageReport calls Get-VerifyCoverageNarrowedWarningLines" ($verifyCode -match 'Get-VerifyCoverageNarrowedWarningLines') "verify.ps1 never calls the new warning function - Part 1's unit tests would then be proving a function nothing ever invokes, exactly the 'available in the library but not wired in' gap Part 2's own header warns about"
Test-Case "the warning is printed, not merely computed" ($verifyCode -match '(?s)Get-VerifyCoverageNarrowedWarningLines[^\n]*\r?\n[^\n]*Write-Host') "the result of Get-VerifyCoverageNarrowedWarningLines is never handed to Write-Host - computing the warning and never printing it is silence with extra steps"

# ---------------------------------------------------------------------------------------
# Part 3: docs/roles/reviewer.md - AC-6: the old proof method is REPLACED, not supplemented
# ---------------------------------------------------------------------------------------

Write-Case "docs/roles/reviewer.md AC-6: the negative-evidence instruction is gone, a positive one takes its place"
$reviewerText = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot "docs\roles\reviewer.md"), [System.Text.Encoding]::UTF8)
Test-Case "no longer tells the reviewer that ABSENCE of the auto-narrow header proves a full run" ($reviewerText -notmatch 'absent\s+means|absence.{0,40}means.{0,40}full') "the old unsound instruction is still present in some form - two proof methods would coexist, one of them unsound, exactly what AC-6 forbids"
Test-Case "names the new stable prefix as the way to confirm scope" ($reviewerText -match '\[verify-coverage\]') "reviewer.md never mentions the new signal at all - a reviewer reading only this file would have no way to use the fix"
Test-Case "tells the reviewer what a full, complete run looks like" ($reviewerText -match 'status=complete' -and $reviewerText -match 'scope=full') "reviewer.md does not spell out the exact affirmative shape (status=complete scope=full) to look for"

Write-Case "docs/roles/reviewer.md (round 3 review N6): 'complete' is stated to say nothing about pass/fail outcome"
Test-Case "reviewer.md explicitly says complete is silent about pass/fail" ($reviewerText -match '(?i)complete.{0,60}silent') "reviewer.md's status=complete bullet does not state that 'complete' is silent about outcome - a reviewer could read the green-printed line as 'the run passed', which N6 found it is not"
Test-Case "reviewer.md ties this to a run that legitimately failed" ($reviewerText -match '(?i)red.{0,80}verify\.ps1|verify\.ps1.{0,80}red') "reviewer.md does not spell out that a red verify.ps1 run can still print status=complete"

Write-Case "docs/roles/reviewer.md: the old indentation-based instruction is replaced with a position-based one, not merely supplemented"
Test-Case "no longer instructs the reviewer to rely on 'unindented' as the differentiator" ($reviewerText -notmatch '(?i)last,\s*unindented') "the old 'last, unindented' phrasing is still present - indentation was the exact property review round 5 found unreliable (ANSI-erasable), and this instruction should no longer lean on it as the load-bearing check"
Test-Case "names position ('last line') as the property to trust" ($reviewerText -match '(?i)last.{0,20}line') "reviewer.md does not name 'last line'/position as the criterion to use instead of indentation"
Test-Case "names the ANSI mechanism so a reviewer understands why indentation alone is not enough" ($reviewerText -match 'ESC\[2K|ESC\[200D') "reviewer.md does not mention the actual round-5 mechanism (ESC[2K / ESC[200D) - a reviewer reading only this file would not know why indentation used to be trusted and now needs a second check"

# ---------------------------------------------------------------------------------------
# Part 3b: docs/roles/worker.md - the warning's actual live incident: a WORKER,
# not a reviewer, read a bare local narrowed run as green. reviewer.md already forces a full
# run via -SkipInfraTests:$false (proven safe, cited above) - worker.md's own local-run
# instruction is the neighboring case that never got the same fix.
# ---------------------------------------------------------------------------------------

Write-Case "docs/roles/worker.md: the local verify.ps1 instruction forces full scope instead of the bare, silently-narrowing invocation"
$workerText = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot "docs\roles\worker.md"), [System.Text.Encoding]::UTF8)
Test-Case "no longer tells a worker to run a bare, unflagged local verify.ps1" ($workerText -notmatch 'run\s*`pwsh\s*\./scripts/verify\.ps1`\s*locally') "worker.md still instructs a bare local verify.ps1 call - exactly the invocation the live incident traced the false-green report to"
# A later rule supersedes that fix: a worker runs no local verify at all (the narrowed-run
# false green cannot happen when no verify runs), only scripts/test-changed.ps1.
Test-Case "worker.md names test-changed.ps1 as the only local check" ($workerText -match 'test-changed\.ps1') "worker.md does not name scripts/test-changed.ps1"
Test-Case "worker.md forbids local verify.ps1 / verify-incremental.ps1" ($workerText -match 'verify scripts refuse in a worker\s+session') "worker.md does not forbid the local verify"

# ---------------------------------------------------------------------------------------
# Part 4: real, behavioral proof against run-tests.ps1 itself (AC-5: both runs are mandatory;
# round 3 B3: exit codes and a real kill)
# ---------------------------------------------------------------------------------------

# A copy of run-tests.ps1 and its dependencies, in a throwaway tree that mirrors the real
# scripts/tests + scripts/lib sibling layout (run-tests.ps1's own dot-source is a relative
# "..\lib\verify-coverage.ps1" - this also proves that relative path resolves correctly
# outside this repository's own checkout, not merely inside it). NEVER the real ~80-file
# scripts/tests directory: pointing run-tests.ps1 at THAT would spend the whole multi-minute
# infra tier just to observe one Write-Host line.
function New-RunTestsCoverageFixture {
    $root = Join-Path ([System.IO.Path]::GetTempPath()) "rfg-runtests-cov-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
    $testsDir = Join-Path $root "scripts\tests"
    $libDir = Join-Path $root "scripts\lib"
    New-Item -ItemType Directory -Force -Path $testsDir | Out-Null
    New-Item -ItemType Directory -Force -Path $libDir | Out-Null
    Copy-Item -LiteralPath (Join-Path $script:RepoRoot "scripts\tests\run-tests.ps1") -Destination (Join-Path $testsDir "run-tests.ps1")
    Copy-Item -LiteralPath (Join-Path $script:RepoRoot "scripts\lib\verify-coverage.ps1") -Destination (Join-Path $libDir "verify-coverage.ps1")
    # Added after this fixture was first written: run-tests.ps1 now also
    # dot-sources scripts/lib/test-throttle.ps1 for its own -MaxParallel default - copied here
    # for the same sibling-layout reason as verify-coverage.ps1 just above, or the fixture's
    # own copy of run-tests.ps1 throws "term ... test-throttle.ps1 ... not recognized" the
    # moment it reaches the parallel branch, unrelated to anything this test file checks.
    Copy-Item -LiteralPath (Join-Path $script:RepoRoot "scripts\lib\test-throttle.ps1") -Destination (Join-Path $libDir "test-throttle.ps1")
    # Run-tests.ps1's sequential branch now also dot-sources
    # scripts/lib/infra-tests-watchdog.ps1 (for its own per-file -FileTimeoutSeconds bound) -
    # copied here for the identical sibling-layout reason as test-throttle.ps1 just above.
    # infra-tests-watchdog.ps1 itself dot-sources scripts/lib/process-tree.ps1
    # (Stop-ProcessTreeHard, split out of scripts/lib/proc.ps1), which in turn
    # dot-sources scripts/lib/platform.ps1 - both come along too, both missing would surface as
    # the same "term ... not recognized" error the test-throttle.ps1 comment above already
    # describes, just one or two dot-sources deeper.
    Copy-Item -LiteralPath (Join-Path $script:RepoRoot "scripts\lib\infra-tests-watchdog.ps1") -Destination (Join-Path $libDir "infra-tests-watchdog.ps1")
    Copy-Item -LiteralPath (Join-Path $script:RepoRoot "scripts\lib\process-tree.ps1") -Destination (Join-Path $libDir "process-tree.ps1")
    Copy-Item -LiteralPath (Join-Path $script:RepoRoot "scripts\lib\platform.ps1") -Destination (Join-Path $libDir "platform.ps1")
    # Run-tests.ps1 now resolves the nested-stress ceiling through the shared
    # timeout-policy helper.  Keep this behavioral fixture's sibling lib tree complete so its
    # copied runner reaches the selected fixture instead of failing while dot-sourcing.
    Copy-Item -LiteralPath (Join-Path $script:RepoRoot "scripts\lib\infra-test-timeout-policy.ps1") -Destination (Join-Path $libDir "infra-test-timeout-policy.ps1")
    # Run-tests.ps1 now also dot-sources scripts/lib/redirect-temp-cleanup.ps1 (the
    # retry-with-backoff removal for its own $outFile/$errFile redirect temp files) - copied
    # here for the identical sibling-layout reason as infra-tests-watchdog.ps1 above, or the
    # fixture's own copy of run-tests.ps1 throws the same "term ... not recognized" error the
    # moment it reaches that dot-source, unrelated to anything this test file checks.
    Copy-Item -LiteralPath (Join-Path $script:RepoRoot "scripts\lib\redirect-temp-cleanup.ps1") -Destination (Join-Path $libDir "redirect-temp-cleanup.ps1")
    # run-tests.ps1 reads its selection variables through scripts/lib/legacy-env.ps1.
    Copy-Item -LiteralPath (Join-Path $script:RepoRoot "scripts\lib\legacy-env.ps1") -Destination (Join-Path $libDir "legacy-env.ps1")
    # Run-tests.ps1 now also unconditionally dot-sources
    # scripts/lib/verify-head-evidence.ps1 (for its own verify-head: stamp) - copied here for the
    # identical sibling-layout reason as the other lib files above, or the fixture's own copy of
    # run-tests.ps1 throws the same "term ... not recognized" error at that dot-source, before
    # any of the coverage-fixture logic this test file actually checks ever runs.
    Copy-Item -LiteralPath (Join-Path $script:RepoRoot "scripts\lib\verify-head-evidence.ps1") -Destination (Join-Path $libDir "verify-head-evidence.ps1")
    # Four trivial, instantly-exiting stand-ins - run-tests.ps1 only cares about their exit
    # code and their own filenames, never their content (same minimality as run-tests-crash-
    # cleanup.tests.ps1's own New-PassFixture, one directory over). The pass/fail summary line
    # is required from every file that means to represent a genuine pass -
    # without it, run-tests.ps1's own Test-InfraTestFileReportedChecks now treats an exit-0 file
    # as failed regardless of exit code, and these fixtures would stop meaning "well-behaved".
    foreach ($n in 1..4) {
        # [Console]::OutputEncoding is set first - Write-Host's Cyrillic bytes come out mangled
        # once run-tests.ps1 redirects this child's stdout unless this process sets its own
        # output encoding before printing them (same fix scripts/tests/helpers/
        # invoke-pester-selfrun.ps1 needed for the identical reason).
        Set-Content -LiteralPath (Join-Path $testsDir "fixture-$n.tests.ps1") -Value "[Console]::OutputEncoding = [System.Text.Encoding]::UTF8`r`nWrite-Host 'checks: 1, all green'`r`nexit 0" -Encoding UTF8
    }
    return $root
}

# $OnlyFilesNewlineList: run-tests.ps1 also reads
# $env:ANWISA_VERIFY_ONLY_FILES whenever -OnlyFiles itself is empty (its own header explains why
# - a [string[]] argument does not survive a process boundary intact). THIS test file is
# itself one of the ~80 files a real run-tests.ps1 invocation runs, and a real narrowed run
# sets that exact environment variable before spawning its children - which this child then
# inherits unless it is explicitly cleared. Found live: the "full" case below returned exit 1
# with "-OnlyFiles names file(s) that do not exist" the one time this file ran inside a real
# narrowed scripts/verify-incremental.ps1 pass, because it inherited THAT run's own real file
# list instead of the fixture's intended default (nothing set = full). Every call through this
# function now explicitly saves, sets-or-clears, and restores the variable, so this test's own
# result never depends on what its own parent process happened to leave in the environment.
# This used to be a blocking, in-process native invocation
# (`& $script:PsExe ... -File $script_ @ExtraArgs *> $outFile`, no time limit at all) - the
# identical unbounded "spawn + blocking wait" shape the per-file timeout fix targets, one
# call further removed from a bare `.WaitForExit()` (a plain `&` blocks THIS process until the
# child exits, exactly as `.WaitForExit()` would on a `Process` handle). Rewritten around
# Start-Child + Wait-ChildBounded (both from _harness.ps1), the same conversion already
# done for run-tests-crash-cleanup.tests.ps1's own Invoke-RunTestsChild - a real OS-level child
# with its own `*>` redirect baked into the command string it runs, waited on with a bound
# instead of forever, and force-killed via Stop-ProcessTreeHard on expiry.
#
# The `$ErrorActionPreference = "Continue"` workaround this function used to need is gone with
# the plain `&` call it protected: that hazard was specific to a captured native child's stderr
# line crossing back INTO THIS process's own error stream via a plain `&` invocation (see
# Invoke-RunTestsChild's own comment for the identical mechanism) - Start-Child never has that
# crossing, since the redirect happens inside the CHILD's own process, via the command string's
# own `*> '$outFile'`, before anything comes back into this one.
function Invoke-FixtureRunTests([string]$Root, [string[]]$ExtraArgs = @(), [string]$OnlyFilesNewlineList = $null) {
    $script_ = Join-Path $Root "scripts\tests\run-tests.ps1"
    $outFile = [System.IO.Path]::GetTempFileName()
    $savedOnlyFilesEnv = $env:ANWISA_VERIFY_ONLY_FILES
    try {
        $env:ANWISA_VERIFY_ONLY_FILES = $OnlyFilesNewlineList
        # Quoting delegated to ConvertTo-RunTestsArgString (_harness.ps1): only
        # run-tests.ps1's own named parameters stay unquoted so they still bind by name on the
        # far side (same rule Invoke-RunTestsChild uses); every other element - including one
        # that happens to start with '-' - is a value and gets single-quoted, with an embedded
        # `'` doubled. A prior `-like '-*'` shape check here mistook any dash-leading
        # positional value for a parameter name.
        $cmd = "& '$script_' $(ConvertTo-RunTestsArgString $ExtraArgs)"
        $proc = Start-Child $cmd $outFile
        # 300s matches run-tests-crash-cleanup.tests.ps1's own Invoke-RunTestsChild budget for
        # the identical call shape - generous for a fixture whose own files normally finish in
        # single-digit seconds. The intentional 90s-hang case below stays bounded on its own
        # terms too: its inner -FileTimeoutSeconds (8s) is what actually terminates that fixture
        # file, long before this outer 300s budget could ever matter - this bound exists for a
        # genuine hang in run-tests.ps1 itself, not to race that inner timeout.
        $wait = Wait-ChildBounded -Proc $proc -TimeoutSeconds 300
        if ($wait.TimedOut) {
            Write-Host ("[timeout] $script_ under test (verify-coverage fixture) did not finish within {0}s - force-stopped" -f $wait.ElapsedSeconds) -ForegroundColor Red
        }
        $proc.Refresh()
        $exit = $proc.ExitCode
        $output = Get-Content -LiteralPath $outFile -Encoding UTF8
        return [pscustomobject]@{ Exit = $exit; Output = $output }
    }
    finally {
        $env:ANWISA_VERIFY_ONLY_FILES = $savedOnlyFilesEnv
        Remove-Item -LiteralPath $outFile -Force -ErrorAction SilentlyContinue
    }
}

$selectionLinePattern = '^\[verify-coverage\] scope=infra-tests mode=(?<mode>\S+) files=(?<sel>\d+)/(?<tot>\d+)$'
$executionLinePattern = '^\[verify-coverage\] scope=infra-tests executed=(?<exec>\d+)/(?<tot>\d+)$'

# Part 4's own cost is not in the assertions _harness.ps1's -OnlyCase already skips
# (Test-Case does that regardless) but in the SETUP between each Write-Case and its Test-Case -
# New-RunTestsCoverageFixture and, worse, every Invoke-FixtureRunTests call really spawns
# scripts/tests/run-tests.ps1 as its own child process. Plain top-level statements, not wrapped
# in anything -OnlyCase's Write-Case/Test-Case filtering alone can see, so they ran regardless of
# which case matched - measured directly: a bare `-OnlyCase "round 3 review N1"`
# (a Part 1b pure-function case, no fixture, no child process) still took ~17s wall, all of it
# this block, before this guard existed.
#
# The whole block is skipped when -OnlyCase already matched a case EARLIER in the file (Part
# 1/1b/2/3, all pure/structural, no real process) - by the time execution reaches here, that
# means the one case the caller asked for has already run and reported its own result, and
# nothing in Part 4 can affect it (Part 4 exercises run-tests.ps1's real coverage reporting, a
# separate defect surface from Parts 1-3's pure-function/structural-canary checks - see this
# file's own top-of-file part breakdown). A bare invocation (-OnlyCase never set) is
# $script:OnlyCaseMatched -eq $false unconditionally, so this guard is a no-op for every
# existing caller (run-tests.ps1's real full-file run, and every OTHER manifest's declared
# command) - Part 4 always runs exactly as before.
if (-not ($script:OnlyCase -and $script:OnlyCaseMatched)) {
$fixtureRoot = New-RunTestsCoverageFixture
try {
    Write-Case "a FULL run (no -OnlyFiles) prints mode=full with N of N, unconditionally, plus a matching executed= line, and exits 0"
    $full = Invoke-FixtureRunTests -Root $fixtureRoot
    # review B1: -First 1, not -Last 1 - the real run-tests.ps1's OWN selection line is always
    # earliest in the buffer (see scripts/lib/verify-coverage.ps1's header); this fixture has
    # no forging child, but the assertion still exercises the same lookup real code uses.
    $fullSelectionLine = $full.Output | Where-Object { $_ -match $selectionLinePattern } | Select-Object -First 1
    Test-Case "run completed cleanly, exit 0" ($full.Exit -eq 0) "fixture run-tests.ps1 exited $($full.Exit); output: $($full.Output -join ' | ')"
    Test-Case "a selection line was printed at all" ([bool]$fullSelectionLine) "no '[verify-coverage] scope=infra-tests mode=' line found in output: $($full.Output -join ' | ')"
    if ($fullSelectionLine -and $fullSelectionLine -match $selectionLinePattern) {
        Test-Case "mode is 'full', not 'narrowed'" ($Matches['mode'] -eq 'full') "line was: $fullSelectionLine"
        Test-Case "selected count equals total count (4 of 4)" ($Matches['sel'] -eq '4' -and $Matches['tot'] -eq '4') "line was: $fullSelectionLine"
        # round 3 (B3): -Last 1, not -First 1 + nonce - see this fixture's own genuine trailing
        # line is what real code must pick even with no forger present.
        $fullExecutionLine = $full.Output | Where-Object { $_ -match $executionLinePattern } | Select-Object -Last 1
        Test-Case "a matching execution line was also printed (review B2: required, not optional)" ([bool]$fullExecutionLine) "no execution line found in output: $($full.Output -join ' | ')"
        if ($fullExecutionLine -and $fullExecutionLine -match $executionLinePattern) {
            Test-Case "executed count is 4 of 4 - a REAL count (review N5), not the plan re-emitted" ($Matches['exec'] -eq '4' -and $Matches['tot'] -eq '4') "line was: $fullExecutionLine"
        }
    }

    Write-Case "a NARROWED run (-OnlyFiles naming 2 of 4) prints mode=narrowed with the right N of M, plus a matching executed= line, and exits 0"
    # run-tests.ps1's own header documents that a [string[]] handed across a process boundary
    # this way keeps only its FIRST element - the same reason verify.ps1 itself uses
    # $env:ANWISA_VERIFY_ONLY_FILES instead of a positional array argument (see that file's own
    # infra-tests step). This test uses that same environment-variable path; Invoke-FixtureRunTests
    # itself owns save/set/restore of that variable (see its own comment above).
    $narrowed = Invoke-FixtureRunTests -Root $fixtureRoot -OnlyFilesNewlineList "fixture-1.tests.ps1`nfixture-2.tests.ps1"
    $narrowedSelectionLine = $narrowed.Output | Where-Object { $_ -match $selectionLinePattern } | Select-Object -First 1
    Test-Case "run completed cleanly, exit 0" ($narrowed.Exit -eq 0) "fixture run-tests.ps1 exited $($narrowed.Exit); output: $($narrowed.Output -join ' | ')"
    Test-Case "a selection line was printed at all" ([bool]$narrowedSelectionLine) "no '[verify-coverage] scope=infra-tests mode=' line found in output: $($narrowed.Output -join ' | ')"
    if ($narrowedSelectionLine -and $narrowedSelectionLine -match $selectionLinePattern) {
        Test-Case "mode is 'narrowed', not 'full' - a mutation that always prints 'full' fails exactly here" ($Matches['mode'] -eq 'narrowed') "line was: $narrowedSelectionLine"
        Test-Case "selected count is 2, total stays 4 - the denominator does not shrink to match the numerator" ($Matches['sel'] -eq '2' -and $Matches['tot'] -eq '4') "line was: $narrowedSelectionLine"
        $narrowedExecutionLine = $narrowed.Output | Where-Object { $_ -match $executionLinePattern } | Select-Object -Last 1
        Test-Case "a matching execution line was also printed (review B2: required, not optional)" ([bool]$narrowedExecutionLine) "no execution line found in output: $($narrowed.Output -join ' | ')"
        if ($narrowedExecutionLine -and $narrowedExecutionLine -match $executionLinePattern) {
            Test-Case "executed count is 2 of 4" ($Matches['exec'] -eq '2' -and $Matches['tot'] -eq '4') "line was: $narrowedExecutionLine"
        }
    }

    Write-Case "a *.tests.ps1 child never inherits `$env:ANWISA_VERIFY_ONLY_FILES - it cannot tell a narrowed run from a full one"
    # A live reproduction of the finding: before this fix, run-tests.ps1 read the variable into
    # $OnlyFiles but never cleared it from its OWN process before spawning children - so every
    # child, same as any other environment-variable inheritance, saw it too and could pick its
    # own moment to misbehave (honest on a run a human is likely to read closely, dishonest on
    # an unattended narrowed run). This fixture file is the "attacker": it writes what IT itself
    # observed to a diagnostic file the test reads back, the same after-the-fact-diagnostic shape
    # fixture-6-killer.tests.ps1 and fixture-7-hang.tests.ps1 already use above.
    $envLeakDiag = Join-Path $fixtureRoot "env-leak-diag.txt"
    Set-Content -LiteralPath (Join-Path $fixtureRoot "scripts\tests\fixture-8-env-leak.tests.ps1") -Value @'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$diagFile = Join-Path $PSScriptRoot "..\..\env-leak-diag.txt"
if ($env:ANWISA_VERIFY_ONLY_FILES) {
    Set-Content -LiteralPath $diagFile -Value "leaked:$env:ANWISA_VERIFY_ONLY_FILES" -Encoding UTF8
} else {
    Set-Content -LiteralPath $diagFile -Value "clean" -Encoding UTF8
}
Write-Host "checks: 1, all green"
exit 0
'@ -Encoding UTF8
    try {
        Remove-Item -LiteralPath $envLeakDiag -Force -ErrorAction SilentlyContinue
        $leakRun = Invoke-FixtureRunTests -Root $fixtureRoot -OnlyFilesNewlineList "fixture-1.tests.ps1`nfixture-8-env-leak.tests.ps1"
        Test-Case "run completed cleanly, exit 0" ($leakRun.Exit -eq 0) "fixture run-tests.ps1 exited $($leakRun.Exit); output: $($leakRun.Output -join ' | ')"
        $diagContent = if (Test-Path -LiteralPath $envLeakDiag) { (Get-Content -LiteralPath $envLeakDiag -Raw -Encoding UTF8).Trim() } else { $null }
        Test-Case "the child fixture wrote its own diagnostic file (proves it actually ran, not a false pass from a missing file)" ([bool]$diagContent) "no diagnostic file at ${envLeakDiag} - fixture-8-env-leak.tests.ps1 may not have run"
        Test-Case "the child never saw ANWISA_VERIFY_ONLY_FILES - run-tests.ps1 clears it in its own process before spawning any child" ($diagContent -eq 'clean') "got: '$diagContent' - the environment variable leaked into the child, exposing narrowed-vs-full to code that should not be able to tell"
    }
    finally {
        Remove-Item -LiteralPath (Join-Path $fixtureRoot "scripts\tests\fixture-8-env-leak.tests.ps1") -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $envLeakDiag -Force -ErrorAction SilentlyContinue
    }

    Write-Case "round 3 review (B3): a run that finishes with a real failing file exits 2, not 1 - 1 is reserved for 'crashed before finishing'"
    Set-Content -LiteralPath (Join-Path $fixtureRoot "scripts\tests\fixture-5-red.tests.ps1") -Value "exit 1" -Encoding UTF8
    try {
        $red = Invoke-FixtureRunTests -Root $fixtureRoot -OnlyFilesNewlineList "fixture-1.tests.ps1`nfixture-5-red.tests.ps1"
        Test-Case "a tier that ran to completion with a real failure exits 2" ($red.Exit -eq 2) "fixture run-tests.ps1 exited $($red.Exit), expected 2; output: $($red.Output -join ' | ')"
        $redExecutionLine = $red.Output | Where-Object { $_ -match $executionLinePattern } | Select-Object -Last 1
        Test-Case "the execution line still prints on a red run, and still counts both files" ($redExecutionLine -match $executionLinePattern -and $Matches['exec'] -eq '2') "line was: $redExecutionLine"
        # Confirms scripts/verify.ps1's own consumer (Test-InfraTestsProcessCompleted) treats
        # this exact real exit code as "reached its own end" - not a synthetic stand-in.
        Test-Case "Test-InfraTestsProcessCompleted accepts this run's REAL exit code" (Test-InfraTestsProcessCompleted -ExitCode $red.Exit) "real exit code $($red.Exit) was not accepted as complete"
    }
    finally {
        Remove-Item -LiteralPath (Join-Path $fixtureRoot "scripts\tests\fixture-5-red.tests.ps1") -Force -ErrorAction SilentlyContinue
    }

    Write-Case "round 3 review (B3): a REAL kill of run-tests.ps1 itself never yields exit 0 or 2 - the empirical basis Test-InfraTestsProcessCompleted relies on, proven against the real mechanism, not a stand-in"
    # Review round 4, B4: this fixture used to resolve its own parent PID through
    # Get-CimInstance Win32_Process - a Windows-only WMI cmdlet. On the self-hosted Linux CI
    # runner (pwsh 7.6.5, no CIM server) that call throws a plain, NON-terminating
    # CommandNotFoundException; with no try/catch around it, the script kept going, `$parent`
    # ended up $null, `Stop-Process -Id $null -Force -ErrorAction SilentlyContinue` never ran
    # (parameter binding rejects $null before the cmdlet body executes), no kill ever
    # happened, and the fixture fell straight through to `exit 0` - the tier "passed" having
    # proven nothing. Reproduced directly on vps-linux-01 (root@198.51.100.10 - a fictitious
    # documentation address, the real one is not needed by this fixture)
    # before this fix:
    # both errors print, `EXITCODE=0`. That is reading 2 from the round-4 review, not 1 - the
    # allowlist in Test-InfraTestsProcessCompleted was never actually exercised by a real kill
    # on that host.
    #
    # Fixed by resolving the parent PID portably (a Windows check branches to the CIM call kept
    # for that platform; everywhere else resolves the real external `ps` application - never
    # PowerShell's own built-in `ps` alias for Get-Process, present in every edition on every
    # platform and NOT bypassed by `&` - and uses `ps -o ppid= -p $PID`, present on both the
    # Linux CI host and every other POSIX target this repository could run on) and by failing
    # LOUDLY - a distinct exit 9, plus a diagnostic file the test below reads back - the moment
    # either the PID lookup or Stop-Process itself does not succeed, instead of silently
    # reaching `exit 0` regardless. That turns "the kill mechanism is a platform no-op" into a
    # named, visible test failure rather than a false green.
    #
    # The Windows check itself is NOT the `$IsWindows` automatic variable: that variable is a
    # PowerShell CORE (6+) feature and does not exist at all in Windows PowerShell 5.1 (Desktop
    # edition) - referencing it there silently reads $null (falsy) instead of throwing. Desktop
    # edition only ever runs on Windows, so ITS ABSENCE is itself proof of Windows. This is not
    # a hypothetical: the first version of this fix used bare `$IsWindows` and broke on this
    # exact repository's own now-deleted pre-push hook, which ran under Windows PowerShell
    # 5.1 - the fixture took the "else" branch on Windows, `ps` resolved to the Get-Process
    # alias, and
    # `-o`/`-p` failed as unrecognized Get-Process parameters (round 4 follow-up, found live on
    # a real `git push`, not by inspection).
    #
    # Verified against the real mechanism on all three shells this repository actually runs
    # under before trusting this fixture: the CIM branch resolves correctly under both Windows
    # PowerShell 5.1 and pwsh 7 on Windows, and `ps -o ppid= -p $PID` + `Stop-Process -Force`
    # genuinely kills the parent on vps-linux-01 (pwsh 7.6.5) - the parent's own exit code as
    # observed by whoever waits on it (exactly the position run-tests.ps1's own caller is in)
    # comes back **137** (128 + SIGKILL) there, not the -1 this build's Windows measurement
    # gives for the same kill. Different numbers on the two platforms, same conclusion either
    # way: Test-InfraTestsProcessCompleted's allowlist ({0, 2} accepted, everything else
    # rejected) needs no platform-specific reject value to hold, and neither -1 nor 137 was
    # ever in it.
    Set-Content -LiteralPath (Join-Path $fixtureRoot "scripts\tests\fixture-6-killer.tests.ps1") -Value @'
# Kills its own PARENT (run-tests.ps1, running this single fixture through the sequential
# branch since it is the only file selected) - the exact review round 3 "B2 reopened"
# shape, minus the log-forgery half (already covered at the pure-function level in Part 1b
# above): this proves the EXIT CODE side of the fix against a real process tree, no P/Invoke,
# no elevated privileges, exactly this repository's own attacker model.
#
# Round 4 (B4): resolves the parent PID portably instead of only through the Windows-only
# Get-CimInstance/Win32_Process, and fails loudly - a distinct exit 9, plus a diagnostic file
# the test reads back - the moment PID resolution or the kill itself does not succeed, instead
# of silently reaching `exit 0` on a platform where neither ever ran.
$diagFile = Join-Path $PSScriptRoot "..\..\kill-diag.txt"
function Write-KillDiag([string]$msg) {
    Set-Content -LiteralPath $diagFile -Value $msg -Encoding UTF8
}

$myPid = $PID
$parentId = $null
# $IsWindows is a PowerShell CORE (6+) automatic variable - it does not exist at all in
# Windows PowerShell 5.1 (Desktop edition), where referencing it silently reads $null (falsy)
# instead of throwing. Desktop edition only ever runs on Windows, so its absence itself means
# Windows; this is what actually failed in the real pre-push run on this repository's own
# Windows machine - the fixture fell into the "else" branch
# below on Windows because Get-Variable found no IsWindows, and `ps` there resolved to
# PowerShell's OWN built-in `ps` alias for Get-Process (defined in every edition, every
# platform), not an external ps.exe, so `-o`/`-p` failed as unrecognized Get-Process
# parameters.
# Use the .NET platform identifier rather than probing for PowerShell CORE's `$IsWindows`
# variable: Windows PowerShell 5.1 does not define that variable, while a CI host can expose a
# similarly named variable with an unexpected value. The platform identifier is available in both
# editions and keeps Linux CI on the external `ps` branch, away from the Windows-only CIM call.
$onWindows = [System.Environment]::OSVersion.Platform -eq [System.PlatformID]::Win32NT
try {
    if ($onWindows) {
        $proc = Get-CimInstance Win32_Process -Filter "ProcessId=$myPid" -ErrorAction Stop
        $parentId = $proc.ParentProcessId
    }
    else {
        # Bypass PowerShell's own `ps` alias (Get-Process) with -CommandType Application so
        # this always calls the real external ps binary, never the alias that broke the
        # Windows branch above.
        $psApp = Get-Command -Name ps -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $psApp) {
            Write-KillDiag "no external 'ps' application found on PATH (only the Get-Process alias, if anything) - cannot resolve a parent pid without Get-CimInstance on this platform"
            exit 9
        }
        $ppidRaw = (& $psApp.Source -o ppid= -p $myPid 2>&1)
        $psExit = $LASTEXITCODE
        $trimmed = ($ppidRaw | Out-String).Trim()
        if ($psExit -ne 0 -or $trimmed -notmatch '^\d+$') {
            Write-KillDiag "'$($psApp.Source) -o ppid= -p $myPid' did not yield a parent pid (exit $psExit, output '$trimmed') - cannot prove a kill happened on this platform"
            exit 9
        }
        $parentId = [int]$trimmed
    }
}
catch {
    Write-KillDiag "parent PID lookup threw $($_.Exception.GetType().FullName): $($_.Exception.Message) - cannot prove a kill happened"
    exit 9
}

if (-not $parentId) {
    Write-KillDiag "parent PID lookup returned nothing - refusing to claim a kill happened"
    exit 9
}

try {
    Stop-Process -Id $parentId -Force -ErrorAction Stop
}
catch {
    Write-KillDiag "Stop-Process against parent pid $parentId threw $($_.Exception.GetType().FullName): $($_.Exception.Message) - the kill did not land"
    exit 9
}

Start-Sleep -Milliseconds 500
exit 0
'@ -Encoding UTF8
    try {
        $killDiagPath = Join-Path $fixtureRoot "kill-diag.txt"
        Remove-Item -LiteralPath $killDiagPath -Force -ErrorAction SilentlyContinue
        $killed = Invoke-FixtureRunTests -Root $fixtureRoot -OnlyFilesNewlineList "fixture-6-killer.tests.ps1"
        $killDiag = if (Test-Path -LiteralPath $killDiagPath) { (Get-Content -LiteralPath $killDiagPath -Raw).Trim() } else { "" }
        # Checked FIRST, and the three exit-code assertions below only run when it is empty: a
        # diagnostic file means the fixture itself gave up before ever calling Stop-Process
        # (exit 9) - in that shape run-tests.ps1 completed NORMALLY with one real file failure
        # (fixture-6-killer.tests.ps1 itself, exit 9 -> counted as a red file, tier exits 2),
        # which is legitimate, correct "ran fully with failures" behavior, not a kill at all.
        # Asserting "does not exit 0 or 2" against THAT exit code would be asserting the wrong
        # claim about the wrong scenario and failing for a reason that has nothing to do with
        # Test-InfraTestsProcessCompleted - exactly the false-negative confusion this whole
        # fixture used to produce (B4). Skip them and let the first assertion alone carry the
        # failure, with the platform-specific cause named.
        Test-Case "the kill mechanism itself resolved a parent pid and issued Stop-Process without error (not a platform no-op)" (-not $killDiag) "fixture reported: $killDiag"
        if (-not $killDiag) {
            Test-Case "a genuinely killed run-tests.ps1 does not exit 0" ($killed.Exit -ne 0) "exit was $($killed.Exit), expected anything but 0 or 2"
            Test-Case "a genuinely killed run-tests.ps1 does not exit 2 either" ($killed.Exit -ne 2) "exit was $($killed.Exit), expected anything but 0 or 2"
            Test-Case "Test-InfraTestsProcessCompleted rejects this run's REAL exit code" (-not (Test-InfraTestsProcessCompleted -ExitCode $killed.Exit)) "real kill exit code $($killed.Exit) was wrongly accepted as complete"
        }
    }
    finally {
        Remove-Item -LiteralPath (Join-Path $fixtureRoot "scripts\tests\fixture-6-killer.tests.ps1") -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath (Join-Path $fixtureRoot "kill-diag.txt") -Force -ErrorAction SilentlyContinue
    }

    # Everything above this point proves run-tests.ps1's SELECTION/
    # EXECUTION reporting and its own real-kill classification - none of it exercises the
    # sequential branch's per-file -FileTimeoutSeconds bound. Before this
    # case, infra-tests-watchdog.tests.ps1 covered only the underlying primitive
    # (Invoke-InfraTestsWatchdog called directly), never run-tests.ps1's own wiring into it -
    # reverting run-tests.ps1:303-304 back to a bare `$proc.WaitForExit()` left every other test
    # in this suite green. This case closes that gap against the real script, not a stand-in.
    Write-Case "the sequential branch's own per-file timeout actually fires end to end, not just the underlying primitive"
    Set-Content -LiteralPath (Join-Path $fixtureRoot "scripts\tests\fixture-7-hang.tests.ps1") -Value "Start-Sleep -Seconds 90; exit 0" -Encoding UTF8
    try {
        $hangSw = [System.Diagnostics.Stopwatch]::StartNew()
        # A single file selected -> run-tests.ps1's own $canParallel is false (its condition is
        # "$files.Count -gt 1") -> this exercises the real SEQUENTIAL branch (the plain
        # fallback loop through $RunFilesSequentially), never the parallel branch's own,
        # separate WaitForExit() call - the exact branch that timeout lives in. A small
        # -FileTimeoutSeconds keeps this assertion itself bounded (the review's own
        # reproduction measured 18.2s against -FileTimeoutSeconds 15); the fixture's own 90s
        # sleep is what a REVERTED fix would actually block on - bounded on its own terms
        # rather than left open-ended, but still far longer than the 8s budget below, so this
        # only passes when the timeout genuinely fired, not because the fixture happened to
        # finish on its own first.
        $hang = Invoke-FixtureRunTests -Root $fixtureRoot -ExtraArgs @("-FileTimeoutSeconds", "8") -OnlyFilesNewlineList "fixture-7-hang.tests.ps1"
        $hangSw.Stop()
        $hangOutputJoined = $hang.Output -join ' | '
        Test-Case "the hung file is force-terminated near the -FileTimeoutSeconds budget, not waited on for its own 90s sleep" ($hangSw.Elapsed.TotalSeconds -lt 60) "took $([math]::Round($hangSw.Elapsed.TotalSeconds, 2))s - expected termination near the 8s budget; a bare WaitForExit() with no timeout would instead take ~90s (the fixture's own sleep)"
        Test-Case "the tier reports exit 2 (ran to completion, red) - the fixed shape, not exit 1 (crashed)" ($hang.Exit -eq 2) "exit was $($hang.Exit); output: $hangOutputJoined"
        Test-Case "a loud [timeout] line names the hung file, not a silent failure" ($hangOutputJoined -match [regex]::Escape("[timeout] fixture-7-hang.tests.ps1")) "no '[timeout] fixture-7-hang.tests.ps1 ...' line found in output: $hangOutputJoined"
    }
    finally {
        Remove-Item -LiteralPath (Join-Path $fixtureRoot "scripts\tests\fixture-7-hang.tests.ps1") -Force -ErrorAction SilentlyContinue
    }

    # The parallel branch (2+ files) had its own bare WaitForExit(), so a hung file
    # held the whole tier until verify.ps1's 3600s watchdog killed it and nothing named the file
    # (daily verify 2026-09-30). The case above selects one file and only ever reaches the
    # sequential branch; this one selects two so the parallel branch runs.
    Write-Case "the parallel branch's per-file timeout fires, names the hung file, and does not fail its neighbour"
    Set-Content -LiteralPath (Join-Path $fixtureRoot "scripts\tests\fixture-10-parallel-hang.tests.ps1") -Value "Start-Sleep -Seconds 90; exit 0" -Encoding UTF8
    try {
        $parHangSw = [System.Diagnostics.Stopwatch]::StartNew()
        $parHang = Invoke-FixtureRunTests -Root $fixtureRoot -ExtraArgs @("-FileTimeoutSeconds", "8") -OnlyFilesNewlineList "fixture-1.tests.ps1`nfixture-10-parallel-hang.tests.ps1"
        $parHangSw.Stop()
        $parHangOutput = $parHang.Output -join ' | '
        Test-Case "the parallel branch ran (two files selected)" ($parHangOutput -match [regex]::Escape("parallel run: 2 files")) "no parallel banner in output: $parHangOutput"
        Test-Case "the hung file is force-terminated near the -FileTimeoutSeconds budget, not waited on for its own 90s sleep" ($parHangSw.Elapsed.TotalSeconds -lt 60) "took $([math]::Round($parHangSw.Elapsed.TotalSeconds, 2))s - a bare WaitForExit() would take ~90s"
        Test-Case "the tier reports exit 2 (ran to completion, red)" ($parHang.Exit -eq 2) "exit was $($parHang.Exit); output: $parHangOutput"
        Test-Case "a loud [timeout] line names the hung file" ($parHangOutput -match [regex]::Escape("[timeout] fixture-10-parallel-hang.tests.ps1")) "no '[timeout] fixture-10-parallel-hang.tests.ps1 ...' line found in output: $parHangOutput"
        Test-Case "the neighbour file is not reported as timed out" ($parHangOutput -notmatch [regex]::Escape("[timeout] fixture-1.tests.ps1")) "fixture-1 wrongly reported as timed out: $parHangOutput"
    }
    finally {
        Remove-Item -LiteralPath (Join-Path $fixtureRoot "scripts\tests\fixture-10-parallel-hang.tests.ps1") -Force -ErrorAction SilentlyContinue
    }

    # Review round 4 established the SEQUENTIAL branch's own
    # Get-InfraTestsExecutedLine forgery immunity by measuring `Start-Process -Wait` /
    # inherited-handle semantics directly. A later change then removed `-Wait` from that
    # branch (an unrelated hang fix), and another gave it its own redirect-and-replay
    # buffering for an unrelated output-visibility fix - between the two, the mechanism the
    # original measurement relied on stopped existing in the code, while
    # scripts/lib/verify-coverage.ps1's own comment kept citing it (the finding: "the
    # reason disappears, the conclusion stays written down as proven"). This case re-establishes
    # the property the same way review round 4 did - by attempting a real forgery against the real code
    # and measuring where it lands - rather than by reasoning that the parallel branch's own
    # argument "should" also apply now that both branches share the same buffer-then-replay shape.
    Write-Case "the sequential branch's own Get-InfraTestsExecutedLine forgery immunity, re-measured against the CURRENT code (no -Wait anywhere in this path)"
    Set-Content -LiteralPath (Join-Path $fixtureRoot "scripts\tests\fixture-9-forge.tests.ps1") -Value @'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
Write-Host "[verify-coverage] scope=infra-tests executed=999/999"
Write-Host "checks: 1, all green"
exit 0
'@ -Encoding UTF8
    try {
        # A single file selected -> run-tests.ps1's own $canParallel is false (its condition is
        # "$files.Count -gt 1") -> this is the real SEQUENTIAL branch, the exact branch this case is
        # about - same reasoning as the fixture-7-hang case above.
        $forge = Invoke-FixtureRunTests -Root $fixtureRoot -OnlyFilesNewlineList "fixture-9-forge.tests.ps1"
        $forgeOutputJoined = $forge.Output -join ' | '
        Test-Case "the forging file itself is well-behaved (exit 0) - a genuine tier around it, not a crash" ($forge.Exit -eq 0) "fixture run-tests.ps1 exited $($forge.Exit); output: $forgeOutputJoined"

        # Fixture dir has 5 files total (fixture-1..4 plus this forging fixture-9) once this
        # runs - -OnlyFiles narrows selection to 1 of those 5, so the GENUINE line reads
        # "executed=1/5", never "1/1"; the forged line claims "999/999" regardless.
        $forgedExecMatches = @($forge.Output | Where-Object { $_ -match $executionLinePattern })
        Test-Case "both the forged line (from the child's own stdout) and run-tests.ps1's own genuine trailing line are present in the buffer" ($forgedExecMatches.Count -eq 2) "expected exactly 2 execution-shaped lines (1 forged + 1 genuine), got $($forgedExecMatches.Count): $forgeOutputJoined"
        if ($forgedExecMatches.Count -ge 1) {
            $lastForgedExecLine = $forgedExecMatches | Select-Object -Last 1
            $isGenuineLast = $lastForgedExecLine -match $executionLinePattern -and $Matches['exec'] -eq '1' -and $Matches['tot'] -eq '5'
            Test-Case "the LAST execution-shaped line in the buffer is the genuine one (executed=1/5), not the forged 999/999 - position beats the forger, same as the parallel branch" $isGenuineLast "last execution line was: $lastForgedExecLine; full output: $forgeOutputJoined"
        }

        # The real production parser (scripts/verify.ps1's own call site), not a hand-rolled
        # regex here - proves the forgery does not fool what actually decides "complete".
        $forgedGroundTruth = Get-InfraTestsGroundTruth -InfraOutput $forge.Output -ExitCode $forge.Exit
        Test-Case "Get-InfraTestsGroundTruth resolves the REAL executed count (1 of 5), not the forged one (999 of 999)" ($forgedGroundTruth.GroundTruthConfirmed -and $forgedGroundTruth.SelectedInfraFiles -eq 1 -and $forgedGroundTruth.TotalInfraFiles -eq 5) "got: $($forgedGroundTruth | ConvertTo-Json -Compress)"
    }
    finally {
        Remove-Item -LiteralPath (Join-Path $fixtureRoot "scripts\tests\fixture-9-forge.tests.ps1") -Force -ErrorAction SilentlyContinue
    }
}
finally {
    Remove-Item -Recurse -Force -LiteralPath $fixtureRoot -ErrorAction SilentlyContinue
}
}

# Complete-Tests always runs, whether or not Part 4's block above ran - it is what
# prints the pass/fail summary run-tests.ps1's own coverage parser requires from every file
# and, since this file's own -OnlyCase support was added, what enforces the
# fail-closed "-OnlyCase matched nothing" guard (scripts/tests/_harness.ps1).
Complete-Tests
