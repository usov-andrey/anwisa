# Pester tests for culture-independent date formatting: on a machine whose current
# culture uses another calendar (macOS region Thailand: th-TH, Buddhist year 2569) a date written
# with a custom pattern must still be Gregorian. AC: a pattern with `yyyy` and no InvariantCulture
# in scripts/ is a failure.
param([string]$OnlyCase = "")
if ($PSVersionTable.PSVersion.Major -lt 7) {
    $pwsh7 = Get-Command pwsh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $pwsh7) { Write-Host "::error::pwsh (PowerShell 7) was not found on PATH." -ForegroundColor Red; exit 1 }
    $relaunchArgs = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $PSCommandPath)
    if ($OnlyCase) { $relaunchArgs += @("-OnlyCase", $OnlyCase) }
    $proc = Start-Process -FilePath $pwsh7.Source -ArgumentList $relaunchArgs -NoNewWindow -PassThru -Wait
    exit $proc.ExitCode
}

if (-not $env:ANWISA_PESTER_SELFRUN) {
    . (Join-Path $PSScriptRoot "helpers\invoke-pester-selfrun.ps1")
    Invoke-PesterSelfRunOrExit -ScriptPath $PSCommandPath -OnlyCase $OnlyCase
}

Describe "culture-independent dates" {
    BeforeAll {
        $script:HarnessRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
    }

    Context "lint" {
        It "no yyyy pattern in scripts/ formats or parses a date with the current culture" {
            $scriptsRoot = Join-Path $script:HarnessRoot 'scripts'
            $testsRoot = Join-Path $scriptsRoot 'tests'
            $bad = foreach ($f in Get-ChildItem -LiteralPath $scriptsRoot -Recurse -File -Include *.ps1, *.psm1) {
                if ($f.FullName.StartsWith($testsRoot, [StringComparison]::OrdinalIgnoreCase)) { continue }
                $n = 0
                foreach ($line in Get-Content -LiteralPath $f.FullName) {
                    $n++
                    if ($line -match "ToString\(\s*(`"[^`"]*yyyy[^`"]*`"|'[^']*yyyy[^']*')\s*\)" -or
                        $line -match "ParseExact\([^,]+,\s*['`"][^'`"]*yyyy[^'`"]*['`"]\s*,\s*\`$null\s*\)") {
                        "{0}:{1}: {2}" -f $f.FullName.Substring($script:HarnessRoot.Length + 1), $n, $line.Trim()
                    }
                }
            }
            @($bad) | Should -BeNullOrEmpty -Because "pass [cultureinfo]::InvariantCulture:`n$($bad -join "`n")"
        }
    }
}
