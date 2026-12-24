# TASK-013 AC-3 self-tests for scripts/link-check.ps1. Fixtures are built dynamically under the
# per-PID scratch lock root (same approach as context-size.tests.ps1, not the static
# scripts/architecture-eval/tests/fixtures/<name>/ convention) - the tree needed per case is a
# handful of small markdown files, and inlining them keeps the fixture next to the assertion it
# proves instead of splitting the reader's attention across two files for a one-line scenario.

. "$PSScriptRoot\_harness.ps1"

$linkCheckScript = Join-Path $script:RepoRoot "scripts\link-check.ps1"
$script:FixtureRoot = Join-Path $script:LockRoot "link-check-scratch"

function New-Fixture([string]$name) {
    $root = Join-Path $script:FixtureRoot $name
    New-Item -ItemType Directory -Force -Path (Join-Path $root "docs\decisions") | Out-Null
    New-Item -ItemType Directory -Force -Path (Join-Path $root "docs\tasks") | Out-Null
    New-Item -ItemType Directory -Force -Path (Join-Path $root "worklogs") | Out-Null
    # Get-ScopeFiles' `/**` branch now reads candidates via Get-TrackedFiles
    # (`git ls-files`), not a raw Get-ChildItem walk, so a fixture root that is just a bare
    # directory tree - which is what every one of these fixtures was before this issue - no
    # longer works: `git ls-files` outside a git repository fails outright ("not a git
    # repository"), which is exactly the fail-closed behavior Get-TrackedFiles is supposed to
    # have (a silent empty result here would have hidden the glob branch never finding
    # anything, the same class of bug this whole issue exists to prevent elsewhere). Each
    # fixture is therefore its own tiny real git repository; Write-FixtureFile below stages
    # (git add) every file it writes, so the fixture's tracked set stays in lockstep with what
    # actually got written to disk, with no separate "don't forget to commit" step to skip.
    & git -C $root init -q 2>&1 | Out-Null
    & git -C $root config user.email "link-check-tests@localhost" 2>&1 | Out-Null
    & git -C $root config user.name "link-check-tests" 2>&1 | Out-Null
    return $root
}

function Write-FixtureFile([string]$root, [string]$relPath, [string]$content) {
    $full = Join-Path $root $relPath
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $full) | Out-Null
    [System.IO.File]::WriteAllText($full, $content, [System.Text.UTF8Encoding]::new($false))
    & git -C $root add -- $relPath 2>&1 | Out-Null
}

# Writes a file WITHOUT staging it, so a caller can prove the untracked side
# of the tracked/untracked distinction Get-TrackedFiles exists to enforce (mirrors
# Write-FixtureFile exactly, minus the `git add`).
function Write-UntrackedFixtureFile([string]$root, [string]$relPath, [string]$content) {
    $full = Join-Path $root $relPath
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $full) | Out-Null
    [System.IO.File]::WriteAllText($full, $content, [System.Text.UTF8Encoding]::new($false))
}

# Runs the real script as a child process (own process, file-redirected streams) - same reason as
# every other *.tests.ps1 in this folder: $ErrorActionPreference = "Stop" here would turn a
# merged native stderr line into a terminating error instead of captured output.
function Invoke-LinkCheck([string]$root, [string]$baselinePath, [switch]$WriteBaseline) {
    $outFile = Get-OutPath "link-check-$([guid]::NewGuid().ToString('N').Substring(0,8))"
    $writeFlag = if ($WriteBaseline) { ' -WriteBaseline' } else { '' }
    $cmd = "& '$linkCheckScript' -RepoRoot '$root' -BaselinePath '$baselinePath'$writeFlag"
    $p = Start-Child $cmd $outFile
    $p.WaitForExit()
    $text = if (Test-Path $outFile) { Get-Content -LiteralPath $outFile -Raw -Encoding UTF8 } else { "" }
    return [pscustomobject]@{ ExitCode = $p.ExitCode; Output = $text }
}

