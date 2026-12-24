# Regression tests for both directions of the Codex hooks.json <-> gates.json parity check.

. "$PSScriptRoot\_harness.ps1"

$script:RepoRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$script:CheckScript = Join-Path $script:RepoRoot 'scripts\codex-hook-gates-check.ps1'
$script:FixtureRoot = Join-Path $script:LockRoot 'codex-hook-gates-check-scratch'

function New-Fixture([string]$name) {
    $root = Join-Path $script:FixtureRoot $name
    New-Item -ItemType Directory -Force -Path $root | Out-Null
    return $root
}

function Write-JsonFixture([string]$path, $value) {
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $path) | Out-Null
    $json = $value | ConvertTo-Json -Depth 12
    [System.IO.File]::WriteAllText($path, $json, [System.Text.UTF8Encoding]::new($false))
}

function New-Gate([string]$path, [string]$hookEvent, [string]$matcher) {
    return [pscustomobject]@{
        id    = [System.IO.Path]::GetFileNameWithoutExtension($path)
        path  = $path
        tiers = @('hook')
        hooks = @([pscustomobject]@{
            hookEvent = $hookEvent
            matcher   = $matcher
            codex     = [pscustomobject]@{ hookEvent = $hookEvent; matcher = $matcher }
        })
    }
}

