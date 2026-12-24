# Pester regression for scripts/pr-mergeable.ps1: the review stage asks GitHub whether
# the PR conflicts with main. GitHub answers UNKNOWN until it has computed the merge, so the
# script must ask again instead of reading UNKNOWN as clean; `Mock Invoke-Gh` stands in for gh.

if (-not $env:ANWISA_PESTER_SELFRUN) {
    . (Join-Path $PSScriptRoot "helpers\invoke-pester-selfrun.ps1")
    Invoke-PesterSelfRunOrExit -ScriptPath $PSCommandPath
}

Describe "pr-mergeable.ps1" {
    BeforeAll {
        . (Join-Path (Split-Path -Parent $PSScriptRoot) "pr-mergeable.ps1") -Pr 0

        function script:Set-GhAnswers([string[]]$States) {
            $script:Answers = [System.Collections.Generic.Queue[string]]::new([string[]]$States)
            $script:Calls = [System.Collections.Generic.List[string]]::new()
        }

        Mock Start-Sleep {}
        Mock Invoke-Gh {
            $script:Calls.Add(($GhArgs -join ' '))
            $state = $script:Answers.Dequeue()
            [pscustomobject]@{ ExitCode = 0; StdErr = ''
                Output = @("{""mergeable"":""$state"",""mergeStateStatus"":""BLOCKED""}") }
        }
    }

    It "exits 0 on MERGEABLE after one snapshot" {
        Set-GhAnswers @('MERGEABLE')
        Get-PrMergeable -GhExe gh -Pr 931 -Repo o/r -RetrySeconds 60 -Retries 3 | Should -Be 0
        $script:Calls | Should -Be @('pr view 931 --json mergeable,mergeStateStatus --repo o/r')
        Should -Invoke Start-Sleep -Times 0 -Exactly
    }

    It "exits 1 on CONFLICTING" {
        Set-GhAnswers @('CONFLICTING')
        Get-PrMergeable -GhExe gh -Pr 931 -Repo o/r -RetrySeconds 60 -Retries 3 | Should -Be 1
    }

    It "asks again after 60 s while GitHub answers UNKNOWN, then exits 0 on MERGEABLE" {
        Set-GhAnswers @('UNKNOWN', 'UNKNOWN', 'MERGEABLE')
        Get-PrMergeable -GhExe gh -Pr 931 -Repo o/r -RetrySeconds 60 -Retries 3 | Should -Be 0
        $script:Calls.Count | Should -Be 3
        Should -Invoke Start-Sleep -Times 2 -Exactly -ParameterFilter { $Seconds -eq 60 }
    }

    It "exits 2 when GitHub still answers UNKNOWN after three retries" {
        Set-GhAnswers @('UNKNOWN', 'UNKNOWN', 'UNKNOWN', 'UNKNOWN', 'MERGEABLE')
        Get-PrMergeable -GhExe gh -Pr 931 -Repo o/r -RetrySeconds 60 -Retries 3 | Should -Be 2
        $script:Calls.Count | Should -Be 4
    }
}
