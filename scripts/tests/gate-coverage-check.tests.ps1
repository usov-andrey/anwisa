# Tests for scripts/gate-coverage-check.ps1 and scripts/lib/gate-rules.ps1.
# Moved from the golden self-check: a covered tree is green; a removed
# violator, a rule without a violator, an empty violator and a violator without a rule are red.
# The fixture tree is built here, so the test does not depend on any consumer's gate scripts.

. "$PSScriptRoot\_harness.ps1"

$script:Gate = Join-Path $script:RepoRoot "scripts\gate-coverage-check.ps1"
$script:Scratch = Join-Path ([IO.Path]::GetTempPath()) ("gate-coverage-{0}" -f [guid]::NewGuid().ToString('N'))
$script:Counter = 0

function Write-Fixture([string]$Root, [string]$Rel, [string]$Content) {
    $full = Join-Path $Root $Rel
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $full) | Out-Null
    Set-Content -LiteralPath $full -Value $Content -Encoding UTF8
}

# A consumer with two gate scripts (one ps1, one Lua), three rules, a violator for each.
function New-Covered {
    $script:Counter++
    $root = Join-Path $script:Scratch "c$($script:Counter)"
    Write-Fixture $root 'scripts/gate-rules.json' '{ "gates": [ { "path": "scripts/a-check.ps1", "base": "a" }, { "path": "scripts/b.lua", "base": "b" } ] }'
    Write-Fixture $root 'scripts/a-check.ps1' "# rule: rule-one`n# rule: rule-two`n"
    Write-Fixture $root 'scripts/b.lua' "-- rule: rule-three`n"
    foreach ($id in 'rule-one', 'rule-two') {
        Write-Fixture $root "tests/gates/$id/expect.txt" $id
        Write-Fixture $root "tests/gates/$id/tree/x.txt" 'bad'
    }
    Write-Fixture $root 'tests/gates/rule-three/expect.txt' 'rule-three'
    Write-Fixture $root 'tests/gates/rule-three/remove.txt' 'base/file.txt'
    Write-Fixture $root 'tests/gates/_base/a/ok.txt' 'ok'
    return $root
}

function Invoke-Coverage([string]$Root) {
    $out = & pwsh -NoProfile -File $script:Gate -Root $Root 2>&1 | Out-String
    return [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = $out }
}

try {
    Write-Case "green"
    $r = Invoke-Coverage (New-Covered)
    Test-Case "covered tree exits 0" ($r.ExitCode -eq 0) $r.Output
    Test-Case "covered tree counts 3 rules" ($r.Output -match '3 rule') $r.Output
    $r = Invoke-Coverage $script:RepoRoot
    Test-Case "anwisa's own tree (no registry) exits 0" ($r.ExitCode -eq 0) $r.Output

    Write-Case "removed violator"
    $root = New-Covered
    Remove-Item -LiteralPath (Join-Path $root 'tests/gates/rule-one') -Recurse -Force
    $r = Invoke-Coverage $root
    Test-Case "no violator exits 1" ($r.ExitCode -eq 1) $r.Output
    Test-Case "no violator names the rule" ($r.Output -match 'rule-one') $r.Output

    Write-Case "violator without tree"
    $root = New-Covered
    Remove-Item -LiteralPath (Join-Path $root 'tests/gates/rule-two/tree') -Recurse -Force
    $r = Invoke-Coverage $root
    Test-Case "empty violator exits 1" ($r.ExitCode -eq 1) $r.Output
    Test-Case "empty violator names the rule" ($r.Output -match 'rule-two') $r.Output

    Write-Case "violator without expect.txt"
    $root = New-Covered
    Remove-Item -LiteralPath (Join-Path $root 'tests/gates/rule-one/expect.txt') -Force
    $r = Invoke-Coverage $root
    Test-Case "no expect.txt exits 1" ($r.ExitCode -eq 1 -and $r.Output -match 'expect\.txt') $r.Output

    Write-Case "new rule without violator"
    $root = New-Covered
    Add-Content -LiteralPath (Join-Path $root 'scripts/a-check.ps1') -Value "`n# rule: brand-new-rule`n" -Encoding UTF8
    $r = Invoke-Coverage $root
    Test-Case "new rule exits 1" ($r.ExitCode -eq 1) $r.Output
    Test-Case "new rule is named" ($r.Output -match 'brand-new-rule') $r.Output

    Write-Case "rule declared twice"
    $root = New-Covered
    Add-Content -LiteralPath (Join-Path $root 'scripts/b.lua') -Value "-- rule: rule-one`n" -Encoding UTF8
    $r = Invoke-Coverage $root
    Test-Case "duplicate rule exits 1" ($r.ExitCode -eq 1 -and $r.Output -match 'declared twice') $r.Output

    Write-Case "violator without rule"
    $root = New-Covered
    Copy-Item -LiteralPath (Join-Path $root 'tests/gates/rule-one') -Destination (Join-Path $root 'tests/gates/orphan-rule') -Recurse
    $r = Invoke-Coverage $root
    Test-Case "orphan exits 1" ($r.ExitCode -eq 1) $r.Output
    Test-Case "orphan folder is named" ($r.Output -match 'orphan-rule') $r.Output

    Write-Case "Copy-GateTree"
    . (Join-Path $script:RepoRoot 'scripts/lib/gate-rules.ps1')
    $dest = Join-Path $script:Scratch 'copy'
    Copy-GateTree (Join-Path (New-Covered) 'tests/gates') $dest
    Test-Case "Copy-GateTree copies nested files" (Test-Path -LiteralPath (Join-Path $dest 'rule-one/tree/x.txt')) ''
}
finally {
    Remove-Item -LiteralPath $script:Scratch -Recurse -Force -ErrorAction SilentlyContinue
}

Complete-Tests
