# Regression for scripts/non-code-findings-to-issue.ps1 and its wiring.
#
# Date checks, the run-time budget and a flaky test never make `main` red: one task per check.
# Pester + Mock over Invoke-Gh, same seam as daily-red-to-issue.tests.ps1.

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

Describe "scripts/non-code-findings-to-issue.ps1" {
    BeforeAll {
        $script:Scripts = Split-Path -Parent $PSScriptRoot
        . (Join-Path $script:Scripts "non-code-findings-to-issue.ps1")
        $script:RunUrl = "https://github.com/example/repo/actions/runs/1"

        function New-LogFile([string[]]$Lines) {
            $p = Join-Path ([System.IO.Path]::GetTempPath()) ("noncode-" + [guid]::NewGuid().ToString("N") + ".log")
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
        $script:CreateExit = 0
        Mock Invoke-Gh {
            param([string[]]$GhArgs)
            if ($GhArgs[1] -eq 'repos/example/repo/labels/found-by%3Aaudit') { return [pscustomobject]@{ ExitCode = 0; Output = '{"name":"found-by:audit"}'; StdErr = '' } }
            if ($GhArgs[0] -eq 'issue' -and $GhArgs[1] -eq 'list') {
                return [pscustomobject]@{ ExitCode = 0; Output = (ConvertTo-Json -InputObject @($script:OpenIssues) -Depth 5); StdErr = '' }
            }
            if ($GhArgs[0] -eq 'issue' -and $GhArgs[1] -eq 'comment') {
                $script:Commented.Add([pscustomobject]@{ Number = $GhArgs[2]; Body = $GhArgs[6] })
                return [pscustomobject]@{ ExitCode = 0; Output = ''; StdErr = '' }
            }
            if ($GhArgs[0] -eq 'issue' -and $GhArgs[1] -eq 'create') {
                $script:Created.Add([pscustomobject]@{ Args = $GhArgs })
                return [pscustomobject]@{ ExitCode = $script:CreateExit; Output = 'https://github.com/example/repo/issues/9999'; StdErr = 'boom' }
            }
            return [pscustomobject]@{ ExitCode = 1; Output = ''; StdErr = "unexpected gh $($GhArgs -join ' ')" }
        }
    }

    It "AC-1: a stale GOALS.md line becomes one finding keyed goals-check" {
        $f = Get-NonCodeFindings -Lines @("ok", "NONCODE-FINDING: goals-check | GOALS.md value is stale", "NONCODE-FINDING: goals-check | again")
        $f.Count | Should -Be 1
        $f["goals-check"] | Should -Be "GOALS.md value is stale"
    }

    It "AC-2: a budget overrun is a finding of its own" {
        $f = Get-NonCodeFindings -Lines @("NONCODE-FINDING: budget-total | over budget")
        @($f.Keys) | Should -Be @("budget-total")
    }

    It "a re-run-green test is a flaky finding" {
        $f = Get-NonCodeFindings -Lines @() -Flaky @("scripts/tests/a.tests.ps1")
        @($f.Keys) | Should -Be @("flaky:scripts/tests/a.tests.ps1")
    }

    It "no finding lines, no findings" {
        (Get-NonCodeFindings -Lines @("all checks passed")).Count | Should -Be 0
    }

    It "files no task on a log without findings" {
        $log = New-LogFile @("all checks passed")
        Invoke-NonCodeFindingsToIssue -LogPath $log -RunUrl $script:RunUrl -Repo "example/repo"
        $script:Created.Count | Should -Be 0
        $script:Commented.Count | Should -Be 0
    }

    It "AC-1/AC-2: files one task per distinct check, fingerprinted, without status labels" {
        $log = New-LogFile @("NONCODE-FINDING: goals-check | stale", "NONCODE-FINDING: goals-check | stale again", "NONCODE-FINDING: budget-total | slow")
        Invoke-NonCodeFindingsToIssue -LogPath $log -RunUrl $script:RunUrl -Repo "example/repo" -Labels @("type:defect", "area:ci")
        $script:Created.Count | Should -Be 2
        $a = $script:Created[0].Args
        $a[$a.IndexOf('--title') + 1] | Should -Match 'goals-check'
        @($a -like 'found-by:*') | Should -Be @('found-by:audit')
        ($a -join ' ') | Should -Not -Match 'status:'
        ($a -join ' ') | Should -Not -Match 'main-red'
    }

    It "a repeat of an open fingerprint is a comment, not a twin" {
        $script:OpenIssues = @([pscustomobject]@{ number = 77; url = "https://github.com/example/repo/issues/77"; body = "<!-- anwisa-intake-fingerprint: noncode:goals-check -->`nold" })
        $log = New-LogFile @("NONCODE-FINDING: goals-check | stale")
        Invoke-NonCodeFindingsToIssue -LogPath $log -RunUrl $script:RunUrl -Repo "example/repo"
        $script:Created.Count | Should -Be 0
        $script:Commented.Count | Should -Be 1
        $script:Commented[0].Number | Should -Be '77'
        $script:Commented[0].Body | Should -Match ([regex]::Escape($script:RunUrl))
    }

    It "a failed item of the red first log becomes a flaky task" {
        $strings = Get-Content -LiteralPath (Join-Path $script:Scripts "data/daily-red-strings.json") -Raw -Encoding UTF8 | ConvertFrom-Json
        $first = New-LogFile @(($strings.markerInfraTier + ":"), "  - publish-scan.tests.ps1", "next")
        Invoke-NonCodeFindingsToIssue -FlakyLogPath $first -RunUrl $script:RunUrl -Repo "example/repo"
        $script:Created.Count | Should -Be 1
        $a = $script:Created[0].Args
        $a[$a.IndexOf('--title') + 1] | Should -Match 'flaky:publish-scan\.tests\.ps1'
    }

    It "a red first log naming no item still files one unidentified flaky task" {
        $first = New-LogFile @("nothing recognisable")
        Invoke-NonCodeFindingsToIssue -FlakyLogPath $first -RunUrl $script:RunUrl -Repo "example/repo"
        $script:Created.Count | Should -Be 1
        $a = $script:Created[0].Args
        $a[$a.IndexOf('--title') + 1] | Should -Match 'flaky:unidentified failure'
    }

    It "<Name>: the flaky branch keeps -Repo, -RunUrl and -Labels of the caller" -ForEach @(
        @{ Name = '-Flaky'; Flaky = $true }
        @{ Name = '-FlakyLogPath'; Flaky = $false }
    ) {
        # Only an empty -Repo reaches the fallback; a game's task must land in the game.
        Mock Resolve-Repo { param([string]$Repo, [string]$StartDir) if ($Repo) { $Repo } else { 'fallback/supplier' } }
        $script:Bodies = [System.Collections.Generic.List[string]]::new()
        Mock Invoke-Gh {
            param([string[]]$GhArgs)
            if ($GhArgs[1] -eq 'repos/owner/game/labels/found-by%3Aaudit') { return [pscustomobject]@{ ExitCode = 0; Output = '{"name":"found-by:audit"}'; StdErr = '' } }
            if ($GhArgs[0] -eq 'issue' -and $GhArgs[1] -eq 'list') { return [pscustomobject]@{ ExitCode = 0; Output = '[]'; StdErr = '' } }
            if ($GhArgs[0] -eq 'issue' -and $GhArgs[1] -eq 'create') {
                $script:Created.Add([pscustomobject]@{ Args = $GhArgs })
                $script:Bodies.Add((Get-Content -LiteralPath $GhArgs[$GhArgs.IndexOf('--body-file') + 1] -Raw))
                return [pscustomobject]@{ ExitCode = 0; Output = 'https://github.com/owner/game/issues/5'; StdErr = '' }
            }
            return [pscustomobject]@{ ExitCode = 1; Output = ''; StdErr = 'not found' }
        }
        $call = @{ Repo = 'owner/game'; RunUrl = 'https://github.com/owner/game/actions/runs/7'; Labels = @('type:defect', 'area:ci') }
        if ($Flaky) { $call.Flaky = @('placed-enemies.tests.ps1') }
        else { $call.FlakyLogPath = New-LogFile @('PRODUCT TOOL TESTS FAILED:', '  - placed-enemies.tests.ps1') }
        Invoke-NonCodeFindingsToIssue @call
        $script:Created.Count | Should -Be 1
        $a = $script:Created[0].Args
        $a[$a.IndexOf('--repo') + 1] | Should -Be 'owner/game'
        $a[$a.IndexOf('--title') + 1] | Should -Match 'flaky:placed-enemies\.tests\.ps1'
        @(for ($i = 0; $i -lt $a.Count; $i++) { if ($a[$i] -eq '--label') { $a[$i + 1] } }) | Should -Be @('type:defect', 'area:ci', 'found-by:audit')
        $script:Bodies[0] | Should -Match ([regex]::Escape('- Run: https://github.com/owner/game/actions/runs/7'))
    }

    It "a comma-joined -Flaky, as pwsh -File binds it, files one task per file" {
        Invoke-NonCodeFindingsToIssue -Flaky 'a.tests.ps1,b.tests.ps1' -RunUrl $script:RunUrl -Repo "example/repo"
        $titles = @($script:Created | ForEach-Object { $_.Args[$_.Args.IndexOf('--title') + 1] })
        $titles.Count | Should -Be 2
        $titles[0] | Should -Match 'flaky:a\.tests\.ps1$'
        $titles[1] | Should -Match 'flaky:b\.tests\.ps1$'
    }

    It "throws when gh issue create fails" {
        $script:CreateExit = 1
        $log = New-LogFile @("NONCODE-FINDING: budget-total | slow")
        { Invoke-NonCodeFindingsToIssue -LogPath $log -RunUrl $script:RunUrl -Repo "example/repo" } | Should -Throw "*gh issue create failed*"
    }

    It "AC-3: verify.ps1 sends only -NonCode steps and the total budget to findings, the rest stays a failure" {
        $src = Get-Content -LiteralPath (Join-Path $script:Scripts "verify.ps1") -Raw -Encoding UTF8
        # goals/KR are retired: neither the code gate nor its finding leg remains.
        $src | Should -Not -Match 'goals-check\.ps1'
        $src | Should -Not -Match '-NonCode "goals-check"'
        $src | Should -Match 'NONCODE-FINDING: budget-total'
        $src | Should -Not -Match '\$failures \+= "verify\.ps1 \S+ \S+ \S+ \S+'
        $src | Should -Match '(?s)elseif \(\$outcome\.Failures\.Count -gt 0\) \{\s*\$script:failures \+= \$outcome\.Failures'
    }

    It "verify-main.yml: red only when the re-run on the same sha is red too; findings are reported, not filed" {
        $wf = Get-Content -LiteralPath (Join-Path (Split-Path -Parent $script:Scripts) ".github/workflows/verify-main.yml") -Raw -Encoding UTF8
        # A re-run that was not run (timed out, a gate failed) is red too.
        $wf | Should -Match "steps\.verify\.outcome == 'failure' && steps\.retry\.outcome != 'success'"
        # The supplier accepts no automatically filed issues (ADR-014): its non-code findings go to the log and the summary.
        $wf | Should -Not -Match 'non-code-findings-to-issue\.ps1'
        $wf | Should -Match 'verify-findings-report\.ps1'
    }
}
