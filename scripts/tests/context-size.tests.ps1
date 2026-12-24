# Regression for context-size.ps1, rewritten for the per-role gate.
#
# Before the per-role gate this file tested one flat pool (AGENTS.md's Required Reading Order
# = a fixed list of files, one pooled ceiling). The per-role gate changed the shape entirely:
# AGENTS.md's Required Reading Order now lists per-role entry points (docs/roles/<id>.md),
# each role's own "Required Reading Order" section can pull in further files recursively (not
# just one hop), and each role is checked against its own ceiling instead of one shared
# number. This file's cases were re-derived from that new shape, not patched in place - a
# scratch AGENTS.md that still points straight at a flat file list (the old flat-pool shape)
# no longer resolves any role link at all and would only prove the "no role reference"
# failure path.
#
# Fixture names REFERENCE-A.md/REFERENCE-B.md (renamed from GAME.md/PLATFORM.md): these two
# are generic stand-ins for "some large discover-on-demand reference doc a role's chain might
# pull in", exercising scripts/context-size.ps1's per-file-ceiling feature - they were
# previously named after a product this repository no longer has any connection to (the
# game/platform layer left at the v1.6.5 repo split), which read as orphaned domain-specific
# config in a repository whose own router rule is "carries no product or domain context".
# The feature under test is unchanged; only the fixture names are.
#
# Scratch role ids are deliberately "worker" / "reviewer" / "pm" - the three ids with a real
# ceiling baked into scripts/context-size.ps1's $script:RoleCeilings - so the fencepost/ceiling
# cases below exercise the actual production numbers, not a fourth id invented for the test.
# Those three numbers are duplicated as constants below; keep them in sync with
# scripts/context-size.ps1 by hand (same contract the flat-pool file had with $maxAllowed).
#
# Earlier, this file also covered scripts/context-size.ps1's tolerance for a missing
# external required-reading file (the skill, mounted from outside this repo, which a CI
# checkout of just this repo would not have). Required reading must not depend on anything
# outside this repository, so the skill moved
# in-repo - so that tolerance was removed rather than kept for a hypothetical future external
# entry. The required-reading-outside-the-repo cases below cover that, now at any depth in a
# role's chain, not just AGENTS.md's own direct links.
#
# Runs the real context-size.ps1 against a scratch root (own "scripts" parent, so its
# Split-Path-Parent-of-$PSScriptRoot resolves there), not this project's own AGENTS.md/roles.

. "$PSScriptRoot\_harness.ps1"

# Must match scripts/context-size.ps1's $script:RoleCeilings.
$script:WorkerCeiling = 29000
$script:ReviewerCeiling = 18500
# Kept in sync with scripts/context-size.ps1's real "pm" ceiling (bumped 5000 -> 6600,
# same drift as "worker"/"reviewer"; a further bump to 7200 was considered but reverted on
# review - ceilings are not raised, and context-budget-principles.md
# Rule 3 requires a named closing PR for any ceiling bump, which that change never had - see
# that file's own comment);
# this is the one of the three actually used below for an exact-fencepost body (line 295).
$script:PmCeiling = 6600

$script:ScratchRoot = Join-Path $script:LockRoot "context-size-scratch"
$script:ScratchScripts = Join-Path $script:ScratchRoot "scripts"
$script:ScratchRoles = Join-Path $script:ScratchRoot "docs\roles"
New-Item -ItemType Directory -Force -Path $script:ScratchScripts | Out-Null
New-Item -ItemType Directory -Force -Path $script:ScratchRoles | Out-Null
Copy-Item (Join-Path $script:RepoRoot "scripts\context-size.ps1") (Join-Path $script:ScratchScripts "context-size.ps1")
New-Item -ItemType Directory -Force -Path (Join-Path $script:ScratchScripts "lib") | Out-Null
Copy-Item (Join-Path $script:RepoRoot "scripts\lib\required-reading.ps1") (Join-Path $script:ScratchScripts "lib\required-reading.ps1")

function Write-ScratchFile([string]$relPath, [string]$body) {
    $full = Join-Path $script:ScratchRoot $relPath
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $full) | Out-Null
    [System.IO.File]::WriteAllText($full, $body, [System.Text.UTF8Encoding]::new($false))
}

# The router pair, common to every scratch case.
function Write-ScratchRouters {
    Set-Content -LiteralPath (Join-Path $script:ScratchRoot "CLAUDE.md") -Value "@AGENTS.md" -Encoding UTF8 -NoNewline
}

# The standard three-role AGENTS.md used by most cases: worker's chain pulls in
# REFERENCE-A.md, REFERENCE-B.md, and a shared "skill" file; reviewer's chain pulls in only
# the shared skill file (same file, counted independently per role - the per-role gate's
# point); pm has no further chain at all - a leaf. Mirrors the real repo's role split (worker.md AC-2 rationale
# in scripts/context-size.ps1) at scratch scale.
$script:StandardAgents = "# router`n`n## Required Reading Order`n`n" +
"- [docs/roles/worker.md](docs/roles/worker.md)`n" +
"- [docs/roles/reviewer.md](docs/roles/reviewer.md)`n" +
"- [docs/roles/pm.md](docs/roles/pm.md)`n`n---`n"

