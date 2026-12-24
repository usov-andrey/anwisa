# Invoke-PesterSelfRunOrExit looked only at TotalCount/FailedCount, so
# a block whose Discovery failed (Pester: "Container failed") or whose BeforeAll failed at run time
# printed its green summary line and exited 0 while part of the file never ran.
# Each case runs the REAL helper (copied) against a throwaway Pester file.
. "$PSScriptRoot\_harness.ps1"

$root = Join-Path ([System.IO.Path]::GetTempPath()) "rfg-selfrun-container-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
$testsDir = Join-Path $root "scripts\tests"
$helpersDir = Join-Path $testsDir "helpers"
$libDir = Join-Path $root "scripts\lib"
New-Item -ItemType Directory -Force -Path $helpersDir | Out-Null
New-Item -ItemType Directory -Force -Path $libDir | Out-Null
Copy-Item -LiteralPath (Join-Path $script:RepoRoot "scripts\tests\helpers\invoke-pester-selfrun.ps1") -Destination (Join-Path $helpersDir "invoke-pester-selfrun.ps1")
Copy-Item -LiteralPath (Join-Path $script:RepoRoot "scripts\lib\gh-encoding.ps1") -Destination (Join-Path $libDir "gh-encoding.ps1")

$preamble = @'
if (-not $env:ANWISA_PESTER_SELFRUN) {
    . (Join-Path $PSScriptRoot "helpers\invoke-pester-selfrun.ps1")
    Invoke-PesterSelfRunOrExit -ScriptPath $PSCommandPath
}

'@
$utf8Bom = [System.Text.UTF8Encoding]::new($true)
# A block that throws during Discovery, after an It block was found. The throw is explicit: whether
# a construct such as a second BeforeAll in one block is a Discovery error depends on the Pester
# version (6.1.0 throws; 5.9.0 keeps the last one and stays green).
[System.IO.File]::WriteAllText((Join-Path $testsDir "discovery-error.tests.ps1"), $preamble + @'
Describe 'ok' { It 'passes' { $true | Should -BeTrue } }
Describe 'broken' {
    Context 'discovery error' {
        throw 'discovery failed'
        It 'never runs' { $true | Should -BeTrue }
    }
}
'@, $utf8Bom)
# Neighbour: BeforeAll throws at run time (not Discovery).
[System.IO.File]::WriteAllText((Join-Path $testsDir "failing-beforeall.tests.ps1"), $preamble + @'
Describe 'ok' { It 'passes' { $true | Should -BeTrue } }
Describe 'broken setup' {
    BeforeAll { throw 'setup failed' }
    It 'never runs' { $true | Should -BeTrue }
}
'@, $utf8Bom)
[System.IO.File]::WriteAllText((Join-Path $testsDir "clean.tests.ps1"), $preamble + @'
Describe 'ok' { It 'passes' { $true | Should -BeTrue } }
'@, $utf8Bom)
# Neighbour: a harness-based file (no Pester) with a top-level error must exit non-zero.
[System.IO.File]::WriteAllText((Join-Path $testsDir "harness-toplevel.tests.ps1"), ". '$($script:RepoRoot)\scripts\tests\_harness.ps1'`r`nthrow 'top-level failure'`r`nComplete-Tests`r`n", $utf8Bom)

function Invoke-Fixture([string]$Name) {
    $outFile = [System.IO.Path]::GetTempFileName()
    try {
        $proc = Start-Child "& '$(Join-Path $testsDir $Name)'" $outFile
        Wait-ChildBounded -Proc $proc -TimeoutSeconds 120 | Out-Null
        $proc.Refresh()
        return [pscustomobject]@{ Exit = $proc.ExitCode; Output = (Get-Content -LiteralPath $outFile -Encoding UTF8) -join "`n" }
    }
    finally {
        Remove-Item -LiteralPath $outFile -Force -ErrorAction SilentlyContinue
    }
}

try {
    Write-Case "a Discovery error in one block fails the file"
    $r = Invoke-Fixture "discovery-error.tests.ps1"
    Test-Case "exit is 1, not the old silent 0" ($r.Exit -eq 1) "exit $($r.Exit); output: $($r.Output)"
    Test-Case "the summary line reports at least one failure" ($r.Output -match '(?m)^\S+ \d+, \S+ [1-9]') "output: $($r.Output)"
    Test-Case "the output names the failed container" ($r.Output -match 'failed containers: [1-9]') "output: $($r.Output)"

    Write-Case "neighbour case: a BeforeAll failing at run time fails the file"
    $r = Invoke-Fixture "failing-beforeall.tests.ps1"
    Test-Case "exit is 1" ($r.Exit -eq 1) "exit $($r.Exit); output: $($r.Output)"
    Test-Case "the summary line reports at least one failure" ($r.Output -match '(?m)^\S+ \d+, \S+ [1-9]') "output: $($r.Output)"

    Write-Case "a clean file stays green"
    $r = Invoke-Fixture "clean.tests.ps1"
    Test-Case "exit is 0" ($r.Exit -eq 0) "exit $($r.Exit); output: $($r.Output)"
    Test-Case "the summary line counts one check and no failure" (($r.Output -match '(?m)^\S+ 1, \S+ \S+$') -and -not ($r.Output -match '(?m)^\S+ \d+, \S+ [1-9]')) "output: $($r.Output)"

    Write-Case "neighbour case: a harness-based file with a top-level error exits non-zero"
    $r = Invoke-Fixture "harness-toplevel.tests.ps1"
    Test-Case "exit is non-zero" ($r.Exit -ne 0) "exit $($r.Exit); output: $($r.Output)"
}
finally {
    Remove-Item -Recurse -Force -LiteralPath $root -ErrorAction SilentlyContinue
}

Complete-Tests
