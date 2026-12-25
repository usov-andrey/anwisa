# Tasks filed by agents and the loop go to PM triage (born with no status:*), never straight to
# status:next; exact duplicates become comments; the PM gets a packet with duplicate
# candidates and its structured answer is applied by code.
param([string]$OnlyCase = "")
if ($PSVersionTable.PSVersion.Major -lt 7) {
    $pwsh7 = Get-Command pwsh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $pwsh7) { Write-Host "::error::pwsh (PowerShell 7) was not found on PATH" -ForegroundColor Red; exit 1 }
    $relaunchArgs = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $PSCommandPath)
    if ($OnlyCase) { $relaunchArgs += @("-OnlyCase", $OnlyCase) }
    $proc = Start-Process -FilePath $pwsh7.Source -ArgumentList $relaunchArgs -NoNewWindow -PassThru -Wait
    exit $proc.ExitCode
}

if (-not $env:ANWISA_PESTER_SELFRUN) {
    . (Join-Path $PSScriptRoot "helpers\invoke-pester-selfrun.ps1")
    Invoke-PesterSelfRunOrExit -ScriptPath $PSCommandPath -OnlyCase $OnlyCase
}

Describe "AC-1: every issue-filing path in scripts/** goes through the intake helper" {
    BeforeAll {
        $script:Scripts = Split-Path -Parent $PSScriptRoot
        $script:Files = @(Get-ChildItem -LiteralPath $script:Scripts -Recurse -Filter *.ps1 |
                Where-Object { $_.FullName -notmatch '[\\/]tests[\\/]' })
    }
    It "no script except lib/issue-intake.ps1 calls gh issue create itself" {
        $offenders = foreach ($f in $script:Files) {
            if ($f.Name -eq 'issue-intake.ps1' -and $f.Directory.Name -eq 'lib') { continue }
            $code = (@(Get-Content -LiteralPath $f.FullName) | Where-Object { $_.TrimStart() -notmatch '^#' }) -join "`n"
            # The gh argument array form every script uses (`'issue', 'create'`), and the REST form.
            if ($code -match "['""]issue['""]\s*,\s*['""]create['""]" -or $code -match "repos/[^'""\s]*/issues['""]\s*,\s*['""](?:-X|--method)['""]\s*,\s*['""]POST") { $f.FullName }
        }
        @($offenders) | Should -BeNullOrEmpty
    }
    It "no script files an issue with status:next (or any status) itself" {
        # A status label next to a create call; `issue list --label status:next` reads the queue and is fine.
        $offenders = foreach ($f in $script:Files) {
            foreach ($line in @(Get-Content -LiteralPath $f.FullName)) {
                if ($line.TrimStart() -match '^#') { continue }
                if ($line -match "['""]create['""]" -and $line -match "status:(next|backlog)") { "$($f.FullName): $($line.Trim())" }
            }
        }
        @($offenders) | Should -BeNullOrEmpty
    }
    It "no prompt text or canon tells an agent to file or raise an issue with a status" {
        # Agent briefs live in script string literals and canon in docs/process + docs/roles;
        # an instruction there files issues just like code does.
        $rx = '(?i)\b(file|files|filing|create|creates|raise|raises|promote|open a|opens a)\b[^\n]{0,200}?status:(next|backlog)'
        $docs = Join-Path (Split-Path -Parent $script:Scripts) 'docs'
        $targets = @($script:Files) + @(Get-ChildItem -LiteralPath (Join-Path $docs 'process'), (Join-Path $docs 'roles') -Filter *.md)
        $offenders = foreach ($f in $targets) {
            $n = 0
            foreach ($line in @(Get-Content -LiteralPath $f.FullName)) {
                $n++
                if ($f.Extension -eq '.ps1' -and $line.TrimStart() -match '^#') { continue }
                if ($line -match $rx) { "$($f.Name):$n $($line.Trim())" }
            }
        }
        @($offenders) | Should -BeNullOrEmpty
    }
    It "the instruction pattern catches the old review-agent brief" {
        $rx = '(?i)\b(file|files|filing|create|creates|raise|raises|promote|open a|opens a)\b[^\n]{0,200}?status:(next|backlog)'
        'Found: add the window facts as a comment and raise it to status:next if it is deferred.' | Should -Match $rx
        'file a task carrying all three labels `type:defect`, `wave:1`, `status:next` for it.' | Should -Match $rx
        "gh issue list --label status:next" | Should -Not -Match $rx
    }
    It "every known filing script dot-sources the helper" {
        foreach ($n in 'daily-red-to-issue.ps1', 'verify-profile.ps1', 'issue-intake.ps1') {
            (Get-Content -LiteralPath (Join-Path $script:Scripts $n) -Raw) | Should -Match 'lib[\\/]issue-intake\.ps1' -Because $n
        }
    }
}

