# Parses and validates the structured remediation classification a reviewer stamps into a
# `CHANGES_REQUESTED` verdict body.
#
# Why this exists
# ----------------
# On a game-repository PR, a `CHANGES_REQUESTED` verdict said (in free text) that no code defect was
# established and the independent `verify` run never completed because of broken toolchain
# proxies. The PR route had exactly one action for any fresh
# `CHANGES_REQUESTED` - `FIX_REVIEW` - and the dispatcher read that as "send an implementer",
# because that is what `FIX_REVIEW` had always meant in practice. The verdict actually needed
# a reviewer retry on a working toolchain, not a code fix; nobody's code was ever broken. The
# tracker action was ambiguous by construction: it collapsed three structurally different
# outcomes (a real code defect, an incomplete independent check, a broken environment) onto one
# name, and left the routing decision to whoever read the free-text `reason`.
#
# What this file adds
# --------------------
# A reviewer's `CHANGES_REQUESTED` body carries one machine-readable line, the same "stamp"
# shape `scripts/lib/claim-holder.ps1`'s `rfg-review-session:` line already uses - a
# `key: value` line anywhere in the body, parsed with an anchored regex, not by
# interpreting the surrounding prose:
#
#   rfg-remediation: FIX_CODE | RETRY_REVIEW | FIX_ENV | UPDATE_TASK_SCOPE |
#                      ARCHITECTURE_REVIEW | OWNER_DECISION
#
# The first three values are the structurally different remediations a `CHANGES_REQUESTED`
# verdict can require. The last three extend that same vocabulary for a red
# fail-closed task-scope/architecture gate. Its three route values require both a structured
# reason code and evidence coordinates; free prose is never the routing source.
#
#   FIX_CODE      - a concrete finding against the diff itself. Routes to the implementer.
#   RETRY_REVIEW  - the independent check the reviewer ran did not complete (crashed,
#                   timed out, was cut short by its own tooling) before a verdict was needed,
#                   with no code defect established. Routes back to a reviewer, on a working
#                   toolchain - never to an implementer who has nothing to fix.
#   FIX_ENV       - the reviewer reproduced a genuine environment/toolchain fault (a broken
#                   dependency proxy, a missing local tool, a broken CI runner) that blocks
#                   running the check at all. Routes to whoever owns the environment/tooling,
#                   never to product code (worker.md's "Filing issues": a fix needing a new
#                   mechanism is a separate issue, not a detour in the PR under review).
#
# `next_role` is deliberately NOT a second field a reviewer types by hand: the value would
# either duplicate `remediation` (drift risk - a reviewer could type `FIX_CODE` next to
# `next_role: reviewer` and nothing would catch the mismatch) or invite a fourth, freeform
# role vocabulary this file would then have to validate separately. One classification, one
# deterministic mapping (`Get-RemediationRole` below) is the single source of truth for both
# "what kind of fix" and "which role acts" - see docs/protocol.md's `review-verdict-v1`
# section for the mapping table.
#
# Fail-closed by construction: a body with no recognizable
# `rfg-remediation:` line, or one whose value is not in the canonical vocabulary, parses to
# `$null` here. The PR route treated that as `NEEDS_TRIAGE` - never a silent
# fallback to sending an implementer, which is exactly the defect this issue exists to fix.
#
# No `#Requires -Version 7`: dot-sourced by pwsh 7 callers, but kept dependency-free (no version-specific syntax) so it can be reused by
# Windows PowerShell 5.1 tooling later without a rewrite, the same posture
# `scripts/lib/claim-holder.ps1` documents for itself.

$script:RemediationStampPattern = '(?m)^rfg-remediation:\s*(\S.*?)\s*$'
$script:RemediationReasonPattern = '(?m)^rfg-remediation-reason:\s*([a-z][a-z0-9-]*)\s*$'
$script:RemediationEvidencePattern = '(?m)^rfg-remediation-evidence:\s*(\S.*?)\s*$'
$script:TaskScopeRemediations = @('UPDATE_TASK_SCOPE', 'ARCHITECTURE_REVIEW', 'OWNER_DECISION')
$script:TaskScopeReasonCodes = @{
    UPDATE_TASK_SCOPE    = @('existing-contract-unambiguous')
    ARCHITECTURE_REVIEW  = @('new-boundary-multiple-options')
    OWNER_DECISION       = @('product-policy', 'priority', 'budget', 'external-rights', 'credential', 'risk', 'irreversible', 'owner-only-boundary')
}

