# Pester regression for scripts/declared-paths-check.ps1.
#
# Most cases supply the two declarations and an explicit -TrackedPaths list. The CLI case
# creates a Git index to check that a file present only in the working tree is rejected.
#
# WHAT THE NEGATIVE CASES HAVE TO PROVE, beyond "a missing path reddens":
#
#   * a path that differs from a tracked one only in CASE reddens. This is the case that decides
#     whether the gate is worth anything on Windows: Test-Path would confirm docs/Roles/Worker.md
#     for a tree that has no such file, and a gate built on it would pass a path no Linux checkout
#     can open. The green twin of this case (exact case) runs beside it, so the pair fails if the
#     comparer is ever loosened to OrdinalIgnoreCase - which is now a MEASURED claim, not an
#     assumed one. It was false when it was first written here: the gate returned its HashSet by
#     `return $set`, PowerShell enumerated it away, and case-exactness came from Object[].Contains
#     rather than from the comparer, so the mutation changed no result anywhere.
#     Two things followed. The gate returns `,$set`, and the "tracked set is a real set" context
#     below asserts the type and the comparer DIRECTLY, so the property has a case of its own and
#     does not depend on being implied by a behavioural pair. Re-measured after the fix: the same
#     mutation now fails three cases.
#   * an exemption is checked from all three sides - see the absent-by-design context. One
#     direction was not enough: the review orphaned the entry by deleting the rules it excused,
#     and the gate stayed green and silent.
#   * a PATTERN that matches nothing does NOT redden. A gate that reddened on one would be
#     wrong: a glob may be written for files nobody has authored yet. The
#     distinction between "template with no matches today" and "exact path to a file that does not
#     exist" is the whole judgement this gate makes, and it is tested in both directions.
#   * a declaration the gate cannot READ is a failure, never a skip: a non-literal element in the
#     rule-file array is a finding, and a missing array is exit 2.

# The gate under test is `#Requires -Version 7`, so this file has to run under pwsh 7 too - but
# NOT by carrying a `#requires` statement of its own: scripts/tests/run-tests.ps1 launches every
# test with Windows PowerShell 5.1, which refuses such a file outright rather than skipping it,
# and the whole run goes red. Re-exec instead, the same preamble
# scripts/tests/verify-stage-id-map-check.tests.ps1 uses for the same reason.
#
# NOT registered in scripts/pester-gates.json, same reasoning that file states for itself: there
# is nothing here to Mock, and a token Mock added to satisfy a manifest would be exactly the
# "look verified" move these gates exist to prevent. run-tests.ps1 discovers the directory
# regardless of that manifest.
if ($PSVersionTable.PSVersion.Major -lt 7) {
    $pwsh7 = Get-Command pwsh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $pwsh7) {
        Write-Host "::error::pwsh (PowerShell 7) was not found on PATH."
        exit 1
    }
    $proc = Start-Process -FilePath $pwsh7.Source -ArgumentList @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $PSCommandPath) -NoNewWindow -PassThru -Wait
    exit $proc.ExitCode
}

if (-not $env:ANWISA_PESTER_SELFRUN) {
    . (Join-Path $PSScriptRoot "helpers\invoke-pester-selfrun.ps1")
    Invoke-PesterSelfRunOrExit -ScriptPath $PSCommandPath
}

