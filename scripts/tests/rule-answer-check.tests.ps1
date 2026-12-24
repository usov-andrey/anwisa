# Pester regression for scripts/rule-answer-check.ps1 (migrated off the
# fake-gh PATH shim under gate-canon.md Rule 1 item 2 / Rule 2).
#
# This file REPLACES the previous scripts/tests/rule-answer-check.tests.ps1, which drove the
# real script as a child process against scripts/tests/helpers/fake-gh-rule-answer.ps1/.cmd (a
# hand-written stand-in program selected via Get-TestShim/PATH). That mechanism itself is not
# touched here - gate-canon.md Rule 2 is migration by displacement, one gate at a time, not a
# rewrite of every existing test in one PR. This file displaces exactly the rule-answer-check
# case: `Mock Invoke-Gh` stands in for `gh` instead of a PATH shim + JSON scratch files, and the
# whole scenario runs in-process instead of spawning a child powershell/pwsh per case. Same
# shape as scripts/tests/roadmap-link-check.tests.ps1, which this file was written
# from - see that file's own header for the full self-bootstrapping writeup.
#
# Every case below is a straight port of the old harness file's own scenario (same PR bodies,
# same patches, same assertions) - only the mechanism (Mock vs PATH-shim child process) changed,
# per this task's own boundary (do not change the check's logic - only the wiring around it
# moves).

if (-not $env:ANWISA_PESTER_SELFRUN) {
    . (Join-Path $PSScriptRoot "helpers\invoke-pester-selfrun.ps1")
    Invoke-PesterSelfRunOrExit -ScriptPath $PSCommandPath
}

