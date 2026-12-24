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

# Failure classes. The shift summary reports downtime minutes per class, and worker.md keeps
# product/harness failures in the task while infrastructure/credentials failures are recorded for Sortie.

Describe 'worker.md preserves failure classes through Sortie' {
    It 'keeps product/harness in the task and records external failures for Sortie' {
        $worker = Get-Content -LiteralPath (Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'docs\roles\worker.md') -Raw
        $rule = [regex]::Match($worker, '(?ms)^- Failure class:.*?(?=^- |\z)').Value
        $rule | Should -Match 'product/harness failures stay in this task; never weaken a check'
        $rule | Should -Match 'infrastructure/credentials.*record the failing check, evidence and concrete resume'
        $rule | Should -Match '\.sortie/progress\.md'
        $rule | Should -Match '(?s)\.sortie/status.*`blocked` only when human\s+intervention is needed'
        $rule | Should -Not -Match 'external-blocker'
    }
}