Describe "lib/issue-intake.ps1" {
    BeforeAll {
        . (Join-Path (Split-Path -Parent $PSScriptRoot) 'lib\gh.ps1')
        . (Join-Path (Split-Path -Parent $PSScriptRoot) 'lib\issue-intake.ps1')
    }
    BeforeEach {
        $script:Open = @()
        $script:Created = @(); $script:Bodies = @(); $script:Comments = @()
        Mock Invoke-Gh {
            param($GhExe, $GhArgs)
            if ($GhArgs[1] -eq 'repos/o/r/labels/found-by%3Aaudit') { return [pscustomobject]@{ ExitCode = 0; Output = '{"name":"found-by:audit"}'; StdErr = '' } }
            if ($GhArgs[1] -eq 'list') { return [pscustomobject]@{ ExitCode = 0; Output = (ConvertTo-Json -InputObject @($script:Open) -Depth 5); StdErr = '' } }
            if ($GhArgs[1] -eq 'comment') { $script:Comments += , @($GhArgs); return [pscustomobject]@{ ExitCode = 0; Output = ''; StdErr = '' } }
            if ($GhArgs[1] -eq 'create') {
                $script:Created += , @($GhArgs)
                $script:Bodies += [System.IO.File]::ReadAllText($GhArgs[([array]::IndexOf($GhArgs, '--body-file') + 1)])
                return [pscustomobject]@{ ExitCode = 0; Output = "https://github.com/o/r/issues/77`n"; StdErr = '' }
            }
            return [pscustomobject]@{ ExitCode = 1; Output = ''; StdErr = 'unexpected' }
        }
    }
    It "drops every status:* a caller passes and adds none" {
        ConvertTo-IntakeLabels -Labels @('type:defect', 'status:next', 'wave:0,status:backlog', 'type:defect') | Should -Be @('type:defect', 'wave:0')
    }
    It "files with no status:* label and returns the number" {
        $r = New-IntakeIssue -GhExe gh -Repo o/r -Title 't' -Body 'b' -Labels @('type:process', 'status:next')
        $r.Action | Should -Be 'created'
        $r.Number | Should -Be 77
        $a = $script:Created[0]
        @($a | Where-Object { $_ -like 'status:*' }) | Should -BeNullOrEmpty
        $a | Should -Contain 'type:process'
    }
    It "AC-2b: a second issue with the same fingerprint becomes a comment on the first" {
        $first = New-IntakeIssue -GhExe gh -Repo o/r -Title 'red: a.tests.ps1' -Body 'b' -Fingerprint 'test:a.tests.ps1'
        $first.Action | Should -Be 'created'
        $script:Open = @([pscustomobject]@{ number = 77; body = $script:Bodies[0]; url = 'https://github.com/o/r/issues/77' })
        $second = New-IntakeIssue -GhExe gh -Repo o/r -Title 'red again: a.tests.ps1' -Body 'b2' -Fingerprint 'test:a.tests.ps1'
        $second.Action | Should -Be 'commented'
        $second.Number | Should -Be 77
        $script:Created.Count | Should -Be 1
        $script:Comments[0][2] | Should -Be '77'
        # The default repeat comment is English.
        $script:Comments[0][6] | Should -Match '^Repeat of the same finding \(fingerprint `test:a\.tests\.ps1`\)'
    }
    It "a different fingerprint is filed" {
        $script:Open = @([pscustomobject]@{ number = 77; body = (Get-IntakeBody -Body 'x' -Fingerprint 'test:a.tests.ps1') })
        (New-IntakeIssue -GhExe gh -Repo o/r -Title 't' -Fingerprint 'test:b.tests.ps1').Action | Should -Be 'created'
    }
    It "the main-red label files with status:next + wave:0 + main-red, once each" {
        $null = New-IntakeIssue -GhExe gh -Repo o/r -Title 't' -Body 'b' -Labels @('type:defect', 'wave:0,main-red', 'status:backlog') -UrgentReason 'main-red'
        $labels = @(for ($i = 0; $i -lt $script:Created[0].Count; $i++) { if ($script:Created[0][$i] -eq '--label') { $script:Created[0][$i + 1] } })
        $labels | Should -Contain 'status:next'
        $labels | Should -Contain 'main-red'
        $labels | Should -Contain 'type:defect'
        @($labels -like 'found-by:*') | Should -Be @('found-by:audit')
        @($labels | Where-Object { $_ -eq 'wave:0' }).Count | Should -Be 1
    }
    It "the worker filing line and the script header tell an agent to pass -Label main-red" {
        $root = Split-Path -Parent $script:Scripts
        (Get-Content -LiteralPath (Join-Path $root 'docs/roles/worker.md') -Raw) | Should -Match '-Label main-red'
        (Get-Content -LiteralPath (Join-Path $script:Scripts 'issue-intake.ps1') -Raw) | Should -Match '-Label main-red'
    }
    It "without the main-red label, whatever the urgent reason, the issue is born with no status:*" {
        foreach ($reason in 'main-red', 'conveyor-blocker', 'all-agents-stopped', '') {
            $script:Created = @()
            $null = New-IntakeIssue -GhExe gh -Repo o/r -Title 't' -Body 'b' -Labels @('type:defect', 'found-by:audit') -UrgentReason $reason
            @($script:Created[0] | Where-Object { $_ -like 'status:*' -or $_ -eq 'main-red' }) | Should -BeNullOrEmpty
        }
    }
    It "-UrgentReason writes the marker the loop reads; an unknown reason throws" {
        $null = New-IntakeIssue -GhExe gh -Repo o/r -Title 't' -Body 'b' -UrgentReason 'main-red'
        Get-IntakeUrgentReason -Body $script:Bodies[0] | Should -Be 'main-red'
        { New-IntakeIssue -GhExe gh -Repo o/r -Title 't' -UrgentReason 'whenever' } | Should -Throw '*UrgentReason*'
    }
}