$script:WorkerBody = "worker role body`n`n## Required Reading Order`n`n" +
"- [REFERENCE-A.md](../../REFERENCE-A.md)`n" +
"- [REFERENCE-B.md](../../REFERENCE-B.md)`n" +
"- [skill](../../SKILL.md)`n"

$script:ReviewerBody = "reviewer role body`n`n## Required Reading Order`n`n" +
"- [skill](../../SKILL.md)`n"

$script:PmBody = "pm role body, no further reading`n"

function Write-StandardScratch {
    Write-ScratchFile "AGENTS.md" $script:StandardAgents
    Write-ScratchRouters
    Write-ScratchFile "docs/roles/worker.md" $script:WorkerBody
    Write-ScratchFile "docs/roles/reviewer.md" $script:ReviewerBody
    Write-ScratchFile "docs/roles/pm.md" $script:PmBody
    Write-ScratchFile "REFERENCE-A.md" "reference-a content"
    Write-ScratchFile "REFERENCE-B.md" "reference-b content"
    Write-ScratchFile "SKILL.md" "skill content"
}

# Via Start-Child (file-redirected streams, own process), same reason as worklog.tests.ps1:
# $ErrorActionPreference = "Stop" here turns a merged native stderr line into a terminating
# error instead of captured output.
function Invoke-Gate() {
    $outFile = Get-OutPath "context-size"
    $script = Join-Path $script:ScratchScripts "context-size.ps1"
    $cmd = "Set-Location '$script:ScratchRoot'; & '$script'"
    $p = Start-Child $cmd $outFile
    $p.WaitForExit()
    $text = if (Test-Path $outFile) { Get-Content -LiteralPath $outFile -Raw -Encoding UTF8 } else { "" }
    return [pscustomobject]@{ ExitCode = $p.ExitCode; Output = $text }
}

function Get-RoleTotal([string]$output, [string]$roleId) {
    $m = [regex]::Match($output, "(?m)^\s*$roleId role total.*?:\s*(\d+) chars")
    if (-not $m.Success) { return $null }
    return [int]$m.Groups[1].Value
}

Write-Case "CRLF vs LF checkout must not change any role's total (finding B1, carried over)"

Write-StandardScratch
$lf = Invoke-Gate
Test-Case "LF working copy passes" ($lf.ExitCode -eq 0) $lf.Output

# Flip every scratch file to CRLF, AGENTS.md included.
Get-ChildItem -Path $script:ScratchRoot -Recurse -File | ForEach-Object {
    $body = [System.IO.File]::ReadAllText($_.FullName)
    $crlf = ($body -replace "`r`n", "`n") -replace "`n", "`r`n"
    [System.IO.File]::WriteAllText($_.FullName, $crlf, [System.Text.UTF8Encoding]::new($false))
}
$crlf = Invoke-Gate
Test-Case "CRLF working copy passes too" ($crlf.ExitCode -eq 0) $crlf.Output

foreach ($roleId in @("worker", "reviewer", "pm")) {
    $lfTotal = Get-RoleTotal $lf.Output $roleId
    $crlfTotal = Get-RoleTotal $crlf.Output $roleId
    Test-Case "role '$roleId' total identical LF vs CRLF" (
        $null -ne $lfTotal -and $lfTotal -eq $crlfTotal
    ) "LF='$lfTotal' CRLF='$crlfTotal'"
}

Write-Case "recursion descends past the first hop (AC-4): worker's total includes REFERENCE-A.md/REFERENCE-B.md/skill, reviewer's does not include either reference file"

Write-StandardScratch
$std = Invoke-Gate
Test-Case "standard scratch gate passes" ($std.ExitCode -eq 0) $std.Output
Test-Case "worker's breakdown lists REFERENCE-A.md" ($std.Output -match "(?m)REFERENCE-A\.md\b.*chars") $std.Output
Test-Case "worker's breakdown lists REFERENCE-B.md" ($std.Output -match "(?m)REFERENCE-B\.md\b.*chars") $std.Output

$workerTotal = Get-RoleTotal $std.Output "worker"
$reviewerTotal = Get-RoleTotal $std.Output "reviewer"
$pmTotal = Get-RoleTotal $std.Output "pm"
# worker pulls in three more files (worker.md's own body already counted once inside its
# total) that reviewer does not: REFERENCE-A.md ("reference-a content", 20 chars) and
# REFERENCE-B.md ("reference-b content", 20 chars) - the shared "skill" file is pulled in by
# BOTH roles, so it does not show up in the difference. worker.md's body is longer than
# reviewer.md's body by len("worker role body") - len("reviewer role body") = 17 - 21 = -4,
# so the raw byte difference is not simply 20+20; assert the qualitative shape instead of an
# exact arithmetic identity that would be fragile to the two bodies' own lengths.
Test-Case "worker's total is strictly larger than reviewer's (it pulls in two more files)" (
    $null -ne $workerTotal -and $null -ne $reviewerTotal -and $workerTotal -gt $reviewerTotal
) "worker=$workerTotal reviewer=$reviewerTotal"
Test-Case "pm's total is the smallest (no further reading at all)" (
    $null -ne $pmTotal -and $pmTotal -lt $reviewerTotal -and $pmTotal -lt $workerTotal
) "pm=$pmTotal reviewer=$reviewerTotal worker=$workerTotal"

