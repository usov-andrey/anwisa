# Runs from the trusted default branch on completion of an evidence
# workflow. It publishes one non-required commit status on the current PR head. No PR code is checked
# out or executed with the write-capable workflow_run token. The evidence context names are read from
# the target's `.anwisa/factory.json` (`evidenceContexts`), not from this script.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][int]$PRNumber,
    [string]$Repo = $env:GITHUB_REPOSITORY,
    [string]$ConfigPath = (Join-Path (Get-Location).Path '.anwisa/factory.json')
)

$ErrorActionPreference = 'Stop'
if (-not $Repo) { throw 'Repo is required' }
. "$PSScriptRoot/lib/evidence-disclosure.ps1"

$prJson = & gh pr view $PRNumber -R $Repo --json body,headRefOid,statusCheckRollup
if ($LASTEXITCODE -ne 0) { throw "Could not read PR #$PRNumber" }
$pr = $prJson | ConvertFrom-Json
if (-not $pr.headRefOid) { throw "PR #$PRNumber has no head SHA" }
$contexts = @(Get-EvidenceDisclosureContexts -ConfigPath $ConfigPath)
$verdict = Get-EvidenceDisclosureVerdict -Body $pr.body -Checks @($pr.statusCheckRollup) -Contexts $contexts
$ghArgs = @('api', "repos/$Repo/statuses/$($pr.headRefOid)", '-f', "state=$($verdict.State)", '-f', 'context=evidence-disclosure', '-f', "description=$($verdict.Description)")
& gh @ghArgs | Out-Null
if ($LASTEXITCODE -ne 0) { throw "Could not publish evidence-disclosure status for PR #$PRNumber" }
Write-Host "evidence-disclosure: $($verdict.State) ($($verdict.Description)); red=$($verdict.Red -join ',')"
if ($verdict.State -eq 'failure') { exit 1 }
