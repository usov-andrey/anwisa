# Regression for scripts/lib/claim-holder.ps1 as the SINGLE claim-record parser,
# and for its fail-closed marker matching.
#
# Two jobs, deliberately in one file because they are the same claim:
#
#   1. EQUIVALENCE. The old claim writer, the old stalled-claim watchdog (both deleted; tag
#      anwisa-2.x-final) and the old bootstrap status script each used to carry their own copy of the marker constants
#      and their own "first claim comment after the most recent release" scan. All three were folded
#      onto this library. The cases below feed the library the exact comment shapes
#      each of those three fed its own copy - including the shapes that differ between them (a
#      release comment carrying no fields at all, a claim comment whose marker line has no
#      parenthesised "posted via <writer>" suffix) - so "the move changed no behaviour" is
#      a checked statement, not a claim in a commit message.
#
#   2. SINGLE SOURCE. A test that only exercises the library would still pass the day someone
#      pastes the markers back into a fourth script. The last Context here asserts that exactly
#      one file under scripts/ (excluding the fixtures in scripts/tests/, which are DATA)
#      contains the marker literals - the same shape as
#      scripts/tests/gh-output-encoding-single-source.tests.ps1's own single-definition check.
#
# The marker literals below are fixtures of DATA - the exact marker bytes anwisa writes to
# GitHub (English only; the old Russian form of tag anwisa-2.x-final no longer
# parses). A test against a paraphrased stand-in would pass while the parser failed on the only
# input that exists in production.
#
# No `#Requires -Version 7`: the library under test is Windows PowerShell 5.1 compatible on
# purpose (scripts/gh-reviewer.ps1 dot-sources it and declares no version floor), so this suite
# must be able to prove that by running under 5.1 as well.

if (-not $env:ANWISA_PESTER_SELFRUN) {
    . (Join-Path $PSScriptRoot "helpers\invoke-pester-selfrun.ps1")
    Invoke-PesterSelfRunOrExit -ScriptPath $PSCommandPath
}

