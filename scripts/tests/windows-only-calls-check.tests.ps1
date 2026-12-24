# Self-tests for scripts/windows-only-calls-check.ps1. Fixtures are built
# dynamically under the per-PID scratch lock root (same approach as ps1-bom-check.tests.ps1),
# using the script's -Files parameter to supply an explicit file list instead of relying on
# `git ls-files` - no real git repo needed in the fixture.
#
# AC-3's own case is the heart of this file: a file with the exact 2026-08-25 `-WindowStyle` call
# must red, the same file with the parameter removed must green - the concrete regression this
# gate exists to prevent from recurring.

. "$PSScriptRoot\_harness.ps1"

$script:CheckScript = Join-Path $script:RepoRoot "scripts\windows-only-calls-check.ps1"
$script:FixtureRoot = Join-Path $script:LockRoot "windows-only-calls-check-scratch"

function New-Fixture([string]$name) {
    $root = Join-Path $script:FixtureRoot $name
    New-Item -ItemType Directory -Force -Path $root | Out-Null
    return $root
}

function Write-FixtureFile([string]$root, [string]$relPath, [string]$content) {
    $full = Join-Path $root $relPath
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $full) | Out-Null
    [System.IO.File]::WriteAllText($full, $content, [System.Text.UTF8Encoding]::new($false))
}

# scripts/windows-only-calls-check.ps1 declares `#Requires -Version 7` (gate-canon.md Rule 1)
# - same reason scripts/tests/ps1-bom-check.tests.ps1 resolves pwsh 7 explicitly rather than
# using the harness's own $script:PsExe (whatever engine is currently running THIS test file,
# which may be Windows PowerShell 5.1 on a machine that has not switched its default invocation
# yet - the `#Requires` line would refuse to run before a single fixture is scanned).
function Resolve-Pwsh7ForTest {
    $cmd = Get-Command pwsh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { return $cmd.Source }
    throw "pwsh (PowerShell 7) not found in PATH - scripts/windows-only-calls-check.ps1 requires it (gate-canon.md Rule 1), and this test file cannot exercise it without one (skill dev-process 1.4)."
}
$script:Pwsh7 = Resolve-Pwsh7ForTest

# Runs the real script as a child process pinned to pwsh 7 (see Resolve-Pwsh7ForTest above) -
# own process, file-redirected streams, same reason as every other *.tests.ps1 in this folder:
# $ErrorActionPreference = "Stop" here would turn a merged native stderr line into a terminating
# error instead of captured output.
function Invoke-WindowsOnlyCallsCheck([string]$root, [string[]]$files, [string]$scriptPath) {
    $target = if ($scriptPath) { $scriptPath } else { $script:CheckScript }
    $outFile = Get-OutPath "windows-only-calls-check-$([guid]::NewGuid().ToString('N').Substring(0,8))"
    $filesArg = ''
    if ($files -and $files.Count -gt 0) {
        $quoted = ($files | ForEach-Object { "'$_'" }) -join ','
        $filesArg = " -Files @($quoted)"
    }
    # Reset+null-check instead of a bare
    # `exit $LASTEXITCODE`, same idiom as local-ci-run.ps1:164 and _harness.ps1's
    # Start-Child: an unresolvable $target path never sets $LASTEXITCODE at all, and a bare
    # `exit $LASTEXITCODE` coerces that to exit code 0 - a silent pass.
    $full = "`$LASTEXITCODE = `$null; & '$target' -RepoRoot '$root'$filesArg *> '$outFile'; if (`$null -eq `$LASTEXITCODE) { exit 1 } else { exit `$LASTEXITCODE }"
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $script:Pwsh7
    $psi.Arguments = '-NoProfile -Command "' + ($full -replace '"', '\"') + '"'
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $p = [System.Diagnostics.Process]::Start($psi)
    $p.WaitForExit()
    $outFileExisted = Test-Path -LiteralPath $outFile
    $text = if ($outFileExisted) { Get-Content -LiteralPath $outFile -Raw -Encoding UTF8 } else { "" }
    if ($null -eq $text) { $text = "" }
    # Which of the scanned fixture files are still on disk AFTER the child returned. This is the
    # one fact that tells "the gate ran and found nothing" apart from "the fixture was gone by
    # the time the gate looked" - see Format-CheckDetail below for why that distinction is
    # recorded rather than reasoned about after the fact.
    $missing = @()
    foreach ($f in @($files)) {
        if (-not (Test-Path -LiteralPath (Join-Path $root $f) -PathType Leaf)) { $missing += $f }
    }
    return [pscustomobject]@{
        ExitCode       = $p.ExitCode
        Output         = $text
        OutFile        = $outFile
        OutFileExisted = $outFileExisted
        MissingInputs  = $missing
    }
}

