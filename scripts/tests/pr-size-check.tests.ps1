# Pester regression for scripts/pr-size-check.ps1 (AC-2/AC-3/AC-4/AC-5; REMOTE mode migrated
# off the fake-gh PATH shim under gate-canon.md Rule 1 item 2 / Rule 2).
#
# This file REPLACES the previous scripts/tests/pr-size-check.tests.ps1. LOCAL mode is still
# exercised against a REAL throwaway git repo (New-LocalFixture below) and a real `git diff
# --numstat` - not a hand-typed re-implementation of the counting logic, and not something
# fake-gh was ever involved in (LOCAL mode never calls `gh` at all). REMOTE mode now uses
# `Mock Invoke-Gh` in-process instead of scripts/tests/helpers/fake-gh-pr-size.cmd/.ps1 seeded
# from JSON state files - same displacement scripts/tests/rule-answer-check.tests.ps1 already
# went through first.
#
# Every case below is a straight port of the old harness file's own scenario (same fixture
# sizes, same PR bodies, same assertions) - only the mechanism changed, per this task's own
# boundary (do not change the check's logic - only the wiring around it moves).

if (-not $env:ANWISA_PESTER_SELFRUN) {
    . (Join-Path $PSScriptRoot "helpers\invoke-pester-selfrun.ps1")
    Invoke-PesterSelfRunOrExit -ScriptPath $PSCommandPath
}

