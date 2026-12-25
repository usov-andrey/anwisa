# Regression for scripts/verify-findings-report.ps1: the findings of a verify run go to the run
# log and the job summary (ADR-014: this repository accepts no automatically filed issues), the
# script makes no GitHub call, and a report never changes the verdict (exit 0).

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

Describe "scripts/verify-findings-report.ps1" {
    BeforeAll {
        $script:Script = Join-Path (Split-Path -Parent $PSScriptRoot) "verify-findings-report.ps1"
        . $script:Script
        $script:S = Get-Content -LiteralPath (Join-Path (Split-Path -Parent $PSScriptRoot) "data/daily-red-strings.json") -Raw -Encoding UTF8 | ConvertFrom-Json
        $script:Utf8 = New-Object System.Text.UTF8Encoding $false
        $script:Red = @("start", ($script:S.markerInfraTier + ":"), "  - a.tests.ps1", "  - b.tests.ps1", "end")
        $script:NonCode = @("NONCODE-FINDING: goals-check | GOALS.md value is stale", "NONCODE-FINDING: budget-total | TOTAL over budget", "NONCODE-FINDING: goals-check | again")

        function New-TempDir {
            $d = Join-Path ([System.IO.Path]::GetTempPath()) ("findings-" + [guid]::NewGuid().ToString("N"))
            New-Item -ItemType Directory -Path $d | Out-Null
            return $d
        }
        function Invoke-Report([string[]]$Arguments) {
            $out = & pwsh -NoProfile -File $script:Script @Arguments 2>&1 | Out-String
            return [pscustomobject]@{ Exit = $LASTEXITCODE; Text = $out }
        }
    }

    It "lists each non-code check once, with its first detail" {
        $f = @(Get-VerifyFindings -Lines $script:NonCode)
        $f.Count | Should -Be 2
        $f[0].Kind | Should -Be 'non-code'
        $f[0].Item | Should -Be 'goals-check'
        $f[0].Detail | Should -Be 'GOALS.md value is stale'
        $f[1].Item | Should -Be 'budget-total'
    }

    It "a green run with no finding has none" {
        @(Get-VerifyFindings -Lines @("all checks passed")).Count | Should -Be 0
        @(Get-VerifyFindings -Lines @("all checks passed") -FlakyLines $null).Count | Should -Be 0
    }

    It "names the flaky test files of a first run that the re-run turned green" {
        $f = @(Get-VerifyFindings -Lines @() -FlakyLines $script:Red)
        @($f | ForEach-Object { "$($_.Kind):$($_.Item)" }) | Should -Be @('flaky:a.tests.ps1', 'flaky:b.tests.ps1')
        @(Get-VerifyFindings -Lines @() -FlakyLines @("no summary") | ForEach-Object { $_.Item }) | Should -Be @('unidentified failure')
    }

    It "lists the failed items of a red run, and an unidentified failure when the log names none" {
        @(Get-VerifyFindings -Lines $script:Red -Red | Where-Object Kind -eq 'failed' | ForEach-Object { $_.Item }) | Should -Be @('a.tests.ps1', 'b.tests.ps1')
        $killed = @(Get-VerifyFindings -Lines @("partial") -Red -TimedOut)
        @($killed | ForEach-Object { $_.Item }) | Should -Be @('unidentified failure')
        $killed[0].Detail | Should -Match 'step limit'
        # Without -Red the same log is no failure finding: the verdict is the workflow's, not the report's.
        @(Get-VerifyFindings -Lines $script:Red | Where-Object Kind -eq 'failed').Count | Should -Be 0
    }

    It "prints one line per finding and a warning annotation only for the findings that keep the run green" {
        $f = @(Get-VerifyFindings -Lines ($script:NonCode + $script:Red) -Red)
        $log = @(Format-VerifyFindingsLog -Title 'verify-main' -Findings $f)
        $log[0] | Should -Match '^verify-main findings \(4\), also in the job summary; this repository files no issue for them:$'
        $log | Should -Contain '  failed: a.tests.ps1 | red in this run'
        @($log | Where-Object { $_ -like '::warning::*' }).Count | Should -Be 2
        @(Format-VerifyFindingsLog -Title 'verify-main' -Findings @()) | Should -Be @('verify-main findings: none')
    }

    It "the job summary is a table that says why nothing was filed, and empty without findings" {
        $f = @([pscustomobject]@{ Kind = 'non-code'; Item = 'goals-check'; Detail = "a | b`nc" })
        $md = Format-VerifyFindingsSummary -Title 'verify-daily' -Findings $f -RunUrl 'https://example.invalid/run/1'
        $md | Should -Match '(?m)^### verify-daily findings$'
        $md | Should -Match 'This repository accepts no automatically filed issues'
        $md | Should -Match '(?m)^\| non-code \| `goals-check` \| a \\\| b c \|$'
        $md | Should -Match '(?m)^Run: https://example\.invalid/run/1$'
        Format-VerifyFindingsSummary -Title 'verify-daily' -Findings @() | Should -Be ''
    }

    It "end to end: a red log goes to stdout and is appended to the summary file, exit 0" {
        $d = New-TempDir
        try {
            $logPath = Join-Path $d 'verify-main.log'
            [System.IO.File]::WriteAllLines($logPath, ($script:NonCode + $script:Red), $script:Utf8)
            $summary = Join-Path $d 'summary.md'
            [System.IO.File]::WriteAllText($summary, "earlier step`n", $script:Utf8)
            $r = Invoke-Report @('-Title', 'verify-main', '-LogPath', $logPath, '-Red', '-RunUrl', 'u', '-SummaryPath', $summary)
            $r.Exit | Should -Be 0
            $r.Text | Should -Match 'failed: b\.tests\.ps1 \| red in this run'
            $r.Text | Should -Match '::warning::verify-main non-code finding: goals-check'
            $text = [System.IO.File]::ReadAllText($summary)
            $text | Should -Match '^earlier step\n### verify-main findings'
            $text | Should -Match '\| failed \| `a\.tests\.ps1` \| red in this run \|'
        }
        finally { Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It "end to end: missing logs are no error and no finding, and nothing is written to the summary" {
        $d = New-TempDir
        try {
            $r = Invoke-Report @('-LogPath', (Join-Path $d 'missing.log'), '-FlakyLogPath', (Join-Path $d 'missing-too.log'), '-SummaryPath', (Join-Path $d 'summary.md'))
            $r.Exit | Should -Be 0
            $r.Text | Should -Match 'verify findings: none'
            @(Get-ChildItem -LiteralPath $d).Count | Should -Be 0
        }
        finally { Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It "an unset summary path still prints the findings, exit 0" {
        $d = New-TempDir
        try {
            $logPath = Join-Path $d 'verify-main.log'
            [System.IO.File]::WriteAllLines($logPath, $script:Red, $script:Utf8)
            $out = Invoke-VerifyFindingsReportMain -Title 'verify-main' -LogPath $logPath -Red -SummaryPath '' 6>&1
            @($out)[-1] | Should -Be 0
            (@($out) -join "`n") | Should -Match 'failed: a\.tests\.ps1'
            @(Get-ChildItem -LiteralPath $d).Count | Should -Be 1
        }
        finally { Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It "end to end: -LogDir reads every lane log once, an item two lanes report is listed once, a log without verify.exit is a step-limit kill" {
        $d = New-TempDir
        try {
            foreach ($lane in 'verify-daily-log-main-1', 'verify-daily-log-template-2') {
                New-Item -ItemType Directory -Path (Join-Path $d $lane) | Out-Null
                [System.IO.File]::WriteAllLines((Join-Path $d "$lane/verify-daily.log"), @(($script:S.markerInfraTier + ":"), "  - a.tests.ps1", "end"), $script:Utf8)
            }
            [System.IO.File]::WriteAllText((Join-Path $d 'verify-daily-log-main-1/verify.exit'), "1")
            $lane = Read-VerifyLaneLogs -LogDir $d
            $lane.Count | Should -Be 2
            $lane.TimedOut | Should -BeTrue
            $summary = Join-Path $d 'summary.md'
            $r = Invoke-Report @('-Title', 'verify-daily', '-Red', '-LogDir', $d, '-SummaryPath', $summary)
            $r.Exit | Should -Be 0
            ([regex]::Matches($r.Text, 'failed: a\.tests\.ps1')).Count | Should -Be 1
            ([regex]::Matches([System.IO.File]::ReadAllText($summary), '\| failed \|')).Count | Should -Be 1
        }
        finally { Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It "refuses -LogPath with -LogDir (exit 2)" {
        $d = New-TempDir
        try { (Invoke-Report @('-LogPath', (Join-Path $d 'a.log'), '-LogDir', $d)).Exit | Should -Be 2 }
        finally { Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It "makes no GitHub call and loads no filing helper" {
        $code = (@(Get-Content -LiteralPath $script:Script -Encoding UTF8) | Where-Object { $_.TrimStart() -notmatch '^#' }) -join "`n"
        $code | Should -Not -Match 'Invoke-Gh|issue-intake|gh\.ps1|\bgh\s|GH_TOKEN|api\.github\.com'
    }
}