Write-Case "a non-role link in AGENTS.md's Required Reading Order is rejected, not silently uncounted"

# Before this fix, a link here that did not match docs/roles/*.md was checked for
# forbidden-folder/outside-repo-ness (Assert-PathAllowed) and then simply dropped - it was
# never enqueued into any role's BFS walk, so its size never counted against any ceiling. A
# 200,000-char file behind such a link left every role's total essentially unchanged. This
# case proves the gate now refuses the link outright instead.
#
# Round-2 review, finding B1': the FIRST version of this case pointed the stray link at
# REFERENCE-A.md - which is ALSO already in the worker role's own chain (Write-StandardScratch)
# with its own 8000-char per-file ceiling, so padding it to 200,000 chars gave the PRE-FIX
# script a second, unrelated reason to fail (the per-file ceiling, hit while walking the worker
# role's real chain - never the missing-link-validation path this case exists to prove). Reproduced
# against the fix reverted: exit 1 either way, for the wrong reason - a check that cannot turn
# red for what it names is worth nothing (the same class 983b609's own N2 already fixed once
# on this branch). Fixed by pointing the stray link at a file that is in NO role's
# chain and carries no per-file ceiling (docs/notes.md) - the only thing that can still fail
# it is the new AGENTS.md-level validation - and by asserting on what printed rather than bare
# ExitCode: this throw fires before the role loop even starts, so "-- role:" never appears in
# the output if it's the mechanism that actually fired.
Write-StandardScratch
$strayLinkAgents = $script:StandardAgents -replace "(?m)^- \[docs/roles/pm\.md\]\(docs/roles/pm\.md\)$",
"- [docs/roles/pm.md](docs/roles/pm.md)`n- [stray](docs/notes.md)"
Write-ScratchFile "AGENTS.md" $strayLinkAgents
Write-ScratchFile "docs/notes.md" ("x" * 200000)
$strayLink = Invoke-Gate
Test-Case "gate throws on a non-role link in AGENTS.md's Required Reading Order, before any role section prints" (
    $strayLink.ExitCode -ne 0 -and $strayLink.Output -notmatch "-- role:"
) $strayLink.Output

Write-Case "recursion goes past two hops, not just one (AC-4)"

# pm's own Required Reading Order points at an ordinary support doc (not itself a role), which
# in turn has ITS OWN Required Reading Order pointing at a third file - three hops from
# AGENTS.md. If the gate stopped after one hop (the old flat-pool depth), the third file's chars
# would never be counted and this total would be short by exactly its length.
Write-StandardScratch
Write-ScratchFile "docs/roles/pm.md" (
    "pm role body`n`n## Required Reading Order`n`n- [support](support-l2.md)`n"
)
Write-ScratchFile "docs/roles/support-l2.md" (
    "level two`n`n## Required Reading Order`n`n- [deeper](support-l3.md)`n"
)
Write-ScratchFile "docs/roles/support-l3.md" "level three content, twenty six chars"

$deep = Invoke-Gate
Test-Case "three-hop chain gate passes" ($deep.ExitCode -eq 0) $deep.Output
Test-Case "level-three file appears in the breakdown" ($deep.Output -match "support-l3\.md") $deep.Output

Write-Case "a role with no configured ceiling is a hard failure, not a silent pass (AC-3)"

Write-StandardScratch
$fourthRoleAgents = $script:StandardAgents -replace "(?m)^- \[docs/roles/pm\.md\]\(docs/roles/pm\.md\)$",
"- [docs/roles/pm.md](docs/roles/pm.md)`n- [docs/roles/auditor.md](docs/roles/auditor.md)"
Write-ScratchFile "AGENTS.md" $fourthRoleAgents
Write-ScratchFile "docs/roles/auditor.md" "tiny body for a role no ceiling table knows, well under any real ceiling"
# The message text of an uncaught `throw` is not reliably captured through Start-Child's
# redirection (measured: it lands past the *> boundary sometimes, sometimes not, depending on
# how much else the terminating process still had buffered) - same reason the flat-pool version
# of this file only ever asserted ExitCode for a throw path, never message text. "pm role
# total" printed via Write-Host BEFORE the ceiling lookup for the FOURTH role runs is reliable
# evidence the gate got past the three configured roles before failing on the fourth.
$noCeiling = Invoke-Gate
Test-Case "gate throws for a role id with no configured ceiling" (
    $noCeiling.ExitCode -ne 0 -and $noCeiling.Output -match "pm role total"
) $noCeiling.Output