# --- Get-ScopeFiles must not lowercase the literal filesystem path -----------------------------
#
# Root cause (confirmed on a real Linux VPS): Get-ScopeFiles used to store
# `Get-NormalizedPath $rel` - LOWERCASED - as the scope file's own path, and Find-LinkViolations
# later joins that value straight onto $repoRoot for `Get-Content -LiteralPath`. On a
# case-INSENSITIVE filesystem (Windows, macOS) a lowercased `agents.md` transparently resolves to
# the real on-disk `AGENTS.md`, which is exactly why this was invisible on every platform this
# gate had ever been run on until a real case-sensitive Linux checkout hit it and the script
# aborted with "Cannot find path '.../agents.md' because it does not exist."
#
# A green run of THIS test on Windows proves nothing by itself, by the same logic - the defect is
# only observable as an I/O failure on a case-sensitive filesystem. So this does not rely on
# actual case-sensitive I/O failing; it calls Get-ScopeFiles directly and asserts, with
# CASE-SENSITIVE string comparison ([string]::Equals(..., [StringComparison]::Ordinal) /
# -ccontains, never the default case-insensitive -eq/-contains), that the path it returns is
# character-for-character identical to the real on-disk name. Before the fix, Get-ScopeFiles
# always returns the lowercased form, so this assertion fails deterministically on ANY OS
# (Windows included) - it does not depend on the host's filesystem being case-sensitive. After the
# fix it passes on any OS too.
#
# Dot-sources link-check.ps1 inside a plain function (not at this file's own script scope) so the
# script's own top-level variables/functions stay local to that one call and never leak into this
# test file's scope - same isolation reasoning as the function boundary itself provides for any
# dot-source. link-check.ps1's own `$MyInvocation.InvocationName -ne '.'` guard (added for this
# issue, same pattern as scripts/roadmap-link-check.ps1's identical guard) is what stops the
# dot-source from also running a live top-level scan-and-`exit` here - without it, dot-sourcing
# the file would call `exit 0`/`exit 1` and kill this entire test process, not just the one call.
function Get-ScopeFilesForFixture([string]$root, [string[]]$scope) {
    . $linkCheckScript -RepoRoot $root -BaselinePath (Join-Path $root "unused-baseline.json") -Scope $scope
    return Get-ScopeFiles $RepoRoot $Scope
}

Write-Case "Case-preserving scope: Get-ScopeFiles returns the original-case relative path for a literal scope entry (non-glob branch), not lowercased"
$r18 = New-Fixture "scope-files-case-literal"
Write-FixtureFile $r18 "AGENTS.md" "# AGENTS`n"
$scopeFiles18 = @(Get-ScopeFilesForFixture $r18 @('AGENTS.md'))
Test-Case "Get-ScopeFiles found exactly the one scoped file" ($scopeFiles18.Count -eq 1) ($scopeFiles18 -join ', ')
Test-Case "returned path is case-IDENTICAL to the real on-disk name (AGENTS.md, not agents.md) - exact ordinal comparison, not PowerShell's default case-insensitive -eq" `
    ($scopeFiles18.Count -eq 1 -and [string]::Equals($scopeFiles18[0], 'AGENTS.md', [StringComparison]::Ordinal)) `
    ($scopeFiles18 -join ', ')

Write-Case "Case-preserving scope: Get-ScopeFiles returns the original-case relative path for a glob-expanded entry too (docs/**), not lowercased"
$r19 = New-Fixture "scope-files-case-glob"
Write-FixtureFile $r19 "docs/decisions/ADR-001-Sample.md" "# ADR-001`n"
$scopeFiles19 = @(Get-ScopeFilesForFixture $r19 @('docs/decisions/**'))
Test-Case "Get-ScopeFiles found exactly the one scoped file" ($scopeFiles19.Count -eq 1) ($scopeFiles19 -join ', ')
Test-Case "glob-expanded path is case-IDENTICAL to the real on-disk name (case-sensitive -ccontains, not the default -contains)" `
    ($scopeFiles19 -ccontains 'docs/decisions/ADR-001-Sample.md') `
    ($scopeFiles19 -join ', ')

# --- The `/**` glob branch reads the git INDEX, not the raw working tree -----------------------
#
# Proves the actual defect class this issue exists to fix, not just that the conversion compiles:
# an UNTRACKED file dropped into a `/**`-scoped directory (the shape a stray scratch file from a
# concurrent worktree, or a half-finished uncommitted edit, would take) must not change what
# Get-ScopeFiles reports - only `git add`ing it (entering the index) may. Before this issue,
# Get-ScopeFiles walked the filesystem with Get-ChildItem, so both sides of this test would have
# come out identical (both "found") - that silent equality is exactly the bug.
Write-Case "Index-backed scope: an untracked file under a /** scope is invisible; the same file staged into the index is not"
$r22 = New-Fixture "scope-files-tracked-vs-untracked"
Write-FixtureFile $r22 "docs/decisions/ADR-100-Tracked.md" "# ADR-100`n"
Write-UntrackedFixtureFile $r22 "docs/decisions/ADR-101-Untracked.md" "# ADR-101`n"
$scopeFiles22a = @(Get-ScopeFilesForFixture $r22 @('docs/decisions/**'))
Test-Case "the untracked file is excluded from the scope" (
    $scopeFiles22a -notcontains 'docs/decisions/ADR-101-Untracked.md'
) ($scopeFiles22a -join ', ')
Test-Case "the tracked file is still included alongside it" (
    $scopeFiles22a -ccontains 'docs/decisions/ADR-100-Tracked.md'
) ($scopeFiles22a -join ', ')

& git -C $r22 add -- "docs/decisions/ADR-101-Untracked.md" 2>&1 | Out-Null
$scopeFiles22b = @(Get-ScopeFilesForFixture $r22 @('docs/decisions/**'))
Test-Case "staging the SAME file into the index (git add, no commit needed) flips it to included" (
    $scopeFiles22b -ccontains 'docs/decisions/ADR-101-Untracked.md'
) ($scopeFiles22b -join ', ')

