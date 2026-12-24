# Pester regression for scripts/merged-pr-issue-close.ps1 and its Get-MergedPrResolutionCandidates
# (a merged PR always resolves its task).
# Self-bootstrapping like scripts/tests/linked-issue-check.tests.ps1.
if (-not $env:ANWISA_PESTER_SELFRUN) {
    . (Join-Path $PSScriptRoot "helpers\invoke-pester-selfrun.ps1")
    Invoke-PesterSelfRunOrExit -ScriptPath $PSCommandPath
}

Describe "merged-pr-issue-close" {

    BeforeAll {
        . (Join-Path (Split-Path -Parent $PSScriptRoot) "merged-pr-issue-close.ps1") -Repo "example/repo"

        function script:New-Pr([int]$Number, [string]$Body) {
            return [pscustomobject]@{ number = $Number; body = $Body; mergedAt = "2026-10-05T10:00:00Z" }
        }
        function script:New-Issue([int]$Number, [string[]]$Labels = @()) {
            return [pscustomobject]@{ number = $Number; labels = @($Labels | ForEach-Object { [pscustomobject]@{ name = $_ } }) }
        }
    }

    Context "Get-MergedPrResolutionCandidates" {
        It "finds an OPEN task named by a merged 'part of' / 'progress on' PR" {
            $c = @(Get-MergedPrResolutionCandidates -MergedPrs @((New-Pr 10 "part of #5"), (New-Pr 11 "progress on #6")) -OpenIssues @((New-Issue 5), (New-Issue 6)))
            @($c | ForEach-Object Issue) | Should -Be @(5, 6)
        }
        It "skips an umbrella, a held task, and a task that is not OPEN (not in the open list)" {
            $c = @(Get-MergedPrResolutionCandidates -MergedPrs @((New-Pr 10 "part of #5`npart of #6`npart of #7")) `
                    -OpenIssues @((New-Issue 5 @("umbrella")), (New-Issue 6 @("status:in-progress"))))
            $c.Count | Should -Be 0
        }
        It "does not read a closing keyword, a negated closing keyword, a code span or a cross-repo reference" {
            $body = "Closes #5`nDoes not close #6`n``part of #7```npart of other/repo#8"
            $c = @(Get-MergedPrResolutionCandidates -MergedPrs @((New-Pr 10 $body)) -OpenIssues @((New-Issue 5), (New-Issue 6), (New-Issue 7), (New-Issue 8)))
            $c.Count | Should -Be 0
        }
        It "names the newest merged PR when several name the same task" {
            $old = New-Pr 10 "part of #5"; $old.mergedAt = "2026-10-01T00:00:00Z"
            $c = @(Get-MergedPrResolutionCandidates -MergedPrs @($old, (New-Pr 11 "part of #5")) -OpenIssues @((New-Issue 5)))
            $c.Count | Should -Be 1
            $c[0].Pr | Should -Be 11
        }
        It "skips a task that an OPEN PR names with 'part of', 'progress on' or a closing keyword" {
            $open = @([pscustomobject]@{ number = 20; body = "part of #5" }, [pscustomobject]@{ number = 21; body = "progress on #6" }, [pscustomobject]@{ number = 22; body = "Closes #7" })
            $c = @(Get-MergedPrResolutionCandidates -MergedPrs @((New-Pr 10 "part of #5`npart of #6`npart of #7`npart of #8")) `
                    -OpenIssues @((New-Issue 5), (New-Issue 6), (New-Issue 7), (New-Issue 8)) -OpenPrs $open)
            @($c | ForEach-Object Issue) | Should -Be @(8)
        }
        It "ignores a code-span or citation-only mention in an OPEN PR" {
            $open = @([pscustomobject]@{ number = 20; body = "``part of #5`` and see #5, refs #5" })
            $c = @(Get-MergedPrResolutionCandidates -MergedPrs @((New-Pr 10 "part of #5")) -OpenIssues @((New-Issue 5)) -OpenPrs $open)
            $c.Count | Should -Be 1
        }
        It "ignores an unmerged PR" {
            $p = New-Pr 10 "part of #5"; $p.mergedAt = $null
            @(Get-MergedPrResolutionCandidates -MergedPrs @($p) -OpenIssues @((New-Issue 5))).Count | Should -Be 0
        }
    }

    Context "Invoke-MergedPrIssueCloseMain" {
        BeforeEach {
            $script:Calls = New-Object System.Collections.Generic.List[string]
            $script:Comments = @()
            $script:Reopens = @()
            $script:OpenPrs = @()
            $script:CommentBody = ''
            Mock Invoke-Gh {
                param($GhExe, [string[]]$GhArgs)
                $script:Calls.Add(($GhArgs -join ' '))
                if ($GhArgs[0] -eq 'issue' -and $GhArgs[1] -eq 'comment') { $script:CommentBody = [System.IO.File]::ReadAllText($GhArgs[$GhArgs.IndexOf('--body-file') + 1]) }
                $out = ''
                if ($GhArgs[0] -eq 'pr' -and $GhArgs[1] -eq 'list' -and $GhArgs -contains 'open') { $out = (@($script:OpenPrs) | ConvertTo-Json -AsArray -Compress) }
                elseif ($GhArgs[0] -eq 'pr' -and $GhArgs[1] -eq 'list') { $out = (@((New-Pr 10 "part of #5")) | ConvertTo-Json -AsArray -Compress) }
                elseif ($GhArgs[0] -eq 'issue' -and $GhArgs[1] -eq 'list') { $out = (@((New-Issue 5)) | ConvertTo-Json -AsArray -Depth 5 -Compress) }
                elseif ($GhArgs[0] -eq 'api') {
                    $events = @(@($script:Comments | ForEach-Object { [pscustomobject]@{ event = 'commented'; body = $_.body } }) + @($script:Reopens | ForEach-Object { [pscustomobject]@{ event = 'reopened'; created_at = $_ } }))
                    # --slurp: an array of pages
                    $out = (@(, $events) | ConvertTo-Json -AsArray -Depth 6 -Compress)
                }
                return [pscustomobject]@{ ExitCode = 0; Output = $out; StdErr = '' }
            }
            Mock Resolve-GhExe { return 'gh' }
        }

        It "comments naming the PR and closes the task" {
            Invoke-MergedPrIssueCloseMain -Repo "example/repo" 6>&1 | Out-Null
            @($script:Calls | Where-Object { $_ -like 'issue comment 5*' }).Count | Should -Be 1
            @($script:Calls | Where-Object { $_ -like 'issue close 5*' }).Count | Should -Be 1
            # The closing comment is English and keeps the dedupe marker.
            $script:CommentBody | Should -Match '^Closed mechanically: PR #10 merged \(2026-10-05 10:00 UTC\) with `part of #5`'
            $script:CommentBody | Should -Not -Match '[\u0400-\u04FF]'
            $script:CommentBody | Should -Match '<!-- merged-pr-close:#10 -->'
        }
        It "leaves a task open while another OPEN PR is 'part of' it (one PR merged, a sibling PR still open)" {
            $script:OpenPrs = @([pscustomobject]@{ number = 11; body = "part of #5" })
            Invoke-MergedPrIssueCloseMain -Repo "example/repo" 6>&1 | Out-Null
            @($script:Calls | Where-Object { $_ -like 'issue comment*' -or $_ -like 'issue close*' }).Count | Should -Be 0
        }
        It "still closes when the only open PR names another task" {
            $script:OpenPrs = @([pscustomobject]@{ number = 11; body = "part of #6" })
            Invoke-MergedPrIssueCloseMain -Repo "example/repo" 6>&1 | Out-Null
            @($script:Calls | Where-Object { $_ -like 'issue close 5*' }).Count | Should -Be 1
        }
        It "writes nothing on -DryRun" {
            Invoke-MergedPrIssueCloseMain -Repo "example/repo" -DryRun 6>&1 | Out-Null
            @($script:Calls | Where-Object { $_ -like 'issue comment*' -or $_ -like 'issue close*' }).Count | Should -Be 0
        }
        It "leaves a task open that was already closed once for the same PR (deliberate reopen)" {
            $script:Comments = @([pscustomobject]@{ body = "x <!-- merged-pr-close:#10 -->" })
            Invoke-MergedPrIssueCloseMain -Repo "example/repo" 6>&1 | Out-Null
            @($script:Calls | Where-Object { $_ -like 'issue close*' }).Count | Should -Be 0
        }
        It "reads reopen events and the marker from one timeline call, no issue view" {
            Invoke-MergedPrIssueCloseMain -Repo "example/repo" 6>&1 | Out-Null
            @($script:Calls | Where-Object { $_ -like 'api repos/example/repo/issues/5/timeline*' }).Count | Should -Be 1
            @($script:Calls | Where-Object { $_ -like 'issue view*' }).Count | Should -Be 0
        }
        It "leaves a task open that was reopened after the PR merged (a real case: PR merged 2026-10-04 14:38Z, task reopened 2026-10-12 04:18Z)" {
            $script:Reopens = @("2026-10-12T04:18:00Z")
            $out = Invoke-MergedPrIssueCloseMain -Repo "example/repo" 6>&1 | Out-String
            @($script:Calls | Where-Object { $_ -like 'issue comment*' -or $_ -like 'issue close*' }).Count | Should -Be 0
            $out | Should -Match 'skip #5: reopened after PR #10 merged'
        }
        It "closes a task that was reopened only before the PR merged" {
            $script:Reopens = @("2026-10-01T00:00:00Z")
            Invoke-MergedPrIssueCloseMain -Repo "example/repo" 6>&1 | Out-Null
            @($script:Calls | Where-Object { $_ -like 'issue close 5*' }).Count | Should -Be 1
        }
    }
}
