# Pester test for the UNMOCKED process-ancestry identity helpers in scripts/gh-reviewer.ps1.
# gh-reviewer-self-approval.tests.ps1 mocks
# Get-RegisteredAgentIdsInCallerAncestry; this file exercises the real function against a
# temporary registry root.
#
# Honest ceiling: the registry only sees a registered process that is a LIVE ANCESTOR of the
# gh-reviewer call. A registration made by an earlier, already-exited tool-call shell is not seen,
# so a session that changes ANWISA_AGENT between calls is not refused by this check. Binding a
# long-lived session identity is a separate mechanism (separate issue), not part of this tranche.

if (-not $env:ANWISA_PESTER_SELFRUN) {
    . (Join-Path $PSScriptRoot "helpers\invoke-pester-selfrun.ps1")
    Invoke-PesterSelfRunOrExit -ScriptPath $PSCommandPath
}

Describe "gh-reviewer.ps1 caller-ancestry identity (unmocked)" {

    BeforeAll {
        . (Join-Path (Split-Path -Parent $PSScriptRoot) "gh-reviewer.ps1") -Action approve -Repo "owner/repo" -PR 0
        $script:Root = Join-Path ([System.IO.Path]::GetTempPath()) ("ancestry-1262-" + [guid]::NewGuid().ToString("N"))
        New-Item -ItemType Directory -Force -Path $script:Root | Out-Null
    }

    AfterAll {
        Remove-Item -LiteralPath $script:Root -Recurse -Force -ErrorAction SilentlyContinue
    }

    It "returns the agent id registered for this very process (a live ancestor of the call)" {
        $me = Get-Process -Id $PID
        Register-OwnedProcess -Process $me -RepoRoot $script:Root -AgentId "wrk-self-1262"

        @(Get-RegisteredAgentIdsInCallerAncestry -RepoRoot $script:Root) | Should -Contain "wrk-self-1262"
    }

    It "does not return a record whose process has exited or whose start time does not match" {
        $rec = [pscustomobject]@{ pid = 999999; startTimeTicks = 1; agentId = "wrk-gone-1262" } | ConvertTo-Json -Compress
        $dir = Join-Path $script:Root ".state\pids"
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        Add-Content -LiteralPath (Join-Path $dir "wrk-gone-1262.txt") -Value $rec -Encoding utf8

        $me = Get-Process -Id $PID
        $stale = [pscustomobject]@{ pid = $PID; startTimeTicks = ($me.StartTime.Ticks + 12345); agentId = "wrk-reused-pid-1262" } | ConvertTo-Json -Compress
        Add-Content -LiteralPath (Join-Path $dir "wrk-reused-pid-1262.txt") -Value $stale -Encoding utf8

        $ids = @(Get-RegisteredAgentIdsInCallerAncestry -RepoRoot $script:Root)
        $ids | Should -Not -Contain "wrk-gone-1262"
        $ids | Should -Not -Contain "wrk-reused-pid-1262"
    }
}
