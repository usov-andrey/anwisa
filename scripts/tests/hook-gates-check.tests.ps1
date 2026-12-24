# Self-tests for scripts/hook-gates-check.ps1: proves the manifest+settings.json
# cross-check itself catches drift, using disposable fixtures - -RepoRoot/-ManifestPath/
# -SettingsPath are exactly the three override parameters that let this run without touching
# the real repository, same pattern as scripts/tests/pwsh7-requires-check.tests.ps1.

. "$PSScriptRoot\_harness.ps1"

$checkScript = Join-Path $script:RepoRoot "scripts\hook-gates-check.ps1"
$realManifest = Join-Path $script:RepoRoot "scripts\gates.json"
$realSettings = Join-Path (Join-Path $script:RepoRoot ".claude") "settings.json"
$script:FixtureRoot = Join-Path $script:LockRoot "hook-gates-check-scratch"

function New-Fixture([string]$name) {
    $root = Join-Path $script:FixtureRoot $name
    New-Item -ItemType Directory -Force -Path $root | Out-Null
    return $root
}

function Write-FixtureFile([string]$root, [string]$relPath, [string]$content) {
    $full = Join-Path $root $relPath
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $full) | Out-Null
    [System.IO.File]::WriteAllText($full, $content, [System.Text.UTF8Encoding]::new($false))
}

# Takes the old flat hook-gates.json shape ({hookEvent, matcher, script, prohibition, issues})
# this file's own Write-FixtureManifest callers still pass, and wraps it into scripts/gates.json's
# unified schema: one "hook" gate per distinct script, each carrying a hooks[] array.
# Fixture callers below are unchanged by this - only the on-disk shape they produce is new.
function Write-FixtureManifest([string]$manifestPath, $entries) {
    $byScript = @{}
    foreach ($e in @($entries)) {
        if (-not $byScript.ContainsKey($e.script)) { $byScript[$e.script] = [System.Collections.Generic.List[object]]::new() }
        $byScript[$e.script].Add([pscustomobject]@{ hookEvent = $e.hookEvent; matcher = $e.matcher; prohibition = $e.prohibition; issues = $e.issues })
    }
    $gates = [System.Collections.Generic.List[object]]::new()
    foreach ($script in $byScript.Keys) {
        $gates.Add([pscustomobject]@{
                id    = [System.IO.Path]::GetFileNameWithoutExtension($script)
                path  = $script
                tiers = @("hook")
                hooks = @($byScript[$script])
            })
    }
    $doc = [pscustomobject]@{ gates = @($gates) }
    $json = $doc | ConvertTo-Json -Depth 8
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $manifestPath) | Out-Null
    [System.IO.File]::WriteAllText($manifestPath, $json, [System.Text.UTF8Encoding]::new($false))
}

function Write-FixtureSettings([string]$settingsPath, [pscustomobject]$settingsObj) {
    $json = $settingsObj | ConvertTo-Json -Depth 8
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $settingsPath) | Out-Null
    [System.IO.File]::WriteAllText($settingsPath, $json, [System.Text.UTF8Encoding]::new($false))
}

function Resolve-Pwsh7 {
    $cmd = Get-Command pwsh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { return $cmd.Source }
    throw "pwsh (PowerShell 7) not found on PATH - hook-gates-check.ps1 requires it (skill dev-process 1.4)."
}
$script:Pwsh7Path = Resolve-Pwsh7

function Invoke-CheckUnder([string[]]$CheckArgs) {
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $checkScript) + $CheckArgs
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

function New-GoodSettingsObj([string]$matcher, [string]$scriptRelPath) {
    return [pscustomobject]@{
        hooks = [pscustomobject]@{
            PreToolUse = @(
                [pscustomobject]@{
                    matcher = $matcher
                    hooks   = @(
                        [pscustomobject]@{
                            type    = "command"
                            command = "pwsh -NoProfile -File `"`${CLAUDE_PROJECT_DIR}/$scriptRelPath`""
                        }
                    )
                }
            )
        }
    }
}

# --- positive: script exists, marked, and wired -> passes -----------------------------------

Write-Case "a migrated + correctly wired gate passes"
$r1 = New-Fixture "positive"
Write-FixtureFile $r1 "scripts/hooks/gate-a.ps1" "#Requires -Version 7`nWrite-Host 'hi'`n"
Write-FixtureManifest (Join-Path $r1 "gates.json") @(
    [pscustomobject]@{ hookEvent = "PreToolUse"; matcher = "Edit|Write|Bash"; script = "scripts/hooks/gate-a.ps1"; prohibition = "test"; issues = @(1) }
)
Write-FixtureSettings (Join-Path $r1 "settings.json") (New-GoodSettingsObj "Edit|Write|Bash" "scripts/hooks/gate-a.ps1")
$res1 = Invoke-CheckUnder @('-RepoRoot', $r1, '-ManifestPath', (Join-Path $r1 "gates.json"), '-SettingsPath', (Join-Path $r1 "settings.json"))
Test-Case "exit 0" ($res1.ExitCode -eq 0) $res1.Output

