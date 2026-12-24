# Coverage reporting for scripts/verify.ps1's infra-tests tier.
#
# The defect this file exists to close: scripts/verify.ps1's own auto-narrowing
# printed a header ONLY when narrowing actually triggered - a full run printed nothing at all
# about its own scope. "I ran the full suite" was therefore provable only by the ABSENCE of a
# line, and absence cannot be told apart from "the line was there and got lost in a redirect",
# from "the run crashed before it could print anything at all" (a crash on entry
# into the tier, before even the header), or from "the reviewer grepped the wrong exact wording"
# (three different greps for "718" in one day, one of them - a bare
# "718" - false-matching "... (66718 chars)" in an unrelated line).
#
# The review of this file (all three findings reproduced live): the first two versions were
# themselves forgeable from INSIDE the run they were supposed to describe.
#   - B1 (round 1): scripts/verify.ps1 used to read the coverage line back with
#     `Select-Object -Last 1` over the tier's WHOLE captured output - and scripts/tests/
#     run-tests.ps1 re-prints every child *.tests.ps1 file's own stdout verbatim into that same
#     buffer, AFTER its own line. A two-line test file printing the exact same `[verify-coverage]
#     scope=infra-tests mode=full files=999/999` shape therefore always won the `-Last 1` pick,
#     on a green exit code, having actually run 2 of 88 files.
#   - B2 (round 1): `GroundTruthConfirmed` used to be set from the SAME single line, which
#     run-tests.ps1 prints BEFORE running a single file - so a tier killed one hundred
#     milliseconds later (a hang someone `Stop-Process -Force`s, Ctrl-C, an OOM, a crash
#     recurring inside a file instead of on entry) still left that one line sitting in the
#     buffer, and the tail still claimed "complete".
#   - B3 (round 2 fix, broken by round 3 review): round 2 closed B1/B2 by requiring a SECOND
#     "execution" line, printed only after run-tests.ps1's own loop returns, tied to the
#     selection line by a per-run nonce ("generated inside run-tests.ps1's own process and never
#     written to an environment variable, a file, or anywhere else a child could read it" - this
#     file's own claim, and it was false). scripts/verify.ps1 itself streams run-tests.ps1's live
#     combined output into a `[System.IO.Path]::GetTempFileName()` file (see that file's
#     infra-tests step) WHILE the tier is still running, and a plain PowerShell `*.tests.ps1`
#     child - no P/Invoke, no elevated privileges, nothing this repository's own attacker model
#     rules out - can open that same file with `FileShare::ReadWrite` straight through the
#     writer's own lock, read the nonce back out, and print a forged execution line carrying it.
#     Worse, that forged line can be timed to appear BEFORE run-tests.ps1's own genuine one in
#     the buffer (round 3's "nonce theft, green exit code" attack), or the child can steal the
#     nonce and then kill run-tests.ps1 itself before it ever reaches its own execution line at
#     all (round 3's "B2 reopened" attack) - a secret that a same-user, no-privilege process can
#     always read is not a secret, whatever it is called.
#
# The round-3 review's own direction is what this version implements: stop trying to keep a
# value hidden from a process that structurally cannot be kept out, and rely instead on two
# things that cannot be forged BY CONSTRUCTION, not by secrecy:
#   1. Order within run-tests.ps1's own trusted stdout stream. The SELECTION line is printed
#      before a single child starts (still matched `-First 1`, unchanged from round 2 - nothing
#      can ever be earlier than it). The EXECUTION line is printed only after run-tests.ps1's own
#      loop over every child has returned - which, in the parallel branch, is also only after
#      every child's own captured stdout has already been replayed into the buffer (see the
#      "== parallel run" section of scripts/tests/run-tests.ps1). So the GENUINE execution line
#      is always the LAST line of its shape in a run that actually reaches it, and a forged copy
#      printed by a child's own stdout (round 3's N1 attack: the forged line rides in during that
#      same replay, earlier than run-tests.ps1's own trailing print) can never be later than it.
#      Matched with `-Last 1` below, no nonce required - the ordering alone is what the round-3
#      review confirmed already held up against everything it tried once applied to this line.
#   2. run-tests.ps1's OWN EXIT CODE, read by scripts/verify.ps1 as the return value of a process
#      it started and waited on. No child of that process - forged log content, direct writes to
#      a shared temp file, or anything else run purely as PowerShell in a `*.tests.ps1` file - can
#      set the exit code its OWN parent hands back to ITS caller; that value comes from the OS,
#      not from anything a child can write. run-tests.ps1 now uses exactly two `exit` statements
#      for a run that reaches its own end - `exit 0` (every file green) and `exit 2` (every file
#      ran, at least one red) - see Test-InfraTestsProcessCompleted below. Anything else - a crash
#      inside run-tests.ps1 before either statement, or a forceful kill of the process - is "did
#      not finish", regardless of what the captured log claims. This is what closes round 3's
#      B2-reopened attack: killing the tier can no longer be dressed up as `status=complete`,
#      because completion is no longer read from content the kill can also tamper with.
#
#      The function below is an ALLOWLIST (0 and 2 accepted, everything else rejected) precisely
#      so it needs no specific reject value to hold - which matters, because those values are
#      facts of one build, not universal constants. Measured directly: on this repository's own
#      Windows build, an uncaught PowerShell error under `pwsh -File` exits 1 and
#      `Stop-Process -Force` exits -1; on the self-hosted Linux CI runner (verify lane; then `vps-linux-01`, today
#      `vps-linux-03-anwisa` - scripts/tests/verify-coverage.tests.ps1's fixture-6-killer,
#      review round 4's B4),
#      the SAME `Stop-Process -Force` kill instead yields **137** (128 + SIGKILL, the POSIX
#      convention for a signal-terminated process) - a different number, same conclusion, because
#      neither host's kill code was ever in {0, 2}. Do not read -1 or 1 as portable facts about
#      "a kill" or "a crash" in general; read them as this build's own illustration of the
#      allowlist design, and re-measure before citing either number for a host this file has not
#      actually been run on.
#
# Extracted into its own file, not left inline in scripts/verify.ps1 or scripts/tests/
# run-tests.ps1, so the pure formatting/decision functions below are unit-testable directly
# (scripts/tests/verify-coverage.tests.ps1) without paying for a real ~7-30 minute verify.ps1
# run or spawning real *.tests.ps1 child processes just to see what one Write-Host line looks
# like.
#
# Three distinct line shapes, all under the same stable "[verify-coverage]" prefix - a token
# this repository does not otherwise write to its own output anywhere, unlike a bare issue
# number, which collides with unrelated text (see "66718 chars" above). key=value pairs after
# the prefix are grep-able without needing to know an exact sentence:
#
#   Get-InfraTestsCoverageLine   - scripts/tests/run-tests.ps1's OWN statement of what it is
#                                 ABOUT to run, printed unconditionally (full, narrowed, or -
#                                 verify.ps1's own skip branch, which never calls this file at
#                                 all - see verify.ps1's own comment there) in every branch, not
#                                 only when narrowing happened (AC-1), before a single test file
#                                 starts.
#   Get-InfraTestsExecutedLine  - scripts/tests/run-tests.ps1's OWN statement that its loop over
#                                 every selected file has returned, printed exactly once, after
#                                 that loop (and, in the parallel branch, after every child's own
#                                 captured stdout has already been replayed) - the structurally
#                                 LAST line of its shape in the buffer of a run that reaches it,
#                                 which is what Get-InfraTestsGroundTruth's `-Last 1` match below
#                                 relies on (round 3 review, closing B3/N1) - the one line a
#                                 killed tier can never reach at all, genuine or forged.
#   Get-VerifyCoverageSummaryLine - scripts/verify.ps1's OWN final word on its own run, printed
#                                 at the true tail of a normal run AND, unconditionally, from
#                                 its own top-level `finally` (AC-3) - so a throw anywhere above
#                                 it (Resolve-Pwsh7, any canon gate, the infra-tests step
#                                 itself) still leaves the tail carrying an honest verdict.
#                                 "complete" is asserted only once scripts/verify.ps1 has READ
#                                 BACK run-tests.ps1's own two lines from its captured output
#                                 AND confirmed, from run-tests.ps1's own EXIT CODE (unforgeable
#                                 by any child - see Test-InfraTestsProcessCompleted below), that
#                                 the process actually reached its own end - never derived from
#                                 what verify.ps1 itself asked run-tests.ps1 to do (AC-4): a
#                                 caller's request is a plan, not a report, and round 3's review
#                                 showed that log content alone, however it's ordered, is not
#                                 enough either once a child can write into the same buffer.
#
# "The fifth forgery": review round 5 (verdict APPROVED at ed42252, filed forward rather than
# left to dissolve into a green verdict) found a fifth way to fake the tail signal, distinct
# from B1/B2/B3/N1/B5 above - all of which are about
# WHICH line wins a `-First`/`-Last` pick, or WHICH filter a line passes. This one is about what
# a HUMAN (or a naive, unanchored grep) sees once a line is already on screen. Round 4's B5 fix
# made scripts/verify.ps1's own collapse display indent every run-tests.ps1-owned line it echoes
# by exactly two spaces, and docs/roles/reviewer.md tells a reviewer the genuine tail verdict is
# the "last, UNINDENTED" `[verify-coverage]` line - indentation as the human-facing
# differentiator. The round-5 review named the flaw precisely: indentation is not a structural
# property of WHERE a line came from, it is two literal space characters at the front of a
# string, and a terminal that renders ANSI control sequences does not care where in the string
# those characters sit. A child *.tests.ps1 file's own stdout - un-sanitized, verbatim, all the
# way into `Write-Host "  $_"` below - can carry `ESC[2K` (erase the current terminal line) and
# `ESC[200D` (cursor back to column 0) partway through its own text; on an actual terminal this
# repaints the row in place, visually erasing the leading indent scripts/verify.ps1 just wrote,
# and the line renders unindented even though it is still, in the raw captured bytes, prefixed
# by "  ". The review also separately confirmed a plain `\r` does NOT reproduce this - `\r`
# alone does not erase what was already written on the line, only relocates the cursor, so
# whatever printed before it remains visible; `ESC[2K` genuinely erases it first. The candidate
# the review named as the one property that IS structural: POSITION - scripts/verify.ps1's own
# genuine tail verdict (Write-VerifyCoverageReport, called only by verify.ps1 itself) is
# necessarily the LAST `[verify-coverage]`-shaped content this process ever writes, because
# nothing in $infraOutput's own display (below) executes after it - a child's own escape
# sequences can repaint ITS OWN already-printed row, but cannot reach forward in time to alter
# rows verify.ps1 has not written yet. What breaks position as a working defense today is not
# the position claim itself but that nothing here currently ENFORCES it: the collapse filter a
# few dozen lines below in scripts/verify.ps1 matches on a bare PREFIX
# (`^\[verify-coverage\] scope=infra-tests `, no trailing `$`), so a child line that opens with
# that legitimate prefix and then, past it, carries `ESC[2K`/`ESC[200D` plus fabricated
# `status=complete ...` text still passes the filter and reaches the terminal, unindented once
# rendered - and the OTHER display path (the full, unfiltered dump on a red run or -Verbose,
# a few lines further below) applies no filter and no indentation at all, so it needed no ANSI
# trick to begin with. Per the issue's own explicit instruction, the fix here is NOT "also
# reject ESC[2K and ESC[200D" - that is the sixth entry in a list that has already failed to
# converge five times running, and a seventh escape sequence achieving the same repaint would
# reopen the identical hole tomorrow. The fix instead is origin-based: NONE of
# Get-InfraTestsCoverageLine, Get-InfraTestsExecutedLine, or Get-VerifyCoverageSummaryLine (the
# only three call sites that may ever legitimately produce a "[verify-coverage]" line) contains
# anything capable of emitting a control character - each is a plain `-f` format of a
# ValidateSet string plus integers. A line pulled from $infraOutput - untrusted by construction,
# since it is run-tests.ps1's own captured stdout+stderr with every child file's output folded
# in - that carries ANY control character (not "ESC[2K in particular": the entire C0 range plus
# DEL, whatever escape grammar a future variant uses) is, BY CONSTRUCTION, not one of those three
# genuine lines, independent of what printable text surrounds it or what an ANSI-aware terminal
# would have rendered it as. Protect-UntrustedOutputLine below strips that whole character class
# from every line before scripts/verify.ps1 ever hands it to Write-Host, in both display paths -
# restoring both differentiators at once: a stripped line cannot repaint its own indentation away
# (nothing left in it that a terminal interprets as a cursor/erase command), and cannot forge a
# `status=` line invisible for the same reason. Test-IsGenuineInfraCoverageLine and the two
# pattern constants beneath it close the SEPARATE, narrower hole the issue names in the same
# breath - "the filter validates only the prefix of the line" - by giving the collapse display in
# scripts/verify.ps1 the exact same fully-anchored ($-terminated) shapes
# Get-InfraTestsGroundTruth already parses with, instead of the collapse filter keeping its own
# looser, prefix-only copy that this round's review is the second one to find forgeable (round 4's
# B5 was the first, over a different mechanism). Sanitization and anchoring are independent
# defenses - either alone already closes this round's concrete attack - kept together because
# they close two different failure descriptions (an unanchored TEXT filter, and an untrusted
# CHARACTER class) that happened to combine into one exploit.

