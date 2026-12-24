# Deterministic PM routing contract. No prose or model choice can create a
# dependency which the tracker does not contain.

if (-not $env:ANWISA_PESTER_SELFRUN) {
    . (Join-Path $PSScriptRoot "helpers\invoke-pester-selfrun.ps1")
    Invoke-PesterSelfRunOrExit -ScriptPath $PSCommandPath
}

Describe 'pm-route.ps1 (native blockedBy is the only sequence source)' {
    BeforeAll {
        . (Join-Path (Split-Path -Parent $PSScriptRoot) 'pm-route.ps1')
        function script:New-RouteIssue([int]$Number, [string]$Title, [hashtable[]]$Blockers = @()) {
            [pscustomobject]@{
                number = $Number; title = $Title
                labels = @(
                    [pscustomobject]@{ name = 'status:next' }
                    [pscustomobject]@{ name = 'wave:3' }
                )
                blockedBy = [pscustomobject]@{ nodes = @($Blockers | ForEach-Object { [pscustomobject]$_ }); totalCount = $Blockers.Count }
            }
        }
    }

    BeforeEach {
        $script:QueueFixture = @()
        Mock Invoke-Gh {
            param([string[]]$GhArgs)
            if ($GhArgs[0] -eq 'issue' -and $GhArgs[1] -eq 'list') {
                $json = if (@($script:QueueFixture).Count -eq 0) { '[]' } else { @($script:QueueFixture) | ConvertTo-Json -Depth 12 -Compress }
                return [pscustomobject]@{ ExitCode = 0; Output = $json; StdErr = '' }
            }
            throw "unexpected gh invocation in this test: $($GhArgs -join ' ')"
        }
    }

    It 'two status:next issues without a native relation are both can-parallel, regardless of any prose order' {
        $route = @(Get-PmNativeRoute -Issues @((New-RouteIssue 1071 'A'), (New-RouteIssue 1092 'B')))
        @($route | ForEach-Object { $_.number }) | Should -Be @(1071, 1092)
        @($route | ForEach-Object { $_.route }) | Should -Be @('can-parallel', 'can-parallel')
    }

    It 'after native blockedBy is added, B is explicitly blocked by A and only that relation changes the route' {
        $route = @(Get-PmNativeRoute -Issues @((New-RouteIssue 1071 'A'), (New-RouteIssue 1092 'B' @(@{ number = 1071; state = 'OPEN' }))))
        $b = $route | Where-Object { $_.number -eq 1092 } | Select-Object -First 1
        $b.route | Should -Be 'blocked'
        @($b.blocked_by) | Should -Be @(1071)
    }

    It 'a closed native blocker restores can-parallel without a prose override or relabeling' {
        $b = @(Get-PmNativeRoute -Issues @((New-RouteIssue 1071 'A'), (New-RouteIssue 1092 'B' @(@{ number = 1071; state = 'CLOSED' })))) | Where-Object { $_.number -eq 1092 } | Select-Object -First 1
        $b.route | Should -Be 'can-parallel'
        @($b.blocked_by).Count | Should -Be 0
    }

    It 'a tracker query failure refuses to produce an empty or invented route' {
        Mock Invoke-Gh { [pscustomobject]@{ ExitCode = 1; Output = 'rate limited'; StdErr = 'rate limited' } }
        { Invoke-PmRouteMain -Repo 'example/repo' } | Should -Throw '*rate limited*'
    }
}
