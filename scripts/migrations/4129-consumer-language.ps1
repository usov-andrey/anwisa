# Install the rule before rendering. Onboard seeds the baseline after other generated
# files are written, so the initial snapshot reflects the tree the pin PR delivers.
[CmdletBinding()]
param([Parameter(Mandatory)][string]$TargetPath)
$ErrorActionPreference = 'Stop'
& python3 -IB (Join-Path $PSScriptRoot '../consumer-language.py') rule $TargetPath
if ($LASTEXITCODE -ne 0) { throw 'Could not migrate the consumer language policy.' }
