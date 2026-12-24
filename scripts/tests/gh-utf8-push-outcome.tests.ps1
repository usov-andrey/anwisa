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

# A fix turn read the PR body through gh without UTF-8 (Cyrillic gates failed on a correct body).

Describe 'Invoke-Gh decodes UTF-8 under a legacy console codepage' {
    BeforeAll {
        $script:Expected = "## " + (-join ([char[]](0x421, 0x43e, 0x441, 0x435, 0x434, 0x43d, 0x438, 0x435, 0x20, 0x441, 0x43b, 0x443, 0x447, 0x430, 0x438)))
        $script:Probe = Join-Path $PSScriptRoot 'helpers\probe-gh-utf8.ps1'
        $script:Fake = Join-Path $PSScriptRoot 'helpers\fake-gh-utf8.ps1'
        function script:Read-UnderCodepage([int]$Codepage) {
            [System.Text.Encoding]::RegisterProvider([System.Text.CodePagesEncodingProvider]::Instance)
            $out = Join-Path ([IO.Path]::GetTempPath()) ("gh-utf8-" + [guid]::NewGuid().ToString('N') + '.txt')
            try {
                $cmd = "[System.Text.Encoding]::RegisterProvider([System.Text.CodePagesEncodingProvider]::Instance); [Console]::OutputEncoding = [System.Text.Encoding]::GetEncoding($Codepage); & '$script:Probe' -OutFile '$out' -Fake '$script:Fake'"
                $pwsh = (Get-Process -Id $PID).Path
                & $pwsh -NoProfile -Command $cmd | Out-Null
                if (Test-Path -LiteralPath $out) { return [System.IO.File]::ReadAllText($out, (New-Object System.Text.UTF8Encoding($false))) }
                return $null
            }
            finally { Remove-Item -LiteralPath $out -Force -ErrorAction SilentlyContinue }
        }
    }

    It 'returns the Cyrillic body intact under codepage <cp>' -ForEach @(@{ cp = 866 }, @{ cp = 437 }, @{ cp = 1252 }) {
        (Read-UnderCodepage $cp) | Should -Be $script:Expected
    }
}
