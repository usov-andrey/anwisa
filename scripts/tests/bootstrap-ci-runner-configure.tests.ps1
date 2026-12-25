# Regression for scripts/vps/bootstrap-ci-runner.sh's `configure_runner` step.
#
# The defect class: the script called config.sh without checking its exit code and fell through
# to svc.sh install/start, printing "bootstrap-ci-runner.sh done" with no FAIL line even when
# config.sh had refused outright. `--replace` only resolves a GitHub-side name conflict; it does
# nothing about the separate, purely LOCAL refusal config.sh applies whenever a `.runner` file
# already sits in the target directory ("Cannot configure the runner because it is already
# configured. To reconfigure the runner, run 'config.cmd remove' or './config.sh remove' first.").
#
# What this file proves, against the REAL `configure_runner` bash function - extracted verbatim
# out of the production script by marker lines, not reimplemented - run under bash with a fake
# `config.sh`/`sudo` on PATH, so no root, network or real GitHub runner registration is needed:
#   - a config.sh failure whose output says "already configured" is NOT a script failure:
#     configure_runner returns 0, and a NOTE line (not a FAIL line) explains why;
#   - any OTHER config.sh failure (simulated here as an invalid or expired token) IS a script
#     failure: configure_runner returns 1, and a FAIL line names the exit status;
#   - call site: running the real script's own `if ! configure_runner ...; then exit 1; fi` block
#     too (not just the function in isolation) proves the failure path stops the script before it
#     would reach svc.sh install/start.

. "$PSScriptRoot\_harness.ps1"

Initialize-TestLockRoot

$script:BashExe = Resolve-Bash
$script:ScriptPath = Join-Path $script:RepoRoot "scripts\vps\bootstrap-ci-runner.sh"
$script:ScriptText = Get-Content -LiteralPath $script:ScriptPath -Raw

# Pulls the `configure_runner() { ... }` function verbatim out of the real script, from its own
# definition line to the matching closing brace at column 0 (the function is written at top-level
# indentation, so its closing `}` is the first later line that is exactly "}"). Extracting the
# text, rather than trusting a hand-copied duplicate, makes this a regression test of the ACTUAL
# production code: a future edit to configure_runner's logic is exercised here automatically.
function Get-ConfigureRunnerFunctionText {
    $lines = $script:ScriptText -split "`r?`n"
    $startIdx = -1
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match '^configure_runner\(\) \{$') { $startIdx = $i; break }
    }
    if ($startIdx -lt 0) {
        throw "configure_runner() { ... } was not found in $script:ScriptPath - was it renamed or removed? (skill dev-process 1.4: a check that can't find its own target must fail loudly, not skip)"
    }
    $endIdx = -1
    for ($i = $startIdx + 1; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -eq '}') { $endIdx = $i; break }
    }
    if ($endIdx -lt 0) {
        throw "found configure_runner() { at line $($startIdx + 1) but no matching top-level closing brace - extraction is broken, not the function."
    }
    return ($lines[$startIdx..$endIdx] -join "`n")
}

# Pulls the call-site block: from the `if ! configure_runner "$runner_dir"; then` line through its
# matching `fi`, so the call-site cases below prove the REAL wiring (the function is called, and a
# failure exits before svc.sh) rather than just the function's own return value.
function Get-ConfigureRunnerCallSiteText {
    $lines = $script:ScriptText -split "`r?`n"
    $startIdx = -1
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match '^if ! configure_runner "\$runner_dir"; then$') { $startIdx = $i; break }
    }
    if ($startIdx -lt 0) {
        throw "the 'if ! configure_runner ...; then' call site was not found in $script:ScriptPath - was the exit-code check removed? (skill dev-process 1.4)"
    }
    $endIdx = -1
    for ($i = $startIdx + 1; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -eq 'fi') { $endIdx = $i; break }
    }
    if ($endIdx -lt 0) {
        throw "found the configure_runner call site at line $($startIdx + 1) but no matching top-level 'fi' - extraction is broken, not the call site."
    }
    return ($lines[$startIdx..$endIdx] -join "`n")
}

$script:ConfigureRunnerFunctionText = Get-ConfigureRunnerFunctionText
$script:ConfigureRunnerCallSiteText = Get-ConfigureRunnerCallSiteText

# Windows path -> the form bash.exe (Git for Windows) accepts as an argument or here-string
# literal: backslashes to forward slashes, `C:\` to `/c/`. On POSIX it is applied to an already
# POSIX path, and neither substitution can match there, so it is a safe no-op - one function, not
# two platform branches to keep in sync.
function ConvertTo-BashPath([string]$WinPath) {
    return ($WinPath -replace '\\', '/') -replace '^([A-Za-z]):', '/$1'
}

