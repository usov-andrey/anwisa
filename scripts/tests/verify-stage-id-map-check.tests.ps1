# Pester regression for scripts/verify-stage-id-map-check.ps1 (re-pointed at scripts/gates.json
# by ADR-007 AC-3).
#
# Two tiers, on purpose.
# The synthetic fixtures below pin the comparison's behaviour on a throwaway runner file plus a
# throwaway gates.json stand-in. The last Context pins the gate against THIS repository's real
# scripts/verify.ps1, paired with a mutated copy of the real scripts/gates.json missing several
# verify-stage entries - the negative proof the gate originally required, carried forward
# through the re-pointing: the check reddens on a real state it was written to catch, not
# only on states invented from nothing. That test cannot rot into a tautology, because it never
# reads the live manifest as its "missing" input; it substitutes a reconstructed one.
#
# One title cannot be written down in this file. The platform-free gate scans every tracked file
# under scripts/, this file included, so the third canon step's title - which names the platform -
# is matched by shape ('-free (harness canon)') rather than spelled out. The boundary is that
# the gate does not get an exemption to suit a test; the re-pointing kept that boundary, moving
# the exemption from an id shape (in scripts/gates-manifest-check.ps1, retired) to a title shape
# (in this gate, since it now compares titles against scripts/gates.json's verifyStageTitle field).
#
# NOT registered in scripts/pester-gates.json: nothing here to Mock, and
# a token Mock added to satisfy a manifest would be the "look verified" move these gates exist to
# prevent. scripts/tests/run-tests.ps1 discovers the directory regardless of that manifest.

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