Write-Case "AGENTS.md's Required Reading Order must resolve at least one docs/roles/*.md link (AC-2/AC-3)"

Write-ScratchFile "AGENTS.md" "# router`n`n## Required Reading Order`n`n- [not a role](REFERENCE-A.md)`n`n---`n"
Write-ScratchRouters
Write-ScratchFile "REFERENCE-A.md" "reference-a content"
# ExitCode only, same reason as above - this throw fires before any role section prints.
$noRole = Invoke-Gate
Test-Case "gate throws when no docs/roles/*.md link is present" ($noRole.ExitCode -ne 0) $noRole.Output

Write-Case "required reading must never resolve into worklogs/, reviews/, or proposals/ (AC-1) - now checked at any depth"

Write-StandardScratch
Write-ScratchFile "docs/roles/pm.md" (
    "pm role body`n`n## Required Reading Order`n`n- [bad](../../worklogs/x.md)`n"
)
Write-ScratchFile "worklogs/x.md" "x"
# "reviewer role total" printed before pm's turn (which is where the bad link lives) is
# reliable evidence the gate reached pm's chain, not an earlier, unrelated failure.
$bad = Invoke-Gate
Test-Case "gate throws when a NESTED required-reading link resolves into worklogs/" (
    $bad.ExitCode -ne 0 -and $bad.Output -match "reviewer role total"
) $bad.Output

Write-Case "a required-reading link resolving outside the repo throws, unconditionally - now checked at any depth"

Write-StandardScratch
Write-ScratchFile "docs/roles/pm.md" (
    "pm role body`n`n## Required Reading Order`n`n- [ext](../../../nonexistent-external/x.md)`n"
)
$ext = Invoke-Gate
Test-Case "external link (target absent): gate exits non-zero" ($ext.ExitCode -ne 0) $ext.Output

# A real file one level above $script:ScratchRoot - genuinely present on disk, outside the
# gate's own root, to prove the throw is about location, not file absence.
$existingExternal = Join-Path $script:LockRoot "existing-external-file.md"
Set-Content -LiteralPath $existingExternal -Value "external content" -Encoding UTF8
Write-StandardScratch
Write-ScratchFile "docs/roles/pm.md" (
    "pm role body`n`n## Required Reading Order`n`n- [ext](../../../existing-external-file.md)`n"
)
$presentExt = Invoke-Gate
Test-Case "external link (target exists): gate still exits non-zero" ($presentExt.ExitCode -ne 0) $presentExt.Output

Write-Case "REFERENCE-A.md/REFERENCE-B.md keep their own per-file ceilings inside a role's chain (AC-2, carried over)"

Write-StandardScratch
Write-ScratchFile "REFERENCE-A.md" ("g" * 8001)
# worker.md's own line is dequeued and printed before REFERENCE-A.md (queue order), so its
# presence is reliable evidence the gate reached worker's chain before checking
# REFERENCE-A.md's own ceiling.
$overFile = Invoke-Gate
# [\\/] rather than a hardcoded \: round-2 review, N1 - the only assertion in this file that
# depended on which path separator Get-CharCount's display path happened to use.
#
# Hard enforcement is restored (size ceilings were suspended, non-fatal, for the v1.5
# bootstrap cohort under a predecessor-repo issue; that state is history now, see
# context-size.ps1's own header). Per-file overflow is a FAILURE again (AC-1): the gate exits
# non-zero, and the printed lines up to the throw - the overflowing number included (AC-2) -
# are still visible in the captured output. (The thrown message text itself lands on the
# child process's own unhandled-exception output, which this harness's `*>` file redirect
# does not capture - same reason every other hard-fail case in this file matches only the
# printed lines that precede the throw, never the exception text; see e.g. the
# "reviewer role total" match a few cases up.)
Test-Case "REFERENCE-A.md over its 8000 char ceiling: gate fails (AC-1), overflow number still visible (AC-2)" (
    $overFile.ExitCode -ne 0 -and
    $overFile.Output -match "docs[\\/]roles[\\/]worker\.md" -and
    $overFile.Output -match "REFERENCE-A\.md\s*:\s*8001 chars"
) $overFile.Output

Write-Case "per-role ceiling fencepost: pm's total exactly at its ceiling passes, one char over fails again"

# pm is the simplest role (no further reading), so its total is exactly router (AGENTS.md +
# CLAUDE.md) + pm.md's own body - easy to land precisely on the ceiling by padding pm.md.
Write-StandardScratch
$agentsChars = ([System.IO.File]::ReadAllText((Join-Path $script:ScratchRoot "AGENTS.md"))).Length
$claudeChars = ([System.IO.File]::ReadAllText((Join-Path $script:ScratchRoot "CLAUDE.md"))).Length
$fixedRouterTotal = $agentsChars + $claudeChars
$greenPmChars = $script:PmCeiling - $fixedRouterTotal
$redPmChars = $greenPmChars + 1