# Strips every ASCII C0 control character (0x00-0x1F) and DEL (0x7F) from a line before it is
# ever handed to Write-Host. Origin-based, not an enumeration of specific escape sequences (see this
# file's header above): genuine
# "[verify-coverage]"-prefixed output never contains one of these characters at all, so removing
# the whole class costs nothing on a genuine line and neutralizes every ANSI/cursor-control
# forgery built from it, known or not yet discovered, without this function needing to know which
# specific sequence a future round finds.
function Protect-UntrustedOutputLine {
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Line
    )
    return [regex]::Replace($Line, '[\x00-\x1F\x7F]', '')
}

# The two exact shapes run-tests.ps1 itself may legitimately print (Get-InfraTestsCoverageLine's
# and Get-InfraTestsExecutedLine's own `-f` output) - fully anchored at both ends, kept in one
# place so scripts/verify.ps1's human-facing collapse display (Test-IsGenuineInfraCoverageLine
# below) tests a line against the SAME patterns Get-InfraTestsGroundTruth parses with, rather
# than keeping its own looser, prefix-only copy - exactly the drift that let round 5's forgery
# pass a filter that checked only where a line STARTED, never what followed.
#
# `tiered` is the THIRD legal mode, and the reason it had to exist: with the layer
# manifest (scripts/test-layers.json) the required `verify` check runs the `pr` layer, which is
# deliberately less than everything. Reporting that as `full` would make the gate lie about its
# own completeness - the exact self-undermining this line is here to prevent -
# and reporting it as `narrowed` would make docs/roles/reviewer.md reject every PR, because
# `narrowed` means "incomplete by accident of your diff" and is a standing reason to refuse a
# verdict. `tiered` means "incomplete BY POLICY, the same set for every PR", and carries the
# composition (`deferred=N` on the summary line below) so a reader can check that the whole `pr`
# layer did run: executed + deferred == total.
$script:InfraCoverageSelectionPattern = '^\[verify-coverage\] scope=infra-tests mode=(?<mode>full|narrowed|tiered) files=(?<sel>\d+)/(?<tot>\d+)$'
$script:InfraCoverageExecutionPattern = '^\[verify-coverage\] scope=infra-tests executed=(?<exec>\d+)/(?<tot>\d+)$'