Describe 'Defect source at issue intake' {
    BeforeAll {
        . (Join-Path (Split-Path -Parent $PSScriptRoot) 'issue-intake.ps1') -Repo 'fixture/project' -Title 'Widget fails'
    }
    BeforeEach {
        Mock Resolve-GhExe { 'gh' }
        $script:SourceExists = $true
        Mock Invoke-Gh {
            param($GhExe, $GhArgs)
            if ($GhArgs[1] -eq 'repos/fixture/project/labels/found-by%3Aowner' -and $script:SourceExists) {
                return [pscustomobject]@{ ExitCode = 0; Output = '{"name":"found-by:owner"}'; StdErr = '' }
            }
            if ($GhArgs[1] -eq 'create') {
                return [pscustomobject]@{ ExitCode = 0; Output = 'https://github.com/fixture/project/issues/12'; StdErr = '' }
            }
            return [pscustomobject]@{ ExitCode = 1; Output = ''; StdErr = 'Not Found (HTTP 404)' }
        }
    }

    It 'refuses invalid defect source count before any GitHub call: <Labels>' -TestCases @(
        @{ Labels = 'type:defect,main-red' }
        @{ Labels = 'type:defect,found-by:owner,found-by:agent' }
    ) {
        param($Labels)
        $Label = @($Labels)
        $result = @(Invoke-IssueIntakeMain 6>&1)
        $result[-1] | Should -Be 1
        ($result -join ' ') | Should -Match 'found-by:owner when the owner saw the defect first, found-by:agent or found-by:audit'
        Should -Invoke Invoke-Gh -Times 0 -Exactly
    }

    It 'creates a defect with its one explicit source label' {
        $Label = @('type:defect,found-by:owner')
        Invoke-IssueIntakeMain | Should -Be 0
        Should -Invoke Invoke-Gh -Times 1 -Exactly -ParameterFilter {
            $GhArgs[1] -eq 'create' -and ($GhArgs -like 'found-by:*' -join ',') -ceq 'found-by:owner'
        }
    }

    It 'names the source absent from the target and makes no write' {
        $Label = @('type:defect,found-by:owner')
        $script:SourceExists = $false
        $result = @(Invoke-IssueIntakeMain 6>&1)
        $result[-1] | Should -Be 1
        ($result -join ' ') | Should -Match "Cannot apply label 'found-by:owner' in fixture/project"
        Should -Invoke Invoke-Gh -Times 0 -Exactly -ParameterFilter { $GhArgs[0] -eq 'issue' }
    }
}

Describe "a pipeline rule is made in anwisa only" {
    BeforeAll {
        . (Join-Path (Split-Path -Parent $PSScriptRoot) 'lib\gh.ps1')
        . (Join-Path (Split-Path -Parent $PSScriptRoot) 'lib\issue-intake.ps1')
        . (Join-Path (Split-Path -Parent $PSScriptRoot) 'lib\triage.ps1')
        $script:Dun = 'owner-login/game-b'
        $script:Body325 = "Enable the anwisa#808 gate for the golden too (from game-b#321).`nForbid GitHub-hosted runs-on, see https://github.com/usov-andrey/anwisa/issues/3407."
    }
    It "AC-1: a game task naming anwisa with a tooling label violates" {
        (Get-IntakeRuleViolation -Repo $script:Dun -Title 'gate' -Body $script:Body325 -Labels @('area:ci')).Violates | Should -BeTrue
        (Get-IntakeRuleViolation -Repo 'owner-login/game-a' -Title 't' -Body 'Do it as in usov-andrey/anwisa#3407' -Labels @('type:process')).Violates | Should -BeTrue
        (Get-IntakeRuleViolation -Repo $script:Dun -Title 'paste anwisa#3407' -Body 'x' -Labels @('area:tooling')).Violates | Should -BeTrue
    }
    It "AC-1: anwisa itself and a product task do not violate" {
        (Get-IntakeRuleViolation -Repo 'usov-andrey/anwisa' -Title 't' -Body $script:Body325 -Labels @('area:ci')).Violates | Should -BeFalse
        (Get-IntakeRuleViolation -Repo 'owner-login/game-a' -Title 'ADR-009' -Body 'per ADR-009 and game#2428, anwisa#3407' -Labels @('type:feature', 'area:gameplay')).Violates | Should -BeFalse
        (Get-IntakeRuleViolation -Repo $script:Dun -Title 't' -Body 'A kit/ edit without a task reference' -Labels @('area:ci')).Violates | Should -BeFalse
    }
    It "the Wires marker does not violate" {
        (Get-IntakeRuleViolation -Repo $script:Dun -Title 't' -Body "$($script:Body325)`n`nWires anwisa#3407" -Labels @('area:ci')).Violates | Should -BeFalse
        (Get-IntakeRuleViolation -Repo $script:Dun -Title 't' -Body "$($script:Body325)`n`n- Wires usov-andrey/anwisa#3407" -Labels @('area:ci')).Violates | Should -BeFalse
    }
    It "a Paired task marker holds only while that anwisa task is open" {
        $b = "$($script:Body325)`nPaired task anwisa#3407"
        (Get-IntakeRuleViolation -Repo $script:Dun -Title 't' -Body $b -Labels @('area:ci')).Violates | Should -BeFalse
        $v = Get-IntakeRuleViolation -Repo $script:Dun -Title 't' -Body $b -Labels @('area:ci') -ClosedAnwisaIssues @(3407)
        $v.Violates | Should -BeTrue
        $v.Message | Should -Match 'closed'
    }
    It "the closed-pair lookup reads the Paired task marker" {
        $script:Viewed = [System.Collections.Generic.List[string]]::new()
        Mock Invoke-Gh { param([string]$GhExe, [string[]]$GhArgs) $script:Viewed.Add($GhArgs[2]); [pscustomobject]@{ ExitCode = 0; Output = 'CLOSED'; StdErr = '' } }
        $closed = @(Get-IntakeClosedPairs -GhExe gh -Body "Paired task anwisa#11`n- Paired task usov-andrey/anwisa#12`nPaired task elsewhere#13")
        $closed | Should -Be @(11, 12)
        @($script:Viewed) | Should -Be @('11', '12')
    }
    It "AC-2: intake refuses with exit 1 and the fix text; with the marker it files" {
        if ($IsWindows) {
            $script:Gh = Join-Path ([IO.Path]::GetTempPath()) ("gh-" + [guid]::NewGuid().ToString('N') + '.cmd')
            Set-Content -LiteralPath $script:Gh -Value "@if `"%~1`"==`"api`" exit /b 1`r`n@echo https://github.com/o/r/issues/5`r`n@exit /b 0"
        }
        else {
            $script:Gh = Join-Path ([IO.Path]::GetTempPath()) ("gh-" + [guid]::NewGuid().ToString('N') + '.sh')
            Set-Content -LiteralPath $script:Gh -Encoding ascii -Value "#!/bin/sh`nif [ `"`$1`" = api ]; then exit 1; fi`necho https://github.com/o/r/issues/5`nexit 0"
            chmod +x $script:Gh
        }
        $script = Join-Path (Split-Path -Parent $PSScriptRoot) 'issue-intake.ps1'
        try {
            $out = & pwsh -NoProfile -File $script -Repo $script:Dun -Title 't' -Body $script:Body325 -Label area:ci -GhPath $script:Gh 2>&1 | Out-String
            $LASTEXITCODE | Should -Be 1
            $out | Should -Match 'Wires anwisa#N'
            $out = & pwsh -NoProfile -File $script -Repo $script:Dun -Title 't' -Body "$($script:Body325)`nWires anwisa#3407" -Label area:ci -GhPath $script:Gh 2>&1 | Out-String
            $LASTEXITCODE | Should -Be 0
        }
        finally { Remove-Item -LiteralPath $script:Gh -Force -ErrorAction SilentlyContinue }
    }
    It "AC-3: the triage packet shows the group only when there are violations" {
        . (Join-Path (Split-Path -Parent $PSScriptRoot) 'triage-packet.ps1') -Repo $script:Dun
        $gameTask = [pscustomobject]@{ number = 325; title = 'gate'; body = $script:Body325; labels = @([pscustomobject]@{ name = 'area:ci' }) }
        $viol = @(Select-IntakeRuleViolations -Repo $script:Dun -Issues @($gameTask))
        $viol.Count | Should -Be 1
        $base = @{ Repo = $script:Dun; Items = @(); OpenIssues = @(); ClosedIssues = @(); MergedPrs = @(); OpenPrs = @(); ClosedDays = 3; MergedHours = 48 }
        (Format-TriagePacket @base -RuleViolations $viol) | Should -Match 'made in the game, not in anwisa[\s\S]*#325 gate'
        (Format-TriagePacket @base) | Should -Not -Match 'made in the game, not in anwisa'
    }
    It "AC-4: pm.md carries the line" {
        $root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
        (Get-Content -LiteralPath (Join-Path $root 'docs/roles/pm.md') -Raw) | Should -Match 'Wires anwisa#N'
    }
}

