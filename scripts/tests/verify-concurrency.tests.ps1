# Regression for the verify.yml concurrency group: a new run for a PR cancels
# the run still working on the PR's previous head, for pull_request AND workflow_dispatch alike.
#
# Measured 03.10: runs 37098853385 and 37095813305 (both workflow_dispatch) ended `cancelled` the
# moment the next run of the same PR started - the group already works; this pins its shape so a
# refactor cannot split the two events into different groups.

if ($PSVersionTable.PSVersion.Major -lt 7) {
    $pwsh7 = Get-Command pwsh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $pwsh7) {
        Write-Host "::error::pwsh (PowerShell 7) was not found on PATH"
        exit 1
    }
    $proc = Start-Process -FilePath $pwsh7.Source -ArgumentList @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $PSCommandPath) -NoNewWindow -PassThru -Wait
    exit $proc.ExitCode
}

if (-not $env:ANWISA_PESTER_SELFRUN) {
    . (Join-Path $PSScriptRoot "helpers\invoke-pester-selfrun.ps1")
    Invoke-PesterSelfRunOrExit -ScriptPath $PSCommandPath
}

Describe ".github/workflows/verify.yml concurrency" {
    BeforeAll {
        $root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
        $script:Code = Get-Content -Raw -LiteralPath (Join-Path $root ".github/workflows/verify.yml")
    }

    It "cancels the in-progress run of the same PR" {
        $script:Code | Should -Match '(?m)^concurrency:\s*\r?\n  group: [^\r\n]+\r?\n  cancel-in-progress: true\s*$'
    }

    It "puts pull_request and workflow_dispatch runs of one PR in the same group" {
        $script:Code | Should -Match '(?m)^  group: verify-\$\{\{ github\.event\.pull_request\.number \|\| inputs\.pr \}\}\s*$'
    }
}
