# Pester regression for scripts/pr-overlap-gate.ps1 (console-only single-PR overlap check;
# migrated off the fake-gh PATH shim under gate-canon.md Rule 1 item 2 / Rule 2).
#
# This file REPLACES the previous scripts/tests/pr-overlap-gate.tests.ps1, which drove the real
# script as a child process against scripts/tests/helpers/fake-gh-pr-overlap.ps1/.cmd (a
# hand-written stand-in program selected via Get-TestShim/PATH, seeded through
# $env:ANWISA_GH_PR_LIST_STATE and a JSON scratch file). That mechanism itself is not touched here -
# gate-canon.md Rule 2 is migration by displacement, one gate at a time. This file displaces
# exactly the pr-overlap-gate case: `Mock Invoke-Gh` stands in for `gh` instead of a PATH shim +
# scratch file, and every scenario runs in-process instead of spawning a child powershell/pwsh.
# Same shape as scripts/tests/roadmap-link-check.tests.ps1 and
# scripts/tests/stale-review-check.tests.ps1.
#
# Every case below is a straight port of the old harness file's own scenario (same fixture PRs,
# same numbers, same assertions) - only the mechanism changed, per this task's own boundary (do
# not change the check's logic - only the wiring around it moves). The old file's own two blocks
# (its original cases, plus the five cases ported into it from the deleted
# scripts/tests/pr-overlap-check.tests.ps1) are both carried over; the
# per-block provenance comments are folded into this header instead of repeated per-case, since
# the mechanism migration touches every case uniformly regardless of which file it originally
# came from.

if (-not $env:ANWISA_PESTER_SELFRUN) {
    . (Join-Path $PSScriptRoot "helpers\invoke-pester-selfrun.ps1")
    Invoke-PesterSelfRunOrExit -ScriptPath $PSCommandPath
}

