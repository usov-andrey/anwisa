# A real (if narrowly scoped) YAML validity check - not a regex-on-raw-text approximation.
#
# Moved up from the first game repository (ADR-012). An unquoted plain scalar
# containing ": " (e.g. `run: echo "ci: main"`) is forbidden by the YAML spec because it reads
# as a nested mapping key; GitHub refused such a workflow file (0 jobs), and plain string
# matches on the raw text cannot see that.
#
# This file implements exactly that rule line by line, plus just enough surrounding structure
# (quote state, flow-collection depth, block-scalar mode) to tell a plain scalar from a
# quoted/flow/block one. It does not build a document tree and does not validate indentation
# nesting, anchors, tags or multi-line quoted scalars.
#
# Dot-sourced: . "$PSScriptRoot\lib\yaml-lite.ps1"

# Splits raw text into (Indent, Content, LineNumber) records: blank/comment-only lines dropped,
# trailing whitespace trimmed, and a trailing unquoted `# comment` stripped (quote state is
# tracked so a `#` inside a quoted scalar is left alone).
function Get-YamlLiteLines([string]$Text) {
    $rawLines = $Text -split "`r?`n"
    $result = New-Object System.Collections.Generic.List[object]
    for ($i = 0; $i -lt $rawLines.Count; $i++) {
        $line = $rawLines[$i]
        $inSingle = $false
        $inDouble = $false
        $cutAt = -1
        for ($c = 0; $c -lt $line.Length; $c++) {
            $ch = $line[$c]
            if ($ch -eq "'" -and -not $inDouble) { $inSingle = -not $inSingle; continue }
            if ($ch -eq '"' -and -not $inSingle) {
                if ($inDouble -and $c -gt 0 -and $line[$c - 1] -eq '\') { continue }
                $inDouble = -not $inDouble
                continue
            }
            if ($ch -eq '#' -and -not $inSingle -and -not $inDouble) {
                if ($c -eq 0 -or $line[$c - 1] -eq ' ' -or $line[$c - 1] -eq "`t") { $cutAt = $c; break }
            }
        }
        if ($cutAt -ge 0) { $line = $line.Substring(0, $cutAt) }
        $trimmedEnd = $line.TrimEnd()
        if ($trimmedEnd.Trim().Length -eq 0) { continue }
        $indent = 0
        while ($indent -lt $trimmedEnd.Length -and $trimmedEnd[$indent] -eq ' ') { $indent++ }
        $result.Add([pscustomobject]@{ Indent = $indent; Content = $trimmedEnd.Substring($indent); LineNumber = $i + 1 })
    }
    return $result
}

# Finds the colon separating a "key" from its "value": the first colon that is NOT inside a
# quoted scalar, NOT inside a flow collection ([...]/{...}), and is followed by a space or ends
# the line. Returns -1 if none exists (the whole text is then a bare scalar).
function Find-YamlKeyValueSplit([string]$Body) {
    $inSingle = $false
    $inDouble = $false
    $flowDepth = 0
    for ($c = 0; $c -lt $Body.Length; $c++) {
        $ch = $Body[$c]
        if ($ch -eq "'" -and -not $inDouble) { $inSingle = -not $inSingle; continue }
        if ($ch -eq '"' -and -not $inSingle) {
            if ($inDouble -and $c -gt 0 -and $Body[$c - 1] -eq '\') { continue }
            $inDouble = -not $inDouble
            continue
        }
        if ($inSingle -or $inDouble) { continue }
        if ($ch -eq '[' -or $ch -eq '{') { $flowDepth++; continue }
        if ($ch -eq ']' -or $ch -eq '}') { if ($flowDepth -gt 0) { $flowDepth-- }; continue }
        if ($ch -eq ':' -and $flowDepth -eq 0) {
            $isLast = ($c -eq $Body.Length - 1)
            $nextIsSpace = (-not $isLast) -and ($Body[$c + 1] -eq ' ')
            if ($isLast -or $nextIsSpace) { return $c }
        }
    }
    return -1
}

# A plain (unquoted, non-flow, non-block) scalar must not contain ": " and must not end with
# ':'. Throws with source/line/content context on violation.
function Assert-YamlPlainScalarSafe([string]$Value, [string]$SourceName, [int]$LineNumber) {
    if ($Value -match ': ' -or $Value.EndsWith(':')) {
        throw "invalid YAML in ${SourceName}:${LineNumber}: unquoted plain scalar contains a bare colon (': ' or a trailing ':') - this reads as a nested mapping key to a real YAML parser, not literal text: '$Value'. Quote the whole value (e.g. run: 'the whole command') or use a block scalar (|)."
    }
}

# Walks every line, classifies each key: value (or "- value") pair's scalar style, enforces
# Assert-YamlPlainScalarSafe on plain scalars, and returns every (Key, ValueRaw, Value, Style,
# LineNumber) record. A throw IS the "invalid YAML" result; callers also pull a specific value
# out (e.g. the exact `run:` command) without a document tree.
function ConvertFrom-YamlLiteScalars([string]$Text, [string]$SourceName = '<yaml>') {
    $lines = Get-YamlLiteLines $Text
    $records = New-Object System.Collections.Generic.List[object]
    $blockScalarKeyIndent = $null

    foreach ($line in $lines) {
        if ($null -ne $blockScalarKeyIndent) {
            if ($line.Indent -gt $blockScalarKeyIndent) { continue }
            $blockScalarKeyIndent = $null
        }

        $content = $line.Content
        if ($content.StartsWith('- ')) { $content = $content.Substring(2) }
        elseif ($content -eq '-') { $content = '' }
        if ($content.Length -eq 0) { continue }

        $splitAt = Find-YamlKeyValueSplit $content
        if ($splitAt -lt 0) {
            $key = $null
            $valueRaw = $content
        }
        else {
            $key = $content.Substring(0, $splitAt)
            $valueRaw = if ($splitAt + 1 -le $content.Length - 1) { $content.Substring($splitAt + 1).TrimStart() } else { '' }
        }
        if ($valueRaw.Length -eq 0) { continue }

        if ($valueRaw.StartsWith("'")) {
            $style = 'single'
            $value = $valueRaw.Trim("'").Replace("''", "'")
        }
        elseif ($valueRaw.StartsWith('"')) {
            $style = 'double'
            $value = $valueRaw.Trim('"').Replace('\"', '"')
        }
        elseif ($valueRaw.StartsWith('|') -or $valueRaw.StartsWith('>')) {
            $style = 'block'
            $value = $valueRaw
            $blockScalarKeyIndent = $line.Indent
        }
        elseif ($valueRaw.StartsWith('[') -or $valueRaw.StartsWith('{')) {
            $style = 'flow'
            $value = $valueRaw
        }
        else {
            $style = 'plain'
            $value = $valueRaw
            Assert-YamlPlainScalarSafe -Value $value -SourceName $SourceName -LineNumber $line.LineNumber
        }

        $records.Add([pscustomobject]@{
            Key        = $key
            ValueRaw   = $valueRaw
            Value      = $value
            Style      = $style
            LineNumber = $line.LineNumber
        })
    }
    return $records
}
