# Install the rule before rendering. Onboard seeds the baseline after other generated
# files are written, so the initial snapshot reflects the tree the pin PR delivers.
[CmdletBinding()]
param([Parameter(Mandatory)][string]$TargetPath)
$ErrorActionPreference = 'Stop'
$agents = Join-Path $TargetPath 'AGENTS.md'
$before = if (Test-Path -LiteralPath $agents) { [IO.File]::ReadAllText($agents) } else { $null }
& python3 -IB (Join-Path $PSScriptRoot '../consumer-language.py') rule $TargetPath
if ($LASTEXITCODE -ne 0) { throw 'Could not migrate the consumer language policy.' }
if ($before -ceq [IO.File]::ReadAllText($agents)) { Write-Host '4129-consumer-language: skipped: AGENTS.md already has the language rule' }
else { Write-Host '4129-consumer-language: installed the language rule in AGENTS.md' }
