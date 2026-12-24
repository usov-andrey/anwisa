# Pester regression for scripts/label-dictionary-check.ps1 (gate-canon.md Rule 1
# item 2 - "Pester for gate tests, built-in Mock instead of fake-gh PATH shims"). New gate,
# built directly under this rule rather than migrated - see that script's own header for the
# defect class this covers.
#
# Self-bootstrapping shape (ANWISA_PESTER_SELFRUN guard, one Invoke-Pester call on itself) copied
# verbatim from scripts/tests/roadmap-link-check.tests.ps1 - see that file's own header for the
# full reasoning (run-tests.ps1's bare `& $psExe -File` discovery, and why a bare top-level
# Describe/It in a file run that way would either not run at all or recurse without end).
#
# Self-relaunch under pwsh 7 FIRST, before even that bootstrap. scripts/label-dictionary-check.ps1
# declares `#Requires -Version 7` (gate-canon.md Rule 1, new gate); dot-sourcing it below to
# reach Invoke-LabelDictionaryCheckMain directly fails immediately under Windows PowerShell
# 5.1, which verify.ps1 is itself validated to run under, not just pwsh 7 (docs/roles/worker.md
# Boundaries - a worker running it by hand rather than only via CI; this once held
# because .githooks/pre-push, now deleted, deterministically preferred 5.1 when both engines
# were on PATH; the constraint outlived that specific caller). This file is not
# itself #Requires-marked (same reason roadmap-link-check.tests.ps1's
# own header gives: a #Requires'd file under scripts/tests/ blocks every push touching it
# outright), so it must check $PSVersionTable itself and relaunch under pwsh when needed.
if ($PSVersionTable.PSVersion.Major -lt 7) {
    $pwsh7 = Get-Command pwsh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $pwsh7) {
        Write-Host "::error::pwsh (PowerShell 7) was not found on PATH - scripts/label-dictionary-check.ps1 requires it (#Requires -Version 7, gate-canon.md Rule 1) and this test file cannot prove anything about it without pwsh 7 to run it under (skill dev-process 1.4)." -ForegroundColor Red
        exit 1
    }
    $proc = Start-Process -FilePath $pwsh7.Source -ArgumentList @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $PSCommandPath) -NoNewWindow -PassThru -Wait
    exit $proc.ExitCode
}

if (-not $env:ANWISA_PESTER_SELFRUN) {
    . (Join-Path $PSScriptRoot "helpers\invoke-pester-selfrun.ps1")
    Invoke-PesterSelfRunOrExit -ScriptPath $PSCommandPath
}

