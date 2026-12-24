# Pester regression for scripts/function-duplication-check.ps1.
#
# Real throwaway git repos (New-Fixture below), not a hand-typed re-implementation of the scan -
# Get-FunctionDuplicationTrackedFiles calls `git ls-files` for real, so the fixture has to be a
# real repo with real commits for that call to see anything at all (same reasoning
# pr-size-check.tests.ps1's own LOCAL-mode fixture gives for the identical choice). No Mock is
# used: nothing here calls `gh`, and the function under test is pure text scanning plus git.
#
# NOT registered in any scripts/gates.json entry's "pesterTests" array, deliberately. That field marks a file as "migrated to Pester, no more fake-gh PATH shim"
# for scripts/pester-gate-check.ps1, which then requires a real `Mock` call to prove it. This
# gate's only external dependency is `git ls-files`, and the honest fixture for that is a real
# throwaway repository (built below) - there is nothing to Mock, and adding a token `Mock` call
# purely to satisfy that manifest would be exactly the "looks verified" move the gate itself
# exists to prevent. The tests still run on every push regardless: scripts/tests/run-tests.ps1
# discovers this file by directory walk, not by reading that manifest.

if (-not $env:ANWISA_PESTER_SELFRUN) {
    . (Join-Path $PSScriptRoot "helpers\invoke-pester-selfrun.ps1")
    Invoke-PesterSelfRunOrExit -ScriptPath $PSCommandPath
}

