# Regression for scripts/lib/yaml-lite.ps1: an unquoted plain
# scalar with a bare ": " must be refused; quoted, flow and block scalars and comments must not
# misfire.

. "$PSScriptRoot\_harness.ps1"

. (Join-Path $script:RepoRoot "scripts\lib\yaml-lite.ps1")

function Get-YamlError([string]$text) {
    try { ConvertFrom-YamlLiteScalars $text 'case.yml' | Out-Null; return $null }
    catch { return $_.Exception.Message }
}

Write-Case "plain scalar with ': ' is refused (the shape a real workflow run line once had)"
$err = Get-YamlError "steps:`n  - run: echo `"ci: main`""
Test-Case "bare colon in a plain run value throws" ($err -like '*unquoted plain scalar contains a bare colon*') "got '$err'"
Test-Case "error names source and line" ($err -like '*case.yml:2*') "got '$err'"
Test-Case "trailing colon in a plain value throws" ($null -ne (Get-YamlError "key: value:")) "no throw"

Write-Case "valid scalar styles pass"
Test-Case "single-quoted value with ': ' passes" ($null -eq (Get-YamlError "run: 'echo ci: main'")) "threw"
Test-Case "double-quoted value with ': ' passes" ($null -eq (Get-YamlError 'run: "echo ci: main"')) "threw"
Test-Case "flow collection passes" ($null -eq (Get-YamlError "branches: [main, 'a: b']")) "threw"
Test-Case "block scalar body with ': ' passes" ($null -eq (Get-YamlError "run: |`n  echo ci: main`n  echo x: y`nname: ok")) "threw"
Test-Case "comment containing ': ' is stripped" ($null -eq (Get-YamlError "name: ok # note: here")) "threw"
Test-Case "URL colon not followed by space passes" ($null -eq (Get-YamlError "uses: https://example.com/a")) "threw"

Write-Case "records expose key, value and style"
$records = @(ConvertFrom-YamlLiteScalars "a: 'x''y'`nb: plain`n- item" 'r.yml')
Test-Case "three records" ($records.Count -eq 3) "got $($records.Count)"
Test-Case "single-quoted value unescaped" ($records[0].Value -eq "x'y" -and $records[0].Style -eq 'single') "got $($records[0] | ConvertTo-Json -Compress)"
Test-Case "plain value and key" ($records[1].Key -eq 'b' -and $records[1].Value -eq 'plain' -and $records[1].Style -eq 'plain') "got $($records[1] | ConvertTo-Json -Compress)"
Test-Case "bare sequence item has no key" ($null -eq $records[2].Key -and $records[2].Value -eq 'item') "got $($records[2] | ConvertTo-Json -Compress)"

Complete-Tests
