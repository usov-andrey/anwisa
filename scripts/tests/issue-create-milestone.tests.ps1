# Exercise the intake's actual creation arguments, including source and process lookup.
param([string]$OnlyCase = '')
if (-not $env:ANWISA_PESTER_SELFRUN) {
    . (Join-Path $PSScriptRoot 'helpers/invoke-pester-selfrun.ps1')
    Invoke-PesterSelfRunOrExit -ScriptPath $PSCommandPath -OnlyCase $OnlyCase
}
Describe 'intake milestone inheritance' {
    BeforeAll {
        . (Join-Path (Split-Path -Parent $PSScriptRoot) 'lib/gh.ps1')
        . (Join-Path (Split-Path -Parent $PSScriptRoot) 'lib/issue-intake.ps1')
    }
    BeforeEach {
        $script:Created = @(); $script:Bodies = @(); $script:Calls = @()
        $script:Milestone = @{ number = 3; title = 'Open stage'; state = 'open' }
        Mock Invoke-Gh {
            param($GhExe, $GhArgs)
            $script:Calls += ,@($GhArgs)
            $output = ''
            if ($GhArgs[0] -eq 'api') {
                if ($GhArgs[1] -like '*/issues/*') { $output = @{ milestone = $script:Milestone } | ConvertTo-Json }
                elseif ($GhArgs[1] -like '*/contents/*') {
                    $output = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('{"factoryLoop":{"currentMilestone":3}}'))
                }
                else { $output = ConvertTo-Json -Depth 5 -InputObject @(@($script:Milestone)) }
            }
            elseif ($GhArgs[0] -eq 'issue' -and $GhArgs[1] -eq 'create') {
                $script:Created += ,@($GhArgs)
                $script:Bodies += [IO.File]::ReadAllText($GhArgs[([array]::IndexOf($GhArgs, '--body-file') + 1)])
                $output = 'https://github.com/o/r/issues/5'
            }
            else { throw "Unexpected call: $($GhArgs -join ' ')" }
            [pscustomobject]@{ ExitCode = 0; Output = $output; StdErr = '' }
        }
    }
    It 'inherits an open milestone for <Title> through intake creation' -ForEach @(
        @{ Title = 'Remainder #7: work' }, @{ Title = 'Prerequisite #7: work' }, @{ Title = 'Other work'; Body = 'Parent: #7' }
    ) {
        $null = New-IntakeIssue -GhExe gh -Repo o/r -Title $Title -Body $Body -Labels @('type:task', 'no-roadmap,status:next') -ExtraArgs @('--milestone', 'wrong')
        $a = $script:Created[0]
        $a[([array]::IndexOf($a, '--milestone') + 1)] | Should -Be 'Open stage'
        $a | Should -Not -Contain 'no-roadmap'
        $a | Should -Not -Contain 'status:next'
    }
    It 'creates without a milestone or no-roadmap and logs a closed source' {
        $script:Milestone.state = 'closed'
        $log = New-IntakeIssue -GhExe gh -Repo o/r -Title 'Remainder #7: work' -Labels @('no-roadmap') 6>&1 | Out-String
        $script:Created[0] | Should -Not -Contain '--milestone'
        $script:Created[0] | Should -Not -Contain 'no-roadmap'
        $log | Should -Match 'source #7 milestone is closed; controller assignment required'
        $script:Bodies[0] | Should -Match 'source #7 milestone is closed'
    }
    It 'does not substitute the process milestone for a source with none' {
        $script:Milestone = $null
        $log = New-IntakeIssue -GhExe gh -Repo o/r -Title 't' -SourceIssue 7 6>&1 | Out-String
        $script:Created[0] | Should -Not -Contain '--milestone'
        $log | Should -Match 'source #7 has no milestone'
        @($script:Calls | Where-Object { $_[1] -like '*/contents/*' }).Count | Should -Be 0
    }
    It 'files pipeline-own issues in the configured open process milestone' {
        $null = New-IntakeIssue -PipelineOwn -GhExe gh -Repo o/r -Title 'main-red' -Labels @('no-roadmap')
        $a = $script:Created[0]
        $a[([array]::IndexOf($a, '--milestone') + 1)] | Should -Be 'Open stage'
        $a | Should -Not -Contain 'no-roadmap'
        @($script:Calls | Where-Object { $_[1] -eq 'repos/o/r/contents/scripts/gates.json' }).Count | Should -Be 1
    }
    It 'rejects a closed explicit or process milestone without a label fallback' {
        $script:Milestone.state = 'closed'
        $log = New-IntakeIssue -PipelineOwn -GhExe gh -Repo o/r -Title 't' -ExtraArgs @('--milestone', '3') 6>&1 | Out-String
        $script:Created[0] | Should -Not -Contain '--milestone'
        $script:Created[0] | Should -Not -Contain 'no-roadmap'
        $log | Should -Match 'closed or missing'
    }
}