# Review finding: a tracked file deleted from disk (still in the index, not yet
# `git rm`-ed) must not crash the real gate. Before Get-TrackedFiles filtered candidates down
# to entries that actually exist on disk, this state made link-check.ps1 throw unhandled at
# `Get-Content -LiteralPath $fullPath -Raw` (Cannot find path '...' because it does not exist)
# instead of producing a verdict - a legitimate working-tree state (delete a doc, run a check
# before staging the deletion) read as a crash, not a red/green answer.
Write-Case "Index-backed scope: an unstaged deletion of an unreferenced tracked .md does not crash the gate"
$r23 = New-Fixture "unstaged-deletion-no-crash"
# A second, untouched tracked file keeps the scan non-empty (the gate-scan empty-scan contract)
# once the deleted one drops out - this test is about surviving the deletion, not about an
# empty-scope scan, which is a separate, already-covered case.
Write-FixtureFile $r23 "docs/decisions/ADR-199-Present.md" "# ADR-199`n"
Write-FixtureFile $r23 "docs/decisions/ADR-200-Deleted.md" "# ADR-200`n"
Remove-Item -LiteralPath (Join-Path $r23 "docs/decisions/ADR-200-Deleted.md") -Force
# Deliberately no `git rm`/`git add` - the index still has the old blob for this path.
$b23 = Join-Path $r23 "baseline.json"
$res23 = Invoke-LinkCheck $r23 $b23
Test-Case "exit 0 - the deleted-from-disk file does not crash the scan" ($res23.ExitCode -eq 0) $res23.Output
Test-Case "reports the normal clean verdict, not an unhandled exception" ($res23.Output -match 'no new dangling references') $res23.Output

# --- live link -------------------------------------------------------------------------

Write-Case "live link resolves - no violation"
$r1 = New-Fixture "live-link"
Write-FixtureFile $r1 "docs/tasks/README.md" "# README`n"
Write-FixtureFile $r1 "docs/tasks/A.md" "See [README](README.md) for details.`n"
$b1 = Join-Path $r1 "baseline.json"
$res1 = Invoke-LinkCheck $r1 $b1
Test-Case "exit 0 on a live link" ($res1.ExitCode -eq 0) $res1.Output
Test-Case "reports a clean run" ($res1.Output -match 'ok: no new dangling references') $res1.Output

# --- broken link (not in baseline -> red) ------------------------------------------------

Write-Case "broken link, no baseline - fails"
$r2 = New-Fixture "broken-link"
Write-FixtureFile $r2 "docs/tasks/A.md" "See [Missing](MISSING.md) for details.`n"
$b2 = Join-Path $r2 "baseline.json"
$res2 = Invoke-LinkCheck $r2 $b2
Test-Case "exit 1 on an unbaselined broken link" ($res2.ExitCode -eq 1) $res2.Output
Test-Case "reports the broken target" ($res2.Output -match 'MISSING\.md') $res2.Output

# --- broken link in baseline (green) + a new file with a broken link (red) ----------------

Write-Case "broken link captured into baseline via -WriteBaseline, then stays green"
$r3 = New-Fixture "baseline-ratchet"
Write-FixtureFile $r3 "docs/tasks/A.md" "See [Missing](MISSING.md) for details.`n"
$b3 = Join-Path $r3 "baseline.json"
$write3 = Invoke-LinkCheck $r3 $b3 -WriteBaseline
Test-Case "-WriteBaseline exits 0" ($write3.ExitCode -eq 0) $write3.Output
Test-Case "-WriteBaseline captured exactly 1 entry" ($write3.Output -match 'Baseline written: 1 entry') $write3.Output
Test-Case "baseline.json was created" (Test-Path -LiteralPath $b3) "not found: $b3"

$rerun3 = Invoke-LinkCheck $r3 $b3
Test-Case "baselined broken link: exit 0 (legacy debt, not gated)" ($rerun3.ExitCode -eq 0) $rerun3.Output
Test-Case "baselined broken link: reported as legacy, not new" ($rerun3.Output -match 'Legacy \(baselined, not gated\): 1') $rerun3.Output

Write-Case "a NEW file with a broken link fails even while old debt stays baselined"
Write-FixtureFile $r3 "docs/tasks/B.md" "See [AlsoMissing](ALSO-MISSING.md) too.`n"
$res3b = Invoke-LinkCheck $r3 $b3
Test-Case "exit 1 - the new file's violation is not in baseline" ($res3b.ExitCode -eq 1) $res3b.Output
Test-Case "exactly 1 NEW violation (only B.md, A.md stays legacy)" ($res3b.Output -match 'NEW dangling reference\(s\): 1') $res3b.Output
Test-Case "new violation names the new file" ($res3b.Output -match 'B\.md.*ALSO-MISSING\.md') $res3b.Output
Test-Case "the pre-existing A.md violation is still counted as legacy, not new" ($res3b.Output -match 'Legacy \(baselined, not gated\): 1') $res3b.Output