# Whether an (already-sanitized, per Protect-UntrustedOutputLine above) line is one of
# run-tests.ps1's own two genuine coverage-shaped lines - used by scripts/verify.ps1's collapse
# display to decide what to echo, in place of the old bare-prefix `-match '^\[verify-coverage\]
# scope=infra-tests '` (no trailing anchor) that round 5's review exploited.
function Test-IsGenuineInfraCoverageLine {
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Line
    )
    return ($Line -match $script:InfraCoverageSelectionPattern) -or ($Line -match $script:InfraCoverageExecutionPattern)
}

function Get-InfraTestsCoverageLine {
    param(
        [Parameter(Mandatory = $true)][ValidateSet("full", "narrowed", "tiered")][string]$Mode,
        [Parameter(Mandatory = $true)][int]$SelectedCount,
        [Parameter(Mandatory = $true)][int]$TotalCount
    )
    return "[verify-coverage] scope=infra-tests mode={0} files={1}/{2}" -f $Mode, $SelectedCount, $TotalCount
}

# round 3 review (B3): printed by run-tests.ps1 exactly once, after its loop over every selected
# file has returned - never before, never from anywhere a partial/killed tier could still reach.
# No nonce (round 2's version had one; round 3 proved it readable by any child through the
# writer-locked temp file scripts/verify.ps1 streams this process's own output into, so it
# carried no real guarantee) - Get-InfraTestsGroundTruth below instead relies on this line being
# structurally the LAST of its shape in a run that actually gets here, which needs no secret.
function Get-InfraTestsExecutedLine {
    param(
        [Parameter(Mandatory = $true)][int]$ExecutedCount,
        [Parameter(Mandatory = $true)][int]$TotalCount
    )
    return "[verify-coverage] scope=infra-tests executed={0}/{1}" -f $ExecutedCount, $TotalCount
}

