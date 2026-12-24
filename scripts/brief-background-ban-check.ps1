# The live Sortie entry point must forbid background work and end the turn
# after publication. The retired brief template is archived at tag anwisa-2.x-final.
# Legacy marker spellings remain accepted for existing caller fixtures.

param(
    [string]$TemplatePath = (Join-Path (Split-Path -Parent $PSScriptRoot) "scripts/anwisa/mac/WORKFLOW.md")
)

$ErrorActionPreference = "Stop"

$script:BackgroundBanPattern = 'run_in_background|do not use sleep, background-tool mode'
$script:SessionEndPattern = 'final report is the end of this session|report is the end of this session|end of this session|End the turn once .*\.sortie/scm\.json.* is written'

function Invoke-BriefBackgroundBanCheckMain {
    [CmdletBinding()]
    param(
        [string]$TemplatePath
    )

    try {
        if (-not (Test-Path -LiteralPath $TemplatePath -PathType Leaf)) {
            throw "template not found: $TemplatePath"
        }

        $content = Get-Content -LiteralPath $TemplatePath -Raw -Encoding UTF8

        $missing = @()
        if ($content -notmatch $script:BackgroundBanPattern) {
            $missing += "no mention of '$script:BackgroundBanPattern' - the background-launch ban is missing from the brief template"
        }
        if ($content -notmatch $script:SessionEndPattern) {
            $missing += "no 'final report ends the session' phrasing - the report-is-termination rule is missing from the brief template"
        }

        if ($missing.Count -gt 0) {
            Write-Host ""
            Write-Host "BRIEF-BACKGROUND-BAN CHECK FAILED:" -ForegroundColor Red
            $missing | ForEach-Object { Write-Host "  - $_" -ForegroundColor Red }
            Write-Host ""
            Write-Host "A session must receive the rule in its actual execution entry point, not only in" -ForegroundColor Red
            Write-Host "reference docs - restore the rule in $TemplatePath." -ForegroundColor Red
            return 1
        }

        Write-Host "brief-background-ban-check: $TemplatePath states the no-background/report-ends-session rule" -ForegroundColor Green
        return 0
    }
    catch {
        Write-Host ""
        Write-Host "brief-background-ban-check.ps1 failed: $($_.Exception.Message)" -ForegroundColor Red
        return 2
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    exit (Invoke-BriefBackgroundBanCheckMain -TemplatePath $TemplatePath)
}
