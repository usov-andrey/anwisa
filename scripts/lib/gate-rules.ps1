# Registry of gate scripts and their rules. A rule declares itself
# in a gate script with a marker line `# rule: <id>` (ps1) or `-- rule: <id>` (Lua); every rule has a
# violator fixture tests/gates/<id>/ in the consuming repository:
#   expect.txt - regex that must be found in the gate's report (rule and path)
#   tree/      - minimal violating tree, laid over the gate's green base
#   remove.txt - optional: base paths (one per line) the violator deletes
# The green base of every gate lives in tests/gates/_base/<Base>/.
#
# The consumer's adapter is the registry file scripts/gate-rules.json (or -Registry):
#   { "gates": [ { "path": "scripts/architecture-check.ps1", "base": "architecture" }, ... ] }

# Reads the registry; returns @( @{ Path; Base } ) (empty when the file is absent).
function Read-GateRuleRegistry([string]$RegistryPath) {
    if (-not (Test-Path -LiteralPath $RegistryPath -PathType Leaf)) { return , @() }
    $json = Get-Content -LiteralPath $RegistryPath -Raw -Encoding UTF8 | ConvertFrom-Json
    $list = [System.Collections.Generic.List[object]]::new()
    foreach ($g in @($json.gates)) {
        if (-not $g.path -or -not $g.base) { throw "gate-rules registry ${RegistryPath}: every gate needs path and base" }
        $list.Add(@{ Path = [string]$g.path; Base = [string]$g.base })
    }
    return , $list.ToArray()
}

# Rules found in the gate scripts themselves: @{ Id; Script; Base }.
function Get-GateRule([string]$Root, [object[]]$Gates) {
    $rules = [System.Collections.Generic.List[object]]::new()
    foreach ($g in $Gates) {
        $file = Join-Path $Root $g.Path
        if (-not (Test-Path -LiteralPath $file)) { continue }
        foreach ($line in Get-Content -LiteralPath $file -Encoding UTF8) {
            $m = [regex]::Match($line, '^\s*(?:#|--)\s*rule:\s*([a-z0-9][a-z0-9-]*)\s*$')
            if ($m.Success) { $rules.Add([pscustomobject]@{ Id = $m.Groups[1].Value; Script = $g.Path; Base = $g.Base }) }
        }
    }
    return , $rules.ToArray()
}

# Copies a directory with all its content into $Dest (creates it).
function Copy-GateTree([string]$From, [string]$Dest) {
    [void][System.IO.Directory]::CreateDirectory($Dest)
    if (-not (Test-Path -LiteralPath $From)) { return }
    $fromFull = [System.IO.Path]::GetFullPath($From)
    foreach ($dir in [System.IO.Directory]::EnumerateDirectories($fromFull, '*', 'AllDirectories')) {
        [void][System.IO.Directory]::CreateDirectory((Join-Path $Dest ([System.IO.Path]::GetRelativePath($fromFull, $dir))))
    }
    foreach ($file in [System.IO.Directory]::EnumerateFiles($fromFull, '*', 'AllDirectories')) {
        [System.IO.File]::Copy($file, (Join-Path $Dest ([System.IO.Path]::GetRelativePath($fromFull, $file))), $true)
    }
}