# round 3 review (B3), the second unforgeable-by-construction primitive: run-tests.ps1's own
# process exit code, as returned by the OS to scripts/verify.ps1 (the process that started it and
# waits on it). No `*.tests.ps1` child - however it forges log content, however it writes into a
# shared temp file - can set the exit code ITS OWN PARENT hands back to ITS caller; that value is
# assigned by the OS when the process terminates, not read out of anything a child controls.
#
# run-tests.ps1 uses exactly two `exit` statements for a run that reaches its own end (both after
# Get-InfraTestsExecutedLine has already been printed): `exit 0` (every selected file green) and
# `exit 2` (every file ran, at least one red - deliberately NOT `exit 1`, so this code is never
# confused with a crash - see below). Every other value means the process did not reach either
# statement - deliberately an ALLOWLIST rather than an enumeration of every crash/kill code, so
# it needs no specific reject value to hold. Those reject values are facts of one build, not
# portable constants: this repository's own Windows build gives 1 for an uncaught PowerShell
# error under `pwsh -File` (a crash before finishing, inside the tier)
# and -1 for `Stop-Process -Force`; the self-hosted Linux CI runner gives 137 (128 + SIGKILL) for
# the SAME kill (review round 4, B4 - see this file's own header for the full
# measurement). Different numbers, same conclusion on both hosts, because none of 1/-1/137 was
# ever in {0, 2}.
function Test-InfraTestsProcessCompleted {
    param(
        [Parameter(Mandatory = $true)][int]$ExitCode
    )
    return $ExitCode -in @(0, 2)
}