Describe "pr-size-check.ps1 (Mock Invoke-Gh for REMOTE mode, no fake-gh PATH shim)" {

    BeforeAll {
        $script:CheckScript = Join-Path (Split-Path -Parent $PSScriptRoot) "pr-size-check.ps1"
        $script:Utf8NoBom = [System.Text.UTF8Encoding]::new($false)
        $script:FixtureRoot = Join-Path ([System.IO.Path]::GetTempPath()) "rfg-pr-size-pester-$([guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Force -Path $script:FixtureRoot | Out-Null

        # Dot-sourced with no arguments - every param here is optional at the top level.
        # Every real scenario below calls Invoke-PrSizeCheckMain directly.
        . $script:CheckScript

        function script:New-FileEntry([string]$Filename, [string]$Status, [int]$Additions, [int]$Deletions) {
            return [pscustomobject]@{ filename = $Filename; status = $Status; additions = $Additions; deletions = $Deletions }
        }

        # --- LOCAL mode fixture helpers (real git repos, same style as
        # pre-push-stale-main.tests.ps1's Invoke-GitQuiet/New-*Fixture helpers) -----------------
        function script:Invoke-GitQuiet {
            param([string]$WorkDir, [string[]]$GitArgs)
            Push-Location $WorkDir
            try {
                $prevEap = $ErrorActionPreference
                $ErrorActionPreference = 'Continue'
                try {
                    & git @GitArgs *> $null
                }
                finally {
                    $ErrorActionPreference = $prevEap
                }
                if ($LASTEXITCODE -ne 0) {
                    throw "git $($GitArgs -join ' ') failed with exit $LASTEXITCODE in $WorkDir"
                }
            }
            finally { Pop-Location }
        }

        function script:New-LocalFixture([string]$label) {
            $work = Join-Path $script:FixtureRoot ("$label-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
            Invoke-GitQuiet -WorkDir $script:FixtureRoot -GitArgs @('init', '-b', 'main', $work)
            Invoke-GitQuiet -WorkDir $work -GitArgs @('config', 'user.email', 'pr-size-test@example.invalid')
            Invoke-GitQuiet -WorkDir $work -GitArgs @('config', 'user.name', 'pr-size test')
            [System.IO.File]::WriteAllText((Join-Path $work "README.md"), "fixture for scripts/tests/pr-size-check.tests.ps1`n", $script:Utf8NoBom)
            Invoke-GitQuiet -WorkDir $work -GitArgs @('add', '-A')
            Invoke-GitQuiet -WorkDir $work -GitArgs @('commit', '-m', 'init: baseline')
            $baseSha = (& git -C $work rev-parse HEAD).Trim()
            return [pscustomobject]@{ Work = $work; BaseSha = $baseSha }
        }

        # Runs Invoke-PrSizeCheckMain with the process cwd set to the fixture worktree -
        # LOCAL mode's `git diff`/`git merge-base` calls are bare (no -C), so they read
        # whatever directory the caller is in, same as the pre-wrapper script did.
        function script:Invoke-LocalCheck([string]$WorkDir, [string]$BaseRef) {
            Push-Location $WorkDir
            try {
                $out = & { $script:exitCodeCapture = Invoke-PrSizeCheckMain -Base $BaseRef } 6>&1 | Out-String
                return [pscustomobject]@{ ExitCode = $script:exitCodeCapture; Output = $out }
            }
            finally { Pop-Location }
        }
    }

    BeforeEach {
        $script:PrBody = $null
        $script:PrFiles = @()
        $script:Seeded = $true

        Mock Invoke-Gh {
            param([string[]]$GhArgs)
            if (-not $script:Seeded) {
                return [pscustomobject]@{ ExitCode = 1; Output = "not found" }
            }
            if ($GhArgs[0] -eq 'pr' -and $GhArgs[1] -eq 'view') {
                $json = ([pscustomobject]@{ body = $script:PrBody } | ConvertTo-Json -Depth 10 -Compress)
                return [pscustomobject]@{ ExitCode = 0; Output = $json }
            }
            if ($GhArgs[0] -eq 'api') {
                $json = if (@($script:PrFiles).Count -eq 0) { "[]" } else { (@($script:PrFiles) | ConvertTo-Json -Depth 10 -Compress) }
                return [pscustomobject]@{ ExitCode = 0; Output = $json }
            }
            throw "unexpected gh invocation in this test: $($GhArgs -join ' ')"
        }
    }

    It "LOCAL mode: a diff under 500 lines after exclusions prints no warning and exits 0" {
        $fx = New-LocalFixture "small"
        [System.IO.File]::WriteAllText((Join-Path $fx.Work "NOTES.md"), (("line`n") * 50), $script:Utf8NoBom)
        Invoke-GitQuiet -WorkDir $fx.Work -GitArgs @('add', '-A')
        Invoke-GitQuiet -WorkDir $fx.Work -GitArgs @('commit', '-m', 'small change')

        $r = Invoke-LocalCheck -WorkDir $fx.Work -BaseRef $fx.BaseSha

        $r.ExitCode | Should -Be 0
        $r.Output | Should -Not -Match "WARNING"
    }

    It "LOCAL mode: a diff over 500 lines after exclusions prints a warning but still exits 0 (informational only, AC-3)" {
        $fx = New-LocalFixture "big"
        [System.IO.File]::WriteAllText((Join-Path $fx.Work "BIG.md"), (("line`n") * 600), $script:Utf8NoBom)
        Invoke-GitQuiet -WorkDir $fx.Work -GitArgs @('add', '-A')
        Invoke-GitQuiet -WorkDir $fx.Work -GitArgs @('commit', '-m', 'big change')

        $r = Invoke-LocalCheck -WorkDir $fx.Work -BaseRef $fx.BaseSha

        $r.ExitCode | Should -Be 0
        $r.Output | Should -Match "WARNING"
        $r.Output | Should -Match "PR size:"
    }

    It "LOCAL mode: files under mutation-proof/** are excluded from diff count" {
        $fx = New-LocalFixture "mutproof"
        $mutDir = Join-Path $fx.Work "mutation-proof/run-1"
        New-Item -ItemType Directory -Force -Path $mutDir | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $mutDir "report.json"), (("line`n") * 600), $script:Utf8NoBom)
        Invoke-GitQuiet -WorkDir $fx.Work -GitArgs @('add', '-A')
        Invoke-GitQuiet -WorkDir $fx.Work -GitArgs @('commit', '-m', 'mutation proof artifact')

        $r = Invoke-LocalCheck -WorkDir $fx.Work -BaseRef $fx.BaseSha

        $r.ExitCode | Should -Be 0
        $r.Output | Should -Not -Match "WARNING"
    }

    It "REMOTE mode: total <= 500 lines passes with OK, no explanation needed" {
        $script:PrBody = "A small, focused change."
        $script:PrFiles = @((New-FileEntry "scripts/foo.ps1" "modified" 100 50))

        $exitCode = Invoke-PrSizeCheckMain -PRNumber 1001 -Repo "example/repo"

        $exitCode | Should -Be 0
    }

    It "REMOTE mode: total > 500, no 'PR size:' line - exit 1 (advisory), names the total and the missing convention" {
        $script:PrBody = "A large change, no explanation anywhere in this body."
        $script:PrFiles = @((New-FileEntry "scripts/foo.ps1" "modified" 400 300))

        $out = & { $script:exitCodeCapture = Invoke-PrSizeCheckMain -PRNumber 1002 -Repo "example/repo" } 6>&1 | Out-String

        $script:exitCodeCapture | Should -Be 1
        $out | Should -Match "700"
        $out | Should -Match "PR size"
    }

    It "REMOTE mode: total > 500, WITH a 'PR size:' line - exit 0" {
        $script:PrBody = "Fixes #78`n`nPR size: this is a generated-file migration, splitting it would break atomicity of the migration itself."
        $script:PrFiles = @((New-FileEntry "scripts/foo.ps1" "modified" 400 300))

        $exitCode = Invoke-PrSizeCheckMain -PRNumber 1003 -Repo "example/repo"

        $exitCode | Should -Be 0
    }

    It "Exclusion correctness (AC-4): raw total > 500 but the non-excluded total is <= 500 - exit 0, no warning" {
        $script:PrBody = "Mostly worklog/generated/binary noise."
        $script:PrFiles = @(
            (New-FileEntry "scripts/foo.ps1" "modified" 100 50),
            (New-FileEntry "worklogs/2026-08-14-session-log.md" "added" 300 0),
            (New-FileEntry "architecture/baseline.json" "modified" 200 200),
            (New-FileEntry "assets/scene.rbxlx" "modified" 0 0)
        )

        $exitCode = Invoke-PrSizeCheckMain -PRNumber 1004 -Repo "example/repo"

        $exitCode | Should -Be 0
    }

    It "Mutant coverage for worklogs/** exclusion: worklogs exclusion is the ONLY thing keeping the non-excluded total <= 500" {
        $script:PrBody = "No 'PR size:' line anywhere in this body - only the worklogs exclusion can keep this under threshold."
        $script:PrFiles = @(
            (New-FileEntry "scripts/foo.ps1" "modified" 100 50),
            (New-FileEntry "worklogs/2026-08-15-session-log.md" "added" 400 0)
        )

        $exitCode = Invoke-PrSizeCheckMain -PRNumber 1006 -Repo "example/repo"

        $exitCode | Should -Be 0
    }

    It "REMOTE mode: files under mutation-proof/** are excluded from diff count" {
        $script:PrBody = "No 'PR size:' line anywhere in this body - mutation-proof exclusion keeps this under threshold."
        $script:PrFiles = @(
            (New-FileEntry "scripts/foo.ps1" "modified" 100 50),
            (New-FileEntry "mutation-proof/run-492/manifest.json" "added" 600 0)
        )

        $exitCode = Invoke-PrSizeCheckMain -PRNumber 1007 -Repo "example/repo"

        $exitCode | Should -Be 0
    }

    It "Exclusion is path-exact (AC-4): a fixture copy under scripts/architecture-eval/tests/fixtures/**/architecture/baseline.json is NOT excluded" {
        $script:PrBody = "Touches a fixture copy of baseline.json, no explanation."
        $script:PrFiles = @((New-FileEntry "scripts/architecture-eval/tests/fixtures/some-case/architecture/baseline.json" "modified" 400 300))

        $exitCode = Invoke-PrSizeCheckMain -PRNumber 1005 -Repo "example/repo"

        $exitCode | Should -Be 1
    }

    It "Usage/config error: gh call fails (unseeded PR) - exit 2, not a silent pass" {
        $script:Seeded = $false

        $exitCode = Invoke-PrSizeCheckMain -PRNumber 9999 -Repo "example/repo"

        $exitCode | Should -Be 2
    }
}
