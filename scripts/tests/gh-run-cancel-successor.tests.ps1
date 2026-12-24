# Pester regression for scripts/lib/gh-run-cancel-successor.ps1.
#
# `Mock Invoke-Gh` stands in for every `gh` call this library makes - "no fake-gh PATH
# shim" (gate-canon.md Rule 1 item 2).

if (-not $env:ANWISA_PESTER_SELFRUN) {
    . (Join-Path $PSScriptRoot "helpers\invoke-pester-selfrun.ps1")
    Invoke-PesterSelfRunOrExit -ScriptPath $PSCommandPath
}

Describe "gh-run-cancel-successor.ps1" {

    BeforeAll {
        $script:LibRoot = Split-Path -Parent $PSScriptRoot
        . (Join-Path $script:LibRoot "lib\gh.ps1")
        . (Join-Path $script:LibRoot "lib\gh-run-cancel-successor.ps1")

        function script:New-Run([long]$Id, [string]$CreatedAt) {
            return [pscustomobject]@{ id = $Id; created_at = $CreatedAt }
        }
    }

    Context "Get-GhWorkflowRunsForHead" {
        It "returns the workflow_runs array for the requested workflow file and head" {
            Mock Invoke-Gh {
                param([string[]]$GhArgs)
                $joined = $GhArgs -join ' '
                if ($joined -eq 'api repos/owner/repo/actions/workflows/verify.yml/runs?event=pull_request&head_sha=abc123') {
                    $body = @{ workflow_runs = @((New-Run 1 '2026-09-13T10:00:00Z'), (New-Run 2 '2026-09-13T10:05:00Z')) }
                    return [pscustomobject]@{ ExitCode = 0; Output = ($body | ConvertTo-Json -Depth 8 -Compress); StdErr = '' }
                }
                throw "unexpected gh call: $joined"
            }

            $runs = Get-GhWorkflowRunsForHead -GhExe 'gh' -Repo 'owner/repo' -WorkflowFile 'verify.yml' -HeadSha 'abc123'

            $runs.Count | Should -Be 2
            ($runs | ForEach-Object Id) | Should -Be @(1, 2)
        }

        It "returns an empty array (not $null / not an error) when no run exists for this head" {
            Mock Invoke-Gh {
                return [pscustomobject]@{ ExitCode = 0; Output = '{"workflow_runs":[]}'; StdErr = '' }
            }

            $runs = @(Get-GhWorkflowRunsForHead -GhExe 'gh' -Repo 'owner/repo' -WorkflowFile 'verify.yml' -HeadSha 'abc123')

            $runs.Count | Should -Be 0
        }

        It "throws when gh itself fails" {
            Mock Invoke-Gh { return [pscustomobject]@{ ExitCode = 1; Output = ''; StdErr = 'rate limited' } }

            { Get-GhWorkflowRunsForHead -GhExe 'gh' -Repo 'owner/repo' -WorkflowFile 'verify.yml' -HeadSha 'abc123' } | Should -Throw
        }
    }

    Context "Test-RunHasNewerSuccessor" {
        It "the original bug pattern: a cancelled run with NO later run for this head is not a successor" {
            Mock Invoke-Gh {
                $body = @{ workflow_runs = @((New-Run 1 '2026-09-13T10:00:00Z')) }
                return [pscustomobject]@{ ExitCode = 0; Output = ($body | ConvertTo-Json -Depth 8 -Compress); StdErr = '' }
            }

            $result = Test-RunHasNewerSuccessor -GhExe 'gh' -Repo 'owner/repo' -WorkflowFile 'verify.yml' -HeadSha 'abc123' `
                -CancelledAt ([datetime]'2026-09-13T10:00:00Z') -CancelledRunId 1

            $result | Should -Be $false
        }

        It "finds a successor: a later run of the same workflow for the same head exists" {
            Mock Invoke-Gh {
                $body = @{ workflow_runs = @((New-Run 1 '2026-09-13T10:00:00Z'), (New-Run 2 '2026-09-13T10:10:00Z')) }
                return [pscustomobject]@{ ExitCode = 0; Output = ($body | ConvertTo-Json -Depth 8 -Compress); StdErr = '' }
            }

            $result = Test-RunHasNewerSuccessor -GhExe 'gh' -Repo 'owner/repo' -WorkflowFile 'verify.yml' -HeadSha 'abc123' `
                -CancelledAt ([datetime]'2026-09-13T10:00:00Z') -CancelledRunId 1

            $result | Should -Be $true
        }

        It "never counts the cancelled run itself as its own successor" {
            Mock Invoke-Gh {
                $body = @{ workflow_runs = @((New-Run 1 '2026-09-13T10:00:00Z')) }
                return [pscustomobject]@{ ExitCode = 0; Output = ($body | ConvertTo-Json -Depth 8 -Compress); StdErr = '' }
            }

            # No -CancelledRunId given: the run's own created_at equals CancelledAt, not later
            # than it, so it must not be misread as a successor of itself either way.
            $result = Test-RunHasNewerSuccessor -GhExe 'gh' -Repo 'owner/repo' -WorkflowFile 'verify.yml' -HeadSha 'abc123' `
                -CancelledAt ([datetime]'2026-09-13T10:00:00Z')

            $result | Should -Be $false
        }
    }

    Context "Invoke-GhRunCancelWithSuccessor" {
        It "the mandatory seam (AC-1): cancels the run, then immediately requests its own rerun - never a bare cancel" {
            $calls = [System.Collections.Generic.List[string]]::new()
            Mock Invoke-Gh {
                param([string[]]$GhArgs)
                $calls.Add($GhArgs -join ' ')
                return [pscustomobject]@{ ExitCode = 0; Output = ''; StdErr = '' }
            }

            $result = Invoke-GhRunCancelWithSuccessor -GhExe 'gh' -Repo 'owner/repo' -RunId 42

            $result.Cancelled | Should -Be $true
            $result.Rerun | Should -Be $true
            $calls[0] | Should -Be 'api -X POST repos/owner/repo/actions/runs/42/cancel'
            $calls[1] | Should -Be 'api -X POST repos/owner/repo/actions/runs/42/rerun'
        }

        It "throws, and never requests a rerun, when the cancel call itself fails" {
            Mock Invoke-Gh {
                param([string[]]$GhArgs)
                if (($GhArgs -join ' ') -match '/cancel$') { return [pscustomobject]@{ ExitCode = 1; Output = ''; StdErr = 'not found' } }
                throw "must not reach rerun after a failed cancel: $($GhArgs -join ' ')"
            }

            { Invoke-GhRunCancelWithSuccessor -GhExe 'gh' -Repo 'owner/repo' -RunId 42 } | Should -Throw
        }
    }

    Context "Format-CancelDigestLine" {
        It "names the PR and the context" {
            $line = Format-CancelDigestLine -PRNumber 940 -ContextName 'verify'

            $line | Should -Match 'PR#940'
            $line | Should -Match "'verify'"
            $line | Should -Match '#940'
        }
    }
}
