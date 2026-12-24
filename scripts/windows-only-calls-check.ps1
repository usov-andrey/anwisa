#Requires -Version 7
# Windows-only calls in scripts/tests check: a deny-list gate over the PowerShell
# test tier, catching a Windows-only construct BEFORE it reaches the Linux CI runner (verify
# lane; currently `vps-linux-03-anwisa` — `vps-linux-01` is a consumer's, not this
# repo's) instead of after a ~31-minute run plus queue wait discovers it.
#
# --- Provenance ---------------------------------------------------------------------------
#
# 2026-08-25: a new regression test called `Start-Process -WindowStyle Hidden`. That
# parameter does not exist on pwsh's non-Windows edition - not a no-op, a hard parameter-bind
# error - so the test never even reached the logic it was written to exercise. Local runs were
# all on Windows, where the parameter is silently valid, so nothing local caught it; the CI
# queue did, at a cost measured in the issue at over an hour (31-minute run to the failure,
# plus the queue position - 11 runs deep at the time - plus a worker round-trip and rerun) for
# a one-line, mechanically-detectable mistake. Fixed for that one file in commit 280c4fd
# (branch fix/issue-692, not yet on main as of this gate): splat `-WindowStyle` in only under
# `Test-IsWindowsPlatform` (scripts/lib/platform.ps1). This gate exists so the NEXT such call
# is caught at push time, not by a second red CI queue.
#
# --- What this catches, and what it deliberately does not (AC-2) --------------------------
#
# Catches two patterns:
#
#   1. `-WindowStyle` as a literal PARAMETER token, on any command. Not narrowed to "only on
#      Start-Process" - a parameter with this exact, unusual name is not going to collide with
#      anything else in this codebase, and narrowing it to one command name would be precision
#      this gate does not need and cannot verify is complete (a helper wrapping Start-Process
#      would still have to pass the same parameter through). This is exactly the 2026-08-25 bug,
#      reproduced verbatim, and it occurs zero times in the tracked scripts/tests/** tree today -
#      so this pattern ships with no known false positive to explain away.
#
#   2. A COMMAND-NAME token (any token carrying the parser's `CommandName` TokenFlag, whichever
#      concrete token subtype the parser chose for it - verified empirically: a bareword command
#      name parses as a `StringLiteralToken` with `Kind = Generic`, not a dedicated "command"
#      token kind, so the flag is the only thing that reliably tells a command position from an
#      argument or a string) whose text matches a known Windows-only WMI/CIM cmdlet - a test
#      fixture called `Get-CimInstance Win32_Process` to kill a process, which the
#      original pattern above never covered, and it is the single most common Windows-only call
#      in PowerShell scripts generally, not a corner case. Two different cmdlet families, with
#      two different answers to "can the list be derived from something checkable, or does it
#      have to be maintained by hand":
#
#      - The modern CIM family (Get-CimInstance and its module siblings) - CORRECTED 2026-08-28
#        (first-round review on the CI runner). The first round of this gate
#        derived this family ENTIRELY from `Get-Command -Module CimCmdlets` at scan time, on the
#        claimed premise that CimCmdlets "ships INSIDE PowerShell 7 itself on every platform pwsh
#        runs on, Linux included". That premise was never verified on Linux and is false there:
#        measured directly on the CI runner (verify lane; then `vps-linux-01`, today
    #        `vps-linux-03-anwisa`, pwsh 7), the CimCmdlets module
