# Pester regression for scripts/offboard.ps1 (ADR-007 AC-3 - the reverse operation
# of onboard.ps1).
#
# Built in the framework from the start (gate-canon.md Rule 1 item 2): `Mock Invoke-Gh` stands
# in for `gh`, every scenario runs in-process, no fake-gh PATH shim and no child process per
# case, no network call anywhere in this file. Same shape as scripts/tests/onboard.tests.ps1.

# scripts/offboard.ps1 declares `#Requires -Version 7` - same self-relaunch guard as
# scripts/tests/onboard.tests.ps1, for the identical reason (a bare dot-source under Windows
# PowerShell 5.1 fails outright, and 5.1 also refuses to run a test file with its own
# `#Requires -Version 7` at all).
if ($PSVersionTable.PSVersion.Major -lt 7) {
    $pwsh7 = Get-Command pwsh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $pwsh7) {
        Write-Host "::error::pwsh (PowerShell 7) was not found on PATH - scripts/offboard.ps1 requires it (#Requires -Version 7, gate-canon.md Rule 1) and this test file cannot prove anything about it without pwsh 7 to run it under (skill dev-process 1.4)." -ForegroundColor Red
        exit 1
    }
    $proc = Start-Process -FilePath $pwsh7.Source -ArgumentList @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $PSCommandPath) -NoNewWindow -PassThru -Wait
    exit $proc.ExitCode
}

if (-not $env:ANWISA_PESTER_SELFRUN) {
    . (Join-Path $PSScriptRoot "helpers\invoke-pester-selfrun.ps1")
    Invoke-PesterSelfRunOrExit -ScriptPath $PSCommandPath
}

