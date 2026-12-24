if (-not $env:ANWISA_PESTER_SELFRUN) {
    . (Join-Path $PSScriptRoot "helpers\invoke-pester-selfrun.ps1")
    Invoke-PesterSelfRunOrExit -ScriptPath $PSCommandPath
}

# The one main-fix predicate (scripts/lib/main-fix.ps1) read by the factory loop's merge hold
# and by scripts/pr-overlap-gate.ps1. A task is a main fix by the `main-red` label (verify-main path) or by the
# intake's urgent marker `main-red` (the daily red paths file it without the label).

Describe 'main-fix predicate' {
    BeforeAll {
        . (Join-Path (Split-Path -Parent $PSScriptRoot) 'lib\main-fix.ps1')
        $script:Marker = '<!-- anwisa-triage-urgent: main-red -->'
    }

    Context 'Test-MainFixIssue' {
        It 'the main-red label makes a fix (verify-main path)' {
            Test-MainFixIssue -Labels @('type:defect', 'main-red') -Body '' | Should -BeTrue
        }
        It 'the intake marker alone makes a fix (daily red path)' {
            Test-MainFixIssue -Labels @('type:defect') -Body "daily verify: a test fails`n$script:Marker" | Should -BeTrue
        }
        It 'another urgent reason, or none, is not a fix' {
            Test-MainFixIssue -Labels @('type:defect') -Body '<!-- anwisa-triage-urgent: conveyor-blocker -->' | Should -BeFalse
            Test-MainFixIssue -Labels @() -Body $null | Should -BeFalse
            Test-MainFixIssue -Labels @('wave:0') -Body 'mentions main-red in prose' | Should -BeFalse
        }
    }

    Context 'Test-MainFixPr' {
        It 'a PR is a fix when any task it closes or names is one' {
            $issues = @{ 1 = [pscustomobject]@{ Labels = @('type:defect'); Body = '' }; 2 = [pscustomobject]@{ Labels = @(); Body = $script:Marker } }
            $pr = [pscustomobject]@{ number = 9; body = 'Closes #1'; closingIssuesReferences = @([pscustomobject]@{ number = 1 }, [pscustomobject]@{ number = 2 }) }
            Test-MainFixPr -Pr $pr -Issues $issues | Should -BeTrue
        }
        It 'a task missing from -Issues, or no task at all, is not a fix' {
            $pr = [pscustomobject]@{ number = 9; body = 'Closes #3'; closingIssuesReferences = @([pscustomobject]@{ number = 3 }) }
            Test-MainFixPr -Pr $pr -Issues @{} | Should -BeFalse
            Test-MainFixPr -Pr ([pscustomobject]@{ number = 9; body = '' }) -Issues @{} | Should -BeFalse
        }
    }

    Context 'Select-MainRedLabelTargets' {
        BeforeAll {
            function script:Pr($n, $body, [int[]]$closes) { [pscustomobject]@{ number = $n; body = $body; closingIssuesReferences = @($closes | ForEach-Object { [pscustomobject]@{ number = $_ } }) } }
            $script:Url = 'https://github.com/o/r/actions/runs/38751731247'
            $script:Sha = ('0123456789abcdef' * 2 + '01234567')
        }
        It 'a hand-filed task whose PR names the failing run id is a target' {
            $issues = @{ 226 = [pscustomobject]@{ Labels = @('type:defect'); Body = 'repair' } }
            @(Select-MainRedLabelTargets -Prs @(script:Pr 227 'Fixes #226: verify-main run 38751731247 is red' @(226)) -Issues $issues -RunUrl $script:Url -Head $script:Sha) | Should -Be @(226)
        }
        It 'the task body naming the run id or the head sha is enough' {
            $issues = @{ 226 = [pscustomobject]@{ Labels = @(); Body = 'red since 14:28 (run 38751731247)' }; 227 = [pscustomobject]@{ Labels = @(); Body = 'broken at 0123456' } }
            @(Select-MainRedLabelTargets -Prs @(script:Pr 9 'Closes #226' @(226)) -Issues $issues -RunUrl $script:Url -Head $script:Sha) | Should -Be @(226)
            @(Select-MainRedLabelTargets -Prs @(script:Pr 9 'Closes #227' @(227)) -Issues $issues -RunUrl $script:Url -Head $script:Sha) | Should -Be @(227)
        }
        It 'a task that already is a main fix (label or marker) is not a target' {
            $issues = @{ 1 = [pscustomobject]@{ Labels = @('main-red'); Body = '' }; 2 = [pscustomobject]@{ Labels = @(); Body = "38751731247`n$script:Marker" } }
            @(Select-MainRedLabelTargets -Prs @(script:Pr 9 '38751731247' @(1)) -Issues $issues -RunUrl $script:Url).Count | Should -Be 0
            @(Select-MainRedLabelTargets -Prs @(script:Pr 9 '38751731247' @(2)) -Issues $issues -RunUrl $script:Url).Count | Should -Be 0
        }
        It 'an ordinary task that merely mentions the check is not a target' {
            $issues = @{ 5 = [pscustomobject]@{ Labels = @(); Body = 'extend example-main-check.ps1 and the verify-main.yml runner' } }
            @(Select-MainRedLabelTargets -Prs @(script:Pr 6 'Closes #5, touches verify-main' @(5)) -Issues $issues -RunUrl $script:Url -Head $script:Sha).Count | Should -Be 0
        }
        It 'an older run id or a longer number containing it is not the current episode' {
            $issues = @{ 5 = [pscustomobject]@{ Labels = @(); Body = 'run 38751731246 and id 138751731247' } }
            @(Select-MainRedLabelTargets -Prs @(script:Pr 6 'Closes #5' @(5)) -Issues $issues -RunUrl $script:Url).Count | Should -Be 0
        }
        It 'a closed or unknown task, a PR without a task, or no run/sha known gives no target' {
            @(Select-MainRedLabelTargets -Prs @(script:Pr 6 '38751731247' @(5)) -Issues @{} -RunUrl $script:Url).Count | Should -Be 0
            @(Select-MainRedLabelTargets -Prs @(script:Pr 6 '38751731247' @()) -Issues @{ 5 = [pscustomobject]@{ Labels = @(); Body = '' } } -RunUrl $script:Url).Count | Should -Be 0
            @(Select-MainRedLabelTargets -Prs @(script:Pr 6 '38751731247' @(5)) -Issues @{ 5 = [pscustomobject]@{ Labels = @(); Body = '' } }).Count | Should -Be 0
        }
        It 'two PRs on one task give it once' {
            $issues = @{ 7 = [pscustomobject]@{ Labels = @(); Body = '' } }
            @(Select-MainRedLabelTargets -Prs @((script:Pr 1 '38751731247' @(7)), (script:Pr 2 '38751731247' @(7))) -Issues $issues -RunUrl $script:Url) | Should -Be @(7)
        }
    }

    Context 'Get-FactoryMainStateFromRuns reads hashtables and objects alike' {
        It 'newest finished verdict decides' {
            (Get-FactoryMainStateFromRuns -Runs @(@{ status = 'in_progress'; conclusion = '' }, @{ status = 'completed'; conclusion = 'failure'; url = 'u'; headSha = 'h' })).Red | Should -BeTrue
            $s = Get-FactoryMainStateFromRuns -Runs @([pscustomobject]@{ status = 'completed'; conclusion = 'success'; url = 'u'; headSha = 'h' })
            $s.Red | Should -BeFalse
            $s.Known | Should -BeTrue
            $s.Head | Should -Be 'h'
        }
    }
}