Write-Case "-WriteBaseline records the session from the old variable name; the new name wins when both are set"
. (Join-Path $script:RepoRoot "scripts\lib\legacy-env.ps1")
$legacyAgent = Get-AnwisaLegacyEnvName -Name 'ANWISA_AGENT'
$savedAgent = @{ new = $env:ANWISA_AGENT; old = [Environment]::GetEnvironmentVariable($legacyAgent) }
$rAgent = New-Fixture "baseline-captured-by"
Write-FixtureFile $rAgent "docs/tasks/A.md" "See [Missing](MISSING.md) for details.`n"
$bAgent = Join-Path $rAgent "baseline.json"
try {
    foreach ($case in @(
            @{ new = $null; old = 'old-session'; expected = 'old-session'; label = 'old name only' },
            @{ new = 'new-session'; old = 'old-session'; expected = 'new-session'; label = 'both names' },
            @{ new = $null; old = $null; expected = 'unknown'; label = 'neither name' })) {
        [Environment]::SetEnvironmentVariable('ANWISA_AGENT', $case.new)
        [Environment]::SetEnvironmentVariable($legacyAgent, $case.old)
        $writeAgent = Invoke-LinkCheck $rAgent $bAgent -WriteBaseline
        $capturedBy = if (Test-Path -LiteralPath $bAgent) { (@(Get-Content -LiteralPath $bAgent -Raw -Encoding UTF8 | ConvertFrom-Json))[0].capturedBy } else { $null }
        Test-Case "$($case.label): capturedBy is $($case.expected)" ($writeAgent.ExitCode -eq 0 -and $capturedBy -eq $case.expected) "exit $($writeAgent.ExitCode), capturedBy '$capturedBy'"
    }
}
finally {
    [Environment]::SetEnvironmentVariable('ANWISA_AGENT', $savedAgent.new)
    [Environment]::SetEnvironmentVariable($legacyAgent, $savedAgent.old)
}

# --- TASK-016: a second occurrence of an already-baselined pair -------------
#
# A literal reproduction of a review finding: the baseline knows ONE broken link to
# target X from file A. A SECOND, independent broken link to the SAME target X (same
# rule+source+target - hence the same fingerprint) is added to file A. Before TASK-016 the gate
# treated the fingerprint as already known and stayed green for both links at once - the
# second one, textually new, was invisible. The baseline here records count=1 for this pair;
# once occurrences becomes 2, exactly 1 (2 - 1) must be new.
Write-Case "TASK-016 AC-2: a second independent occurrence of an already-baselined (source, target) pair is caught"
$r10 = New-Fixture "second-occurrence"
Write-FixtureFile $r10 "docs/tasks/A.md" "First broken ref: [Missing](MISSING.md).`n"
$b10 = Join-Path $r10 "baseline.json"
$write10 = Invoke-LinkCheck $r10 $b10 -WriteBaseline
Test-Case "-WriteBaseline captures exactly 1 entry (count=1 for the pair)" ($write10.Output -match 'Baseline written: 1 entry') $write10.Output
$rerun10a = Invoke-LinkCheck $r10 $b10
Test-Case "single occurrence baselined: exit 0" ($rerun10a.ExitCode -eq 0) $rerun10a.Output

# Same source file, same broken target, a DIFFERENT line - a textually new, independent
# occurrence of the identical (rule, source, target) fingerprint.
Write-FixtureFile $r10 "docs/tasks/A.md" "First broken ref: [Missing](MISSING.md).`nSecond broken ref, same target: [AlsoMissing](MISSING.md).`n"
$res10b = Invoke-LinkCheck $r10 $b10
Test-Case "THE FIX: second occurrence of the same pair is red, not silently legacy (exit 1)" ($res10b.ExitCode -eq 1) $res10b.Output
Test-Case "exactly 1 NEW violation (2 current occurrences - 1 baselined = 1 new)" ($res10b.Output -match 'NEW dangling reference\(s\): 1') $res10b.Output
Test-Case "1 occurrence still counted as legacy (the baselined one)" ($res10b.Output -match 'Legacy \(baselined, not gated\): 1') $res10b.Output

# --- link inside worklogs/ (ignored) ------------------------------------------------------

Write-Case "a broken link inside worklogs/ is never scanned - out of scope by construction (AC-3)"
$r4 = New-Fixture "worklogs-out-of-scope"
Write-FixtureFile $r4 "worklogs/2026-08-09T0000-test.md" "Review. Not required reading.`n`nSee [Missing](MISSING.md).`n"
# One real in-scope document, deliberately clean. Without it the fixture's whole scope resolves
# to zero files, and that is an empty scan (exit 2), not a pass - which would
# make this case prove nothing about worklogs/ being out of scope.
Write-FixtureFile $r4 "AGENTS.md" "# Router`n`nNo links here.`n"
$b4 = Join-Path $r4 "baseline.json"
$res4 = Invoke-LinkCheck $r4 $b4
Test-Case "worklogs/ is not in the default scope - clean run despite the broken link inside it" ($res4.ExitCode -eq 0) $res4.Output