Describe "declared-paths-check.ps1" {

    BeforeAll {
        $script:CheckScript = Join-Path (Split-Path -Parent $PSScriptRoot) "declared-paths-check.ps1"

        # Dot-sourced so the scenarios can call Invoke-DeclaredPathsCheckMain in-process; the
        # bottom-of-file guard keeps the top-level call from running under a dot-source.
        . $script:CheckScript

        $script:Root = Join-Path ([System.IO.Path]::GetTempPath()) ("declared-paths-tests-" + [guid]::NewGuid().ToString("N"))
        New-Item -ItemType Directory -Path $script:Root -Force | Out-Null

        # Writes one fixture set and runs the gate against it. Returns the exit code; the host
        # output of the run is captured into $script:LastOutput for message assertions.
        function script:Invoke-Fixture {
            param(
                [string[]]$RuleFiles = @("AGENTS.md", "docs/roles/worker.md"),
                [string]$RuleFileArrayText,
                [string[]]$GitattributesLines = @("AGENTS.md text eol=lf"),
                [string[]]$Tracked = @("AGENTS.md", "docs/roles/worker.md", "lefthook.yml", "scripts/lib/proc.ps1"),

                # The exemption list for THIS case. Empty by default and swapped in around the
                # call, never inherited: a fixture that silently ran under the production
                # $script:AbsentByDesign would have every case fail the "still declared" mirror
                # for a reason having nothing to do with the case.
                [hashtable]$AbsentByDesign = @{},

                # Relative path -> contents, written into the fixture tree. The exemption's
                # Citation check reads the cited file off disk, so a case exercising it needs the
                # file to exist there.
                [hashtable]$ExtraFiles = @{}
            )

            $caseDir = Join-Path $script:Root ([guid]::NewGuid().ToString("N"))
            New-Item -ItemType Directory -Path $caseDir -Force | Out-Null

            foreach ($rel in $ExtraFiles.Keys) {
                $full = Join-Path $caseDir ($rel -replace '/', [System.IO.Path]::DirectorySeparatorChar)
                New-Item -ItemType Directory -Path (Split-Path -Parent $full) -Force | Out-Null
                Set-Content -LiteralPath $full -Value $ExtraFiles[$rel] -Encoding UTF8
            }

            $arrayText = if ($RuleFileArrayText) {
                $RuleFileArrayText
            }
            else {
                '@(' + (($RuleFiles | ForEach-Object { '"' + $_ + '"' }) -join ', ') + ')'
            }
            $rulePath = Join-Path $caseDir "rule-answer-check.ps1"
            Set-Content -LiteralPath $rulePath -Value "# fixture stand-in`n`$script:TargetFiles = $arrayText`n" -Encoding UTF8

            $gaPath = Join-Path $caseDir ".gitattributes"
            Set-Content -LiteralPath $gaPath -Value ($GitattributesLines -join "`n") -Encoding UTF8

            $savedAbsent = $script:AbsentByDesign
            $script:AbsentByDesign = $AbsentByDesign
            try {
                $script:LastOutput = & {
                    $script:LastExit = Invoke-DeclaredPathsCheckMain -RepoRoot $caseDir `
                        -RuleAnswerScriptPath $rulePath `
                        -GitattributesPath $gaPath `
                        -TrackedPaths $Tracked
                } 6>&1 | Out-String
            }
            finally { $script:AbsentByDesign = $savedAbsent }
            return $script:LastExit
        }
    }

    AfterAll {
        if ($script:Root -and (Test-Path -LiteralPath $script:Root)) {
            Remove-Item -LiteralPath $script:Root -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    Context "The rule-file list" {

        It "passes when every declared rule file is tracked" {
            Invoke-Fixture | Should -Be 0
        }

        It "reddens on a declared rule file that is not tracked - the defect class itself" {
            Invoke-Fixture -RuleFiles @("AGENTS.md", "docs/roles/coordinator.md") | Should -Be 1
            $script:LastOutput | Should -Match "coordinator\.md"
        }

        It "reddens on a declared rule file that differs from a tracked one only in case" {
            # The Test-Path trap: on Windows this path opens, and a filesystem-based gate would
            # pass it. Its exact-case twin is the green case above.
            Invoke-Fixture -RuleFiles @("docs/Roles/Worker.md") | Should -Be 1
            $script:LastOutput | Should -Match "case-exact"
        }

        It "reads a one-element list, which the parser writes without a comma-list node" {
            Invoke-Fixture -RuleFileArrayText '@("AGENTS.md")' | Should -Be 0
        }

        It "reddens on a list element it cannot read as a literal string" {
            Invoke-Fixture -RuleFileArrayText '@("AGENTS.md", $someVariable)' | Should -Be 1
            $script:LastOutput | Should -Match "not a literal string"
        }

        It "is a config error, not a pass, when the declaration is absent entirely" {
            Invoke-Fixture -RuleFileArrayText $null -RuleFiles @() | Should -Be 2
        }
    }

    Context "With the remaining declaration sources" {

        # The manifest, its reader library and the ownership file are deleted. The gate must still run,
        # and pass, on a tree that has none of them: the fixture writes only the two remaining
        # sources, and the production case below runs against the real tree. A gate that still
        # required a removed source would exit 2 here.
        It "passes on a tree with only the rule-file list and .gitattributes" {
            Invoke-Fixture | Should -Be 0
            $script:LastOutput | Should -Not -Match "declaration source not found"
            $script:LastOutput | Should -Match "OK: all 2 declared rule file\(s\)"
        }
    }

    Context ".gitattributes - pattern versus exact path" {

        It "rejects an exact path present on disk and accepts it once tracked" {
            $caseDir = Join-Path $script:Root "cli"
            $scriptsDir = Join-Path $caseDir "scripts"
            New-Item -ItemType Directory -Path $scriptsDir -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $caseDir "rules.md") -Value "Rule text"
            Set-Content -LiteralPath (Join-Path $scriptsDir "rule-answer-check.ps1") -Value '$script:TargetFiles = @("rules.md")'
            Set-Content -LiteralPath (Join-Path $caseDir ".gitattributes") -Value "scripts/example.ps1 text eol=lf"
            Set-Content -LiteralPath (Join-Path $scriptsDir "example.ps1") -Value "# fixture"
            & git -C $caseDir init --quiet
            $LASTEXITCODE | Should -Be 0
            & git -C $caseDir add --force -- .gitattributes rules.md scripts/rule-answer-check.ps1
            $LASTEXITCODE | Should -Be 0

            $pwsh = (Get-Process -Id $PID).Path
            $out = & $pwsh -NoProfile -File $script:CheckScript -RepoRoot $caseDir
            $LASTEXITCODE | Should -Be 1 -Because ($out -join "`n")
            ($out -join "`n") | Should -Match '\.gitattributes:1.*scripts/example\.ps1.*git does not track'

            & git -C $caseDir add --force -- scripts/example.ps1
            $LASTEXITCODE | Should -Be 0
            $out = & $pwsh -NoProfile -File $script:CheckScript -RepoRoot $caseDir
            $LASTEXITCODE | Should -Be 0 -Because ($out -join "`n")
        }

        It "does NOT redden on a glob that matches nothing today" {
            Invoke-Fixture -GitattributesLines @("mutation-proof/** text eol=lf") | Should -Be 0
        }

        It "reddens on a bare filename no tracked file carries" {
            Invoke-Fixture -GitattributesLines @("GAME.md text eol=lf") | Should -Be 1
            $script:LastOutput | Should -Match "no tracked file has that name"
        }

        It "accepts a bare filename that some tracked file carries" {
            Invoke-Fixture -GitattributesLines @("lefthook.yml text eol=lf") | Should -Be 0
        }

        It "ignores comment lines and blank lines" {
            Invoke-Fixture -GitattributesLines @("# scripts/tests/publish.tests.ps1 text eol=lf", "", "AGENTS.md text eol=lf") | Should -Be 0
        }
    }

    Context "Absent by design - the third category between pattern and dead path" {

        # A file that must NOT exist can still be worth declaring: scripts/merge-pr.ps1 was kept
        # in a declaring source as a resurrection tripwire. The production list is empty now; the
        # mechanism stays.
        #
        # An exemption is only honest if it cannot rot, and a review showed one direction
        # was not enough: stripping every mention of the exempted path from the declaring sources
        # left the entry an orphan and the gate silent. All three directions have a case
        # here, and each one is a mutation of the green case above it - the only thing that
        # changes between them is the thing being asserted.

        BeforeAll {
            $script:FixtureAbsent = @{
                "scripts/gone-on-purpose.ps1" = @{
                    Reason   = "test fixture reason"
                    Citation = "docs/why.md"
                }
            }
            $script:FixtureCitation = @{ "docs/why.md" = "scripts/gone-on-purpose.ps1 is kept deliberately." }
            $script:FixtureTracked = @("AGENTS.md", "docs/roles/worker.md", "docs/why.md")
        }

        It "does not redden on an exempted exact path while it is absent, declared and cited" {
            Invoke-Fixture -GitattributesLines @("AGENTS.md text eol=lf", "scripts/gone-on-purpose.ps1 text eol=lf") `
                -AbsentByDesign $script:FixtureAbsent -ExtraFiles $script:FixtureCitation `
                -Tracked $script:FixtureTracked | Should -Be 0
        }

        It "direction 1: reddens when an exempted path comes back - the tripwire firing" {
            Invoke-Fixture -GitattributesLines @("AGENTS.md text eol=lf", "scripts/gone-on-purpose.ps1 text eol=lf") `
                -AbsentByDesign $script:FixtureAbsent -ExtraFiles $script:FixtureCitation `
                -Tracked ($script:FixtureTracked + "scripts/gone-on-purpose.ps1") | Should -Be 1
            $script:LastOutput | Should -Match "tripwire fired"
        }

        It "direction 2: reddens when no source declares the exempted path any more - the orphan" {
            # Exactly the review's own mutation: every mention stripped from the declaring
            # sources. Before this check the same input exited 0, silently.
            Invoke-Fixture -GitattributesLines @("AGENTS.md text eol=lf") `
                -AbsentByDesign $script:FixtureAbsent -ExtraFiles $script:FixtureCitation `
                -Tracked $script:FixtureTracked | Should -Be 1
            $script:LastOutput | Should -Match "no source declares it any more"
        }

        It "direction 3: reddens when the citation file is not in the tree" {
            Invoke-Fixture -GitattributesLines @("AGENTS.md text eol=lf", "scripts/gone-on-purpose.ps1 text eol=lf") `
                -AbsentByDesign $script:FixtureAbsent -ExtraFiles $script:FixtureCitation `
                -Tracked @("AGENTS.md", "docs/roles/worker.md") | Should -Be 1
            $script:LastOutput | Should -Match "rests on a file that is gone"
        }

        It "direction 3: reddens when the citation no longer mentions the exempted path" {
            Invoke-Fixture -GitattributesLines @("AGENTS.md text eol=lf", "scripts/gone-on-purpose.ps1 text eol=lf") `
                -AbsentByDesign $script:FixtureAbsent `
                -ExtraFiles @{ "docs/why.md" = "this file no longer mentions the path it is cited for" } `
                -Tracked $script:FixtureTracked | Should -Be 1
            $script:LastOutput | Should -Match "stopped being true"
        }

        It "direction 3: reddens on an exemption with no citation at all" {
            Invoke-Fixture -GitattributesLines @("AGENTS.md text eol=lf", "scripts/gone-on-purpose.ps1 text eol=lf") `
                -AbsentByDesign @{ "scripts/gone-on-purpose.ps1" = @{ Reason = "test fixture reason" } } `
                -Tracked $script:FixtureTracked | Should -Be 1
            $script:LastOutput | Should -Match "with no Citation"
        }

        It "the production exemption satisfies all three directions against the live tree" {
            # Not a fixture: the real $script:AbsentByDesign against the real repository. The
            # green production case below covers this too, but only in aggregate - this one says
            # which property is being relied on.
            $repoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
            $tracked = @(& git -C $repoRoot ls-files)
            foreach ($key in $script:AbsentByDesign.Keys) {
                $tracked | Should -Not -Contain $key
                $entry = $script:AbsentByDesign[$key]
                $entry.Citation | Should -Not -BeNullOrEmpty
                $tracked | Should -Contain $entry.Citation
                (Get-Content -LiteralPath (Join-Path $repoRoot $entry.Citation) -Raw) | Should -BeLike "*$key*"
            }
        }
    }

    Context "The tracked set is a real set, with the comparer the header names" {

        # The pair of case cases below proves the gate behaves case-exactly. This proves WHY -
        # and it exists because for one review round it was not why. `return $set` handed the
        # caller an Object[], the StringComparer was discarded at the return statement, and
        # case-exactness held only because Object[].Contains happens to be ordinal. Replacing
        # every Ordinal in the gate with OrdinalIgnoreCase changed no test result at all.

        It "returns a HashSet, not an unrolled array, with an ordinal comparer" {
            # NOT `$set | Should -BeOfType`: piping a collection enumerates it, and the
            # assertion would then see a String and pass on the very shape this case exists to
            # reject. Test the reference itself.
            $set = Get-TrackedSet -Paths @("AGENTS.md", "docs/roles/worker.md")
            ($set -is [System.Collections.Generic.HashSet[string]]) | Should -BeTrue
            $set.Comparer | Should -Be ([System.StringComparer]::Ordinal)
        }

        It "returns a HashSet for a ONE-element input too, where the unroll used to produce a bare String" {
            # A bare String would answer .Contains() by substring: the one-element set below would
            # have said True to "rule-answer-check".
            $set = Get-TrackedSet -Paths @("scripts/rule-answer-check.ps1")
            ($set -is [System.Collections.Generic.HashSet[string]]) | Should -BeTrue
            $set.Contains("rule-answer-check") | Should -BeFalse
            $set.Contains("scripts/rule-answer-check.ps1") | Should -BeTrue
        }

        It "the basename set is a real set with the same comparer" {
            $set = Get-TrackedBasenameSet -Tracked @("scripts/lib/proc.ps1")
            ($set -is [System.Collections.Generic.HashSet[string]]) | Should -BeTrue
            $set.Comparer | Should -Be ([System.StringComparer]::Ordinal)
            $set.Contains("proc.ps1") | Should -BeTrue
            $set.Contains("Proc.ps1") | Should -BeFalse
        }
    }

    Context "The real repository's own declarations" {

        It "passes against the live tree - the production pair, not a fixture" {
            # The fixtures above prove the logic; this proves it is pointed at the real files and
            # that the tree agrees with them today. Same shape as pester-gate-check.tests.ps1's
            # own production case.
            $repoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
            $out = & { $script:realExit = Invoke-DeclaredPathsCheckMain -RepoRoot $repoRoot } 6>&1 | Out-String
            $script:realExit | Should -Be 0 -Because $out
        }
    }

    Context "Inconclusive runs are failures, not passes" {

        It "is a config error when the tracked set is empty" {
            Invoke-Fixture -Tracked @() | Should -Be 2
        }

        It "reports the number of declared paths it scanned" {
            Invoke-Fixture | Should -Be 0
            $script:LastOutput | Should -Match "\[gate-scan\] gate=declared-paths"
        }
    }
}
