# Each template test file runs its fixtures in its own scratch directory.
. "$PSScriptRoot\_harness.ps1"
. (Join-Path $script:RepoRoot 'scripts/lib/fixture-process-guard.ps1')
$script:TemplatePython = (Get-Command python3 -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
$script:TemplateTemp = Join-Path $script:LockRoot 'tmp'
New-Item -ItemType Directory -Path $script:TemplateTemp -Force | Out-Null

function Invoke-TemplateFixture([string]$File, [string]$Name) {
    $savedTmpDir = $env:TMPDIR
    $exitCode = 'unknown'
    $elapsed = [Diagnostics.Stopwatch]::StartNew()
    Write-Host "template fixture: starting $Name at $([DateTime]::UtcNow.ToString('o'))"
    try {
        $env:TMPDIR = $script:TemplateTemp
        $output = & $script:TemplatePython -B (Join-Path $PSScriptRoot "fixtures/anwisa-template/$File") $script:RepoRoot 2>&1 | Out-String
        $exitCode = $LASTEXITCODE
        Test-Case $Name ($exitCode -eq 0) $output
    }
    finally {
        $env:TMPDIR = $savedTmpDir
        $seconds = $elapsed.Elapsed.TotalSeconds.ToString('F2', [Globalization.CultureInfo]::InvariantCulture)
        Write-Host "template fixture: $Name seconds=$seconds exit=$exitCode at $([DateTime]::UtcNow.ToString('o'))"
    }
}

function Complete-TemplateFixtures {
    try { $leaked = @(Stop-ProcessesUnderPath -Path $script:TemplateTemp) } catch { $leaked = @($_.Exception.Message) }
    Test-Case 'no fixture process outlives the run' ($leaked.Count -eq 0) ("still running from ${script:TemplateTemp}, now stopped:`n" + ($leaked -join "`n"))
    Complete-Tests
}