Write-ScratchFile "docs/roles/pm.md" ("p" * $greenPmChars)
$atCeiling = Invoke-Gate
Test-Case "pm total exactly at its ceiling ($script:PmCeiling) passes" ($atCeiling.ExitCode -eq 0) $atCeiling.Output

Write-ScratchFile "docs/roles/pm.md" ("p" * $redPmChars)
$overCeiling = Invoke-Gate
$overPmTotal = $fixedRouterTotal + $redPmChars
# Hard enforcement is restored: the gate exits non-zero, and the exact overflowing total
# (AC-2) is still visible in both the role report and the final accumulated violation list.
Test-Case "pm total one char over its ceiling: gate fails (AC-1), overflow total still visible (AC-2)" (
    $overCeiling.ExitCode -ne 0 -and
    $overCeiling.Output -match "pm role total \(router \+ its own chain\): $overPmTotal chars"
) $overCeiling.Output

Write-Case "size-ceiling failures accumulate across roles and print together after every role is measured"

Write-StandardScratch
$fixedRouterTotal = ([System.IO.File]::ReadAllText((Join-Path $script:ScratchRoot "AGENTS.md"))).Length +
    ([System.IO.File]::ReadAllText((Join-Path $script:ScratchRoot "CLAUDE.md"))).Length
Write-ScratchFile "docs/roles/pm.md" ("p" * ($script:PmCeiling - $fixedRouterTotal + 1))
Write-ScratchFile "docs/roles/reviewer.md" ("d" * 20000)
$twoRoleOverflows = Invoke-Gate
Test-Case "both reviewer and pm are listed after the complete role walk" (
    $twoRoleOverflows.ExitCode -ne 0 -and
    $twoRoleOverflows.Output -match "-- role: pm" -and
    $twoRoleOverflows.Output -match "context-size violations \(2\):" -and
    $twoRoleOverflows.Output -match "role 'reviewer' total" -and
    $twoRoleOverflows.Output -match "role 'pm' total"
) $twoRoleOverflows.Output

Write-Case "router pair ceiling (AGENTS.md/CLAUDE.md) is enforced too: overflow fails the gate"

Write-StandardScratch
Write-ScratchFile "CLAUDE.md" ("c" * 101)
$overRouter = Invoke-Gate
Test-Case "CLAUDE.md over its 100 char router ceiling: gate fails, overflow number still visible" (
    $overRouter.ExitCode -ne 0 -and
    $overRouter.Output -match "CLAUDE\.md\s*:\s*101 chars"
) $overRouter.Output

Write-Case "non-size checks stay red the same way with size ceilings enforced: a forbidden-folder link still fails"

# Same scenario as the worklogs/ case above, run again explicitly under this issue's own
# heading so a reviewer can see AC-3's red run without cross-referencing an older case.
Write-StandardScratch
Write-ScratchFile "docs/roles/pm.md" (
    "pm role body`n`n## Required Reading Order`n`n- [bad](../../worklogs/x.md)`n"
)
Write-ScratchFile "worklogs/x.md" "x"
$nonSizeRed = Invoke-Gate
Test-Case "AC-3 red run: required reading under worklogs/ still fails the gate, unaffected by the size-ceiling suspension" (
    $nonSizeRed.ExitCode -ne 0 -and $nonSizeRed.Output -match "reviewer role total"
) $nonSizeRed.Output

Write-Case "a checkout with no great-grandparent in its path does not crash"

# Unlike Invoke-Gate above, these two cases need control over how many path segments sit
# between the scratch root and the disk root itself - $script:LockRoot (under the system temp
# directory) is always several levels deep, so it can never reproduce this. The bug is in the
# parent-workspace-router reporting section: it walks 2-3 `Split-Path -Parent` levels above
# $rootDir to find personal/AGENTS.md and <workspace>\AGENTS.md, and a checkout placed directly
# under a drive root runs out of ancestors partway through that walk. Unaffected by the
# per-role rewrite, which left this section's logic untouched.
$script:DriveRoot = [System.IO.Path]::GetPathRoot($script:RepoRoot)

# On macOS the volume root is a read-only sealed system volume by design (not a
# sandbox artifact - confirmed by direct reproduction: `mkdir /probe` -> "Read-only file
# system" for every user, including admin, without disabling SIP). $script:DriveRoot there is
# "/", and neither depth-1 nor depth-2 below it can ever be created - the ORIGINAL bug this
# case exists to guard lives entirely in scripts/context-size.ps1's own path-walking
# logic (Get-AncestorDir, already fixed and unconditional), not in anything platform-specific,
# so a host that cannot write at its own disk root has no way to exercise this exact
# reproduction and must say so out loud instead of crashing this file (skill
# dev-process 1.4's "missing tool = failure, not skip" is about SILENT skips - this one
# prints its reason instead of skipping silently).
function Test-RootWritable([string]$root) {
    $probe = Join-Path $root "rfg-cs353-writable-probe-$script:RunId"
    try {
        New-Item -ItemType Directory -Path $probe -ErrorAction Stop | Out-Null
        Remove-Item -Recurse -Force -Path $probe -ErrorAction SilentlyContinue
        return $true
    }
    catch {
        return $false
    }
}

