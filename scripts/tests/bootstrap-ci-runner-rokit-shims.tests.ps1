# Regression for scripts/vps/bootstrap-ci-runner.sh's "rokit-managed tools" step.
#
# The defect class: installing rokit's own shim binary under /usr/local/bin/<tool> for each of
# rojo/selene/stylua/luau-lsp/lune. All five tools share ONE shim binary (byte-identical to
# /usr/local/bin/rokit itself) that resolves a version from a rokit.toml reachable from cwd; with
# none reachable it falls back to a bare PATH search for its own name. `sudo` resets PATH to
# secure_path, which puts /usr/local/bin first, so `sudo -u rfg rojo --version` run from ANY cwd
# without a rokit.toml found the shim COPY at /usr/local/bin/rojo, and that copy execs itself via
# the same PATH search - forever: thousands of recursive processes within minutes, host out of
# memory.
#
# What this file proves, against the REAL "rokit-managed tools" block - extracted verbatim out of
# the production script by marker lines, not reimplemented - run under bash with a fake
# `sudo`/`rokit`/`timeout` on PATH (real `git`, cloning a throwaway local-only repo - see
# New-RokitTomlSourceRepo for why `git` itself is not faked), so no root, network, or real
# rokit/GitHub access is needed:
#   - after the block runs, the five files it installs under a fixture INSTALL_BIN_DIR (standing
#     in for /usr/local/bin) have five DIFFERENT md5sums, and none of them equals a fixture
#     "rokit" binary's md5sum;
#   - functional, not just structural: invoking each installed file through the SAME
#     `sudo -u rfg <tool> --version` shape, from a cwd that has NO rokit.toml - the condition that
#     triggers the recursion - prints a version and exits, with no self-recursion. The fake
#     `rokit` shim falls back to a bare PATH self-lookup when no manifest is reachable, so a
#     reintroduced shim-copy install reproduces the real recursion inside this test, bounded by
#     `timeout` so a regression fails an assertion instead of hanging CI;
#   - class check: none of the five installed files is a copy of the fake rokit shim;
#   - the SKIP branch (clone failed) moves stale raw shim copies aside and keeps this script's own
#     wrappers, in the current and in the earlier marker form.

. "$PSScriptRoot\_harness.ps1"

Initialize-TestLockRoot

$script:BashExe = Resolve-Bash
$script:ScriptPath = Join-Path $script:RepoRoot "scripts\vps\bootstrap-ci-runner.sh"
$script:ScriptText = Get-Content -LiteralPath $script:ScriptPath -Raw

# Pulls the "rokit-managed tools" block verbatim out of the real script, from its own
# section-header echo through the `rm -rf "$tmp_repo"` line that closes it - the same "extract by
# marker, don't reimplement" approach bootstrap-ci-runner-configure.tests.ps1 uses for
# `configure_runner`, applied to a block that is not wrapped in a bash function.
function Get-RokitToolsBlockText {
    $lines = $script:ScriptText -split "`r?`n"
    $startIdx = -1
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -eq 'echo "== rokit-managed tools (rojo/selene/stylua/luau-lsp/lune) =="') { $startIdx = $i; break }
    }
    if ($startIdx -lt 0) {
        throw "the 'rokit-managed tools' section header was not found in $script:ScriptPath - was it renamed or removed? (skill dev-process 1.4: a check that can't find its own target must fail loudly, not skip)"
    }
    $endIdx = -1
    for ($i = $startIdx + 1; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -eq 'rm -rf "$tmp_repo"') { $endIdx = $i; break }
    }
    if ($endIdx -lt 0) {
        throw "found the 'rokit-managed tools' section at line $($startIdx + 1) but no matching 'rm -rf `"`$tmp_repo`"' - extraction is broken, not the block."
    }
    return ($lines[$startIdx..$endIdx] -join "`n")
}

$script:RokitToolsBlockText = Get-RokitToolsBlockText

# Windows path -> POSIX form bash.exe accepts (same helper as bootstrap-ci-runner-configure.tests.ps1;
# duplicated rather than shared, matching that file's convention of being self-contained).
function ConvertTo-BashPath([string]$WinPath) {
    return ($WinPath -replace '\\', '/') -replace '^([A-Za-z]):', '/$1'
}

function Set-BashExecutable([string]$Path) {
    & $script:BashExe -c ("chmod +x '{0}'" -f (ConvertTo-BashPath $Path))
    if ($LASTEXITCODE -ne 0) {
        throw "chmod +x failed for $Path (exit $LASTEXITCODE) - a fixture script without the exec bit would silently 'command not found' on real Linux sudo, masking what this file means to prove."
    }
}

$script:Fixture = Join-Path $script:LockRoot "bootstrap-ci-runner-rokit-shims"
New-Item -ItemType Directory -Force -Path $script:Fixture | Out-Null

