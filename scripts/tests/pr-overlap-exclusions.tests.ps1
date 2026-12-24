# The pr-overlap "dormitory paths" exclusion list used to be defined
# TWICE - once in scripts/pr-overlap-gate.ps1 (the gate that runs after a PR exists) and once in
# the pre-edit owners answer (deleted, tag anwisa-2.x-final) - with no shared source and no
# test proving the two stayed equal. A PR body claimed the second script "reuses" the
# first's list; in fact the two copies only happened to read the same, and nothing would have gone
# red the moment someone edited one without the other - a worker's pre-edit "clear" answer silently
# disagreeing with the gate that later judges the PR.
#
# The fix (this PR): the list and its match function move to scripts/lib/pr-overlap-exclusions.ps1,
# and both consumer scripts dot-source it instead of keeping a copy. This file proves two separate
# things:
#   - Test-PrOverlapExcludedPath's own behavior (the five documented entries, plus negative cases
#     that would catch a loosened or over-anchored regex).
#   - Single source: scripts/lib/pr-overlap-exclusions.ps1 is the ONLY file under scripts/ (tests
#     excluded - fixtures/history are data, not live definitions) that defines the exclusion list
#     or the match function - the same "single source" shape as
#     scripts/tests/claim-holder.tests.ps1's own Context for the claim marker literals, and
#     scripts/tests/gh-output-encoding-single-source.tests.ps1 for Set-GhOutputEncoding. A future PR
#     that reintroduces a local copy in either consumer script - under the old name or the new one -
#     turns this red before it can silently diverge again.
#
# Not listed in scripts/pester-gates.json: that manifest is scoped to gate TEST files migrated
# off the fake-`gh` PATH shim (docs/process/gate-canon.md Rule 1 item 2, scripts/pester-gate-
# check.ps1's own header, precedent in scripts/tests/pr-gates-review-skip.tests.ps1) - this file
# never used that shim (it calls no external process at all: pure function behavior plus
# text/regex against files already on disk), so there is nothing here to migrate. Auto-discovered
# and run regardless: scripts/tests/run-tests.ps1 globs every `*.tests.ps1` in this directory,
# independent of that manifest.

if (-not $env:ANWISA_PESTER_SELFRUN) {
    . (Join-Path $PSScriptRoot "helpers\invoke-pester-selfrun.ps1")
    Invoke-PesterSelfRunOrExit -ScriptPath $PSCommandPath
}