Describe "label-dictionary-check.ps1 (Mock Invoke-Gh, no fake-gh PATH shim)" {

    BeforeAll {
        $script:CheckScript = Join-Path (Split-Path -Parent $PSScriptRoot) "label-dictionary-check.ps1"
        $script:RealRepoRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent

        # Dot-sourced, not invoked - same reason as roadmap-link-check.tests.ps1's own BeforeAll:
        # the file's bottom-of-file guard (`$MyInvocation.InvocationName -ne '.'`) only runs the
        # top-level check when invoked as a program. -RepoRoot/-DictionaryPath here only satisfy
        # this dot-source statement's own parameter binding - every real scenario below supplies
        # its own values straight to Invoke-LabelDictionaryCheckMain.
        . $script:CheckScript -RepoRoot $script:RealRepoRoot -DictionaryPath (Join-Path $script:RealRepoRoot "scripts\label-dictionary.json")

        $script:ScratchRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("rfg-label-dict-tests-" + [guid]::NewGuid().ToString("N"))
        New-Item -ItemType Directory -Force -Path $script:ScratchRoot | Out-Null

        function script:New-Fixture([string]$name) {
            $root = Join-Path $script:ScratchRoot $name
            New-Item -ItemType Directory -Force -Path (Join-Path $root "scripts\lib") | Out-Null
            New-Item -ItemType Directory -Force -Path (Join-Path $root ".github\workflows") | Out-Null
            return $root
        }

        function script:Write-FixtureScript([string]$fixtureRoot, [string]$relPath, [string]$content) {
            $full = Join-Path $fixtureRoot $relPath
            New-Item -ItemType Directory -Force -Path (Split-Path -Parent $full) | Out-Null
            [System.IO.File]::WriteAllText($full, $content, [System.Text.UTF8Encoding]::new($false))
        }

        function script:Write-FixtureDictionary([string]$fixtureRoot, [object[]]$Labels, [object[]]$Excluded = @(), [object[]]$Families = @()) {
            $obj = [pscustomobject]@{ labels = @($Labels); excluded = @($Excluded); families = @($Families) }
            $json = $obj | ConvertTo-Json -Depth 10
            Write-FixtureScript $fixtureRoot "label-dictionary.json" $json
            return (Join-Path $fixtureRoot "label-dictionary.json")
        }

        function script:LabelEntry([string]$label, [string]$purpose = "test purpose") {
            return [pscustomobject]@{ label = $label; purpose = $purpose; readBy = @("test") }
        }

        function script:ExcludedEntry([string]$label, [string]$reason = "test reason", [bool]$repoLabelRetained = $false, [string]$repoLabelRetainedReason = "") {
            $entry = [pscustomobject]@{ label = $label; reason = $reason }
            if ($repoLabelRetained) {
                $entry | Add-Member -NotePropertyName repoLabelRetained -NotePropertyValue $true
                $entry | Add-Member -NotePropertyName repoLabelRetainedReason -NotePropertyValue $repoLabelRetainedReason
            }
            return $entry
        }

        function script:FamilyEntry([string]$prefix, [bool]$requiredNonEmpty, [string]$purpose = "test purpose") {
            return [pscustomobject]@{ prefix = $prefix; requiredNonEmpty = $requiredNonEmpty; purpose = $purpose; readBy = @("test") }
        }
    }

    AfterAll {
        Remove-Item -LiteralPath $script:ScratchRoot -Recurse -Force -ErrorAction SilentlyContinue
    }

    BeforeEach {
        $script:RealLabelNames = @()
        $script:RealLabelDescriptions = @{}
        $script:LastGhArgs = @()
        Mock Invoke-Gh {
            param([string[]]$GhArgs)
            $script:LastGhArgs = $GhArgs
            # REST, not `gh label list` - the production call is
            # `gh api repos/{owner}/{repo}/labels --paginate`. The mock matches that shape
            # deliberately: were the script to fall back to a GraphQL-backed subcommand, this
            # would throw "unexpected gh invocation" rather than quietly keep passing.
            if ($GhArgs[0] -eq 'api' -and $GhArgs[1] -like 'repos/*/labels*') {
                $objs = @($script:RealLabelNames | ForEach-Object { [pscustomobject]@{ name = $_; description = $script:RealLabelDescriptions[$_] } })
                return [pscustomobject]@{ ExitCode = 0; Output = ($objs | ConvertTo-Json -Depth 5 -Compress) }
            }
            throw "unexpected gh invocation in this test: $($GhArgs -join ' ')"
        }
    }

    It "clean dictionary: every declared label exists in the repo, every code reference is declared -> exit 0" {
        $fx = New-Fixture "clean"
        Write-FixtureScript $fx "scripts\example-gate.ps1" '$script:ExceptionLabels = @("blocked", "type:defect")'
        $dictPath = Write-FixtureDictionary $fx @((LabelEntry "blocked"), (LabelEntry "type:defect"))
        $script:RealLabelNames = @("blocked", "type:defect")

        $exit = Invoke-LabelDictionaryCheckMain -RepoRoot $fx -DictionaryPath $dictPath -Repo "example/repo"

        $exit | Should -Be 0
    }

    # 3.1 label rename, release A: a 'renameTo' entry passes while the repository holds either
    # name, so the controller's rename does not turn the gate red; neither name still fails, and
    # references to either name are declared.
    It "renameTo pair with the <Catalog> catalog -> exit <Exit>" -TestCases @(
        @{ Catalog = 'legacy-only'; Names = @('anwisa:sortie', 'probe:sortie', 'type:task'); Exit = 0 }
        @{ Catalog = 'new-only'; Names = @('anwisa:active', 'probe:anwisa', 'type:task'); Exit = 0 }
        @{ Catalog = 'both'; Names = @('anwisa:sortie', 'anwisa:active', 'probe:sortie', 'probe:anwisa', 'type:task'); Exit = 0 }
        @{ Catalog = 'neither'; Names = @('type:task'); Exit = 1 }
    ) {
        param($Catalog, $Names, $Exit)
        $fx = New-Fixture "rename-$Catalog"
        Write-FixtureScript $fx "scripts\example-gate.ps1" '& gh issue edit 1 --add-label "anwisa:sortie"; & gh issue edit 1 --add-label "anwisa:active"; & gh issue edit 1 --add-label "probe:anwisa"; & gh issue edit 1 --add-label "type:task"'
        $active = LabelEntry 'anwisa:sortie'
        $active | Add-Member -NotePropertyName renameTo -NotePropertyValue 'anwisa:active'
        $probe = LabelEntry 'probe:sortie'
        $probe | Add-Member -NotePropertyName renameTo -NotePropertyValue 'probe:anwisa'
        $dictPath = Write-FixtureDictionary $fx @($active, $probe, (LabelEntry 'type:task'))
        $script:RealLabelNames = $Names

        $out = & { $script:exitCodeCapture = Invoke-LabelDictionaryCheckMain -RepoRoot $fx -DictionaryPath $dictPath -Repo 'example/repo' } 6>&1 | Out-String

        $script:exitCodeCapture | Should -Be $Exit -Because $out
        $out | Should -Not -Match 'undeclared reference'
        if ($Exit -eq 1) {
            $out | Should -Match "neither 'anwisa:sortie' nor its declared rename 'anwisa:active'"
            $out | Should -Match "neither 'probe:sortie' nor its declared rename 'probe:anwisa'"
        }
    }

    It "renameTo does not excuse a plain declared label or an undeclared reference" {
        $fx = New-Fixture 'rename-strict'
        Write-FixtureScript $fx "scripts\example-gate.ps1" '& gh issue edit 1 --add-label "anwisa:active"; & gh issue edit 1 --add-label "anwisa:stuck"'
        $active = LabelEntry 'anwisa:sortie'
        $active | Add-Member -NotePropertyName renameTo -NotePropertyValue 'anwisa:active'
        $dictPath = Write-FixtureDictionary $fx @($active, (LabelEntry 'type:task'))
        $script:RealLabelNames = @('anwisa:active')

        $out = & { $script:exitCodeCapture = Invoke-LabelDictionaryCheckMain -RepoRoot $fx -DictionaryPath $dictPath -Repo 'example/repo' } 6>&1 | Out-String

        $script:exitCodeCapture | Should -Be 1
        $out | Should -Match "missing from repo: 'type:task'"
        $out | Should -Match "undeclared reference: 'anwisa:stuck'"
    }

    It "the real dictionary passes against its legacy and its fully renamed catalog" {
        $dictPath = Join-Path $script:RealRepoRoot 'scripts\label-dictionary.json'
        $entries = @((Get-Content -LiteralPath $dictPath -Raw | ConvertFrom-Json).labels)
        $fx = New-Fixture 'rename-real'
        foreach ($renamed in @($false, $true)) {
            $script:RealLabelNames = @($entries | ForEach-Object { if ($renamed -and $_.renameTo) { $_.renameTo } else { $_.label } })
            $out = & { $script:exitCodeCapture = Invoke-LabelDictionaryCheckMain -RepoRoot $fx -DictionaryPath $dictPath -Repo 'example/repo' } 6>&1 | Out-String
            $script:exitCodeCapture | Should -Be 0 -Because "renamed=$renamed`n$out"
        }
    }

    It "Cyrillic descriptions fail for <Kind> labels even when their names pass" -TestCases @(
        @{ Kind = 'declared'; Name = 'type:task' }
        @{ Kind = 'outside-dictionary'; Name = 'custom-label' }
        @{ Kind = 'retained-excluded'; Name = 'retired-label' }
    ) {
        param($Kind, $Name)
        $fx = New-Fixture "description-$Kind"
        $excluded = @()
        if ($Kind -eq 'retained-excluded') { $excluded = @((ExcludedEntry $Name 'kept for history' $true 'historical issues')) }
        $dictPath = Write-FixtureDictionary $fx @((LabelEntry 'type:task')) -Excluded $excluded
        $script:RealLabelNames = @('type:task', $Name) | Select-Object -Unique
        $script:RealLabelDescriptions[$Name] = 'English prefix ' + [char]0x0416 + ' suffix'

        $out = & { $script:exitCodeCapture = Invoke-LabelDictionaryCheckMain -RepoRoot $fx -DictionaryPath $dictPath -Repo 'example/repo' } 6>&1 | Out-String

        $script:exitCodeCapture | Should -Be 1 -Because $out
        $out | Should -Match ("Cyrillic description: label '" + [regex]::Escape($Name) + "' in example/repo")
    }

    It "Cyrillic description detection includes Unicode code point <CodePoint>" -TestCases @(
        @{ CodePoint = 0x0400 }; @{ CodePoint = 0x052F }
        @{ CodePoint = 0x1C80 }; @{ CodePoint = 0x1C8F }
        @{ CodePoint = 0x1D2B }; @{ CodePoint = 0x1D78 }
        @{ CodePoint = 0x2DE0 }; @{ CodePoint = 0x2DFF }
        @{ CodePoint = 0xA640 }; @{ CodePoint = 0xA69F }
        @{ CodePoint = 0xFE2E }; @{ CodePoint = 0xFE2F }
        @{ CodePoint = 0x1E030 }; @{ CodePoint = 0x1E08F }
    ) {
        param($CodePoint)
        $fx = New-Fixture "description-codepoint-$CodePoint"
        $dictPath = Write-FixtureDictionary $fx @((LabelEntry 'type:task'))
        $script:RealLabelNames = @('type:task')
        $script:RealLabelDescriptions['type:task'] = [char]::ConvertFromUtf32($CodePoint)

        $exit = Invoke-LabelDictionaryCheckMain -RepoRoot $fx -DictionaryPath $dictPath -Repo 'example/repo'

        $exit | Should -Be 1
    }

    It "English, empty, null and non-Cyrillic Unicode descriptions remain valid" {
        $fx = New-Fixture 'description-valid'
        $dictPath = Write-FixtureDictionary $fx @((LabelEntry 'type:task' 'A longer dictionary purpose'))
        $script:RealLabelNames = @('type:task', 'empty', 'null', 'unicode')
        $script:RealLabelDescriptions = @{
            'type:task' = 'Task: implement new behaviour'
            'empty' = ''
            'null' = $null
            'unicode' = 'Documentation ' + [char]0x2014 + ' caf' + [char]0x00E9
        }

        $out = & { $script:exitCodeCapture = Invoke-LabelDictionaryCheckMain -RepoRoot $fx -DictionaryPath $dictPath -Repo 'example/repo' } 6>&1 | Out-String

        $script:exitCodeCapture | Should -Be 0
        $out | Should -Match '4 live label description\(s\) checked, no Cyrillic'
    }

    It "undeclared colon-family reference: a new value under a known prefix is caught by shape, named" {
        $fx = New-Fixture "undeclared-colon"
        Write-FixtureScript $fx "scripts\example-gate.ps1" '$script:Foo = @("status:mystery")'
        $dictPath = Write-FixtureDictionary $fx @((LabelEntry "status:next"))
        $script:RealLabelNames = @("status:next")

        $out = & { $script:exitCodeCapture = Invoke-LabelDictionaryCheckMain -RepoRoot $fx -DictionaryPath $dictPath -Repo "example/repo" } 6>&1 | Out-String

        $script:exitCodeCapture | Should -Be 1
        $out | Should -Match "status:mystery"
        $out | Should -Match "example-gate\.ps1"
    }

    It "undeclared bare-word reference: a known bare label word not in the dictionary is caught, named" {
        $fx = New-Fixture "undeclared-bare"
        Write-FixtureScript $fx "scripts\example-gate.ps1" '$script:Ex = @("digest")'
        $dictPath = Write-FixtureDictionary $fx @((LabelEntry "blocked"))
        $script:RealLabelNames = @("blocked")

        $out = & { $script:exitCodeCapture = Invoke-LabelDictionaryCheckMain -RepoRoot $fx -DictionaryPath $dictPath -Repo "example/repo" } 6>&1 | Out-String

        $script:exitCodeCapture | Should -Be 1
        $out | Should -Match "digest"
    }

    It "waiting: code reading it with no dictionary entry fails; declared, it passes" {
        $fx = New-Fixture "waiting-label"
        Write-FixtureScript $fx "scripts\lib\example-label.ps1" '$script:TaskWaitLabel = ''waiting'''
        $script:RealLabelNames = @("type:defect", "waiting")

        $dictWithout = Write-FixtureDictionary $fx @((LabelEntry "type:defect"))
        $out = & { $script:exitCodeCapture = Invoke-LabelDictionaryCheckMain -RepoRoot $fx -DictionaryPath $dictWithout -Repo "example/repo" } 6>&1 | Out-String
        $script:exitCodeCapture | Should -Be 1
        $out | Should -Match "waiting"

        $dictWith = Write-FixtureDictionary $fx @((LabelEntry "type:defect"), (LabelEntry "waiting"))
        (Invoke-LabelDictionaryCheckMain -RepoRoot $fx -DictionaryPath $dictWith -Repo "example/repo") | Should -Be 0
    }

    It "a quoted comment-style mention that is ALSO a declared label is harmless (no false failure)" {
        $fx = New-Fixture "quoted-comment-mention"
        Write-FixtureScript $fx "scripts\example-gate.ps1" '# a label like "x-no-issue" merely CONTAINS "no-issue"'
        $dictPath = Write-FixtureDictionary $fx @((LabelEntry "no-issue"))
        $script:RealLabelNames = @("no-issue")

        $exit = Invoke-LabelDictionaryCheckMain -RepoRoot $fx -DictionaryPath $dictPath -Repo "example/repo"

        $exit | Should -Be 0
    }

    It "a bare-word token substring inside a longer quoted identifier is not a false match (word-boundary guard)" {
        $fx = New-Fixture "word-boundary"
        Write-FixtureScript $fx "scripts\example-gate.ps1" '@("number,title,url,createdAt,body,blockedBy")'
        $dictPath = Write-FixtureDictionary $fx @((LabelEntry "blocked"))
        $script:RealLabelNames = @("blocked")

        $exit = Invoke-LabelDictionaryCheckMain -RepoRoot $fx -DictionaryPath $dictPath -Repo "example/repo"

        # "blockedBy" must not be read as a reference to the label "blocked" - if it were, this
        # would still pass today (both are declared), so the real assertion is that scanning
        # ran at all and did not throw; the negative shape of this guard is exercised directly
        # by NOT declaring "blocked" and confirming a clean run below.
        $exit | Should -Be 0

        $dictPathNoBlocked = Write-FixtureDictionary $fx @((LabelEntry "type:defect"))
        $script:RealLabelNames = @("type:defect")
        $exitNoBlocked = Invoke-LabelDictionaryCheckMain -RepoRoot $fx -DictionaryPath $dictPathNoBlocked -Repo "example/repo"
        $exitNoBlocked | Should -Be 0
    }

    It "a comment-only mention (never quoted) is not a false match" {
        $fx = New-Fixture "comment-only"
        Write-FixtureScript $fx "scripts\lib\example.ps1" '# No `type:docs` / `type:test` label exists today'
        $dictPath = Write-FixtureDictionary $fx @((LabelEntry "type:defect"))
        $script:RealLabelNames = @("type:defect")

        $exit = Invoke-LabelDictionaryCheckMain -RepoRoot $fx -DictionaryPath $dictPath -Repo "example/repo"

        $exit | Should -Be 0
    }

    It "dictionary label missing from the real repository is caught, named" {
        $fx = New-Fixture "missing-from-repo"
        Write-FixtureScript $fx "scripts\example-gate.ps1" '"nothing relevant here"'
        $dictPath = Write-FixtureDictionary $fx @((LabelEntry "wave:9"))
        $script:RealLabelNames = @()

        $out = & { $script:exitCodeCapture = Invoke-LabelDictionaryCheckMain -RepoRoot $fx -DictionaryPath $dictPath -Repo "example/repo" } 6>&1 | Out-String

        $script:exitCodeCapture | Should -Be 1
        $out | Should -Match "wave:9"
        $out | Should -Match "missing from repo"
    }

    It "AC-5 guard: a label referenced in code that is explicitly excluded names the exclusion reason, not a generic undeclared message" {
        $fx = New-Fixture "excluded-referenced"
        Write-FixtureScript $fx "scripts\example-gate.ps1" '$script:ExceptionLabels = @("lane:mac")'
        $dictPath = Write-FixtureDictionary $fx @((LabelEntry "blocked")) @((ExcludedEntry "lane:mac" "closed by owner decision, do not recreate"))
        $script:RealLabelNames = @("blocked")

        $out = & { $script:exitCodeCapture = Invoke-LabelDictionaryCheckMain -RepoRoot $fx -DictionaryPath $dictPath -Repo "example/repo" } 6>&1 | Out-String

        $script:exitCodeCapture | Should -Be 1
        $out | Should -Match "lane:mac"
        $out | Should -Match "EXCLUDED"
        $out | Should -Match "closed by owner decision"
    }

    It "AC-5 guard: an excluded label that reappeared as a real repo label is caught even with no code reference" {
        $fx = New-Fixture "excluded-recreated"
        Write-FixtureScript $fx "scripts\example-gate.ps1" '"nothing relevant here"'
        $dictPath = Write-FixtureDictionary $fx @((LabelEntry "blocked")) @((ExcludedEntry "lane:research" "removed 2026-08-15, do not recreate"))
        $script:RealLabelNames = @("blocked", "lane:research")

        $out = & { $script:exitCodeCapture = Invoke-LabelDictionaryCheckMain -RepoRoot $fx -DictionaryPath $dictPath -Repo "example/repo" } 6>&1 | Out-String

        $script:exitCodeCapture | Should -Be 1
        $out | Should -Match "lane:research"
        $out | Should -Match "exists as a real label"
    }

    It "an excluded label marked repoLabelRetained is NOT a finding when it exists in the repo" {
        $fx = New-Fixture "excluded-retained"
        Write-FixtureScript $fx "scripts\example-gate.ps1" '"nothing relevant here"'
        $dictPath = Write-FixtureDictionary $fx @((LabelEntry "type:defect")) @((ExcludedEntry "blocked" "retired from active use" $true "kept in the repo on purpose, not deleted again"))
        $script:RealLabelNames = @("type:defect", "blocked")

        $exit = Invoke-LabelDictionaryCheckMain -RepoRoot $fx -DictionaryPath $dictPath -Repo "example/repo"

        $exit | Should -Be 0
    }

    It "repoLabelRetained only exempts condition (c) - a code reference to an ordinary (non-'blocked') retained-excluded label still fails condition (a)" {
        # 'blocked' itself is not exercised via the quoted-span/bare-word path for this case:
        # it was deliberately dropped from $script:KnownBareLabelWords when it retired (see
        # this script's own comment on that removal) - a colon-family token
        # exercises the same "opt-out is narrow" guarantee via that path instead. 'blocked'
        # specifically is covered below by the flag-anchored mutation scan, which is independent of $script:KnownBareLabelWords entirely.
        $fx = New-Fixture "excluded-retained-referenced"
        Write-FixtureScript $fx "scripts\example-gate.ps1" '$script:Foo = @("lane:mac")'
        $dictPath = Write-FixtureDictionary $fx @((LabelEntry "type:defect")) @((ExcludedEntry "lane:mac" "closed by owner decision, do not recreate" $true "kept in the repo for findability on old issues"))
        $script:RealLabelNames = @("type:defect", "lane:mac")

        $out = & { $script:exitCodeCapture = Invoke-LabelDictionaryCheckMain -RepoRoot $fx -DictionaryPath $dictPath -Repo "example/repo" } 6>&1 | Out-String

        $script:exitCodeCapture | Should -Be 1
        $out | Should -Match "'lane:mac'"
        $out | Should -Match "EXCLUDED"
    }

    # ---------------------------------------------------------------------------------------
    # Mutation proof: dropping 'blocked' from
    # $script:KnownBareLabelWords plus repoLabelRetained:true on its excluded[]
    # entry combine into a silent hole unless something else still catches a LIVE
    # code reference - without Get-LabelMutationFlagTokens (the fix for this hole), a
    # script line like `--add-label 'blocked'` is invisible to the bare-word scan (the word was
    # removed from the vocabulary) and condition (c) is deliberately relaxed for this entry, so
    # nothing would ever flag it. These cases assert the closed state: reverting
    # Get-LabelMutationFlagTokens's call site (removing its invocation from
    # Get-ScannedLabelReferences) reproduces the pre-fix hole - each case below then returns
    # exit 0 instead of 1, which is how this test file was hand-verified against the pre-fix
    # source before this fix was written.

    It "a live --add-label 'blocked' reference fails condition (a) even though 'blocked' is repoLabelRetained" {
        $fx = New-Fixture "b2-add-label-blocked"
        Write-FixtureScript $fx "scripts\example-update.ps1" "Invoke-Gh @('issue', 'edit', `"`$N`", '--add-label', 'blocked')"
        $dictPath = Write-FixtureDictionary $fx @((LabelEntry "status:next")) @((ExcludedEntry "blocked" "retired from active use" $true "interim, deleted once the flag-anchored scan lands"))
        $script:RealLabelNames = @("status:next", "blocked")

        $out = & { $script:exitCodeCapture = Invoke-LabelDictionaryCheckMain -RepoRoot $fx -DictionaryPath $dictPath -Repo "example/repo" } 6>&1 | Out-String

        $script:exitCodeCapture | Should -Be 1
        $out | Should -Match "'blocked'"
        $out | Should -Match "EXCLUDED"
    }

    It "the PowerShell-style -AddLabel flag is caught the same way as the gh CLI --add-label flag" {
        $fx = New-Fixture "b2-addlabel-flag"
        Write-FixtureScript $fx "scripts\example-gate.ps1" "Set-IssueLabel -IssueNumber `$N -AddLabel blocked"
        $dictPath = Write-FixtureDictionary $fx @((LabelEntry "status:next")) @((ExcludedEntry "blocked" "retired from active use" $true "interim, deleted once the flag-anchored scan lands"))
        $script:RealLabelNames = @("status:next", "blocked")

        $out = & { $script:exitCodeCapture = Invoke-LabelDictionaryCheckMain -RepoRoot $fx -DictionaryPath $dictPath -Repo "example/repo" } 6>&1 | Out-String

        $script:exitCodeCapture | Should -Be 1
        $out | Should -Match "'blocked'"
    }

    It "an --add-label call for a currently-declared label is not a false finding" {
        $fx = New-Fixture "b2-add-label-declared"
        Write-FixtureScript $fx "scripts\example-claim.ps1" "Invoke-Gh @('issue', 'edit', `"`$IssueNumber`", '--repo', `$script:Repo, '--add-label', 'status:in-progress')"
        $dictPath = Write-FixtureDictionary $fx @((LabelEntry "status:in-progress")) @((ExcludedEntry "blocked" "retired from active use" $true "interim, deleted once the flag-anchored scan lands"))
        $script:RealLabelNames = @("status:in-progress", "blocked")

        $exit = Invoke-LabelDictionaryCheckMain -RepoRoot $fx -DictionaryPath $dictPath -Repo "example/repo"

        $exit | Should -Be 0
    }

    It "the plain word 'blocked' used away from an --add-label/-AddLabel flag (a status value, human-facing prose) is still not a false finding" {
        $fx = New-Fixture "b2-no-false-positive"
        Write-FixtureScript $fx "scripts\example-status.ps1" '$script:ResultStatuses = @("pr_open", "blocked", "released", "no_change")'
        Write-FixtureScript $fx "scripts\gh-reviewer.ps1" 'Deny "a blocked delegation is a recorded finding, a self-approval is not."'
        $dictPath = Write-FixtureDictionary $fx @((LabelEntry "status:next")) @((ExcludedEntry "blocked" "retired from active use" $true "interim, deleted once the flag-anchored scan lands"))
        $script:RealLabelNames = @("status:next", "blocked")

        $exit = Invoke-LabelDictionaryCheckMain -RepoRoot $fx -DictionaryPath $dictPath -Repo "example/repo"

        $exit | Should -Be 0
    }

    It "dispatcher-tick shape: a requiredNonEmpty family with zero real members is caught (the wave:* pattern-only dependency (a)/(b) cannot see)" {
        $fx = New-Fixture "family-required-empty"
        # defect-triage-check.ps1's real shape: the script never quotes a concrete 'wave:N' (Historical: tag anwisa-2.x-final.)
        # literal anywhere, only the pattern '^wave:' - so (a)'s literal-token scan finds
        # nothing to flag on its own; only the family check (condition d) can catch this.
        Write-FixtureScript $fx "scripts\example-gate.ps1" "if (`$labelNames -match '^wave:') { }"
        $dictPath = Write-FixtureDictionary $fx @((LabelEntry "blocked")) @() @((FamilyEntry "wave" $true))
        $script:RealLabelNames = @("blocked")

        $out = & { $script:exitCodeCapture = Invoke-LabelDictionaryCheckMain -RepoRoot $fx -DictionaryPath $dictPath -Repo "example/repo" } 6>&1 | Out-String

        $script:exitCodeCapture | Should -Be 1
        $out | Should -Match "required family has no real member"
        $out | Should -Match "wave"
    }

    It "a requiredNonEmpty family with at least one real member passes" {
        $fx = New-Fixture "family-required-satisfied"
        $dictPath = Write-FixtureDictionary $fx @((LabelEntry "blocked")) @() @((FamilyEntry "wave" $true))
        $script:RealLabelNames = @("blocked", "wave:3")

        $exit = Invoke-LabelDictionaryCheckMain -RepoRoot $fx -DictionaryPath $dictPath -Repo "example/repo"

        $exit | Should -Be 0
    }

    It "AC-5: a family declared requiredNonEmpty=false (lane) with zero real members is NOT a finding - optional by design" {
        $fx = New-Fixture "family-optional-empty"
        $dictPath = Write-FixtureDictionary $fx @((LabelEntry "blocked")) @() @((FamilyEntry "lane" $false))
        $script:RealLabelNames = @("blocked")

        $exit = Invoke-LabelDictionaryCheckMain -RepoRoot $fx -DictionaryPath $dictPath -Repo "example/repo"

        $exit | Should -Be 0
    }

    It "a dictionary with zero declared labels is a usage failure, not a silent pass (exit 2)" {
        $fx = New-Fixture "empty-dictionary"
        $dictPath = Write-FixtureDictionary $fx @()

        $exit = Invoke-LabelDictionaryCheckMain -RepoRoot $fx -DictionaryPath $dictPath -Repo "example/repo"

        $exit | Should -Be 2
    }

    It "a missing dictionary file is a usage failure, not a silent pass (exit 2)" {
        $fx = New-Fixture "missing-dictionary"

        $exit = Invoke-LabelDictionaryCheckMain -RepoRoot $fx -DictionaryPath (Join-Path $fx "does-not-exist.json") -Repo "example/repo"

        $exit | Should -Be 2
    }

    It "the repo label set is read over REST (gh api repos/{owner}/{repo}/labels --paginate), never through a GraphQL-backed 'gh label list'" {
        # Mutation proof: a Claude Code cloud session's `gh` token answers every
        # GraphQL request with HTTP 403, so this gate - and through it all of verify.ps1 - went
        # red there for a reason unrelated to the tree. Asserting the argv, not just "it passed":
        # the BeforeEach mock would also accept a differently-spelled REST path, and a silent
        # revert to `label list` must fail loudly here rather than only in a cloud container.
        $fx = New-Fixture "rest-not-graphql"
        $dictPath = Write-FixtureDictionary $fx @((LabelEntry "overlap-ok"))
        $script:RealLabelNames = @("overlap-ok")

        $exit = Invoke-LabelDictionaryCheckMain -RepoRoot $fx -DictionaryPath $dictPath -Repo "example/repo"

        $exit | Should -Be 0
        $script:LastGhArgs[0] | Should -Be 'api'
        $script:LastGhArgs[1] | Should -BeLike 'repos/example/repo/labels*'
        $script:LastGhArgs | Should -Contain '--paginate'
        $script:LastGhArgs | Should -Not -Contain 'label'
        $script:LastGhArgs | Should -Not -Contain 'graphql'
    }

    It "a failing label-list call is a usage failure, not a silent pass (exit 2)" {
        $fx = New-Fixture "gh-failure"
        $dictPath = Write-FixtureDictionary $fx @((LabelEntry "blocked"))
        Mock Invoke-Gh { return [pscustomobject]@{ ExitCode = 1; Output = "simulated gh failure" } }

        $exit = Invoke-LabelDictionaryCheckMain -RepoRoot $fx -DictionaryPath $dictPath -Repo "example/repo" -MaxGhAttempts 3 -RetryDelaySeconds @(0, 0)

        $exit | Should -Be 2
    }

    # ---------------------------------------------------------------------------------------
    # Mutation proof: a real transport-shaped failure recovers via retry
    # without becoming a false pass on a genuine mismatch, a persistent transport failure exits
    # with its own distinct marker rather than silently skipping or being folded into "usage
    # error", and a genuinely non-transport `gh` failure is never retried or reclassified.

    It "a transport-shaped failure that recovers on a later attempt behaves exactly like a first-try success (exit 0, no leftover marker)" {
        $fx = New-Fixture "transport-recovers"
        $dictPath = Write-FixtureDictionary $fx @((LabelEntry "blocked"))
        $script:CallCount = 0
        Mock Invoke-Gh {
            param([string[]]$GhArgs)
            $script:CallCount++
            if ($script:CallCount -lt 3) {
                return [pscustomobject]@{ ExitCode = 1; Output = 'Post "https://api.github.com/graphql": EOF' }
            }
            $objs = @([pscustomobject]@{ name = "blocked" })
            return [pscustomobject]@{ ExitCode = 0; Output = ($objs | ConvertTo-Json -Depth 5 -Compress) }
        }

        $exit = Invoke-LabelDictionaryCheckMain -RepoRoot $fx -DictionaryPath $dictPath -Repo "example/repo" -MaxGhAttempts 3 -RetryDelaySeconds @(0, 0)

        $exit | Should -Be 0
        $script:CallCount | Should -Be 3
    }

    It "a transport-shaped failure that never recovers exits 3, distinctly marked - not exit 1 (real finding) or exit 2 (usage error), and not a silent skip" {
        $fx = New-Fixture "transport-exhausted"
        $dictPath = Write-FixtureDictionary $fx @((LabelEntry "blocked"))
        Mock Invoke-Gh {
            return [pscustomobject]@{ ExitCode = 1; Output = 'Post "https://api.github.com/graphql": EOF' }
        }

        $out = & { $script:exitCodeCapture = Invoke-LabelDictionaryCheckMain -RepoRoot $fx -DictionaryPath $dictPath -Repo "example/repo" -MaxGhAttempts 3 -RetryDelaySeconds @(0, 0) } 6>&1 | Out-String

        $script:exitCodeCapture | Should -Be 3
        $out | Should -Match "TRANSPORT FAILURE"
        $out | Should -Match "3 attempt"
    }

    It "a genuine content mismatch is never reclassified as a transport failure, even though the label-list call itself succeeds" {
        # Same shape as the existing 'missing from repo' case, restated here as an explicit
        # mutation-proof pair alongside the two transport cases above: this is the 'real defect
        # still colors the run red, and does so as finding 1, never as exit 3' half.
        $fx = New-Fixture "transport-not-real-defect"
        $dictPath = Write-FixtureDictionary $fx @((LabelEntry "wave:9"))
        $script:RealLabelNames = @()

        $out = & { $script:exitCodeCapture = Invoke-LabelDictionaryCheckMain -RepoRoot $fx -DictionaryPath $dictPath -Repo "example/repo" -MaxGhAttempts 3 -RetryDelaySeconds @(0, 0) } 6>&1 | Out-String

        $script:exitCodeCapture | Should -Be 1
        $out | Should -Not -Match "TRANSPORT FAILURE"
        $out | Should -Match "missing from repo"
    }

    It "a non-transport-shaped 'gh' failure is never retried and never produces the transport exit code" {
        $fx = New-Fixture "not-transport-shaped"
        $dictPath = Write-FixtureDictionary $fx @((LabelEntry "blocked"))
        $script:CallCount = 0
        Mock Invoke-Gh {
            $script:CallCount++
            return [pscustomobject]@{ ExitCode = 1; Output = "gh: authentication failed - run 'gh auth login'" }
        }

        $out = & { $script:exitCodeCapture = Invoke-LabelDictionaryCheckMain -RepoRoot $fx -DictionaryPath $dictPath -Repo "example/repo" -MaxGhAttempts 3 -RetryDelaySeconds @(0, 0) } 6>&1 | Out-String

        # Fails fast on the first attempt - no retry spent on a real (non-network) error.
        $script:CallCount | Should -Be 1
        $script:exitCodeCapture | Should -Be 2
        $out | Should -Not -Match "TRANSPORT FAILURE"
    }

    It "Test-TransportShapedFailure recognizes the exact recorded provenance error text and rejects an ordinary content-shaped error" {
        Test-TransportShapedFailure 'Post "https://api.github.com/graphql": EOF' | Should -Be $true
        Test-TransportShapedFailure "label not found" | Should -Be $false
        Test-TransportShapedFailure "" | Should -Be $false
    }

    It "a scenario that cannot be cleared before the label exists is clearable once it does" {
        $fx = New-Fixture "ac4-shape"
        Write-FixtureScript $fx "scripts\example-gate.ps1" '"nothing relevant here"'
        $dictPath = Write-FixtureDictionary $fx @((LabelEntry "overlap-ok"))

        $script:RealLabelNames = @()
        $before = Invoke-LabelDictionaryCheckMain -RepoRoot $fx -DictionaryPath $dictPath -Repo "example/repo"
        $before | Should -Be 1

        $script:RealLabelNames = @("overlap-ok")
        $after = Invoke-LabelDictionaryCheckMain -RepoRoot $fx -DictionaryPath $dictPath -Repo "example/repo"
        $after | Should -Be 0
    }

    It "AC-2/AC-3: the production dictionary (scripts/label-dictionary.json) passes against the real repository" {
        # Standing, re-run-every-verify proof - same reasoning as gate-scan-usage-check.tests.ps1's
        # own "AC-2: the production check ... passes against the real repo" case. Uses the REAL
        # Invoke-Gh (unmocked in this one It, via -RemoveParameterValidation not needed since
        # Mock is scoped per-It by BeforeEach - this It overrides it back to the genuine
        # implementation via InModuleScope-free direct removal) so this is a live check against
        # the real usov-andrey/anwisa label set, not a fixture.
        Mock Invoke-Gh {
            param([string[]]$GhArgs)
            $ErrorActionPreference = 'Continue'
            $realGh = (Get-Command gh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1)
            if (-not $realGh) { throw "'gh' not found on PATH - cannot run the real-repo production check" }
            $out = & $realGh.Source @GhArgs 2>&1
            return [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = ($out -join "`n") }
        }

        $realDictPath = Join-Path $script:RealRepoRoot "scripts\label-dictionary.json"
        $exit = Invoke-LabelDictionaryCheckMain -RepoRoot $script:RealRepoRoot -DictionaryPath $realDictPath -Repo "usov-andrey/anwisa"

        $exit | Should -Be 0
    }
}