Describe "verify-stage-id-map-check.ps1 (re-pointed at gates.json)" {

    BeforeAll {
        $script:ScriptsDir = Split-Path -Parent $PSScriptRoot
        $script:RepoRootReal = Split-Path -Parent $script:ScriptsDir
        $script:CheckScript = Join-Path $script:ScriptsDir "verify-stage-id-map-check.ps1"
        $script:RealVerify = Join-Path $script:ScriptsDir "verify.ps1"
        $script:RealGatesManifest = Join-Path $script:ScriptsDir "gates.json"

        function Invoke-Check {
            # -ExpectedFreeTitleHash defaults to $script:FreeStubTitleHash (the fixture's own
            # "sample-free (harness canon)" digest) so every fixture-based test gets a matching
            # hash for free, same as it gets $script:FreeStubTitle for free unless it opts out.
            # Pass -ExpectedFreeTitleHash $null explicitly (the "against this repository" tests
            # below do) to fall back to the script's own real-title default instead.
            param([string]$VerifyScriptPath, [string]$GatesManifestPath, [string]$ExpectedFreeTitleHash = $script:FreeStubTitleHash)
            $argsList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $script:CheckScript,
                '-VerifyScriptPath', $VerifyScriptPath, '-GatesManifestPath', $GatesManifestPath)
            if ($ExpectedFreeTitleHash) { $argsList += @('-ExpectedFreeTitleHash', $ExpectedFreeTitleHash) }
            $out = & pwsh @argsList 2>&1
            return [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = ($out | Out-String) }
        }

        # The one Invoke-Step title every fixture runner carries by default, matching this gate's
        # own mandatory PATTERN-EXEMPTION shape ("-free (harness canon)") - the real runner always
        # has exactly one such title (the harness canon's platform-name gate) and this gate demands
        # exactly one exists, so a fixture that omits it without meaning to would fail every other
        # assertion on an unrelated PATTERN-EXEMPTION finding instead. Precedent: scripts/tests/
        # gates-manifest-check.tests.ps1's own New-VerifyFixture appends "sample-free" the same way
        # for the identical (id-shaped, now retired) exemption.
        $script:FreeStubTitle = "sample-free (harness canon)"

        # SHA-256 hex digest of $script:FreeStubTitle - passed as -ExpectedFreeTitleHash by
        # Invoke-Check's own default above, so every test that does not care about the identity
        # check gets a matching hash for free, the same way every fixture gets
        # $script:FreeStubTitle for free unless it opts out with -NoFreeStub.
        function Get-TestSha256HexDigest([string]$Text) {
            $sha256 = [System.Security.Cryptography.SHA256]::Create()
            try {
                $bytes = $sha256.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($Text))
            }
            finally { $sha256.Dispose() }
            return -join ($bytes | ForEach-Object { $_.ToString('x2') })
        }
        $script:FreeStubTitleHash = Get-TestSha256HexDigest $script:FreeStubTitle

        # The digest of 'widget-free (harness canon)' - the alternate '-free'-shaped title the
        # identity-check tests below use to stand in for "a different gate that happens to share
        # the exempt suffix".
        $script:WidgetFreeTitleHash = Get-TestSha256HexDigest "widget-free (harness canon)"

        # A minimal stand-in for the runner: just enough Invoke-Step calls to pin the comparison.
        # The gate reads structure, not semantics. Every fixture carries $script:FreeStubTitle
        # unless -NoFreeStub opts out (for the tests that exercise the exemption logic itself).
        function New-RunnerFixture {
            param([string[]]$Steps, [string]$Extra = '', [switch]$NoFreeStub)

            $allSteps = if ($NoFreeStub) { $Steps } else { @($Steps) + @($script:FreeStubTitle) }

            $sb = [System.Text.StringBuilder]::new()
            [void]$sb.AppendLine('function Invoke-Step([string]$title, [scriptblock]$body) { & $body }')
            foreach ($s in $allSteps) {
                [void]$sb.AppendLine(('Invoke-Step "{0}" {{ $null = 1 }}' -f $s))
            }
            if ($Extra) { [void]$sb.AppendLine($Extra) }

            $path = Join-Path ([System.IO.Path]::GetTempPath()) ("runner-fixture-" + [guid]::NewGuid().ToString('N') + ".ps1")
            Set-Content -LiteralPath $path -Value $sb.ToString() -Encoding utf8NoBOM
            return $path
        }

        # A minimal stand-in for scripts/gates.json: a gates[] array of verify-stage entries, each
        # carrying the verifyStageTitle/id pair the real manifest carries.
        function New-GatesManifestFixture {
            param([string[]]$Titles, [switch]$OmitGatesArray)

            if ($OmitGatesArray) {
                $doc = [pscustomobject]@{ _comment = "no gates array" }
            }
            else {
                $i = 0
                $gates = @($Titles | ForEach-Object {
                        $i++
                        [pscustomobject]@{ id = "id$i"; path = $null; tiers = @("verify-stage"); verifyStageTitle = $_ }
                    })
                $doc = [pscustomobject]@{ gates = $gates }
            }
            $path = Join-Path ([System.IO.Path]::GetTempPath()) ("gates-fixture-" + [guid]::NewGuid().ToString('N') + ".json")
            Set-Content -LiteralPath $path -Value ($doc | ConvertTo-Json -Depth 5) -Encoding utf8NoBOM
            return $path
        }

        function Remove-Fixture {
            param([string]$Path)
            if ($Path -and (Test-Path -LiteralPath $Path)) { Remove-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue }
        }

        # The eleven verify-stage titles scripts/verify.ps1's stage-id map carried before this gate
        # existed, reconstructed here rather than read from the live manifest - that is what
        # makes the AC-3 negative proof below a proof and not a tautology.
        $script:PreIssue17Titles = @(
            "link check (TASK-013)"
            "pin reachability check"
            "mojibake check"
            "PS1 BOM / non-ASCII string literal check"
            "Windows-only calls in scripts/tests check"
            "comment language check"
            "ADR status check"
            "review scope closure check"
            "worklog format check"
            "context-size (required context <= 16000 characters)"
            "infra tests (scripts/tests)"
        )
    }

    Context "the comparison itself" {

        It "passes when every step is declared and the manifest declares nothing else" {
            $f = New-RunnerFixture -Steps @('alpha', 'beta')
            $m = New-GatesManifestFixture -Titles @('alpha', 'beta')
            try {
                $r = Invoke-Check -VerifyScriptPath $f -GatesManifestPath $m
                $r.ExitCode | Should -Be 0
                $r.Output | Should -Match 'all 3 verify step'
            }
            finally { Remove-Fixture $f; Remove-Fixture $m }
        }

        It "reddens on a step with no manifest entry - the defect this gate is about" {
            $f = New-RunnerFixture -Steps @('alpha', 'beta')
            $m = New-GatesManifestFixture -Titles @('alpha')
            try {
                $r = Invoke-Check -VerifyScriptPath $f -GatesManifestPath $m
                $r.ExitCode | Should -Be 1
                $r.Output | Should -Match 'no verify-stage manifest entry'
                $r.Output | Should -Match '- beta'
            }
            finally { Remove-Fixture $f; Remove-Fixture $m }
        }

        It "reddens on a manifest entry with no step behind it" {
            $f = New-RunnerFixture -Steps @('alpha')
            $m = New-GatesManifestFixture -Titles @('alpha', 'ghost')
            try {
                $r = Invoke-Check -VerifyScriptPath $f -GatesManifestPath $m
                $r.ExitCode | Should -Be 1
                $r.Output | Should -Match 'no step behind them'
                $r.Output | Should -Match '- ghost'
            }
            finally { Remove-Fixture $f; Remove-Fixture $m }
        }

        It "stays green when a step and its manifest entry are removed together - gate-removal-notice's job, not this gate's" {
            # The trap this gate had to avoid: making manifest and step set identical by
            # construction would have left scripts/gate-removal-notice-check.ps1 with nothing to
            # diff. Removing both halves in one commit is a consistent state here, and the id
            # vanishing from scripts/gates.json is precisely what that other check fires on.
            $f = New-RunnerFixture -Steps @('alpha')
            $m = New-GatesManifestFixture -Titles @('alpha')
            try {
                (Invoke-Check -VerifyScriptPath $f -GatesManifestPath $m).ExitCode | Should -Be 0
            }
            finally { Remove-Fixture $f; Remove-Fixture $m }
        }

        It "reddens on an Invoke-Step title it cannot read as a literal, rather than skipping it" {
            $f = New-RunnerFixture -Steps @('alpha') -Extra 'Invoke-Step $someTitle { $null = 1 }'
            $m = New-GatesManifestFixture -Titles @('alpha')
            try {
                $r = Invoke-Check -VerifyScriptPath $f -GatesManifestPath $m
                $r.ExitCode | Should -Be 1
                $r.Output | Should -Match 'cannot read as a literal string'
            }
            finally { Remove-Fixture $f; Remove-Fixture $m }
        }

        It "does not mistake this file's own prose for a call - it parses, it does not grep" {
            $f = New-RunnerFixture -Steps @('alpha') -Extra '# a comment mentioning Invoke-Step "phantom" here'
            $m = New-GatesManifestFixture -Titles @('alpha')
            try {
                (Invoke-Check -VerifyScriptPath $f -GatesManifestPath $m).ExitCode | Should -Be 0
            }
            finally { Remove-Fixture $f; Remove-Fixture $m }
        }

        It "reddens PATTERN-EXEMPTION when no title matches the exempt shape (-NoFreeStub)" {
            # Neither 'alpha' nor 'beta' end in "-free (harness canon)" - zero matches, so the
            # PATTERN-EXEMPTION finding fires even though 'alpha' would otherwise look like a
            # plain missing-entry case.
            $f = New-RunnerFixture -Steps @('alpha') -NoFreeStub
            $m = New-GatesManifestFixture -Titles @()
            try {
                $r = Invoke-Check -VerifyScriptPath $f -GatesManifestPath $m
                $r.ExitCode | Should -Be 1
                $r.Output | Should -Match 'PATTERN-EXEMPTION: expected exactly one .* found 0'
            }
            finally { Remove-Fixture $f; Remove-Fixture $m }
        }

        It "reddens PATTERN-EXEMPTION when two titles match the exempt shape (ambiguous)" {
            $f = New-RunnerFixture -Steps @('alpha', 'widget-free (harness canon)')
            $m = New-GatesManifestFixture -Titles @('alpha')
            try {
                $r = Invoke-Check -VerifyScriptPath $f -GatesManifestPath $m
                $r.ExitCode | Should -Be 1
                $r.Output | Should -Match 'PATTERN-EXEMPTION: expected exactly one .* found 2'
            }
            finally { Remove-Fixture $f; Remove-Fixture $m }
        }

        It "does not require a manifest entry for the one title matching the exempt shape" {
            # 'widget-free (harness canon)' is not $script:FreeStubTitle, so Invoke-Check's own
            # default -ExpectedFreeTitleHash (the fixture stub's digest) would not match it - pass
            # the matching hash explicitly, the same "deliberate rename" path a real rename of the
            # harness's platform-name gate would take.
            $f = New-RunnerFixture -Steps @('alpha', 'widget-free (harness canon)') -NoFreeStub
            $m = New-GatesManifestFixture -Titles @('alpha')
            try {
                $r = Invoke-Check -VerifyScriptPath $f -GatesManifestPath $m -ExpectedFreeTitleHash $script:WidgetFreeTitleHash
                $r.ExitCode | Should -Be 0
            }
            finally { Remove-Fixture $f; Remove-Fixture $m }
        }

        It "reddens PATTERN-EXEMPTION IDENTITY when the one matching title is a different gate with the same suffix" {
            # Exactly one title matches the '-free (harness canon)' shape ('widget-free ...'), so
            # the count-only check would stay green - this is the silent-substitution scenario
            # ADR-007's own note documents: a swap for a DIFFERENT '-free'-shaped gate
            # holds the shape count at one and would pass if identity were never checked. Here the
            # default -ExpectedFreeTitleHash (the fixture stub's own digest) does not match
            # 'widget-free (harness canon)', so the identity check must catch it.
            $f = New-RunnerFixture -Steps @('alpha', 'widget-free (harness canon)') -NoFreeStub
            $m = New-GatesManifestFixture -Titles @('alpha')
            try {
                $r = Invoke-Check -VerifyScriptPath $f -GatesManifestPath $m
                $r.ExitCode | Should -Be 1
                $r.Output | Should -Match 'PATTERN-EXEMPTION IDENTITY'
            }
            finally { Remove-Fixture $f; Remove-Fixture $m }
        }

        It "passes PATTERN-EXEMPTION IDENTITY on a deliberate rename once -ExpectedFreeTitleHash is updated to match" {
            # Same swap as above, but this time -ExpectedFreeTitleHash is updated to the new
            # title's own digest - exactly what a deliberate rename of the platform-name gate is
            # supposed to do (this file's own header, "THE IDENTITY CHECK"). The mismatch finding
            # must disappear once the expected hash is the new title's, not stay red forever.
            $f = New-RunnerFixture -Steps @('alpha', 'widget-free (harness canon)') -NoFreeStub
            $m = New-GatesManifestFixture -Titles @('alpha')
            try {
                $r = Invoke-Check -VerifyScriptPath $f -GatesManifestPath $m -ExpectedFreeTitleHash $script:WidgetFreeTitleHash
                $r.ExitCode | Should -Be 0
                $r.Output | Should -Not -Match 'PATTERN-EXEMPTION IDENTITY'
            }
            finally { Remove-Fixture $f; Remove-Fixture $m }
        }
    }

    Context "a run that cannot determine the answer is a failure, not a pass" {

        It "exits 2 when the manifest carries no readable gates[] array at all" {
            $f = New-RunnerFixture -Steps @('alpha')
            $m = New-GatesManifestFixture -OmitGatesArray
            try {
                $r = Invoke-Check -VerifyScriptPath $f -GatesManifestPath $m
                $r.ExitCode | Should -Be 2
                $r.Output | Should -Match 'no readable'
            }
            finally { Remove-Fixture $f; Remove-Fixture $m }
        }

        It "exits 2 on an empty scan - a runner with a manifest but no steps at all" {
            $f = New-RunnerFixture -Steps @() -NoFreeStub
            $m = New-GatesManifestFixture -Titles @('alpha')
            try {
                $r = Invoke-Check -VerifyScriptPath $f -GatesManifestPath $m
                $r.ExitCode | Should -Be 2
                $r.Output | Should -Match 'EMPTY SCAN'
            }
            finally { Remove-Fixture $f; Remove-Fixture $m }
        }

        It "exits 2 when the runner file is missing" {
            $m = New-GatesManifestFixture -Titles @('alpha')
            try {
                $r = Invoke-Check -VerifyScriptPath (Join-Path ([System.IO.Path]::GetTempPath()) "no-such-runner-$([guid]::NewGuid().ToString('N')).ps1") -GatesManifestPath $m
                $r.ExitCode | Should -Be 2
                $r.Output | Should -Match 'verify script not found'
            }
            finally { Remove-Fixture $m }
        }

        It "exits 2 when the manifest file is missing" {
            $f = New-RunnerFixture -Steps @('alpha')
            try {
                $r = Invoke-Check -VerifyScriptPath $f -GatesManifestPath (Join-Path ([System.IO.Path]::GetTempPath()) "no-such-manifest-$([guid]::NewGuid().ToString('N')).json")
                $r.ExitCode | Should -Be 2
                $r.Output | Should -Match 'no readable'
            }
            finally { Remove-Fixture $f }
        }
    }

    Context "against this repository (AC-3 negative proof)" {

        It "is green on scripts/verify.ps1 and scripts/gates.json as they stand" {
            # No -ExpectedFreeTitleHash override: falls back to the script's own real-title
            # default, which must match the real repo's platform-name gate title.
            $r = Invoke-Check -VerifyScriptPath $script:RealVerify -GatesManifestPath $script:RealGatesManifest -ExpectedFreeTitleHash $null
            $r.ExitCode | Should -Be 0
        }

        It "reddens when the real manifest is shrunk to the original verify-stage set" {
            # The real verify.ps1 (untouched), paired with a manifest that only declares the
            # eleven verify-stage titles the map had before this gate - reconstructed, not read
            # from the live manifest, so this is a real negative proof rather than a tautology.
            $m = New-GatesManifestFixture -Titles $script:PreIssue17Titles
            try {
                $r = Invoke-Check -VerifyScriptPath $script:RealVerify -GatesManifestPath $m -ExpectedFreeTitleHash $null
                $r.ExitCode | Should -Be 1
                $r.Output | Should -Match 'no verify-stage manifest entry'
                $r.Output | Should -Match 'required-reading \(harness canon\)'
                $r.Output | Should -Match 'links \(harness canon\)'
                $r.Output | Should -Match 'execute bit check for scripts/tests/helpers'
            }
            finally { Remove-Fixture $m }
        }
    }
}