#        directory does not exist - `Get-Command -Module CimCmdlets` enumerates zero cmdlets, and
#        calling `Get-CimInstance` there throws `CommandNotFoundException` (the command genuinely
#        is not found - not the runtime "resolves, then fails reaching a CIM server" story the
#        first round told). That story had also been offered as the explanation for that fixture's
#        own Linux failure, which the re-measurement disproves the same way: the fixture never
#        resolved the cmdlet on Linux either. Net effect of trusting pure runtime derivation: on
#        the one platform this gate exists for, `Get-Command -Module CimCmdlets` silently
#        enumerates nothing, the deny list holds only the five hand-typed WMI names, and
#        `Get-CimInstance` itself goes uncaught - the exact call this family was added for.
#        The fix is a hardcoded baseline (`$script:BaselineCimCommandNames` below), the same
#        "enumerate from documentation, not introspection" treatment already given to the WMI
#        family two paragraphs up, now extended to CIM for the same reason: twelve names verified
#        locally on Windows against pwsh 7.6 (`Get-Command -Module CimCmdlets` there lists
#        Get-CimInstance, Get-CimAssociatedInstance, Get-CimClass, Get-CimSession,
#        Invoke-CimMethod, New-CimInstance, New-CimSession, New-CimSessionOption,
#        Register-CimIndicationEvent, Remove-CimInstance, Remove-CimSession, Set-CimInstance),
#        shipped as a literal list so the gate catches them on every platform regardless of
#        whether CimCmdlets is present to introspect. `Get-Command -Module CimCmdlets` still runs
#        too and its results are merged in - not as the list's source, only as a forward-compat
#        bonus on a platform where the module IS present (Windows) and a future PowerShell
#        release adds a thirteenth CIM cmdlet before this file's baseline is updated by hand. A
#        platform where the module is absent (Linux, today) simply contributes nothing from that
#        half and relies on the baseline - which is the whole point: the list's completeness no
#        longer depends on module availability in the process running the gate.
#      - The legacy WMI family (Get-WmiObject and its siblings) - NO, not derivable the same way,
#        named honestly rather than silently skipped: those cmdlets were REMOVED from PowerShell
#        starting with 6.0 (Microsoft's own "what's new" migration notes: WMI cmdlets are not
#        present in PowerShell 6+, only in Windows PowerShell 5.1). This gate declares
#        `#Requires -Version 7`, so the engine that ever RUNS this gate - on Windows or Linux -
#        never has that module loaded to introspect via `Get-Command`; there is nothing to
#        enumerate. The five names below are typed in from Microsoft's own cmdlet reference
#        (Get-WmiObject, Invoke-WmiMethod, Register-WmiEvent, Remove-WmiObject, Set-WmiInstance -
#        the full WMI cmdlet set Microsoft.PowerShell.Management shipped in Windows PowerShell
#        5.1), not from an encountered case - this is the "enumerate from documentation" half
#        of AC-1's answer for the one family where derivation genuinely is not possible, named
#        here so the gap stays visible instead of reading as complete coverage it is not.
#
#      Same non-goal as pattern 1: no control-flow analysis. A `Get-CimInstance` call reds
#      unconditionally, even textually inside an `if (Test-IsWindowsPlatform) { ... }` block,
#      for the identical reason the -WindowStyle pattern above does not special-case a guard
#      either - this gate is a token scan, not an analyzer, and a literal cmdlet name at the call
#      site is exactly the shape a false negative would hide behind. The correct fix for a
#      genuinely Windows-only test fixture is the same one scripts/lib/process-tree.ps1's own
#      `Get-ProcessParentPairs` already uses: put the call behind a helper function OUTSIDE
#      scripts/tests/ (out of this gate's scope, see Scope below) and call the helper by name
#      from the test instead of the cmdlet directly.
#
# Explicitly NOT covered - named here so this gate does not create a false sense of complete
# coverage (AC-2's own requirement). The first two below were TRIED while scoping this gate and
# dropped for a concrete reason, not skipped out of laziness:
#
#   - A hardcoded Windows drive-letter absolute path (`C:\...`, `D:\...`, ...) inside a string
#     literal - the issue's own second candidate (literal `C:\` paths). Tried first as a second
#     pattern; scanning the real tree found FOUR live hits, all legitimate: two in
#     scripts/tests/deny-main-checkout-writes.tests.ps1 (fixture strings asserting a Windows-
#     absolute path is correctly ALLOWED by a different gate - the path is data being tested
#     against, not a call this test makes), one in scripts/tests/finmodel-calc.tests.ps1 (a
#     deliberately non-existent path used as a missing-file negative fixture - "the file is not
#     there" holds on every platform), one in scripts/tests/pre-push-stale-main.tests.ps1 (a
#     historical hook-script snippet baked into the test verbatim, matched only because the
#     scanning is per-token rather than per-purpose). A pattern that reds 4 correct files on its
#     first real run is not a gate worth shipping; dropped rather than special-cased four times
#     over, which would have made the pattern's actual coverage unreadable from its own source.
#   - `cmd.exe` invocation. The tracked tree already has a LEGITIMATE guarded use
#     (scripts/tests/deny-main-checkout-writes.tests.ps1, `Test-IsWindowsPlatform` branch) - a
#     blanket deny-list entry here would red an existing, correct file on day one, same failure
#     shape as the drive-letter attempt above. Flagging cmd.exe specifically needs "is this call
#     reachable without a Test-IsWindowsPlatform guard on the same branch", which is
#     control-flow analysis this token-only gate does not attempt.
#   - Windows-specific `New-Item` parameters (e.g. reparse-point/junction creation) and direct
#     Win32 API calls (P/Invoke) - also named in the issue's candidate list, also skipped: no
#     current occurrence in this tree to write a safe, non-guessed pattern against, and a
#     guessed pattern risks false negatives that read as coverage. A future occurrence is a
#     follow-up to this gate, not a reason to hold this one back (gate-canon.md Rule 2:
#     migration/coverage grows by displacement, not a big-bang first pass).
#   - Any Windows-only construct reached only through a variable, a helper function, or a
#     splat (`@extra`) rather than a literal token at the call site - by construction, since
#     this is exactly the shape the actual 2026-08-25 fix produces (`-WindowStyle` moved behind a
#     `Test-IsWindowsPlatform` splat) and is the correct way to silence a true positive here,
#     not a loophole to close.
#   - A module-qualified command name (`CimCmdlets\Get-CimInstance`) - found in
#     second-round review. The parser emits the whole `Module\Command` text as ONE CommandName
#     token, so a membership check against the bare cmdlet name (what
#     `$script:WindowsOnlyCommandNames` holds) does not match it; verified as a live miss on both
#     Windows and Linux (exit 0 on a `CimCmdlets\Get-CimInstance` fixture on both platforms). Not
#     fixed here - named honestly instead, same as the drive-letter and cmd.exe gaps above,
#     rather than left for a reader to discover as an undocumented hole. (The plain, unqualified
#     alias form - `gcim` and its eleven siblings - IS covered: see
#     `$script:BaselineCimAliasNames` below, the other gap that review reported.)
#   - Anything outside `scripts/tests/**/*.ps1` - see Scope below for why.
#
# --- Why "in scripts/tests" and not "every .ps1 file" (Scope) -----------------------------
#
# The issue's own title and root cause are about TESTS reaching CI, not about scripts/ in
# general - and scripts/ outside the test tier already legitimately contains Windows-only
# constructs behind `Test-IsWindowsPlatform`/`$IsWindows` branches (scripts/gh-comment.ps1,
# scripts/detached-push.ps1 among others) that a repo-wide,
# token-only deny-list cannot tell apart from an unguarded mistake without control-flow
# analysis (see the cmd.exe gap above - the same problem, worse at full-repo scope). Scoping
# to scripts/tests/** keeps the gate at zero false positives on the tracked tree today while
# covering exactly the class of file the CI failure that motivated this issue came from.
#
# --- Existing framework check first (AC-1, gate-canon.md Rule 1) ---------------
#
# No existing gate covers this: `scripts/pester-gates.json`/`scripts/hook-gates.json` list
# gates for other concerns (roadmap-link wording, main-checkout writes) with no overlap here,
# and `Test-IsWindowsPlatform` itself (scripts/lib/platform.ps1) is a convention scripts are
# expected to use, never machine-enforced before this gate. A self-built check is therefore the
# right call, per gate-canon.md's own "last resort, not first" instruction - but built inside
# the ready framework it names, not with new wiring: `#Requires -Version 7` as the first line
# (Rule 1 item 1, same mechanism as scripts/pwsh7-requires-check.ps1 / scripts/ps1-bom-check.ps1
# - Windows PowerShell 5.1 refuses to even run a script that declares this), registered in
# scripts/pwsh7-gates.json, invoked from scripts/verify.ps1 the same way ps1-bom-check.ps1 is -
# no bespoke runner, no new hook mechanism.
#
# --- Detection: the engine's own tokenizer, not a line regex ------------------------------
#
# Same reasoning as scripts/ps1-bom-check.ps1's own header: a `#` earlier on the line, a
# here-string, or an interpolated sub-expression changes what a naive text regex sees without
# changing the real answer. `Parser::ParseFile` is used instead; tokens whose `Kind` is
# `Comment` are skipped first, then each pattern checks the position it actually needs, not a
# string match: -WindowStyle needs a real `ParameterToken` (not a string or comment merely
# naming "-WindowStyle" in prose - this file's own header above is proof such prose exists and
# must not self-trigger); a WMI/CIM cmdlet name needs the `CommandName` TokenFlag (not a string
# or comment merely naming "Get-CimInstance" in prose - same proof, this header again). Verified
# empirically against pwsh 7.6's `Parser::ParseFile`: `Start-Process -WindowStyle Hidden` emits
# `-WindowStyle` as a `ParameterToken` with `Kind = Parameter`; `Get-CimInstance -ClassName x`
# emits `Get-CimInstance` as a `StringLiteralToken` with `Kind = Generic` and
# `TokenFlags = CommandName` - two different token subtypes, so the concrete type is checked for
# pattern 1 and the flag is checked for pattern 2, each the reliable signal for its own pattern.
#
# --- Usage -----------------------------------------------------------------------------------
#   .\scripts\windows-only-calls-check.ps1                                    # gate: exit 1 on
#                                                                              # any violation
#   .\scripts\windows-only-calls-check.ps1 -RepoRoot <path>                   # scan a different
#                                                                              # tree
#   .\scripts\windows-only-calls-check.ps1 -RepoRoot <path> -Files a.ps1,b.ps1  # explicit file
#                                                                              # list instead of
#                                                                              # `git ls-files` -
#                                                                              # hermetic unit
#                                                                              # testing without a
#                                                                              # real git repo in
#                                                                              # the fixture

