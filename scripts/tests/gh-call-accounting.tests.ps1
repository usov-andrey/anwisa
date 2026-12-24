# Pester tests for gh call accounting (scripts/lib/gh.ps1) and the batched open-PR read
# that answers the PR route's PR reads (scripts/lib/gh-pr-batch.ps1).
param([string]$OnlyCase = "")
if ($PSVersionTable.PSVersion.Major -lt 7) {
    $pwsh7 = Get-Command pwsh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $pwsh7) { Write-Host "::error::pwsh (PowerShell 7) was not found on PATH." -ForegroundColor Red; exit 1 }
    $relaunchArgs = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $PSCommandPath)
    if ($OnlyCase) { $relaunchArgs += @("-OnlyCase", $OnlyCase) }
    $proc = Start-Process -FilePath $pwsh7.Source -ArgumentList $relaunchArgs -NoNewWindow -PassThru -Wait
    exit $proc.ExitCode
}

if (-not $env:ANWISA_PESTER_SELFRUN) {
    . (Join-Path $PSScriptRoot "helpers\invoke-pester-selfrun.ps1")
    Invoke-PesterSelfRunOrExit -ScriptPath $PSCommandPath -OnlyCase $OnlyCase
}

Describe "gh call accounting and the batched PR read" {
    BeforeAll {
        $script:HarnessRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
        . (Join-Path $script:HarnessRoot 'scripts\lib\gh.ps1')
        . (Join-Path $script:HarnessRoot 'scripts\lib\gh-pr-batch.ps1')
        $script:SavedEnv = @{}
        foreach ($n in 'ANWISA_GH_CALL_LOG', 'ANWISA_GH_PREFETCH', 'ANWISA_GH_STEP', 'ANWISA_GH_AGENT') { $script:SavedEnv[$n] = [Environment]::GetEnvironmentVariable($n) }
    }
    AfterEach {
        foreach ($n in $script:SavedEnv.Keys) { [Environment]::SetEnvironmentVariable($n, $script:SavedEnv[$n]) }
    }

    Context "call counter" {
        It "classifies each call by what GitHub counts it against" {
            Get-GhCallKind -GhArgs @('api', 'graphql', '-f', 'query=x') | Should -Be 'graphql'
            Get-GhCallKind -GhArgs @('api', 'repos/o/r/pulls/1/reviews', '--paginate') | Should -Be 'rest'
            Get-GhCallKind -GhArgs @('api', '-X', 'PATCH', 'repos/o/r/issues/1') | Should -Be 'rest'
            Get-GhCallKind -GhArgs @('api', 'rate_limit') | Should -Be 'meta'
            Get-GhCallKind -GhArgs @('pr', 'view', '1', '--json', 'headRefOid') | Should -Be 'graphql'
            Get-GhCallKind -GhArgs @('issue', 'list', '--repo', 'o/r') | Should -Be 'graphql'
            Get-GhCallKind -GhArgs @('run', 'list') | Should -Be 'rest'
            Get-GhCallKind -GhArgs @('label', 'create', 'x') | Should -Be 'rest'
            Get-GhCallKind -GhArgs @('label', 'list') | Should -Be 'graphql'
            Get-GhCallKind -GhArgs @('auth', 'status') | Should -Be 'meta'
        }

        It "logs every call with kind, step and agent, and never logs a query body" {
            $log = Join-Path $TestDrive 'calls1.jsonl'
            $env:ANWISA_GH_CALL_LOG = $log; $env:ANWISA_GH_STEP = 'prs:o/r'; $env:ANWISA_GH_AGENT = 'loop-test'; $env:ANWISA_GH_PREFETCH = $null
            Mock Invoke-GhLive { [pscustomobject]@{ ExitCode = 0; Output = '{}'; StdErr = '' } }
            $null = Invoke-Gh -GhExe 'gh' -GhArgs @('api', 'graphql', '-f', 'query=SECRET-QUERY-TEXT')
            $null = Invoke-Gh -GhExe 'gh' -GhArgs @('api', 'repos/o/r/pulls/12/reviews', '--paginate')
            $calls = @(Read-GhCallLog -Path $log)
            $calls.Count | Should -Be 2
            $calls[0].kind | Should -Be 'graphql'; $calls[0].step | Should -Be 'prs:o/r'; $calls[0].agent | Should -Be 'loop-test'
            $calls[1].kind | Should -Be 'rest'; $calls[1].cmd | Should -Be 'api repos/o/r/pulls/N/reviews'
            (Get-Content -LiteralPath $log -Raw) | Should -Not -Match 'SECRET-QUERY-TEXT'
            $calls | ForEach-Object { $_.limited | Should -BeFalse }
        }

        It "marks a refusal on the secondary / GraphQL limit as limited, with Retry-After when given" {
            $log = Join-Path $TestDrive 'calls2.jsonl'
            $env:ANWISA_GH_CALL_LOG = $log; $env:ANWISA_GH_PREFETCH = $null
            Mock Invoke-GhLive { [pscustomobject]@{ ExitCode = 1; Output = ''; StdErr = "HTTP 403: You have exceeded a secondary rate limit.`nRetry-After: 60" } }
            $null = Invoke-Gh -GhExe 'gh' -GhArgs @('pr', 'view', '1')
            Mock Invoke-GhLive { [pscustomobject]@{ ExitCode = 1; Output = ''; StdErr = 'GraphQL: API rate limit already exceeded for user ID 1. (RATE_LIMIT)' } }
            $null = Invoke-Gh -GhExe 'gh' -GhArgs @('pr', 'list')
            Mock Invoke-GhLive { [pscustomobject]@{ ExitCode = 1; Output = ''; StdErr = 'GraphQL: Could not resolve to a PullRequest (NOT_FOUND)' } }
            $null = Invoke-Gh -GhExe 'gh' -GhArgs @('pr', 'view', '2')
            $calls = @(Read-GhCallLog -Path $log)
            $calls[0].limited | Should -BeTrue; $calls[0].retryAfter | Should -Be 60
            $calls[1].limited | Should -BeTrue; $calls[1].retryAfter | Should -BeNullOrEmpty
            $calls[2].limited | Should -BeFalse
        }

        It "sums the call log by kind and counts the limited calls" {
            $calls = @(
                [pscustomobject]@{ kind = 'graphql'; step = 'prs:o/r'; limited = $false },
                [pscustomobject]@{ kind = 'graphql'; step = 'next-tasks:o/r'; limited = $false },
                [pscustomobject]@{ kind = 'rest'; step = 'prs:o/r'; limited = $false },
                [pscustomobject]@{ kind = 'cache'; step = 'prs:o/r'; limited = $false },
                [pscustomobject]@{ kind = 'graphql'; step = 'prs:o/r'; limited = $true })
            $s = Get-GhCallLogSummary -Calls $calls
            $s.graphql | Should -Be 3; $s.rest | Should -Be 1; $s.cache | Should -Be 1; $s.limited | Should -Be 1
        }

        It "answers a read from the prefetch file without calling GitHub, and logs it as cache" {
            $log = Join-Path $TestDrive 'calls3.jsonl'
            $pf = Join-Path $TestDrive 'prefetch3.json'
            $key = Get-GhPrefetchKey -GhArgs @('pr', 'view', '7', '--repo', 'o/r', '--json', 'headRefOid')
            (@{ $key = '{"headRefOid":"abc"}' } | ConvertTo-Json -Compress) | Set-Content -LiteralPath $pf -Encoding UTF8
            $env:ANWISA_GH_CALL_LOG = $log; $env:ANWISA_GH_PREFETCH = $pf
            Mock Invoke-GhLive { throw 'no live call expected' }
            $r = Invoke-Gh -GhExe 'gh' -GhArgs @('pr', 'view', '7', '--repo', 'o/r', '--json', 'headRefOid')
            $r.ExitCode | Should -Be 0
            ($r.Output | ConvertFrom-Json).headRefOid | Should -Be 'abc'
            @(Read-GhCallLog -Path $log)[0].kind | Should -Be 'cache'
            Should -Invoke Invoke-GhLive -Times 0 -Exactly
            # a read that is not in the file still goes to GitHub
            Mock Invoke-GhLive { [pscustomobject]@{ ExitCode = 0; Output = '{"headRefOid":"live"}'; StdErr = '' } }
            (Invoke-Gh -GhExe 'gh' -GhArgs @('pr', 'view', '8', '--repo', 'o/r', '--json', 'headRefOid')).Output | Should -Be '{"headRefOid":"live"}'
        }
    }

    Context "batched open-PR read = the fields the PR route read one by one (AC-3)" {
        BeforeAll {
            # One PR node as the batched GraphQL query returns it (ConvertFrom-Json turns ISO
            # strings into [datetime], as it does on the live response).
            $script:Node = @'
{"number":1469,"headRefOid":"6a1f","headRefName":"chore/issue-1461","createdAt":"2026-09-30T07:00:00Z","updatedAt":"2026-09-30T08:26:11Z","lastEditedAt":null,"isDraft":false,"mergeStateStatus":"BLOCKED","body":"Closes #1461",
 "labels":{"nodes":[{"id":"L1","name":"type:process","description":"d","color":"ededed"}]},
 "autoMergeRequest":null,
 "closingIssuesReferences":{"nodes":[{"id":"I1","number":1461,"url":"https://github.com/o/r/issues/1461","repository":{"id":"R1","name":"r","owner":{"id":"U1","login":"o"}}}]},
 "reviews":{"totalCount":3,"nodes":[{"databaseId":1,"state":"CHANGES_REQUESTED","submittedAt":"2026-09-30T07:30:00Z","author":{"login":"x"}},{"databaseId":2,"state":"CHANGES_REQUESTED","submittedAt":"2026-09-30T07:40:00Z","author":{"login":"x"}},{"databaseId":3,"state":"APPROVED","submittedAt":"2026-09-30T08:00:00Z","author":{"login":"x"}}]},
 "commits":{"nodes":[{"commit":{"oid":"6a1f","statusCheckRollup":{"contexts":{"totalCount":2,"nodes":[
   {"__typename":"CheckRun","name":"verify","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-09-30T08:26:20Z","completedAt":"2026-09-30T08:31:02Z","detailsUrl":"https://github.com/o/r/actions/runs/1/job/2","checkSuite":{"workflowRun":{"workflow":{"name":"verify"}}}},
   {"__typename":"CheckRun","name":"review-required","status":"IN_PROGRESS","conclusion":null,"startedAt":"2026-09-30T08:26:20Z","completedAt":null,"detailsUrl":"https://github.com/o/r/actions/runs/3/job/4","checkSuite":{"workflowRun":{"workflow":{"name":"review-required"}}}}]}}}}]}}
'@ | ConvertFrom-Json
            # What `gh pr view 1469 --json headRefOid,mergeStateStatus,statusCheckRollup,isDraft,updatedAt,body,closingIssuesReferences` printed for the same PR.
            $script:LiveView = @'
{"body":"Closes #1461","closingIssuesReferences":[{"id":"I1","number":1461,"repository":{"id":"R1","name":"r","owner":{"id":"U1","login":"o"}},"url":"https://github.com/o/r/issues/1461"}],"headRefOid":"6a1f","isDraft":false,"mergeStateStatus":"BLOCKED","statusCheckRollup":[
 {"__typename":"CheckRun","completedAt":"2026-09-30T08:31:02Z","conclusion":"SUCCESS","detailsUrl":"https://github.com/o/r/actions/runs/1/job/2","name":"verify","startedAt":"2026-09-30T08:26:20Z","status":"COMPLETED","workflowName":"verify"},
 {"__typename":"CheckRun","completedAt":"0001-01-01T00:00:00Z","conclusion":"","detailsUrl":"https://github.com/o/r/actions/runs/3/job/4","name":"review-required","startedAt":"2026-09-30T08:26:20Z","status":"IN_PROGRESS","workflowName":"review-required"}],
 "updatedAt":"2026-09-30T08:26:11Z"}
'@
        }

        It "the list item carries the fields of the old gh pr list call, plus the rework round count" {
            $i = ConvertTo-GhPrListItem -Node $script:Node
            $i.number | Should -Be 1469
            $i.headRefOid | Should -Be '6a1f'
            $i.headRefName | Should -Be 'chore/issue-1461'
            @($i.labels.name) | Should -Be @('type:process')
            $i.isDraft | Should -BeFalse
            $i.autoMergeRequest | Should -BeNullOrEmpty
            $i.closingIssuesReferences[0].number | Should -Be 1461
            $i.changesRequested | Should -Be 2
        }

        It "the prefetched pr view is the JSON gh pr view printed (same fields, same values)" {
            $entries = Get-GhPrPrefetchEntries -Node $script:Node -Repo 'o/r'
            $cached = $entries[(Get-GhPrefetchKey -GhArgs (Get-PrNextActionViewArgs -PRNumber 1469 -Repo 'o/r'))] | ConvertFrom-Json -AsHashtable
            $live = $script:LiveView | ConvertFrom-Json -AsHashtable
            @($cached.Keys | Sort-Object) | Should -Be @($live.Keys | Sort-Object)
            foreach ($k in 'body', 'headRefOid', 'isDraft', 'mergeStateStatus', 'updatedAt') { "$($cached[$k])" | Should -Be "$($live[$k])" }
            $cached.closingIssuesReferences[0].number | Should -Be $live.closingIssuesReferences[0].number
            $cached.closingIssuesReferences[0].repository.owner.login | Should -Be $live.closingIssuesReferences[0].repository.owner.login
            $cached.statusCheckRollup.Count | Should -Be 2
            for ($n = 0; $n -lt 2; $n++) {
                @($cached.statusCheckRollup[$n].Keys | Sort-Object) | Should -Be @($live.statusCheckRollup[$n].Keys | Sort-Object)
                foreach ($k in $live.statusCheckRollup[$n].Keys) { "$($cached.statusCheckRollup[$n][$k])" | Should -Be "$($live.statusCheckRollup[$n][$k])" }
            }
            $edited = $entries[(Get-GhPrefetchKey -GhArgs (Get-PrBodyLastEditedAtArgs -PRNumber 1469 -Repo 'o/r'))] | ConvertFrom-Json
            $edited.data.repository.pullRequest.lastEditedAt | Should -BeNullOrEmpty
        }

        It "a cut list (checks past 100, reviews past 100) is never answered from the batch" {
            $cut = $script:Node | ConvertTo-Json -Depth 20 | ConvertFrom-Json
            $cut.commits.nodes[0].commit.statusCheckRollup.contexts.totalCount = 150
            $cut.reviews.totalCount = 150
            $entries = Get-GhPrPrefetchEntries -Node $cut -Repo 'o/r'
            $entries.Contains((Get-GhPrefetchKey -GhArgs (Get-PrNextActionViewArgs -PRNumber 1469 -Repo 'o/r'))) | Should -BeFalse
            $i = ConvertTo-GhPrListItem -Node $cut
            $i.changesRequested | Should -BeNullOrEmpty
        }
    }
}