# The failure detail every Test-Case in this file reports.
#
# On Actions run 32911919763 all four assertions of the "two violations in one file"
# case went red with an EMPTY detail - the child's captured output was an empty string, so the
# only thing the log preserved was "these four expectations did not hold". That left the run
# unexplainable after the fact: nothing recorded the child's exit code, whether the capture file
# was ever created, or whether the fixture was still on disk - and the three candidate
# explanations (child died before writing, capture file removed underneath us, fixture removed
# before the scan) are told apart by exactly those three facts. A bare $res.Output as the detail
# is silent precisely in the case that most needs evidence, so the detail carries them now. This
# does not make the check stricter and does not change a single verdict - it only changes what a
# red one says.
# Proves the deny-list canary is a real gate, not a comment - applied to a
# REAL copy of the gate script rather than a toy, same discipline as gate-scan.tests.ps1's own
# mutation test for Assert-GateScanNonEmpty. Copies the real script (and the lib/gate-scan.ps1 it
# dot-sources) into an isolated scratch dir, then truncates the deny list the same two ways a
# real regression could: dropping the hardcoded baseline entry, and neutralising the
# module-derivation fallback (the Linux shape, where that fallback already contributes nothing) -
# so what remains is exactly what a broken list would look like at scan time.
function New-MutatedGateScriptWithoutGetCimInstance {
    $dir = Join-Path $script:FixtureRoot "mutant-$([guid]::NewGuid().ToString('N').Substring(0,8))"
    New-Item -ItemType Directory -Force -Path (Join-Path $dir 'lib') | Out-Null
    $src = Get-Content -LiteralPath $script:CheckScript -Raw
    $mutated = $src -replace "(?m)^\s*'Get-CimInstance',\r?\n", ''
    $mutated = $mutated -replace [regex]::Escape('$cimCmdlets = @(Get-Command -Module CimCmdlets -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Name)'), '$cimCmdlets = @()'
    if ($mutated -eq $src) {
        throw "mutation made no change to a copy of $script:CheckScript - the source lines this test targets moved, so the mutation this test performs no longer proves anything."
    }
    $dest = Join-Path $dir 'windows-only-calls-check.ps1'
    [System.IO.File]::WriteAllText($dest, $mutated, [System.Text.UTF8Encoding]::new($false))
    $libSrc = Join-Path $script:RepoRoot 'scripts\lib\gate-scan.ps1'
    Copy-Item -LiteralPath $libSrc -Destination (Join-Path $dir 'lib\gate-scan.ps1')
    return $dest
}