function Invoke-GateAt([string]$scratchRoot) {
    $scripts = Join-Path $scratchRoot "scripts"
    New-Item -ItemType Directory -Force -Path $scripts | Out-Null
    Copy-Item (Join-Path $script:RepoRoot "scripts\context-size.ps1") (Join-Path $scripts "context-size.ps1")
    New-Item -ItemType Directory -Force -Path (Join-Path $scripts "lib") | Out-Null
    Copy-Item (Join-Path $script:RepoRoot "scripts\lib\required-reading.ps1") (Join-Path $scripts "lib\required-reading.ps1")

    $full = Join-Path $scratchRoot "AGENTS.md"
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $full) | Out-Null
    [System.IO.File]::WriteAllText($full, $script:StandardAgents, [System.Text.UTF8Encoding]::new($false))
    Set-Content -LiteralPath (Join-Path $scratchRoot "CLAUDE.md") -Value "@AGENTS.md" -Encoding UTF8 -NoNewline
    $rolesDir = Join-Path $scratchRoot "docs\roles"
    New-Item -ItemType Directory -Force -Path $rolesDir | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $rolesDir "worker.md"), $script:WorkerBody, [System.Text.UTF8Encoding]::new($false))
    [System.IO.File]::WriteAllText((Join-Path $rolesDir "reviewer.md"), $script:ReviewerBody, [System.Text.UTF8Encoding]::new($false))
    [System.IO.File]::WriteAllText((Join-Path $rolesDir "pm.md"), $script:PmBody, [System.Text.UTF8Encoding]::new($false))
    Set-Content -LiteralPath (Join-Path $scratchRoot "REFERENCE-A.md") -Value "reference-a content" -Encoding UTF8 -NoNewline
    Set-Content -LiteralPath (Join-Path $scratchRoot "REFERENCE-B.md") -Value "reference-b content" -Encoding UTF8 -NoNewline
    Set-Content -LiteralPath (Join-Path $scratchRoot "SKILL.md") -Value "skill content" -Encoding UTF8 -NoNewline

    $outFile = Get-OutPath "context-size-shallow"
    $script = Join-Path $scripts "context-size.ps1"
    $cmd = "Set-Location '$scratchRoot'; & '$script'"
    $p = Start-Child $cmd $outFile
    $p.WaitForExit()
    $text = if (Test-Path $outFile) { Get-Content -LiteralPath $outFile -Raw -Encoding UTF8 } else { "" }
    return [pscustomobject]@{ ExitCode = $p.ExitCode; Output = $text }
}

# depth 1: scratch root sits directly under the drive root (e.g. D:\rfg-cs353-<runid>) - the
# ORIGINAL script threw at the very first Split-Path-Parent pair (personal/AGENTS.md lookup).
# $script:RunId (PID + GUID), not bare $PID: this root sits at the disk root, not
# under $script:LockRoot, so it needs the same PID-reuse protection - a recycled PID from an
# earlier crashed run must never collide with this run's own scratch directory here.
$script:Depth1RootName = "rfg-cs353-1-$script:RunId"
$script:Depth1Root = Join-Path $script:DriveRoot $script:Depth1RootName
# depth 2: one directory below that (e.g. D:\rfg-cs353-2-<runid>\repo) - the ORIGINAL script
# passed the first pair but threw on the second, three-deep pair (<workspace>\AGENTS.md lookup).
$script:Depth2RootName = "rfg-cs353-2-$script:RunId"
$script:Depth2Root = Join-Path (Join-Path $script:DriveRoot $script:Depth2RootName) "repo"

if (Test-RootWritable $script:DriveRoot) {
    try {
        $depth1 = Invoke-GateAt $script:Depth1Root
        Test-Case "depth-1 checkout ($script:Depth1Root): gate exits 0, no unhandled exception" (
            $depth1.ExitCode -eq 0
        ) $depth1.Output

        $depth2 = Invoke-GateAt $script:Depth2Root
        Test-Case "depth-2 checkout ($script:Depth2Root): gate exits 0, no unhandled exception" (
            $depth2.ExitCode -eq 0
        ) $depth2.Output
    }
    finally {
        Remove-Item -Recurse -Force $script:Depth1Root -ErrorAction SilentlyContinue
        Remove-Item -Recurse -Force (Join-Path $script:DriveRoot $script:Depth2RootName) -ErrorAction SilentlyContinue
    }
}
else {
    Write-Host ("  SKIPPED: {0} is not writable on this host - depth-1/depth-2 " -f $script:DriveRoot) -ForegroundColor Yellow
    Write-Host "  reproduction needs real write access at the disk root itself, which this platform" -ForegroundColor Yellow
    Write-Host "  does not grant to any user (macOS's sealed system volume, confirmed by direct" -ForegroundColor Yellow
    Write-Host "  reproduction, not assumed) - printed, not silently dropped." -ForegroundColor Yellow
}

