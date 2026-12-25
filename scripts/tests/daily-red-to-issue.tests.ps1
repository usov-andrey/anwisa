# Regression for scripts/daily-red-to-issue.ps1.
#
# Pester + Mock over Invoke-Gh, same seam as defect-from-red-daily-check.tests.ps1. (Historical: tag anwisa-2.x-final.)

if ($PSVersionTable.PSVersion.Major -lt 7) {
    $pwsh7 = Get-Command pwsh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $pwsh7) {
        Write-Host "::error::pwsh (PowerShell 7) was not found on PATH - this suite covers a #Requires -Version 7 script"
        exit 1
    }
    $proc = Start-Process -FilePath $pwsh7.Source -ArgumentList @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $PSCommandPath) -NoNewWindow -PassThru -Wait
    exit $proc.ExitCode
}

if (-not $env:ANWISA_PESTER_SELFRUN) {
    . (Join-Path $PSScriptRoot "helpers\invoke-pester-selfrun.ps1")
    Invoke-PesterSelfRunOrExit -ScriptPath $PSCommandPath
}

Describe "scripts/daily-red-to-issue.ps1" {
    BeforeAll {
        . (Join-Path (Split-Path -Parent $PSScriptRoot) "daily-red-to-issue.ps1")
        $script:T0 = [datetime]::new(2026, 9, 30, 2, 0, 0, [System.DateTimeKind]::Utc)
        $script:RunUrl = "https://github.com/example/repo/actions/runs/1"
        $script:S = Get-Content -LiteralPath (Join-Path (Split-Path -Parent $PSScriptRoot) "data/daily-red-strings.json") -Raw -Encoding UTF8 | ConvertFrom-Json
        $script:InfraHdr = $script:S.markerInfraTier + ":"
        $script:GateHdr = $script:S.markerGates + ":"

        function New-LogFile([string[]]$Lines) {
            $p = Join-Path ([System.IO.Path]::GetTempPath()) ("daily-red-" + [guid]::NewGuid().ToString("N") + ".log")
            [System.IO.File]::WriteAllLines($p, $Lines, (New-Object System.Text.UTF8Encoding $false))
            return $p
        }
    }

    BeforeEach {
        Mock Resolve-GhExe { "gh" }
        Mock Resolve-Repo { "example/repo" }
        $script:OpenIssues = @()
        $script:Created = [System.Collections.Generic.List[object]]::new()
        $script:Commented = [System.Collections.Generic.List[object]]::new()
        $script:Edited = [System.Collections.Generic.List[object]]::new()
        $script:CreateExit = 0
        $script:ViewExit = 0
        $script:EditExit = 0
        $script:AuditExists = $true
        Mock Invoke-Gh {
            param([string[]]$GhArgs)
            if ($GhArgs[0] -eq 'issue' -and $GhArgs[1] -eq 'list') {
                return [pscustomobject]@{ ExitCode = 0; Output = (ConvertTo-Json -InputObject @($script:OpenIssues) -Depth 5); StdErr = '' }
            }
            if ($GhArgs[0] -eq 'issue' -and $GhArgs[1] -eq 'comment') {
                $script:Commented.Add([pscustomobject]@{ Number = $GhArgs[2]; Body = $GhArgs[6] })
                return [pscustomobject]@{ ExitCode = 0; Output = ''; StdErr = '' }
            }
            if ($GhArgs[0] -eq 'issue' -and $GhArgs[1] -eq 'edit') {
                $script:Edited.Add([pscustomobject]@{ Number = $GhArgs[2]; Args = $GhArgs })
                return [pscustomobject]@{ ExitCode = $script:EditExit; Output = ''; StdErr = 'edit failed' }
            }
            if ($GhArgs[0] -eq 'issue' -and $GhArgs[1] -eq 'view') {
                $issue = $script:OpenIssues | Where-Object { "$($_.number)" -eq $GhArgs[2] } | Select-Object -First 1
                return [pscustomobject]@{ ExitCode = $script:ViewExit; Output = (ConvertTo-Json -InputObject @{ labels = @($issue.labels) } -Depth 5); StdErr = 'view failed' }
            }
            if ($GhArgs[0] -eq 'issue' -and $GhArgs[1] -eq 'create') {
                $bf = $GhArgs.IndexOf('--body-file')
                $bodyText = if ($bf -ge 0) { [System.IO.File]::ReadAllText($GhArgs[$bf + 1]) } else { '' }
                $script:Created.Add([pscustomobject]@{ Args = $GhArgs; Body = $bodyText })
                return [pscustomobject]@{ ExitCode = $script:CreateExit; Output = 'https://github.com/example/repo/issues/9999'; StdErr = 'boom' }
            }
            if ($GhArgs[0] -eq 'api' -and $GhArgs[1] -like '*/commits/main') {
                return [pscustomobject]@{ ExitCode = 0; Output = "$script:MainSha`n"; StdErr = '' }
            }
            if ($GhArgs[0] -eq 'api' -and $GhArgs[1] -eq 'repos/example/repo/labels?per_page=100') {
                return [pscustomobject]@{ ExitCode = $script:LabelsExit; Output = ($script:RepoLabels -join "`n"); StdErr = 'labels failed' }
            }
            if ($GhArgs[1] -eq 'repos/example/repo/labels/found-by%3Aaudit' -and $script:AuditExists) {
                return [pscustomobject]@{ ExitCode = 0; Output = '{"name":"found-by:audit"}'; StdErr = '' }
            }
            return [pscustomobject]@{ ExitCode = 1; Output = ''; StdErr = "unexpected gh $($GhArgs -join ' ')" }
        }
        $script:MainSha = 'bbbb'
        $script:RepoLabels = @('anwisa:sortie', 'anwisa:sortie-review', 'main-red')
        $script:LabelsExit = 0
    }

    It "configures the consumer red-main steps with the anwisa Sortie queue; the supplier's verify-main files nothing" {
        $root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
        $steps = Get-Content -LiteralPath (Join-Path $root 'scripts/onboard/game-main-red.steps.yml') -Raw -Encoding UTF8
        $queueArgs = [regex]::Matches($steps, '(?m)-Kind main -QueueLabel (\S+)\s*$')
        $queueArgs.Count | Should -Be 1
        $queueArgs[0].Groups[1].Value | Should -Be 'anwisa:sortie'
        $workflow = Get-Content -LiteralPath (Join-Path $root '.github/workflows/verify-main.yml') -Raw -Encoding UTF8
        $workflow | Should -Not -Match '(?m)^\s*-QueueLabel\b'
        $workflow | Should -Not -Match 'daily-red-to-issue\.ps1'
    }

    It "refuses the supplier repository before any GitHub call, whatever the log holds" {
        $supplier = Get-AnwisaSupplierRepo
        Mock Resolve-Repo { $supplier }
        $log = New-LogFile @($script:InfraHdr, "  - a.tests.ps1", "end")
        { Invoke-DailyRedToIssueMain -LogPath $log -RunUrl $script:RunUrl -Repo $supplier -NowUtc $script:T0 } |
            Should -Throw "*daily-red-to-issue: refused*accepts no automatically filed issues*ADR-014*"
        Should -Invoke Invoke-Gh -Times 0 -Exactly
        $script:Created.Count | Should -Be 0
        $script:Commented.Count | Should -Be 0
    }

    # 3.1 rename release A: game workflows keep passing the legacy name.
    It "writes the queue label the repository has: <Case>" -TestCases @(
        @{ Case = 'legacy repository'; Present = @('anwisa:sortie'); Queue = 'anwisa:sortie'; Expected = 'anwisa:sortie' }
        @{ Case = 'renamed repository'; Present = @('anwisa:active'); Queue = 'anwisa:sortie'; Expected = 'anwisa:active' }
        @{ Case = 'both names'; Present = @('anwisa:sortie', 'anwisa:active'); Queue = 'anwisa:sortie'; Expected = 'anwisa:sortie' }
        @{ Case = 'neither name'; Present = @(); Queue = 'anwisa:sortie'; Expected = 'anwisa:sortie' }
        @{ Case = 'prepared new name, legacy repository'; Present = @('anwisa:sortie'); Queue = 'anwisa:active'; Expected = 'anwisa:sortie' }
    ) {
        param($Case, $Present, $Queue, $Expected)
        $script:RepoLabels = $Present
        $log = New-LogFile @($script:InfraHdr, "  - publish-scan.tests.ps1", "next")
        Invoke-DailyRedToIssueMain -LogPath $log -RunUrl $script:RunUrl -Repo 'example/repo' -Kind main -QueueLabel $Queue
        $a = $script:Created[0].Args
        @(for ($i = 0; $i -lt $a.Count; $i++) { if ($a[$i] -eq '--label') { $a[$i + 1] } }) |
            Should -Be @('type:defect', 'wave:0', 'main-red', $Expected, 'found-by:audit', 'status:next')
    }

    It "does not requeue a repeat that carries a renamed state label: <Name>" -TestCases @(
        @{ Name = 'anwisa:active' }, @{ Name = 'anwisa:review' }, @{ Name = 'anwisa:stuck' }
    ) {
        param($Name)
        $script:RepoLabels = @('anwisa:active', 'anwisa:review', 'anwisa:stuck')
        $script:OpenIssues = @([pscustomobject]@{ number = 77; title = "$($script:S.main.titlePrefix) 28.09: publish-scan.tests.ps1"; labels = @(@{ name = $Name }) })
        $log = New-LogFile @($script:InfraHdr, "  - publish-scan.tests.ps1", "next")
        Invoke-DailyRedToIssueMain -LogPath $log -RunUrl $script:RunUrl -Repo 'example/repo' -Kind main -QueueLabel 'anwisa:sortie'
        $a = $script:Edited[0].Args
        $a[$a.IndexOf('--add-label') + 1] | Should -Be 'main-red,wave:0'
    }

    It "fails loudly when the repository labels cannot be read" {
        $script:LabelsExit = 1
        $log = New-LogFile @($script:InfraHdr, "  - publish-scan.tests.ps1", "next")
        { Invoke-DailyRedToIssueMain -LogPath $log -RunUrl $script:RunUrl -Repo 'example/repo' -Kind main -QueueLabel 'anwisa:sortie' } | Should -Throw '*labels failed*'
        $script:Created.Count | Should -Be 0
    }

    It "files nothing for a red run whose head main has moved past" {
        $script:OpenIssues = @([pscustomobject]@{ number = 77; title = "$($script:S.main.titlePrefix) 28.09: publish-scan.tests.ps1" })
        $log = New-LogFile @($script:InfraHdr, "  - publish-scan.tests.ps1", "next")
        Invoke-DailyRedToIssueMain -LogPath $log -RunUrl $script:RunUrl -Repo "example/repo" -NowUtc $script:T0 -Kind main -HeadSha 'aaaa'
        $script:Created.Count | Should -Be 0
        $script:Commented.Count | Should -Be 0
    }

    It "still files a red daily even when its head is stale (daily is the only full run)" {
        $log = New-LogFile @($script:InfraHdr, "  - publish-scan.tests.ps1", "next")
        Invoke-DailyRedToIssueMain -LogPath $log -RunUrl $script:RunUrl -Repo "example/repo" -NowUtc $script:T0 -Kind daily -HeadSha 'aaaa'
        $script:Created.Count | Should -Be 1
        @($script:Created[0].Args -like 'found-by:*') | Should -Be @('found-by:audit')
    }

    It "fails before filing when the target lacks found-by:audit" {
        $script:AuditExists = $false
        $log = New-LogFile @($script:InfraHdr, "  - publish-scan.tests.ps1", "next")
        { Invoke-DailyRedToIssueMain -LogPath $log -RunUrl $script:RunUrl -Repo 'example/repo' } |
            Should -Throw "*Cannot apply label 'found-by:audit'*"
        $script:Created.Count | Should -Be 0
    }

    It "still files when the run head is the current main" {
        $log = New-LogFile @($script:InfraHdr, "  - publish-scan.tests.ps1", "next")
        Invoke-DailyRedToIssueMain -LogPath $log -RunUrl $script:RunUrl -Repo "example/repo" -NowUtc $script:T0 -Kind main -HeadSha 'bbbb'
        $script:Created.Count | Should -Be 1
    }

    It "files one main-red issue from a progress-only artifact" {
        $log = Join-Path $PSScriptRoot 'fixtures/main-fast-recheck/progress-only.txt'
        Invoke-DailyRedToIssueMain -LogPath $log -RunUrl 'https://github.com/example/repo/actions/runs/1001' -Repo 'example/repo' -NowUtc $script:T0 -Kind main -HeadSha 'bbbb' -QueueLabel 'anwisa:sortie'
        $script:Created.Count | Should -Be 1
        $args = $script:Created[0].Args
        $args[$args.IndexOf('--title') + 1] | Should -Match 'example-gate\.tests\.ps1$'
        ($args -join ' ') | Should -Match 'main-red'
        $script:Created[0].Body | Should -Match 'runs/1001'
    }

    It "extracts failed test files and gates, dropping the aggregate infra-tier line" {
        $lines = @(
            "2026-09-29T01:55:31.4Z $($script:InfraHdr)",
            "2026-09-29T01:55:31.5Z   - publish-scan.tests.ps1",
            "2026-09-29T01:55:31.5Z   - dispatcher-tick.tests.ps1",
            "2026-09-29T01:55:31.6Z $($script:GateHdr)",
            "2026-09-29T01:55:31.6Z   - $($script:S.aggregatePrefix) (scripts/tests)",
            "2026-09-29T01:55:31.6Z   - links (harness canon)"
        )
        $items = @(Get-DailyRedFailedItems -Lines $lines)
        $items | Should -Be @('publish-scan.tests.ps1', 'dispatcher-tick.tests.ps1', 'links (harness canon)')
    }

    It "files one defect per new failed test with the required labels and the run link" {
        $log = New-LogFile @($script:InfraHdr, "  - publish-scan.tests.ps1", "  - dispatcher-tick.tests.ps1", "next")
        Invoke-DailyRedToIssueMain -LogPath $log -RunUrl $script:RunUrl -Repo "example/repo" -NowUtc $script:T0
        $script:Created.Count | Should -Be 2
        $a = $script:Created[0].Args
        $a[$a.IndexOf('--title') + 1] | Should -Be "$($script:S.titlePrefix) 30.09: publish-scan.tests.ps1"
        # Born with no status:*, never status:next; urgent triage because main is red.
        ($a -join ' ') | Should -Match '--label type:defect --label wave:0'
        ($a -join ' ') | Should -Not -Match 'status:'
        $script:Commented.Count | Should -Be 0
    }

    It "files the red-main task with the main-fix mark and wave:0, the daily one without it" {
        $log = New-LogFile @($script:InfraHdr, "  - publish-scan.tests.ps1", "next")
        Invoke-DailyRedToIssueMain -LogPath $log -RunUrl $script:RunUrl -Repo "example/repo" -NowUtc $script:T0 -Kind main
        $a = $script:Created[0].Args
        ($a -join ' ') | Should -Match '--label main-red'
        ($a -join ' ') | Should -Match '--label wave:0'
        # The red-main task is born in the queue; the daily one stays with the PM.
        ($a -join ' ') | Should -Match '--label status:next'
        ($a -join ' ') | Should -Not -Match 'mac:'
        $script:Created.Clear()
        Invoke-DailyRedToIssueMain -LogPath $log -RunUrl $script:RunUrl -Repo "example/repo" -NowUtc $script:T0 -Kind daily
        ($script:Created[0].Args -join ' ') | Should -Not -Match 'main-red'
        ($script:Created[0].Args -join ' ') | Should -Not -Match 'status:'
    }

    It "marks an already open issue of the same red item with main-red and wave:0 on the repeat path" {
        $script:OpenIssues = @([pscustomobject]@{ number = 77; title = "$($script:S.main.titlePrefix) 28.09: publish-scan.tests.ps1" })
        $log = New-LogFile @($script:InfraHdr, "  - publish-scan.tests.ps1", "next")
        Invoke-DailyRedToIssueMain -LogPath $log -RunUrl $script:RunUrl -Repo "example/repo" -NowUtc $script:T0 -Kind main
        $script:Created.Count | Should -Be 0
        $script:Commented.Count | Should -Be 1
        $script:Edited.Count | Should -Be 1
        $script:Edited[0].Number | Should -Be '77'
        ($script:Edited[0].Args -join ' ') | Should -Match '--add-label main-red,wave:0'
    }

    # The intake label and generated priority must agree in the rendered workflow.
    It "files and marks the red-main task with a label the rendered workflow dispatches first" {
        $root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
        $python = Get-Command python3 -CommandType Application -ErrorAction Stop | Select-Object -First 1
        $example = Join-Path $root 'examples/consumer'
        $inputs = Get-Content -LiteralPath (Join-Path $example 'render-inputs.json') -Raw -Encoding UTF8 | ConvertFrom-Json -AsHashtable
        $inputs['repository_inputs'] = Join-Path $example 'repository-inputs'
        $receipt = Join-Path $TestDrive 'render-inputs.json'
        $inputs | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $receipt -Encoding utf8NoBOM
        $out = Join-Path $TestDrive 'render'
        $render = & $python.Source -B (Join-Path $root 'scripts/anwisa/mac/render.py') --inputs $receipt --output $out 2>&1 | Out-String
        $LASTEXITCODE | Should -Be 0 -Because $render
        $workflow = Get-Content -LiteralPath (Join-Path $out 'WORKFLOW.md') -Raw -Encoding UTF8
        $block = [regex]::Match($workflow, '(?m)^  priority_labels:\r?\n((?:    \S.*\r?\n)+)').Groups[1].Value
        $first = @([regex]::Matches($block, '(?m)^    "?([^"]+?)"?:\s*0\s*$') | ForEach-Object { $_.Groups[1].Value })
        $first.Count | Should -BeGreaterThan 0 -Because $block

        $log = New-LogFile @($script:InfraHdr, "  - publish-scan.tests.ps1", "next")
        Invoke-DailyRedToIssueMain -LogPath $log -RunUrl $script:RunUrl -Repo "example/repo" -NowUtc $script:T0 -Kind main -QueueLabel 'anwisa:sortie'
        $a = $script:Created[0].Args
        $filed = @(for ($i = 0; $i -lt $a.Count; $i++) { if ($a[$i] -eq '--label') { $a[$i + 1] } })
        @($filed | Where-Object { $first -contains $_ }) | Should -Not -BeNullOrEmpty -Because "filed $($filed -join ','); priority 0: $($first -join ',')"

        # The repeat path marks an older open issue of the same item with its own label list.
        $script:OpenIssues = @([pscustomobject]@{ number = 77; title = "$($script:S.main.titlePrefix) 28.09: publish-scan.tests.ps1" })
        Invoke-DailyRedToIssueMain -LogPath $log -RunUrl $script:RunUrl -Repo "example/repo" -NowUtc $script:T0 -Kind main -QueueLabel 'anwisa:sortie'
        $e = $script:Edited[0].Args
        $added = @($e[$e.IndexOf('--add-label') + 1] -split ',')
        @($added | Where-Object { $first -contains $_ }) | Should -Not -BeNullOrEmpty -Because "added $($added -join ','); priority 0: $($first -join ',')"

        # Only the red-main task jumps the queue: a red daily is filed without that label.
        $script:Created.Clear()
        $script:OpenIssues = @()
        Invoke-DailyRedToIssueMain -LogPath $log -RunUrl $script:RunUrl -Repo "example/repo" -NowUtc $script:T0 -Kind daily -QueueLabel 'anwisa:sortie'
        $d = $script:Created[0].Args
        @(for ($i = 0; $i -lt $d.Count; $i++) { if ($d[$i] -eq '--label' -and $first -contains $d[$i + 1]) { $d[$i + 1] } }) | Should -BeNullOrEmpty
    }

    It "opts red main into the queue at creation, while daily keeps its labels" {
        $log = New-LogFile @($script:InfraHdr, "  - publish-scan.tests.ps1", "next")
        Invoke-DailyRedToIssueMain -LogPath $log -RunUrl $script:RunUrl -Kind main -QueueLabel mac:sortie
        $a = $script:Created[0].Args
        $labels = @(for ($i = 0; $i -lt $a.Count; $i++) { if ($a[$i] -eq '--label') { $a[$i + 1] } })
        $labels | Should -Be @('type:defect', 'wave:0', 'main-red', 'mac:sortie', 'found-by:audit', 'status:next')
        $script:Created.Clear()
        Invoke-DailyRedToIssueMain -LogPath $log -RunUrl $script:RunUrl -Kind daily -QueueLabel mac:sortie
        ($script:Created[0].Args -join ' ') | Should -Not -Match 'mac:|main-red|status:'
    }

    It "preserves the exact legacy label set without QueueLabel" {
        $log = New-LogFile @($script:InfraHdr, "  - publish-scan.tests.ps1", "next")
        Invoke-DailyRedToIssueMain -LogPath $log -RunUrl $script:RunUrl -Kind main
        $a = $script:Created[0].Args
        @(for ($i = 0; $i -lt $a.Count; $i++) { if ($a[$i] -eq '--label') { $a[$i + 1] } }) |
            Should -Be @('type:defect', 'wave:0', 'main-red', 'found-by:audit', 'status:next')
    }

    It "queues a repeat only without labels in its prefix: <Case>" -TestCases @(
        @{ Case = 'empty'; Names = @(); Queue = 'mac:sortie'; Expected = 'main-red,wave:0,mac:sortie' }
        @{ Case = 'another prefix'; Names = @('custom:sortie', 'main-red'); Queue = 'mac:sortie'; Expected = 'main-red,wave:0,mac:sortie' }
        @{ Case = 'parked'; Names = @('mac:sortie-stuck'); Queue = 'mac:sortie'; Expected = 'main-red,wave:0' }
        @{ Case = 'review'; Names = @('mac:sortie-review'); Queue = 'mac:sortie'; Expected = 'main-red,wave:0' }
        @{ Case = 'stage review'; Names = @('mac:stage-review'); Queue = 'mac:sortie'; Expected = 'main-red,wave:0' }
        @{ Case = 'already queued'; Names = @('mac:sortie'); Queue = 'mac:sortie'; Expected = 'main-red,wave:0' }
        @{ Case = 'other state'; Names = @('mac:decide'); Queue = 'mac:sortie'; Expected = 'main-red,wave:0' }
        @{ Case = 'custom prefix'; Names = @('mac:sortie-review'); Queue = 'game:sortie'; Expected = 'main-red,wave:0,game:sortie' }
        @{ Case = 'literal prefix'; Names = @('q1:sortie-review'); Queue = 'q[1]:sortie'; Expected = 'main-red,wave:0,q[1]:sortie' }
    ) {
        param($Case, $Names, $Queue, $Expected)
        $script:OpenIssues = @([pscustomobject]@{ number = 77; title = "$($script:S.main.titlePrefix) 28.09: publish-scan.tests.ps1"; labels = @($Names | ForEach-Object { @{ name = $_ } }) })
        $log = New-LogFile @($script:InfraHdr, "  - publish-scan.tests.ps1", "next")
        Invoke-DailyRedToIssueMain -LogPath $log -RunUrl $script:RunUrl -Kind main -QueueLabel $Queue
        $script:Created.Count | Should -Be 0
        $script:Commented.Count | Should -Be 1
        $script:Edited.Count | Should -Be 1
        $a = $script:Edited[0].Args
        $a[$a.IndexOf('--add-label') + 1] | Should -Be $Expected
        $a | Should -Not -Contain '--remove-label'
    }

    It "also queues a fingerprint repeat after its title changed" {
        $script:OpenIssues = @([pscustomobject]@{ number = 77; title = 'Renamed defect'; body = '<!-- anwisa-intake-fingerprint: test:publish-scan.tests.ps1 -->'; labels = @() })
        $log = New-LogFile @($script:InfraHdr, "  - publish-scan.tests.ps1", "next")
        Invoke-DailyRedToIssueMain -LogPath $log -RunUrl $script:RunUrl -Kind main -QueueLabel mac:sortie
        $script:Created.Count | Should -Be 0
        $script:Commented.Count | Should -Be 1
        ($script:Edited[0].Args -join ' ') | Should -Match '--add-label main-red,wave:0,mac:sortie'
    }

    It "does not queue a stale main run" {
        $log = New-LogFile @($script:InfraHdr, "  - publish-scan.tests.ps1", "next")
        Invoke-DailyRedToIssueMain -LogPath $log -RunUrl $script:RunUrl -Kind main -HeadSha aaaa -QueueLabel mac:sortie
        $script:Created.Count | Should -Be 0
        $script:Edited.Count | Should -Be 0
    }

    It "fails loudly when repeat labels cannot be read or added: <Operation>" -TestCases @(
        @{ Operation = 'view' }
        @{ Operation = 'edit' }
    ) {
        param($Operation)
        $script:OpenIssues = @([pscustomobject]@{ number = 77; title = "$($script:S.main.titlePrefix) 28.09: publish-scan.tests.ps1"; labels = @() })
        if ($Operation -eq 'view') { $script:ViewExit = 1 } else { $script:EditExit = 1 }
        $log = New-LogFile @($script:InfraHdr, "  - publish-scan.tests.ps1", "next")
        { Invoke-DailyRedToIssueMain -LogPath $log -RunUrl $script:RunUrl -Kind main -QueueLabel mac:sortie } | Should -Throw "*gh issue $Operation*failed*"
        if ($Operation -eq 'view') { $script:Edited.Count | Should -Be 0 }
    }

    It "does not relabel an open issue on the repeat path of a daily run" {
        $script:OpenIssues = @([pscustomobject]@{ number = 77; title = "$($script:S.titlePrefix) 28.09: publish-scan.tests.ps1" })
        $log = New-LogFile @($script:InfraHdr, "  - publish-scan.tests.ps1", "next")
        Invoke-DailyRedToIssueMain -LogPath $log -RunUrl $script:RunUrl -Repo "example/repo" -NowUtc $script:T0 -Kind daily
        $script:Edited.Count | Should -Be 0
    }

    It "puts the defect-class section stub into the body of a filed defect" {
        foreach ($kind in @("daily", "main")) {
            $script:Created.Clear()
            $log = New-LogFile @($script:InfraHdr, "  - publish-scan.tests.ps1", "next")
            Invoke-DailyRedToIssueMain -LogPath $log -RunUrl $script:RunUrl -Repo "example/repo" -NowUtc $script:T0 -Kind $kind
            $body = $script:Created[0].Body
            $body | Should -Match ([regex]::Escape($script:S.bodyClassHeading))
            $body | Should -Match ([regex]::Escape($script:S.bodyClass))
        }
    }

    It "a red-main defect carries the 'selection link added' item, a daily one does not" {
        $log = New-LogFile @($script:InfraHdr, "  - publish-scan.tests.ps1", "next")
        $script:Created.Clear()
        Invoke-DailyRedToIssueMain -LogPath $log -RunUrl $script:RunUrl -Repo "example/repo" -NowUtc $script:T0 -Kind main
        $script:Created[0].Body | Should -Match ([regex]::Escape($script:S.main.bodyLinkItem))
        $script:Created[0].Body | Should -Match 'test-selection-links\.json'
        $script:Created.Clear()
        Invoke-DailyRedToIssueMain -LogPath $log -RunUrl $script:RunUrl -Repo "example/repo" -NowUtc $script:T0 -Kind daily
        $script:Created[0].Body | Should -Not -Match 'test-selection-links\.json'
    }

    It "comments a repeat note instead of filing when an open issue already names the test" {
        $script:OpenIssues = @([pscustomobject]@{ number = 77; title = "$($script:S.titlePrefix) 28.09: publish-scan.tests.ps1" })
        $log = New-LogFile @($script:InfraHdr, "  - publish-scan.tests.ps1", "  - dispatcher-tick.tests.ps1", "next")
        Invoke-DailyRedToIssueMain -LogPath $log -RunUrl $script:RunUrl -Repo "example/repo" -NowUtc $script:T0
        $script:Commented.Count | Should -Be 1
        $script:Commented[0].Number | Should -Be '77'
        $script:Commented[0].Body | Should -Match ([regex]::Escape($script:S.repeatWord))
        $script:Commented[0].Body | Should -Match ([regex]::Escape($script:RunUrl))
        $script:Created.Count | Should -Be 1
    }

    It "an open issue under the English title prefix gets the repeat comment: <Kind>" -TestCases @(
        @{ Kind = 'daily' }
        @{ Kind = 'main' }
    ) {
        param($Kind)
        $prefix = if ($Kind -eq 'main') { $script:S.main.titlePrefix } else { $script:S.titlePrefix }
        $script:OpenIssues = @([pscustomobject]@{ number = 77; title = "$prefix 28.09: publish-public.tests.ps1"; labels = @() })
        $log = New-LogFile @($script:InfraHdr, "  - publish-public.tests.ps1", "next")
        Invoke-DailyRedToIssueMain -LogPath $log -RunUrl $script:RunUrl -Repo "example/repo" -NowUtc $script:T0 -Kind $Kind
        $script:Created.Count | Should -Be 0
        $script:Commented.Count | Should -Be 1
        $script:Commented[0].Number | Should -Be '77'
        $script:Commented[0].Body | Should -Match '^repeat \(30\.09\): '
    }

    It "the strings file is English only - markers, title parts and no legacy Russian fields" {
        $raw = Get-Content -LiteralPath (Join-Path (Split-Path -Parent $PSScriptRoot) "data/daily-red-strings.json") -Raw -Encoding UTF8
        $raw | Should -Not -Match '[\u0400-\u04FF]'
        $script:S.PSObject.Properties.Name | Should -Not -Contain 'legacyTitlePrefix'
        $script:S.PSObject.Properties.Name | Should -Not -Contain 'legacyUnknownItem'
        $script:S.main.PSObject.Properties.Name | Should -Not -Contain 'legacyTitlePrefix'
    }

    It "an open unidentified-failure issue under the English title is matched" {
        $log = New-LogFile @("nothing recognisable")
        $script:OpenIssues = @([pscustomobject]@{ number = 78; title = "$($script:S.titlePrefix) 28.09: $($script:S.unknownItem)" })
        Invoke-DailyRedToIssueMain -LogPath $log -RunUrl $script:RunUrl -Repo "example/repo" -NowUtc $script:T0
        $script:Created.Count | Should -Be 0
        $script:Commented[0].Number | Should -Be '78'
    }

    It "the log markers are the exact lines verify.ps1 and run-tests.ps1 print" {
        $scripts = Split-Path -Parent $PSScriptRoot
        $verify = Get-Content -LiteralPath (Join-Path $scripts "verify.ps1") -Raw -Encoding UTF8
        $runner = Get-Content -LiteralPath (Join-Path $scripts "tests/run-tests.ps1") -Raw -Encoding UTF8
        $verify | Should -Match ([regex]::Escape('"' + $script:S.markerGates + ':"'))
        $runner | Should -Match ([regex]::Escape('"' + $script:S.markerInfraTier + ':"'))
        $verify | Should -Match ([regex]::Escape('Invoke-Step "' + $script:S.aggregatePrefix + ' (scripts/tests)"'))
    }

    It "does not treat an open issue for a longer test name as the same test (substring collision)" {
        $script:OpenIssues = @([pscustomobject]@{ number = 77; title = "$($script:S.titlePrefix) 28.09: roadmap-link-check.tests.ps1" })
        $log = New-LogFile @($script:InfraHdr, "  - link-check.tests.ps1", "next")
        Invoke-DailyRedToIssueMain -LogPath $log -RunUrl $script:RunUrl -Repo "example/repo" -NowUtc $script:T0
        $script:Created.Count | Should -Be 1
        $script:Commented.Count | Should -Be 0
    }

    It "still files one issue when the log names no failed item" {
        $log = New-LogFile @("nothing recognisable")
        Invoke-DailyRedToIssueMain -LogPath $log -RunUrl $script:RunUrl -Repo "example/repo" -NowUtc $script:T0
        $script:Created.Count | Should -Be 1
        $a = $script:Created[0].Args
        $a[$a.IndexOf('--title') + 1] | Should -Match ([regex]::Escape($script:S.unknownItem))
    }

    It "an unidentified failure body states the killed step found in the log" {
        $log = New-LogFile @(
            "2026-10-15T06:45:09.3941716Z host-test-semaphore: got local slot 1/2",
            "2026-10-15T08:05:13.4118242Z step killed: scripts/tests timed out after 4800s.",
            "2026-10-15T08:05:15.1187216Z    FAIL: infra tests (scripts/tests)",
            $script:S.markerGates + ":",
            ("  - " + $script:S.aggregatePrefix + " (scripts/tests)"))
        Invoke-DailyRedToIssueMain -LogPath $log -RunUrl $script:RunUrl -Repo "example/repo" -NowUtc $script:T0
        $script:Created.Count | Should -Be 1
        $body = $script:Created[0].Body
        $body | Should -Match ([regex]::Escape($script:S.bodyCauseHeading))
        $body | Should -Match 'timed out after 4800s'
        $body | Should -Not -Match '2026-10-15T08:05:13'
    }

    It "an unidentified failure with nothing recognisable in the log says so" {
        $log = New-LogFile @("nothing recognisable")
        Invoke-DailyRedToIssueMain -LogPath $log -RunUrl $script:RunUrl -Repo "example/repo" -NowUtc $script:T0
        $script:Created[0].Body | Should -Match ([regex]::Escape($script:S.bodyCauseNone))
    }

    It "a step-limit kill with an unnamed item says timed out and the last log line" {
        $log = New-LogFile @("2026-10-19T06:48:58.5626550Z host-test-semaphore: got local slot 1/2")
        Invoke-DailyRedToIssueMain -LogPath $log -RunUrl $script:RunUrl -Repo "example/repo" -NowUtc $script:T0 -TimedOut
        $body = $script:Created[0].Body
        $body | Should -Match ([regex]::Escape($script:S.causeTimedOut))
        $body | Should -Match 'got local slot 1/2'
        $body | Should -Not -Match ([regex]::Escape($script:S.bodyCauseNone))
    }

    It "a timed-out run with an empty log still says timed out" {
        $log = New-LogFile @()
        Invoke-DailyRedToIssueMain -LogPath $log -RunUrl $script:RunUrl -Repo "example/repo" -NowUtc $script:T0 -TimedOut
        $script:Created[0].Body | Should -Match ([regex]::Escape($script:S.causeTimedOut))
    }

    It "a named failed item gets no found-cause block" {
        $log = New-LogFile @($script:InfraHdr, "  - a.tests.ps1", "FAIL: x")
        Invoke-DailyRedToIssueMain -LogPath $log -RunUrl $script:RunUrl -Repo "example/repo" -NowUtc $script:T0
        $script:Created[0].Body | Should -Not -Match ([regex]::Escape($script:S.bodyCauseHeading))
    }

    # Issue 4058: the daily runs as several lane jobs; verify-daily-status passes all their logs
    # in one call, so one run files each item once, never once per job.
    It "a run of several lane jobs files each item once: <Case>" -TestCases @(
        @{ Case = 'two jobs time out with no named item'; Logs = @(@('killed: scripts/tests timed out after 4800s.'), @('killed: scripts/tests timed out after 4800s.')); Open = $false; Expected = 'unknown' }
        @{ Case = 'two jobs name the same failed file'; Logs = @(@('INFRA', '  - publish-scan.tests.ps1', 'next'), @('INFRA', '  - publish-scan.tests.ps1', 'next')); Open = $false; Expected = 'publish-scan.tests.ps1' }
        @{ Case = 'the item already has an open issue'; Logs = @(@('INFRA', '  - publish-scan.tests.ps1', 'next'), @('INFRA', '  - publish-scan.tests.ps1', 'next')); Open = $true; Expected = 'publish-scan.tests.ps1' }
    ) {
        param($Case, $Logs, $Open, $Expected)
        $dir = Join-Path ([System.IO.Path]::GetTempPath()) ("daily-red-lanes-" + [guid]::NewGuid().ToString("N"))
        $n = 0
        foreach ($lines in $Logs) {
            $n++
            $jobDir = Join-Path $dir "verify-daily-log-main-$n"
            New-Item -ItemType Directory -Force -Path $jobDir | Out-Null
            [System.IO.File]::WriteAllLines((Join-Path $jobDir 'verify-daily.log'), [string[]]@($lines | ForEach-Object { $_ -replace '^INFRA$', $script:InfraHdr }))
            Set-Content -LiteralPath (Join-Path $jobDir 'verify.exit') -Value '1'
        }
        $item = if ($Expected -eq 'unknown') { $script:S.unknownItem } else { $Expected }
        if ($Open) { $script:OpenIssues = @([pscustomobject]@{ number = 77; title = "$($script:S.titlePrefix) 28.09: $item" }) }
        Invoke-DailyRedToIssueMain -LogDir $dir -RunUrl $script:RunUrl -Repo "example/repo" -NowUtc $script:T0
        ($script:Created.Count + $script:Commented.Count) | Should -Be 1
        if ($Open) { $script:Commented[0].Number | Should -Be '77' }
        else { $a = $script:Created[0].Args; $a[$a.IndexOf('--title') + 1] | Should -BeLike "*: $item" }
    }

    It "a lane job with a log but no verify.exit counts as a step-limit kill" {
        $dir = Join-Path ([System.IO.Path]::GetTempPath()) ("daily-red-lanes-" + [guid]::NewGuid().ToString("N"))
        foreach ($name in @('verify-daily-log-main-1', 'verify-daily-log-template-2')) { New-Item -ItemType Directory -Force -Path (Join-Path $dir $name) | Out-Null }
        [System.IO.File]::WriteAllLines((Join-Path $dir 'verify-daily-log-main-1/verify-daily.log'), [string[]]@('main lane finished'))
        Set-Content -LiteralPath (Join-Path $dir 'verify-daily-log-main-1/verify.exit') -Value '0'
        [System.IO.File]::WriteAllLines((Join-Path $dir 'verify-daily-log-template-2/verify-daily.log'), [string[]]@('2026-10-19T06:48:58.5626550Z template shard still running'))
        Invoke-DailyRedToIssueMain -LogDir $dir -RunUrl $script:RunUrl -Repo "example/repo" -NowUtc $script:T0
        $body = $script:Created[0].Body
        $body | Should -Match ([regex]::Escape($script:S.causeTimedOut))
        $body | Should -Match 'template shard still running'
    }

    It "refuses both -LogPath and -LogDir" {
        { Invoke-DailyRedToIssueMain -LogPath 'a.log' -LogDir 'b' -RunUrl $script:RunUrl -Repo "example/repo" } | Should -Throw '*not both*'
    }

    It "throws when gh issue create fails - a red daily must not open nothing silently" {
        $script:CreateExit = 1
        $log = New-LogFile @($script:GateHdr, "  - links (harness canon)", "x")
        { Invoke-DailyRedToIssueMain -LogPath $log -RunUrl $script:RunUrl -Repo "example/repo" -NowUtc $script:T0 } | Should -Throw "*gh issue create failed*"
    }
}
