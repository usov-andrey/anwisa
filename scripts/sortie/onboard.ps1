#Requires -Version 7
# Compatibility entry point until O14 part 14. Bind named parameters before forwarding.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$InputsFile,
    [Parameter(Mandatory)][string]$SortieBinary,
    [string]$AnwisaSource = (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)),
    [string]$RepositorySource
)
$ErrorActionPreference = 'Stop'
& (Join-Path $PSScriptRoot '../anwisa/onboard.ps1') @PSBoundParameters
exit $LASTEXITCODE