Write-Case "a role linking a small split-out file is never billed for a large sibling file it does not link (AC-1 defect class)"

# Root cause of the defect: a role that only needs one section of a large document still had
# the WHOLE document billed against its ceiling, because the gate has no section/anchor
# awareness - it walks the link target's file size, full stop. The chosen fix was not to teach
# the gate about sections; it was to physically split the needed part into its own small file
# (docs/factory-version-chain.md, next to the untouched docs/factory.md) and re-point the
# role's link at the small file. That fix only works if the gate's walk is purely
# link-driven - never touching a large sibling file just because it lives in the same
# directory as something the chain does link. This case proves exactly that invariant, so a
# future change to the BFS (e.g. "also glob the containing folder") cannot silently reintroduce
# that bug in a different shape.
Write-StandardScratch
Write-ScratchFile "REFERENCE-A.md" ("f" * 5000)
Write-ScratchFile "REFERENCE-A-SHORT.md" ("s" * 500)
Write-ScratchFile "docs/roles/reviewer.md" (
    "reviewer role body`n`n## Required Reading Order`n`n" +
    "- [skill](../../SKILL.md)`n- [split](../../REFERENCE-A-SHORT.md)`n"
)
$split = Invoke-Gate
Test-Case "split-file scratch gate passes" ($split.ExitCode -eq 0) $split.Output
Test-Case "reviewer's breakdown lists REFERENCE-A-SHORT.md, the file it actually links" (
    $split.Output -match "(?m)REFERENCE-A-SHORT\.md\b.*chars"
) $split.Output
# Scoped to reviewer's own section only (between its "-- role:" header and the next role's,
# or the summary table) - worker's section legitimately still lists REFERENCE-A.md (its own
# chain is untouched here), so a whole-output match would false-negative against worker's line.
$reviewerSection = [regex]::Match($split.Output, "(?ms)^-- role: reviewer .*?(?=^-- role:|^\s*worker\s*:)")
Test-Case "reviewer's own section was found in the output" $reviewerSection.Success $split.Output
Test-Case "reviewer's breakdown does NOT list REFERENCE-A.md - it never links that file, only its split sibling" (
    $reviewerSection.Success -and $reviewerSection.Value -notmatch "(?m)REFERENCE-A\.md\b.*chars"
) $split.Output

$reviewerSplitTotal = Get-RoleTotal $split.Output "reviewer"
$workerSplitTotal = Get-RoleTotal $split.Output "worker"
# worker still links the full 5000-char REFERENCE-A.md (Write-StandardScratch's own chain,
# untouched here); reviewer links only the 500-char split file plus the shared skill. If the
# gate ever started billing reviewer for REFERENCE-A.md too (the split-file bug, reintroduced via
# a different mechanism), reviewer's total would jump close to or past worker's.
Test-Case "reviewer's total (small split file) stays well under worker's (full 5000-char file), not close to it" (
    $null -ne $reviewerSplitTotal -and $null -ne $workerSplitTotal -and
    $reviewerSplitTotal -lt ($workerSplitTotal - 3000)
) "reviewer=$reviewerSplitTotal worker=$workerSplitTotal"

Write-Case "the retired model dispatcher role is absent"
Test-Case "dispatcher role is removed" (-not (Test-Path (Join-Path $script:RepoRoot "docs/roles/dispatcher.md"))) "obsolete role remains"

Write-Case "detailed over-ceiling message names shrink amount, chain files, and per-role margins for shared files"

# Covers the over-ceiling report's cases 1-5 in one scratch fixture built on Write-StandardScratch:
#   1/2. A file shared by exactly two roles, each with its OWN ceiling (SKILL.md: worker +
#        reviewer) - the analogue of GOALS.md across pm/reviewer in the real repo.
#   3.   Not separately fixtured - same mechanism as 1/2, one more shared file.
#   4.   The router pair (AGENTS.md/CLAUDE.md), shared by every role in the scratch AGENTS.md
#        (worker/reviewer/pm) - the analogue of the real router's reviewer/pm/etc split.
#   5.   A file read by only ONE role's chain (REFERENCE-A.md/REFERENCE-B.md: worker only) -
#        must NOT appear under "Shared files" even though it does appear in "Chain".
Write-StandardScratch
Write-ScratchFile "docs/roles/reviewer.md" (
    "reviewer role body`n`n## Required Reading Order`n`n- [skill](../../SKILL.md)`n" + ("d" * 20000)
)
$detailed = Invoke-Gate
Test-Case "gate fails on the padded reviewer scratch" ($detailed.ExitCode -ne 0) $detailed.Output

$detailedViolation = [regex]::Match($detailed.Output, "(?m)^\s*-\s*role 'reviewer' total.*$")
Test-Case "reviewer's violation line was printed" $detailedViolation.Success $detailed.Output
$violationText = $detailedViolation.Value

