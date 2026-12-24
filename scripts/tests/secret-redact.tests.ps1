# Pester regression for scripts/lib/secret-redact.ps1.
if ($PSVersionTable.PSVersion.Major -lt 7) {
    $pwsh7 = Get-Command pwsh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $pwsh7) { Write-Host "::error::pwsh (PowerShell 7) was not found on PATH." -ForegroundColor Red; exit 1 }
    $proc = Start-Process -FilePath $pwsh7.Source -ArgumentList @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $PSCommandPath) -NoNewWindow -PassThru -Wait
    exit $proc.ExitCode
}

if (-not $env:ANWISA_PESTER_SELFRUN) {
    . (Join-Path $PSScriptRoot "helpers\invoke-pester-selfrun.ps1")
    Invoke-PesterSelfRunOrExit -ScriptPath $PSCommandPath
}

Describe "secret-redact" {
    BeforeAll {
        . (Join-Path (Split-Path -Parent $PSScriptRoot) 'lib\secret-redact.ps1')
        $fake = 'sk-ant-oat01-AAAA' + 'BBBB' + 'CCCC'
    }

    It "redacts a multi-line Bearer token up to the closing quote" {
        $text = "API Error: Header 'Authorization' has invalid value: 'Bearer $($fake.Substring(0,12))`r`n$($fake.Substring(12))`nTAIL-LINE'`nnext line"
        $out = Protect-SecretText -Text $text
        $out | Should -Not -Match 'sk-ant'
        $out | Should -Not -Match 'TAIL-LINE'
        $out | Should -Not -Match 'Bearer sk-'
        $out | Should -Match "next line"
        $out | Should -Match "Header 'Authorization'"
    }

    It "redacts a Bearer value without quotes and bare sk-ant / gh tokens" {
        (Protect-SecretText -Text "Authorization: Bearer abc.def-123") | Should -Not -Match 'abc'
        (Protect-SecretText -Text "x $fake y") | Should -Be 'x *** y'
        (Protect-SecretText -Text "t ghp_abcDEF123 u gho_x1 v ghs_y2 w ghu_z3 x ghr_q4") | Should -Be 't *** u *** v *** w *** x ***'
    }

    It "keeps a stream-json line parseable (escaped quotes, escaped newlines)" {
        $quoted = '{"type":"result","result":"Use \"Bearer abc\" header then done","session_id":"s2"}'
        $out = Protect-SecretText -Text $quoted
        $out | Should -Not -Match 'abc'
        { $out | ConvertFrom-Json -ErrorAction Stop } | Should -Not -Throw
        ($out | ConvertFrom-Json).session_id | Should -Be 's2'

        $multi = '{"type":"result","result":"bad: ''Bearer sk-ant-oat01-AAAA\nBBBB\nCCCC'' end","session_id":"s3"}'
        $out2 = Protect-SecretText -Text $multi
        $out2 | Should -Not -Match 'AAAA|BBBB|CCCC'
        ($out2 | ConvertFrom-Json).session_id | Should -Be 's3'
        ($out2 | ConvertFrom-Json).result | Should -Match "end"
    }

    It "leaves clean text and empty input unchanged" {
        Protect-SecretText -Text 'plain {"type":"result"}' | Should -Be 'plain {"type":"result"}'
        Protect-SecretText -Text '' | Should -Be ''
        Protect-SecretText -Text $null | Should -BeNullOrEmpty
    }

    It "redacts files in place, keeps them, and is idempotent" {
        $dir = Join-Path ([System.IO.Path]::GetTempPath()) ("redact-" + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path (Join-Path $dir 'sub') | Out-Null
        try {
            $a = Join-Path $dir 'a.log'; $b = Join-Path $dir 'sub\b.err'; $c = Join-Path $dir 'c.log'
            Set-Content -LiteralPath $a -Value "invalid value: 'Bearer $($fake.Substring(0,10))`n$($fake.Substring(10))'"
            Set-Content -LiteralPath $b -Value "token $fake"
            Set-Content -LiteralPath $c -Value 'clean'
            $hit = @(Protect-SecretDirectory -Directory @($dir, (Join-Path $dir 'missing')))
            $hit.Count | Should -Be 2
            foreach ($f in @($a, $b, $c)) { Test-Path -LiteralPath $f | Should -BeTrue }
            (Get-ChildItem -LiteralPath $dir -File -Recurse | Get-Content -Raw) -join '' | Should -Not -Match 'sk-ant|Bearer sk-'
            @(Protect-SecretDirectory -Directory @($dir)).Count | Should -Be 0
        }
        finally { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue }
    }
}