Describe "AC-2: a task without status:next is never selected for work" {
    BeforeAll { . (Join-Path (Split-Path -Parent $PSScriptRoot) 'lib\queue-eligibility.ps1') }
    It "the queue reads status:next only, so an issue with no status:* needs no exception label" {
        $script:QueueExceptionLabels | Should -Not -Contain ('status:' + 'triage')
        $issues = @(
            [pscustomobject]@{ number = 1; title = 'umbrella'; labels = @(@{ name = 'status:next' }, @{ name = 'umbrella' }) },
            [pscustomobject]@{ number = 2; title = 'decided'; labels = @(@{ name = 'status:next' }, @{ name = 'wave:1' }) }
        )
        @(Get-EligibleQueueIssues $issues).Number | Should -Be @(2)
    }
}

Describe "AC-2b: triage packet duplicate candidates and the structured PM answer" {
    BeforeAll {
        . (Join-Path (Split-Path -Parent $PSScriptRoot) 'lib\gh.ps1')
        . (Join-Path (Split-Path -Parent $PSScriptRoot) 'lib\issue-intake.ps1')
        . (Join-Path (Split-Path -Parent $PSScriptRoot) 'lib\triage.ps1')
        . (Join-Path (Split-Path -Parent $PSScriptRoot) 'triage-packet.ps1') -Repo 'o/r'
        # The scenario: a worker's hand-filed main-red defect and the daily's automatic one for
        # the same failing test file.
        $script:I1482 = [pscustomobject]@{ number = 1482; title = 'main red: .anwisa/factory.json declares removed workflows'
            body = 'On the current origin/main `scripts/tests/factory-config-check.tests.ps1` is red. Cause: Test-FactoryConfig.'; labels = @() }
        $script:I1631 = [pscustomobject]@{ number = 1631; title = 'main red in the daily verify 01.10: factory-config-check.tests.ps1'
            body = "Failed items:`n- ``factory-config-check.tests.ps1```n- ``publish-scan.tests.ps1``"; labels = @(); createdAt = '2026-10-01T08:30:00Z' }
        $script:Other = [pscustomobject]@{ number = 1500; title = 'unrelated: lib/branch-name.ps1'; body = 'nothing shared'; labels = @() }
    }
    It "names the earlier issue as a candidate by the shared test file" {
        $c = @(Get-TriageDuplicateCandidates -Item $script:I1631 -OpenIssues @($script:I1482, $script:I1631, $script:Other))
        $c.Number | Should -Be @(1482)
        $c[0].Shared | Should -Contain 'file:factory-config-check.tests.ps1'
    }
    It "a PR that changed the same file is a candidate (already fixed)" {
        $pr = [pscustomobject]@{ number = 1600; title = 'fix(#1482): workflowLanes'; body = ''; files = @(@{ path = 'scripts/tests/factory-config-check.tests.ps1' }) }
        @(Get-TriageDuplicateCandidates -Item $script:I1631 -Prs @($pr)).Number | Should -Be @(1600)
    }
    It "a token shared by many open issues is not a candidate signal" {
        $many = 1..12 | ForEach-Object { [pscustomobject]@{ number = 100 + $_; title = "x $_"; body = 'see scripts/verify.ps1'; labels = @() } }
        $item = [pscustomobject]@{ number = 5; title = 'verify.ps1 slow'; body = ''; labels = @() }
        @(Get-TriageDuplicateCandidates -Item $item -OpenIssues $many) | Should -BeNullOrEmpty
    }
    It "the packet lists the item, its candidate and the answer schema" {
        $text = Format-TriagePacket -Repo 'o/r' -Items @($script:I1631) -OpenIssues @($script:I1482, $script:I1631) -ClosedIssues @() -MergedPrs @() -OpenPrs @() -ClosedDays 7 -MergedHours 48
        $text | Should -Match '### #1631'
        $text | Should -Match 'issue #1482'
        $text | Should -Match 'duplicate-of'
    }
    It "duplicate-of an earlier issue -> comment, close as not planned" {
        $p = ConvertTo-TriagePlan -Decision ([pscustomobject]@{ issue = 1631; decision = 'duplicate-of'; target = 1482; reason = 'the same test' }) -Repo 'o/r' -Labels @('type:defect')
        $p.Error | Should -BeNullOrEmpty
        ($p.Calls | ForEach-Object { $_[1] }) | Should -Be @('comment', 'close')
        $p.Calls[0][-1] | Should -Match 'duplicate of #1482'
        $p.Calls[1] | Should -Contain 'not planned'
    }
    It "backlog / close / already-fixed-by / next: no call removes a status:* label" {
        foreach ($dec in @(
                [pscustomobject]@{ issue = 9; decision = 'backlog'; reason = 'r' },
                [pscustomobject]@{ issue = 9; decision = 'close'; reason = 'r' },
                [pscustomobject]@{ issue = 9; decision = 'already-fixed-by'; target = 5; reason = 'r' },
                [pscustomobject]@{ issue = 9; decision = 'next'; wave = 1; reason = 'r' })) {
            $p = ConvertTo-TriagePlan -Decision $dec -Repo 'o/r' -Labels @()
            $p.Error | Should -BeNullOrEmpty
            @($p.Calls | Where-Object { ($_ -join ' ') -match '--remove-label status:' }).Count | Should -Be 0
        }
    }
    It "backlog with status:backlog missing in the repo is refused and touches nothing" {
        $p = ConvertTo-TriagePlan -Decision ([pscustomobject]@{ issue = 9; decision = 'backlog'; reason = 'r' }) -Repo 'o/r' -Labels @() -RepoLabels @('status:next')
        $p.Error | Should -Match 'status:backlog'
        $p.Calls.Count | Should -Be 0
    }
    It "a second stale-claim release stays on the task: no comment in another repository, the PM signal is plan output" {
        $dec = [pscustomobject]@{ issue = 5; decision = 'release-claim'; reason = 'idle past the limit' }
        $second = ConvertTo-TriageHoldPlan -Decision $dec -Repo 'o/r' -StaleClaims @([pscustomobject]@{ Number = 5; IdleMinutes = 60; PriorReleases = 1 })
        $second.Error | Should -Be ''
        @($second.Calls).Count | Should -Be 2
        foreach ($call in $second.Calls) {
            $call[2] | Should -Be '5'
            $call[([array]::IndexOf($call, '--repo') + 1)] | Should -Be 'o/r'
        }
        (($second.Calls | ForEach-Object { $_ -join ' ' }) -join "`n") | Should -Match 'status:backlog'
        $second.Signal | Should -Be 'PM: o/r#5 went stale a second time in a row, moved to `status:backlog`. The worker does not survive: idle past the limit'
        $first = ConvertTo-TriageHoldPlan -Decision $dec -Repo 'o/r' -StaleClaims @([pscustomobject]@{ Number = 5; IdleMinutes = 60; PriorReleases = 0 })
        $first.Signal | Should -Be ''
        $apply = Get-Content -LiteralPath (Join-Path (Split-Path -Parent $PSScriptRoot) 'triage-apply.ps1') -Raw
        $apply | Should -Match 'if \(\$plan\.Signal\) \{ Write-Host "triage-apply: SIGNAL \$\(\$plan\.Signal\)"'
    }
    It "next -> status:next + the wave, old wave removed" {
        $p = ConvertTo-TriagePlan -Decision ([pscustomobject]@{ issue = 9; decision = 'next'; wave = 0; reason = 'main red' }) -Repo 'o/r' -Labels @('wave:3')
        $p.Calls[0] | Should -Contain 'status:next,wave:0'
        $p.Calls[0][([array]::IndexOf($p.Calls[0], 'wave:3') - 1)] | Should -Be '--remove-label'
    }
    It "owner-only: next is refused without priority:expedite - untriaged and backlog alike" {
        $dec = [pscustomobject]@{ issue = 9; decision = 'next'; wave = 0; reason = 'r' }
        foreach ($labels in @(@(), @('status:backlog'))) {
            $p = ConvertTo-TriagePlan -Decision $dec -Repo 'o/r' -Labels $labels -OwnerOnly
            $p.Error | Should -Be 'owner-only: no priority:expedite'
            @($p.Calls).Count | Should -Be 0
        }
    }
    It "owner-only: next is applied with priority:expedite - untriaged and backlog alike" {
        $dec = [pscustomobject]@{ issue = 9; decision = 'next'; wave = 0; reason = 'r' }
        (ConvertTo-TriagePlan -Decision $dec -Repo 'o/r' -Labels @('priority:expedite') -OwnerOnly).Error | Should -BeNullOrEmpty
        $p = ConvertTo-TriagePlan -Decision $dec -Repo 'o/r' -Labels @('priority:expedite', 'status:backlog') -OwnerOnly
        $p.Error | Should -BeNullOrEmpty
        $p.Calls[0] | Should -Contain 'status:next,wave:0'
    }
    It "owner-only: without the mode next needs no priority:expedite" {
        (ConvertTo-TriagePlan -Decision ([pscustomobject]@{ issue = 9; decision = 'next'; wave = 0; reason = 'r' }) -Repo 'o/r' -Labels @()).Error | Should -BeNullOrEmpty
    }
    It "owner-only: backlog / close / duplicate-of / already-fixed-by / absorbed-by / not-ready are unchanged" {
        foreach ($case in @(
                @{ d = 'backlog'; labels = @() }, @{ d = 'close'; labels = @() },
                @{ d = 'duplicate-of'; labels = @() }, @{ d = 'already-fixed-by'; labels = @() },
                @{ d = 'absorbed-by'; labels = @() }, @{ d = 'not-ready'; labels = @('status:next') })) {
            $dec = [pscustomobject]@{ issue = 9; decision = $case.d; target = 5; reason = 'r' }
            $plain = ConvertTo-TriagePlan -Decision $dec -Repo 'o/r' -Labels $case.labels -TargetId 77
            $owner = ConvertTo-TriagePlan -Decision $dec -Repo 'o/r' -Labels $case.labels -TargetId 77 -OwnerOnly
            $owner.Error | Should -Be $plain.Error
            ($owner.Calls | ConvertTo-Json -Depth 5) | Should -Be ($plain.Calls | ConvertTo-Json -Depth 5)
        }
    }
    It "owner-only: backlog of a status:next task is refused" {
        $p = ConvertTo-TriagePlan -Decision ([pscustomobject]@{ issue = 9; decision = 'backlog'; reason = 'r' }) -Repo 'o/r' -Labels @('status:next') -OwnerOnly
        $p.Error | Should -Be 'owner-only: status:next is owner-set'
    }
    It "owner-only: the packet opens with the mode line only in the mode" {
        $args9 = @{ Repo = 'o/r'; Items = @(); OpenIssues = @(); ClosedIssues = @(); MergedPrs = @(); OpenPrs = @(); ClosedDays = 7; MergedHours = 48 }
        (Format-TriagePacket @args9 -OwnerOnly).Split("`n")[0] | Should -Match 'owner-only.*priority:expedite'
        (Format-TriagePacket @args9) | Should -Not -Match 'owner-only'
    }
    It "owner-only: the tracked gates.json lists anwisa and a local key overrides it" {
        $root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
        Test-TriageOwnerOnly -Repo 'usov-andrey/anwisa' -HarnessRoot $root | Should -BeTrue
        Test-TriageOwnerOnly -Repo 'o/other' -HarnessRoot $root | Should -BeFalse
        $tmp = Join-Path ([IO.Path]::GetTempPath()) ("oo-" + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Force -Path (Join-Path $tmp 'scripts'), (Join-Path $tmp '.state') | Out-Null
        try {
            Copy-Item (Join-Path $root 'scripts/gates.json') (Join-Path $tmp 'scripts/gates.json')
            '{ "pmTriageOwnerOnlyRepos": [ "o/other" ] }' | Set-Content (Join-Path $tmp '.state/factory-loop.local.json')
            Test-TriageOwnerOnly -Repo 'o/other' -HarnessRoot $tmp | Should -BeTrue
            Test-TriageOwnerOnly -Repo 'usov-andrey/anwisa' -HarnessRoot $tmp | Should -BeFalse
        } finally { Remove-Item -Recurse -Force $tmp }
    }
    It "next with wave:0 missing in the repo falls back to the smallest existing wave (example wave:1..7)" {
        $exampleLabels = @('status:next') + (1..7 | ForEach-Object { "wave:$_" })
        $p = ConvertTo-TriagePlan -Decision ([pscustomobject]@{ issue = 9; decision = 'next'; wave = 0; reason = 'r' }) -Repo 'o/r' -Labels @() -RepoLabels $exampleLabels
        $p.Error | Should -BeNullOrEmpty
        $p.Calls[0] | Should -Contain 'status:next,wave:1'
    }
    It "next with no wave:* label in the repo is refused and touches nothing" {
        $p = ConvertTo-TriagePlan -Decision ([pscustomobject]@{ issue = 9; decision = 'next'; wave = 0; reason = 'r' }) -Repo 'o/r' -Labels @() -RepoLabels @('status:next')
        $p.Error | Should -Match 'wave'
        $p.Calls.Count | Should -Be 0
    }
    It "refuses: no reason, next without wave, an issue not on triage, an unknown decision" {
        (ConvertTo-TriagePlan -Decision ([pscustomobject]@{ issue = 9; decision = 'backlog'; reason = '' }) -Repo 'o/r' -Labels @()).Error | Should -Match 'reason'
        (ConvertTo-TriagePlan -Decision ([pscustomobject]@{ issue = 9; decision = 'next'; reason = 'r' }) -Repo 'o/r' -Labels @()).Error | Should -Match 'wave'
        (ConvertTo-TriagePlan -Decision ([pscustomobject]@{ issue = 9; decision = 'close'; reason = 'r' }) -Repo 'o/r' -Labels @('status:next')).Error | Should -Match 'triage'
        (ConvertTo-TriagePlan -Decision ([pscustomobject]@{ issue = 9; decision = 'maybe'; reason = 'r' }) -Repo 'o/r' -Labels @()).Error | Should -Match 'not one of'
    }
}

# ADR-014, amendment of 2026-12-25: the supplier repository accepts no automatically filed issues
# or automated report comments on issues. Its findings go to the run log and the job summary; a
# consumer's repository keeps filing into itself through the same scripts.
Describe "the supplier repository accepts no automatically filed issues" {
    BeforeAll {
        . (Join-Path (Split-Path -Parent $PSScriptRoot) 'lib\gh.ps1')
        . (Join-Path (Split-Path -Parent $PSScriptRoot) 'lib\issue-intake.ps1')
        $script:Root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
        $script:Supplier = Get-AnwisaSupplierRepo
        # The filing scripts and commands: the intake CLI and its functions run inline (a sparse
        # checkout that only lists lib/issue-intake.ps1 files nothing), gh issue and PR comment
        # commands, the REST creation of an issue (an /issues endpoint or a title field) and the
        # comment endpoints. A consumer's own workflows run the same scripts for
        # its own repository (scripts/onboard/game-main-red.steps.yml), which is not scanned here.
        $script:Filing = '\b(daily-red-to-issue|non-code-findings-to-issue|interactive-submit|gh-comment)\.ps1|scripts/issue-intake\.ps1|queue-child\.py|\b(New-IntakeIssue|Invoke-IssueIntakeMain)\b|\bgh\s+issue\s+(create|comment|reopen)\b|\bgh\s+pr\s+comment\b|\s-OpenIssue\b|\s-PostComment\b|\s-IssueRepo\b|\bgh\s+api\b.*/issues[''"]?(\s|$)|(\s|^)(-f|-F|--field|--raw-field)\s+[''"]?title=|issues/[^\s''"]+/comments|\b(issues\.create|createComment)\b'
        # A permission that lets the workflow token write issues: issues: write (quoted or not)
        # and permissions: write-all.
        $script:IssueWrite = '^\s*(issues:\s*[''"]?write[''"]?|permissions:\s*[''"]?write-all[''"]?)\s*(#.*)?$'
        # Every executed line of every workflow of this repository, with its file and line number.
        $script:WorkflowLines = foreach ($wf in @(Get-ChildItem -LiteralPath (Join-Path $script:Root '.github/workflows') -File | Where-Object { $_.Extension -in '.yml', '.yaml' })) {
            $n = 0
            foreach ($line in @(Get-Content -LiteralPath $wf.FullName -Encoding UTF8)) {
                $n++
                if ($line.TrimStart() -match '^#' -or -not $line.Trim()) { continue }
                [pscustomobject]@{ File = $wf.Name; Line = $n; Text = $line }
            }
        }
    }
    BeforeEach {
        $script:Created = @(); $script:Comments = @()
        Mock Invoke-Gh {
            param($GhExe, $GhArgs)
            if ($GhArgs[1] -eq 'list') { return [pscustomobject]@{ ExitCode = 0; Output = (ConvertTo-Json -InputObject @([pscustomobject]@{ number = 5; body = (Get-IntakeBody -Body 'x' -Fingerprint 'test:a') }) -Depth 5); StdErr = '' } }
            if ($GhArgs[1] -eq 'comment') { $script:Comments += , @($GhArgs); return [pscustomobject]@{ ExitCode = 0; Output = ''; StdErr = '' } }
            if ($GhArgs[1] -eq 'create') { $script:Created += , @($GhArgs); return [pscustomobject]@{ ExitCode = 0; Output = "https://github.com/o/r/issues/77`n"; StdErr = '' } }
            return [pscustomobject]@{ ExitCode = 0; Output = ''; StdErr = '' }
        }
    }
    It "the manifest names the supplier this guard protects" {
        $script:Supplier | Should -Be 'usov-andrey/anwisa'
    }
    It "New-IntakeIssue refuses the supplier before any GitHub call: no issue, no repeat comment" {
        foreach ($repo in $script:Supplier, $script:Supplier.ToUpperInvariant()) {
            foreach ($fingerprint in '', 'test:a') {
                $r = New-IntakeIssue -GhExe gh -Repo $repo -Title 't' -Body 'b' -Labels @('type:defect') -Fingerprint $fingerprint
                $r.Action | Should -Be 'refused'
                $r.ExitCode | Should -Be 1
                $r.Number | Should -Be 0
                $r.StdErr | Should -Match 'accepts no automatically filed issues or automated report comments on issues \(ADR-014\)'
            }
        }
        Should -Invoke Invoke-Gh -Times 0 -Exactly
        $script:Created.Count | Should -Be 0
        $script:Comments.Count | Should -Be 0
    }
    It "a consumer's own repository still files, and still gets the repeat comment" {
        (New-IntakeIssue -GhExe gh -Repo 'owner-login/game-a' -Title 't' -Body 'b').Action | Should -Be 'created'
        (New-IntakeIssue -GhExe gh -Repo 'owner-login/game-a' -Title 't' -Body 'b' -Fingerprint 'test:a').Action | Should -Be 'commented'
        $script:Created.Count | Should -Be 1
        $script:Comments.Count | Should -Be 1
    }
    It "Test-AnwisaSupplierRepo: only the manifest's supplier, and nothing when no manifest names one" {
        Test-AnwisaSupplierRepo -Repo $script:Supplier | Should -BeTrue
        Test-AnwisaSupplierRepo -Repo " $($script:Supplier) " | Should -BeTrue
        Test-AnwisaSupplierRepo -Repo 'owner-login/game-a' | Should -BeFalse
        Test-AnwisaSupplierRepo -Repo '' | Should -BeFalse
        $empty = Join-Path ([IO.Path]::GetTempPath()) ('no-manifest-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $empty | Out-Null
        try { Test-AnwisaSupplierRepo -Repo $script:Supplier -RepoRoot $empty | Should -BeFalse }
        finally { Remove-Item -LiteralPath $empty -Recurse -Force }
    }
    It "Test-AnwisaSupplierRepo: the supplier however it is written, and nothing for a manifest without anwisaRepo" {
        $owner, $name = $script:Supplier -split '/'
        foreach ($spelling in @(
                "github.com/$owner/$name", "https://github.com/$owner/$name", "https://github.com/$owner/$name.git",
                "https://www.github.com/$owner/$name/", "git@github.com:$owner/$name.git", "ssh://git@github.com/$owner/$name",
                "HTTPS://GITHUB.COM/$($owner.ToUpperInvariant())/$($name.ToUpperInvariant()).git")) {
            Test-AnwisaSupplierRepo -Repo $spelling | Should -BeTrue -Because $spelling
        }
        foreach ($other in @("$owner/$name-fork", "github.com/$owner/$name/extra", "$owner/$($name)x.git", "other/$name")) {
            Test-AnwisaSupplierRepo -Repo $other | Should -BeFalse -Because $other
        }
        # A manifest the supplier is written in another form still names it.
        $root = Join-Path ([IO.Path]::GetTempPath()) ('url-manifest-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path (Join-Path $root '.anwisa') -Force | Out-Null
        try {
            Set-Content -LiteralPath (Join-Path $root '.anwisa/factory.json') -Value "{`"anwisaRepo`": `"https://github.com/$owner/$name.git`"}" -Encoding utf8
            Test-AnwisaSupplierRepo -Repo $script:Supplier -RepoRoot $root | Should -BeTrue
            # A manifest without anwisaRepo names no supplier: nothing is refused, so a checkout keeps filing.
            Set-Content -LiteralPath (Join-Path $root '.anwisa/factory.json') -Value '{"pin": "0000000000000000000000000000000000000000"}' -Encoding utf8
            Test-AnwisaSupplierRepo -Repo $script:Supplier -RepoRoot $root | Should -BeFalse
            Set-Content -LiteralPath (Join-Path $root '.anwisa/factory.json') -Value '{"anwisaRepo": "  "}' -Encoding utf8
            Test-AnwisaSupplierRepo -Repo $script:Supplier -RepoRoot $root | Should -BeFalse
        }
        finally { Remove-Item -LiteralPath $root -Recurse -Force }
    }
    It "the issue-intake.ps1 CLI exits 1 for the supplier and never runs gh" {
        $dir = Join-Path ([IO.Path]::GetTempPath()) ('intake-cli-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $dir | Out-Null
        $marker = Join-Path $dir 'gh-was-called'
        if ($IsWindows) {
            $gh = Join-Path $dir 'gh.cmd'
            Set-Content -LiteralPath $gh -Value "@echo called> `"$marker`"`r`n@echo https://github.com/o/r/issues/5`r`n@exit /b 0"
        }
        else {
            $gh = Join-Path $dir 'gh.sh'
            Set-Content -LiteralPath $gh -Encoding ascii -Value "#!/bin/sh`necho called > '$marker'`necho https://github.com/o/r/issues/5`nexit 0"
            chmod +x $gh
        }
        try {
            $out = & pwsh -NoProfile -File (Join-Path $script:Root 'scripts/issue-intake.ps1') -Repo $script:Supplier -Title 't' -Body 'b' -Label type:process -GhPath $gh 2>&1 | Out-String
            $LASTEXITCODE | Should -Be 1
            $out | Should -Match 'issue-intake: refused - .*accepts no automatically filed issues or automated report comments on issues \(ADR-014\)'
            Test-Path -LiteralPath $marker | Should -BeFalse
        }
        finally { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue }
    }
    It "the filing pattern catches each way a workflow could file, and not the report" {
        foreach ($line in @(
                'gh api repos/${{ github.repository }}/issues -f title="red main" -f body=x',
                'gh api --method POST "repos/$REPO/issues" --input body.json',
                '          -F title=red',
                '          --raw-field "title=red"',
                'run: pwsh -c ". ./scripts/lib/issue-intake.ps1; New-IntakeIssue -Repo $R -Title t -Body b"',
                'pwsh ./scripts/issue-intake.ps1 -Title t',
                'gh issue create --title t --body b',
                'gh pr comment 5 --body x',
                'gh api repos/o/r/issues/5/comments -f body=x',
                'await github.rest.issues.create({')) {
            $line | Should -Match $script:Filing -Because $line
        }
        foreach ($line in @(
                'pwsh ./scripts/verify-findings-report.ps1 "$@"',
                'gh api repos/o/r/commits/$SHA/statuses',
                'gh pr view 5 --json mergeable',
                'gh api repos/o/r/issues/5/labels',
                '            /scripts/lib/issue-intake.ps1')) {
            $line | Should -Not -Match $script:Filing -Because $line
        }
    }
    It "no workflow of this repository files an issue or an issue comment" {
        $offenders = @($script:WorkflowLines | Where-Object { $_.Text -match $script:Filing } | ForEach-Object { "$($_.File):$($_.Line) $($_.Text.Trim())" })
        $offenders | Should -BeNullOrEmpty
    }
    It "the issue-write pattern catches quoted write and write-all" {
        foreach ($line in '  issues: write', "  issues: 'write'", '  issues: "write"  # labels', 'permissions: write-all', "    permissions: 'write-all'") {
            $line | Should -Match $script:IssueWrite -Because $line
        }
        foreach ($line in '  issues: read', '  pull-requests: write', 'permissions: read-all', '  statuses: write') {
            $line | Should -Not -Match $script:IssueWrite -Because $line
        }
    }
    It "only expedite.yml keeps issues: write, for the priority:expedite label" {
        $writers = @($script:WorkflowLines | Where-Object { $_.Text -match $script:IssueWrite } | ForEach-Object { $_.File } | Select-Object -Unique)
        $writers | Should -Be @('expedite.yml')
        $expedite = Get-Content -LiteralPath (Join-Path $script:Root 'scripts/expedite.ps1') -Raw -Encoding UTF8
        $expedite | Should -Match '(?s)function Add-ExpComment[^{]*\{\s*if \(Test-AnwisaSupplierRepo -Repo \$script:ExpRepo\)'
    }
}
