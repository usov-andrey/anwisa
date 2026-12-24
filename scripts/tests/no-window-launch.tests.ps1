# Regression gate: background processes of the factory pass must never open a
# visible window on the owner's desktop. Two structural rules over scripts/, tests included (agents run the
# suite on the owner's machine; a window observer caught launcher test children):
#   1. every `Start-Process` call names -NoNewWindow (directly or as a `NoNewWindow` splat key)
#      and never -WindowStyle (Hidden still flashes a console); every file that builds a
#      `ProcessStartInfo` sets `CreateNoWindow = $true`.
#   2. a Task Scheduler definition never runs a bare pwsh.exe: it goes through `conhost.exe --headless`.
# Rule 1 is exercised on fixtures first (red on a windowed launch, green on the fixed one, AC-3),
# then on the real tree.

. "$PSScriptRoot\_harness.ps1"

# Pure: returns a list of problem strings for one script's text.
function Get-NoWindowProblems([string]$Text, [string]$Name) {
    $problems = @()
    $tokens = $null; $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$tokens, [ref]$errors)
    $cmds = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true)
    foreach ($c in $cmds) {
        if ($c.GetCommandName() -ne 'Start-Process') { continue }
        $paramNames = @($c.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] } | ForEach-Object { $_.ParameterName })
        # Splat: only a real `NoNewWindow` hashtable key counts, never the word in a comment/string.
        $splatVars = @($c.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.VariableExpressionAst] -and $_.Splatted } | ForEach-Object { $_.VariablePath.UserPath })
        $splatKeys = @()
        foreach ($v in $splatVars) {
            $assigns = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.AssignmentStatementAst] -and $n.Left.Extent.Text -match ('^\$' + [regex]::Escape($v) + '(\[.*\])?$') }, $true)
            foreach ($as in $assigns) {
                $splatKeys += @($as.Right.FindAll({ param($n) $n -is [System.Management.Automation.Language.HashtableAst] }, $true) | ForEach-Object { $_.KeyValuePairs | ForEach-Object { $_.Item1.Extent.Text.Trim('"', "'") } })
                if ($as.Left.Extent.Text -match "\[['""](\w+)['""]\]") { $splatKeys += $Matches[1] }
            }
        }
        if ($paramNames -contains 'WindowStyle') { $problems += "$Name`:$($c.Extent.StartLineNumber): Start-Process -WindowStyle (flashes a window; use -NoNewWindow)" }
        $hasNoWindow = ($paramNames -contains 'NoNewWindow') -or ($splatKeys -contains 'NoNewWindow')
        if (-not $hasNoWindow) { $problems += "$Name`:$($c.Extent.StartLineNumber): Start-Process without -NoNewWindow" }
    }
    $news = $ast.FindAll({ param($n)
            ($n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'New-Object' -and $n.Extent.Text -match 'ProcessStartInfo') -or
            ($n -is [System.Management.Automation.Language.TypeExpressionAst] -and $n.TypeName.Name -match 'ProcessStartInfo$') }, $true)
    $cnw = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.AssignmentStatementAst] -and $n.Left.Extent.Text -match '(?i)CreateNoWindow$' -and $n.Right.Extent.Text -match '(?i)\$true' }, $true)
    if ($news.Count -gt 0 -and $cnw.Count -eq 0) {
        $problems += "$Name`:$($news[0].Extent.StartLineNumber): ProcessStartInfo without CreateNoWindow = `$true"
    }
    return $problems
}

Write-Case "No window AC-3: the gate is red on a windowed launch and green on the fixed one"
$badSp = 'Start-Process -FilePath pwsh -ArgumentList "-File x" -WindowStyle Hidden -PassThru'
$badSp2 = 'Start-Process -FilePath pwsh -ArgumentList "-File x" -PassThru'
$goodSp = 'Start-Process -FilePath pwsh -ArgumentList "-File x" -NoNewWindow -PassThru'
$goodSplat = '$a = @{ FilePath = "x"; NoNewWindow = $true }' + "`n" + 'Start-Process @a'
$badPsi = '$psi = New-Object System.Diagnostics.ProcessStartInfo' + "`n" + '$psi.UseShellExecute = $false'
$goodPsi = $badPsi + "`n" + '$psi.CreateNoWindow = $true'
Test-Case "Start-Process -WindowStyle Hidden is red" ((Get-NoWindowProblems $badSp 'f').Count -ge 1) "not flagged"
Test-Case "Start-Process without -NoNewWindow is red" ((Get-NoWindowProblems $badSp2 'f').Count -eq 1) "not flagged"
Test-Case "Start-Process -NoNewWindow is green" ((Get-NoWindowProblems $goodSp 'f').Count -eq 0) ((Get-NoWindowProblems $goodSp 'f') -join '; ')
Test-Case "Start-Process splat with NoNewWindow is green" ((Get-NoWindowProblems $goodSplat 'f').Count -eq 0) ((Get-NoWindowProblems $goodSplat 'f') -join '; ')
Test-Case "ProcessStartInfo without CreateNoWindow is red" ((Get-NoWindowProblems $badPsi 'f').Count -eq 1) "not flagged"
Test-Case "ProcessStartInfo with CreateNoWindow is green" ((Get-NoWindowProblems $goodPsi 'f').Count -eq 0) ((Get-NoWindowProblems $goodPsi 'f') -join '; ')

