#Requires -Version 7
param(
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot),
    [string]$ManifestPath = (Join-Path $PSScriptRoot 'gates.json'),
    [string]$HooksPath = (Join-Path $RepoRoot '.codex/hooks.json')
)

$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'lib/hook-command-paths.ps1')

try {
    $manifest = Get-Content -LiteralPath $ManifestPath -Raw | ConvertFrom-Json
    $config = Get-Content -LiteralPath $HooksPath -Raw | ConvertFrom-Json
    $failures = @()
    $hookEntries = @(
        foreach ($gate in @($manifest.gates | Where-Object { $_.tiers -contains 'hook' })) {
            foreach ($entry in @($gate.hooks)) {
                [pscustomobject]@{ Path = [string]$gate.path; Entry = $entry }
            }
        }
    )

    # Manifest -> live configuration: every declared adapter is present with its event,
    # matcher and script path.
    foreach ($item in $hookEntries) {
        $entry = $item.Entry
        if ($null -eq $entry.codex -and [string]::IsNullOrWhiteSpace([string]$entry.codexUnavailable)) {
            $failures += "$($item.Path): no Codex disposition"
            continue
        }
        if ($null -ne $entry.codex -and -not [string]::IsNullOrWhiteSpace([string]$entry.codexUnavailable)) {
            $failures += "$($item.Path): both Codex adapter and unavailable reason"
            continue
        }
        if ($null -eq $entry.codex) { continue }

        $wired = $false
        foreach ($group in @($config.hooks.$($entry.codex.hookEvent))) {
            if ($group.matcher -cne $entry.codex.matcher) { continue }
            foreach ($hook in @($group.hooks)) {
                if ($hook.type -ne 'command') { continue }
                if ((Get-HookScriptPaths ([string]$hook.command)) -ccontains $item.Path) {
                    $wired = $true
                    break
                }
            }
            if ($wired) { break }
        }
        if (-not $wired) { $failures += "$($item.Path): Codex adapter not wired" }
    }

    # Live configuration -> manifest: an additional active script hook must not hide outside
    # the registry, even when its command, event or matcher differs from a declared adapter.
    foreach ($eventProperty in @($config.hooks.PSObject.Properties)) {
        $hookEvent = $eventProperty.Name
        foreach ($group in @($eventProperty.Value | ForEach-Object { $_ })) {
            $matcher = $group.matcher
            foreach ($hook in @($group.hooks | ForEach-Object { $_ })) {
                if ($hook.type -ne 'command') { continue }
                $scriptPaths = @(Get-HookScriptPaths ([string]$hook.command))
                if ($scriptPaths.Count -eq 0) {
                    $failures += "unregistered Codex hook command under hooks.$hookEvent with matcher '$matcher': '$($hook.command)' has no scripts/hooks/*.ps1 path represented in $ManifestPath"
                    continue
                }
                foreach ($scriptPath in $scriptPaths) {
                    $declared = @($hookEntries | Where-Object {
                        $_.Path -ceq $scriptPath -and
                        $null -ne $_.Entry.codex -and
                        $_.Entry.codex.hookEvent -ceq $hookEvent -and
                        $_.Entry.codex.matcher -ceq $matcher
                    }).Count -gt 0
                    if (-not $declared) {
                        $failures += "${scriptPath}: wired in $HooksPath under hooks.$hookEvent with matcher '$matcher' but no matching Codex entry exists in $ManifestPath"
                    }
                }
            }
        }
    }

    if ($failures.Count -gt 0) {
        throw ($failures -join '; ')
    }
    Write-Host 'codex-hook-gates-check: OK'
    exit 0
}
catch {
    Write-Host "codex-hook-gates-check failed: $($_.Exception.Message)"
    exit 1
}