# --- negative: missing gate script file ------------------------------------------------------

Write-Case "a manifest entry pointing at a missing script file is caught"
$r2 = New-Fixture "missing-script"
Write-FixtureManifest (Join-Path $r2 "gates.json") @(
    [pscustomobject]@{ hookEvent = "PreToolUse"; matcher = "Edit|Write|Bash"; script = "scripts/hooks/no-such-gate.ps1"; prohibition = "test"; issues = @(1) }
)
Write-FixtureSettings (Join-Path $r2 "settings.json") (New-GoodSettingsObj "Edit|Write|Bash" "scripts/hooks/no-such-gate.ps1")
$res2 = Invoke-CheckUnder @('-RepoRoot', $r2, '-ManifestPath', (Join-Path $r2 "gates.json"), '-SettingsPath', (Join-Path $r2 "settings.json"))
Test-Case "exit 1" ($res2.ExitCode -eq 1) $res2.Output
Test-Case "names the missing file" ($res2.Output -match 'no-such-gate\.ps1') $res2.Output

# --- negative: wrong first line ---------------------------------------------------------------

Write-Case "a gate script missing '#Requires -Version 7' as its first line is caught"
$r3 = New-Fixture "wrong-first-line"
Write-FixtureFile $r3 "scripts/hooks/gate-b.ps1" "Write-Host 'no marker'`n"
Write-FixtureManifest (Join-Path $r3 "gates.json") @(
    [pscustomobject]@{ hookEvent = "PreToolUse"; matcher = "Edit|Write|Bash"; script = "scripts/hooks/gate-b.ps1"; prohibition = "test"; issues = @(1) }
)
Write-FixtureSettings (Join-Path $r3 "settings.json") (New-GoodSettingsObj "Edit|Write|Bash" "scripts/hooks/gate-b.ps1")
$res3 = Invoke-CheckUnder @('-RepoRoot', $r3, '-ManifestPath', (Join-Path $r3 "gates.json"), '-SettingsPath', (Join-Path $r3 "settings.json"))
Test-Case "exit 1" ($res3.ExitCode -eq 1) $res3.Output
Test-Case "names the offending file" ($res3.Output -match 'gate-b\.ps1') $res3.Output

# --- negative: settings.json has no hooks key at all (drift) --------------------------------

Write-Case "a manifest entry with NO hooks key at all in settings.json is caught as not wired"
$r4 = New-Fixture "no-hooks-key"
Write-FixtureFile $r4 "scripts/hooks/gate-c.ps1" "#Requires -Version 7`nWrite-Host 'hi'`n"
Write-FixtureManifest (Join-Path $r4 "gates.json") @(
    [pscustomobject]@{ hookEvent = "PreToolUse"; matcher = "Edit|Write|Bash"; script = "scripts/hooks/gate-c.ps1"; prohibition = "test"; issues = @(1) }
)
Write-FixtureSettings (Join-Path $r4 "settings.json") ([pscustomobject]@{ permissions = [pscustomobject]@{ deny = @() } })
$res4 = Invoke-CheckUnder @('-RepoRoot', $r4, '-ManifestPath', (Join-Path $r4 "gates.json"), '-SettingsPath', (Join-Path $r4 "settings.json"))
Test-Case "exit 1" ($res4.ExitCode -eq 1) $res4.Output
Test-Case "names not-wired" ($res4.Output -match 'not wired') $res4.Output

# --- negative: matcher drifted between manifest and settings.json ---------------------------

Write-Case "a matcher mismatch between manifest and settings.json is caught"
$r5 = New-Fixture "matcher-drift"
Write-FixtureFile $r5 "scripts/hooks/gate-d.ps1" "#Requires -Version 7`nWrite-Host 'hi'`n"
Write-FixtureManifest (Join-Path $r5 "gates.json") @(
    [pscustomobject]@{ hookEvent = "PreToolUse"; matcher = "Edit|Write|Bash"; script = "scripts/hooks/gate-d.ps1"; prohibition = "test"; issues = @(1) }
)
Write-FixtureSettings (Join-Path $r5 "settings.json") (New-GoodSettingsObj "Edit" "scripts/hooks/gate-d.ps1")
$res5 = Invoke-CheckUnder @('-RepoRoot', $r5, '-ManifestPath', (Join-Path $r5 "gates.json"), '-SettingsPath', (Join-Path $r5 "settings.json"))
Test-Case "exit 1" ($res5.ExitCode -eq 1) $res5.Output

