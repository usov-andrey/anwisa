#Requires -Version 7
# Gate: hook-gates-check.ps1
#
# Turns gate-canon.md Rule 1 item 5 ("Claude Code hooks (PreToolUse) for agent prohibitions
# currently held only as SKILL.md prose") into a checkable statement instead of leaving the
# claim "the hook is wired" as prose that only a human re-reading .claude/settings.json could
# confirm (AC-3). Same shape as scripts/pwsh7-requires-check.ps1: a manifest lists what
# is supposed to be true, this script proves it against the real files, and a check that only
# reads its own manifest without also cross-checking the live settings.json would pass even
# after the two silently drifted apart - so this script reads BOTH scripts/gates.json's "hook"
# entries (ADR-007 Decision item 8 - folds in what used to be the separate
# scripts/hook-gates.json, deleted) AND .claude/settings.json, and fails if either one is
# missing what the other claims.
#
# Three things checked per manifest entry, all fail loudly (skill dev-process 1.4 -
# missing/silent is a failure, not a skip):
#   1. The gate script file exists at the claimed path.
#   2. It declares '#Requires -Version 7' as its literal first line (gate-canon.md Rule 1
#      item 1 - a hook script is a gate script like any other).
#   3. .claude/settings.json actually has a hooks.<hookEvent> entry whose matcher equals the
#      manifest's matcher, with a command referencing the manifest's script path - i.e. the
#      wiring itself is checked, not just that the script exists on disk.
#
# Cross-platform by construction: only reads JSON and a file's first line, same as
# pwsh7-requires-check.ps1 - no OS-specific path or process handling needed.

param(
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot),
    # Unified gate manifest. Same override reason as -RepoRoot: scripts/tests/
    # hook-gates-check.tests.ps1 points this at a throwaway fixture instead of the real
    # scripts/gates.json.
    [string]$ManifestPath = (Join-Path $PSScriptRoot "gates.json"),
    [string]$SettingsPath = (Join-Path (Join-Path $RepoRoot ".claude") "settings.json")
)

$ErrorActionPreference = "Stop"

$script:RequiredFirstLine = '#Requires -Version 7'

# Loose containment check between a settings.json hook `command` string and a manifest
# `script` relative path: settings.json commands reference the script via
# `${CLAUDE_PROJECT_DIR}/scripts/hooks/foo.ps1` (forward slashes, a variable prefix, possibly
# quoted) - comparing raw equality would break on the first cosmetic difference. Normalizing
# backslashes to forward slashes and checking substring containment is enough to prove the
# SAME script is referenced, without being a full command-line parser.
function Test-CommandReferencesScript([string]$command, [string]$relScriptPath) {
    if ([string]::IsNullOrWhiteSpace($command)) { return $false }
    $normCommand = $command -replace '\\', '/'
    $normScript = $relScriptPath -replace '\\', '/'
    return $normCommand.Contains($normScript)
}

. (Join-Path $PSScriptRoot 'lib/hook-command-paths.ps1')