# Order matters only for documentation/enumeration purposes (e.g. error messages); membership
# is what `Test-ValidRemediation` checks.
$script:ValidRemediations = @('FIX_CODE', 'RETRY_REVIEW', 'FIX_ENV', 'UPDATE_TASK_SCOPE', 'ARCHITECTURE_REVIEW', 'OWNER_DECISION')

function Get-OwnerDecisionReasonCodes { return @($script:TaskScopeReasonCodes['OWNER_DECISION']) }

function Get-ValidRemediations { return @($script:ValidRemediations) }

function Test-ValidRemediation {
    param([string]$Remediation)
    if ([string]::IsNullOrWhiteSpace($Remediation)) { return $false }
    return ($script:ValidRemediations -ccontains $Remediation.Trim())
}

# Returns the exact value stamped in `$Body`'s `rfg-remediation:` line, case-sensitive and
# unvalidated, or `$null` when no such line exists at all. Split from `Test-ValidRemediation`
# on purpose: a caller that wants to distinguish "no stamp" from "stamp present but not one of
# the three known values" (both fail-closed the same way in the PR route, but a test or
# a future diagnostic may want to tell them apart) can call this alone.
function Get-ReviewRemediation {
    param([string]$Body)

    if ([string]::IsNullOrWhiteSpace($Body)) { return $null }
    # The stamp is the first word. A reviewer's trailing note such as
    # "FIX_CODE (the fix is a PR-body edit only)." is commentary, not part of the value; an
    # unknown first word still fails Test-ValidRemediation, so this stays fail-closed.
    if ($Body -match $script:RemediationStampPattern) { return (($Matches[1].Trim() -split '[\s(]', 2)[0]).TrimEnd('.', ',', ';', ':') }
    return $null
}

# Returns the fully structured scope route, or $null when this is not a scope route or any
# required coordinate is absent/invalid. This lets the existing three review routes remain
# backwards-compatible while making task-scope escalation fail closed.
function Get-TaskScopeEscalation {
    param([string]$Body)

    $action = Get-ReviewRemediation -Body $Body
    if ($script:TaskScopeRemediations -notcontains $action) { return $null }
    if ($Body -notmatch $script:RemediationReasonPattern) { return $null }
    $reasonCode = $Matches[1].Trim()
    if ($script:TaskScopeReasonCodes[$action] -notcontains $reasonCode) { return $null }
    if ($Body -notmatch $script:RemediationEvidencePattern) { return $null }
    $evidence = $Matches[1].Trim()
    if ([string]::IsNullOrWhiteSpace($evidence)) { return $null }

    return [pscustomobject]@{
        action      = $action
        next_role   = Get-RemediationRole $action
        reason_code = $reasonCode
        evidence    = $evidence
    }
}

# The single deterministic mapping from a validated remediation value to the role that acts on
# it (the "required next role"). Returns `$null` for anything not in
# `Get-ValidRemediations` - callers must not guess a role for an unrecognized/unvalidated
# value; that is exactly the fail-closed behavior `NEEDS_TRIAGE` depends on.
function Get-RemediationRole {
    param([string]$Remediation)

    if (-not (Test-ValidRemediation $Remediation)) { return $null }
    switch ($Remediation.Trim()) {
        'FIX_CODE' { return 'implementer' }
        'RETRY_REVIEW' { return 'reviewer' }
        'FIX_ENV' { return 'environment-owner' }
        'UPDATE_TASK_SCOPE' { return 'pm' }
        'ARCHITECTURE_REVIEW' { return 'architecture-reviewer' }
        'OWNER_DECISION' { return 'owner' }
    }
}
