# Shared parser for a document's own "Required Reading Order" links.  context-size.ps1
# owns policy (required root section, allowed paths, ceilings); consumers of this helper only
# receive the traversal mechanism, so the parser cannot drift between gates.
function Get-FurtherReadingLinks([string]$filePath) {
    if (-not (Test-Path -LiteralPath $filePath)) {
        throw "Mandatory context file missing: $filePath"
    }
    $text = Get-Content -LiteralPath $filePath -Raw -Encoding UTF8
    $sectionMatch = [regex]::Match(
        $text,
        '(?ms)^##\s*Required Reading Order\s*$(.*?)(?=^---\s*$|^##\s|\z)'
    )
    if (-not $sectionMatch.Success) { return $null }

    $dir = Split-Path -Parent $filePath
    $linkMatches = [regex]::Matches($sectionMatch.Groups[1].Value, '\[[^\]]*\]\(([^)]+)\)')
    $out = @()
    foreach ($m in $linkMatches) {
        $target = $m.Groups[1].Value.Trim()
        if ($target -match '^(https?://|mailto:)') { continue }
        $out += [System.IO.Path]::GetFullPath((Join-Path $dir $target))
    }
    return , $out
}