# --- anchor link #L42 ------------------------------------------------------------------

Write-Case "a GitHub-style line anchor (#L42 / #L258-L263) is stripped, not treated as part of the path"
$r5 = New-Fixture "anchor-link"
Write-FixtureFile $r5 "docs/decisions/ADR-001-test-runner.md" "# ADR-001`n`nline 2`n"
Write-FixtureFile $r5 "docs/tasks/A.md" "See [ADR-001](../decisions/ADR-001-test-runner.md#L42) and [range](../decisions/ADR-001-test-runner.md#L1-L2).`n"
$b5 = Join-Path $r5 "baseline.json"
$res5 = Invoke-LinkCheck $r5 $b5
Test-Case "anchored link to an existing file resolves clean" ($res5.ExitCode -eq 0) $res5.Output

# --- path containing spaces ------------------------------------------------------------------------

Write-Case "a link target containing spaces, wrapped in <...>, resolves correctly"
$r6 = New-Fixture "path-with-spaces"
Write-FixtureFile $r6 "docs/decisions/my file.md" "# spaced file name`n"
Write-FixtureFile $r6 "docs/tasks/A.md" "See [ref](<../decisions/my file.md>) for details.`n"
$b6 = Join-Path $r6 "baseline.json"
$res6 = Invoke-LinkCheck $r6 $b6
Test-Case "exit 0 - space in path did not break resolution" ($res6.ExitCode -eq 0) $res6.Output

Write-Case "a link target containing spaces that genuinely does not exist is still caught as broken"
$r7 = New-Fixture "path-with-spaces-broken"
Write-FixtureFile $r7 "docs/tasks/A.md" "See [ref](<../decisions/does not exist.md>) for details.`n"
$b7 = Join-Path $r7 "baseline.json"
$res7 = Invoke-LinkCheck $r7 $b7
Test-Case "exit 1 - broken spaced path is not silently skipped" ($res7.ExitCode -eq 1) $res7.Output

# --- inline-path form (docs/, scripts/, src/) -----------------------------------------------

Write-Case "inline-code path form: docs/scripts/src prefix is checked, bare filename is not"
$r8 = New-Fixture "inline-path"
# Single-quoted: the fixture body needs literal backticks (Markdown inline-code spans), and a
# PowerShell double-quoted string would need its own backtick-escaping of those same backticks -
# not worth the confusion for content that is never actually interpreted as PowerShell.
Write-FixtureFile $r8 "docs/tasks/A.md" ('Referenced by `docs/tasks/README.md:27` but not by `AI_WORKFLOW.md`.' + "`n")
$b8 = Join-Path $r8 "baseline.json"
$res8 = Invoke-LinkCheck $r8 $b8
Test-Case "docs/-prefixed inline path with a trailing :27 line spec is checked and reported broken" ($res8.ExitCode -eq 1 -and $res8.Output -match 'README\.md') $res8.Output
Test-Case "a bare backtick filename with no docs/scripts/src prefix is not gated at all" ($res8.Output -notmatch 'AI_WORKFLOW') $res8.Output

Write-Case "a hyphen line-range spec (docs/tasks/TASK-007-architecture-eval.md:30's `` `src/shared/NetworkEvents.lua:12-27` `` form) is stripped, not left dangling with a stray colon"
$r8b = New-Fixture "inline-path-range"
Write-FixtureFile $r8b "src/shared/NetworkEvents.lua" "-- placeholder`n"
Write-FixtureFile $r8b "docs/tasks/A.md" ('See `src/shared/NetworkEvents.lua:12-27` and `docs/tasks/README.md:5,80,135,203`.' + "`n")
$b8b = Join-Path $r8b "baseline.json"
$res8b = Invoke-LinkCheck $r8b $b8b
# README.md itself does not exist in this fixture, so exactly 1 violation is expected - if the
# hyphen range were left unstripped it would ALSO misreport the existing NetworkEvents.lua file
# as broken (2 violations instead of 1), which is exactly the bug this case regression-tests.
Test-Case "exit 1 - only the genuinely missing README.md is reported" ($res8b.ExitCode -eq 1) $res8b.Output
Test-Case "exactly 1 violation (the range-stripped NetworkEvents.lua reference resolves clean)" ($res8b.Output -match 'NEW dangling reference\(s\): 1') $res8b.Output
Test-Case "the reported violation is README.md, not the hyphen-range NetworkEvents.lua one" ($res8b.Output -match 'README\.md' -and $res8b.Output -notmatch 'NetworkEvents') $res8b.Output

# --- glob patterns are not paths -------------------------------------------------------------