Describe "offboard.ps1 (ADR-007 AC-3)" {

    BeforeAll {
        $script:CheckScript = Join-Path (Split-Path -Parent $PSScriptRoot) "offboard.ps1"

        # Dot-sourced, not invoked - the bottom-of-file guard keeps the top-level call from
        # running against real state on dot-source. -TargetRepo is required at runtime but is
        # never bound on a dot-source (no top-level call happens).
        . $script:CheckScript

        # Defined here, not at the script's own top level: Pester v5 discovery evaluates a
        # container's top-level statements once, in a scope that does not carry into the later
        # Run phase that actually executes BeforeEach/It bodies - a `function` statement placed
        # outside every Describe/BeforeAll is invisible by the time an It in this file tries to
        # call it (measured directly while writing this file: moving these two helpers out of
        # BeforeAll and back to file scope reproduces "New-TempTarget is not recognized" in every
        # Context below). BeforeAll's own scope is a parent of every Context/It nested under this
        # Describe, so functions defined here stay visible everywhere below.
        function script:New-TempTarget {
            $dir = Join-Path ([System.IO.Path]::GetTempPath()) ("offboard-target-" + [guid]::NewGuid())
            New-Item -ItemType Directory -Force -Path (Join-Path $dir ".anwisa") | Out-Null
            New-Item -ItemType Directory -Force -Path (Join-Path $dir ".github/workflows") | Out-Null
            return $dir
        }

        function script:Write-OnboardedManifest {
            param([string]$Dir, [string[]]$PrGates = @("linked-issue", "pr-overlap"), [string[]]$TreeGates = @(), [string]$SecretName = "ANWISA_READ_PAT")
            $manifest = [ordered]@{
                schemaVersion = 1
                targetRepo    = "acme/widgets"
                anwisaRepo    = "usov-andrey/anwisa"
                pin           = "cafef00d"
                maxPinAgeDays = 14
                projectId     = "acme-widgets"
                gateSets      = [ordered]@{ prGates = @($PrGates); treeGates = @($TreeGates) }
                secretName    = $SecretName
            }
            ($manifest | ConvertTo-Json -Depth 8) | Set-Content -LiteralPath (Join-Path $Dir ".anwisa/factory.json")
            Set-Content -LiteralPath (Join-Path $Dir ".github/workflows/anwisa-gates.yml") -Value "name: anwisa-gates`n"
            Set-Content -LiteralPath (Join-Path $Dir ".github/workflows/anwisa-pin-bump.yml") -Value "name: anwisa-pin-bump`n"
        }
    }

    Context "Get-OffboardManifest / Get-ManifestRequiredContexts (AC-3 item 1)" {
        BeforeEach { $script:Target = New-TempTarget }
        AfterEach { Remove-Item -LiteralPath $script:Target -Recurse -Force -ErrorAction SilentlyContinue }

        It "reports not-found when no manifest exists at the target" {
            $r = Get-OffboardManifest -TargetPath $script:Target
            $r.Found | Should -Be $false
        }
        It "reads the manifest's own gate sets, not any hardcoded default" {
            Write-OnboardedManifest -Dir $script:Target -PrGates @("pr-overlap") -TreeGates @("mojibake")
            $r = Get-OffboardManifest -TargetPath $script:Target
            $r.Found | Should -Be $true
            $contexts = Get-ManifestRequiredContexts -Manifest $r.Manifest
            $contexts | Should -Contain "environment-contract"
            $contexts | Should -Contain "pr-overlap"
            $contexts | Should -Contain "mojibake"
            $contexts | Should -Not -Contain "linked-issue"
        }
        It "always includes environment-contract even when gateSets is empty" {
            Write-OnboardedManifest -Dir $script:Target -PrGates @() -TreeGates @()
            $r = Get-OffboardManifest -TargetPath $script:Target
            $contexts = Get-ManifestRequiredContexts -Manifest $r.Manifest
            $contexts | Should -Be @("environment-contract")
        }
    }

    Context "Remove-BranchProtectionContexts (AC-3 item 2)" {
        It "removes only the manifest-named contexts, leaving the consumer's own unrelated ones untouched" {
            Mock Invoke-Gh {
                param($GhArgs)
                if ($GhArgs -contains "api" -and $GhArgs[1] -like "repos/*/protection" -and $GhArgs.Count -eq 2) {
                    $body = @{ required_status_checks = @{ strict = $true; contexts = @("environment-contract", "linked-issue", "pr-overlap", "consumer-own-verify") } } | ConvertTo-Json -Depth 5
                    return [pscustomobject]@{ ExitCode = 0; Output = $body; StdErr = "" }
                }
                return [pscustomobject]@{ ExitCode = 0; Output = ""; StdErr = "" }
            }
            $r = Remove-BranchProtectionContexts -TargetRepo "acme/widgets" -ContextsToRemove @("environment-contract", "linked-issue", "pr-overlap") -Branch "main"
            $r.Ok | Should -Be $true
            $r.Contexts | Should -Contain "consumer-own-verify"
            $r.Contexts | Should -Not -Contain "linked-issue"
            $r.Contexts | Should -Not -Contain "environment-contract"
        }
        It "PATCHes with only the remaining contexts, dropping exactly the removed ones" {
            $script:PatchedBody = $null
            Mock Invoke-Gh {
                param($GhArgs)
                if ($GhArgs -contains "api" -and $GhArgs.Count -eq 2 -and $GhArgs[1] -like "*/protection") {
                    $body = @{ required_status_checks = @{ strict = $true; contexts = @("environment-contract", "linked-issue", "consumer-own-verify") } } | ConvertTo-Json -Depth 5
                    return [pscustomobject]@{ ExitCode = 0; Output = $body; StdErr = "" }
                }
                if ($GhArgs -contains "--method" -and $GhArgs -contains "PATCH") {
                    $inputIdx = [array]::IndexOf($GhArgs, "--input")
                    $script:PatchedBody = Get-Content -LiteralPath $GhArgs[$inputIdx + 1] -Raw | ConvertFrom-Json
                    return [pscustomobject]@{ ExitCode = 0; Output = ""; StdErr = "" }
                }
                return [pscustomobject]@{ ExitCode = 0; Output = ""; StdErr = "" }
            }
            $r = Remove-BranchProtectionContexts -TargetRepo "acme/widgets" -ContextsToRemove @("environment-contract", "linked-issue") -Branch "main"
            $r.Ok | Should -Be $true
            $script:PatchedBody.contexts | Should -Be @("consumer-own-verify")
        }
        It "is a no-op (still Ok) when none of the manifest's contexts are present - idempotent re-run" {
            Mock Invoke-Gh {
                param($GhArgs)
                if ($GhArgs -contains "api" -and $GhArgs.Count -eq 2) {
                    $body = @{ required_status_checks = @{ strict = $true; contexts = @("consumer-own-verify") } } | ConvertTo-Json -Depth 5
                    return [pscustomobject]@{ ExitCode = 0; Output = $body; StdErr = "" }
                }
                return [pscustomobject]@{ ExitCode = 0; Output = ""; StdErr = "" }
            }
            $r = Remove-BranchProtectionContexts -TargetRepo "acme/widgets" -ContextsToRemove @("environment-contract", "linked-issue") -Branch "main"
            $r.Ok | Should -Be $true
            $r.Removed.Count | Should -Be 0
        }
        It "reports failure, not a throw, when the protection read fails" {
            Mock Invoke-Gh { return [pscustomobject]@{ ExitCode = 1; Output = ""; StdErr = "404 Not Found" } }
            $r = Remove-BranchProtectionContexts -TargetRepo "acme/widgets" -ContextsToRemove @("environment-contract") -Branch "main"
            $r.Ok | Should -Be $false
            $r.Message | Should -Match "could not read branch protection"
        }
    }

    Context "Test-OffboardReverseVerification (AC-3 item 5)" {
        It "passes when none of the checked contexts remain required" {
            Mock Invoke-Gh {
                $body = @{ required_status_checks = @{ strict = $true; contexts = @("consumer-own-verify") } } | ConvertTo-Json -Depth 5
                return [pscustomobject]@{ ExitCode = 0; Output = $body; StdErr = "" }
            }
            $r = Test-OffboardReverseVerification -TargetRepo "acme/widgets" -ContextsToCheck @("environment-contract", "linked-issue") -Branch "main"
            $r.Pass | Should -Be $true
        }
        It "fails and names what is still required when a removed context is still live" {
            Mock Invoke-Gh {
                $body = @{ required_status_checks = @{ strict = $true; contexts = @("linked-issue", "consumer-own-verify") } } | ConvertTo-Json -Depth 5
                return [pscustomobject]@{ ExitCode = 0; Output = $body; StdErr = "" }
            }
            $r = Test-OffboardReverseVerification -TargetRepo "acme/widgets" -ContextsToCheck @("environment-contract", "linked-issue") -Branch "main"
            $r.Pass | Should -Be $false
            ($r.Findings -join "`n") | Should -Match "linked-issue"
        }
        It "fails (not throws) when the protection read itself fails" {
            Mock Invoke-Gh { return [pscustomobject]@{ ExitCode = 1; Output = ""; StdErr = "boom" } }
            $r = Test-OffboardReverseVerification -TargetRepo "acme/widgets" -ContextsToCheck @("environment-contract") -Branch "main"
            $r.Pass | Should -Be $false
        }
    }

    Context "Remove-OffboardGeneratedFiles (AC-3 item 3)" {
        BeforeEach { $script:Target = New-TempTarget }
        AfterEach { Remove-Item -LiteralPath $script:Target -Recurse -Force -ErrorAction SilentlyContinue }

        It "deletes the manifest and both generated workflows, and only those" {
            Write-OnboardedManifest -Dir $script:Target
            Set-Content -LiteralPath (Join-Path $script:Target ".github/workflows/unrelated.yml") -Value "name: keep-me`n"
            $r = Remove-OffboardGeneratedFiles -TargetPath $script:Target
            $r.Deleted.Count | Should -Be 3
            Test-Path -LiteralPath (Join-Path $script:Target ".anwisa/factory.json") | Should -Be $false
            Test-Path -LiteralPath (Join-Path $script:Target ".github/workflows/anwisa-gates.yml") | Should -Be $false
            Test-Path -LiteralPath (Join-Path $script:Target ".github/workflows/anwisa-pin-bump.yml") | Should -Be $false
            Test-Path -LiteralPath (Join-Path $script:Target ".github/workflows/unrelated.yml") | Should -Be $true
        }
        It "reports already-absent files instead of throwing on a partial or already-offboarded target" {
            $r = Remove-OffboardGeneratedFiles -TargetPath $script:Target
            $r.Deleted.Count | Should -Be 0
            $r.AlreadyAbsent.Count | Should -Be 3
        }
        It "never touches or deletes any file outside the three known generated paths" {
            New-Item -ItemType Directory -Force -Path (Join-Path $script:Target ".anwisa") | Out-Null
            Set-Content -LiteralPath (Join-Path $script:Target ".anwisa/some-other-file.json") -Value "{}"
            Write-OnboardedManifest -Dir $script:Target
            Remove-OffboardGeneratedFiles -TargetPath $script:Target | Out-Null
            Test-Path -LiteralPath (Join-Path $script:Target ".anwisa/some-other-file.json") | Should -Be $true
        }
    }

    Context "Remove-ConsumerSecret (AC-3 item 4 - delete the secret, never claim the token is revoked)" {
        It "deletes the secret when present and names the delete-vs-revoke distinction in its own message" {
            Mock Invoke-Gh {
                param($GhArgs)
                if ($GhArgs[0] -eq "api" -and $GhArgs[1] -like "*/secrets") {
                    $body = @{ secrets = @(@{ name = "ANWISA_READ_PAT" }) } | ConvertTo-Json -Depth 5
                    return [pscustomobject]@{ ExitCode = 0; Output = $body; StdErr = "" }
                }
                if ($GhArgs[0] -eq "secret" -and $GhArgs[1] -eq "delete") {
                    return [pscustomobject]@{ ExitCode = 0; Output = ""; StdErr = "" }
                }
                return [pscustomobject]@{ ExitCode = 0; Output = ""; StdErr = "" }
            }
            $r = Remove-ConsumerSecret -TargetRepo "acme/widgets" -SecretName "ANWISA_READ_PAT"
            $r.Ok | Should -Be $true
            $r.Message | Should -Match "does NOT revoke"
            $r.Message | Should -Match "stays valid"
        }
        It "is a no-op (still Ok) when the secret is already absent" {
            Mock Invoke-Gh {
                param($GhArgs)
                if ($GhArgs[0] -eq "api" -and $GhArgs[1] -like "*/secrets") {
                    $body = @{ secrets = @() } | ConvertTo-Json -Depth 5
                    return [pscustomobject]@{ ExitCode = 0; Output = $body; StdErr = "" }
                }
                return [pscustomobject]@{ ExitCode = 0; Output = ""; StdErr = "" }
            }
            $r = Remove-ConsumerSecret -TargetRepo "acme/widgets" -SecretName "ANWISA_READ_PAT"
            $r.Ok | Should -Be $true
            $r.Message | Should -Match "already absent"
        }
        It "reports failure, not a throw, when the delete call itself fails" {
            Mock Invoke-Gh {
                param($GhArgs)
                if ($GhArgs[0] -eq "api" -and $GhArgs[1] -like "*/secrets") {
                    $body = @{ secrets = @(@{ name = "ANWISA_READ_PAT" }) } | ConvertTo-Json -Depth 5
                    return [pscustomobject]@{ ExitCode = 0; Output = $body; StdErr = "" }
                }
                if ($GhArgs[0] -eq "secret" -and $GhArgs[1] -eq "delete") {
                    return [pscustomobject]@{ ExitCode = 1; Output = ""; StdErr = "permission denied" }
                }
                return [pscustomobject]@{ ExitCode = 0; Output = ""; StdErr = "" }
            }
            $r = Remove-ConsumerSecret -TargetRepo "acme/widgets" -SecretName "ANWISA_READ_PAT"
            $r.Ok | Should -Be $false
        }
    }

    Context "Invoke-OffboardMain (end-to-end orchestration)" {
        BeforeEach { $script:Target = New-TempTarget }
        AfterEach { Remove-Item -LiteralPath $script:Target -Recurse -Force -ErrorAction SilentlyContinue }

        It "refuses when -TargetRepo equals -AnwisaRepo" {
            { Invoke-OffboardMain -TargetRepo "usov-andrey/anwisa" -TargetPath $script:Target -AnwisaRepo "usov-andrey/anwisa" -Branch "main" -GhPath "gh" } | Should -Throw "*cannot equal*"
        }
        It "returns 2 and does not touch anything when no manifest exists" {
            Mock Invoke-Gh { throw "Invoke-Gh must not be called when there is no manifest to invert" }
            $code = Invoke-OffboardMain -TargetRepo "acme/widgets" -TargetPath $script:Target -AnwisaRepo "usov-andrey/anwisa" -Branch "main" -GhPath "gh"
            $code | Should -Be 2
        }
        It "returns 0 when branch protection converges, the secret is deleted, files are removed, and reverse-verification passes" {
            Write-OnboardedManifest -Dir $script:Target
            # Stateful: the PATCH actually narrows what the next protection GET returns, the same
            # way GitHub's own endpoint would - a mock that always answers with the pre-PATCH list
            # would make reverse-verification (the second GET, after the PATCH) fail even though
            # a real PATCH succeeded, which is not what this scenario is testing.
            $script:ProtectionContexts = @("environment-contract", "linked-issue", "pr-overlap", "consumer-own-verify")
            Mock Invoke-Gh {
                param($GhArgs)
                if ($GhArgs -contains "api" -and $GhArgs.Count -eq 2 -and $GhArgs[1] -like "*/protection") {
                    $body = @{ required_status_checks = @{ strict = $true; contexts = @($script:ProtectionContexts) } } | ConvertTo-Json -Depth 5
                    return [pscustomobject]@{ ExitCode = 0; Output = $body; StdErr = "" }
                }
                if ($GhArgs -contains "--method" -and $GhArgs -contains "PATCH") {
                    $inputIdx = [array]::IndexOf($GhArgs, "--input")
                    $patched = Get-Content -LiteralPath $GhArgs[$inputIdx + 1] -Raw | ConvertFrom-Json
                    $script:ProtectionContexts = @($patched.contexts)
                    return [pscustomobject]@{ ExitCode = 0; Output = ""; StdErr = "" }
                }
                if ($GhArgs[0] -eq "api" -and $GhArgs[1] -like "*/secrets") {
                    $body = @{ secrets = @(@{ name = "ANWISA_READ_PAT" }) } | ConvertTo-Json -Depth 5
                    return [pscustomobject]@{ ExitCode = 0; Output = $body; StdErr = "" }
                }
                if ($GhArgs[0] -eq "secret" -and $GhArgs[1] -eq "delete") {
                    return [pscustomobject]@{ ExitCode = 0; Output = ""; StdErr = "" }
                }
                return [pscustomobject]@{ ExitCode = 0; Output = ""; StdErr = "" }
            }
            $code = Invoke-OffboardMain -TargetRepo "acme/widgets" -TargetPath $script:Target -AnwisaRepo "usov-andrey/anwisa" -Branch "main" -GhPath "gh"
            $code | Should -Be 0
            Test-Path -LiteralPath (Join-Path $script:Target ".anwisa/factory.json") | Should -Be $false
        }
        It "returns 1 when reverse-verification still finds a removed context required" {
            Write-OnboardedManifest -Dir $script:Target
            Mock Invoke-Gh {
                param($GhArgs)
                if ($GhArgs -contains "api" -and $GhArgs.Count -eq 2 -and $GhArgs[1] -like "*/protection") {
                    # The PATCH "succeeds" but the re-read below still shows the old context - a
                    # real-world case a naive "PATCH returned 0, assume done" implementation would
                    # miss; reverse-verification exists precisely to catch it.
                    $body = @{ required_status_checks = @{ strict = $true; contexts = @("environment-contract", "linked-issue", "pr-overlap") } } | ConvertTo-Json -Depth 5
                    return [pscustomobject]@{ ExitCode = 0; Output = $body; StdErr = "" }
                }
                if ($GhArgs -contains "--method" -and $GhArgs -contains "PATCH") {
                    return [pscustomobject]@{ ExitCode = 0; Output = ""; StdErr = "" }
                }
                if ($GhArgs[0] -eq "api" -and $GhArgs[1] -like "*/secrets") {
                    $body = @{ secrets = @() } | ConvertTo-Json -Depth 5
                    return [pscustomobject]@{ ExitCode = 0; Output = $body; StdErr = "" }
                }
                return [pscustomobject]@{ ExitCode = 0; Output = ""; StdErr = "" }
            }
            $code = Invoke-OffboardMain -TargetRepo "acme/widgets" -TargetPath $script:Target -AnwisaRepo "usov-andrey/anwisa" -Branch "main" -GhPath "gh"
            $code | Should -Be 1
        }
        It "-VerifyOnly writes nothing and returns 0 on an already-clean target" {
            Write-OnboardedManifest -Dir $script:Target
            $script:GhCallCount = 0
            Mock Invoke-Gh {
                param($GhArgs)
                $script:GhCallCount++
                $body = @{ required_status_checks = @{ strict = $true; contexts = @("consumer-own-verify") } } | ConvertTo-Json -Depth 5
                return [pscustomobject]@{ ExitCode = 0; Output = $body; StdErr = "" }
            }
            $code = Invoke-OffboardMain -TargetRepo "acme/widgets" -TargetPath $script:Target -AnwisaRepo "usov-andrey/anwisa" -Branch "main" -GhPath "gh" -VerifyOnly
            $code | Should -Be 0
            $script:GhCallCount | Should -Be 1
            # -VerifyOnly must not delete the manifest it just read from - it only reads.
            Test-Path -LiteralPath (Join-Path $script:Target ".anwisa/factory.json") | Should -Be $true
        }
    }
}