# Sets the executable bit with bash's own `chmod`, not .NET/PowerShell file attributes: fixture
# files written by Set-Content never get a POSIX exec bit. Git Bash on Windows runs a `#!` file
# without it, but real sudo on Linux reports a missing exec bit as "command not found", identical
# to a missing file, so a fixture without it would pass on one platform and fail on the other.
# Every fake script this file writes (the shared fake `sudo`, and each scenario's fake
# `config.sh`) needs this call.
function Set-BashExecutable([string]$Path) {
    & $script:BashExe -c ("chmod +x '{0}'" -f (ConvertTo-BashPath $Path))
    if ($LASTEXITCODE -ne 0) {
        throw "chmod +x failed for $Path (exit $LASTEXITCODE) - a fixture script without the exec bit makes real sudo skip it as 'command not found' instead of running this file's fake."
    }
}

$script:Fixture = Join-Path $script:LockRoot "bootstrap-ci-runner"
New-Item -ItemType Directory -Force -Path $script:Fixture | Out-Null

# A fake `sudo` that runs its arguments directly (dropping `-u <user>`): this suite needs no real
# privilege switch, only configure_runner's own decision logic. Placed on PATH ahead of any real
# `sudo` - critical on a Linux host where the `rfg` user of bootstrap-vps.sh exists, because a
# PATH miss there does not just fail cleanly, it lets the REAL `sudo -u rfg` run instead of this
# fake.
$script:FakeBinDir = Join-Path $script:Fixture "bin"
New-Item -ItemType Directory -Force -Path $script:FakeBinDir | Out-Null
$script:FakeSudoPath = Join-Path $script:FakeBinDir "sudo"
Set-Content -LiteralPath $script:FakeSudoPath -Value @'
#!/usr/bin/env bash
# Fake sudo for scripts/tests/bootstrap-ci-runner-configure.tests.ps1: drops a leading
# "-u <user>" pair, runs the rest of argv directly, no privilege switch involved.
if [ "$1" = "-u" ]; then
  shift 2
fi
exec "$@"
'@ -Encoding ascii -NoNewline
Set-BashExecutable $script:FakeSudoPath

# One fake `config.sh` per scenario, written into its own runner directory, so the SAME extracted
# configure_runner text exercises all three shapes.
function New-RunnerDirFixture {
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string]$Behavior)

    $dir = Join-Path $script:Fixture $Name
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $configShPath = Join-Path $dir "config.sh"
    $body = switch ($Behavior) {
        "success" {
            @'
#!/usr/bin/env bash
echo "Connected to GitHub"
echo "Runner successfully added"
echo "Settings Saved."
exit 0
'@
        }
        "already-configured" {
            # The message shape config.sh prints for a directory that already holds a registration.
            @'
#!/usr/bin/env bash
echo "Cannot configure the runner because it is already configured. To reconfigure the runner,"
echo "run 'config.cmd remove' or './config.sh remove' first." >&2
exit 1
'@
        }
        "other-failure" {
            @'
#!/usr/bin/env bash
echo "Http response code: NotFound from 'POST https://api.github.com/actions/runner-registration'"
echo "Response status code does not indicate success: 404 (Not Found)." >&2
exit 1
'@
        }
        default { throw "unknown Behavior: $Behavior" }
    }
    Set-Content -LiteralPath $configShPath -Value $body -Encoding ascii -NoNewline
    Set-BashExecutable $configShPath
    return $dir
}