Describe "pr-overlap-exclusions.ps1 (single source for the pr-overlap dormitory-path list)" {

    BeforeAll {
        $script:ScriptsDir = Split-Path -Parent $PSScriptRoot
        $script:RepoRootDir = Split-Path -Parent $script:ScriptsDir
        $script:LibScript = Join-Path $script:ScriptsDir "lib\pr-overlap-exclusions.ps1"
        . (Join-Path $script:ScriptsDir "lib\tracked-scan.ps1")
        . $script:LibScript
    }

    Context "Test-PrOverlapExcludedPath behavior (the five documented entries)" {
        It "excludes worklogs/<file>" {
            Test-PrOverlapExcludedPath "worklogs/2026-08-26-session.md" | Should -BeTrue
        }
        It "excludes reviews/<file>" {
            Test-PrOverlapExcludedPath "reviews/2026-08-26-pr831.md" | Should -BeTrue
        }
        It "excludes proposals/<file>" {
            Test-PrOverlapExcludedPath "proposals/2026-08-13-macos-infrastructure-support.md" | Should -BeTrue
        }
        It "excludes GAME.md exactly" {
            Test-PrOverlapExcludedPath "GAME.md" | Should -BeTrue
        }
        It "excludes PLATFORM.md exactly" {
            Test-PrOverlapExcludedPath "PLATFORM.md" | Should -BeTrue
        }
        It "does not exclude a normal scripts/ path" {
            Test-PrOverlapExcludedPath "scripts/pr-overlap-gate.ps1" | Should -BeFalse
        }
        It "does not exclude a normal src/ path" {
            Test-PrOverlapExcludedPath "src/server/init.server.lua" | Should -BeFalse
        }
        It "does not exclude a docs/ path outside the listed folders" {
            Test-PrOverlapExcludedPath "docs/roles/worker.md" | Should -BeFalse
        }
        It "does not match a directory name that merely starts with 'worklogs' (anchor precision)" {
            Test-PrOverlapExcludedPath "worklogsarchive/foo.md" | Should -BeFalse
        }
        It "does not match a file that merely ends in GAME.md (anchor precision)" {
            Test-PrOverlapExcludedPath "docs/OLD-GAME.md" | Should -BeFalse
        }
        It "does not match GAME.md with a trailing suffix (end anchor precision)" {
            Test-PrOverlapExcludedPath "GAME.md.bak" | Should -BeFalse
        }
    }

    Context "single source: the exclusion list and match function exist in exactly one place under scripts/" {

        BeforeAll {
            $script:AllPs1 = @(
                Get-TrackedFiles -RepoRoot $script:RepoRootDir -ScopeRelative "scripts" -Filter "*.ps1" |
                    Where-Object { $_.FullName -notmatch '[\\/]tests[\\/]' }
            )
        }

        It "only scripts/lib/pr-overlap-exclusions.ps1 defines the exclusion list variable" {
            $definitionPattern = '(?m)^\$script:PrOverlapExcludeRegexes\s*='
            $definers = @($script:AllPs1 | Where-Object { (Get-Content -LiteralPath $_.FullName -Raw) -match $definitionPattern })
            $relPaths = @($definers | ForEach-Object { $_.FullName.Substring($script:ScriptsDir.Length + 1).Replace('\', '/') })
            $relPaths | Should -Be @("lib/pr-overlap-exclusions.ps1") -Because "found the list definition in: $($relPaths -join ', ') - a second copy is exactly the regression this file guards"
        }

        It "only scripts/lib/pr-overlap-exclusions.ps1 defines Test-PrOverlapExcludedPath" {
            $definitionPattern = '(?m)^function\s+Test-PrOverlapExcludedPath\b'
            $definers = @($script:AllPs1 | Where-Object { (Get-Content -LiteralPath $_.FullName -Raw) -match $definitionPattern })
            $relPaths = @($definers | ForEach-Object { $_.FullName.Substring($script:ScriptsDir.Length + 1).Replace('\', '/') })
            $relPaths | Should -Be @("lib/pr-overlap-exclusions.ps1") -Because "found the function definition in: $($relPaths -join ', ') - a second copy is exactly the regression this file guards"
        }

        It "no file under scripts/ (excluding lib/pr-overlap-exclusions.ps1) still defines the OLD per-file name Test-ExcludedPath for this purpose" {
            # scripts/pr-size-check.ps1 legitimately defines its own, unrelated Test-ExcludedPath
            # for the PR-size exclusion list (a different list, different reasoning, out of this
            # issue's scope) - it is excluded by name here, not swept up as a false positive.
            $definitionPattern = '(?m)^function\s+Test-ExcludedPath\b'
            $definers = @(
                $script:AllPs1 |
                    Where-Object { $_.Name -notin @("pr-size-check.ps1") } |
                    Where-Object { (Get-Content -LiteralPath $_.FullName -Raw) -match $definitionPattern }
            )
            $relPaths = @($definers | ForEach-Object { $_.FullName.Substring($script:ScriptsDir.Length + 1).Replace('\', '/') })
            $relPaths | Should -BeNullOrEmpty -Because "found a re-introduced local Test-ExcludedPath (the old two-copy shape) in: $($relPaths -join ', ')"
        }

        It "scripts/pr-overlap-gate.ps1 dot-sources the shared lib file" {
            $gate = Get-Content -LiteralPath (Join-Path $script:ScriptsDir "pr-overlap-gate.ps1") -Raw
            $dotSourcePattern = 'lib[\\/]pr-overlap-exclusions\.ps1'
            $gate | Should -Match $dotSourcePattern -Because "pr-overlap-gate.ps1 must dot-source the shared lib file, not keep its own copy"
        }
    }
}
