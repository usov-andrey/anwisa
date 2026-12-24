# Regression for _harness.ps1's Invoke-ScriptInProcess (moved from the golden copy).
#
# Proves: output of every stream is collected, the script's own `exit` code is returned, a thrown
# error becomes exit code 1 with its message in the output, and parameters are splatted.

. "$PSScriptRoot\_harness.ps1"

$script:InProcRoot = Join-Path $script:LockRoot "harness-inprocess-scratch"
New-Item -ItemType Directory -Force -Path $script:InProcRoot | Out-Null

function New-InProcScript([string]$Name, [string]$Body) {
    $path = Join-Path $script:InProcRoot "$Name.ps1"
    [System.IO.File]::WriteAllText($path, $Body, [System.Text.UTF8Encoding]::new($false))
    return $path
}

Write-Case "exit code and output of a normal script"
$ok = New-InProcScript "exits-3" "param([string]`$Word = 'none')`nWrite-Output `"out:`$Word`"`nWrite-Warning 'warned'`nexit 3`n"
$r = Invoke-ScriptInProcess $ok @{ Word = 'hello' }
Test-Case "exit code is the script's exit" ($r.ExitCode -eq 3) "code: $($r.ExitCode)"
Test-Case "parameters are splatted" ($r.Output -match 'out:hello') "output: $($r.Output)"
Test-Case "warning stream is collected" ($r.Output -match 'warned') "output: $($r.Output)"

Write-Case "a script that finishes without exit reports 0"
$quiet = New-InProcScript "no-exit" "Write-Output 'done'`n"
$r = Invoke-ScriptInProcess $quiet
Test-Case "exit code is 0" ($r.ExitCode -eq 0) "code: $($r.ExitCode)"

Write-Case "a throwing script reports 1 with the message"
$bad = New-InProcScript "throws" "throw 'boom-marker'`n"
$r = Invoke-ScriptInProcess $bad
Test-Case "exit code is 1" ($r.ExitCode -eq 1) "code: $($r.ExitCode)"
Test-Case "message is in the output" ($r.Output -match 'boom-marker') "output: $($r.Output)"

Complete-Tests