# --- reverse drift: settings.json hook without matching manifest entry -----------------------

Write-Case "a hook wired in settings.json without a matching manifest entry is caught"
$r9 = New-Fixture "settings-only-hook"
Write-FixtureFile $r9 "scripts/hooks/gate-a.ps1" "#Requires -Version 7`nWrite-Host 'hi'`n"
Write-FixtureFile $r9 "scripts/hooks/gate-b.ps1" "#Requires -Version 7`nWrite-Host 'hi'`n"
Write-FixtureManifest (Join-Path $r9 "gates.json") @(
    [pscustomobject]@{ hookEvent = "PreToolUse"; matcher = "Edit|Write|Bash"; script = "scripts/hooks/gate-a.ps1"; prohibition = "test"; issues = @(1) }
)
$settingsWithUnlistedHook = New-GoodSettingsObj "Edit|Write|Bash" "scripts/hooks/gate-a.ps1"
$settingsWithUnlistedHook.hooks.PreToolUse += [pscustomobject]@{
    matcher = "Bash"
    hooks   = @([pscustomobject]@{
        type    = "command"
        command = 'pwsh -NoProfile -File "${CLAUDE_PROJECT_DIR}/scripts/hooks/gate-b.ps1"'
    })
}
Write-FixtureSettings (Join-Path $r9 "settings.json") $settingsWithUnlistedHook
$res9 = Invoke-CheckUnder @('-RepoRoot', $r9, '-ManifestPath', (Join-Path $r9 "gates.json"), '-SettingsPath', (Join-Path $r9 "settings.json"))
Test-Case "exit 1" ($res9.ExitCode -eq 1) $res9.Output
Test-Case "names the unlisted hook and its event/matcher" ($res9.Output -match 'scripts/hooks/gate-b\.ps1: wired in .*hooks\.PreToolUse with matcher ''Bash''') $res9.Output

# --- degenerate inputs -------------------------------------------------------------------------

Write-Case "an empty manifest is a failure, not a silent pass"
$r6 = New-Fixture "empty-manifest"
Write-FixtureManifest (Join-Path $r6 "gates.json") @()
Write-FixtureSettings (Join-Path $r6 "settings.json") (New-GoodSettingsObj "Edit|Write|Bash" "scripts/hooks/anything.ps1")
$res6 = Invoke-CheckUnder @('-RepoRoot', $r6, '-ManifestPath', (Join-Path $r6 "gates.json"), '-SettingsPath', (Join-Path $r6 "settings.json"))
Test-Case "exit 2" ($res6.ExitCode -eq 2) $res6.Output

Write-Case "a missing manifest file is a failure, not a silent pass"
$r7 = New-Fixture "no-manifest"
Write-FixtureSettings (Join-Path $r7 "settings.json") (New-GoodSettingsObj "Edit|Write|Bash" "scripts/hooks/anything.ps1")
$res7 = Invoke-CheckUnder @('-RepoRoot', $r7, '-ManifestPath', (Join-Path $r7 "does-not-exist.json"), '-SettingsPath', (Join-Path $r7 "settings.json"))
Test-Case "exit 2" ($res7.ExitCode -eq 2) $res7.Output

Write-Case "a missing settings.json file is a failure, not a silent pass"
$r8 = New-Fixture "no-settings"
Write-FixtureManifest (Join-Path $r8 "gates.json") @(
    [pscustomobject]@{ hookEvent = "PreToolUse"; matcher = "Edit|Write|Bash"; script = "scripts/hooks/anything.ps1"; prohibition = "test"; issues = @(1) }
)
$res8 = Invoke-CheckUnder @('-RepoRoot', $r8, '-ManifestPath', (Join-Path $r8 "gates.json"), '-SettingsPath', (Join-Path $r8 "does-not-exist.json"))
Test-Case "exit 2" ($res8.ExitCode -eq 2) $res8.Output

# --- AC-3's real proof: the production manifest + production settings.json are self-consistent

Write-Case "the production gates.json is correctly wired into the production .claude/settings.json"
$resReal = Invoke-CheckUnder @()
Test-Case "exit 0 - production manifest and settings.json agree" ($resReal.ExitCode -eq 0) $resReal.Output

if (Test-Path -LiteralPath $realManifest) {
    Test-Case "the real manifest is valid, non-empty JSON" (@((Get-Content -LiteralPath $realManifest -Raw | ConvertFrom-Json).gates).Count -ge 1) "scripts/gates.json"
}
if (Test-Path -LiteralPath $realSettings) {
    Test-Case "the real settings.json is valid JSON" ((Get-Content -LiteralPath $realSettings -Raw | ConvertFrom-Json) -ne $null) ".claude/settings.json"
}

Complete-Tests
