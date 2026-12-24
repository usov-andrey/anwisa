# Pester regression for scripts/issue-precheck.ps1 (candidate 1): the
# one-call replacement for worker.md step 1's raw `gh issue view` + covering-PR guess.
#
# Same in-process `Mock Invoke-Gh` shape as scripts/tests/closed-linked-issue-check.tests.ps1 - (Historical: tag anwisa-2.x-final.)
# no fake-gh PATH shim, no child process per case.
if (-not $env:ANWISA_PESTER_SELFRUN) {
    . (Join-Path $PSScriptRoot "helpers\invoke-pester-selfrun.ps1")
    Invoke-PesterSelfRunOrExit -ScriptPath $PSCommandPath
}

Describe "issue-precheck.ps1" {

    BeforeAll {
        $script:CheckScript = Join-Path (Split-Path -Parent $PSScriptRoot) "issue-precheck.ps1"

        # Dot-sourced, not invoked: the bottom-of-file guard (`$MyInvocation.InvocationName
        # -ne '.'`) only runs the CLI entry point when this file is invoked as a program.
        # `-IssueNumber 0` only satisfies the script's own top-level [Parameter(Mandatory)]
        # bind for THIS dot-source statement (PowerShell binds a script's param() block on
        # every dot-source, whether or not the guarded body below ends up running) - same
        # shape as closed-linked-issue-check.tests.ps1's own `-PRNumber 0` dot-source of (Historical: tag anwisa-2.x-final.)
        # linked-issue-check.ps1.
        . $script:CheckScript -IssueNumber 0
    }

    BeforeEach {
        $script:IssueJson = $null
        $script:SearchJson = $null
        $script:SearchExitCode = 0
        $script:SearchStdErr = ''

        Mock Invoke-Gh {
            param([string[]]$GhArgs)
            if ($GhArgs[0] -eq 'issue' -and $GhArgs[1] -eq 'view') {
                return [pscustomobject]@{ ExitCode = 0; Output = $script:IssueJson; StdErr = '' }
            }
            if ($GhArgs[0] -eq 'search' -and $GhArgs[1] -eq 'prs') {
                return [pscustomobject]@{ ExitCode = $script:SearchExitCode; Output = $script:SearchJson; StdErr = $script:SearchStdErr }
            }
            throw "unexpected gh invocation in this test: $($GhArgs -join ' ')"
        }
    }

    It "open issue, no covering PR -> one line, coveringPR=none" {
        $script:IssueJson = ([pscustomobject]@{
                state       = "OPEN"
                stateReason = $null
                labels      = @([pscustomobject]@{ name = "area:tooling" }, [pscustomobject]@{ name = "status:next" })
            } | ConvertTo-Json -Depth 10 -Compress)
        $script:SearchJson = "[]"

        $line = Invoke-IssuePrecheckMain -IssueNumber 983 -Repo "example/repo"

        $line | Should -Be "ISSUE #983 state=OPEN stateReason=- labels=area:tooling,status:next coveringPR=none"
    }

    It "open issue with one covering PR -> coveringPR names it, upper-cased state" {
        # Real `gh search prs --json state` returns LOWERCASE ("open"/"closed"/"merged") -
        # calibrated to that real shape, not the uppercase this script's own contract line
        # documents, so the ToUpperInvariant() conversion in issue-precheck.ps1 is exercised,
        # not bypassed (review finding: the previous fixture mocked uppercase,
        # matching neither real gh nor a converted value, and would not have noticed either
        # one regressing).
        $script:IssueJson = ([pscustomobject]@{ state = "OPEN"; stateReason = $null; labels = @() } | ConvertTo-Json -Compress)
        $script:SearchJson = (@([pscustomobject]@{ number = 990; state = "open" }) | ConvertTo-Json -Depth 10 -Compress)

        $line = Invoke-IssuePrecheckMain -IssueNumber 983 -Repo "example/repo"

        $line | Should -Match "coveringPR=#990 state=OPEN"
    }

    It "covering-PR search returns >= the --limit -> truncation marker, not a silent complete list" {
        $script:IssueJson = ([pscustomobject]@{ state = "OPEN"; stateReason = $null; labels = @() } | ConvertTo-Json -Compress)
        $script:SearchJson = (@(1..10 | ForEach-Object { [pscustomobject]@{ number = 980 + $_; state = "open" } }) | ConvertTo-Json -Depth 10 -Compress)

        $line = Invoke-IssuePrecheckMain -IssueNumber 983 -Repo "example/repo"

        $line | Should -Match "list may be truncated"
    }

    It "closed issue -> state=CLOSED and its stateReason are both in the line" {
        $script:IssueJson = ([pscustomobject]@{ state = "CLOSED"; stateReason = "COMPLETED"; labels = @() } | ConvertTo-Json -Compress)
        $script:SearchJson = "[]"

        $line = Invoke-IssuePrecheckMain -IssueNumber 42 -Repo "example/repo"

        $line | Should -Match "state=CLOSED"
        $line | Should -Match "stateReason=COMPLETED"
    }

    It "gh search prs fails -> coveringPR=unavailable(...), never a silent 'none' (no false negatives)" {
        $script:IssueJson = ([pscustomobject]@{ state = "OPEN"; stateReason = $null; labels = @() } | ConvertTo-Json -Compress)
        $script:SearchExitCode = 1
        $script:SearchStdErr = "rate limited"

        $line = Invoke-IssuePrecheckMain -IssueNumber 983 -Repo "example/repo"

        $line | Should -Match "coveringPR=unavailable \(rate limited\)"
    }

    It "gh issue view fails -> throws, never prints a partial line" {
        Mock Invoke-Gh {
            param([string[]]$GhArgs)
            if ($GhArgs[0] -eq 'issue' -and $GhArgs[1] -eq 'view') {
                return [pscustomobject]@{ ExitCode = 1; Output = ''; StdErr = 'not found' }
            }
            throw "unexpected gh invocation in this test: $($GhArgs -join ' ')"
        }

        { Invoke-IssuePrecheckMain -IssueNumber 999999 -Repo "example/repo" } | Should -Throw
    }

    Context "Invoke-IssuePrecheckBatch (AC-3 candidate 1, broader consolidation)" {

        It "several issue numbers -> one line per issue, in the order given" {
            Mock Invoke-Gh {
                param([string[]]$GhArgs)
                if ($GhArgs[0] -eq 'issue' -and $GhArgs[1] -eq 'view') {
                    $n = $GhArgs[2]
                    return [pscustomobject]@{
                        ExitCode = 0
                        Output   = ([pscustomobject]@{ state = "OPEN"; stateReason = $null; labels = @([pscustomobject]@{ name = "issue-$n" }) } | ConvertTo-Json -Compress)
                        StdErr   = ''
                    }
                }
                if ($GhArgs[0] -eq 'search' -and $GhArgs[1] -eq 'prs') {
                    return [pscustomobject]@{ ExitCode = 0; Output = "[]"; StdErr = '' }
                }
                throw "unexpected gh invocation in this test: $($GhArgs -join ' ')"
            }

            $lines = Invoke-IssuePrecheckBatch -IssueNumbers @(1110, 1072, 1068) -Repo "example/repo"

            $lines.Count | Should -Be 3
            $lines[0] | Should -Match "^ISSUE #1110 .*labels=issue-1110"
            $lines[1] | Should -Match "^ISSUE #1072 .*labels=issue-1072"
            $lines[2] | Should -Match "^ISSUE #1068 .*labels=issue-1068"
        }

        It "one issue's gh call fails -> that line reports the error, the rest of the batch still returns" {
            Mock Invoke-Gh {
                param([string[]]$GhArgs)
                if ($GhArgs[0] -eq 'issue' -and $GhArgs[1] -eq 'view') {
                    if ($GhArgs[2] -eq '999999') {
                        return [pscustomobject]@{ ExitCode = 1; Output = ''; StdErr = 'not found' }
                    }
                    return [pscustomobject]@{
                        ExitCode = 0
                        Output   = ([pscustomobject]@{ state = "OPEN"; stateReason = $null; labels = @() } | ConvertTo-Json -Compress)
                        StdErr   = ''
                    }
                }
                if ($GhArgs[0] -eq 'search' -and $GhArgs[1] -eq 'prs') {
                    return [pscustomobject]@{ ExitCode = 0; Output = "[]"; StdErr = '' }
                }
                throw "unexpected gh invocation in this test: $($GhArgs -join ' ')"
            }

            $lines = Invoke-IssuePrecheckBatch -IssueNumbers @(983, 999999) -Repo "example/repo"

            $lines.Count | Should -Be 2
            $lines[0] | Should -Match "^ISSUE #983 state=OPEN"
            $lines[1] | Should -Match "^ISSUE #999999 ERROR="
        }
    }

    Context "ConvertTo-IssueNumberList (head 3ad620ae: -File CLI trap)" {

        It "single comma-joined string, the exact shape 'pwsh -File' hands this script -> two separate numbers, in order" {
            # This is the actual failure the reviewer reproduced: `pwsh -NoProfile -File
            # issue-precheck.ps1 -IssueNumbers 983,1119` binds to ONE string element "983,1119"
            # here, not two array elements - unlike calling this function in-process with
            # @("983", "1119"). Both call shapes must parse to the same two numbers.
            (ConvertTo-IssueNumberList -Raw @("983,1119")) | Should -Be @(983, 1119)
        }

        It "already-separate array elements (in-process call shape) -> same result" {
            (ConvertTo-IssueNumberList -Raw @("983", "1119")) | Should -Be @(983, 1119)
        }

        It "whitespace around a piece is trimmed" {
            (ConvertTo-IssueNumberList -Raw @(" 9 , 83 ")) | Should -Be @(9, 83)
        }

        It "a non-integer piece throws, never silently drops or mis-parses it" {
            { ConvertTo-IssueNumberList -Raw @("983,abc") } | Should -Throw
        }

        It "empty after parsing (e.g. only commas) throws rather than returning nothing" {
            { ConvertTo-IssueNumberList -Raw @(",,") } | Should -Throw
        }
    }

    Context "batch entry point exit code (head 3ad620ae: exit 0 even when every issue failed)" {

        It "gh missing -> every issue's line is ERROR=..., process exits 2, matching the single-issue form's contract" {
            $missingGh = Join-Path ([System.IO.Path]::GetTempPath()) "issue-precheck-missing-gh-$([guid]::NewGuid()).exe"

            & $script:CheckScript -IssueNumbers "983" -Repo "example/repo" -GhPath $missingGh
            $LASTEXITCODE | Should -Be 2
        }
    }
}
