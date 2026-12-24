# Regression for scripts/exec-bit-check.ps1.
#
# AC-8 requires the gate proved by a DELIBERATELY BROKEN MODE run, not by argument - this file
# builds a real, throwaway git repo under the lock root, commits an extensionless stand-in with
# a broken (100644) mode exactly the way the original stand-ins did on a Windows checkout (a fresh `git add`
# on Windows defaults new files to 100644; only an explicit `git update-index --chmod=+x`, or a
# POSIX filesystem's own x bit, makes a file 100755 - the same fact the original diagnosis
# names as why the defect was invisible locally on this project's day-to-day platform), then
# runs the gate against it and asserts red. It then fixes the SAME repo the way the original fix did the
# real one (`git update-index --chmod=+x`) and asserts green.

. "$PSScriptRoot\_harness.ps1"

$script:GateScript = Join-Path $script:RepoRoot "scripts\exec-bit-check.ps1"
$script:FixtureRoot = Join-Path $script:LockRoot "exec-bit-scratch"

function Resolve-GitExe {
    $cmd = Get-Command git -CommandType Application -ErrorAction Stop | Select-Object -First 1
    return $cmd.Source
}
$script:GitExe = Resolve-GitExe

function Invoke-Git([string]$repo, [string[]]$gitArgs) {
    $out = & $script:GitExe -C $repo @gitArgs 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "git $($gitArgs -join ' ') failed in ${repo}: $out"
    }
    return $out
}

# A fresh throwaway repo per case - one extensionless "stand-in" plus one ordinary .ps1 sibling
# (proves the extension filter, not just the mode check, is exercised).
function New-FixtureRepo([string]$name) {
    $repo = Join-Path $script:FixtureRoot $name
    New-Item -ItemType Directory -Force -Path $repo | Out-Null
    Invoke-Git $repo @("init", "-q") | Out-Null
    Invoke-Git $repo @("config", "user.email", "test@example.invalid") | Out-Null
    Invoke-Git $repo @("config", "user.name", "exec-bit-check tests") | Out-Null
    # Avoid the LF-vs-CRLF autocrlf warning git prints on `add`/`commit` on a Windows checkout
    # with core.autocrlf=true - PowerShell 5.1's $ErrorActionPreference = "Stop" turns that
    # warning line, once merged via 2>&1, into a terminating NativeCommandError (see
    # docs/roles/worker.md "Boundaries" for the general trap). Not needed for the mode this
    # fixture is actually testing.
    Invoke-Git $repo @("config", "core.autocrlf", "false") | Out-Null

    $helpers = Join-Path $repo "scripts\tests\helpers"
    New-Item -ItemType Directory -Force -Path $helpers | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $helpers "fake-thing"), "#!/bin/sh`necho ok`n", [System.Text.UTF8Encoding]::new($false))
    [System.IO.File]::WriteAllText((Join-Path $helpers "fake-thing.ps1"), "Write-Host 'ok'`n", [System.Text.UTF8Encoding]::new($false))
    return $repo
}

function Invoke-Gate([string]$repo, [string]$outName) {
    $outFile = Get-OutPath $outName
    $p = Start-Child "& '$script:GateScript' -RepoRoot '$repo'" $outFile
    $p.WaitForExit()
    $text = if (Test-Path $outFile) { Get-Content -LiteralPath $outFile -Raw -Encoding UTF8 } else { "" }
    return [pscustomobject]@{ ExitCode = $p.ExitCode; Output = $text }
}

Write-Case "AC-8: a deliberately broken mode (100644) on an extensionless stand-in is caught"

$repoRed = New-FixtureRepo "broken-mode"
Invoke-Git $repoRed @("add", "-A") | Out-Null
# On a Windows checkout a plain `git add` already defaults to 100644 (no POSIX x bit to carry
# over) - the exact mechanism the original diagnosis names. Forced explicitly here too so the fixture is not
# accidentally platform-dependent for the RED case.
Invoke-Git $repoRed @("update-index", "--chmod=-x", "scripts/tests/helpers/fake-thing") | Out-Null
Invoke-Git $repoRed @("commit", "-q", "-m", "broken mode fixture") | Out-Null

$modeRed = (Invoke-Git $repoRed @("ls-files", "-s", "scripts/tests/helpers/fake-thing")) -join ""
Test-Case "fixture setup actually produced mode 100644" ($modeRed -match '^100644') $modeRed

$resRed = Invoke-Gate $repoRed "exec-bit-red"
Test-Case "exit 1 on a 100644 extensionless stand-in" ($resRed.ExitCode -eq 1) $resRed.Output
Test-Case "the report names the offending path" ($resRed.Output -match 'fake-thing') $resRed.Output
Test-Case "the report names the actual mode" ($resRed.Output -match '100644') $resRed.Output
Test-Case "the report says the fix command" ($resRed.Output -match 'git update-index --chmod=\+x') $resRed.Output
Test-Case "the .ps1 sibling is not flagged (extension filter)" ($resRed.Output -notmatch 'fake-thing\.ps1') $resRed.Output

Write-Case "the fixed mode (100755) is green - same repo, same file, after the fix command"

Invoke-Git $repoRed @("update-index", "--chmod=+x", "scripts/tests/helpers/fake-thing") | Out-Null
Invoke-Git $repoRed @("commit", "-q", "-m", "fix mode") | Out-Null

$modeFixed = (Invoke-Git $repoRed @("ls-files", "-s", "scripts/tests/helpers/fake-thing")) -join ""
Test-Case "the fix command actually produced mode 100755" ($modeFixed -match '^100755') $modeFixed

$resGreen = Invoke-Gate $repoRed "exec-bit-green"
Test-Case "exit 0 once the stand-in is 100755" ($resGreen.ExitCode -eq 0) $resGreen.Output
Test-Case "clean run says so" ($resGreen.Output -match 'ok: every stand-in is mode 100755') $resGreen.Output

Write-Case "a healthy repo built straight to 100755 is green from the start"

$repoGreen = New-FixtureRepo "healthy"
Invoke-Git $repoGreen @("add", "-A") | Out-Null
Invoke-Git $repoGreen @("update-index", "--chmod=+x", "scripts/tests/helpers/fake-thing") | Out-Null
Invoke-Git $repoGreen @("commit", "-q", "-m", "healthy fixture") | Out-Null

$resHealthy = Invoke-Gate $repoGreen "exec-bit-healthy"
Test-Case "exit 0 on a repo with no broken mode" ($resHealthy.ExitCode -eq 0) $resHealthy.Output

Write-Case "a helpers directory with nothing tracked is a loud failure, not a silent pass"

$repoEmpty = Join-Path $script:FixtureRoot "empty"
New-Item -ItemType Directory -Force -Path (Join-Path $repoEmpty "scripts\tests\helpers") | Out-Null
Invoke-Git $repoEmpty @("init", "-q") | Out-Null
Invoke-Git $repoEmpty @("config", "user.email", "test@example.invalid") | Out-Null
Invoke-Git $repoEmpty @("config", "user.name", "exec-bit-check tests") | Out-Null

$resEmpty = Invoke-Gate $repoEmpty "exec-bit-empty"
Test-Case "does not exit 0 when nothing is tracked under helpers" ($resEmpty.ExitCode -ne 0) $resEmpty.Output

Complete-Tests