$commentOnly = '# uses NoNewWindow and CreateNoWindow = $true elsewhere' + "`n" + '$a = @{ FilePath = "x" }' + "`n" + 'Start-Process @a'
$psiComment = '# CreateNoWindow = $true' + "`n" + $badPsi
$noWindowLaunch = 'Start-NoWindowProcess -FilePath x -ArgumentList "" -WorkingDirectory . -StdOutPath o -StdErrPath e'
Test-Case "the word NoNewWindow in a comment does not satisfy a splatted Start-Process" ((Get-NoWindowProblems $commentOnly 'f').Count -eq 1) "comment satisfied the gate"
Test-Case "CreateNoWindow in a comment does not satisfy ProcessStartInfo" ((Get-NoWindowProblems $psiComment 'f').Count -eq 1) "comment satisfied the gate"
Test-Case "a CREATE_NO_WINDOW launch helper is accepted" ((Get-NoWindowProblems $noWindowLaunch 'f').Count -eq 0) "flagged"

Write-Case "No window: pwsh children get their own console (CREATE_NO_WINDOW), not the parent's"
$dl = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'scripts\lib\detached-launch.ps1'))
Test-Case "CREATE_NO_WINDOW is 0x08000000" ($dl -match 'CREATE_NO_WINDOW\s*=\s*0x08000000') "constant missing or wrong"
Test-Case "LaunchNoWindow passes CREATE_NO_WINDOW" ($dl -match 'LaunchNoWindow\([^)]*\)\s*\{\s*return LaunchWithFlags\([^)]*CREATE_NO_WINDOW\)') "LaunchNoWindow does not use the flag"
Test-Case "Start-HiddenPowerShell goes through Start-NoWindowProcess, not Start-Process -NoNewWindow" ($dl -match '(?s)function Start-HiddenPowerShell.*?Start-NoWindowProcess .*?function Start-NoWindowProcess') "Start-HiddenPowerShell launcher changed"

if ($IsWindows) {
    # The reviewer's experiment: a pass hosted by `conhost --headless` launches a child and exits;
    # the conhost must exit with the pass while the child keeps running.
    $pwshExe = (Get-Command pwsh -CommandType Application | Select-Object -First 1).Source
    $conhost = Join-Path ([Environment]::GetFolderPath('System')) 'conhost.exe'
    $work = Join-Path $script:LockRoot 'no-window-exp'
    New-Item -ItemType Directory -Force -Path $work | Out-Null
    $pidFile = Join-Path $work 'child.pid'
    $passPs1 = Join-Path $work 'pass.ps1'
    $libPath = Join-Path $script:RepoRoot 'scripts\lib\detached-launch.ps1'
    $passBody = ". '$libPath'`n" +
        "`$r = Start-HiddenPowerShell -FilePath '$pwshExe' -ArgumentList '-NoProfile -NonInteractive -Command Start-Sleep -Seconds 25' -WorkingDirectory '$work' -StdOutPath '$work\o.log' -StdErrPath '$work\e.log'`n" +
        "Set-Content -LiteralPath '$pidFile' -Value `$r.Pid"
    Set-Content -LiteralPath $passPs1 -Value $passBody -Encoding utf8
    $hostProc = Start-Process -FilePath $conhost -ArgumentList "--headless `"$pwshExe`" -NoProfile -NonInteractive -File `"$passPs1`"" -NoNewWindow -PassThru -RedirectStandardOutput (Join-Path $work 'host.out') -RedirectStandardError (Join-Path $work 'host.err')
    $hostExited = $hostProc.WaitForExit(20000)
    $childPid = if (Test-Path $pidFile) { [int](Get-Content $pidFile -Raw).Trim() } else { 0 }
    $childAlive = $childPid -gt 0 -and [bool](Get-Process -Id $childPid -ErrorAction SilentlyContinue)
    Test-Case "the task's conhost --headless exits after the pass while the launched child is still running" ($hostExited -and $childAlive) "conhostExited=$hostExited childAlive=$childAlive"
    if ($childPid -gt 0) { Stop-Process -Id $childPid -Force -ErrorAction SilentlyContinue }
    if (-not $hostExited) { $hostProc.Kill($true) }
}

Write-Case "No window: no launch under scripts/ (tests included) opens a window"
$scriptsDir = Join-Path $script:RepoRoot 'scripts'
$all = @()
foreach ($f in (Get-ChildItem -LiteralPath $scriptsDir -Recurse -Filter *.ps1 -File)) {
    # Other tests create and delete transient scripts/tests files while this one runs: a file gone
    # between listing and reading is skipped, not a failure.
    $text = try { [System.IO.File]::ReadAllText($f.FullName) } catch [System.IO.FileNotFoundException] { $null }
    if ($null -eq $text) { continue }
    $all += Get-NoWindowProblems $text ($f.FullName.Substring($scriptsDir.Length + 1))
}
Test-Case "every Start-Process / ProcessStartInfo in scripts/ is windowless" ($all.Count -eq 0) ($all -join "`n")

Complete-Tests

