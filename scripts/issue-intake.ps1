#Requires -Version 7
# Files a new issue the way every agent must: born with no `status:*`, never on
# `status:next`; an open issue with the same -Fingerprint gets a comment instead of a twin.
# The PM decides where it goes (docs/roles/pm.md, "Triage of agent-filed tasks"). The one exception:
# -Label main-red (a failing test on origin/main) is born status:next + wave:0 + main-red.
#
#   pwsh scripts/issue-intake.ps1 -Repo owner/repo -Title '...' -BodyFile body.md `
#       -Label 'type:defect,found-by:agent' [-Fingerprint 'test:scripts/tests/foo.tests.ps1']
# For a failing test on origin/main use -Label 'type:defect,found-by:audit,main-red'.
#
# -SourceIssue N inherits the source's open milestone (also inferred from Remainder #N,
# Prerequisite #N, Parent: #N or the current Sortie run). Never assign a closed milestone
# or no-roadmap. Missing/closed source milestones are logged for controller assignment.
# -UrgentReason (main-red | conveyor-blocker | all-agents-stopped) asks the loop to start the PM
# triage session in its next pass instead of the hourly round. Prints the issue URL.
# A game-repo task naming an anwisa issue with area:ci|area:tooling|type:process and no
# wires/paired marker body line (see lib/issue-intake.ps1) is refused.
# The supplier repository itself (lib/supplier-repo.ps1) is refused before any GitHub call: it
# accepts no automatically filed issues or automated report comments on issues (ADR-014).
# Exit: 0 filed or commented, 1 gh failure or refused.

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Repo,
    [Parameter(Mandatory = $true)][string]$Title,
    [string]$BodyFile,
    [string]$Body = '',
    [string[]]$Label = @(),
    [string]$Milestone,
    [int]$SourceIssue = 0,
    [string]$Fingerprint,
    [ValidateSet('', 'main-red', 'conveyor-blocker', 'all-agents-stopped')][string]$UrgentReason = '',
    [string]$GhPath
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib\gh-encoding.ps1')
. (Join-Path $PSScriptRoot 'lib\gh.ps1')
. (Join-Path $PSScriptRoot 'lib\issue-intake.ps1')
. (Join-Path $PSScriptRoot 'lib\issue-body-requirements.ps1')

function Invoke-IssueIntakeMain {
    if (Test-AnwisaSupplierRepo -Repo $Repo) { Write-Host "issue-intake: refused - $(Get-AnwisaSupplierNoFilingMessage -Repo $Repo)" -ForegroundColor Red; return 1 }
    $sourceError = Get-IntakeDefectSourceError -Labels (ConvertTo-IntakeLabels -Labels $Label)
    if ($sourceError) { Write-Host "issue-intake: refused - $sourceError" -ForegroundColor Red; return 1 }
    Set-GhOutputEncoding
    $gh = Resolve-GhExe -GhPath $GhPath
    $text = if ($BodyFile) { Get-Content -LiteralPath $BodyFile -Raw -Encoding UTF8 } else { $Body }
    # Flag (not refuse) a body the claim would send back to the backlog.
    $loopGaps = @(Get-IssueBodyLoopGaps -Body $text)
    if ($loopGaps.Count -gt 0) { Write-Host "issue-intake: warning, the claim will refuse this body - body not ready: $(Format-IssueBodyGaps -Gaps $loopGaps)" -ForegroundColor Yellow }
    # A pipeline-rule task is done in anwisa only; a game repo may only wire it in.
    $v = Get-IntakeRuleViolation -Repo $Repo -Title $Title -Body $text -Labels $Label -ClosedAnwisaIssues @(Get-IntakeClosedPairs -GhExe $gh -Body $text)
    if ($v.Violates) { Write-Host "issue-intake: refused - $($v.Message)" -ForegroundColor Red; return 1 }
    $r = New-IntakeIssue -GhExe $gh -Repo $Repo -Title $Title -Body $text -Labels $Label -Milestone $Milestone -SourceIssue $SourceIssue -Fingerprint $Fingerprint -UrgentReason $UrgentReason
    if ($r.ExitCode -ne 0) { Write-Host "issue-intake: $($r.Action) failed: $($r.Output) $($r.StdErr)" -ForegroundColor Red; return 1 }
    [Console]::Out.WriteLine("issue-intake: $($r.Action) $($r.Output)")
    return 0
}

if ($MyInvocation.InvocationName -ne '.') { exit (Invoke-IssueIntakeMain) }