Write-Case "a glob pattern like src/** does not crash the scanner and is not reported"
$r9 = New-Fixture "glob-pattern"
Write-FixtureFile $r9 "docs/tasks/A.md" ('Frozen: `scripts/tests/*.tests.ps1` and `src/**`.' + "`n")
$b9 = Join-Path $r9 "baseline.json"
$res9 = Invoke-LinkCheck $r9 $b9
Test-Case "glob patterns do not crash the gate" ($res9.ExitCode -eq 0) $res9.Output

# --- placeholder instead of a path -------------------------------------------------------------
#
# Prose in this repo shows link SYNTAX as an example instead of writing a link: ADR-005 §"3."
# literally contains a backtick-wrapped `[...](...)` to say "no markdown link to AI_WORKFLOW.md is
# left". $mdLinkRegex cannot tell an example from a link and handed `...` on as a target. That was
# green on Windows purely by accident of Win32 path canonicalization - trailing dots are stripped,
# so <repo>/docs/decisions/... collapsed back onto the docs/decisions directory itself and
# Test-Path was true. POSIX has no such rule: `...` is an ordinary directory name, nothing is
# there, and the identical prose turned the gate red on macOS. The gate had been green on
# Windows because of a path-normalization quirk, not because the target was ever checked - which
# is why the fix (Test-HasPlaceholderSegment in link-check.ps1) decides "not a checkable path"
# deterministically, before any GetFullPath, in BOTH resolvers.
#
# What that history means for these cases: an ASCII-dot case whose placeholder is the LAST segment
# (`...`, `<...>`, `...#L4`, `....`, `docs/...`, `docs/...:27`) collapses back onto a directory that
# exists, so it was already green on Windows for the wrong reason and there it only pins that the
# behavior did not change. Red before the fix on BOTH platforms - and therefore what makes this
# regression mean something on Windows CI - are the U+2026 pair (Win32 collapses trailing dots, not
# an ellipsis) and the two `.../B.md` spellings, whose Win32 collapse lands on docs/B.md, which does
# not exist.

Write-Case "AC-4: a dots-only link target is not resolved as a path (the ADR-005 [...](...) prose verbatim)"
$r11 = New-Fixture "placeholder-md-target"
# Single-quoted, same reason as the inline-path fixture above: the fixture body needs literal
# backticks, and double-quoting would mean escaping every one of them with another backtick.
Write-FixtureFile $r11 "docs/tasks/A.md" (
    'Rechecked 2026-08-09: no markdown link `[...](...)` to AI_WORKFLOW.md is left.' + "`n" +
    # The filter has to run AFTER Resolve-MarkdownTarget unwraps CommonMark's <> form, or this
    # spelling of the same placeholder would sail past it.
    'Angle form: [syntax](<...>).' + "`n" +
    # ...and after Remove-Anchor, or the anchor would still be glued to the target here.
    'With a line anchor: [syntax](...#L4).' + "`n" +
    # Four dots: the rule is "an all-dots segment with at least three of them", not "exactly three".
    'Four dots: [syntax](....).' + "`n" +
    # Per SEGMENT, not over the whole target - a whole-target-is-dots rule would miss this one,
    # where the placeholder stands next to a `..` that is a genuine path segment.
    'Placeholder segment beside a real one: [syntax](../.../B.md).' + "`n"
)
$b11 = Join-Path $r11 "baseline.json"
$res11 = Invoke-LinkCheck $r11 $b11
Test-Case "exit 0 - an all-dots segment is never handed to GetFullPath as a path" ($res11.ExitCode -eq 0) $res11.Output
Test-Case "clean run - nothing baselined, the targets simply are not checkable paths" ($res11.Output -match 'ok: no new dangling references') $res11.Output

# U+2026 built from its code point, never written as a literal: this file has no BOM, and Windows
# PowerShell 5.1 reads a BOM-less .ps1 in the ANSI codepage - a non-ASCII literal in EXECUTABLE
# content (unlike the comments above) would be mangled or fail to parse there. Same construction
# and same reason as Get-CyrillicSample in gh-comment.tests.ps1, and as
# $script:PlaceholderSegmentChars in link-check.ps1 itself.
$ellipsis = [char]0x2026

Write-Case "AC-4: the one-character ellipsis U+2026 is a placeholder too - the case that proves the fix on Windows as well"
$r12 = New-Fixture "placeholder-ellipsis"
Write-FixtureFile $r12 "docs/tasks/A.md" (
    'Markdown form: [syntax](' + $ellipsis + ').' + "`n" +
    'Inline-path form: `docs/' + $ellipsis + '`.' + "`n"
)
$b12 = Join-Path $r12 "baseline.json"
$res12 = Invoke-LinkCheck $r12 $b12
Test-Case "exit 0 - the ellipsis is skipped, and unlike trailing dots Win32 never collapsed it away" ($res12.ExitCode -eq 0) $res12.Output
Test-Case "clean run - neither the markdown nor the inline spelling is checked as a path" ($res12.Output -match 'ok: no new dangling references') $res12.Output