function New-CodexHookGroup([string]$matcher, [string]$path) {
    return [pscustomobject]@{
        matcher = $matcher
        hooks   = @([pscustomobject]@{
            type    = 'command'
            command = "pwsh -NoProfile -Command `"& (Join-Path (git rev-parse --show-toplevel) '$path')`""
        })
    }
}

function New-CodexInlineHookGroup([string]$matcher, [string]$command) {
    return [pscustomobject]@{
        matcher = $matcher
        hooks   = @([pscustomobject]@{ type = 'command'; command = $command })
    }
}

function Invoke-CheckUnder([string]$manifestPath, [string]$hooksPath) {
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $script:CheckScript,
        '-ManifestPath', $manifestPath, '-HooksPath', $hooksPath)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $script:Pwsh7Path
    $psi.Arguments = ($argList | ForEach-Object {
            if ($_ -match '[\s"]') { '"' + ($_ -replace '"', '\"') + '"' } else { $_ }
        }) -join ' '
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $proc = [System.Diagnostics.Process]::Start($psi)
    $stdout = $proc.StandardOutput.ReadToEnd()
    $stderr = $proc.StandardError.ReadToEnd()
    $proc.WaitForExit()
    return [pscustomobject]@{ ExitCode = $proc.ExitCode; Output = ($stdout + $stderr) }
}

function Write-Fixture([string]$root, $gates, $config) {
    $manifestPath = Join-Path $root 'gates.json'
    $hooksPath = Join-Path $root 'hooks.json'
    Write-JsonFixture $manifestPath ([pscustomobject]@{ gates = @($gates) })
    Write-JsonFixture $hooksPath $config
    return [pscustomobject]@{ ManifestPath = $manifestPath; HooksPath = $hooksPath }
}

$script:Pwsh7 = Get-Command pwsh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $script:Pwsh7) { throw 'pwsh (PowerShell 7) not found on PATH - codex-hook-gates-check.ps1 requires it.' }
$script:Pwsh7Path = $script:Pwsh7.Source

Write-Case 'the production Codex hooks.json agrees with every declared gate adapter'
$production = Invoke-CheckUnder (Join-Path $script:RepoRoot 'scripts\gates.json') (Join-Path $script:RepoRoot '.codex\hooks.json')
Test-Case 'exit 0' ($production.ExitCode -eq 0) $production.Output

Write-Case 'an extra live Codex script hook is red until the matching manifest entry is restored'
$extraRoot = New-Fixture 'extra-live-hook'
$gateA = New-Gate 'scripts/hooks/gate-a.ps1' 'PreToolUse' '^Bash$'
$gateB = New-Gate 'scripts/hooks/gate-b.ps1' 'PreToolUse' '^PowerShell$'
$extraHooks = [pscustomobject]@{ hooks = [pscustomobject]@{ PreToolUse = @(
            (New-CodexHookGroup '^Bash$' 'scripts/hooks/gate-a.ps1'),
            (New-CodexHookGroup '^PowerShell$' 'scripts/hooks/gate-b.ps1')
        ) } }
$extraFixture = Write-Fixture $extraRoot @($gateA) $extraHooks
$extraRed = Invoke-CheckUnder $extraFixture.ManifestPath $extraFixture.HooksPath
Test-Case 'exit 1 while gate-b is absent from the manifest' ($extraRed.ExitCode -eq 1) $extraRed.Output
Test-Case 'names the extra hook, event, and matcher' ($extraRed.Output -match 'scripts/hooks/gate-b\.ps1: wired .*hooks\.PreToolUse with matcher ''\^PowerShell\$''') $extraRed.Output
Write-JsonFixture $extraFixture.ManifestPath ([pscustomobject]@{ gates = @($gateA, $gateB) })
$extraGreen = Invoke-CheckUnder $extraFixture.ManifestPath $extraFixture.HooksPath
Test-Case 'exit 0 after the matching manifest entry is restored' ($extraGreen.ExitCode -eq 0) $extraGreen.Output

Write-Case 'an extra inline Codex hook command is red until the unregistered command is removed'
$inlineRoot = New-Fixture 'extra-inline-hook'
$inlineConfig = [pscustomobject]@{ hooks = [pscustomobject]@{ PreToolUse = @(
            (New-CodexHookGroup '^Bash$' 'scripts/hooks/gate-a.ps1'),
            (New-CodexInlineHookGroup '^UnknownTool$' 'pwsh -NoProfile -Command exit 0')
        ) } }
$inlineFixture = Write-Fixture $inlineRoot @($gateA) $inlineConfig
$inlineRed = Invoke-CheckUnder $inlineFixture.ManifestPath $inlineFixture.HooksPath
Test-Case 'exit 1 while an inline command is absent from the manifest' ($inlineRed.ExitCode -eq 1) $inlineRed.Output
Test-Case 'names the unregistered command, event, and matcher' ($inlineRed.Output -match "unregistered Codex hook command under hooks\.PreToolUse with matcher '\^UnknownTool\$'.*pwsh -NoProfile -Command exit 0") $inlineRed.Output
$inlineConfig.hooks.PreToolUse = @((New-CodexHookGroup '^Bash$' 'scripts/hooks/gate-a.ps1'))
Write-JsonFixture $inlineFixture.HooksPath $inlineConfig
$inlineGreen = Invoke-CheckUnder $inlineFixture.ManifestPath $inlineFixture.HooksPath
Test-Case 'exit 0 after the unregistered command is removed' ($inlineGreen.ExitCode -eq 0) $inlineGreen.Output

Write-Case 'a declared Codex adapter with no live hook is red until its hooks.json record is restored'
$deletedRoot = New-Fixture 'deleted-live-hook'
$deletedFixture = Write-Fixture $deletedRoot @($gateA) ([pscustomobject]@{ hooks = [pscustomobject]@{} })
$deletedRed = Invoke-CheckUnder $deletedFixture.ManifestPath $deletedFixture.HooksPath
Test-Case 'exit 1 while the declared adapter is missing from hooks.json' ($deletedRed.ExitCode -eq 1) $deletedRed.Output
Test-Case 'names the missing adapter script' ($deletedRed.Output -match 'scripts/hooks/gate-a\.ps1: Codex adapter not wired') $deletedRed.Output
Write-JsonFixture $deletedFixture.HooksPath ([pscustomobject]@{ hooks = [pscustomobject]@{
            PreToolUse = @((New-CodexHookGroup '^Bash$' 'scripts/hooks/gate-a.ps1'))
        } })
$deletedGreen = Invoke-CheckUnder $deletedFixture.ManifestPath $deletedFixture.HooksPath
Test-Case 'exit 0 after the live hooks.json record is restored' ($deletedGreen.ExitCode -eq 0) $deletedGreen.Output

Complete-Tests