Describe "claim-holder.ps1 as the single claim-record parser" {
    BeforeAll {
        $script:ScriptsDir = Split-Path -Parent $PSScriptRoot
        $script:RepoRootDir = Split-Path -Parent $script:ScriptsDir
        . (Join-Path $script:ScriptsDir "lib\claim-holder.ps1")
        . (Join-Path $script:ScriptsDir "lib\tracked-scan.ps1")

        function New-Comment([string]$body) { return [pscustomobject]@{ body = $body } }

        # The body the old claim writer (tag anwisa-2.x-final) wrote on a claim. Only the marker
        # line's start is parsed, so the writer name in the suffix is neutral here.
        function New-TaskClaimBody([string]$agent, [string]$branch) {
            return @(
                '**Task holder** (claimed via the old claim script).'
                ''
                '- Role: implementer'
                "- Agent: $agent"
                "- Branch: ``$branch``"
                '- Time: 2026-08-26T09:00:00.0000000Z UTC'
            ) -join "`n"
        }

        # The body the old claim writer (tag anwisa-2.x-final) wrote on a release.
        function New-TaskReleaseBody([string]$agent) {
            return "**Task released** (via the old claim script).`n`n- Agent: $agent`n- Time: 2026-08-26T10:00:00.0000000Z UTC"
        }

        # The old bootstrap status script's fixture shape: bare marker line, with
        # neither the parenthesised "posted via <writer>" suffix nor the role field.
        function New-BootstrapClaimBody([string]$branch) {
            return "**Task holder**`n- Branch: ``$branch```n- Agent: test-agent`n- Time: 2026-08-26T09:00:00.0000000Z UTC"
        }

        # The old stalled-claim watchdog's test fixture shape (tag anwisa-2.x-final): a release
        # comment carrying no fields at all.
        function New-BareReleaseBody { return '**Task released** (via the old claim script).' }

        # The claim record and release as written by hand.
        function New-EnglishClaimBody([string]$agent, [string]$branch) {
            return @(
                '**Task holder** (claimed by hand).'
                ''
                '- Role: implementer'
                "- Agent: $agent"
                "- Branch: ``$branch``"
                '- Time: 2026-10-27T09:00:00.0000000Z UTC'
            ) -join "`n"
        }
        function New-EnglishReleaseBody([string]$agent) {
            return "**Task released** (by hand).`n`n- Agent: $agent`n- Time: 2026-10-27T10:00:00.0000000Z UTC"
        }
    }

    Context "equivalence: the shapes all three former copies parsed" {
        It "reads the full claim body - agent, branch and time" {
            $holder = Find-ClaimHolderComment -Comments @((New-Comment (New-TaskClaimBody "worker-820" "fix/issue-820")))
            $holder | Should -Not -BeNullOrEmpty
            ($holder.body -match (Get-ClaimAgentPattern)) | Should -BeTrue
            $Matches[1].Trim() | Should -Be "worker-820"
            ($holder.body -match (Get-ClaimBranchPattern)) | Should -BeTrue
            $Matches[1].Trim() | Should -Be "fix/issue-820"
            ($holder.body -match (Get-ClaimTimePattern)) | Should -BeTrue
            ($holder.body -match (Get-ClaimRolePattern)) | Should -BeTrue
            $Matches[1].Trim() | Should -Be "implementer"
        }

        It "reads the bootstrap bare-marker claim shape the same way" {
            $holder = Find-ClaimHolderComment -Comments @((New-Comment (New-BootstrapClaimBody "feature/issue-615")))
            ($holder.body -match (Get-ClaimBranchPattern)) | Should -BeTrue
            $Matches[1].Trim() | Should -Be "feature/issue-615"
        }

        It "keeps the real manual claim shape readable - a branch annotated after the backticks" {
            $body = "**Task holder** (manual claim).`n- Branch: ``feature/issue-26-pm-role`` (worktree isolation)."
            ($body -match (Get-ClaimBranchPattern)) | Should -BeTrue
            $Matches[1].Trim() | Should -Be "feature/issue-26-pm-role"
        }

        It "a release with no fields still supersedes the claim before it (old watchdog shape)" {
            Find-ClaimHolderComment -Comments @(
                (New-Comment (New-TaskClaimBody "worker-a" "fix/a")),
                (New-Comment (New-BareReleaseBody))
            ) | Should -BeNullOrEmpty
        }

        It "claim, release, claim again names the second holder" {
            Get-ClaimHolderAgent -Comments @(
                (New-Comment (New-TaskClaimBody "worker-first" "fix/a")),
                (New-Comment (New-TaskReleaseBody "worker-first")),
                (New-Comment (New-TaskClaimBody "worker-second" "fix/b"))
            ) | Should -Be "worker-second"
        }

        It "a near-simultaneous double claim with no release between names whoever claimed FIRST" {
            Get-ClaimHolderAgent -Comments @(
                (New-Comment (New-TaskClaimBody "worker-a" "fix/a")),
                (New-Comment (New-TaskClaimBody "worker-b" "fix/b"))
            ) | Should -Be "worker-a"
        }

        It "an ordinary comment is not a claim record" {
            Find-ClaimHolderComment -Comments @((New-Comment "an ordinary comment without a marker")) | Should -BeNullOrEmpty
            Get-ClaimHolderAgent -Comments @((New-Comment "an ordinary comment without a marker")) | Should -BeNullOrEmpty
        }

        It "no comments at all is not a claim" {
            Find-ClaimHolderComment -Comments @() | Should -BeNullOrEmpty
            Get-ClaimHolderAgent -Comments $null | Should -BeNullOrEmpty
        }
    }

    # The English claim record is the only form that parses, with the same strictness the old
    # form had.
    Context "the English claim record" {
        It "reads the English claim body - agent, branch, role and time" {
            $holder = Find-ClaimHolderComment -Comments @((New-Comment (New-EnglishClaimBody "worker-2430" "feature/issue-2430")))
            $holder | Should -Not -BeNullOrEmpty
            ($holder.body -match (Get-ClaimAgentPattern)) | Should -BeTrue
            $Matches[1].Trim() | Should -Be "worker-2430"
            ($holder.body -match (Get-ClaimBranchPattern)) | Should -BeTrue
            $Matches[1].Trim() | Should -Be "feature/issue-2430"
            ($holder.body -match (Get-ClaimRolePattern)) | Should -BeTrue
            $Matches[1].Trim() | Should -Be "implementer"
            ($holder.body -match (Get-ClaimTimePattern)) | Should -BeTrue
        }

        It "the English marker is canonical and the only form listed" {
            Get-ClaimMarker | Should -Be '**Task holder**'
            Get-ClaimReleaseMarker | Should -Be '**Task released**'
            Get-ClaimMarkers | Should -Be @('**Task holder**')
            Get-ClaimReleaseMarkers | Should -Be @('**Task released**')
        }

        It "an English release clears the claim before it, a later claim holds" {
            Get-ClaimHolderAgent -Comments @((New-Comment (New-EnglishClaimBody "worker-en" "fix/a")), (New-Comment (New-EnglishReleaseBody "worker-en"))) | Should -BeNullOrEmpty
            Get-ClaimHolderAgent -Comments @(
                (New-Comment (New-EnglishClaimBody "worker-a" "fix/a")),
                (New-Comment (New-EnglishReleaseBody "worker-a")),
                (New-Comment (New-EnglishClaimBody "worker-en" "fix/b"))
            ) | Should -Be "worker-en"
        }

        It "the English markers keep the same strictness: they must open the comment, matched literally" {
            Test-ClaimHolderComment -Body "**Task holder**" | Should -BeTrue
            Test-ClaimHolderComment -Body "Reminder: a claim starts with **Task holder**." | Should -BeFalse
            Test-ClaimHolderComment -Body "> **Task holder** (quote)`n- Agent: someone-else" | Should -BeFalse
            Test-ClaimHolderComment -Body "**Task  holder**" | Should -BeFalse
            Test-ClaimHolderComment -Body "Task holder" | Should -BeFalse
            Test-ClaimReleaseComment -Body ("`n`n" + (New-EnglishReleaseBody "w")) | Should -BeTrue
            Test-ClaimReleaseComment -Body "> **Task released** (quote)" | Should -BeFalse
            Get-ClaimHolderAgent -Comments @(
                (New-Comment (New-EnglishClaimBody "worker-real" "fix/a")),
                (New-Comment "Shift summary:`n`n**Task released** - this is the record we discuss.")
            ) | Should -Be "worker-real"
        }

        It "a task branch handoff is read under the English marker" {
            $holder = [pscustomobject]@{ id = 'IC_1'; url = 'https://github.com/o/r/issues/5#issuecomment-111'; body = (New-EnglishClaimBody "worker-h" "feature/old") }
            foreach ($marker in @('**Task branch moved**')) {
                $handoff = @(
                    $marker
                    'handoff-schema: task-branch-v1'
                    'holder-comment-id: 111'
                    'agent: worker-h'
                    'from-branch: `feature/old`'
                    'to-branch: `feature/new`'
                    'pr: 9'
                    'pr-head: abc'
                    'candidate-ref: refs/x'
                    'candidate-head: def'
                ) -join "`n"
                Find-TaskBranch -Comments @($holder, [pscustomobject]@{ body = $handoff }) | Should -Be 'feature/new' -Because "marker $marker"
            }
            Read-TaskBranchHandoff 'see **Task branch moved** above' | Should -BeNullOrEmpty
        }
    }

    # `gh issue view --json comments` returns a GraphQL node id (`IC_...`) in
    # `.id` and the numeric database id only inside `.url`
    # (`...#issuecomment-<number>`) - the two forms every reader of a claim comment can be
    # handed. Get-ClaimCommentStableId picks ONE of them (numeric when a URL is present, the
    # raw `.id` otherwise) - useful for writing a canonical id (the old claim writer's handoff
    # write, tag anwisa-2.x-final), but comparing an -ExpectedHolderCommentId against only its result
    # still refuses the true holder's OTHER form whenever a URL exists. That gap is what a
    # first attempt at this issue's fix left open: it made `-Release`
    # accept the numeric form but reject the `.id` form, instead of accepting both.
    # Test-ClaimCommentIdMatches below is the actual holder-id comparison every caller
    # (the old claim writer's -Handoff and -Release, tag anwisa-2.x-final) had to use.
    Context "Get-ClaimCommentStableId reconciles the numeric and node-id comment forms" {
        It "prefers the numeric id parsed out of the comment URL over a differently-shaped .id" {
            $comment = [pscustomobject]@{ id = 'IC_kwDOSUlHM88AAAAB1140'; url = 'https://github.com/acme/game/issues/1140#issuecomment-98761140' }
            (Get-ClaimCommentStableId $comment) | Should -Be '98761140'
        }

        It "falls back to the raw .id only when no URL is available to parse a number from" {
            $comment = [pscustomobject]@{ id = 'IC_kwDOSUlHM88AAAAB1140' }
            (Get-ClaimCommentStableId $comment) | Should -Be 'IC_kwDOSUlHM88AAAAB1140'
        }

        It "does not match a URL whose trailing digits belong to something other than the comment anchor" {
            $comment = [pscustomobject]@{ id = 'node-1'; url = 'https://github.com/acme/game/issues/1140' }
            (Get-ClaimCommentStableId $comment) | Should -Be 'node-1'
        }
    }

    # The comparison every -ExpectedHolderCommentId caller
    # actually needs - a match against EITHER form of the SAME comment, not just whichever
    # one Get-ClaimCommentStableId happens to prefer.
    Context "Test-ClaimCommentIdMatches accepts either form of the true holder, rejects any form of a foreign one" {
        BeforeEach {
            $script:matchComment = [pscustomobject]@{ id = 'IC_kwDOSUlHM88AAAAB1140'; url = 'https://github.com/acme/game/issues/1140#issuecomment-98761140' }
        }

        It "matches the raw .id (node-id) form" {
            Test-ClaimCommentIdMatches $script:matchComment 'IC_kwDOSUlHM88AAAAB1140' | Should -BeTrue
        }

        It "matches the numeric form parsed from the comment URL" {
            Test-ClaimCommentIdMatches $script:matchComment '98761140' | Should -BeTrue
        }

        It "rejects a foreign id in the node-id form" {
            Test-ClaimCommentIdMatches $script:matchComment 'IC_kwDOSUlHM88AAAAB9999' | Should -BeFalse
        }

        It "rejects a foreign id in the numeric form" {
            Test-ClaimCommentIdMatches $script:matchComment '99999999' | Should -BeFalse
        }

        It "rejects a null comment or a blank expected id" {
            Test-ClaimCommentIdMatches $null '98761140' | Should -BeFalse
            Test-ClaimCommentIdMatches $script:matchComment '' | Should -BeFalse
        }
    }

    # Every case here is a comment that MENTIONS a marker without being a
    # claim record - the ordinary traffic on an issue where the process itself is under
    # discussion, which is exactly what this repository's issues carry.
    Context "a quoted marker is prose, and the two directions do not cost the same" {
        It "a comment quoting the release marker does NOT clear the holder" {
            $quoted = "Defect analysis: the marker **Task released** was matched with -like, so a quote cleared the holder."
            Get-ClaimHolderAgent -Comments @(
                (New-Comment (New-TaskClaimBody "worker-819" "fix/issue-819")),
                (New-Comment $quoted)
            ) | Should -Be "worker-819"
        }

        It "a markdown blockquote of the release marker does NOT clear the holder either" {
            Get-ClaimHolderAgent -Comments @(
                (New-Comment (New-TaskClaimBody "worker-819" "fix/issue-819")),
                (New-Comment "> **Task released** (via the old claim script).`n`nA quote from a report, not a release.")
            ) | Should -Be "worker-819"
        }

        It "a release marker further down a comment that opens with prose does NOT clear the holder" {
            Get-ClaimHolderAgent -Comments @(
                (New-Comment (New-TaskClaimBody "worker-819" "fix/issue-819")),
                (New-Comment "Shift summary:`n`n**Task released** - this is what the record we are analysing looks like.")
            ) | Should -Be "worker-819"
        }

        It "the real release comment still clears the holder - the fix does not disarm the release path" {
            Get-ClaimHolderAgent -Comments @(
                (New-Comment (New-TaskClaimBody "worker-819" "fix/issue-819")),
                (New-Comment (New-TaskReleaseBody "worker-819"))
            ) | Should -BeNullOrEmpty
        }

        It "a leading blank line before the real release marker is still a release" {
            Test-ClaimReleaseComment -Body ("`n`n" + (New-TaskReleaseBody "worker-819")) | Should -BeTrue
        }

        It "a comment merely quoting the CLAIM marker is NOT a holder (the marker must open the comment)" {
            Test-ClaimHolderComment -Body "Reminder: a claim is written with the line **Task holder**." | Should -BeFalse
            Test-ClaimHolderComment -Body "> **Task holder** (quote)`n- Agent: someone-else" | Should -BeFalse
            Test-ClaimHolderComment -Body "See the comment above.`n**Task holder**`n- Agent: impostor" | Should -BeFalse
        }

        It "the marker is matched literally, never as a -like wildcard pattern" {
            Test-ClaimHolderComment -Body "**Task holder**" | Should -BeTrue
            Test-ClaimHolderComment -Body "**Task  holder**" | Should -BeFalse
            Test-ClaimHolderComment -Body "Task holder" | Should -BeFalse
        }

        It "a foreign comment quoting the marker never becomes the holder of the issue" {
            $real = [pscustomobject]@{ body = (New-TaskClaimBody "worker-real" "fix/issue-1262") }
            $foreign = [pscustomobject]@{ body = "Discussion: **Task holder**`n- Agent: worker-impostor" }
            (Get-ClaimHolderAgent -Comments @($foreign, $real)) | Should -Be "worker-real"
            (Get-ClaimHolderAgent -Comments @($foreign)) | Should -BeNullOrEmpty
        }
    }

    Context "single source: the markers exist in exactly one place under scripts/" {
        It "only scripts/lib/claim-holder.ps1 carries the marker literals (scripts/tests/ excluded - fixtures are data)" {
            foreach ($marker in @(@(Get-ClaimMarkers) + @(Get-ClaimReleaseMarkers))) {
                $carriers = @(
                    Get-TrackedFiles -RepoRoot $script:RepoRootDir -ScopeRelative "scripts" -Filter "*.ps1" |
                        Where-Object { $_.FullName -notlike "*$([System.IO.Path]::DirectorySeparatorChar)tests$([System.IO.Path]::DirectorySeparatorChar)*" } |
                        Where-Object { (Get-Content -LiteralPath $_.FullName -Raw) -like "*$marker*" } |
                        ForEach-Object { $_.Name }
                )
                $carriers | Should -Be @("claim-holder.ps1") -Because "marker '$marker' must live in the library only; found in: $($carriers -join ', ')"
            }
        }
    }

    # The Context above catches a MARKER LITERAL pasted into a fifth file - it
    # does not catch a fifth file that never pastes the marker text at all, and instead reads
    # the markers through this library's own accessors (Get-ClaimMarker / Get-ClaimReleaseMarker)
    # while writing its OWN "first claim comment after the most recent release comment" loop by
    # hand. That reimplementation is the actual regression the single source closes (three
    # independently-drifted copies of exactly this loop, the quoted-marker holder bug living in
    # more than one of them) - a literal-only check would stay green on day one of a fifth copy
    # shaped that way and only turn red the day someone also re-pastes the string.
    #
    # What makes a function "a reimplementation of the CURRENT-HOLDER scan" rather than some
    # other, legitimate use of a single marker primitive: it has to reason about BOTH sides of
    # the claim/release relationship - which comment is the most recent RELEASE, and which
    # comment after it is a CLAIM - because that interplay is the entire content of "who holds
    # this right now" (Find-ClaimHolderComment's own body is exactly a two-pass scan: last
    # release index, then first claim after it). A function that loops and touches only ONE
    # side - e.g. the old claim writer's Find-AnyPriorClaimBranch (tag anwisa-2.x-final), which walks every comment ever
    # posted for the first CLAIM marker regardless of any release, on purpose, per its own
    # header comment - is not that computation and must not be flagged; AC-2 asks for exactly
    # this discrimination, not merely tolerance for the three named thin wrappers.
    #
    # Known gap, stated rather than hidden (same honesty the library's own header applies to
    # itself): this detects the accessor CALLED from inside the loop-bearing function. A copy
    # that instead reads a script-scoped alias bound once elsewhere in the file (the exact
    # `$script:ClaimMarker = Get-ClaimMarker` shape the four real consumers already use at file
    # scope) without ever calling the accessor again from inside its own hand-rolled loop would
    # not trip this - a best-effort static check, not an unbypassable barrier, same class of
    # honest limitation as Test-ClaimHolderComment's own header notes for ANWISA_AGENT spoofing.
    Context "single source: no hand-rolled reimplementation of the holder scan outside the library" {
        BeforeAll {
            # The library's own building blocks a caller can reach WITHOUT going through the
            # composed Find-ClaimHolderComment / Get-ClaimHolderAgent - calling these directly
            # from a loop is what "wrote the scan again" looks like, whether the loop compares
            # against a literal string (caught by the Context above already) or against the
            # value Get-ClaimMarker/Get-ClaimReleaseMarker hands back (caught only here).
            $script:ClaimSidePrimitives = @('Test-ClaimHolderComment', 'Get-ClaimMarker')
            $script:ReleaseSidePrimitives = @('Test-ClaimReleaseComment', 'Get-ClaimReleaseMarker')

            # Candidate list for the real-repo scan below: TRACKED scripts/ files
            # only, the tests/ subtree excluded the same way the plain-disk fallback excludes it.
            $script:RealHolderScanCandidates = @(
                Get-TrackedFiles -RepoRoot $script:RepoRootDir -ScopeRelative "scripts" -Filter "*.ps1" |
                    Where-Object { $_.FullName -notlike "*$([System.IO.Path]::DirectorySeparatorChar)tests$([System.IO.Path]::DirectorySeparatorChar)*" }
            )

            function Find-HandRolledHolderScans {
                param(
                    [Parameter(Mandatory)][string]$ScriptsDir,
                    # The real invocations below (against this repo's own
                    # scripts/) pass -Candidates from Get-TrackedFiles, so the scan only ever
                    # sees TRACKED source - the same "exactly one place" invariant class the
                    # Context above already fixed. The one mutation test at the bottom of this
                    # Context builds its mutant under a Pester $TestDrive fixture root, which
                    # is deliberately not a git repository at all; it omits -Candidates and
                    # falls back to a plain disk scan so the function's own detection logic
                    # (not candidate discovery) stays exercised without needing that scratch
                    # directory to be tracked anywhere.
                    [object[]]$Candidates
                )

                $libFile = Join-Path $ScriptsDir "lib\claim-holder.ps1"
                if ($Candidates) {
                    $candidateFiles = @($Candidates | Where-Object { $_.FullName -ne $libFile })
                }
                else {
                    $candidateFiles = @(
                        Get-ChildItem -Path $ScriptsDir -Filter "*.ps1" -Recurse -File |
                            Where-Object { $_.FullName -notlike "*$([System.IO.Path]::DirectorySeparatorChar)tests$([System.IO.Path]::DirectorySeparatorChar)*" } |
                            Where-Object { $_.FullName -ne $libFile }
                    )
                }

                $violations = New-Object System.Collections.Generic.List[object]
                foreach ($file in $candidateFiles) {
                    $tokens = $null
                    $parseErrors = $null
                    $ast = [System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$tokens, [ref]$parseErrors)
                    if (-not $ast -or ($parseErrors -and $parseErrors.Count -gt 0)) { continue }

                    $functions = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true))
                    foreach ($fn in $functions) {
                        $hasLoop = $null -ne $fn.Find({
                                param($node)
                                $node -is [System.Management.Automation.Language.ForEachStatementAst] -or
                                $node -is [System.Management.Automation.Language.ForStatementAst] -or
                                $node -is [System.Management.Automation.Language.WhileStatementAst] -or
                                $node -is [System.Management.Automation.Language.DoWhileStatementAst] -or
                                $node -is [System.Management.Automation.Language.DoUntilStatementAst]
                            }, $true)
                        if (-not $hasLoop) { continue }

                        $calledNames = @(
                            $fn.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true) |
                                ForEach-Object { $_.GetCommandName() } | Where-Object { $_ }
                        )
                        $usesClaimSide = @($calledNames | Where-Object { $script:ClaimSidePrimitives -contains $_ })
                        $usesReleaseSide = @($calledNames | Where-Object { $script:ReleaseSidePrimitives -contains $_ })
                        if ($usesClaimSide.Count -eq 0 -or $usesReleaseSide.Count -eq 0) { continue }

                        $violations.Add([pscustomobject]@{
                                File     = $file.FullName.Substring($ScriptsDir.Length + 1).Replace('\', '/')
                                Function = $fn.Name
                                Uses     = (@($usesClaimSide + $usesReleaseSide) | Select-Object -Unique) -join ', '
                            })
                    }
                }
                return $violations
            }
        }

        It "no function outside claim-holder.ps1 loops while touching both the claim-side and release-side primitives (AC-1)" {
            $violations = @(Find-HandRolledHolderScans -ScriptsDir $script:ScriptsDir -Candidates $script:RealHolderScanCandidates)
            $msg = ($violations | ForEach-Object { "$($_.File):$($_.Function) [$($_.Uses)]" }) -join '; '
            $violations.Count | Should -Be 0 -Because "each entry reimplements the current-holder scan outside the library: $msg"
        }

        It "does not flag the three thin Find-LatestHolderComment wrappers that delegate to the library (AC-2)" {
            $violations = @(Find-HandRolledHolderScans -ScriptsDir $script:ScriptsDir -Candidates $script:RealHolderScanCandidates)
            ($violations | Where-Object { $_.Function -eq "Find-LatestHolderComment" }) | Should -BeNullOrEmpty
        }

        It "mutation: a hand-written scan sourcing its markers from the accessors (never pasting the literal) turns this check red (AC-3)" {
            $fixtureRoot = Join-Path $TestDrive "scripts"
            New-Item -ItemType Directory -Path (Join-Path $fixtureRoot "lib") -Force | Out-Null
            Copy-Item -LiteralPath (Join-Path $script:ScriptsDir "lib\claim-holder.ps1") -Destination (Join-Path $fixtureRoot "lib\claim-holder.ps1")

            # The exact shape of that regression: constants pulled through the accessors (so
            # the OTHER Context's marker-literal check would stay green on this file), the
            # "first claim comment after the most recent release comment" loop written out by
            # hand instead of calling Find-ClaimHolderComment.
            @'
function Find-ManualHolderComment {
    param([object[]]$Comments)
    $claimMarker = Get-ClaimMarker
    $releaseMarker = Get-ClaimReleaseMarker
    $lastRelease = -1
    for ($i = 0; $i -lt $Comments.Count; $i++) {
        if ($Comments[$i].body -like "*$releaseMarker*") { $lastRelease = $i }
    }
    for ($i = $lastRelease + 1; $i -lt $Comments.Count; $i++) {
        if ($Comments[$i].body -like "*$claimMarker*") { return $Comments[$i] }
    }
    return $null
}
'@ | Set-Content -LiteralPath (Join-Path $fixtureRoot "fifth-copy.ps1") -Encoding UTF8

            $violations = @(Find-HandRolledHolderScans -ScriptsDir $fixtureRoot)
            $violations.Count | Should -BeGreaterThan 0
            ($violations | Where-Object { $_.File -eq "fifth-copy.ps1" -and $_.Function -eq "Find-ManualHolderComment" }) | Should -Not -BeNullOrEmpty
        }
    }
}