Write-Case "AC-4: the filter runs in the inline-path resolver too, not only in the markdown one"
$r13 = New-Fixture "placeholder-inline"
# These catch a fix applied to Resolve-MarkdownTarget alone (so does the inline line of the
# ellipsis fixture above): the inline form has its own copy of the pre-filter chain and would
# otherwise stay red on POSIX.
Write-FixtureFile $r13 "docs/tasks/A.md" (
    'Whole tail: `docs/...`.' + "`n" +
    'Segment inside a path: `docs/.../B.md`.' + "`n" +
    # Also pins the ORDER: the :N line spec is stripped first, so what reaches the filter is the
    # bare `docs/...` and not something ending in a colon.
    'After the line spec is stripped: `docs/...:27`.' + "`n"
)
$b13 = Join-Path $r13 "baseline.json"
$res13 = Invoke-LinkCheck $r13 $b13
Test-Case "exit 0 - a fix landed in Resolve-MarkdownTarget alone would leave these three red" ($res13.ExitCode -eq 0) $res13.Output
Test-Case "clean run - all three inline spellings are skipped, not resolved" ($res13.Output -match 'ok: no new dangling references') $res13.Output

Write-Case "AC-4: the filter is not one character wider than the defect - ordinary broken paths stay red"
$r14 = New-Fixture "placeholder-not-too-broad"
# The danger of a pre-filter is silence: everything it swallows stops being gated at all. These
# six must keep failing. A dot-CONTAINING name is a path an author meant, not an author writing
# "and so on" - only a segment of nothing BUT dots is a placeholder.
Write-FixtureFile $r14 "docs/tasks/A.md" (
    'Plain: [Missing](MISSING.md).' + "`n" +
    # Also the proof that a real `..` segment is still resolved rather than skipped along with
    # the placeholders - the green side of that same pair is the last fixture below.
    'Up a level: [Missing](../decisions/MISSING.md).' + "`n" +
    # The same proof for the OTHER exception, a single `.`, and it has to be a BROKEN target: the
    # green fixture below cannot show this, because a swallowed target exits 0 exactly like a
    # resolved one. Distinct filename, or it would share a fingerprint with the first line here.
    'Dot-relative and missing: [Missing](./MISSING-DOT.md).' + "`n" +
    'Leading dots: [DotFoo](..foo).' + "`n" +
    'Trailing dots: [BDots](B...).' + "`n" +
    'Dots inside: [XDots](x...md).' + "`n"
)
$b14 = Join-Path $r14 "baseline.json"
$res14 = Invoke-LinkCheck $r14 $b14
Test-Case "exit 1 - not one of the six was swallowed by the placeholder filter" ($res14.ExitCode -eq 1) $res14.Output
Test-Case "exactly 6 NEW violations - all six are still checked as paths" ($res14.Output -match 'NEW dangling reference\(s\): 6') $res14.Output
Test-Case "the dot-containing names are named in the report, not silently skipped" ($res14.Output -match '\.\.foo' -and $res14.Output -match 'x\.\.\.md') $res14.Output

Write-Case "AC-4: single-dot and double-dot targets still resolve exactly as before"
$r15 = New-Fixture "dot-paths-still-resolve"
Write-FixtureFile $r15 "docs/tasks/B.md" "# B`n"
Write-FixtureFile $r15 "docs/decisions/B.md" "# B`n"
Write-FixtureFile $r15 "docs/tasks/A.md" (
    'Same directory: [B](./B.md).' + "`n" +
    'Up a level: [B](../decisions/B.md).' + "`n" +
    # A target that is a directory resolves clean, and always did - the filter deliberately lets
    # a segment of one or two dots through, because those ARE path segments.
    'The directory itself: [here](.).' + "`n" +
    'The parent directory: [up](..).' + "`n"
)
$b15 = Join-Path $r15 "baseline.json"
$res15 = Invoke-LinkCheck $r15 $b15
Test-Case "exit 0 - dot-relative links to existing targets still resolve" ($res15.ExitCode -eq 0) $res15.Output
# The positive half only. That the filter did not SWALLOW `./x.md` or `../x.md` is proved by the
# broken dot-relative targets in the fixture above: a skipped target exits 0 here just like a
# resolved one, so this fixture alone could not tell the two apart.
Test-Case "clean run - both spellings resolved, nothing reported" ($res15.Output -match 'ok: no new dangling references') $res15.Output
# --- The six path-illegal characters are filtered on every platform ----------------------------
#
# $script:IllegalPathChars used to be @(GetInvalidPathChars()) + @('*', '?'), and the comment
# above it promised that ", <, >, | were filtered too. GetInvalidPathChars() is platform-
# dependent: those four are in it on Windows and are NOT on macOS/Linux (only NUL is), so before
# the fix this fixture was green on Windows and red on POSIX - the same target, the same repo,
# two verdicts. The fixture below is the proof: every one of the six is prose or a syntax
# example, none of them is a reference to one specific file, and none of them may be reported.
Write-Case 'Path-illegal chars: targets containing ", <, >, | are not paths on any platform, not just Windows'
$r16 = New-Fixture "illegal-path-chars-cross-platform"
Write-FixtureFile $r16 "docs/tasks/A.md" (
    'Alternatives: [either](docs/tasks/A|B.md).' + "`n" +
    'Naming: [pattern](docs/decisions/ADR-<N>-<slug>.md).' + "`n" +
    'Quoted form: [see](docs/tasks/"TASK-000".md).' + "`n" +
    # The same characters through the inline-code form, which goes down Resolve-InlineTarget
    # rather than Resolve-MarkdownTarget - the filter is applied in both, so both are pinned.
    'Inline: `docs/decisions/ADR-<N>-<slug>.md` and `scripts/a|b.ps1`.' + "`n"
)
$b16 = Join-Path $r16 "baseline.json"
$res16 = Invoke-LinkCheck $r16 $b16
Test-Case "exit 0 - none of the six is resolved as a path (was exit 1 on macOS/Linux before the fix)" ($res16.ExitCode -eq 0) $res16.Output
Test-Case "clean run - nothing reported for any of the five targets" ($res16.Output -match 'ok: no new dangling references') $res16.Output

