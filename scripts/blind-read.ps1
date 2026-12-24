#Requires -Version 7
# The isolated reader entry point for Sortie.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][int]$PRNumber,
    [Parameter(Mandatory)][string]$Repo,
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot),
    [string]$BriefFile,
    [string]$Model,
    [int]$TimeoutSeconds = 600
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib/owned-process.ps1')
$agent = "blind-read-$([guid]::NewGuid().ToString('N'))"
$self = Get-Process -Id $PID
Register-OwnedProcess -Process $self -RepoRoot $RepoRoot -AgentId $agent
try {
    $python = Get-Command python3 -CommandType Application -ErrorAction Stop | Select-Object -First 1
    $arguments = @('-B', (Join-Path $PSScriptRoot 'lib/blind_read.py'), '--pr', "$PRNumber", '--repo', $Repo,
        '--repo-root', $RepoRoot, '--timeout', "$TimeoutSeconds")
    if ($BriefFile) { $arguments += @('--brief', $BriefFile) }
    if ($Model) { $arguments += @('--model', $Model) }
    & $python.Source @arguments
    $code = $LASTEXITCODE
}
finally {
    Remove-OwnedProcessRecord -RepoRoot $RepoRoot -AgentId $agent -ProcessId $self.Id -StartTimeTicks $self.StartTime.Ticks
}
exit $code