try {
    if (-not (Test-Path -LiteralPath $ManifestPath)) {
        throw "manifest not found: $ManifestPath"
    }
    if (-not (Test-Path -LiteralPath $SettingsPath)) {
        throw "settings not found: $SettingsPath"
    }

    $manifestRaw = Get-Content -LiteralPath $ManifestPath -Raw -Encoding UTF8
    $manifestDoc = $manifestRaw | ConvertFrom-Json
    $gates = @($manifestDoc.gates | ForEach-Object { $_ })
    # Flatten every "hook" gate's hooks[] array into the flat { script, hookEvent, matcher }
    # shape this script always worked with - one manifest entry can register two hook events
    # against the same script (scripts/hooks/stop-guard.ps1's Stop + SubagentStop), same as the
    # retired scripts/hook-gates.json carried them as two separate array entries.
    $manifest = [System.Collections.Generic.List[object]]::new()
    foreach ($gate in ($gates | Where-Object { $_.tiers -contains 'hook' })) {
        foreach ($h in @($gate.hooks | ForEach-Object { $_ })) {
            $manifest.Add([pscustomobject]@{
                    script    = $gate.path
                    hookEvent = $h.hookEvent
                    matcher   = $h.matcher
                })
        }
    }

    if ($manifest.Count -eq 0) {
        throw "$ManifestPath declares no gate with tier 'hook' - nothing to check, and a check that silently checks nothing is a failure, not a pass (skill dev-process 1.4)."
    }

    $settingsRaw = Get-Content -LiteralPath $SettingsPath -Raw -Encoding UTF8
    $settings = $settingsRaw | ConvertFrom-Json

    $failures = @()

    foreach ($entry in $manifest) {
        $relScript = $entry.script
        $hookEvent = $entry.hookEvent
        $matcher = $entry.matcher

        $fullScriptPath = Join-Path $RepoRoot $relScript
        if (-not (Test-Path -LiteralPath $fullScriptPath)) {
            $failures += "${relScript}: gate script not found at $fullScriptPath"
            continue
        }

        $firstLine = Get-Content -LiteralPath $fullScriptPath -TotalCount 1 -Encoding UTF8
        $shownFirstLine = if ($null -eq $firstLine) { '<empty file>' } else { $firstLine }
        if ($shownFirstLine -ne $script:RequiredFirstLine) {
            $failures += "${relScript}: first line is '$shownFirstLine', expected '$script:RequiredFirstLine' (gate-canon.md Rule 1)"
        }

        $preToolUseEntries = @()
        if ($settings.hooks -and $settings.hooks.PSObject.Properties[$hookEvent]) {
            $preToolUseEntries = @($settings.hooks.$hookEvent | ForEach-Object { $_ })
        }

        $wired = $false
        foreach ($group in $preToolUseEntries) {
            if ($group.matcher -ne $matcher) { continue }
            $groupHooks = @($group.hooks | ForEach-Object { $_ })
            foreach ($h in $groupHooks) {
                if (Test-CommandReferencesScript $h.command $relScript) {
                    $wired = $true
                    break
                }
            }
            if ($wired) { break }
        }

        if (-not $wired) {
            $failures += "${relScript}: not wired in $SettingsPath under hooks.$hookEvent with matcher '$matcher' - manifest and live settings have drifted apart"
        }
    }

    # Check the reverse direction too: an active hook command must be represented by the
    # manifest with the same event and matcher, or the gate wiring is invisible to the gate.
    foreach ($eventProperty in @($settings.hooks.PSObject.Properties)) {
        $hookEvent = $eventProperty.Name
        foreach ($group in @($eventProperty.Value | ForEach-Object { $_ })) {
            $matcher = $group.matcher
            foreach ($hook in @($group.hooks | ForEach-Object { $_ })) {
                foreach ($scriptPath in (Get-HookScriptPaths ([string]$hook.command))) {
                    $declared = @($manifest | Where-Object {
                        $_.script -ceq $scriptPath -and
                        $_.hookEvent -ceq $hookEvent -and
                        $_.matcher -ceq $matcher
                    }).Count -gt 0
                    if (-not $declared) {
                        $failures += "${scriptPath}: wired in $SettingsPath under hooks.$hookEvent with matcher '$matcher' but no matching scripts/gates.json hook entry exists"
                    }
                }
            }
        }
    }

    if ($failures.Count -gt 0) {
        Write-Host ""
        Write-Host "HOOK-GATES CHECK FAILED (gate-canon.md Rule 1 item 5):" -ForegroundColor Red
        $failures | ForEach-Object { Write-Host "  - $_" -ForegroundColor Red }
        exit 1
    }

    Write-Host "hook-gates-check: $($manifest.Count) hook gate(s) declared, migrated, and wired in settings.json" -ForegroundColor Green
    exit 0
}
catch {
    Write-Host ""
    Write-Host "hook-gates-check.ps1 failed: $($_.Exception.Message)" -ForegroundColor Red
    exit 2
}