Describe "pr-overlap-gate.ps1 (Mock Invoke-Gh for the gh pr list call, no fake-gh PATH shim)" {

    BeforeAll {
        $script:CheckScript = Join-Path (Split-Path -Parent $PSScriptRoot) "pr-overlap-gate.ps1"

        # Dot-sourced, not invoked - the bottom-of-file `$MyInvocation.InvocationName -ne '.'`
        # guard only runs the top-level call when the file is invoked as a program. Every real
        # scenario below calls Invoke-PROverlapGateMain directly with its own arguments.
        # `-PRNumber 0` satisfies the script's own Mandatory parameter binding at dot-source
        # time (parameter binding happens before the guard's body ever runs) - same as
        # scripts/tests/roadmap-link-check.tests.ps1's identical dot-source line.
        . $script:CheckScript -PRNumber 0

        # $prs: array of @{ Number = int; Labels = @(string); Body = string; Files = @(string) }
        function script:New-FakeOverlapPr([int]$Number, [string[]]$Labels, [string]$Body, [string[]]$Files, [switch]$Draft, [string]$MergeState = 'BLOCKED', [string]$ReviewDecision = '') {
            return [pscustomobject]@{
                number           = $Number
                labels           = @($Labels | ForEach-Object { [pscustomobject]@{ name = $_ } })
                body             = $Body
                files            = @($Files | ForEach-Object { [pscustomobject]@{ path = $_ } })
                isDraft          = [bool]$Draft
                mergeStateStatus = $MergeState
                reviewDecision   = $ReviewDecision
            }
        }
    }

    BeforeEach {
        $script:FakePrs = @()
        $script:FakeIssues = $null
        $script:FakeMainRuns = $null
        $script:MainRunsRead = 0

        Mock Invoke-Gh {
            param([string[]]$GhArgs)
            if ($GhArgs[0] -eq 'pr' -and $GhArgs[1] -eq 'list') {
                $json = if (@($script:FakePrs).Count -eq 0) { "[]" } else { (@($script:FakePrs) | ConvertTo-Json -Depth 12 -Compress) }
                return [pscustomobject]@{ ExitCode = 0; Output = $json; StdErr = '' }
            }
            # The red-main hold reads - a task issue (REST) and the main check's runs.
            if ($null -ne $script:FakeIssues -and $GhArgs[0] -eq 'api' -and $GhArgs[1] -match '^repos/[^/]+/[^/]+/issues/(\d+)$') {
                $n = [int]$Matches[1]
                if (-not $script:FakeIssues.Contains($n)) { return [pscustomobject]@{ ExitCode = 1; Output = ''; StdErr = 'HTTP 404' } }
                return [pscustomobject]@{ ExitCode = 0; Output = ($script:FakeIssues[$n] | ConvertTo-Json -Depth 6 -Compress); StdErr = '' }
            }
            if ($null -ne $script:FakeMainRuns -and $GhArgs[0] -eq 'run' -and $GhArgs[1] -eq 'list') {
                $script:MainRunsRead++
                $json = if (@($script:FakeMainRuns).Count -eq 0) { "[]" } else { ConvertTo-Json -InputObject @($script:FakeMainRuns) -Depth 6 -Compress }
                return [pscustomobject]@{ ExitCode = 0; Output = $json; StdErr = '' }
            }
            throw "unexpected gh invocation in this test: $($GhArgs -join ' ')"
        }

        # By default every shared-file pair is a real merge conflict, so the older
        # cases keep testing the lower-number-first order. The "only a real merge conflict
        # blocks" context below runs real git instead.
        Mock Invoke-PrOverlapGit {
            param([string]$RootDir, [string[]]$GitArgs)
            $code = if ($GitArgs[0] -eq 'merge-tree') { 1 } else { 0 }
            return [pscustomobject]@{ ExitCode = $code; Output = '' }
        }
    }

    function script:Invoke-OverlapGateCaptured {
        param([int]$PRNumber, [int]$PrListLimit = 200)
        $script:exitCodeCapture = $null
        $out = & {
            $script:exitCodeCapture = Invoke-PROverlapGateMain -PRNumber $PRNumber -Repo "example/repo" -PrListLimit $PrListLimit
        } 6>&1 | Out-String
        return (($out -replace '\s+', ' ').Trim())
    }

    It "No other open PRs - trivially no overlap" {
        $script:FakePrs = @((New-FakeOverlapPr 901 @() "" @("src/server/RoundManager.lua")))

        $out = Invoke-OverlapGateCaptured -PRNumber 901

        $script:exitCodeCapture | Should -Be 0
    }

    It "an empty conflict set is accepted by the overlap-ok budget helper" {
        $root = Split-Path (Split-Path -Parent $script:CheckScript) -Parent
        @(Test-OverlapOkPooledBudget -RootDir $root -GhExe 'unused' -Repo 'example/repo' -Conflicts @() -HeadRefOidByNumber @{}) | Should -Be @()
    }

    It "Two open PRs touching the same file: pr-overlap priority - lower PR number wins, higher waits" {
        $script:FakePrs = @(
            (New-FakeOverlapPr 902 @() "" @("src/server/CombatService.lua")),
            (New-FakeOverlapPr 903 @() "" @("src/server/CombatService.lua", "src/server/ESPService.lua"))
        )

        $outA = Invoke-OverlapGateCaptured -PRNumber 902
        $script:exitCodeCapture | Should -Be 0
        $outA | Should -Match "#903"

        $outB = Invoke-OverlapGateCaptured -PRNumber 903
        $script:exitCodeCapture | Should -Be 1
        $outB | Should -Match "#902"
        $outB | Should -Match "(?i)wait"
    }

    It "Overlap only inside the exclusion list (worklogs/**) is not reported" {
        $script:FakePrs = @(
            (New-FakeOverlapPr 904 @() "" @("worklogs/2026-08-12T1000-a.md")),
            (New-FakeOverlapPr 905 @() "" @("worklogs/2026-08-12T1100-b.md"))
        )

        Invoke-OverlapGateCaptured -PRNumber 904 | Out-Null

        $script:exitCodeCapture | Should -Be 0
    }

    It "overlap-ok label WITHOUT an explanation does not lift the failure" {
        $script:FakePrs = @(
            (New-FakeOverlapPr 906 @("overlap-ok") "no explanation here" @("scripts/verify.ps1")),
            (New-FakeOverlapPr 907 @() "" @("scripts/verify.ps1"))
        )

        Invoke-OverlapGateCaptured -PRNumber 906 | Out-Null

        $script:exitCodeCapture | Should -Be 1
    }

    It "overlap-ok label with a wrong-form explanation names the accepted forms, backtick-code rendered literally" {
        $script:FakePrs = @(
            (New-FakeOverlapPr 912 @("overlap-ok") "overlap-ok shared file, disjoint edits (missing colon)" @("scripts/verify.ps1")),
            (New-FakeOverlapPr 913 @() "" @("scripts/verify.ps1"))
        )

        $out = Invoke-OverlapGateCaptured -PRNumber 912

        $script:exitCodeCapture | Should -Be 1
        # The message must show the accepted code-wrapped form as a real backtick pair around the
        # word with no spaces inside - a double-quoted PowerShell string that mis-escapes its own
        # backticks instead renders "` code `" (spaces, mangled), which is what a review
        # caught: the literal example became a form the gate itself does not accept.
        $out | Should -Match '`code`'
        $out | Should -Not -Match '` code `'
    }

    It "overlap-ok label WITH a one-line explanation lifts the failure" {
        $script:FakePrs = @(
            (New-FakeOverlapPr 908 @("overlap-ok") "overlap-ok: coordinated with #909, see worklog" @("scripts/verify.ps1")),
            (New-FakeOverlapPr 909 @() "" @("scripts/verify.ps1"))
        )

        Invoke-OverlapGateCaptured -PRNumber 908 | Out-Null

        $script:exitCodeCapture | Should -Be 0
    }

    It "A label like x-overlap-ok-extra does NOT match (comma/string-boundary anchoring, not -w)" {
        # Numbered so the fake-label carrier (911) is the HIGHER of the pair: under the pr-overlap
        # priority rule it would fail on priority alone against lower-numbered 910,
        # so this case still isolates what it always tested - that "x-overlap-ok-extra" does not
        # match the overlap-ok label - rather than passing by coincidence of number ordering.
        $script:FakePrs = @(
            (New-FakeOverlapPr 911 @("x-overlap-ok-extra") "overlap-ok: nope" @("scripts/verify.ps1")),
            (New-FakeOverlapPr 910 @() "" @("scripts/verify.ps1"))
        )

        Invoke-OverlapGateCaptured -PRNumber 911 | Out-Null

        $script:exitCodeCapture | Should -Be 1
    }

    It "The requested PR is not in the open-PR list gh returned - infra error, exit 2" {
        $script:FakePrs = @((New-FakeOverlapPr 912 @() "" @()))

        Invoke-OverlapGateCaptured -PRNumber 999 | Out-Null

        $script:exitCodeCapture | Should -Be 2
    }

    It "The failure message names the actual overlapping file, and only that file" {
        # Ported from the deleted scripts/tests/pr-overlap-check.tests.ps1: a
        # gate that says "overlap with #N" without saying which file, or that names a file the
        # counterpart never touched, is a materially different (and worse) gate at the same exit
        # code.
        $script:FakePrs = @(
            (New-FakeOverlapPr 913 @() "" @("src/server/CombatService.lua", "scripts/x.ps1")),
            (New-FakeOverlapPr 914 @() "" @("src/server/CombatService.lua", "src/server/ESPService.lua"))
        )

        $out = Invoke-OverlapGateCaptured -PRNumber 913
        $out | Should -Match ([regex]::Escape("src/server/CombatService.lua"))
        $out | Should -Not -Match ([regex]::Escape("scripts/x.ps1"))

        $outB = Invoke-OverlapGateCaptured -PRNumber 914
        $outB | Should -Not -Match ([regex]::Escape("src/server/ESPService.lua"))
    }

    It "GAME.md and PLATFORM.md are excluded too, not just worklogs/" {
        $script:FakePrs = @(
            (New-FakeOverlapPr 915 @() "" @("GAME.md", "PLATFORM.md")),
            (New-FakeOverlapPr 916 @() "" @("GAME.md", "PLATFORM.md"))
        )

        Invoke-OverlapGateCaptured -PRNumber 915 | Out-Null

        $script:exitCodeCapture | Should -Be 0
    }

    It "A real overlap alongside excluded paths still fails, and only the real file is named" {
        $script:FakePrs = @(
            (New-FakeOverlapPr 917 @() "" @("worklogs/2026-08-14T0900-agent-c.md", "GAME.md", "scripts/verify.ps1")),
            (New-FakeOverlapPr 918 @() "" @("worklogs/2026-08-14T0901-agent-d.md", "GAME.md", "scripts/verify.ps1"))
        )

        # Invoked on the HIGHER-numbered side (918): under the pr-overlap priority rule the
        # lower-numbered 917 would now win outright (exit 0), so testing 918 here is
        # what still exercises a real, still-failing overlap.
        $out = Invoke-OverlapGateCaptured -PRNumber 918

        $script:exitCodeCapture | Should -Be 1
        $out | Should -Match ([regex]::Escape("scripts/verify.ps1"))
        $out | Should -Not -Match 'worklogs/'
        $out | Should -Not -Match 'GAME\.md'
    }

    It "overlap-ok is per-PR: it does not silence the counterpart's own failure" {
        $script:FakePrs = @(
            (New-FakeOverlapPr 919 @("overlap-ok") "overlap-ok: pairing with #920 live, see chat log" @("src/shared/DuelRules.lua")),
            (New-FakeOverlapPr 920 @() "" @("src/shared/DuelRules.lua"))
        )

        Invoke-OverlapGateCaptured -PRNumber 919 | Out-Null
        $script:exitCodeCapture | Should -Be 0

        $outB = Invoke-OverlapGateCaptured -PRNumber 920
        $script:exitCodeCapture | Should -Be 1
        $outB | Should -Match '#919'
    }

    It "gh pr list truncation is a loud failure, not a silent false-green" {
        $script:FakePrs = @(
            (New-FakeOverlapPr 921 @() "" @("src/client/AlertsController.lua")),
            (New-FakeOverlapPr 922 @() "" @("src/client/SpectateController.lua"))
        )

        $out = Invoke-OverlapGateCaptured -PRNumber 921 -PrListLimit 2
        $script:exitCodeCapture | Should -Be 2
        $out | Should -Match "PrListLimit"
        $out | Should -Match "dropped"

        # Sanity: the same fixture under a limit comfortably above the count behaves normally -
        # the failure above is about the count reaching the limit, not about passing
        # -PrListLimit at all.
        Invoke-OverlapGateCaptured -PRNumber 921 -PrListLimit 200 | Out-Null
        $script:exitCodeCapture | Should -Be 0
    }

    It "exactly one of a genuinely-overlapping pair passes, not zero and not both" {
        $script:FakePrs = @(
            (New-FakeOverlapPr 970 @() "" @("docs/roles/dispatcher.md")),
            (New-FakeOverlapPr 975 @() "" @("docs/roles/dispatcher.md"))
        )

        Invoke-OverlapGateCaptured -PRNumber 970 | Out-Null
        $script:exitCodeCapture | Should -Be 0

        $outHigher = Invoke-OverlapGateCaptured -PRNumber 975
        $script:exitCodeCapture | Should -Be 1
        $outHigher | Should -Match "(?i)wait"
        $outHigher | Should -Match "#970"
    }

    It "once the blocking (lower-numbered) PR is no longer open, the previously-blocked PR passes cleanly" {
        # Simulates the blocking PR having merged: the next gate run's `gh pr list --state open`
        # simply no longer contains it - nothing in the gate script itself tracks merges, this
        # falls out of the open-PR snapshot the same way it always has.
        $script:FakePrs = @((New-FakeOverlapPr 975 @() "" @("docs/roles/dispatcher.md")))

        Invoke-OverlapGateCaptured -PRNumber 975 | Out-Null

        $script:exitCodeCapture | Should -Be 0
    }

    It "a PR caught between a lower and a higher conflict still waits (transitive ordering, not just pairwise)" {
        $script:FakePrs = @(
            (New-FakeOverlapPr 960 @() "" @("scripts/x.ps1")),
            (New-FakeOverlapPr 965 @() "" @("scripts/x.ps1", "scripts/y.ps1")),
            (New-FakeOverlapPr 970 @() "" @("scripts/y.ps1"))
        )

        Invoke-OverlapGateCaptured -PRNumber 960 | Out-Null
        $script:exitCodeCapture | Should -Be 0

        $outMiddle = Invoke-OverlapGateCaptured -PRNumber 965
        $script:exitCodeCapture | Should -Be 1
        $outMiddle | Should -Match "#960"
        $outMiddle | Should -Not -Match "Waiting for PR #970"

        $outHighest = Invoke-OverlapGateCaptured -PRNumber 970
        $script:exitCodeCapture | Should -Be 1
        $outHighest | Should -Match "#965"
    }

    It "overlap-ok still exempts a PR regardless of pr-overlap priority ordering (a higher-numbered PR can self-exempt without waiting)" {
        $script:FakePrs = @(
            (New-FakeOverlapPr 980 @() "" @("scripts/z.ps1")),
            (New-FakeOverlapPr 985 @("overlap-ok") "overlap-ok: coordinated with #980, see worklog" @("scripts/z.ps1"))
        )

        Invoke-OverlapGateCaptured -PRNumber 985 | Out-Null

        $script:exitCodeCapture | Should -Be 0
    }

    It "a lower-numbered overlapping DRAFT does not block, and the skip is named" {
        $script:FakePrs = @(
            (New-FakeOverlapPr 1385 @() "" @("scripts/lib/triage.ps1") -Draft),
            (New-FakeOverlapPr 1390 @() "" @("scripts/lib/triage.ps1"))
        )

        $out = Invoke-OverlapGateCaptured -PRNumber 1390

        $script:exitCodeCapture | Should -Be 0
        $out | Should -Match 'skipped draft PR #1385'
        $out | Should -Not -Match 'Waiting for PR #1385'
    }

    It "a draft itself still waits for a lower-numbered non-draft PR" {
        $script:FakePrs = @(
            (New-FakeOverlapPr 1380 @() "" @("scripts/x.ps1")),
            (New-FakeOverlapPr 1385 @() "" @("scripts/x.ps1") -Draft)
        )

        $out = Invoke-OverlapGateCaptured -PRNumber 1385

        $script:exitCodeCapture | Should -Be 1
        $out | Should -Match 'Waiting for PR #1380'
    }

    It "skipping a draft does not lift a wait on a lower-numbered non-draft (lower-number-first order among non-drafts unchanged)" {
        $script:FakePrs = @(
            (New-FakeOverlapPr 1370 @() "" @("scripts/x.ps1")),
            (New-FakeOverlapPr 1385 @() "" @("scripts/x.ps1") -Draft),
            (New-FakeOverlapPr 1390 @() "" @("scripts/x.ps1"))
        )

        $out = Invoke-OverlapGateCaptured -PRNumber 1390

        $script:exitCodeCapture | Should -Be 1
        $out | Should -Match 'skipped draft PR #1385'
        $out | Should -Match 'Waiting for PR #1370'
        $out | Should -Not -Match 'Waiting for PR #1385'
    }

    It "a higher-numbered draft still yields to the lower non-draft, which passes" {
        $script:FakePrs = @(
            (New-FakeOverlapPr 1390 @() "" @("scripts/x.ps1")),
            (New-FakeOverlapPr 1395 @() "" @("scripts/x.ps1") -Draft)
        )

        $out = Invoke-OverlapGateCaptured -PRNumber 1390

        $script:exitCodeCapture | Should -Be 0
        $out | Should -Match '#1395'
        $out | Should -Not -Match 'skipped draft'
    }

    It "a lower-numbered DIRTY (conflict with main) PR does not block, and the skip names the reason" {
        $script:FakePrs = @(
            (New-FakeOverlapPr 1405 @() "" @("scripts/lib/triage.ps1") -MergeState 'DIRTY'),
            (New-FakeOverlapPr 1434 @() "" @("scripts/lib/triage.ps1"))
        )

        $out = Invoke-OverlapGateCaptured -PRNumber 1434

        $script:exitCodeCapture | Should -Be 0
        $out | Should -Match 'skipped PR #1405 \(conflict with main\): it cannot merge now, so it does not block'
        $out | Should -Not -Match 'Waiting for PR #1405'
    }

    It "a lower-numbered CHANGES_REQUESTED PR does not block, and the skip names the reason" {
        $script:FakePrs = @(
            (New-FakeOverlapPr 1409 @() "" @("scripts/lib/triage.ps1") -ReviewDecision 'CHANGES_REQUESTED'),
            (New-FakeOverlapPr 1434 @() "" @("scripts/lib/triage.ps1"))
        )

        $out = Invoke-OverlapGateCaptured -PRNumber 1434

        $script:exitCodeCapture | Should -Be 0
        $out | Should -Match 'skipped PR #1409 \(changes requested\): it cannot merge now'
        $out | Should -Not -Match 'Waiting for PR #1409'
    }

    It "the live 30.09 case - only DIRTY / CHANGES_REQUESTED lower PRs, so the loop PR passes with no label" {
        $script:FakePrs = @(
            (New-FakeOverlapPr 1403 @() "" @("scripts/lib/triage.ps1") -MergeState 'DIRTY'),
            (New-FakeOverlapPr 1405 @() "" @("scripts/lib/triage.ps1", "scripts/tests/triage-apply.tests.ps1") -MergeState 'DIRTY' -ReviewDecision 'CHANGES_REQUESTED'),
            (New-FakeOverlapPr 1409 @() "" @("scripts/lib/triage.ps1") -ReviewDecision 'CHANGES_REQUESTED'),
            (New-FakeOverlapPr 1435 @() "" @("scripts/lib/triage.ps1", "scripts/tests/triage-apply.tests.ps1"))
        )

        $out = Invoke-OverlapGateCaptured -PRNumber 1435

        $script:exitCodeCapture | Should -Be 0
        $out | Should -Match 'skipped PR #1403 \(conflict with main\)'
        $out | Should -Match 'skipped PR #1405 \(conflict with main / changes requested\)'
        $out | Should -Match 'skipped PR #1409 \(changes requested\)'
    }

    It "a clean lower PR (approved, pending review, or state not computed yet) still blocks" -ForEach @(
        @{ MergeState = 'CLEAN'; ReviewDecision = 'APPROVED' },
        @{ MergeState = 'BLOCKED'; ReviewDecision = '' },
        @{ MergeState = 'BLOCKED'; ReviewDecision = 'REVIEW_REQUIRED' },
        @{ MergeState = 'UNKNOWN'; ReviewDecision = '' },
        @{ MergeState = 'BEHIND'; ReviewDecision = 'APPROVED' }
    ) {
        $script:FakePrs = @(
            (New-FakeOverlapPr 1420 @() "" @("scripts/x.ps1") -MergeState $MergeState -ReviewDecision $ReviewDecision),
            (New-FakeOverlapPr 1434 @() "" @("scripts/x.ps1"))
        )

        $out = Invoke-OverlapGateCaptured -PRNumber 1434

        $script:exitCodeCapture | Should -Be 1
        $out | Should -Match 'Waiting for PR #1420'
        $out | Should -Not -Match 'skipped PR #1420'
    }

    It "skipping a stuck PR does not lift a wait on a clean lower PR" {
        $script:FakePrs = @(
            (New-FakeOverlapPr 1400 @() "" @("scripts/x.ps1")),
            (New-FakeOverlapPr 1405 @() "" @("scripts/x.ps1") -MergeState 'DIRTY'),
            (New-FakeOverlapPr 1434 @() "" @("scripts/x.ps1"))
        )

        $out = Invoke-OverlapGateCaptured -PRNumber 1434

        $script:exitCodeCapture | Should -Be 1
        $out | Should -Match 'skipped PR #1405'
        $out | Should -Match 'Waiting for PR #1400'
    }

    It "a PR that is itself DIRTY still waits for a clean lower PR (the rule reads only the other side)" {
        $script:FakePrs = @(
            (New-FakeOverlapPr 1400 @() "" @("scripts/x.ps1")),
            (New-FakeOverlapPr 1434 @() "" @("scripts/x.ps1") -MergeState 'DIRTY' -ReviewDecision 'CHANGES_REQUESTED')
        )

        $out = Invoke-OverlapGateCaptured -PRNumber 1434

        $script:exitCodeCapture | Should -Be 1
        $out | Should -Match 'Waiting for PR #1400'
    }

    It "a lower DRAFT that is also DIRTY is reported once, as a draft" {
        $script:FakePrs = @(
            (New-FakeOverlapPr 1385 @() "" @("scripts/x.ps1") -Draft -MergeState 'DIRTY'),
            (New-FakeOverlapPr 1434 @() "" @("scripts/x.ps1"))
        )

        $out = Invoke-OverlapGateCaptured -PRNumber 1434

        $script:exitCodeCapture | Should -Be 0
        $out | Should -Match 'skipped draft PR #1385'
        $out | Should -Not -Match 'skipped PR #1385'
    }

    Context "a main-fix PR never waits for a PR the red-main merge hold keeps" {
        BeforeEach {
            # usov-andrey/anwisa's real gates.json row names verify-main.yml; the read itself is tested below.
            Mock Get-PrOverlapMainCheck { 'verify-main.yml' }
            $script:MainRunsRead = 0
            $script:RedRuns = @([pscustomobject]@{ status = 'completed'; conclusion = 'failure'; headSha = '9e20'; url = 'u' })
            $script:GreenRuns = @([pscustomobject]@{ status = 'completed'; conclusion = 'success'; headSha = 'a1'; url = 'u' }, [pscustomobject]@{ status = 'completed'; conclusion = 'failure'; headSha = '9e20'; url = 'u' })
            $marker = '<!-- anwisa-triage-urgent: main-red -->'
            # 07.10: issue 2909 carries main-red; 2932 came from the daily red path (marker only, no label); 2898 is ordinary.
            $script:FakeIssues = @{
                2909 = [pscustomobject]@{ number = 2909; labels = @([pscustomobject]@{ name = 'main-red' }, [pscustomobject]@{ name = 'type:defect' }); body = 'verify-main red' }
                2932 = [pscustomobject]@{ number = 2932; labels = @([pscustomobject]@{ name = 'type:defect' }); body = "daily verify: a test fails`n$marker" }
                2898 = [pscustomobject]@{ number = 2898; labels = @([pscustomobject]@{ name = 'type:defect' }); body = 'task stop test' }
            }
            function script:New-TaskPr([int]$Number, [int]$Issue, [string[]]$Files) {
                $p = New-FakeOverlapPr $Number @() "Closes #$Issue" $Files
                $p | Add-Member -NotePropertyName closingIssuesReferences -NotePropertyValue @([pscustomobject]@{ number = $Issue })
                return $p
            }
            $script:Shared = 'scripts/tests/task-wait.tests.ps1'
        }

        It "07.10 case 2: fix PR 2954 (main-red) does not wait for 2941 held by the red-main hold" {
            $script:FakeMainRuns = $script:RedRuns
            $script:FakePrs = @((New-TaskPr 2941 2898 @($script:Shared)), (New-TaskPr 2954 2909 @($script:Shared)))

            $out = Invoke-OverlapGateCaptured -PRNumber 2954

            $script:exitCodeCapture | Should -Be 0
            $out | Should -Match 'skipped PR #2941 \(held by the red-main merge hold: main is red \(verify-main.yml\)'
            $out | Should -Not -Match 'Waiting for PR #2941'
        }

        It "07.10 case 1: fix PR 2949 whose task 2932 lacks main-red (daily red path) does not wait for a held PR" {
            $script:FakeMainRuns = $script:RedRuns
            $script:FakePrs = @((New-TaskPr 2941 2898 @($script:Shared)), (New-TaskPr 2949 2932 @($script:Shared)))

            $out = Invoke-OverlapGateCaptured -PRNumber 2949

            $script:exitCodeCapture | Should -Be 0
            $out | Should -Match 'skipped PR #2941 \(held by the red-main merge hold'
        }

        It "07.10 case 1: 2949 is a main fix too, so it is not held and 2954 waits for it (lower fix merges first)" {
            $script:FakeMainRuns = $script:RedRuns
            $script:FakePrs = @((New-TaskPr 2949 2932 @($script:Shared)), (New-TaskPr 2954 2909 @($script:Shared)))

            $out = Invoke-OverlapGateCaptured -PRNumber 2954

            $script:exitCodeCapture | Should -Be 1
            $out | Should -Match 'Waiting for PR #2949'
        }

        It "a green main holds nothing: the fix PR waits for the lower PR as before" {
            $script:FakeMainRuns = $script:GreenRuns
            $script:FakePrs = @((New-TaskPr 2941 2898 @($script:Shared)), (New-TaskPr 2954 2909 @($script:Shared)))

            $out = Invoke-OverlapGateCaptured -PRNumber 2954

            $script:exitCodeCapture | Should -Be 1
            $out | Should -Match 'Waiting for PR #2941'
        }

        It "a PR that is not a main fix still waits on a red main, and main is not even read" {
            $script:FakeMainRuns = $script:RedRuns
            $script:FakePrs = @((New-TaskPr 2941 2898 @($script:Shared)), (New-TaskPr 2950 2898 @($script:Shared)))

            $out = Invoke-OverlapGateCaptured -PRNumber 2950

            $script:exitCodeCapture | Should -Be 1
            $out | Should -Match 'Waiting for PR #2941'
            $script:MainRunsRead | Should -Be 0
        }

        It "no finished main verdict is not red: the fix PR waits" {
            $script:FakeMainRuns = @()
            $script:FakePrs = @((New-TaskPr 2941 2898 @($script:Shared)), (New-TaskPr 2954 2909 @($script:Shared)))

            Invoke-OverlapGateCaptured -PRNumber 2954 | Out-Null

            $script:exitCodeCapture | Should -Be 1
        }

        It "an unreadable lower task keeps the lower PR blocking, with a warning (conservative side)" {
            $script:FakeMainRuns = $script:RedRuns
            $script:FakePrs = @((New-TaskPr 2941 2999 @($script:Shared)), (New-TaskPr 2954 2909 @($script:Shared)))

            $out = Invoke-OverlapGateCaptured -PRNumber 2954

            $script:exitCodeCapture | Should -Be 1
            $out | Should -Match 'red-main hold not read'
            $out | Should -Match 'Waiting for PR #2941'
        }

        It "a repo without mainCheck has no red-main rule and makes no extra gh call" {
            Mock Get-PrOverlapMainCheck { '' }
            $script:FakeMainRuns = $script:RedRuns
            $script:FakePrs = @((New-TaskPr 2941 2898 @($script:Shared)), (New-TaskPr 2954 2909 @($script:Shared)))

            Invoke-OverlapGateCaptured -PRNumber 2954 | Out-Null

            $script:exitCodeCapture | Should -Be 1
            $script:MainRunsRead | Should -Be 0
        }
    }

    It "Get-PrOverlapMainCheck reads the repo's mainCheck from scripts/gates.json" {
        $root = Split-Path (Split-Path -Parent $script:CheckScript) -Parent
        Get-PrOverlapMainCheck -RootDir $root -Repo 'usov-andrey/anwisa' | Should -Be 'verify-main.yml'
        Get-PrOverlapMainCheck -RootDir $root -Repo 'example/none' | Should -Be ''
    }

    It "gh pr list failing (network/auth/rate limit) surfaces as an infra error, exit 2" {
        # The stderr-banner concern (a realistic non-error stderr line on an
        # otherwise-successful gh call) lived in the OLD harness mechanism, which parsed raw
        # stdout+stderr text through ConvertFrom-Json - a real failure mode of driving `gh` as a
        # child process. Under `Mock Invoke-Gh`, Invoke-Gh itself (including its own
        # stdout/stderr-splitting internals) is replaced outright, so that
        # split is no longer reachable from a test at this level - the same displacement
        # scripts/tests/roadmap-link-check.tests.ps1 already accepted for the identical function
        # shape. What IS still reachable and still worth pinning here: a `gh` call that fails
        # outright must not be swallowed into a false green.
        Mock Invoke-Gh {
            param([string[]]$GhArgs)
            return [pscustomobject]@{ ExitCode = 1; Output = ""; StdErr = "gh: rate limit exceeded" }
        }

        Invoke-OverlapGateCaptured -PRNumber 901 | Out-Null

        $script:exitCodeCapture | Should -Be 2
    }

    Context "overlap-ok's pooled context-size budget check" {
        BeforeAll {
            # Keep projection mechanics independent of the repository's current reading policy.
            # Run the real gate and parser, with a small explicit two-file chain.
            $script:BudgetFixtureRoot = Join-Path $TestDrive 'budget-projection'
            foreach ($dir in @('docs/roles', 'scripts/lib')) {
                New-Item -ItemType Directory -Path (Join-Path $script:BudgetFixtureRoot $dir) -Force | Out-Null
            }
            $sourceRoot = Split-Path -Parent (Split-Path -Parent $script:CheckScript)
            foreach ($file in @('scripts/context-size.ps1', 'scripts/lib/required-reading.ps1')) {
                Copy-Item -LiteralPath (Join-Path $sourceRoot $file) -Destination (Join-Path $script:BudgetFixtureRoot $file)
            }
            Set-Content -LiteralPath (Join-Path $script:BudgetFixtureRoot 'AGENTS.md') -Value "## Required Reading Order`n- [PM](docs/roles/pm.md)"
            Set-Content -LiteralPath (Join-Path $script:BudgetFixtureRoot 'CLAUDE.md') -Value '# Router'
            Set-Content -LiteralPath (Join-Path $script:BudgetFixtureRoot 'docs/roles/pm.md') -Value ("# PM`n" + ('p' * 200) + "`n## Required Reading Order`n- [Reference](../reference.md)`n## Policy`n")
            Set-Content -LiteralPath (Join-Path $script:BudgetFixtureRoot 'docs/reference.md') -Value ('r' * 200)
        }

        AfterAll {
            Remove-ProjectionShadowRoots
        }

        BeforeEach {
            # Stand in for the real discovery (which walks this repo's own AGENTS.md/docs/roles
            # chain) with a fixed one-file set, so these cases don't depend on which files this
            # repo's chain happens to name today.
            Mock Get-PooledBudgetFileSet {
                $set = New-Object 'System.Collections.Generic.HashSet[string]'
                [void]$set.Add('docs/roles/worker.md')
                return $set
            }
            Mock Get-GhFileCharCount { param($GhExe, $Repo, $Path, $Ref) if ($Ref -like "refs/pull/*") { return 0 }; return 100 }
        }

        It "overlap-ok on a pooled file is refused when the projected combined growth would push context-size red" {
            $prA = New-FakeOverlapPr 991 @("overlap-ok") "overlap-ok: coordinated with #992, non-overlapping lines" @("docs/roles/worker.md")
            $prA | Add-Member -NotePropertyName headRefOid -NotePropertyValue "shaA"
            $prB = New-FakeOverlapPr 992 @() "" @("docs/roles/worker.md")
            $prB | Add-Member -NotePropertyName headRefOid -NotePropertyValue "shaB"
            $script:FakePrs = @($prA, $prB)

            Mock Test-ContextSizeGreenWithOverrides {
                param($RootDir, $OverrideCharsByFile)
                if ($OverrideCharsByFile.Count -eq 0) { return $true }
                return $false
            }

            $out = Invoke-OverlapGateCaptured -PRNumber 991
            $script:exitCodeCapture | Should -Be 1
            $out | Should -Match "exemption does not cover the pooled context-size budget"
            $out | Should -Match ([regex]::Escape("docs/roles/worker.md"))
            $out | Should -Match "#992"
        }

        It "this PR's own size is read at its merge ref, so a refresh on main projects the same as the job" {
            $prA = New-FakeOverlapPr 981 @("overlap-ok") "overlap-ok: coordinated with #982" @("docs/roles/worker.md")
            $prA | Add-Member -NotePropertyName headRefOid -NotePropertyValue "shaA"
            $prB = New-FakeOverlapPr 982 @() "" @("docs/roles/worker.md")
            $prB | Add-Member -NotePropertyName headRefOid -NotePropertyValue "shaB"
            $script:FakePrs = @($prA, $prB)

            # main 100, PR 981 merge ref 150, PR 982 head 130: combined = 150 + 30 = 180.
            Mock Get-GhFileCharCount {
                param($GhExe, $Repo, $Path, $Ref)
                if ($Ref -eq 'refs/pull/981/merge') { return 150 }
                if ($Ref -eq 'shaB') { return 130 }
                return 100
            }
            $script:Projected = $null
            Mock Test-ContextSizeGreenWithOverrides {
                param($RootDir, $OverrideCharsByFile)
                if ($OverrideCharsByFile.Count -gt 0) { $script:Projected = $OverrideCharsByFile['docs/roles/worker.md'] }
                return $true
            }

            Invoke-OverlapGateCaptured -PRNumber 981 | Out-Null
            $script:exitCodeCapture | Should -Be 0
            $script:Projected | Should -Be 180
        }

        It "a DRAFT sharing the pooled file is skipped, not projected, so overlap-ok is not refused on its account" {
            $prA = New-FakeOverlapPr 995 @("overlap-ok") "overlap-ok: coordinated with #996" @("docs/roles/worker.md")
            $prA | Add-Member -NotePropertyName headRefOid -NotePropertyValue "shaA"
            $prB = New-FakeOverlapPr 996 @() "" @("docs/roles/worker.md") -Draft
            $prB | Add-Member -NotePropertyName headRefOid -NotePropertyValue "shaB"
            $script:FakePrs = @($prA, $prB)

            # Any projection that includes the draft's growth would go red.
            Mock Test-ContextSizeGreenWithOverrides {
                param($RootDir, $OverrideCharsByFile)
                if ($OverrideCharsByFile.Count -eq 0) { return $true }
                return $false
            }

            $out = Invoke-OverlapGateCaptured -PRNumber 995
            $script:exitCodeCapture | Should -Be 0
            $out | Should -Match 'skipped draft PR #996 in the overlap-ok pooled-budget projection'
            $out | Should -Not -Match '::error::'
        }

        It "overlap-ok on a pooled file passes when the projected combined growth still fits" {
            $prA = New-FakeOverlapPr 993 @("overlap-ok") "overlap-ok: coordinated with #994" @("docs/roles/worker.md")
            $prA | Add-Member -NotePropertyName headRefOid -NotePropertyValue "shaA"
            $prB = New-FakeOverlapPr 994 @() "" @("docs/roles/worker.md")
            $prB | Add-Member -NotePropertyName headRefOid -NotePropertyValue "shaB"
            $script:FakePrs = @($prA, $prB)

            Mock Test-ContextSizeGreenWithOverrides { return $true }

            Invoke-OverlapGateCaptured -PRNumber 993 | Out-Null
            $script:exitCodeCapture | Should -Be 0
        }

        It "a pooled file already red at baseline is left to context-size.ps1's own gate, not reported as a combined-growth violation here" {
            $prA = New-FakeOverlapPr 995 @("overlap-ok") "overlap-ok: coordinated with #996" @("docs/roles/worker.md")
            $prA | Add-Member -NotePropertyName headRefOid -NotePropertyValue "shaA"
            $prB = New-FakeOverlapPr 996 @() "" @("docs/roles/worker.md")
            $prB | Add-Member -NotePropertyName headRefOid -NotePropertyValue "shaB"
            $script:FakePrs = @($prA, $prB)

            Mock Test-ContextSizeGreenWithOverrides { return $false }

            Invoke-OverlapGateCaptured -PRNumber 995 | Out-Null
            $script:exitCodeCapture | Should -Be 0
        }

        It "overlap-ok on a NON-pooled file never calls the budget projection at all" {
            $script:FakePrs = @(
                (New-FakeOverlapPr 997 @("overlap-ok") "overlap-ok: fine" @("scripts/verify.ps1")),
                (New-FakeOverlapPr 998 @() "" @("scripts/verify.ps1"))
            )
            Mock Test-ContextSizeGreenWithOverrides { throw "must not be called for a non-pooled file" }

            Invoke-OverlapGateCaptured -PRNumber 997 | Out-Null
            $script:exitCodeCapture | Should -Be 0
        }

        It "preserves a role's downstream required-reading chain while projecting growth" {
            $rootDir = Split-Path -Parent (Split-Path -Parent $script:CheckScript)
            $workerPath = Join-Path $rootDir 'docs/roles/worker.md'
            $workerChars = Get-LocalNormalizedCharCount $workerPath

            # The role was intentionally reduced; a fixed +3000 no longer exceeds
            # the ceiling. Project a whole ceiling of growth so this remains a real overage
            # proof while preserving the downstream required-reading chain assertion.
            Test-ContextSizeGreenWithOverride -RootDir $rootDir -RelativeFile 'docs/roles/worker.md' -OverrideChars ($workerChars + 14500) | Should -BeFalse
        }

        It "keeps a zero-growth router override green" {
            $rootDir = Split-Path -Parent (Split-Path -Parent $script:CheckScript)
            $agentsPath = Join-Path $rootDir 'AGENTS.md'
            $agentsChars = Get-LocalNormalizedCharCount $agentsPath

            Test-ContextSizeGreenWithOverride -RootDir $rootDir -RelativeFile 'AGENTS.md' -OverrideChars $agentsChars | Should -BeTrue
        }

        It "projects growth in two pooled files together, catching a breach each single-file projection misses" {
            $rootDir = $script:BudgetFixtureRoot
            $pmPath = Join-Path $rootDir 'docs/roles/pm.md'
            $referencePath = Join-Path $rootDir 'docs/reference.md'
            $pmChars = Get-LocalNormalizedCharCount $pmPath
            $referenceChars = Get-LocalNormalizedCharCount $referencePath

            # Discover the current ceiling through the real gate, but bound both memory
            # and probe count. A detached fixture link must fail here, never allocate forever.
            function Find-MaxGreenGrowth([string]$relativeFile, [int]$originalChars) {
                $low = 0
                $high = 16384
                Test-ContextSizeGreenWithOverride -RootDir $rootDir -RelativeFile $relativeFile -OverrideChars $originalChars | Should -BeTrue
                Test-ContextSizeGreenWithOverride -RootDir $rootDir -RelativeFile $relativeFile -OverrideChars ($originalChars + $high) | Should -BeFalse -Because "$relativeFile must be in the bounded fixture chain"
                while (($high - $low) -gt 1) {
                    $middle = $low + [int](($high - $low) / 2)
                    if (Test-ContextSizeGreenWithOverride -RootDir $rootDir -RelativeFile $relativeFile -OverrideChars ($originalChars + $middle)) {
                        $low = $middle
                    }
                    else {
                        $high = $middle
                    }
                }
                return $low
            }

            $referenceRoom = Find-MaxGreenGrowth 'docs/reference.md' $referenceChars
            $pmRoom = Find-MaxGreenGrowth 'docs/roles/pm.md' $pmChars
            $referenceRoom | Should -BeGreaterThan 0
            $pmRoom | Should -BeGreaterThan 0

            # Each side grows by at least one character and at most its own room, so a room of 1
            # still splits as 1 + 1 (combined 2 > 1).
            $referenceGrowth = [Math]::Min($referenceRoom, $pmRoom)
            $pmGrowth = $pmRoom - $referenceGrowth + 1

            Test-ContextSizeGreenWithOverride -RootDir $rootDir -RelativeFile 'docs/reference.md' -OverrideChars ($referenceChars + $referenceGrowth) | Should -BeTrue
            Test-ContextSizeGreenWithOverride -RootDir $rootDir -RelativeFile 'docs/roles/pm.md' -OverrideChars ($pmChars + $pmGrowth) | Should -BeTrue
            Test-ContextSizeGreenWithOverrides -RootDir $rootDir -OverrideCharsByFile @{
                'docs/reference.md' = $referenceChars + $referenceGrowth
                'docs/roles/pm.md' = $pmChars + $pmGrowth
            } | Should -BeFalse
        }

        It "preserves required-reading links for a negative-delta projection" {
            $rootDir = $script:BudgetFixtureRoot
            $pmPath = Join-Path $rootDir 'docs/roles/pm.md'
            $pmChars = Get-LocalNormalizedCharCount $pmPath
            $original = Get-Content -LiteralPath $pmPath -Raw -Encoding UTF8
            $projection = Get-RequiredReadingSafeProjection -Content $original -TargetChars ($pmChars - 100) -RelativeFile 'docs/roles/pm.md'

            $projection.Length | Should -Be ($pmChars - 100)
            $projection | Should -Match '## Required Reading Order'
            $projection | Should -Match '\.\./reference\.md'
            Test-ContextSizeGreenWithOverride -RootDir $rootDir -RelativeFile 'docs/roles/pm.md' -OverrideChars ($pmChars - 100) | Should -BeTrue
            Test-ContextSizeGreenWithOverride -RootDir $rootDir -RelativeFile 'docs/roles/pm.md' -OverrideChars 0 | Should -BeFalse
            Test-ContextSizeGreenWithOverride -RootDir $rootDir -RelativeFile 'docs/roles/pm.md' -OverrideChars $pmChars | Should -BeTrue
        }

        It "projects without ever writing to the live required-reading files" {
            $rootDir = Split-Path -Parent (Split-Path -Parent $script:CheckScript)
            $watched = @('docs/roles/worker.md', '.claude/skills/dev-process/SKILL.md', 'AGENTS.md')

            # LastWriteTime, not just content: a write-then-restore in `finally` would leave the
            # content identical and still have exposed a truncated document to every concurrent
            # reader on this host.  The claim under test is that no write happens at all.
            $before = @{}
            foreach ($rel in $watched) {
                $p = Join-Path $rootDir ($rel -replace '/', [IO.Path]::DirectorySeparatorChar)
                $before[$rel] = [pscustomobject]@{
                    Hash    = (Get-FileHash -LiteralPath $p -Algorithm SHA256).Hash
                    Written = (Get-Item -LiteralPath $p).LastWriteTimeUtc
                }
            }

            $workerChars = Get-LocalNormalizedCharCount (Join-Path $rootDir 'docs/roles/worker.md')
            $skillChars = Get-LocalNormalizedCharCount (Join-Path $rootDir '.claude/skills/dev-process/SKILL.md')
            # Growth (rewrite), the zero target (which used to Remove-Item the live file), and a
            # multi-file projection - every shape that used to mutate the working tree.
            Test-ContextSizeGreenWithOverride -RootDir $rootDir -RelativeFile 'docs/roles/worker.md' -OverrideChars ($workerChars + 3000) | Out-Null
            Test-ContextSizeGreenWithOverride -RootDir $rootDir -RelativeFile 'docs/roles/worker.md' -OverrideChars 0 | Out-Null
            Test-ContextSizeGreenWithOverrides -RootDir $rootDir -OverrideCharsByFile @{
                'docs/roles/worker.md'                  = $workerChars + 3000
                '.claude/skills/dev-process/SKILL.md'   = $skillChars + 3000
            } | Out-Null

            foreach ($rel in $watched) {
                $p = Join-Path $rootDir ($rel -replace '/', [IO.Path]::DirectorySeparatorChar)
                (Test-Path -LiteralPath $p) | Should -BeTrue -Because "$rel must still exist after a projection"
                (Get-FileHash -LiteralPath $p -Algorithm SHA256).Hash | Should -Be $before[$rel].Hash -Because "$rel must be byte-identical after a projection"
                (Get-Item -LiteralPath $p).LastWriteTimeUtc | Should -Be $before[$rel].Written -Because "$rel must never have been written at all"
            }
        }

        It "a projection is derived from the live file, not from the previous probe" {
            $rootDir = Split-Path -Parent (Split-Path -Parent $script:CheckScript)
            $workerChars = Get-LocalNormalizedCharCount (Join-Path $rootDir 'docs/roles/worker.md')

            # The isolated copy is reused across probes, so a shrink must not leak into the next
            # probe's baseline: an unchanged projection stays green even right after a breaching
            # one, and right after the zero target that removes the file from the copy.
            # Project a whole ceiling of growth so the assertion remains a real overage proof
            # after the role was reduced; a fixed +3000 no longer necessarily exceeds it.
            Test-ContextSizeGreenWithOverride -RootDir $rootDir -RelativeFile 'docs/roles/worker.md' -OverrideChars ($workerChars + 14500) | Should -BeFalse
            Test-ContextSizeGreenWithOverride -RootDir $rootDir -RelativeFile 'docs/roles/worker.md' -OverrideChars $workerChars | Should -BeTrue
            Test-ContextSizeGreenWithOverride -RootDir $rootDir -RelativeFile 'docs/roles/worker.md' -OverrideChars 0 | Should -BeFalse
            Test-ContextSizeGreenWithOverride -RootDir $rootDir -RelativeFile 'docs/roles/worker.md' -OverrideChars $workerChars | Should -BeTrue
        }
    }

    Context "cross-file, same-chain pooled budget (combined growth of DIFFERENT pooled files)" {
        BeforeEach {
            # Stand in for the real per-role discovery with a fixed two-role map, so these cases
            # don't depend on which files this repo's chains happen to name today. "worker" pools
            # two DIFFERENT files (the whole point of this check); "reviewer" pools one unrelated file,
            # to prove two different chains are never summed together.
            Mock Get-PooledBudgetFilesByRole {
                $workerSet = New-Object 'System.Collections.Generic.HashSet[string]'
                [void]$workerSet.Add('docs/roles/worker.md')
                [void]$workerSet.Add('.claude/skills/dev-process/SKILL.md')
                $reviewerSet = New-Object 'System.Collections.Generic.HashSet[string]'
                [void]$reviewerSet.Add('docs/roles/reviewer.md')
                return @{ worker = $workerSet; reviewer = $reviewerSet }
            }
            # No merge ref (the merge-ref cases mock one themselves): own sizes stay the local ones.
            Mock Get-GhFileCharCount { param($GhExe, $Repo, $Path, $Ref) if ($Ref -like 'refs/pull/*') { return 0 }; return 100 }
        }

        It "a chain file this PR grows ALONE is sized at the merge ref, same as the job (not shared, not in main's tree)" {
            $prC = New-FakeOverlapPr 1023 @() "" @(".claude/skills/dev-process/SKILL.md")
            $prC | Add-Member -NotePropertyName headRefOid -NotePropertyValue "shaC"
            $prD = New-FakeOverlapPr 1024 @() "" @("docs/roles/worker.md")
            $prD | Add-Member -NotePropertyName headRefOid -NotePropertyValue "shaD"
            $script:FakePrs = @($prC, $prD)
            Mock Get-GhFileCharCount {
                param($GhExe, $Repo, $Path, $Ref)
                if ($Ref -eq 'refs/pull/1023/merge') { return 777 }
                if ($Ref -like 'refs/pull/*') { return 0 }
                return 100
            }
            $script:Seen = @()
            Mock Test-ContextSizeGreenWithOverrides {
                param($RootDir, $OverrideCharsByFile)
                $script:Seen += , $OverrideCharsByFile.Clone()
                return $true
            }

            Invoke-OverlapGateCaptured -PRNumber 1023 | Out-Null
            $script:exitCodeCapture | Should -Be 0
            # Baseline and projection both carry the merge-ref size of the PR's own chain file.
            $script:Seen.Count | Should -Be 2
            $script:Seen[0]['.claude/skills/dev-process/SKILL.md'] | Should -Be 777
            $script:Seen[1]['.claude/skills/dev-process/SKILL.md'] | Should -Be 777
        }

        It "two branches growing DIFFERENT pooled files of the SAME chain, with NO literal overlap and NO overlap-ok label at all, are still refused once combined" {
            $prA = New-FakeOverlapPr 1001 @() "" @("docs/roles/worker.md")
            $prA | Add-Member -NotePropertyName headRefOid -NotePropertyValue "shaA"
            $prB = New-FakeOverlapPr 1002 @() "" @(".claude/skills/dev-process/SKILL.md")
            $prB | Add-Member -NotePropertyName headRefOid -NotePropertyValue "shaB"
            $script:FakePrs = @($prA, $prB)

            Mock Test-ContextSizeGreenWithOverrides {
                param($RootDir, $OverrideCharsByFile)
                if ($OverrideCharsByFile.Count -eq 0) { return $true }
                return $false
            }

            $out = Invoke-OverlapGateCaptured -PRNumber 1001
            $script:exitCodeCapture | Should -Be 1
            $out | Should -Match "SAME required-reading chain"
            $out | Should -Match "worker"
            $out | Should -Match "#1002"
        }

        It "a DRAFT growing a different pooled file of the same chain is skipped, not waited for" {
            $prA = New-FakeOverlapPr 1011 @() "" @("docs/roles/worker.md")
            $prA | Add-Member -NotePropertyName headRefOid -NotePropertyValue "shaA"
            $prB = New-FakeOverlapPr 1010 @() "" @(".claude/skills/dev-process/SKILL.md") -Draft
            $prB | Add-Member -NotePropertyName headRefOid -NotePropertyValue "shaB"
            $script:FakePrs = @($prA, $prB)

            # Any projection that includes the draft's growth would go red.
            Mock Test-ContextSizeGreenWithOverrides {
                param($RootDir, $OverrideCharsByFile)
                if ($OverrideCharsByFile.Count -eq 0) { return $true }
                return $false
            }

            $out = Invoke-OverlapGateCaptured -PRNumber 1011
            $script:exitCodeCapture | Should -Be 0
            $out | Should -Match 'skipped draft PR #1010 in the same-chain pooled-budget projection'
            $out | Should -Not -Match 'SAME required-reading chain'
        }

        It "two branches growing DIFFERENT pooled files of the SAME chain pass when the combined growth still fits" {
            $prA = New-FakeOverlapPr 1003 @() "" @("docs/roles/worker.md")
            $prA | Add-Member -NotePropertyName headRefOid -NotePropertyValue "shaA"
            $prB = New-FakeOverlapPr 1004 @() "" @(".claude/skills/dev-process/SKILL.md")
            $prB | Add-Member -NotePropertyName headRefOid -NotePropertyValue "shaB"
            $script:FakePrs = @($prA, $prB)

            Mock Test-ContextSizeGreenWithOverrides { return $true }

            Invoke-OverlapGateCaptured -PRNumber 1003 | Out-Null
            $script:exitCodeCapture | Should -Be 0
        }

        It "two pooled files in DIFFERENT chains are never summed together" {
            $prA = New-FakeOverlapPr 1005 @() "" @("docs/roles/worker.md")
            $prA | Add-Member -NotePropertyName headRefOid -NotePropertyValue "shaA"
            $prB = New-FakeOverlapPr 1006 @() "" @("docs/roles/reviewer.md")
            $prB | Add-Member -NotePropertyName headRefOid -NotePropertyValue "shaB"
            $script:FakePrs = @($prA, $prB)

            Mock Test-ContextSizeGreenWithOverrides { throw "must not be called: worker.md and reviewer.md are in different chains" }

            Invoke-OverlapGateCaptured -PRNumber 1005 | Out-Null
            $script:exitCodeCapture | Should -Be 0
        }

        It "a literal same-file overlap is left entirely to the overlap-ok budget path, never double-reported under the same-chain message" {
            $prA = New-FakeOverlapPr 1007 @() "" @("docs/roles/worker.md")
            $prA | Add-Member -NotePropertyName headRefOid -NotePropertyValue "shaA"
            $prB = New-FakeOverlapPr 1008 @() "" @("docs/roles/worker.md")
            $prB | Add-Member -NotePropertyName headRefOid -NotePropertyValue "shaB"
            $script:FakePrs = @($prA, $prB)

            Mock Test-ContextSizeGreenWithOverrides { throw "must not be called: this pair shares a literal path, it is Test-OverlapOkPooledBudget's own case" }

            # No overlap-ok label at all: the literal same-file overlap falls to the ordinary
            # pr-overlap priority rule, never to the same-chain budget message.
            $out = Invoke-OverlapGateCaptured -PRNumber 1008
            $script:exitCodeCapture | Should -Be 1
            $out | Should -Not -Match "SAME required-reading chain"
            $out | Should -Match "#1007"
        }

        It "another PR that BOTH shares a literal path with mine AND grows a SECOND, different pooled file in the same chain is still caught (per-file, not per-PR, exclusion)" {
            # Reproduces a real-run finding: PR 1014 touches docs/roles/worker.md (the SAME
            # path PR 1013 touches - literal overlap, Test-OverlapOkPooledBudget's own
            # territory) AND grows .claude/skills/dev-process/SKILL.md, a DIFFERENT pooled file
            # in the same "worker" chain. The old per-PR skip dropped PR 1014 from consideration entirely because of
            # the worker.md overlap, so the SKILL.md growth was never measured by anyone.
            $prA = New-FakeOverlapPr 1013 @() "" @("docs/roles/worker.md")
            $prA | Add-Member -NotePropertyName headRefOid -NotePropertyValue "shaA"
            $prB = New-FakeOverlapPr 1014 @() "" @("docs/roles/worker.md", ".claude/skills/dev-process/SKILL.md")
            $prB | Add-Member -NotePropertyName headRefOid -NotePropertyValue "shaB"
            $script:FakePrs = @($prA, $prB)

            Mock Test-ContextSizeGreenWithOverrides {
                param($RootDir, $OverrideCharsByFile)
                if ($OverrideCharsByFile.Count -eq 0) { return $true }
                # Only SKILL.md may ever be projected here - worker.md is the literal overlap and
                # stays Test-OverlapOkPooledBudget's own file to project, never this check's.
                $OverrideCharsByFile.Keys | Should -Not -Contain 'docs/roles/worker.md'
                return $false
            }

            $out = Invoke-OverlapGateCaptured -PRNumber 1013
            $script:exitCodeCapture | Should -Be 1
            $out | Should -Match "SAME required-reading chain"
            $out | Should -Match "worker"
            $out | Should -Match "#1014"
        }

        It "a chain already red at baseline is left to context-size.ps1's own gate, not reported as a combined-growth violation here" {
            $prA = New-FakeOverlapPr 1009 @() "" @("docs/roles/worker.md")
            $prA | Add-Member -NotePropertyName headRefOid -NotePropertyValue "shaA"
            $prB = New-FakeOverlapPr 1010 @() "" @(".claude/skills/dev-process/SKILL.md")
            $prB | Add-Member -NotePropertyName headRefOid -NotePropertyValue "shaB"
            $script:FakePrs = @($prA, $prB)

            Mock Test-ContextSizeGreenWithOverrides { return $false }

            Invoke-OverlapGateCaptured -PRNumber 1009 | Out-Null
            $script:exitCodeCapture | Should -Be 0
        }

        It "a PR touching only a non-pooled file never triggers the chain-budget projection" {
            $script:FakePrs = @(
                (New-FakeOverlapPr 1011 @() "" @("scripts/verify.ps1")),
                (New-FakeOverlapPr 1012 @() "" @(".claude/skills/dev-process/SKILL.md"))
            )
            Mock Test-ContextSizeGreenWithOverrides { throw "must not be called: PR 1011 touches no pooled file" }

            Invoke-OverlapGateCaptured -PRNumber 1011 | Out-Null
            $script:exitCodeCapture | Should -Be 0
        }
    }

    Context "only a real merge conflict blocks, not a shared file (real git merge-tree)" {
        BeforeAll {
            # A scratch repository: base file of ten lines; branches change different or the same
            # lines of it. Real `git merge-tree` decides, through the gate's own git seam.
            $script:TmpRepo = Join-Path ([IO.Path]::GetTempPath()) ('pr-overlap-1678-' + [Guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path $script:TmpRepo -Force | Out-Null
            function script:Invoke-TmpGit { & git -C $script:TmpRepo @args 2>&1 | Out-String }
            Invoke-TmpGit init -q -b main | Out-Null
            Invoke-TmpGit config user.email 't@example.com' | Out-Null
            Invoke-TmpGit config user.name 't' | Out-Null
            Invoke-TmpGit config core.autocrlf false | Out-Null
            $script:TmpFile = Join-Path $script:TmpRepo 'shared.ps1'
            $lines = 1..10 | ForEach-Object { "line $_" }
            function script:Write-TmpFile([string[]]$Content) { [IO.File]::WriteAllText($script:TmpFile, (($Content -join "`n") + "`n")) }
            Write-TmpFile $lines
            Invoke-TmpGit add shared.ps1 | Out-Null
            Invoke-TmpGit commit -q -m base | Out-Null
            $script:Heads = @{}
            foreach ($b in @(
                    @{ Name = 'first'; Index = 0; Text = 'first line changed by A' },
                    @{ Name = 'last'; Index = 9; Text = 'last line changed by B' },
                    @{ Name = 'firstagain'; Index = 0; Text = 'first line changed by C, differently' })) {
                Invoke-TmpGit checkout -q -b $b.Name main | Out-Null
                $changed = @($lines)
                $changed[$b.Index] = $b.Text
                Write-TmpFile $changed
                Invoke-TmpGit commit -q -am $b.Name | Out-Null
                $script:Heads[$b.Name] = (Invoke-TmpGit rev-parse HEAD).Trim()
            }
        }

        BeforeEach {
            Mock Invoke-PrOverlapGit {
                param([string]$RootDir, [string[]]$GitArgs)
                $o = & git -C $script:TmpRepo @GitArgs 2>&1 | Out-String
                return [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = $o }
            }
        }

        AfterAll {
            Remove-Item -LiteralPath $script:TmpRepo -Recurse -Force -ErrorAction SilentlyContinue
        }

        function script:New-HeadPr([int]$Number, [string]$Head) {
            $pr = New-FakeOverlapPr $Number @() "" @("shared.ps1")
            $pr | Add-Member -NotePropertyName headRefOid -NotePropertyValue $Head
            return $pr
        }

        It "AC-1: two PRs changing DIFFERENT lines of one file both pass, named as merging cleanly" {
            $script:FakePrs = @((New-HeadPr 1101 $script:Heads['first']), (New-HeadPr 1102 $script:Heads['last']))

            $outLow = Invoke-OverlapGateCaptured -PRNumber 1101
            $script:exitCodeCapture | Should -Be 0
            $outHigh = Invoke-OverlapGateCaptured -PRNumber 1102
            $script:exitCodeCapture | Should -Be 0
            $outHigh | Should -Match ([regex]::Escape('shares file shared.ps1 with #1101, merges cleanly'))
            $outHigh | Should -Not -Match '(?i)waiting for'
        }

        It "AC-1: two PRs changing the SAME lines - the lower passes, the higher waits" {
            $script:FakePrs = @((New-HeadPr 1103 $script:Heads['first']), (New-HeadPr 1104 $script:Heads['firstagain']))

            Invoke-OverlapGateCaptured -PRNumber 1103 | Out-Null
            $script:exitCodeCapture | Should -Be 0
            $out = Invoke-OverlapGateCaptured -PRNumber 1104
            $script:exitCodeCapture | Should -Be 1
            $out | Should -Match 'Waiting for PR #1103'
        }

        It "a mixed queue: the higher PR waits only for the lower PR it really conflicts with" {
            $script:FakePrs = @(
                (New-HeadPr 1105 $script:Heads['last']),
                (New-HeadPr 1106 $script:Heads['first']),
                (New-HeadPr 1107 $script:Heads['firstagain'])
            )
            $out = Invoke-OverlapGateCaptured -PRNumber 1107
            $script:exitCodeCapture | Should -Be 1
            $out | Should -Match 'Waiting for PR #1106'
            $out | Should -Not -Match 'Waiting for PR #1105'
            $out | Should -Match 'with #1105, merges cleanly'
        }

        It "a head git cannot find counts as a conflict (old lower-number-first wait), with the reason named" {
            $script:FakePrs = @((New-HeadPr 1108 'missing-head-of-1108'), (New-HeadPr 1109 $script:Heads['last']))
            Mock Invoke-PrOverlapGit {
                param([string]$RootDir, [string[]]$GitArgs)
                if ($GitArgs[0] -eq 'fetch') { return [pscustomobject]@{ ExitCode = 1; Output = 'no remote' } }
                $o = & git -C $script:TmpRepo @GitArgs 2>&1 | Out-String
                return [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = $o }
            }
            $out = Invoke-OverlapGateCaptured -PRNumber 1109
            $script:exitCodeCapture | Should -Be 1
            $out | Should -Match 'head of #1108 not available locally'
            $out | Should -Match 'Waiting for PR #1108'
        }

        It "a clean pair sharing a pooled required-reading file still gets the overlap-ok pooled budget projection" {
            $script:FakePrs = @((New-HeadPr 1110 $script:Heads['first']), (New-HeadPr 1111 $script:Heads['last']))
            Mock Get-PooledBudgetFileSet {
                $set = New-Object 'System.Collections.Generic.HashSet[string]'
                [void]$set.Add('shared.ps1')
                return $set
            }
            Mock Get-GhFileCharCount { param($GhExe, $Repo, $Path, $Ref) if ($Ref -like "refs/pull/*") { return 0 }; return 100 }
            Mock Test-ChainPooledBudget { return @() }
            Mock Test-ContextSizeGreenWithOverrides {
                param($RootDir, $OverrideCharsByFile)
                return ($OverrideCharsByFile.Count -eq 0)
            }
            $out = Invoke-OverlapGateCaptured -PRNumber 1111
            $script:exitCodeCapture | Should -Be 1
            $out | Should -Match 'merges cleanly with the PR\(s\) below, but the combined growth'
            $out | Should -Match '#1110'
        }
    }

    # The tests call the projection helpers directly, so nothing here goes through
    # Invoke-PROverlapGateMain's own disposal. Drop the isolated copies explicitly rather than
    # leaving a temp directory per run behind.
    AfterAll {
        Remove-ProjectionShadowRoots
    }
}