Describe "rule-answer-check.ps1 (Mock Invoke-Gh, no fake-gh PATH shim)" {

    BeforeAll {
        $script:CheckScript = Join-Path (Split-Path -Parent $PSScriptRoot) "rule-answer-check.ps1"

        # Dot-sourced with a placeholder -PRNumber, same reason roadmap-link-check.tests.ps1
        # dot-sources with -PRNumber 0: it only satisfies this file's own
        # [Parameter(Mandatory)] binding for THIS dot-source statement, never actually read -
        # the bottom-of-file guard only runs the top-level call when the file is invoked as a
        # program. Every real scenario below calls Invoke-RuleAnswerCheckMain directly.
        . $script:CheckScript -PRNumber 0

        # Builds the same shape `gh api repos/<repo>/pulls/<n>/files` returns.
        function script:New-FileEntry([string]$Filename, [string]$Status, $Patch) {
            return [pscustomobject]@{ filename = $Filename; status = $Status; patch = $Patch }
        }

        # Set here, not at Describe body level (outside BeforeAll/It) - a plain assignment at
        # Describe body level runs during Pester's Discovery phase only and is invisible during
        # the Run phase, same trap roadmap-link-check.tests.ps1 documents for functions defined
        # outside BeforeAll (reproduced here first: every It below silently saw $null for these
        # two variables until they moved in here).
        $script:AddPatch = "@@ -1,2 +1,3 @@`n context`n+Tell them to run checks in the foreground and never yield.`n context"
        $script:RemoveOnlyPatch = "@@ -1,3 +1,2 @@`n context`n-a line that went away`n context"

        # The rule file the scenarios below drive the gate with, taken from the script's own live
        # declaration rather than written down here. These cases used to name
        # docs/roles/coordinator.md, which had not existed since 2026-08-16 - the tests went on
        # passing against a path the gate could never see in a real PR, which is the same defect
        # class as the phantom itself, one level up. Reading $script:TargetFiles means a future
        # change to the gate's scope moves these cases with it or fails loudly here.
        $script:RuleFileUnderTest = $script:TargetFiles[0]
        $script:OtherRuleFile = $script:TargetFiles[1]
        $script:RuleFilePattern = [regex]::Escape($script:RuleFileUnderTest)
    }

    BeforeEach {
        $script:PrBody = $null
        $script:PrFiles = @()

        Mock Invoke-Gh {
            param([string[]]$GhArgs)
            if ($GhArgs[0] -eq 'pr' -and $GhArgs[1] -eq 'view') {
                $json = ([pscustomobject]@{ body = $script:PrBody } | ConvertTo-Json -Depth 10 -Compress)
                return [pscustomobject]@{ ExitCode = 0; Output = $json }
            }
            if ($GhArgs[0] -eq 'api') {
                $json = if (@($script:PrFiles).Count -eq 0) { "[]" } else { (@($script:PrFiles) | ConvertTo-Json -Depth 10 -Compress) }
                return [pscustomobject]@{ ExitCode = 0; Output = $json }
            }
            throw "unexpected gh invocation in this test: $($GhArgs -join ' ')"
        }
    }


    It "A PR touching no target file passes without needing an answer" {
        $script:PrBody = "just a game-code fix, no rule files touched"
        $script:PrFiles = @((New-FileEntry "src/server/RoundManager.lua" "modified" $script:AddPatch))

        $exitCode = Invoke-RuleAnswerCheckMain -PRNumber 901 -Repo "example/repo"

        $exitCode | Should -Be 0
    }

    It "A PR adding lines to a target file WITHOUT an answer section fails - RED case for AC-3" {
        $script:PrBody = "Fixes #152`n`nAdds a new process rule. No mention of a deterministic check anywhere in this body."
        $script:PrFiles = @((New-FileEntry $script:RuleFileUnderTest "modified" $script:AddPatch))

        $out = & { $script:exitCodeCapture = Invoke-RuleAnswerCheckMain -PRNumber 902 -Repo "example/repo" } 6>&1 | Out-String

        $script:exitCodeCapture | Should -Be 1
        $out | Should -Match $script:RuleFilePattern
    }

    It "The same PR shape WITH an answer section passes - GREEN case for AC-3" {
        $script:PrBody = "Fixes #152`n`nAdds a new process rule.`n`n## Deterministic check`n`nimpossible: a judgment over free session text, not over a file diff."
        $script:PrFiles = @((New-FileEntry $script:RuleFileUnderTest "modified" $script:AddPatch))

        $exitCode = Invoke-RuleAnswerCheckMain -PRNumber 903 -Repo "example/repo"

        $exitCode | Should -Be 0
    }

    It "A plain 'Deterministic check: possible' label (naming a concrete check) also satisfies the answer" {
        $script:PrBody = "Closes #152`n`nDeterministic check: possible - scripts/rule-answer-check.ps1 red/green pair attached below."
        $script:PrFiles = @((New-FileEntry "AGENTS.md" "modified" $script:AddPatch))

        $exitCode = Invoke-RuleAnswerCheckMain -PRNumber 904 -Repo "example/repo"

        $exitCode | Should -Be 0
    }

    # The English form is the only accepted answer; the legacy Russian
    # form is refused (see the case built from code points below).

    It "English '## Deterministic check' with 'impossible' satisfies the answer" {
        $script:PrBody = "Fixes #152`n`nAdds a new process rule.`n`n## Deterministic check`n`nImpossible: a judgment over free session text, not over a file diff."
        $script:PrFiles = @((New-FileEntry $script:RuleFileUnderTest "modified" $script:AddPatch))

        $exitCode = Invoke-RuleAnswerCheckMain -PRNumber 914 -Repo "example/repo"

        $exitCode | Should -Be 0
    }

    It "English bold label '**Deterministic check:** possible' satisfies the answer" {
        $script:PrBody = "Closes #152`n`n**Deterministic check:** possible - scripts/rule-answer-check.ps1 red/green pair attached below."
        $script:PrFiles = @((New-FileEntry "AGENTS.md" "modified" $script:AddPatch))

        $exitCode = Invoke-RuleAnswerCheckMain -PRNumber 915 -Repo "example/repo"

        $exitCode | Should -Be 0
    }

    It "English 'POSSIBLE' in all caps passes - case folding applies to the English pair too" {
        $script:PrBody = "Fixes #2430`n`n## Deterministic check`n`nPOSSIBLE: rule-answer-check.tests.ps1 covers it."
        $script:PrFiles = @((New-FileEntry "AGENTS.md" "modified" $script:AddPatch))

        $exitCode = Invoke-RuleAnswerCheckMain -PRNumber 916 -Repo "example/repo"

        $exitCode | Should -Be 0
    }

    It "English 'possibly' (not 'possible') still fails - the English word list is exact" {
        $script:PrBody = "Fixes #2430`n`n## Deterministic check`n`nPossibly worth checking by hand."
        $script:PrFiles = @((New-FileEntry "AGENTS.md" "modified" $script:AddPatch))

        $exitCode = Invoke-RuleAnswerCheckMain -PRNumber 917 -Repo "example/repo"

        $exitCode | Should -Be 1
    }

    It "'impossible' matches as itself, not as 'possible' inside it - the two English words never cross-match" {
        $possibleOnly = [regex]::new('\bpossible\b', [System.Text.RegularExpressions.RegexOptions]'IgnoreCase, CultureInvariant')
        $possibleOnly.IsMatch("impossible: no diff-shaped signal") | Should -BeFalse

        $script:PrBody = "Fixes #2430`n`n## Deterministic check`n`nimpossible: no diff-shaped signal exists."
        $script:PrFiles = @((New-FileEntry "AGENTS.md" "modified" $script:AddPatch))

        $exitCode = Invoke-RuleAnswerCheckMain -PRNumber 918 -Repo "example/repo"

        $exitCode | Should -Be 0
    }

    It "An English heading with an empty section still fails" {
        $script:PrBody = "Fixes #152`n`n## Deterministic check`n`n## Another section`n`nnothing on topic, although a check is possible."
        $script:PrFiles = @((New-FileEntry "AGENTS.md" "modified" $script:AddPatch))

        $exitCode = Invoke-RuleAnswerCheckMain -PRNumber 919 -Repo "example/repo"

        $exitCode | Should -Be 1
    }

    It "The legacy Russian heading and answer no longer count" {
        # "Deterministic check" / "impossible" in Russian, built from code points.
        $heading = [regex]::Unescape('\u0414\u0435\u0442\u0435\u0440\u043c\u0438\u043d\u0438\u0440\u043e\u0432\u0430\u043d\u043d\u0430\u044f \u043f\u0440\u043e\u0432\u0435\u0440\u043a\u0430')
        $answer = [regex]::Unescape('\u043d\u0435\u0432\u043e\u0437\u043c\u043e\u0436\u043d\u0430')
        $script:PrBody = "Fixes #152`n`n## $heading`n`n${answer}: a judgment over free session text."
        $script:PrFiles = @((New-FileEntry "AGENTS.md" "modified" $script:AddPatch))

        $exitCode = Invoke-RuleAnswerCheckMain -PRNumber 922 -Repo "example/repo"

        $exitCode | Should -Be 1
    }

    It "The English phrase inside ordinary prose is not the answer label" {
        $script:PrBody = "Fixes #152`n`nWe did not look for a deterministic check; whether one is possible is left open."
        $script:PrFiles = @((New-FileEntry "AGENTS.md" "modified" $script:AddPatch))

        $exitCode = Invoke-RuleAnswerCheckMain -PRNumber 920 -Repo "example/repo"

        $exitCode | Should -Be 1
    }

    It "The failure message names the English form only" {
        $script:PrBody = "no answer anywhere"
        $script:PrFiles = @((New-FileEntry "AGENTS.md" "modified" $script:AddPatch))

        $out = & { $script:exitCodeCapture = Invoke-RuleAnswerCheckMain -PRNumber 921 -Repo "example/repo" } 6>&1 | Out-String

        $script:exitCodeCapture | Should -Be 1
        $out | Should -Match "no 'Deterministic check: possible \(which check\) / impossible \(why not\)' answer"
        $out | Should -Not -Match 'still accepted'
    }

    It "A PR that only REMOVES lines from a target file does not need an answer" {
        $script:PrBody = "Trims a stale paragraph, nothing added."
        $script:PrFiles = @((New-FileEntry ".claude/skills/dev-process/SKILL.md" "modified" $script:RemoveOnlyPatch))

        $exitCode = Invoke-RuleAnswerCheckMain -PRNumber 905 -Repo "example/repo"

        $exitCode | Should -Be 0
    }

    It "A removed target file (status: removed) is skipped even if its patch shows content" {
        $script:PrBody = "Deletes the whole handbook."
        $script:PrFiles = @((New-FileEntry $script:RuleFileUnderTest "removed" $script:AddPatch))

        $exitCode = Invoke-RuleAnswerCheckMain -PRNumber 906 -Repo "example/repo"

        $exitCode | Should -Be 0
    }

    It "A heading with no real answer after it (empty section) still fails" {
        $script:PrBody = "Fixes #152`n`n## Deterministic check`n`n## Another section`n`nnothing on topic."
        $script:PrFiles = @((New-FileEntry "AGENTS.md" "modified" $script:AddPatch))

        $exitCode = Invoke-RuleAnswerCheckMain -PRNumber 907 -Repo "example/repo"

        $exitCode | Should -Be 1
    }

    It "Two target files touched, only one with additions - only that one is named" {
        $script:PrBody = "no answer anywhere"
        $script:PrFiles = @(
            (New-FileEntry $script:OtherRuleFile "modified" $script:RemoveOnlyPatch),
            (New-FileEntry $script:RuleFileUnderTest "modified" $script:AddPatch)
        )

        $out = & { $script:exitCodeCapture = Invoke-RuleAnswerCheckMain -PRNumber 908 -Repo "example/repo" } 6>&1 | Out-String

        $script:exitCodeCapture | Should -Be 1
        $out | Should -Match $script:RuleFilePattern
        $out | Should -Not -Match ("adds lines to {0}" -f [regex]::Escape($script:OtherRuleFile))
    }

    It "A target file with additions but a missing patch is inconclusive, not a silent pass" {
        $script:PrBody = "no answer anywhere"
        $script:PrFiles = @((New-FileEntry "AGENTS.md" "modified" $null))

        $exitCode = Invoke-RuleAnswerCheckMain -PRNumber 909 -Repo "example/repo"

        $exitCode | Should -Be 2
    }

    # Case-insensitivity boundary (see rule-answer-check.ps1's own header comment):
    # sentence-start capitalization, all-caps, and interior mixed case must all pass, while a
    # same-stem-but-different real word must still fail - proof the fix widens case folding
    # only, not which words match.

    It "'Possible' capitalized at sentence start passes" {
        $script:PrBody = "Fixes #362`n`n## Deterministic check`n`nPossible: rule-answer-check.tests.ps1 covers this exact regression."
        $script:PrFiles = @((New-FileEntry "AGENTS.md" "modified" $script:AddPatch))

        $exitCode = Invoke-RuleAnswerCheckMain -PRNumber 910 -Repo "example/repo"

        $exitCode | Should -Be 0
    }

    It "'IMPOSSIBLE' in all caps passes" {
        $script:PrBody = "Fixes #362`n`n## Deterministic check`n`nIMPOSSIBLE - a judgment over free text, not over the diff."
        $script:PrFiles = @((New-FileEntry "AGENTS.md" "modified" $script:AddPatch))

        $exitCode = Invoke-RuleAnswerCheckMain -PRNumber 911 -Repo "example/repo"

        $exitCode | Should -Be 0
    }

    It "Interior mixed case 'imPOSsible' passes" {
        $script:PrBody = "Fixes #362`n`n## Deterministic check`n`nimPOSsible: the reviewer performs the check by hand."
        $script:PrFiles = @((New-FileEntry "AGENTS.md" "modified" $script:AddPatch))

        $exitCode = Invoke-RuleAnswerCheckMain -PRNumber 912 -Repo "example/repo"

        $exitCode | Should -Be 0
    }

    It "A different real word ('Possibility', not 'possible') still fails - IgnoreCase does not widen which words match" {
        $script:PrBody = "Fixes #362`n`n## Deterministic check`n`nPossibility: worth checking this by hand."
        $script:PrFiles = @((New-FileEntry "AGENTS.md" "modified" $script:AddPatch))

        $exitCode = Invoke-RuleAnswerCheckMain -PRNumber 913 -Repo "example/repo"

        $exitCode | Should -Be 1
    }
}
