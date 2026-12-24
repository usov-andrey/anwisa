#Requires -Version 7
# Gate: the exact, enumerated agent-operational file set contains no foreign project name.
# This is a path list, not a recursive scan: adding a file to an operational reading surface
# requires adding that exact path here. The gate script itself is the sole
# exemption because it contains the list and patterns it enforces; none of the scanned files is
# exempt. A deleted `.agents/skills` example is not listed because the file is gone.

param(
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot)
)

$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'lib/gate-scan.ps1')

$script:OperationalProjectNamePaths = @(
    'AGENTS.md',
    'CLAUDE.md',
    'GOALS.md',
    'docs/roles/reviewer.md',
    'docs/roles/pm.md',
    'docs/roles/worker.md',
    'docs/roles/owner-questions.md',
    '.claude/skills/dev-process/SKILL.md',
    '.claude/skills/dev-process/session-logs.md'
)

$script:LegacyGamePlatformName = 'rob' + 'lox'

# These match a project name or citation (\bRFG\b also matches the first game's #N citation
# prefix) or the legacy agent identity variable. The remediation and model-stamp keys are
# protocol field names, not project names, and are intentionally unaffected.
$script:ForeignProjectNamePatterns = @(
    '(?i)\brfg_agent(?:_model)?\b',
    '(?i)\bRFG\b',
    ('(?i)\b' + [regex]::Escape($script:LegacyGamePlatformName) + '(?:-[a-z-]+)?\b')
)

function Invoke-OperationalProjectNameCheckMain {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$RepoRoot)

    try {
        $root = [System.IO.Path]::GetFullPath($RepoRoot)
        $findings = [System.Collections.Generic.List[string]]::new()
        $scanned = 0

        foreach ($relativePath in $script:OperationalProjectNamePaths) {
            $fullPath = Join-Path $root ($relativePath -replace '/', [System.IO.Path]::DirectorySeparatorChar)
            if (-not (Test-Path -LiteralPath $fullPath -PathType Leaf)) {
                $findings.Add("${relativePath}: required operational file is missing")
                continue
            }

            $scanned++
            $content = Get-Content -LiteralPath $fullPath -Raw -Encoding UTF8
            $lineNumber = 0
            foreach ($line in ($content -split "`r?`n")) {
                $lineNumber++
                foreach ($pattern in $script:ForeignProjectNamePatterns) {
                    foreach ($match in [regex]::Matches($line, $pattern)) {
                        $findings.Add("${relativePath}:${lineNumber}: forbidden project name '$($match.Value)'")
                    }
                }
            }
        }

        Write-GateScanCount -Gate 'operational-project-name-check' -What 'enumerated operational file(s)' -Scanned $scanned
        if ($scanned -ne $script:OperationalProjectNamePaths.Count) {
            Write-Host 'OPERATIONAL PROJECT-NAME CHECK FAILED:' -ForegroundColor Red
            $findings | ForEach-Object { Write-Host "  - $_" -ForegroundColor Red }
            return 2
        }

        $nameFindings = @($findings | Where-Object { $_ -match 'forbidden project name' })
        if ($nameFindings.Count -gt 0) {
            Write-Host 'OPERATIONAL PROJECT-NAME CHECK FAILED:' -ForegroundColor Red
            $nameFindings | ForEach-Object { Write-Host "  - $_" -ForegroundColor Red }
            Write-Host 'Remove the foreign-project wording or cite an Anwisa issue; do not add an exception.' -ForegroundColor Red
            return 1
        }

        Write-Host "operational-project-name-check: $scanned enumerated operational files contain no foreign project name" -ForegroundColor Green
        return 0
    }
    catch {
        Write-Host "operational-project-name-check.ps1 failed: $($_.Exception.Message)" -ForegroundColor Red
        return 2
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    exit (Invoke-OperationalProjectNameCheckMain -RepoRoot $RepoRoot)
}