function Get-VerifyCoverageSummaryLine {
    param(
        [Parameter(Mandatory = $true)][ValidateSet("complete", "incomplete")][string]$Status,
        [Parameter(Mandatory = $true)][ValidateSet("full", "narrowed", "tiered", "skipped", "unknown")][string]$Mode,
        [Parameter(Mandatory = $true)][int]$SelectedCount,
        [Parameter(Mandatory = $true)][int]$TotalCount,
        [string]$Reason = "",
        # How many files the layer manifest deliberately deferred to the daily
        # run. MANDATORY for scope=tiered and refused for every other scope, both enforced below
        # rather than left to callers: a `tiered` line without it names a partial run without
        # saying how partial (the one thing that distinguishes an honest policy scope from a
        # silent narrowing), and a `full` line carrying `deferred=0` would invite a reader to
        # believe some other scope might carry a nonzero one.
        [AllowNull()][object]$DeferredCount = $null,
        # A lane shard job's part of the run (issue 4058, verify.ps1 -InfraLane/-InfraShard): the
        # lane, the shard, and how many selected files the other lane and shard jobs run. scope=
        # stays the selection's own scope; files=S/N counts this job's files, and for full and
        # tiered S + other-lanes + deferred = N.
        [string]$Lane = "",
        [string]$Shard = "",
        [AllowNull()][object]$OtherLaneCount = $null
    )
    if ($Lane -and ($null -eq $OtherLaneCount -or -not $Shard)) {
        throw "-Lane requires -Shard and -OtherLaneCount: a lane job's line must say what the other jobs run"
    }
    if ($Mode -eq "tiered" -and $null -eq $DeferredCount) {
        throw "scope=tiered requires -DeferredCount: the coverage line must name the layer composition, otherwise it describes an incomplete run without saying how incomplete"
    }
    if ($Mode -ne "tiered" -and $null -ne $DeferredCount) {
        throw "-DeferredCount only makes sense with scope=tiered (passed with scope=$Mode)"
    }
    $line = "[verify-coverage] status={0} scope={1} files={2}/{3}" -f $Status, $Mode, $SelectedCount, $TotalCount
    if ($Mode -eq "tiered") {
        $line = "{0} deferred={1}" -f $line, [int]$DeferredCount
    }
    if ($Lane) {
        $line = "{0} lane={1} shard={2} other-lanes={3}" -f $line, $Lane, $Shard, [int]$OtherLaneCount
    }
    if ($Status -eq "incomplete" -and $Reason) {
        $line = "$line reason=`"$Reason`""
    }
    return $line
}

# `status=complete scope=narrowed` is a TRUE fact about a run - the required PR
# check never produces it at all (verify.ps1's own $isRequiredPrCheck exemption),
# so by construction this shape can only come from a caller that neither GitHub Actions
# nor an explicit -SkipInfraTests/-OnlyInfraFiles flag drove: a bare local `verify.ps1` call.
# The defect this closes is not in the LINE - Get-VerifyCoverageSummaryLine above has always
# named the mode honestly - it is in how little the line stands out: printed the same
# Green as `scope=full`, one key=value pair away from it, at the tail of tens of screens of
# step output. A real incident: a worker read `scope=narrowed files=9/137`,
# reported "all stages green", and pushed - the independent reviewer, who invokes verify.ps1
# with `-SkipInfraTests:$false` (docs/roles/reviewer.md, an explicit flag that bypasses
# auto-narrowing entirely, same guard as any other explicit caller), caught a real red gate the
# narrowed run had silently skipped.
#
# Pulled out as its own pure function - same testability rationale as every other function in
# this file - so scripts/verify.ps1 never re-derives "is this the shape that needs a loud
# warning" inline: the ONLY shape that qualifies is status=complete AND scope=narrowed. `tiered`
# is excluded on purpose: it is incomplete BY POLICY, the same layer for every PR,
# already self-describing via `deferred=`, not a silent accident of one caller's diff.
# `skipped`/an explicit -OnlyInfraFiles narrowing are excluded too: an explicit flag means the
# CALLER already proved its own scope (verify.ps1's own long-standing trust rule for
# -SkipInfraTests/-OnlyInfraFiles, see verify.ps1's own top-of-file comment) - this warning
# exists only for the case nobody asked for narrowing and got it anyway. `incomplete` is
# excluded because that status already prints Red - a second warning on an already-red line
# adds noise, not signal.
function Get-VerifyCoverageNarrowedWarningLines {
    param(
        [Parameter(Mandatory = $true)][ValidateSet("complete", "incomplete")][string]$Status,
        [Parameter(Mandatory = $true)][ValidateSet("full", "narrowed", "tiered", "skipped", "unknown")][string]$Mode
    )
    if ($Status -ne "complete" -or $Mode -ne "narrowed") {
        return @()
    }
    return @(
        "[verify-coverage] WARNING: scope=narrowed on a local run - this is NOT a full verify, part of scripts/tests was skipped without an explicit request.",
        "   For full coverage, as on the required PR check: `$env:GITHUB_EVENT_NAME='pull_request'; ./scripts/verify.ps1",
        "   or the explicit flag: ./scripts/verify.ps1 -SkipInfraTests:`$false (docs/roles/reviewer.md already uses this call)."
    )
}

# Whether scripts/verify.ps1's OWN final coverage verdict may claim "complete" (AC-4).
# Pulled out as its own tiny, pure, mutation-testable decision so the rule - both halves
# must hold, not either one alone - is asserted directly (scripts/tests/verify-coverage.tests.ps1)
# rather than only read out of verify.ps1's prose:
#   - $InfraStageCompleted: execution actually reached AND finished the infra-tests section
#     (the skip branch counts as finishing it too - a deliberate, synchronous skip has nothing
#     left to lose track of). $false means a throw happened before or during that section -
#     the crash-on-entry shape.
#   - $GroundTruthConfirmed: scripts/verify.ps1 actually read back a real coverage line from
#     run-tests.ps1's own captured output (or, on the skip branch, confirmed the skip itself
#     synchronously) - never assumed from the flags verify.ps1 asked run-tests.ps1 to honor.
# Either one false is enough to withhold "complete" - a plan is not a report, and a report
# that never arrived is not evidence the plan was carried out.
function Get-VerifyCoverageStatus {
    param(
        [Parameter(Mandatory = $true)][bool]$InfraStageCompleted,
        [Parameter(Mandatory = $true)][bool]$GroundTruthConfirmed
    )
    if ($InfraStageCompleted -and $GroundTruthConfirmed) { return "complete" }
    return "incomplete"
}

