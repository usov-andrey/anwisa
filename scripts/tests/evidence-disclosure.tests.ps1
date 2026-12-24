# Pester regression for scripts/lib/evidence-disclosure.ps1 and its two runners (moved up from a
# game repository). The context names are an adapter value, so every case passes its own list.
Describe 'evidence disclosure' {
    BeforeAll {
        $scripts = Split-Path -Parent $PSScriptRoot
        . (Join-Path $scripts 'lib/evidence-disclosure.ps1')
        $ru = { param([int[]]$c) -join ($c | ForEach-Object { [char]$_ }) }
        $script:missing = & $ru 0x43E, 0x442, 0x441, 0x443, 0x442, 0x441, 0x442, 0x432, 0x443, 0x435, 0x442
        $script:partial = & $ru 0x447, 0x430, 0x441, 0x442, 0x438, 0x447, 0x43D, 0x43E
        $script:contexts = @('evidence-required', 'ui-geometry-audit', 'first-cave-playthrough')
    }
    It 'fails when any evidence context is red and the PR has no linked disclosure' {
        $checks = @([pscustomobject]@{ name = 'ui-geometry-audit'; conclusion = 'FAILURE' })
        (Get-EvidenceDisclosureVerdict -Body 'Fixes #1677' -Checks $checks -Contexts $contexts).State | Should -Be 'failure'
    }

    It 'accepts a linked partial or absent evidence declaration' {
        $checks = @([pscustomobject]@{ name = 'first-cave-playthrough'; conclusion = 'FAILURE' })
        (Get-EvidenceDisclosureVerdict -Body "evidence $partial - tooling defect #1632" -Checks $checks -Contexts $contexts).State | Should -Be 'success'
        (Get-EvidenceDisclosureVerdict -Body "evidence ${missing}: Capture held by #1603" -Checks $checks -Contexts $contexts).State | Should -Be 'success'
    }

    It 'rejects an unlinked declaration and a link on another line' {
        $checks = @([pscustomobject]@{ name = 'evidence-required'; conclusion = 'FAILURE' })
        (Get-EvidenceDisclosureVerdict -Body "evidence $missing`nFixes #1677" -Checks $checks -Contexts $contexts).State | Should -Be 'failure'
    }

    It 'every linked declaration form discloses; a complete or unlinked one does not' {
        $checks = @([pscustomobject]@{ name = 'ui-geometry-audit'; conclusion = 'FAILURE' })
        foreach ($body in @('evidence partial: tooling defect #1632', "evidence: $partial, #5", "evidence $missing o/r#7", 'evidence missing https://github.com/o/r/issues/9')) {
            (Get-EvidenceDisclosureVerdict -Body $body -Checks $checks -Contexts $contexts).State | Should -Be 'success'
        }
        foreach ($body in @('evidence complete #11', "evidence $missing", 'Fixes #3')) {
            (Get-EvidenceDisclosureVerdict -Body $body -Checks $checks -Contexts $contexts).State | Should -Be 'failure'
        }
    }

    It 'passes when evidence is green or pending' {
        $checks = @([pscustomobject]@{ name = 'evidence-required'; conclusion = 'SUCCESS' }, [pscustomobject]@{ name = 'ui-geometry-audit'; conclusion = $null })
        (Get-EvidenceDisclosureVerdict -Body '' -Checks $checks -Contexts $contexts).State | Should -Be 'success'
    }

    It 'ignores a red check that is not one of the target contexts, and reads commit-status shape' {
        $other = @([pscustomobject]@{ name = 'lint'; conclusion = 'FAILURE' })
        (Get-EvidenceDisclosureVerdict -Body '' -Checks $other -Contexts $contexts).State | Should -Be 'success'
        $status = @([pscustomobject]@{ context = 'ui-geometry-audit'; state = 'error' })
        (Get-EvidenceDisclosureVerdict -Body '' -Checks $status -Contexts $contexts).State | Should -Be 'failure'
    }

    It 'reads the context names from the target factory.json and tolerates a missing key or file' {
        $config = Join-Path $TestDrive 'factory.json'
        '{ "evidenceContexts": ["a-ctx", "b-ctx"] }' | Set-Content -LiteralPath $config
        @(Get-EvidenceDisclosureContexts -ConfigPath $config) | Should -Be @('a-ctx', 'b-ctx')
        '{ "pin": "x" }' | Set-Content -LiteralPath $config
        @(Get-EvidenceDisclosureContexts -ConfigPath $config).Count | Should -Be 0
        @(Get-EvidenceDisclosureContexts -ConfigPath (Join-Path $TestDrive 'none.json')).Count | Should -Be 0
    }

    It 'resolves an empty workflow_run PR list and publishes the current-head status' {
        $eventPath = Join-Path $TestDrive 'workflow-event.json'
        @{ workflow_run = @{ head_sha = 'abc123'; pull_requests = @() } } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $eventPath
        $config = Join-Path $TestDrive 'game-factory.json'
        '{ "evidenceContexts": ["ui-geometry-audit"] }' | Set-Content -LiteralPath $config
        $global:FakeGhCalls = [System.Collections.Generic.List[string]]::new()
        $global:FakeDisclosureBody = "evidence $partial : defect #1632"
        function global:gh {
            $global:FakeGhCalls.Add(($args -join ' '))
            $global:LASTEXITCODE = 0
            if ($args[0] -eq 'api' -and $args[1] -like '*/commits/*/pulls') { return '1682' }
            if ($args[0] -eq 'pr' -and $args[1] -eq 'view') {
                return (@{ body = $global:FakeDisclosureBody; headRefOid = 'fedcba'; statusCheckRollup = @(@{ name = 'ui-geometry-audit'; conclusion = 'FAILURE' }) } | ConvertTo-Json -Depth 5 -Compress)
            }
            if ($args[0] -eq 'api' -and $args[1] -like '*/statuses/*') { return '{}' }
            throw "unexpected gh call: $($args -join ' ')"
        }
        try {
            & (Join-Path $scripts 'evidence-disclosure-workflow.ps1') -EventPath $eventPath -Repo 'o/game' -ConfigPath $config
            $global:FakeGhCalls.Count | Should -Be 3
            $global:FakeGhCalls[0] | Should -Match 'commits/abc123/pulls'
            $global:FakeGhCalls[2] | Should -Match 'statuses/fedcba'
            $global:FakeGhCalls[2] | Should -Match 'state=success'
        }
        finally {
            Remove-Item Function:\gh -ErrorAction SilentlyContinue
            Remove-Variable FakeGhCalls, FakeDisclosureBody -Scope Global -ErrorAction SilentlyContinue
        }
    }
}