# Every tool this test invokes must resolve to a file THIS fixture wrote, never to anything
# already on the host. A persistent self-hosted host can carry real wrappers at the production
# defaults (/usr/local/bin and /home/rfg/.rokit/bin) that point at real rojo/selene/stylua/
# luau-lsp/lune binaries. If a fixture file is not found first on PATH (a real bug in the block,
# or a filesystem-visibility race), silently falling through to the real tool would mask it: a
# real `luau-lsp --version` prints a bare version while `exit 0` looks the same either way.
# Stripping the two production default directories (never part of a fixture path, which always
# lives under the OS temp dir) from the PATH the subprocesses get makes a missing fixture file
# fail as "command not found", not as a wrong-tool pass.
function Get-IsolatedAmbientPath {
    $riskyDirs = @('/usr/local/bin', '/home/rfg/.rokit/bin') | ForEach-Object { $_.TrimEnd('/') }
    return (($env:PATH -split [regex]::Escape([System.IO.Path]::PathSeparator)) |
        Where-Object { $_ -and ($riskyDirs -notcontains $_.TrimEnd('/').Replace('\', '/')) }) -join [System.IO.Path]::PathSeparator
}

# bash-syntax (':'-separated, POSIX-form directories) version of Get-IsolatedAmbientPath, for an
# `export PATH=...` line INSIDE a generated bash script or command - never through this process's
# own $env:PATH. scripts/tests/run-tests.ps1 runs test files in PowerShell 7's in-process runspace
# pool (`ForEach-Object -Parallel`), so concurrently running files share ONE OS process, and
# environment variables ($env:PATH included) are process-wide. Mutating $env:PATH, launching the
# child and restoring it races every other file that does the same: a sibling runspace can
# clobber it between this file setting it and Process.Start() reading it, and the child loses the
# fake sudo/rokit. Composing PATH into the child's own script or command text touches only that
# child, and avoids StartInfo.EnvironmentVariables/.Environment entirely (see Start-Child in
# _harness.ps1: touching either dictionary crashes in a sandbox that has both "Path" and "PATH").
#
# The ambient Windows PATH does not always contain Git for Windows' own /usr/bin (mktemp, cat,
# rm live there, not in Git\bin). Because the child script REPLACES PATH wholesale, a host whose
# ambient PATH lacks it would see "mktemp: command not found" inside the extracted block, take the
# SKIP branch and install nothing. Appending bash's own /usr/bin:/bin LAST (every fixture fake and
# the ambient order still win) makes coreutils resolution machine-independent without letting a
# real tool shadow a fake.
function Get-IsolatedAmbientPathForBash {
    $dirs = @((Get-IsolatedAmbientPath) -split [regex]::Escape([System.IO.Path]::PathSeparator) |
        Where-Object { $_ } | ForEach-Object { ConvertTo-BashPath $_ })
    foreach ($d in @('/usr/bin', '/bin')) { if ($dirs -notcontains $d) { $dirs += $d } }
    return $dirs -join ':'
}

# The one place that composes the exported PATH order - fakes first, then the real bash dir, then
# the isolated ambient PATH - so the order is asserted once (below) and both export sites cannot
# drift apart.
function Get-ExportedBashPath {
    param([string[]]$LeadingDirs = @())
    $ownBin = ConvertTo-BashPath (Split-Path -Parent $script:BashExe)
    return (@($LeadingDirs) + @($ownBin, (Get-IsolatedAmbientPathForBash))) -join ':'
}

$script:FakeBinDir = Join-Path $script:Fixture "bin"
New-Item -ItemType Directory -Force -Path $script:FakeBinDir | Out-Null

# Fake `sudo`: drops a leading "-u <user>" pair and a leading "-H" (the "== versions ==" probe
# uses `sudo -u rfg -H`), runs the rest of argv directly. Same reasoning as
# bootstrap-ci-runner-configure.tests.ps1's fake sudo: it must come first on PATH, ahead of any
# real sudo.
$script:FakeSudoPath = Join-Path $script:FakeBinDir "sudo"
Set-Content -LiteralPath $script:FakeSudoPath -Value @'
#!/usr/bin/env bash
# Fake sudo for scripts/tests/bootstrap-ci-runner-rokit-shims.tests.ps1.
while [ "$1" = "-u" ] || [ "$1" = "-H" ]; do
  if [ "$1" = "-u" ]; then shift 2; else shift; fi
done
exec "$@"
'@ -Encoding ascii -NoNewline
Set-BashExecutable $script:FakeSudoPath

# Fake `timeout`. Git Bash's own /mingw64/bin and /usr/bin (re-prepended ahead of anything
# exported here - see the `git` comment below) have no `timeout`, so the lookup can fall through
# to Windows' native C:\Windows\System32\timeout.exe, a different program ("TIMEOUT /T <seconds>")
# that rejects `timeout 10 sudo ...` with "Invalid syntax" before the command under test runs -
# silently defeating the recursion this file reproduces. This stand-in only runs the rest of argv
# and, if it is still alive after $1 seconds, kills the one PID it tracks. On Linux a genuine
# `exec` keeps that PID for the whole recursion, so this (like GNU timeout) ends it. On Windows
# Git Bash's `exec` emulation replaces that PID with a new descendant almost at once and the
# `wait` returns right after - this does not chase the descendant; Stop-ProcessesByRunMarker's
# marker sweep (below) finds it independently of this PID.
#
# The watcher subshell's own stdin/stdout/stderr go to /dev/null before it is backgrounded: its
# `sleep` would otherwise inherit this script's stdout/stderr pipes and, surviving the kill of the
# subshell, hold both pipe write ends open for up to $secs more seconds, so the bounded read in
# Invoke-InstalledTool would report "<output not captured: ...>" for a command that had finished.
$script:FakeTimeoutPath = Join-Path $script:FakeBinDir "timeout"
Set-Content -LiteralPath $script:FakeTimeoutPath -Value @'
#!/usr/bin/env bash
# Fake timeout for scripts/tests/bootstrap-ci-runner-rokit-shims.tests.ps1.
secs="$1"
shift
"$@" &
cmd_pid=$!
( sleep "$secs"; kill -9 "$cmd_pid" 2>/dev/null ) </dev/null >/dev/null 2>&1 &
watcher_pid=$!
wait "$cmd_pid" 2>/dev/null
status=$?
kill -9 "$watcher_pid" 2>/dev/null
wait "$watcher_pid" 2>/dev/null
exit "$status"
'@ -Encoding ascii -NoNewline
Set-BashExecutable $script:FakeTimeoutPath

# NOT a fake `git`: the real one clones a real throwaway, local-only repo instead of reaching the
# network. A fake `git` in $script:FakeBinDir does not work on Windows: Git for Windows' bash.exe
# re-prepends its own /mingw64/bin (and /usr/bin) ahead of anything a caller puts on PATH
# (neither --noprofile --norc nor MSYS2_PATH_TYPE=inherit changes this), so a same-named fake can
# never outrank the real /mingw64/bin/git - unlike `sudo` and `rokit`, which have no same-named
# real binary on that PATH. Real git cloning a real local repo sidesteps the problem and is real
# git behavior, not a hand-rolled stand-in.
function New-RokitTomlSourceRepo {
    param([Parameter(Mandatory)][string]$Name)

    $dir = Join-Path $script:Fixture "source-repo-$Name"
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    Set-Content -LiteralPath (Join-Path $dir "rokit.toml") -Value @'
[tools]
rojo = "rojo-rbx/rojo@7.4.1"
selene = "Kampfkarren/selene@0.27.1"
stylua = "JohnnyMorganz/StyLua@0.20.0"
luau-lsp = "JohnnyMorganz/luau-lsp@1.35.0"
lune = "lune-org/lune@0.8.9"
'@ -Encoding ascii -NoNewline
    $bashDir = ConvertTo-BashPath $dir
    & $script:BashExe -c "cd '$bashDir' && git init -q && git add -A && git -c user.email=test@example.com -c user.name=test commit -q -m init"
    if ($LASTEXITCODE -ne 0) {
        throw "New-RokitTomlSourceRepo: git init/commit failed in $dir (exit $LASTEXITCODE) - the fixture source repo this test clones from could not be built."
    }
    return $dir
}

# Fake `rokit`: stands in for BOTH the CLI's `install --no-trust-check` step and the shim binary
# it produces, mirroring production, where the installed shim files are byte-identical to rokit.
#
# `install --no-trust-check`: writes ONE shared shim file under $RFG_HOME_DIR/.rokit/bin/<tool>
# for all five tools - identical to each other and to the fixture "rokit" binary this test drops
# at $INSTALL_BIN_DIR/rokit.
#
# Invoked as a TOOL NAME (argv[0]'s basename - the shape both a shim copy on PATH and the wrapper's
# own `exec "$src" "$@"` use): looks for rokit.toml in cwd. Found -> prints a fake version line and
# exits 0 (the manifest-driven path). NOT found -> the real shim's fallback: a bare PATH search for
# its own basename, `exec "$(basename "$0")"`. If that resolves back to itself (a stale copy on
# PATH, i.e. a reintroduced shim-copy install), this recurses like the real defect, bounded only
# by the `timeout` each test case wraps the invocation in.
$script:RokitShimPath = Join-Path $script:FakeBinDir "rokit"
Set-Content -LiteralPath $script:RokitShimPath -Value @'
#!/usr/bin/env bash
# Fake rokit for scripts/tests/bootstrap-ci-runner-rokit-shims.tests.ps1 - stands in for both the
# `rokit install` CLI step and the shim binary it manages (see this file's header for why one
# script plays both parts, matching production: all five tool names AND `rokit` itself are
# byte-identical there too).
self="$(basename "$0")"
if [ "$self" = "rokit" ] && [ "$1" = "install" ]; then
  mkdir -p "$RFG_HOME_DIR_FOR_FAKE/.rokit/bin"
  for tool in rojo selene stylua luau-lsp lune; do
    cp "$0" "$RFG_HOME_DIR_FOR_FAKE/.rokit/bin/$tool"
    chmod +x "$RFG_HOME_DIR_FOR_FAKE/.rokit/bin/$tool"
  done
  exit 0
fi
if [ -f "rokit.toml" ]; then
  echo "$self 0.0.0-fake (manifest-driven, no recursion)"
  exit 0
fi
# No manifest reachable from cwd: reproduce the real shim's fallback - a bare PATH search for its
# own name. If the caller's PATH resolves that name back to a stale copy of THIS SAME fake (the
# regression this file exists to catch), this recurses like the real defect.
exec "$self" "$@"
'@ -Encoding ascii -NoNewline
Set-BashExecutable $script:RokitShimPath

# A fixture "rokit" binary at INSTALL_BIN_DIR, standing in for the earlier "rokit (system-wide)"
# section's `install -m 755 "$tmp/rokit" /usr/local/bin/rokit` (not part of the extracted block;
# the md5sum case compares the five installed tool files against it). Byte-identical to the fake
# rokit shim above, as in production.
function New-RokitToolsFixture {
    param([Parameter(Mandatory)][string]$Name)

    $dir = Join-Path $script:Fixture $Name
    $rfgHome = Join-Path $dir "home-rfg"
    $installBin = Join-Path $dir "install-bin"
    New-Item -ItemType Directory -Force -Path $rfgHome, $installBin | Out-Null
    Copy-Item -LiteralPath $script:RokitShimPath -Destination (Join-Path $installBin "rokit")
    Set-BashExecutable (Join-Path $installBin "rokit")
    return [pscustomobject]@{ Dir = $dir; RfgHome = $rfgHome; InstallBin = $installBin }
}

# Runs the extracted "rokit-managed tools" block through bash, with RFG_HOME_DIR/INSTALL_BIN_DIR
# pointed at the fixture (the script's overridable roots make this possible without touching the
# real /home/rfg or /usr/local/bin), REPO_URL pointed at a real local-only git repo (or, for
# -CloneShouldFail, a path nothing was ever committed to - real git then fails like a real network
# or credentials failure would), and the fake sudo/rokit ahead of anything real on PATH.
function Invoke-RokitToolsBlock {
    param([Parameter(Mandatory)][string]$RfgHome, [Parameter(Mandatory)][string]$InstallBin, [switch]$CloneShouldFail)

    $repoUrl = if ($CloneShouldFail) {
        Join-Path $script:Fixture ("no-such-repo-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
    }
    else {
        New-RokitTomlSourceRepo -Name ([guid]::NewGuid().ToString('N').Substring(0, 8))
    }

    $wrapperPath = Join-Path $script:Fixture ("wrapper-" + [guid]::NewGuid().ToString('N').Substring(0, 8) + ".sh")
    $bashRfgHome = ConvertTo-BashPath $RfgHome
    $bashInstallBin = ConvertTo-BashPath $InstallBin
    $bashRepoUrl = ConvertTo-BashPath $repoUrl
    $bashFakeBinDir = ConvertTo-BashPath $script:FakeBinDir
    # The fake sudo/rokit start `#!/usr/bin/env bash`, which re-resolves "bash" through the
    # exported PATH; on a host whose ambient PATH ranks System32 (its WSL launcher stub, "no
    # installed distributions") before Git\bin, that stub would win and every fake would die.
    # Get-ExportedBashPath pins the SAME real bash this file launches right after the fakes. PATH
    # is exported HERE, inside the child script (see Get-IsolatedAmbientPathForBash for why).
    $exportedPath = Get-ExportedBashPath -LeadingDirs @($bashFakeBinDir)
    $script = @"
#!/usr/bin/env bash
set -uo pipefail
export PATH="$exportedPath"
REPO_URL="$bashRepoUrl"
RFG_HOME_DIR="$bashRfgHome"
RFG_HOME_DIR_FOR_FAKE="$bashRfgHome"
INSTALL_BIN_DIR="$bashInstallBin"
export RFG_HOME_DIR_FOR_FAKE
fail=0

$script:RokitToolsBlockText

exit `$fail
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

# The "sanity-old-behavior" scenario below reproduces the shim-copy recursion on purpose. On
# Windows Git Bash, `exec "$self" "$@"` (the fake shim's recursive step) ends its CALLER as part
# of handing off, so each generation's parent is usually gone by the time anything walks the tree
# afterwards. Stop-ProcessTreeHard's (scripts/lib/process-tree.ps1) parentage walk, built for a
# live, connected tree, cannot reach a live leaf whose ancestor chain is full of exited pids.
#
# This sweep therefore does not depend on parentage at all. Every process this fixture's run can
# spawn sits under $script:Fixture, itself under _harness.ps1's "anwisa-tests-<RunId>" temp root.
# $script:RunId ("<PID>-<8 hex chars>") is unique per test-file run and contains no path
# separator, so a plain substring search for it matches whether a process's command line shows a
# Windows-style or an msys/bash-style rendering of the path around it.
#
# On Windows the enumeration is one Get-ProcessesByCommandLineMarker call (scripts/lib/
# process-tree.ps1) per pass, matching every marker in one CIM query. It is NOT wrapped in a
# swallowing try/catch: an exception propagates to Stop-ProcessesByRunMarker below, which turns it
# into an explicit EnumerationFailed result rather than an empty array, so a host where CIM is
# blocked fails loudly instead of reporting "0 found" on top of a live recursion. The CIM call
# itself lives outside scripts/tests/, because scripts/windows-only-calls-check.ps1 is red on the
# literal call anywhere under scripts/tests/ regardless of a Test-IsWindowsPlatform guard.
function Get-ProcessesByRunMarker {
    $marker = $script:RunId
    if (Test-IsWindowsPlatform) {
        return Get-ProcessesByCommandLineMarker -Marker $marker
    }
    # POSIX: no CommandLine property on Get-Process, so the same absolute-path-only `ps` read
    # Get-ProcessParentPairsPosix uses (process-tree.ps1) stands in, with `args` instead of `ppid`
    # as the second column.
    $psPath = Resolve-PosixPs
    if (-not $psPath) { return @() }
    $saved = $global:LASTEXITCODE
    $lines = @()
    try { $lines = @(& $psPath -A -o pid=,args= 2>$null) } catch { $lines = @() } finally { $global:LASTEXITCODE = $saved }
    $result = @()
    foreach ($line in $lines) {
        $trimmed = "$line".TrimStart()
        $sp = $trimmed.IndexOf(' ')
        if ($sp -lt 0) { continue }
        $pidVal = 0
        if (-not [int]::TryParse($trimmed.Substring(0, $sp), [ref]$pidVal)) { continue }
        # $cmdLine, not $args: $args is PowerShell's automatic variable for unbound arguments.
        $cmdLine = $trimmed.Substring($sp + 1)
        if ($cmdLine.Contains($marker)) { $result += [pscustomobject]@{ Id = $pidVal; CommandLine = $cmdLine } }
    }
    return $result
}

# Force-kills every process still carrying this run's marker, retrying briefly: the
# "sanity-old-behavior" recursion re-spawns its next generation within milliseconds of a kill, so
# a single enumerate-then-kill pass can race a fresh generation into existence after the snapshot.
# Bounded at $MaxAttempts so a stuck process cannot spin this forever; the caller's Test-Case
# surfaces a non-zero remaining count (skill dev-process 1.4).
#
# Get-ProcessesByRunMarker can throw on Windows (see its comment). The exception is caught HERE
# and turned into EnumerationFailed=$true/RemainingCount=-1: callers never see a bare "0
# remaining" when the sweep could not check. KilledCount (the first pass's find/kill count) is
# positive evidence that a real recursion produced live marker-bearing processes, independent of
# anything captured from the process's own stdout/stderr.
function Stop-ProcessesByRunMarker {
    param([int]$MaxAttempts = 30, [int]$DelayMilliseconds = 200)
    $killedCount = 0
    $firstPass = $true
    for ($i = 0; $i -lt $MaxAttempts; $i++) {
        try {
            $found = @(Get-ProcessesByRunMarker)
        }
        catch {
            return [pscustomobject]@{
                RemainingCount    = -1
                Remaining         = @()
                KilledCount       = $killedCount
                EnumerationFailed = $true
                EnumerationError  = $_.Exception.Message
            }
        }
        if ($firstPass) { $killedCount = $found.Count; $firstPass = $false }
        if ($found.Count -eq 0) { break }
        foreach ($p in $found) {
            try { Stop-Process -Id $p.Id -Force -ErrorAction Stop } catch { }
        }
        Start-Sleep -Milliseconds $DelayMilliseconds
    }
    try {
        $remaining = @(Get-ProcessesByRunMarker)
    }
    catch {
        return [pscustomobject]@{
            RemainingCount    = -1
            Remaining         = @()
            KilledCount       = $killedCount
            EnumerationFailed = $true
            EnumerationError  = $_.Exception.Message
        }
    }
    return [pscustomobject]@{
        RemainingCount    = $remaining.Count
        Remaining         = $remaining
        KilledCount       = $killedCount
        EnumerationFailed = $false
        EnumerationError  = $null
    }
}

# Runs one installed tool file the way the real defect was triggered: `sudo -u rfg <tool>
# --version`, from a cwd with NO rokit.toml (a fresh, empty directory), bounded by `timeout` so a
# reintroduced regression fails this assertion instead of hanging the test. The marker sweep
# (Stop-ProcessesByRunMarker) always runs afterwards, not only for the scenario known to recurse,
# so a future regression in ANY of the five tools is cleaned up too.
#
# On Windows every generation the fake shim's `exec "$self" "$@"` spawns inherits this process's
# redirected stdout/stderr pipe handles (Git Bash's exec emulation starts the next generation with
# inherited handles), so the write ends stay open while ANY descendant is alive, and an unbounded
# `ReadToEnd()`/`WaitForExit()` would never return during a live recursion - the marker sweep
# would never run. Reading asynchronously and bounding the wait means the sweep always runs,
# whether or not the pipes ever reach EOF on their own.
function Invoke-InstalledTool {
    param([Parameter(Mandatory)][string]$InstallBin, [Parameter(Mandatory)][string]$Tool, [Parameter(Mandatory)][string]$RfgHome)

    $noManifestCwd = Join-Path $script:Fixture ("no-manifest-cwd-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
    New-Item -ItemType Directory -Force -Path $noManifestCwd | Out-Null
    $bashInstallBin = ConvertTo-BashPath $InstallBin
    $bashCwd = ConvertTo-BashPath $noManifestCwd
    $bashRfgHome = ConvertTo-BashPath $RfgHome
    $bashFakeBinDir = ConvertTo-BashPath $script:FakeBinDir
    # PATH is exported as part of the command string itself, not via this process's $env:PATH
    # (same reason as Invoke-RokitToolsBlock). The real bash this file launches ($script:BashExe)
    # goes right after the fakes: the fake scripts start `#!/usr/bin/env bash`, so every generation
    # re-resolves "bash" through THIS PATH, and an ambient C:\Windows\system32 ahead of Git\bin
    # would resolve the WSL launcher stub instead, which exits at once on a machine with no WSL
    # distribution and silently defeats the scenario under test.
    $bashPath = Get-ExportedBashPath -LeadingDirs @($bashInstallBin, $bashFakeBinDir)
    $cmd = "export PATH='$bashPath' && cd '$bashCwd' && export RFG_HOME_DIR_FOR_FAKE='$bashRfgHome' && timeout 10 sudo -u rfg -H '$Tool' --version"
    $exitCode = $null
    $combined = $null
    $elapsed = $null
    $outTask = $null
    $errTask = $null
    $proc = $null
    $sweep = $null
    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $script:BashExe
        $psi.ArgumentList.Add("-c")
        $psi.ArgumentList.Add($cmd)
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.CreateNoWindow = $true
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $proc = [System.Diagnostics.Process]::Start($psi)

        # Async reads that never block waiting for EOF. StandardOutput/StandardError's own
        # ReadToEndAsync() runs no PowerShell script block off-thread (a DataReceivedEventHandler
        # wrapping a script block crashes the process: "There is no Runspace available to run
        # scripts in this thread") and depends on no PowerShell event queue being drained (an
        # Register-ObjectEvent -Action can still be queued when Unregister-Event runs). The tasks
        # are read with IsCompleted after the sweep, with no blocking wait.
        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()

        # Bounded at 15s: past the in-command `timeout 10`, short enough that a reintroduced
        # regression still ends THIS Test-Case in seconds, not by falling through to run-tests.ps1's
        # own file timeout and a Stop-ProcessTreeHard walk that cannot reach this tree.
        $exited = $proc.WaitForExit(15000)
        $elapsed = $sw.Elapsed.TotalSeconds
        $exitCode = if ($exited) { $proc.ExitCode } else { -1 }
    }
    finally {
        # Unconditional, and BEFORE anything that could block on the pipes. Killing every
        # marker-bearing process here also closes the last inherited pipe handle, which is what
        # lets $outTask/$errTask complete for the recursing scenario.
        $sweep = Stop-ProcessesByRunMarker
        # A short, BOUNDED grace period for the ordinary case: the process already exited or the
        # sweep just closed the last pipe handle, and the OS has not finished delivering EOF to the
        # tasks yet (without it a fast, non-recursing exit intermittently read back as "not
        # captured"). Must run BEFORE $proc.Dispose(): disposing the process while the tasks are
        # attached to its streams faults them.
        if ($outTask -and $errTask) {
            try { [System.Threading.Tasks.Task]::WaitAll(@($outTask, $errTask), 2000) } catch { }
        }
        if ($proc) { try { $proc.Dispose() } catch { } }
        Remove-Item -Recurse -Force -LiteralPath $noManifestCwd -ErrorAction SilentlyContinue
    }
    # No .Wait()/.Result unless the task already completed: that would bring back the blocking-read
    # hazard for a run where the sweep could not force an EOF (a handle held by something outside
    # this run's marker). Proof that a recursion ran (ElapsedSeconds/SweepKilledCount below) never
    # depends on this text.
    $outText = if ($outTask -and $outTask.IsCompleted -and -not $outTask.IsFaulted) { $outTask.Result } else { '<output not captured: a pipe handle was still open past the 15s bound>' }
    $errText = if ($errTask -and $errTask.IsCompleted -and -not $errTask.IsFaulted) { $errTask.Result } else { '<error output not captured: a pipe handle was still open past the 15s bound>' }
    $combined = "$outText`n$errText"
    return [pscustomobject]@{
        ExitCode               = $exitCode
        Combined               = $combined
        ElapsedSeconds         = $elapsed
        SweepRemainingCount    = $sweep.RemainingCount
        SweepKilledCount       = $sweep.KilledCount
        SweepEnumerationFailed = $sweep.EnumerationFailed
        SweepEnumerationError  = $sweep.EnumerationError
        SweepRemaining         = $sweep.Remaining
    }
}

# --- the exported PATH is machine-independent --------------------------------------------------

Write-Case "exported bash PATH: real bash dir right after the fakes, coreutils dirs present"
$pathDirs = (Get-ExportedBashPath -LeadingDirs @('/fake-a', '/fake-b')) -split ':'
$ownBinBash = ConvertTo-BashPath (Split-Path -Parent $script:BashExe)
Test-Case "fake dirs come first, then the real bash dir" ($pathDirs[0] -eq '/fake-a' -and $pathDirs[1] -eq '/fake-b' -and $pathDirs[2] -eq $ownBinBash) ($pathDirs -join ':')
Test-Case "/usr/bin is on the ambient PATH (mktemp/cat/rm resolve on any host)" ($pathDirs -contains '/usr/bin') ($pathDirs -join ':')
Test-Case "/bin is on the ambient PATH" ($pathDirs -contains '/bin') ($pathDirs -join ':')
Test-Case "/usr/bin and /bin rank after every fake dir" ([array]::IndexOf($pathDirs, '/usr/bin') -gt 1 -and [array]::IndexOf($pathDirs, '/bin') -gt 1) ($pathDirs -join ':')

# --- five distinct md5sums, none equal to rokit's own --------------------------------------------

Write-Case "rokit-managed tools: installs five DIFFERENT files, none identical to the rokit binary"
$f1 = New-RokitToolsFixture -Name "install"
$r1 = Invoke-RokitToolsBlock -RfgHome $f1.RfgHome -InstallBin $f1.InstallBin
Test-Case "block exits 0" ($r1.ExitCode -eq 0) $r1.Combined

$installedFiles = @('rojo', 'selene', 'stylua', 'luau-lsp', 'lune') | ForEach-Object {
    Join-Path $f1.InstallBin $_
}
$existence = $installedFiles | ForEach-Object { "$_=$(Test-Path -LiteralPath $_)" }
$allExist = -not ($existence -match '=False')
Test-Case "all five tool files were installed" $allExist ($existence -join ', ')

if ($allExist) {
    $hashes = $installedFiles | ForEach-Object { (Get-FileHash -LiteralPath $_ -Algorithm MD5).Hash }
    $uniqueHashes = $hashes | Select-Object -Unique
    Test-Case "five distinct md5sums (not one shim copy under five names)" ($uniqueHashes.Count -eq 5) ("hashes: " + ($hashes -join ', '))

    $rokitHash = (Get-FileHash -LiteralPath (Join-Path $f1.InstallBin "rokit") -Algorithm MD5).Hash
    $noneMatchRokit = -not ($hashes -contains $rokitHash)
    Test-Case "none of the five equals the rokit binary's own md5sum" $noneMatchRokit "rokit hash: $rokitHash; tool hashes: $($hashes -join ', ')"

    # The class check: a tool file is not a byte-for-byte copy of the fake rokit shim (an installed
    # file identical to rokit resolves to itself).
    $rokitShimBytes = [System.IO.File]::ReadAllBytes($script:RokitShimPath)
    $noneIsShimCopy = $true
    foreach ($p in $installedFiles) {
        if ([System.IO.File]::ReadAllBytes($p).Length -eq $rokitShimBytes.Length -and
            [System.Convert]::ToBase64String([System.IO.File]::ReadAllBytes($p)) -eq [System.Convert]::ToBase64String($rokitShimBytes)) {
            $noneIsShimCopy = $false
        }
    }
    Test-Case "none of the five is a byte-for-byte copy of the rokit shim" $noneIsShimCopy "n/a"
}

# --- each installed tool answers --version with no recursion -------------------------------------

Write-Case "rokit-managed tools: sudo -u rfg <tool> --version - from a cwd with NO manifest of its own - answers cleanly, no recursion"
foreach ($tool in @('rojo', 'selene', 'stylua', 'luau-lsp', 'lune')) {
    $r = Invoke-InstalledTool -InstallBin $f1.InstallBin -Tool $tool -RfgHome $f1.RfgHome
    Test-Case "$tool --version exits 0 within 10s (a shim copy would recurse until killed)" ($r.ExitCode -eq 0 -and $r.ElapsedSeconds -lt 9.5) ("exit=$($r.ExitCode) elapsed=$([math]::Round($r.ElapsedSeconds,2))s output: $($r.Combined)")
    # On the normal, non-recursing path the fake `timeout`'s watcher must never hold this command's
    # stdout/stderr pipes open past Invoke-InstalledTool's bounded read, so Combined never falls back
    # to the placeholder text. Asserted on its own, so a regression here reads as its own cause.
    Test-Case "$tool --version output was actually captured (not starved by an orphaned watcher pipe)" ($r.Combined -notmatch '<output not captured' -and $r.Combined -notmatch '<error output not captured') $r.Combined
    Test-Case "$tool --version prints a version line" ($r.Combined -match [regex]::Escape($tool)) $r.Combined
}

# --- class check: the shim-copy install, if reintroduced, WOULD recurse here too ------------------

Write-Case "sanity: the fake rokit shim DOES reproduce the recursion when installed as a shim copy - proves this fixture is not accidentally recursion-proof on its own"
$f2 = New-RokitToolsFixture -Name "sanity-old-behavior"
# Simulate the shim-copy install directly (not through the production block): copy the shim under
# all five names into INSTALL_BIN_DIR, exactly what `install -m 755 "$src" "/usr/local/bin/$tool"`
# does.
foreach ($tool in @('rojo', 'selene', 'stylua', 'luau-lsp', 'lune')) {
    Copy-Item -LiteralPath $script:RokitShimPath -Destination (Join-Path $f2.InstallBin $tool)
    Set-BashExecutable (Join-Path $f2.InstallBin $tool)
}
$rOld = Invoke-InstalledTool -InstallBin $f2.InstallBin -Tool "rojo" -RfgHome $f2.RfgHome
Test-Case "shim copy times out / fails under the same no-manifest cwd (the fixture models the defect, not just the fix)" ($rOld.ExitCode -ne 0) ("exit=$($rOld.ExitCode) elapsed=$([math]::Round($rOld.ElapsedSeconds,2))s")

# The no-survivor check right below only means something if the recursion actually started: with
# a non-GNU `timeout` on PATH the command is rejected outright and "0 marker processes remain" is
# true only because nothing ran. The guard is POSITIVE evidence that a recursion produced live,
# marker-bearing processes - either it ran long enough to hit the bounded wait (the recursion
# loops until killed; a single failed command returns almost at once), or the sweep's first pass
# found and killed at least one marker-bearing process. A check that can pass for the wrong reason
# must fail loudly instead (skill dev-process 1.4).
$recursionActuallyRan = (-not $rOld.SweepEnumerationFailed) -and (($rOld.ElapsedSeconds -ge 9) -or ($rOld.SweepKilledCount -gt 0))
Test-Case "the sanity fixture's recursion actually started, with positive proof (elapsed time or a nonzero killed-count), not just the absence of known error strings" `
    $recursionActuallyRan `
    ("exit=$($rOld.ExitCode) elapsed=$([math]::Round($rOld.ElapsedSeconds,2))s killedCount=$($rOld.SweepKilledCount) enumerationFailed=$($rOld.SweepEnumerationFailed) enumerationError=$($rOld.SweepEnumerationError) output: $($rOld.Combined)")

# The recursion above must not leave live descendants behind on any platform. SweepRemainingCount
# is -1 (not 0) whenever the sweep's own enumeration failed, so a broken enumeration cannot pass
# as "nothing found".
Test-Case "no process carrying this run's temp-folder marker ($script:RunId) survives the sanity recursion after cleanup" `
    ($recursionActuallyRan -and (-not $rOld.SweepEnumerationFailed) -and $rOld.SweepRemainingCount -eq 0) `
    ("recursionActuallyRan=$recursionActuallyRan enumerationFailed=$($rOld.SweepEnumerationFailed) enumerationError=$($rOld.SweepEnumerationError) killedCount=$($rOld.SweepKilledCount) remaining=$($rOld.SweepRemainingCount) pids=$((@($rOld.SweepRemaining) | ForEach-Object { $_.Id }) -join ', ')")

# --- SKIP branch (clone failed) ----------------------------------------------------------------

Write-Case "rokit-managed tools: a clone failure takes the SKIP branch, not a FAIL"
$f3 = New-RokitToolsFixture -Name "clone-fails"
$r3 = Invoke-RokitToolsBlock -RfgHome $f3.RfgHome -InstallBin $f3.InstallBin -CloneShouldFail
Test-Case "block still exits 0 (fail=0 preserved)" ($r3.ExitCode -eq 0) $r3.Combined
Test-Case "prints the SKIP line" ($r3.Combined -match "SKIP: could not clone") $r3.Combined
Test-Case "no FAIL line" ($r3.Combined -notmatch "FAIL:") $r3.Combined

# A host bootstrapped before the wrappers can still carry raw shim copies under INSTALL_BIN_DIR;
# the SKIP branch must not leave them armed for the "== versions ==" probe. It moves every
# non-wrapper aside and keeps this script's own wrappers - in the current marker form and in the
# earlier, longer form whose first line starts with the same text.

Write-Case "rokit-managed tools: SKIP branch moves stale raw shim copies aside, keeps own wrappers"
$f4 = New-RokitToolsFixture -Name "skip-stale-shims"
foreach ($tool in @('rojo', 'selene', 'stylua')) {
    Copy-Item -LiteralPath $script:RokitShimPath -Destination (Join-Path $f4.InstallBin $tool)
    Set-BashExecutable (Join-Path $f4.InstallBin $tool)
}
# lune: this script's own wrapper from an earlier successful run, current marker line.
Set-Content -LiteralPath (Join-Path $f4.InstallBin "lune") -Encoding ascii -Value "#!/usr/bin/env bash`n# Installed by scripts/vps/bootstrap-ci-runner.sh - see that script's`nexit 0"
Set-BashExecutable (Join-Path $f4.InstallBin "lune")
# luau-lsp: a wrapper written by an earlier version of the script, whose marker line is longer.
Set-Content -LiteralPath (Join-Path $f4.InstallBin "luau-lsp") -Encoding ascii -Value "#!/usr/bin/env bash`n# Installed by scripts/vps/bootstrap-ci-runner.sh (earlier version) - see that script's`nexit 0"
Set-BashExecutable (Join-Path $f4.InstallBin "luau-lsp")
$r4 = Invoke-RokitToolsBlock -RfgHome $f4.RfgHome -InstallBin $f4.InstallBin -CloneShouldFail
Test-Case "block still exits 0" ($r4.ExitCode -eq 0) $r4.Combined
foreach ($tool in @('rojo', 'selene', 'stylua')) {
    Test-Case "$tool raw shim is no longer runnable under its own name" (-not (Test-Path -LiteralPath (Join-Path $f4.InstallBin $tool))) $r4.Combined
    Test-Case "$tool raw shim kept as $tool.stale-shim (reversible)" (Test-Path -LiteralPath (Join-Path $f4.InstallBin "$tool.stale-shim")) $r4.Combined
}
foreach ($tool in @('lune', 'luau-lsp')) {
    Test-Case "own $tool wrapper is kept in place" ((Test-Path -LiteralPath (Join-Path $f4.InstallBin $tool)) -and -not (Test-Path -LiteralPath (Join-Path $f4.InstallBin "$tool.stale-shim"))) $r4.Combined
}

Complete-Tests
