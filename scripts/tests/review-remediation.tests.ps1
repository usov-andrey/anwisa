# Regression for scripts/lib/review-remediation.ps1: the structured
# `rfg-remediation:` classification a reviewer stamps into a CHANGES_REQUESTED verdict body,
# and the deterministic remediation -> role mapping the PR route relied on.

if (-not $env:ANWISA_PESTER_SELFRUN) {
    . (Join-Path $PSScriptRoot "helpers\invoke-pester-selfrun.ps1")
    Invoke-PesterSelfRunOrExit -ScriptPath $PSCommandPath
}

Describe 'review-remediation.ps1' {
    BeforeAll {
        . (Join-Path (Split-Path -Parent $PSScriptRoot) 'lib\review-remediation.ps1')
    }

    It 'parses a stamp line anywhere in a multi-line body' {
        $body = "file.ps1:10 - wrong bound.`n`nMore prose here.`n`nrfg-remediation: FIX_CODE`n"
        Get-ReviewRemediation -Body $body | Should -Be 'FIX_CODE'
    }

    # Live cloud-reviewer stamps that gh-reviewer once refused (exit 2).
    It "reads the first word of a stamp with a trailing note: '<_>'" -ForEach @(
        'rfg-remediation: FIX_CODE (the fix is a PR-body edit only).',
        'rfg-remediation: FIX_CODE (the fix is a PR-body edit; no new commit)',
        'rfg-remediation: FIX_CODE.'
    ) {
        Get-ReviewRemediation -Body "Finding.`n`n$_`n" | Should -BeExactly 'FIX_CODE'
    }

    It 'an unknown first word with a note still fails validation (fail-closed)' {
        $value = Get-ReviewRemediation -Body "rfg-remediation: FIX_DESCRIPTION (body edit)`n"
        $value | Should -BeExactly 'FIX_DESCRIPTION'
        Test-ValidRemediation $value | Should -BeFalse
    }

    It 'returns $null when no stamp line is present at all (legacy verdict)' {
        Get-ReviewRemediation -Body 'No defect established; verify did not finish.' | Should -BeNullOrEmpty
    }

    It 'returns $null for an empty or whitespace-only body' {
        Get-ReviewRemediation -Body '' | Should -BeNullOrEmpty
        Get-ReviewRemediation -Body '   ' | Should -BeNullOrEmpty
    }

    It 'does not match a stamp-like phrase that is not its own line (line-anchored, like claim-holder''s own stamp)' {
        $body = 'Someone wrote "rfg-remediation: FIX_CODE" mid-sentence, not as the verdict line.'
        Get-ReviewRemediation -Body $body | Should -BeNullOrEmpty
    }

    # -ForEach, not a plain `foreach` around `It` (Pester's own recommended data-driven
    # shape): a bare PowerShell loop variable is out of scope by the time Pester actually
    # runs each deferred `It` block, so every generated test silently saw $value as $null.
    It "Test-ValidRemediation accepts '<_>'" -ForEach @('FIX_CODE', 'RETRY_REVIEW', 'FIX_ENV', 'UPDATE_TASK_SCOPE', 'ARCHITECTURE_REVIEW', 'OWNER_DECISION') {
        Test-ValidRemediation $_ | Should -BeTrue
    }

    It 'Test-ValidRemediation rejects an unknown value' {
        Test-ValidRemediation 'FIX_REVIEW' | Should -BeFalse
    }

    It 'Test-ValidRemediation rejects $null/empty' {
        Test-ValidRemediation $null | Should -BeFalse
        Test-ValidRemediation '' | Should -BeFalse
    }

    It 'Test-ValidRemediation is case-sensitive (no silent normalization)' {
        Test-ValidRemediation 'fix_code' | Should -BeFalse
    }

    It 'Get-RemediationRole maps each valid value to its one deterministic role' {
        Get-RemediationRole 'FIX_CODE' | Should -Be 'implementer'
        Get-RemediationRole 'RETRY_REVIEW' | Should -Be 'reviewer'
        Get-RemediationRole 'FIX_ENV' | Should -Be 'environment-owner'
        Get-RemediationRole 'UPDATE_TASK_SCOPE' | Should -Be 'pm'
        Get-RemediationRole 'ARCHITECTURE_REVIEW' | Should -Be 'architecture-reviewer'
        Get-RemediationRole 'OWNER_DECISION' | Should -Be 'owner'
    }

    It 'Get-RemediationRole returns $null for an unrecognized value (fail-closed, no guessed role)' {
        Get-RemediationRole 'SOMETHING_ELSE' | Should -BeNullOrEmpty
        Get-RemediationRole $null | Should -BeNullOrEmpty
    }

    It 'Get-ValidRemediations names the shared review and task-scope vocabulary' {
        (Get-ValidRemediations | Sort-Object) | Should -Be (@('FIX_CODE', 'FIX_ENV', 'RETRY_REVIEW', 'UPDATE_TASK_SCOPE', 'ARCHITECTURE_REVIEW', 'OWNER_DECISION') | Sort-Object)
    }

    It 'game-repository fixture deterministically routes an unowned helper in an existing presentation module to PM, never owner' {
        $body = "rfg-remediation: UPDATE_TASK_SCOPE`nrfg-remediation-reason: existing-contract-unambiguous`nrfg-remediation-evidence: contracts/presentation-module.md:42"
        $route = Get-TaskScopeEscalation -Body $body
        $route.action | Should -Be 'UPDATE_TASK_SCOPE'
        $route.next_role | Should -Be 'pm'
        $route.reason_code | Should -Be 'existing-contract-unambiguous'
    }

    It 'cross-module fixture routes multiple valid boundaries to an independent architecture reviewer' {
        $body = "rfg-remediation: ARCHITECTURE_REVIEW`nrfg-remediation-reason: new-boundary-multiple-options`nrfg-remediation-evidence: contracts/modules.md:18"
        (Get-TaskScopeEscalation -Body $body).next_role | Should -Be 'architecture-reviewer'
    }

    It 'budget fixture is the only owner route and requires structured evidence' {
        $body = "rfg-remediation: OWNER_DECISION`nrfg-remediation-reason: budget`nrfg-remediation-evidence: issue#597"
        (Get-TaskScopeEscalation -Body $body).next_role | Should -Be 'owner'
        Get-TaskScopeEscalation -Body 'rfg-remediation: OWNER_DECISION' | Should -BeNullOrEmpty
    }
}