Test-Case "violation names the shrink amount (AC-1: how far over)" (
    $violationText -match "shrink by \d+ chars"
) $violationText
Test-Case "violation lists the chain files with their sizes" (
    $violationText -match "Chain:.*SKILL\.md \(\d+ chars\)" -and
    $violationText -match "Chain:.*AGENTS\.md \(\d+ chars\)"
) $violationText
Test-Case "violation reports SKILL.md's margin in BOTH roles that read it (shared file, case 1-3)" (
    $violationText -match "SKILL\.md is also required by:.*reviewer margin -?\d+" -and
    $violationText -match "SKILL\.md is also required by:.*worker margin -?\d+"
) $violationText
Test-Case "violation reports the router pair's margin across every role that reads it (case 4)" (
    $violationText -match "AGENTS\.md is also required by:.*worker margin -?\d+" -and
    $violationText -match "AGENTS\.md is also required by:.*reviewer margin -?\d+" -and
    $violationText -match "AGENTS\.md is also required by:.*pm margin -?\d+"
) $violationText
Test-Case "violation does NOT report REFERENCE-A.md as shared - it is only in worker's own chain, not reviewer's (case 5, unaffected)" (
    $violationText -notmatch "REFERENCE-A\.md is also required by"
) $violationText

Write-Case "a role whose OWN chain includes a single-role-only file still reports it in Chain but never as Shared (case 5 from the overflowing role's own side)"

Write-StandardScratch
Write-ScratchFile "docs/roles/worker.md" (
    "worker role body`n`n## Required Reading Order`n`n" +
    "- [REFERENCE-A.md](../../REFERENCE-A.md)`n- [REFERENCE-B.md](../../REFERENCE-B.md)`n- [skill](../../SKILL.md)`n" +
    ("w" * 25000)
)
$workerOver = Invoke-Gate
Test-Case "gate fails on the padded worker scratch" ($workerOver.ExitCode -ne 0) $workerOver.Output
$workerViolation = [regex]::Match($workerOver.Output, "(?m)^\s*-\s*role 'worker' total.*$")
Test-Case "worker's violation line was printed" $workerViolation.Success $workerOver.Output
$workerViolationText = $workerViolation.Value

Test-Case "worker's Chain lists REFERENCE-A.md (single-role file, still in the breakdown)" (
    $workerViolationText -match "Chain:.*REFERENCE-A\.md \(\d+ chars\)"
) $workerViolationText
Test-Case "worker's violation does not claim REFERENCE-A.md/REFERENCE-B.md are shared - only worker's chain links them" (
    $workerViolationText -notmatch "REFERENCE-A\.md is also required by" -and
    $workerViolationText -notmatch "REFERENCE-B\.md is also required by"
) $workerViolationText
Test-Case "worker's violation still reports SKILL.md as shared with reviewer" (
    $workerViolationText -match "SKILL\.md is also required by:.*reviewer margin -?\d+"
) $workerViolationText

Write-Case "Sortie role contracts: prompts own execution, roles add only missing policy"
foreach ($role in @('worker', 'reviewer', 'pm')) {
    $roleText = Get-Content -LiteralPath (Join-Path $script:RepoRoot "docs/roles/$role.md") -Raw -Encoding UTF8
    Test-Case "$role has no retired execution procedure" (
        $roleText -notmatch 'task-claim\.ps1|Consul|launcher|merge[- ]lane|mac:|status:next|status:backlog|wave:|lane:'
    ) $roleText
    Test-Case "$role points to Sortie prompts and uses Anwisa labels" (
        $roleText.Contains('scripts/anwisa/mac/prompts/') -and $roleText.Contains('anwisa:')
    ) $roleText
}
$worker = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'docs/roles/worker.md') -Raw -Encoding UTF8
Test-Case 'main-red is the first worker step and green main closes without a PR' (
    $worker -match '(?s)\A[^#]*(?:# Worker role).*?\n## First step: main-red.*?before implementation.*?current-head CI.*?If main is green.*?close the issue without a PR.*?anwisa:sortie-done.*?remove\s+`anwisa:sortie`' -and
    ([regex]::Match($worker, '(?m)^## .+$').Value -eq '## First step: main-red') -and
    $worker.Contains('Pending, missing or unavailable checks are not green')
) $worker
Test-Case 'worker forbids every git stash form and names both preservation alternatives' (
    $worker.Contains('Never use `git stash` in any form') -and
    $worker.Contains('temporary commit on your own branch') -and $worker.Contains('`git worktree add`')
) $worker
Test-Case 'worker does not pull the retired workflow skill into mandatory reading' (
    $worker -notmatch 'dev-process/SKILL\.md'
) $worker
Test-Case 'worker validates the PR body before direct create or edit' (
    $worker -match '(?s)pr-body-check\.ps1 -BodyFile.*?before each\s+`gh pr create` or `gh pr edit`.*?nonzero'
) $worker

Complete-Tests