function Format-CheckDetail($res) {
    $missing = if ($res.MissingInputs -and @($res.MissingInputs).Count -gt 0) { @($res.MissingInputs) -join ',' } else { '<none>' }
    $head = "[diag] childExit={0} outFile={1} outFileExisted={2} outLen={3} inputsMissingAfterRun={4}" -f `
        $res.ExitCode, $res.OutFile, $res.OutFileExisted, $res.Output.Length, $missing
    return ($head + [Environment]::NewLine + $res.Output)
}

# --- AC-3: the concrete 2026-08-25 regression this gate exists to prevent ---------------------
#
# AC-3.1's fixture path below ("scripts/tests/bad.tests.ps1") is also this file's only
# multi-segment relative path, so it doubles as the cross-platform path regression.
#
# CORRECTED 2026-08-26. This comment used to state that on a Linux runner a
# backslash is a literal filename character, that a path joined after replacing the forward
# slash with one can never be found, and that this exact case "would wrongly report exit 0
# there (verified via the vps-linux-01 CI runner)". Measured directly on that runner
# (pwsh 7.6.5): it does not. Join-Path normalises the alternate separator on Unix,
# Test-Path -LiteralPath resolves such a path, and in the very Actions run cited for the claim
# this AC-3.1 case exited 1 as intended - it was one LATER fixture in
# this file that failed, not this one. The claim was disproved, not softened. What remains
# true: the mixed separator is fragile and worth removing, and a gate reading zero files used
# to be indistinguishable from a clean one - which scripts/tests/gate-scan.tests.ps1 now pins. No separate fixture needed
# here once Write-FixtureFile itself stopped doing the same substitution.

Write-Case "AC-3.1: -WindowStyle passed unconditionally to Start-Process - RED, names file and line (the 2026-08-25 call verbatim)"
$r1 = New-Fixture "ac3-windowstyle"
Write-FixtureFile $r1 "scripts/tests/bad.tests.ps1" @'
$p = Start-Process -FilePath "foo" -ArgumentList @("x") -PassThru -WindowStyle Hidden
'@
$res1 = Invoke-WindowsOnlyCallsCheck $r1 @("scripts/tests/bad.tests.ps1")
Test-Case "exit 1 - unguarded -WindowStyle is caught" ($res1.ExitCode -eq 1) (Format-CheckDetail $res1)
Test-Case "reports the file" ($res1.Output -match 'bad\.tests\.ps1') (Format-CheckDetail $res1)
Test-Case "reports line 1" ($res1.Output -match 'bad\.tests\.ps1:1') (Format-CheckDetail $res1)
Test-Case "names the parameter" ($res1.Output -match 'WindowStyleParameter') (Format-CheckDetail $res1)

Write-Case "AC-3.2: SAME call, -WindowStyle removed (the actual fix shape - splatted in only under Test-IsWindowsPlatform) - GREEN"
$r2 = New-Fixture "ac3-fixed"
Write-FixtureFile $r2 "scripts/tests/fixed.tests.ps1" @'
. "$PSScriptRoot/../lib/platform.ps1"
$startProcessExtra = @{}
if (Test-IsWindowsPlatform) {
    $startProcessExtra["WindowStyle"] = "Hidden"
}
$p = Start-Process -FilePath "foo" -ArgumentList @("x") -PassThru @startProcessExtra
'@
$res2 = Invoke-WindowsOnlyCallsCheck $r2 @("scripts/tests/fixed.tests.ps1")
Test-Case "exit 0 - splatted parameter is not a literal -WindowStyle token" ($res2.ExitCode -eq 0) (Format-CheckDetail $res2)
Test-Case "reports a clean run" ($res2.Output -match 'ok: no Windows-only call found') (Format-CheckDetail $res2)

# --- Additional coverage: the shapes this gate must tell apart --------------------------------

Write-Case "-WindowStyle mentioned only in a comment, no real call - GREEN (this gate's own source proves such prose exists)"
$r3 = New-Fixture "comment-only"
Write-FixtureFile $r3 "scripts/tests/comment.tests.ps1" @'
# Do not pass -WindowStyle to Start-Process - it fails on Linux.
Write-Host "hello"
'@
$res3 = Invoke-WindowsOnlyCallsCheck $r3 @("scripts/tests/comment.tests.ps1")
Test-Case "exit 0 - a comment naming -WindowStyle is not a call" ($res3.ExitCode -eq 0) (Format-CheckDetail $res3)

Write-Case "-WindowStyle inside a string literal (not a parameter position) - GREEN"
$r4 = New-Fixture "string-only"
Write-FixtureFile $r4 "scripts/tests/string.tests.ps1" @'
Write-Host "the flag is called -WindowStyle"
'@
$res4 = Invoke-WindowsOnlyCallsCheck $r4 @("scripts/tests/string.tests.ps1")
Test-Case "exit 0 - a string mentioning the name is not a parameter token" ($res4.ExitCode -eq 0) (Format-CheckDetail $res4)

Write-Case "case-insensitive match: -windowstyle (lowercase) still caught"
$r5 = New-Fixture "lowercase"
Write-FixtureFile $r5 "scripts/tests/lower.tests.ps1" @'
Start-Process -FilePath "foo" -windowstyle Hidden
'@
$res5 = Invoke-WindowsOnlyCallsCheck $r5 @("scripts/tests/lower.tests.ps1")
Test-Case "exit 1 - PowerShell parameters are case-insensitive, so is this check" ($res5.ExitCode -eq 1) (Format-CheckDetail $res5)

Write-Case "two violations in one file - both reported, count is right"
$r6 = New-Fixture "two-violations"
Write-FixtureFile $r6 "scripts/tests/two.tests.ps1" @'
Start-Process -FilePath "a" -WindowStyle Hidden
Start-Process -FilePath "b" -WindowStyle Minimized
'@
$res6 = Invoke-WindowsOnlyCallsCheck $r6 @("scripts/tests/two.tests.ps1")
Test-Case "exit 1" ($res6.ExitCode -eq 1) (Format-CheckDetail $res6)
Test-Case "reports 2 violations" ($res6.Output -match 'found: 2') (Format-CheckDetail $res6)
Test-Case "reports line 1" ($res6.Output -match 'two\.tests\.ps1:1') (Format-CheckDetail $res6)
Test-Case "reports line 2" ($res6.Output -match 'two\.tests\.ps1:2') (Format-CheckDetail $res6)

# --- The second pattern (WMI/CIM cmdlets as a command name) -----------------------------------

Write-Case "CIM AC-2: Get-CimInstance used unconditionally (the original Linux fixture shape) - RED"
$r8 = New-Fixture "cim-unguarded"
Write-FixtureFile $r8 "scripts/tests/cim.tests.ps1" @'
$proc = Get-CimInstance -ClassName Win32_Process -Filter "ProcessId=$pid"
'@
$res8 = Invoke-WindowsOnlyCallsCheck $r8 @("scripts/tests/cim.tests.ps1")
Test-Case "exit 1 - unguarded Get-CimInstance is caught" ($res8.ExitCode -eq 1) (Format-CheckDetail $res8)
Test-Case "reports the file and line" ($res8.Output -match 'cim\.tests\.ps1:1') (Format-CheckDetail $res8)
Test-Case "names the kind" ($res8.Output -match 'WindowsOnlyCommand') (Format-CheckDetail $res8)
Test-Case "names the cmdlet" ($res8.Output -match 'Get-CimInstance') (Format-CheckDetail $res8)

Write-Case "CIM AC-2: the legacy Get-WmiObject cmdlet is caught too - RED"
$r9 = New-Fixture "wmi-unguarded"
Write-FixtureFile $r9 "scripts/tests/wmi.tests.ps1" @'
$proc = Get-WmiObject -Class Win32_Process
'@
$res9 = Invoke-WindowsOnlyCallsCheck $r9 @("scripts/tests/wmi.tests.ps1")
Test-Case "exit 1 - unguarded Get-WmiObject is caught" ($res9.ExitCode -eq 1) (Format-CheckDetail $res9)
Test-Case "names the cmdlet" ($res9.Output -match 'Get-WmiObject') (Format-CheckDetail $res9)

Write-Case "CIM AC-2: same call textually inside a Test-IsWindowsPlatform guard is STILL red - no control-flow analysis (documented non-goal, same as -WindowStyle)"
$r10 = New-Fixture "cim-guarded-still-red"
Write-FixtureFile $r10 "scripts/tests/cim-guarded.tests.ps1" @'
. "$PSScriptRoot/../lib/platform.ps1"
if (Test-IsWindowsPlatform) {
    $proc = Get-CimInstance -ClassName Win32_Process
}
'@
$res10 = Invoke-WindowsOnlyCallsCheck $r10 @("scripts/tests/cim-guarded.tests.ps1")
Test-Case "exit 1 - a literal cmdlet name reds even behind an if-guard" ($res10.ExitCode -eq 1) (Format-CheckDetail $res10)

Write-Case "CIM AC-2: Get-CimInstance named only in a comment or a string, no real call - GREEN"
$r11 = New-Fixture "cim-prose-only"
Write-FixtureFile $r11 "scripts/tests/cim-prose.tests.ps1" @'
# Do not call Get-CimInstance here - it throws on Linux.
Write-Host "the cmdlet is called Get-CimInstance"
'@
$res11 = Invoke-WindowsOnlyCallsCheck $r11 @("scripts/tests/cim-prose.tests.ps1")
Test-Case "exit 0 - a comment or string naming the cmdlet is not a call" ($res11.ExitCode -eq 0) (Format-CheckDetail $res11)

Write-Case "CIM AC-2: correct cross-platform code - a helper call, not the cmdlet name itself - GREEN"
$r12 = New-Fixture "cim-via-helper"
Write-FixtureFile $r12 "scripts/tests/cim-helper.tests.ps1" @'
. "$PSScriptRoot/../lib/process-tree.ps1"
$pairs = Get-ProcessParentPairs
'@
$res12 = Invoke-WindowsOnlyCallsCheck $r12 @("scripts/tests/cim-helper.tests.ps1")
Test-Case "exit 0 - calling the lib helper by name is not a WMI/CIM cmdlet call" ($res12.ExitCode -eq 0) (Format-CheckDetail $res12)

Write-Case "CIM aliases: the built-in gcim alias is caught, not just the full Get-CimInstance name - RED"
$r14 = New-Fixture "cim-alias"
Write-FixtureFile $r14 "scripts/tests/cim-alias.tests.ps1" @'
$proc = gcim -ClassName Win32_Process
'@
$res14 = Invoke-WindowsOnlyCallsCheck $r14 @("scripts/tests/cim-alias.tests.ps1")
Test-Case "exit 1 - the gcim alias for Get-CimInstance is caught" ($res14.ExitCode -eq 1) (Format-CheckDetail $res14)
Test-Case "names the alias" ($res14.Output -match 'gcim') (Format-CheckDetail $res14)

Write-Case "CIM aliases: all twelve CIM aliases are caught, one call per alias - RED, twelve violations"
$r15 = New-Fixture "cim-all-aliases"
Write-FixtureFile $r15 "scripts/tests/cim-aliases.tests.ps1" @'
gcai -InputObject $x -Association Win32_Foo
gcls -ClassName Win32_Foo
gcim -ClassName Win32_Foo
gcms
icim -ClassName Win32_Foo -MethodName Bar
ncim -ClassName Win32_Foo
ncms
ncso
rcie -ClassName Win32_Foo -SourceIdentifier Baz
rcim -InputObject $x
rcms -CimSession $x
scim -InputObject $x
'@
$res15 = Invoke-WindowsOnlyCallsCheck $r15 @("scripts/tests/cim-aliases.tests.ps1")
Test-Case "exit 1" ($res15.ExitCode -eq 1) (Format-CheckDetail $res15)
Test-Case "reports all twelve aliases as violations" ($res15.Output -match 'found: 12') (Format-CheckDetail $res15)

Write-Case "CIM aliases: a module-qualified call (CimCmdlets\Get-CimInstance) is a documented non-goal, not caught - GREEN"
$r16 = New-Fixture "cim-module-qualified"
Write-FixtureFile $r16 "scripts/tests/cim-qualified.tests.ps1" @'
$proc = CimCmdlets\Get-CimInstance -ClassName Win32_Process
'@
$res16 = Invoke-WindowsOnlyCallsCheck $r16 @("scripts/tests/cim-qualified.tests.ps1")
Test-Case "exit 0 - module-qualified command text does not match the bare-name deny list (named gap, header 'Explicitly NOT covered')" ($res16.ExitCode -eq 0) (Format-CheckDetail $res16)

# --- The deny list must not be able to silently collapse and still pass ---

Write-Case "Deny-list canary - a mutated gate missing Get-CimInstance from both the baseline and the module-derivation fallback exits 2, not 0, on a file that would otherwise be a true positive"
$mutantScript = New-MutatedGateScriptWithoutGetCimInstance
$r13 = New-Fixture "canary-truncated-list"
Write-FixtureFile $r13 "scripts/tests/cim.tests.ps1" @'
$proc = Get-CimInstance -ClassName Win32_Process
'@
$res13 = Invoke-WindowsOnlyCallsCheck $r13 @("scripts/tests/cim.tests.ps1") $mutantScript
Test-Case "exit 2 - a truncated deny list is a setup failure, not a clean scan" ($res13.ExitCode -eq 2) (Format-CheckDetail $res13)
Test-Case "does not report exit 0" ($res13.ExitCode -ne 0) (Format-CheckDetail $res13)
Test-Case "names Get-CimInstance in the fatal message" ($res13.Output -match 'FATAL.*Get-CimInstance') (Format-CheckDetail $res13)

Write-Case "a file outside scripts/tests/ is not in scope even if it contains the pattern (default git-ls-files scan, no -Files override)"
$r7 = New-Fixture "out-of-scope"
Write-FixtureFile $r7 "scripts/not-a-test.ps1" @'
Start-Process -FilePath "foo" -WindowStyle Hidden
'@
# One clean in-scope file, so the scan is non-empty. Without it the default git-ls-files scan
# would resolve to zero files, which is exit 2 - the case would then "pass"
# for the wrong reason and stop proving anything about scope.
Write-FixtureFile $r7 "scripts/tests/clean.tests.ps1" @'
Start-Process -FilePath "foo"
'@
Push-Location $r7
try {
    & git init --quiet .
    & git config user.email "test@example.com"
    & git config user.name "test"
    & git add -A
    & git commit --quiet -m "fixture"
}
finally { Pop-Location }
$res7 = Invoke-WindowsOnlyCallsCheck $r7 @()
Test-Case "exit 0 - the violating file lives outside scripts/tests/, so the default scan never sees it" ($res7.ExitCode -eq 0) (Format-CheckDetail $res7)

# --- Against the real repository: proves the tracked tree is currently clean ------------------

Write-Case "the real repository's scripts/tests tree is clean (no known -WindowStyle call today)"
$resReal = Invoke-WindowsOnlyCallsCheck $script:RepoRoot @()
Test-Case "exit 0 against the real tracked tree" ($resReal.ExitCode -eq 0) (Format-CheckDetail $resReal)

Complete-Tests
