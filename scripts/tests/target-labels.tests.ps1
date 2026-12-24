if ($PSVersionTable.PSVersion.Major -lt 7) {
    $pwsh7 = Get-Command pwsh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $pwsh7) { Write-Host "::error::pwsh (PowerShell 7) was not found on PATH." -ForegroundColor Red; exit 1 }
    $proc = Start-Process -FilePath $pwsh7.Source -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $PSCommandPath) -NoNewWindow -PassThru -Wait
    exit $proc.ExitCode
}

if (-not $env:ANWISA_PESTER_SELFRUN) {
    . (Join-Path $PSScriptRoot "helpers\invoke-pester-selfrun.ps1")
    Invoke-PesterSelfRunOrExit -ScriptPath $PSCommandPath
}

# The labels the harness sets in a target repo exist there; a gh failure is a finding, not silence.

Describe 'target repo labels' {
    BeforeAll {
        $script:Root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
        . (Join-Path $script:Root 'scripts\lib\gh.ps1')
        . (Join-Path $script:Root 'scripts\lib\target-labels.ps1')
        $script:Specs = @(Get-TargetRepoLabelSpecs)
    }

    It 'the dictionary lists waiting as a target-repo label' {
        $script:Specs.Name | Should -Contain 'waiting'
    }

    It 'the dictionary lists every label the harness sets in a target repo' {
        foreach ($n in 'status:next', 'status:backlog', 'status:in-progress', 'status:review', 'waiting', 'wave:0', 'main-red', 'improvement') {
            $script:Specs.Name | Should -Contain $n
        }
    }

    It 'creates only the missing labels' {
        $script:Calls = [System.Collections.Generic.List[string]]::new()
        Mock Invoke-Gh {
            $script:Calls.Add($GhArgs -join ' ')
            if ($GhArgs[1] -eq 'list') { return [pscustomobject]@{ ExitCode = 0; Output = '[{"name":"status:next"}]'; StdErr = '' } }
            [pscustomobject]@{ ExitCode = 0; Output = ''; StdErr = '' }
        }
        $made = Confirm-TargetRepoLabels -Repo 'o/r' -GhExe 'gh' -Specs @([pscustomobject]@{ Name = 'status:next'; Color = 'ededed'; Description = '' }, [pscustomobject]@{ Name = 'waiting'; Color = 'ededed'; Description = 'd' })
        $made | Should -Be @('waiting')
        @($script:Calls | Where-Object { $_ -like 'label create*' }).Count | Should -Be 1
    }

    It 'a label that cannot be created throws (never silent)' {
        Mock Invoke-Gh { if ($GhArgs[1] -eq 'list') { return [pscustomobject]@{ ExitCode = 0; Output = '[]'; StdErr = '' } }; [pscustomobject]@{ ExitCode = 1; Output = ''; StdErr = 'HTTP 403' } }
        { Confirm-TargetRepoLabels -Repo 'o/r' -GhExe 'gh' -Specs @([pscustomobject]@{ Name = 'waiting'; Color = 'ededed'; Description = '' }) } | Should -Throw '*waiting*could not be created*'
    }
}

Describe 'triage-apply gh failure' {
    BeforeAll {
        $script:Root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
        . (Join-Path $script:Root 'scripts\triage-apply.ps1') -Repo 'o/r' -DecisionFile 'x'
    }

    It 'a "label not found" answer fails that task, names a finding, and the next decision still runs' {
        $file = Join-Path ([System.IO.Path]::GetTempPath()) ("ta-" + [guid]::NewGuid().ToString('N') + '.json')
        Set-Content -LiteralPath $file -Value '[{"issue":1,"decision":"backlog","reason":"wait-until: 2026-10-09T00:00Z"},{"issue":2,"decision":"backlog","reason":"later"}]' -Encoding UTF8
        $script:Seen = [System.Collections.Generic.List[string]]::new()
        Mock Resolve-GhExe { 'gh' }
        Mock Confirm-TargetRepoLabels { @() }
        Mock Invoke-Gh {
            $a = $GhArgs
            $script:Seen.Add($a -join ' ')
            if ($a[0] -eq 'label') { return [pscustomobject]@{ ExitCode = 0; Output = '[{"name":"status:backlog"}]'; StdErr = '' } }
            if ($a[0] -eq 'issue' -and $a[1] -eq 'view') { return [pscustomobject]@{ ExitCode = 0; Output = '{"labels":[],"state":"OPEN","body":"","milestone":null,"createdAt":"2026-10-01T00:00:00Z"}'; StdErr = '' } }
            if ($a[0] -eq 'issue' -and $a[1] -eq 'edit' -and $a[2] -eq '1') { return [pscustomobject]@{ ExitCode = 1; Output = ''; StdErr = "'waiting' not found" } }
            [pscustomobject]@{ ExitCode = 0; Output = ''; StdErr = '' }
        }
        try {
            $out = & { $script:Code = Invoke-TriageApplyMain -Repo 'o/r' -DecisionFile $file } 6>&1 | Out-String
        }
        finally { Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue }
        $script:Code | Should -Be 1
        $out | Should -Match 'FAILED #1'
        $out | Should -Match "FINDING triage-apply-gh-failed\|o/r#1.*'waiting' not found"
        @($script:Seen | Where-Object { $_ -like 'issue edit 2 *' }).Count | Should -BeGreaterThan 0
    }
}