# The actual defect surface from the review (B1, B2, and round 3's B3): parses
# run-tests.ps1's captured stdout/stderr, plus its own exit code, back into a verdict about what
# really happened. Pulled out of scripts/verify.ps1 itself (where it used to live inline,
# `Select-Object -Last 1` and all) so the exact regexes, match order, and exit-code gate - the
# things B1, B2, and B3 each broke in turn - are unit-testable with a synthetic $InfraOutput
# array (scripts/tests/verify-coverage.tests.ps1), never only provable by hand-forging a real
# *.tests.ps1 fixture file and spawning a real process to prove a point about string ordering.
#
# $InfraOutput is the FULL captured combined stdout+stderr of one run-tests.ps1 invocation -
# every child *.tests.ps1 file's own output included, because that is exactly the buffer B1's and
# B3's forgeries lived in. $ExitCode is that SAME invocation's own process exit code, read by the
# caller from the OS, not from anything in $InfraOutput.
#
#   1. run-tests.ps1's own EXIT CODE is checked FIRST, via Test-InfraTestsProcessCompleted (B3's
#      fix): unlike everything in $InfraOutput, no child of that process can set this value - it
#      is the OS's own record of how the process ended. Anything other than 0 or 2 means the
#      process did not reach its own end, and `GroundTruthConfirmed` stays $false outright,
#      regardless of how complete or well-formed the captured log looks - this is what keeps a
#      killed tier (round 3's B2-reopened attack: forge the content, then `Stop-Process -Force`
#      the parent) from ever reading as "complete" again.
#   2. Only once that holds does log content matter at all. The SELECTION line
#      (Get-InfraTestsCoverageLine's shape) is matched with `-First 1` (B1's original fix,
#      unchanged): run-tests.ps1 prints its own selection line before a single child starts -
#      genuinely earliest in the buffer, always. No selection line at all -> `GroundTruthConfirmed`
#      stays $false (the crash-on-entry shape: run-tests.ps1 died before reaching even this line - which the
#      exit-code check above also already catches, since that shape can't produce 0 or 2 either,
#      but this keeps the parse itself honest independent of that).
#   3. The EXECUTION line (Get-InfraTestsExecutedLine's shape) is required in addition, matched
#      with `-Last 1` (B3's fix, replacing round 2's `-First 1` + nonce): run-tests.ps1 only ever
#      prints this line once its own loop over every selected file has returned, and - in BOTH
#      branches - only after every child's own captured stdout has already been replayed into the
#      buffer ahead of it. A forged copy of this line, printed into a child's own stdout and
#      replayed as part of that same loop, can therefore never be later in the buffer than the
#      genuine one printed once the loop is actually done - no nonce needed to tell them apart,
#      only position.
#
#      History: review round 4 originally gave the SEQUENTIAL branch a
#      SEPARATE reason from the parallel branch's replay argument - at the time, that branch used
#      `Start-Process -Wait` and streamed the child's console live, buffering nothing to replay, so
#      its immunity rested on `-Wait`/inherited-handle semantics instead (a live measurement:
#      `-Wait` 41.6s vs `.WaitForExit()` 1.3s against an identical fixture, cited in that round's
#      review). A later change then removed `-Wait` from that branch for an unrelated reason
#      (it also blocks on the whole descendant TREE, not just the immediate child - a real hang
#      cause) and another separately gave it its own `-RedirectStandardOutput`/
#      `-RedirectStandardError` buffer-then-replay, needed only to fix nested-run output visibility
#      - together, and unnoticed by either change's own review, they left the
#      SEQUENTIAL branch's forgery-immunity argument resting on a mechanism (`-Wait`) that no
#      longer exists in that branch's code. A later finding caught the mismatch, and this
#      section's rewrite closes it: the sequential branch (via `Invoke-InfraTestsWatchdog`,
#      scripts/lib/infra-tests-watchdog.ps1) now buffers each child's stdout/stderr to a temp file
#      and replays it via `Write-Host` before moving to the next file, the SAME shape the parallel
#      branch already used - so both branches now share the ONE ordering-by-replay argument above,
#      not two separate ones. Re-established by live measurement, not by reasoning alone
#      (scripts/tests/verify-coverage.tests.ps1's "forgery immunity, re-measured" case): a real single-file
#      sequential run, through a fixture file that prints a forged
#      `[verify-coverage] scope=infra-tests executed=999/999` line to its own stdout before exiting
#      0, against the CURRENT code - the forged line always lands earlier in the
#      buffer than run-tests.ps1's own genuine trailing line, `-Last 1` always resolves to the
#      genuine one, and `Get-InfraTestsGroundTruth` reports the real count, never the forged one.
#      (This still runs even though step 1 already guarantees the process reached its own
#      `exit 0`/`exit 2` - a completed process could in principle still have had forged content
#      injected into its log by a child that ran and finished normally alongside the real ones,
#      and `-Last 1` is what keeps that forgery from winning the count, exactly round 3's N1
#      attack.)
#   4. Once both lines are confirmed, the reported SELECTED count comes from the EXECUTION line's
#      own count, not the selection line's (review N3: "files=N/M is what was selected, not what
#      executed" - true right up until this second line exists to say otherwise).
function Get-InfraTestsGroundTruth {
    param(
        # AllowNull/AllowEmptyString/AllowEmptyCollection all three, not just the last: a
        # Mandatory [string[]] parameter still rejects a bare $null or "" before PowerShell
        # ever gets to coerce it into a one-element array - reproduced live running this
        # against a real narrowed verify.ps1 invocation, where Get-Content on a captured
        # single-blank-line tier output handed back a scalar "" instead of an array, and the
        # call threw "Cannot bind argument ... because it is an empty string" - a crash this
        # report exists specifically to prevent, not reproduce under a new
        # name. $InfraOutput is force-coerced to an array immediately below so every code path
        # after this line can treat it uniformly regardless of what PowerShell handed in.
        [Parameter(Mandatory = $true)][AllowNull()][AllowEmptyString()][AllowEmptyCollection()][string[]]$InfraOutput,
        # round 3 review (B3): run-tests.ps1's own process exit code - see
        # Test-InfraTestsProcessCompleted above for the exact values and why none of them can be
        # chosen by a child of that process.
        [Parameter(Mandatory = $true)][int]$ExitCode
    )
    $InfraOutput = @($InfraOutput) | Where-Object { $null -ne $_ }
    # Reuse the shared, single-source patterns (this file's own header above) rather
    # than keeping a second local copy - the drift between two hand-maintained copies of "the
    # same" pattern is exactly what let the collapse display's own looser copy fall behind.
    $selectionPattern = $script:InfraCoverageSelectionPattern
    $executionPattern = $script:InfraCoverageExecutionPattern

    $result = [pscustomobject]@{
        Mode                 = "unknown"
        SelectedInfraFiles   = 0
        TotalInfraFiles      = 0
        GroundTruthConfirmed = $false
        Reason               = ""
    }

    if (-not (Test-InfraTestsProcessCompleted -ExitCode $ExitCode)) {
        $result.Reason = "run-tests.ps1 exited with code $ExitCode - neither 0 (full green) nor 2 (full run with failures) - the process did not reach its own end, whatever the captured log shows"
        return $result
    }

    $selectionLine = $InfraOutput | Where-Object { $_ -match $selectionPattern } | Select-Object -First 1
    if (-not $selectionLine) {
        $result.Reason = "run-tests.ps1 did not print its own selection line (mode=) - the process may have crashed before it"
        return $result
    }
    $null = $selectionLine -match $selectionPattern
    $result.Mode = $Matches['mode']
    $result.SelectedInfraFiles = [int]$Matches['sel']
    $result.TotalInfraFiles = [int]$Matches['tot']

    # N7's own second half (left open by round 4's fix above): a denominator
    # match between the two lines says the pair AGREE, never that either one's own numerator is
    # physically possible. Nothing before this point rejects a selection line claiming more
    # files selected than exist at all - "mode=full files=999/85" passes every check above
    # unchanged, exactly the shape round 3's original "999/85" forgery used, and the selection-line
    # twin of "executed=999/85" below.
    if ($result.SelectedInfraFiles -gt $result.TotalInfraFiles) {
        $result.Reason = "the selection line names a numerator larger than its denominator (files=$($result.SelectedInfraFiles)/$($result.TotalInfraFiles)) - selecting more files than exist is impossible"
        return $result
    }

    $executionLine = $InfraOutput | Where-Object { $_ -match $executionPattern } | Select-Object -Last 1
    if (-not $executionLine) {
        $result.Reason = "run-tests.ps1 printed the plan (mode=) but not its own tier completion line (executed=) - the process may have been interrupted after the selection"
        return $result
    }
    $null = $executionLine -match $executionPattern

    # Review round 4, N7: the selection line's TotalInfraFiles and this execution
    # line's OWN denominator come from two different Write-Host calls in run-tests.ps1, and
    # nothing used to check they agree before this line's numerator (Matches['exec']) got
    # reported next to that first denominator. Fed a synthetic `mode=full files=85/85` plus
    # `executed=999/999`, the old code returned `Sel=999 Tot=85` - a tail reading
    # `files=999/85`, exactly round 3's `999/87` forgery shape, reachable again if the
    # ordering argument above is ever weakened by an unrelated refactor. Both lines come from
    # the SAME trusted process in a genuine run and always agree; a mismatch is itself a
    # reason to distrust the pair rather than pick one side of it.
    $executionTotal = [int]$Matches['tot']
    if ($executionTotal -ne $result.TotalInfraFiles) {
        $result.Reason = "the selection line (files=$($result.SelectedInfraFiles)/$($result.TotalInfraFiles)) and the completion line (executed=$($Matches['exec'])/$executionTotal) name different denominators - they are not two consistent reports of one run-tests.ps1, the pair cannot be trusted"
        return $result
    }

    # The SAME "denominator agreement is not numerator plausibility" gap,
    # checked again for THIS line's own numerator. The two denominators agreeing (just above)
    # only proves the pair are talking about the same total - "executed=999/85" agrees with a
    # genuine "files=.../85" selection line on the denominator while still claiming more files
    # executed than were ever selected, exactly the issue's own worked example.
    $executedCount = [int]$Matches['exec']
    if ($executedCount -gt $executionTotal) {
        $result.Reason = "the completion line names a numerator larger than its denominator (executed=$executedCount/$executionTotal) - executing more files than were selected is impossible"
        return $result
    }

    $result.SelectedInfraFiles = $executedCount
    $result.GroundTruthConfirmed = $true
    return $result
}