[CmdletBinding()]
param(
    [string]$RepoRoot,
    [string[]]$Files
)

$ErrorActionPreference = 'Stop'

. "$PSScriptRoot/lib/gate-scan.ps1"

if (-not $RepoRoot) { $RepoRoot = Split-Path -Parent $PSScriptRoot }
$RepoRoot = (Resolve-Path -LiteralPath $RepoRoot).Path.TrimEnd('\', '/')

# Legacy WMI cmdlet family - cannot be derived via Get-Command (see header "What
# this catches" section, pattern 2): removed from PowerShell entirely since 6.0, so the pwsh 7
# engine running this gate never has them loaded to enumerate, on any platform. Typed in from
# Microsoft's own Windows PowerShell 5.1 cmdlet reference, not from an encountered case.
$script:LegacyWmiCommandNames = @(
    'Get-WmiObject',
    'Invoke-WmiMethod',
    'Register-WmiEvent',
    'Remove-WmiObject',
    'Set-WmiInstance'
)

# CIM cmdlet family - hardcoded baseline, same treatment as the WMI list above
# and for the same reason: `Get-Command -Module CimCmdlets` cannot be trusted as the SOLE source
# because the module it introspects does not ship in PowerShell 7 on Linux (measured on the CI
# runner, see header "What this catches" section for the corrected Linux-failure story) - on that
# platform the derivation silently enumerates zero cmdlets and the deny list would miss
# Get-CimInstance itself. Twelve names verified locally on Windows against pwsh 7.6, typed in
# here rather than left to introspect-at-scan-time.
$script:BaselineCimCommandNames = @(
    'Get-CimInstance',
    'Get-CimAssociatedInstance',
    'Get-CimClass',
    'Get-CimSession',
    'Invoke-CimMethod',
    'New-CimInstance',
    'New-CimSession',
    'New-CimSessionOption',
    'Register-CimIndicationEvent',
    'Remove-CimInstance',
    'Remove-CimSession',
    'Set-CimInstance'
)

# CIM built-in aliases - pwsh 7 ships one engine built-in
# alias per CIM cmdlet above. These are NOT exported by the CimCmdlets module (verified on
# Windows pwsh 7.6: `Get-Command -Module CimCmdlets` returns exactly the 12 cmdlet names above,
# zero aliases), so the module-derivation fallback below never picks them up on any platform -
# they have to be a hardcoded baseline of their own, the same "enumerate from documentation, not
# introspection" treatment as the two lists above. A literal `gcim -ClassName Win32_Process`
# call is exactly as real a CommandName token as `Get-CimInstance` itself and was, before this
# baseline existed, invisible to this gate on both Windows and Linux (measured on the CI runner:
# CommandNotFoundException there, exactly the Linux-fixture asymmetry the WMI/CIM families above exist
# to catch, just four characters long instead of fifteen). Typed in from PowerShell's own
# built-in alias table (`Get-Alias | Where-Object { $_.Definition -like 'Get-Cim*' -or ... }` on
# Windows pwsh 7.6), not from an encountered case.
$script:BaselineCimAliasNames = @(
    'gcim',
    'icim',
    'ncim',
    'rcim',
    'scim',
    'gcai',
    'gcls',
    'gcms',
    'ncms',
    'ncso',
    'rcie',
    'rcms'
)

# The full Windows-only command-name deny list: the legacy WMI names, the hardcoded CIM cmdlet
# and alias baselines, plus (best-effort only - never the sole source, see
# BaselineCimCommandNames comment above) whatever CimCmdlets actually exports right now on THIS
# platform - a forward-compat bonus on Windows for a cmdlet a future PowerShell release adds
# before the baseline above is updated by hand; on Linux, where the module is absent, this half
# simply contributes nothing and the baselines alone carry the family. A HashSet with the
# case-insensitive comparer matches PowerShell's own command-name matching (PowerShell command
# and parameter names are case-insensitive everywhere else in this gate too, see the
# -WindowStyle lowercase test).
function Get-WindowsOnlyCommandNameSet {
    $names = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($n in $script:LegacyWmiCommandNames) { [void]$names.Add($n) }
    foreach ($n in $script:BaselineCimCommandNames) { [void]$names.Add($n) }
    foreach ($n in $script:BaselineCimAliasNames) { [void]$names.Add($n) }
    $cimCmdlets = @(Get-Command -Module CimCmdlets -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Name)
    foreach ($n in $cimCmdlets) { [void]$names.Add($n) }
    return $names
}
$script:WindowsOnlyCommandNames = Get-WindowsOnlyCommandNameSet

# The deny list this gate builds must not be able to silently collapse to
# empty or truncated and still report "ok" - the same distinction this repo's gates already draw
# between "did not determine" and "determined clean" for an empty file scan (gate-scan.ps1),
# applied here to the OTHER input a scanning gate depends on: not just what it
# reads, but what it is looking for. A known-name canary, not a bare count check: a HashSet that
# lost only the CIM half (a future edit deletes BaselineCimCommandNames, or narrows the merge
# above) still has a nonzero count from the five WMI names alone, so ">0" would stay green while
# missing exactly the CIM family this gate was extended to catch. Exit 2 (setup/config failure), not 1 (a
# real finding) - same convention Assert-GateScanNonEmpty already uses for this class of failure.
if (-not $script:WindowsOnlyCommandNames.Contains('Get-CimInstance')) {
    Write-Host ''
    Write-Host 'FATAL: the Windows-only command-name deny list does not contain Get-CimInstance -' -ForegroundColor Red
    Write-Host 'a name this gate always ships as a hardcoded baseline, so its' -ForegroundColor Red
    Write-Host 'absence means the deny-list construction itself is broken, not that the name is' -ForegroundColor Red
    Write-Host 'legitimately absent. Exiting red rather than scanning with a silently truncated' -ForegroundColor Red
    Write-Host 'list.' -ForegroundColor Red
    exit 2
}

# Scope: tracked .ps1 files under scripts/tests/ only - see header "Scope" section for why.
function Get-CandidateFiles([string]$repoRoot, [string[]]$files) {
    if ($files -and $files.Count -gt 0) { return @($files) }

    Push-Location $repoRoot
    try {
        $raw = & git ls-files -- 'scripts/tests'
        if ($LASTEXITCODE -ne 0) {
            throw "git ls-files failed (exit $LASTEXITCODE) in $repoRoot - without the tracked-file list this gate would be guessing."
        }
        return @($raw | Where-Object { $_ -and $_.Trim().Length -gt 0 -and $_.ToLowerInvariant().EndsWith('.ps1') })
    }
    finally { Pop-Location }
}

# Returns one entry per violation found in $fullPath's token stream. $errors from ParseFile are
# not treated as fatal here, same reasoning as ps1-bom-check.ps1: a lexically tokenizable file
# is worth scanning even if a syntax gate elsewhere has its own opinion about it.
function Find-WindowsOnlyTokens([string]$fullPath) {
    $tokens = $null
    $errors = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($fullPath, [ref]$tokens, [ref]$errors)

    $hits = New-Object System.Collections.ArrayList
    foreach ($t in $tokens) {
        if ($t.Kind -eq [System.Management.Automation.Language.TokenKind]::Comment) { continue }

        # -WindowStyle as a real parameter position.
        if ($t -is [System.Management.Automation.Language.ParameterToken] -and $t.Text -match '(?i)^-WindowStyle$') {
            [void]$hits.Add([pscustomobject]@{
                    Line   = $t.Extent.StartLineNumber
                    Kind   = 'WindowStyleParameter'
                    Detail = $t.Text
                })
            continue
        }

        # A known Windows-only WMI/CIM cmdlet used as a real command name. The
        # CommandName flag - not the token's concrete subtype - is what marks "this token names
        # the command being invoked", the same reasoning as the header's "What this catches"
        # section: a bareword command name is a StringLiteralToken with Kind=Generic, not a
        # dedicated command-token kind.
        if (($t.TokenFlags -band [System.Management.Automation.Language.TokenFlags]::CommandName) -ne 0 `
                -and $script:WindowsOnlyCommandNames.Contains($t.Text)) {
            [void]$hits.Add([pscustomobject]@{
                    Line   = $t.Extent.StartLineNumber
                    Kind   = 'WindowsOnlyCommand'
                    Detail = $t.Text
                })
        }
    }
    return @($hits)
}

# --- Entry point ---------------------------------------------------------------------------

Write-Host '== Windows-only calls in scripts/tests check ==' -ForegroundColor Cyan

# @(): Windows PowerShell 5.1 unrolls a ONE-element collection returned from a function into a
# bare scalar. For the string list here that is currently harmless - a scalar string's .Count is
# 1, measured, not assumed - so this wrap is defensive, not a bug fix: it pins the shape the
# count is read from instead of leaving it to a per-type quirk. (The same collapse IS a live bug
# when the elements are objects: see adr-status-check.ps1, where the unrolled pscustomobject's
# .Count is $null and binds to an [int] parameter as 0.) This script declares
# `#Requires -Version 7`, so 5.1 never runs it anyway - the wrap is for uniformity across
# the scanning gates, not for an engine this file can reach.
$candidateFiles = @(Get-CandidateFiles $RepoRoot $Files)
Write-Host ("Scanning {0} tracked scripts/tests/**/*.ps1 file(s)" -f $candidateFiles.Count)

$violations = New-Object System.Collections.ArrayList
$scannedCount = 0

foreach ($relPath in $candidateFiles) {
    $normalizedRel = ($relPath -replace '\\', '/')
    if ([System.IO.Path]::GetExtension($normalizedRel).ToLowerInvariant() -ne '.ps1') { continue }

    $full = Join-Path $RepoRoot $normalizedRel
    if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { continue }
    $scannedCount++

    foreach ($hit in (Find-WindowsOnlyTokens $full)) {
        [void]$violations.Add([pscustomobject]@{
                File   = $normalizedRel
                Line   = $hit.Line
                Kind   = $hit.Kind
                Detail = $hit.Detail
            })
    }
}

Assert-GateScanNonEmpty -Gate 'windows-only-calls' -What 'scripts/tests/**/*.ps1 file(s)' `
    -Candidates $candidateFiles.Count -Scanned $scannedCount `
    -Hint 'scripts/tests/ moved or was renamed, the git pathspec no longer matches it, or -RepoRoot points somewhere without it'

if ($violations.Count -gt 0) {
    Write-Host ("Windows-only call(s) found: {0}" -f $violations.Count) -ForegroundColor Red
    foreach ($v in $violations) {
        Write-Host ("  {0}:{1} [{2}] {3}" -f $v.File, $v.Line, $v.Kind, $v.Detail) -ForegroundColor Red
    }
    Write-Host ''
    Write-Host 'A scripts/tests/**/*.ps1 file contains a construct that only works on Windows.' -ForegroundColor Red
    Write-Host 'This repo''s CI runner is Linux (verify lane) - an unguarded' -ForegroundColor Red
    Write-Host 'Windows-only call reaches it and fails there, not locally.' -ForegroundColor Red
    Write-Host ''
    Write-Host 'WindowStyleParameter: guard it behind Test-IsWindowsPlatform (scripts/lib/' -ForegroundColor Red
    Write-Host 'platform.ps1), the same way commit 280c4fd fixed the original case -' -ForegroundColor Red
    Write-Host 'splat the Windows-only parameter/value in only when Test-IsWindowsPlatform' -ForegroundColor Red
    Write-Host 'returns true; a literal -WindowStyle token reds even inside an if-guard (this' -ForegroundColor Red
    Write-Host 'gate does no control-flow analysis).' -ForegroundColor Red
    Write-Host ''
    Write-Host 'WindowsOnlyCommand (Get-CimInstance and the rest of the WMI/CIM family): a' -ForegroundColor Red
    Write-Host 'literal call here reds the same way, guarded or not - it is the exact shape that' -ForegroundColor Red
    Write-Host 'broke a Linux-runner fixture (it threw instead of killing the process). Move the' -ForegroundColor Red
    Write-Host 'call behind a helper OUTSIDE scripts/tests/ (out of this' -ForegroundColor Red
    Write-Host 'gate''s scope), the way scripts/lib/process-tree.ps1''s Get-ProcessParentPairs already' -ForegroundColor Red
    Write-Host 'does, and call the helper by name from the test instead.' -ForegroundColor Red
    exit 1
}

Write-Host 'ok: no Windows-only call found in scripts/tests/**/*.ps1' -ForegroundColor Green
exit 0
