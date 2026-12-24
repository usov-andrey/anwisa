# Child of gh-utf8-push-outcome.tests.ps1: decodes the fake gh's UTF-8 through Invoke-Gh under a
# legacy console codepage that the caller set before this script started, and writes the decoded text to -OutFile.
param([Parameter(Mandatory)][string]$OutFile, [Parameter(Mandatory)][string]$Fake)
$ErrorActionPreference = 'Stop'
$lib = Join-Path $PSScriptRoot '..\..\lib'
. (Join-Path $lib 'gh-encoding.ps1')
. (Join-Path $lib 'gh.ps1')
$pwsh = (Get-Process -Id $PID).Path
$r = Invoke-Gh -GhExe $pwsh -GhArgs @('-NoProfile', '-File', $Fake)
[System.IO.File]::WriteAllText($OutFile, [string]$r.Output, (New-Object System.Text.UTF8Encoding($false)))