# PER-FILE ground truth, a different layer from Get-InfraTestsGroundTruth above
# (which asks whether run-tests.ps1's own TIER-level report - "N of M files executed" - can be
# trusted). This function asks a narrower question about ONE file's own captured output: did it
# say anything at all about how many checks it actually ran?
#
# The defect this closes: scripts/tests/run-tests.ps1 used to
# judge a file's pass/fail PURELY by its process exit code. In a container without the Pester
# module, 57 of the 132 *.tests.ps1 files at the time (the Pester-based ones) errored on every
# statement from Import-Module onward - but under `pwsh -File`'s default 'Continue' preference,
# every one of those errors was NON-TERMINATING, so the file's own zero-tests guard never fired
# either, and the process fell off the end of the script with an implicit exit 0. Exit code alone
# could not tell that apart from a genuine pass.
#
# _harness.ps1's Complete-Tests (used by the other 75, harness-based files) already prints a
# pass/fail summary line unconditionally before exiting - "checks: N, all green" or
# "checks: N, failed: M" (the pattern lives in $script:InfraTestFileCheckCountPattern below).
# scripts/tests/helpers/invoke-pester-selfrun.ps1 now prints the same shape for
# every Pester-based file. This function is what makes that convention load-bearing rather than
# decorative: run-tests.ps1 requires it, from EVERY file regardless of which convention it is
# built on, before trusting an exit-0 result. A file that exits 0 without ever printing this line
# - whether because Pester's module was missing, or for a reason nobody has hit yet - is treated
# as failed, not skipped and not silently green (skill dev-process 1.4).
#
# Scoped to the check-count word and a following number rather than also requiring the all-green
# word specifically, so a file that printed a FAILING count still counts as "reported" here - that file's own
# non-zero exit code is what already fails it; this function only needs to answer "did it say
# anything about how many checks ran", not "did it pass". N=0 does not count as reported: a file
# that announces zero checks announced nothing worth trusting either (mirrors the zero-tests
# guard inside invoke-pester-selfrun.ps1 and Complete-Tests's own $script:checks bookkeeping,
# which never legitimately reaches 0 on a real pass).
#
# The writers print the English word only ("checks: N, ..."), so only that form is
# accepted. The word must start at a word boundary and is case-sensitive; then a colon and a
# number, N>=1.
$script:InfraTestFileCheckCountPattern = '\bchecks:\s*(\d+)'

