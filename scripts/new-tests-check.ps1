# Authoring gate for tests: a PR whose diff adds or changes test files must
# carry a filled "New tests" section (Russian heading) in its body, answering the four questions
# for each such file. The "no tests added" answer does not satisfy the gate when the diff does
# touch a test file.
#
# Which files are tests and when the section is filled is the one rule in
# lib/new-tests-rule.ps1, shared with pr-body-check.ps1. This script keeps the required
# rule-answer-check context and its own PR reads; it holds no second copy of the rule.
#
# Exit codes: 0 - no test file changed, or the section is filled; 1 - section missing/unfilled;
# 2 - usage/config error (a failed `gh` call is a failure, not a pass).

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [int]$PRNumber,
    [string]$Repo,
    [string]$GhPath
)

$ErrorActionPreference = "Stop"

$root = Split-Path -Parent $PSScriptRoot

. "$PSScriptRoot\lib\gh-encoding.ps1"
. "$PSScriptRoot\lib\gh.ps1"
. "$PSScriptRoot\lib\new-tests-rule.ps1"

function Invoke-NewTestsCheckMain {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [int]$PRNumber,
        [string]$Repo,
        [string]$GhPath
    )

    try {
        Set-GhOutputEncoding
        $script:GhExe = Resolve-GhExe -GhPath $GhPath
        $script:Repo = Resolve-Repo -Repo $Repo -StartDir $root

        $prResult = Invoke-Gh -GhExe $script:GhExe -GhArgs @("pr", "view", "$PRNumber", "--repo", $script:Repo, "--json", "body")
        if ($prResult.ExitCode -ne 0) {
            throw "gh pr view #$PRNumber failed: $($prResult.Output) $($prResult.StdErr)"
        }
        $prData = $prResult.Output | ConvertFrom-Json

        $filesResult = Invoke-Gh -GhExe $script:GhExe -GhArgs @("api", "repos/$script:Repo/pulls/$PRNumber/files", "--paginate")
        if ($filesResult.ExitCode -ne 0) {
            throw "gh api repos/$script:Repo/pulls/$PRNumber/files failed: $($filesResult.Output) $($filesResult.StdErr)"
        }
        $filesData = @($filesResult.Output | ConvertFrom-Json | ForEach-Object { $_ })

        $testFiles = @($filesData | Where-Object { $_.status -ne "removed" -and (Test-NewTestsFilePath $_.filename) } |
            ForEach-Object { $_.filename })

        if ($testFiles.Count -eq 0) {
            Write-Host "OK: PR #$PRNumber adds or changes no test file - new-tests-check does not apply." -ForegroundColor Green
            return 0
        }

        $problem = Get-NewTestsSectionProblem $prData.body $testFiles
        if ($null -eq $problem) {
            Write-Host "OK: PR #$PRNumber changes $($testFiles.Count) test file(s) and answers for each." -ForegroundColor Green
            return 0
        }

        Write-Host ""
        Write-Host "::error::new-tests-check [new-tests]: PR #$PRNumber changes test files ($($testFiles -join ', ')): $problem" -ForegroundColor Red
        return 1
    }
    catch {
        Write-Host ""
        Write-Host "new-tests-check.ps1 failed: $($_.Exception.Message)" -ForegroundColor Red
        return 2
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    exit (Invoke-NewTestsCheckMain -PRNumber $PRNumber -Repo $Repo -GhPath $GhPath)
}