# Runs the extracted configure_runner text (optionally with the real call-site block appended)
# against one runner-dir fixture, through bash, with the fake sudo/config.sh on PATH. Returns exit
# code + combined output. `set -uo pipefail` matches the real script's own header: a regression
# that makes configure_runner reference an unset variable fails here the same way it would in
# production.
function Invoke-ConfigureRunner {
    param(
        [Parameter(Mandatory)][string]$RunnerDir,
        [switch]$IncludeCallSite
    )

    $wrapperPath = Join-Path $script:Fixture ("wrapper-" + [guid]::NewGuid().ToString('N').Substring(0, 8) + ".sh")
    $callSite = if ($IncludeCallSite) { $script:ConfigureRunnerCallSiteText } else { 'configure_runner "$runner_dir"; exit $?' }
    $bashRunnerDir = ConvertTo-BashPath $RunnerDir
    $bashFakeBinDir = ConvertTo-BashPath $script:FakeBinDir
    # PATH is exported inside the child script, never through this process's $env:PATH: test files
    # can run in parallel runspaces of one process, where $env:PATH is shared state.
    $script = @"
#!/usr/bin/env bash
set -uo pipefail
export PATH="${bashFakeBinDir}:`$PATH"
REPO_URL="https://github.com/example-owner/example-repo"
RUNNER_TOKEN="fake-token"
RUNNER_NAME="example-runner-01"
runner_dir="$bashRunnerDir"

$script:ConfigureRunnerFunctionText

$callSite
"@
    Set-Content -LiteralPath $wrapperPath -Value $script -Encoding ascii

    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $script:BashExe
        $psi.ArgumentList.Add($wrapperPath)
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.CreateNoWindow = $true
        $proc = [System.Diagnostics.Process]::Start($psi)
        $stdout = $proc.StandardOutput.ReadToEnd()
        $stderr = $proc.StandardError.ReadToEnd()
        $proc.WaitForExit()
        return [pscustomobject]@{ ExitCode = $proc.ExitCode; Stdout = $stdout; Stderr = $stderr; Combined = "$stdout`n$stderr" }
    }
    finally {
        Remove-Item -LiteralPath $wrapperPath -Force -ErrorAction SilentlyContinue
    }
}

# --- "already configured" is not a failure ---------------------------------------------------

Write-Case "configure_runner: config.sh reporting 'already configured' returns 0 (not a failure)"
$dir1 = New-RunnerDirFixture -Name "already-configured" -Behavior "already-configured"
$r1 = Invoke-ConfigureRunner -RunnerDir $dir1
Test-Case "exit 0" ($r1.ExitCode -eq 0) $r1.Combined
Test-Case "logs a conscious NOTE, not silence" ($r1.Combined -match "NOTE:.*already configured") $r1.Combined
Test-Case "names the RUNNER_NAME being reused" ($r1.Combined -match "example-runner-01") $r1.Combined
Test-Case "no FAIL line" ($r1.Combined -notmatch "FAIL:") $r1.Combined

Write-Case "configure_runner: a fresh, successful config.sh run returns 0 with no NOTE/FAIL"
$dir2 = New-RunnerDirFixture -Name "success" -Behavior "success"
$r2 = Invoke-ConfigureRunner -RunnerDir $dir2
Test-Case "exit 0" ($r2.ExitCode -eq 0) $r2.Combined
Test-Case "no NOTE line (this was not an 'already configured' reuse)" ($r2.Combined -notmatch "NOTE:") $r2.Combined
Test-Case "no FAIL line" ($r2.Combined -notmatch "FAIL:") $r2.Combined

# --- any other config.sh failure is a real failure -------------------------------------------

Write-Case "configure_runner: a non-'already configured' config.sh failure (simulated: bad token / 404) returns 1"
$dir3 = New-RunnerDirFixture -Name "other-failure" -Behavior "other-failure"
$r3 = Invoke-ConfigureRunner -RunnerDir $dir3
Test-Case "exit 1 (a failed registration is not silently continued)" ($r3.ExitCode -eq 1) $r3.Combined
Test-Case "FAIL line names the exit status" ($r3.Combined -match "FAIL: config\.sh exited") $r3.Combined
Test-Case "no false 'already configured' NOTE" ($r3.Combined -notmatch "NOTE:") $r3.Combined

# --- call site: the failure stops the script before svc.sh -------------------------------------

Write-Case "call site: 'already configured' does not exit the script (script keeps running toward svc.sh)"
$dir4 = New-RunnerDirFixture -Name "callsite-already-configured" -Behavior "already-configured"
$r4 = Invoke-ConfigureRunner -RunnerDir $dir4 -IncludeCallSite
Test-Case "exit 0 (script did not stop - configure_runner's own return 0 let it continue)" ($r4.ExitCode -eq 0) $r4.Combined

Write-Case "call site: any other config.sh failure exits the script BEFORE reaching svc.sh install/start"
$dir5 = New-RunnerDirFixture -Name "callsite-other-failure" -Behavior "other-failure"
$r5 = Invoke-ConfigureRunner -RunnerDir $dir5 -IncludeCallSite
Test-Case "script exits 1 (it does not fall through to svc.sh install/start)" ($r5.ExitCode -eq 1) $r5.Combined
Test-Case "prints the FINISHED WITH FAILURES marker at the call site itself, not just at the very end of the file" ($r5.Combined -match "FINISHED WITH FAILURES") $r5.Combined

Complete-Tests