# A *.tests.ps1 file that calls Invoke-Pester itself (Detailed/Normal verbosity)
# rather than going through scripts/tests/helpers/invoke-pester-selfrun.ps1's shared preamble
# (scripts/tests/model-regression-report.tests.ps1 is the first observed case - (Historical: tag anwisa-2.x-final.)
# it dot-sources the script under test directly and never reaches the Russian check-count-line
# convention above) never prints that line at all - it prints Pester's OWN unconditional summary line
# instead, e.g. "Tests Passed: 12, Failed: 0, Skipped: 0 NotRun: 0". That line is verified,
# unconditional evidence of the same fact the Russian line exists to prove (did
# the file actually run at least one check) - Pester prints it itself, on both the pass and the
# fail path, the same way _harness.ps1's Complete-Tests and invoke-pester-selfrun.ps1 do. Treating
# it as an second accepted shape (rather than demanding every Pester-based file go through the
# shared helper) is what keeps it green on Windows without a code change to
# model-regression-report.tests.ps1 itself. (Historical: tag anwisa-2.x-final.)
#
# Sums Passed+Failed (never Passed alone) so a file that failed every single test - Passed: 0,
# Failed: 5 - still counts as reported: same "did it say anything about how many checks ran, not
# did it pass" scope as the Russian pattern above. A bare "Tests completed in ..." line with no
# Passed/Failed counts (Pester prints that one too) does not match this pattern and stays
# unreported, same as today.
$script:PesterNativeSummaryPattern = 'Tests Passed:\s*(\d+),\s*Failed:\s*(\d+)'

# A blocking review finding: Pester's REAL captured console output colors this
# line - e.g. "`e[32mTests Passed: 12, `e[0m`e[90mFailed: 0, `e[0m..." - with an ANSI SGR escape
# sequence ("`e[0m`e[90m") sitting between the two counters. $script:PesterNativeSummaryPattern's
# `\s*` does not match escape bytes, so the pattern never matched real Pester output on Windows -
# only the plain-text sample this file's own regression tests constructed by hand. Reviewer
# reproduced this directly (isolated to just the regex) against a captured real line from
# `verify.ps1 -SkipInfraTests:$false`. Stripping ANSI CSI/SGR sequences from each line before
# either pattern is tried (this function's OTHER pattern, $script:InfraTestFileCheckCountPattern's
# "checks:" line, is emitted by this repo's own Write-Host calls and was never colored the same way,
# but stripping unconditionally is harmless for it and keeps both patterns on one code path).
$script:AnsiEscapePattern = "\x1b\[[0-9;]*[A-Za-z]"

function Test-InfraTestFileReportedChecks {
    param(
        # The file's own captured stdout+stderr, one array element per line - same shape
        # run-tests.ps1 already reads back via Get-Content in both its sequential and parallel
        # branches. AllowNull/AllowEmptyCollection so a file that produced no output at all (e.g.
        # crashed before printing anything) is a normal, answerable input - "0" - not a bind-time
        # error; AllowEmptyString because real captured output legitimately contains blank lines
        # (Pester's own console output, and this repo's own harness output, both print plenty) -
        # PowerShell's default [string[]] element validation rejects an empty-string ELEMENT the
        # same way it rejects an empty scalar argument, with the identical, confusingly generic
        # "it is an empty string" message - reproduced directly while writing this file's own
        # regression test (scripts/tests/run-tests-missing-pester-report.tests.ps1) against
        # realistic multi-line Pester output.
        [Parameter(Mandatory = $true)][AllowNull()][AllowEmptyString()][AllowEmptyCollection()][string[]]$Lines
    )
    $Lines = @($Lines) | Where-Object { $null -ne $_ }
    foreach ($rawLine in $Lines) {
        # Strip ANSI escapes before either pattern - see
        # $script:AnsiEscapePattern's own comment for why (Pester colors its native summary
        # line in real captured console output, the new unit tests below only fed plain text).
        $line = $rawLine -replace $script:AnsiEscapePattern, ''
        $m = [regex]::Match($line, $script:InfraTestFileCheckCountPattern)
        if ($m.Success -and [int]$m.Groups[1].Value -ge 1) {
            return $true
        }
        # Pester's own native summary line, see $script:PesterNativeSummaryPattern's
        # header above for why this is a second accepted shape rather than a replacement.
        $pm = [regex]::Match($line, $script:PesterNativeSummaryPattern)
        if ($pm.Success -and ([int]$pm.Groups[1].Value + [int]$pm.Groups[2].Value) -ge 1) {
            return $true
        }
    }
    return $false
}