# The other half of the same guarantee: the filter must stay exactly six characters wide. A
# target that merely LOOKS unusual but contains none of them is still a path, and a broken one
# is still red.
Write-Case "Path-illegal chars: the widened filter did not start swallowing ordinary broken paths"
$r17 = New-Fixture "illegal-path-chars-not-too-broad"
Write-FixtureFile $r17 "docs/tasks/A.md" (
    'Ordinary: [one](docs/tasks/MISSING-ONE.md).' + "`n" +
    'Punctuated but legal: [two](docs/tasks/MISSING-TWO!.md).' + "`n" +
    'Inline: `docs/tasks/MISSING-THREE.md`.' + "`n"
)
$b17 = Join-Path $r17 "baseline.json"
$res17 = Invoke-LinkCheck $r17 $b17
Test-Case "exit 1 - broken paths without any of the six are still checked" ($res17.ExitCode -eq 1) $res17.Output
Test-Case "exactly 3 NEW violations - the filter did not widen past the six characters" ($res17.Output -match 'NEW dangling reference\(s\): 3') $res17.Output
Test-Case "all three plain broken targets are named in the report" ($res17.Output -match 'MISSING-ONE\.md' -and $res17.Output -match 'MISSING-TWO!\.md' -and $res17.Output -match 'MISSING-THREE\.md') $res17.Output

# --- Cross-repo reference via a `<repo>:` scheme prefix -----------------------------------------
#
# A reference to a path that genuinely exists in ANOTHER repository (a consumer's own
# docs/process/anwisa-gate-contract.md, discussed by ADR-007, never present in anwisa's own tree)
# used to be indistinguishable from a typo in both forms this gate checks - see link-check.ps1's
# own header comment for the chosen fix. Both cases below prove the marker is recognized in BOTH
# forms, and the fixture right after them proves the filter did not widen past scheme-prefixed
# targets - an ordinary broken docs/ path (no `<repo>:` prefix) still fails.

Write-Case "Cross-repo reference: a `<repo>:path` reference is not resolved as a local path, in either form"
$r20 = New-Fixture "external-repo-reference"
Write-FixtureFile $r20 "docs/tasks/A.md" (
    'Markdown-link form: [contract](example:docs/process/sample-contract.md).' + "`n" +
    # Single-quoted, same reason as every other inline-path fixture above: literal backticks.
    'Inline-code form: `example:docs/process/sample-contract.md`.' + "`n"
)
$b20 = Join-Path $r20 "baseline.json"
$res20 = Invoke-LinkCheck $r20 $b20
Test-Case "exit 0 - neither the markdown-link nor the inline-code cross-repo reference is reported" ($res20.ExitCode -eq 0) $res20.Output
Test-Case "clean run - both forms of the scheme-prefixed reference are skipped, not resolved" ($res20.Output -match 'ok: no new dangling references') $res20.Output

Write-Case "Cross-repo reference: the `<repo>:` filter does not swallow an ordinary broken docs/ path lacking the scheme prefix"
$r21 = New-Fixture "external-repo-reference-not-too-broad"
Write-FixtureFile $r21 "docs/tasks/A.md" (
    'Markdown-link form, no prefix: [contract](docs/process/anwisa-gate-contract.md).' + "`n" +
    'Inline-code form, no prefix: `docs/process/anwisa-gate-contract.md`.' + "`n"
)
$b21 = Join-Path $r21 "baseline.json"
$res21 = Invoke-LinkCheck $r21 $b21
Test-Case "exit 1 - both unprefixed references to the same missing path are still caught as broken" ($res21.ExitCode -eq 1) $res21.Output
Test-Case "exactly 2 NEW violations - one per form, neither swallowed" ($res21.Output -match 'NEW dangling reference\(s\): 2') $res21.Output

Complete-Tests