Describe "function-duplication-check.ps1" {

    BeforeAll {
        $script:CheckScript = Join-Path (Split-Path -Parent $PSScriptRoot) "function-duplication-check.ps1"
        $script:Utf8NoBom = [System.Text.UTF8Encoding]::new($false)
        $script:FixtureRoot = Join-Path ([System.IO.Path]::GetTempPath()) "rfg-func-dup-pester-$([guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Force -Path $script:FixtureRoot | Out-Null

        # Dot-sourced with no arguments - every param is optional at the top level; every real
        # scenario below calls Invoke-FunctionDuplicationCheckMain directly, same pattern
        # pr-size-check.tests.ps1 already uses.
        . $script:CheckScript

        function script:Invoke-GitQuiet {
            param([string]$WorkDir, [string[]]$GitArgs)
            Push-Location $WorkDir
            try {
                $prevEap = $ErrorActionPreference
                $ErrorActionPreference = 'Continue'
                try { & git @GitArgs *> $null }
                finally { $ErrorActionPreference = $prevEap }
                if ($LASTEXITCODE -ne 0) { throw "git $($GitArgs -join ' ') failed with exit $LASTEXITCODE in $WorkDir" }
            }
            finally { Pop-Location }
        }

        function script:Write-FixtureFile([string]$Root, [string]$RelPath, [string]$Content) {
            $full = Join-Path $Root ($RelPath -replace '/', '\')
            New-Item -ItemType Directory -Force -Path (Split-Path -Parent $full) | Out-Null
            [System.IO.File]::WriteAllText($full, $Content, $script:Utf8NoBom)
        }

        # Builds a real git repo under $FixtureRoot, writes every (relPath, content) pair from
        # $Files, and commits everything - a single helper so each scenario below is one call.
        function script:New-Fixture([string]$Label, [hashtable]$Files) {
            $work = Join-Path $script:FixtureRoot ("$Label-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
            New-Item -ItemType Directory -Force -Path $work | Out-Null
            Invoke-GitQuiet -WorkDir $work -GitArgs @('init', '-q')
            Invoke-GitQuiet -WorkDir $work -GitArgs @('config', 'user.email', 'func-dup-test@example.invalid')
            Invoke-GitQuiet -WorkDir $work -GitArgs @('config', 'user.name', 'func-dup test')
            foreach ($rel in $Files.Keys) {
                Write-FixtureFile $work $rel $Files[$rel]
            }
            Invoke-GitQuiet -WorkDir $work -GitArgs @('add', '-A')
            Invoke-GitQuiet -WorkDir $work -GitArgs @('commit', '-q', '-m', 'init: fixture')
            return $work
        }

        function script:Write-Baseline([string]$Root, [object[]]$Entries) {
            $path = Join-Path $Root "scripts\function-duplication-baseline.json"
            New-Item -ItemType Directory -Force -Path (Split-Path -Parent $path) | Out-Null
            $json = if ($Entries.Count -eq 0) { '[]' } else { $Entries | ConvertTo-Json -Depth 5 }
            [System.IO.File]::WriteAllText($path, $json, $script:Utf8NoBom)
            return $path
        }

        # Runs the REAL script as a child process, never in-process, for exactly one reason:
        # Assert-GateScanNonEmpty (scripts/lib/gate-scan.ps1) calls `exit 2` directly, by design
        # (its own header: `exit` inside a dot-sourced function ends the SCRIPT). Calling
        # Invoke-FunctionDuplicationCheckMain in-process is safe for every OTHER scenario in this
        # file because none of them reach that assertion's failure branch - the one that does
        # (empty scan) would tear down THIS Pester process along with it if called the same way.
        # Same Start-Process + redirect-to-file pattern docs/roles/worker.md's own Boundaries
        # section names for every detached call in this repo (never `2>&1`/`*>` under
        # $ErrorActionPreference = "Stop").
        function script:Invoke-FunctionDuplicationCheckProcess([string]$Root, [string]$BaselinePath) {
            $outFile = [System.IO.Path]::GetTempFileName()
            $errFile = [System.IO.Path]::GetTempFileName()
            try {
                $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $script:CheckScript, '-RepoRoot', $Root, '-BaselinePath', $BaselinePath)
                $proc = Start-Process -FilePath (Get-Process -Id $PID).Path -ArgumentList $argList -NoNewWindow -PassThru -Wait `
                    -RedirectStandardOutput $outFile -RedirectStandardError $errFile
                $out = if (Test-Path -LiteralPath $outFile) { Get-Content -LiteralPath $outFile -Raw -Encoding UTF8 } else { "" }
                return [pscustomobject]@{ ExitCode = $proc.ExitCode; Output = $out }
            }
            finally {
                Remove-Item -LiteralPath $outFile, $errFile -Force -ErrorAction SilentlyContinue
            }
        }
    }

    AfterAll {
        if (Test-Path -LiteralPath $script:FixtureRoot) {
            Remove-Item -LiteralPath $script:FixtureRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    Context "no duplication" {
        It "exits 0 when every function name is defined in exactly one file" {
            $root = New-Fixture "clean" @{
                "scripts/a.ps1" = "function Get-Alpha { return 1 }`n"
                "scripts/b.ps1" = "function Get-Beta { return 2 }`n"
            }
            $baseline = Write-Baseline $root @()
            $exit = Invoke-FunctionDuplicationCheckMain -RepoRoot $root -BaselinePath $baseline
            $exit | Should -Be 0
        }
    }

    Context "a duplicate is caught" {
        It "exits 1 when a function is declared in two files with no baseline entry" {
            $root = New-Fixture "dup" @{
                "scripts/a.ps1" = "function Resolve-Thing { return 1 }`n"
                "scripts/b.ps1" = "function Resolve-Thing { return 2 }`n"
            }
            $baseline = Write-Baseline $root @()
            $exit = Invoke-FunctionDuplicationCheckMain -RepoRoot $root -BaselinePath $baseline
            $exit | Should -Be 1
        }

        It "excludes scripts/tests/** from the scan (a test helper duplicate is not a violation)" {
            $root = New-Fixture "tests-excluded" @{
                # A file outside scripts/tests/ keeps the overall scan non-empty (Assert-
                # GateScanNonEmpty) - the fixture under test is the excluded pair below, not an
                # empty-scan scenario, which is its own Context further down.
                "scripts/dummy.ps1"           = "function Get-Dummy { return 0 }`n"
                "scripts/tests/helpers/a.ps1" = "function Resolve-Thing { return 1 }`n"
                "scripts/tests/helpers/b.ps1" = "function Resolve-Thing { return 2 }`n"
            }
            $baseline = Write-Baseline $root @()
            $exit = Invoke-FunctionDuplicationCheckMain -RepoRoot $root -BaselinePath $baseline
            $exit | Should -Be 0
        }

        It "does not false-positive on a function name only mentioned in a comment" {
            $root = New-Fixture "comment-only" @{
                "scripts/a.ps1" = "function Resolve-Thing { return 1 }`n"
                "scripts/b.ps1" = "# function Resolve-Thing used to live here, moved to a.ps1`n"
            }
            $baseline = Write-Baseline $root @()
            $exit = Invoke-FunctionDuplicationCheckMain -RepoRoot $root -BaselinePath $baseline
            $exit | Should -Be 0
        }
    }

    Context "baseline ratchet" {
        It "stays green when a baselined name is duplicated in exactly the baselined count of files" {
            $root = New-Fixture "baselined-exact" @{
                "scripts/a.ps1" = "function Resolve-Thing { return 1 }`n"
                "scripts/b.ps1" = "function Resolve-Thing { return 2 }`n"
            }
            $baseline = Write-Baseline $root @(
                [pscustomobject]@{ functionName = "Resolve-Thing"; files = @("scripts/a.ps1", "scripts/b.ps1"); count = 2; reason = "legacy debt for this fixture" }
            )
            $exit = Invoke-FunctionDuplicationCheckMain -RepoRoot $root -BaselinePath $baseline
            $exit | Should -Be 0
        }

        It "reddens when a baselined name grows past its baselined count" {
            $root = New-Fixture "baselined-grown" @{
                "scripts/a.ps1" = "function Resolve-Thing { return 1 }`n"
                "scripts/b.ps1" = "function Resolve-Thing { return 2 }`n"
                "scripts/c.ps1" = "function Resolve-Thing { return 3 }`n"
            }
            $baseline = Write-Baseline $root @(
                [pscustomobject]@{ functionName = "Resolve-Thing"; files = @("scripts/a.ps1", "scripts/b.ps1"); count = 2; reason = "legacy debt for this fixture" }
            )
            $exit = Invoke-FunctionDuplicationCheckMain -RepoRoot $root -BaselinePath $baseline
            $exit | Should -Be 1
        }

        It "stays green when a baselined name shrinks below its baselined count (improvement)" {
            $root = New-Fixture "baselined-shrunk" @{
                "scripts/a.ps1" = "function Resolve-Thing { return 1 }`n"
                "scripts/b.ps1" = "# collapsed into a.ps1`n"
            }
            $baseline = Write-Baseline $root @(
                [pscustomobject]@{ functionName = "Resolve-Thing"; files = @("scripts/a.ps1", "scripts/b.ps1"); count = 2; reason = "legacy debt for this fixture" }
            )
            $exit = Invoke-FunctionDuplicationCheckMain -RepoRoot $root -BaselinePath $baseline
            $exit | Should -Be 0
        }

        It "rejects a baseline entry that has no reason (AC-2: justification is required)" {
            $root = New-Fixture "baseline-no-reason" @{
                "scripts/a.ps1" = "function Resolve-Thing { return 1 }`n"
                "scripts/b.ps1" = "function Resolve-Thing { return 2 }`n"
            }
            $baseline = Write-Baseline $root @(
                [pscustomobject]@{ functionName = "Resolve-Thing"; files = @("scripts/a.ps1", "scripts/b.ps1"); count = 2 }
            )
            $exit = Invoke-FunctionDuplicationCheckMain -RepoRoot $root -BaselinePath $baseline
            $exit | Should -Be 2
        }
    }

    Context "-WriteBaseline" {
        It "captures the current duplicate set, and a subsequent gate run against it is green" {
            $root = New-Fixture "write-baseline" @{
                "scripts/a.ps1" = "function Resolve-Thing { return 1 }`n"
                "scripts/b.ps1" = "function Resolve-Thing { return 2 }`n"
                "scripts/c.ps1" = "function Get-Solo { return 3 }`n"
            }
            $baselinePath = Join-Path $root "scripts\function-duplication-baseline.json"
            $writeExit = Invoke-FunctionDuplicationCheckMain -RepoRoot $root -BaselinePath $baselinePath -WriteBaseline
            $writeExit | Should -Be 0
            Test-Path -LiteralPath $baselinePath | Should -Be $true

            $written = Get-Content -LiteralPath $baselinePath -Raw -Encoding UTF8 | ConvertFrom-Json
            @($written).Count | Should -Be 1
            (@($written))[0].functionName | Should -Be "Resolve-Thing"
            (@($written))[0].count | Should -Be 2
            [string]::IsNullOrWhiteSpace((@($written))[0].reason) | Should -Be $false

            $gateExit = Invoke-FunctionDuplicationCheckMain -RepoRoot $root -BaselinePath $baselinePath
            $gateExit | Should -Be 0
        }

        It "records the session from the old variable name, the new name winning when both are set" {
            . (Join-Path (Split-Path -Parent $PSScriptRoot) "lib\legacy-env.ps1")
            $legacy = Get-AnwisaLegacyEnvName -Name 'ANWISA_AGENT'
            $saved = @{ new = $env:ANWISA_AGENT; old = [Environment]::GetEnvironmentVariable($legacy) }
            $root = New-Fixture "write-baseline-agent" @{
                "scripts/a.ps1" = "function Resolve-Thing { return 1 }`n"
                "scripts/b.ps1" = "function Resolve-Thing { return 2 }`n"
            }
            $baselinePath = Join-Path $root "scripts\function-duplication-baseline.json"
            try {
                $captured = foreach ($case in @(@{ new = $null; old = 'old-session' }, @{ new = 'new-session'; old = 'old-session' }, @{ new = $null; old = $null })) {
                    [Environment]::SetEnvironmentVariable('ANWISA_AGENT', $case.new)
                    [Environment]::SetEnvironmentVariable($legacy, $case.old)
                    Invoke-FunctionDuplicationCheckMain -RepoRoot $root -BaselinePath $baselinePath -WriteBaseline | Should -Be 0
                    (@(Get-Content -LiteralPath $baselinePath -Raw -Encoding UTF8 | ConvertFrom-Json))[0].capturedBy
                }
            }
            finally {
                [Environment]::SetEnvironmentVariable('ANWISA_AGENT', $saved.new)
                [Environment]::SetEnvironmentVariable($legacy, $saved.old)
            }
            $captured | Should -Be @('old-session', 'new-session', 'unknown')
        }
    }

    Context "empty scan" {
        It "exits 2 when RepoRoot has no scripts/**/*.ps1 file at all" {
            $root = New-Fixture "no-scripts-dir" @{
                "README.md" = "nothing under scripts/ here`n"
            }
            $baseline = Write-Baseline $root @()
            # Child process, deliberately - see Invoke-FunctionDuplicationCheckProcess's own
            # comment: this is the one scenario that reaches Assert-GateScanNonEmpty's real
            # `exit 2`, which must not run in this Pester process itself.
            $result = Invoke-FunctionDuplicationCheckProcess -Root $root -BaselinePath $baseline
            $result.ExitCode | Should -Be 2
            $result.Output | Should -Match 'EMPTY SCAN'
        }
    }
}
