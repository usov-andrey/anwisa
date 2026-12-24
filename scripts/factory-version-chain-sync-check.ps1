#Requires -Version 7
# Gate: docs/factory.md's "Version chain (short)" section and docs/factory-version-chain.md's
# own copy of that same content must stay identical.
#
# THE PROBLEM. An earlier change split the version-chain ladder into two files:
# docs/factory.md (read whole by docs/roles/pm.md) keeps the original section, and
# docs/factory-version-chain.md (read by docs/roles/dispatcher.md) carries a hand-copied (Historical: tag anwisa-2.x-final.)
# duplicate, so the dispatcher is not billed for the rest of factory.md's compatibility-entry
# prose. Nothing before this gate ever checked the two stayed equal - "keep the two in sync by
# hand" (docs/factory-version-chain.md's own wording, pre-this-issue) and "a review of either
# file checks the other still matches" (docs/process/context-budget-principles.md, pre-this-
# issue) were both prose promises with no enforcement. A stale copy reads clean everywhere
# else: the dispatcher would silently work from an outdated milestone list, discovered only if
# a human happened to open both files side by side.
#
# WHAT IS COMPARED. Not the two files' entire text - docs/factory.md's own compatibility-entry
# framing and docs/factory-version-chain.md's own "dispatcher's copy of..." intro sentence are
# deliberately file-specific and never meant to match. The comparable PAYLOAD is exactly the
# part the split actually duplicated: the fenced ```text ... ``` ladder block, plus the one
# paragraph immediately following it ("Not a mandatory ladder - ..."). In docs/factory.md that
# payload sits right after the "## Version chain (short)" heading; in
# docs/factory-version-chain.md it is the file's own first (and only) fenced block plus the
# paragraph after it. Get-VersionChainPayload below extracts that same shape from either file;
# Invoke-FactoryVersionChainSyncCheckMain compares the two extracted strings verbatim and names
# both sides (file:line) on a mismatch.
#
# WHAT IS DELIBERATELY OUT OF SCOPE. Teaching scripts/context-size.ps1 to understand anchors or
# sections is a separate, previously rejected design - this gate is a single-purpose text comparison, not a
# context-size feature.
#
# Exit codes: 0 - the two payloads match. 1 - they differ (a real finding, both sides named,
# scripts/verify.ps1/pr-gates.yml's light-gates job turn red). 2 - either file is missing, or
# the expected heading/fenced block could not be found at all - the check could not even
# determine an answer (skill dev-process 1.4: a check that cannot determine the answer is a
# failure, not a skip).

[CmdletBinding()]
param(
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot),
    [string]$FactoryPath = 'docs/factory.md',
    [string]$ChainPath = 'docs/factory-version-chain.md'
)

$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'lib/gate-scan.ps1')

$script:VersionChainHeadingPattern = '^##\s+Version chain \(short\)\s*$'

# Extracts the {fenced code block, following paragraph} pair this gate treats as the shared
# "Version chain (short)" payload. -RequireHeading anchors the search to right after the
# "## Version chain (short)" heading (docs/factory.md's own shape); without it, the search
# starts at the top of the file and takes the FIRST fenced block found (docs/factory-version-
# chain.md's own shape - that file has exactly one).
function Get-VersionChainPayload {
    # -Lines is deliberately NOT [Parameter(Mandatory = $true)]: PowerShell's engine refuses ANY
    # empty-string element of a Mandatory [string[]] argument outright ("Cannot bind argument ...
    # because it is an empty string") - not just an empty array, each element too - and a blank
    # line in the source file (which -split "`r?`n" below turns into exactly that: an empty-
    # string array element) triggers this every time. Validated by hand instead.
    [CmdletBinding()]
    param(
        [string[]]$Lines,
        [Parameter(Mandatory = $true)][string]$Label,
        [switch]$RequireHeading
    )

    if ($null -eq $Lines) { throw "${Label}: -Lines must not be `$null." }

    $startIndex = 0
    if ($RequireHeading) {
        $headingIndex = -1
        for ($i = 0; $i -lt $Lines.Count; $i++) {
            if ($Lines[$i] -match $script:VersionChainHeadingPattern) { $headingIndex = $i; break }
        }
        if ($headingIndex -lt 0) {
            throw "${Label}: no '## Version chain (short)' heading found."
        }
        $startIndex = $headingIndex + 1
    }

    $fenceStart = -1
    for ($i = $startIndex; $i -lt $Lines.Count; $i++) {
        if ($Lines[$i] -match '^```') { $fenceStart = $i; break }
    }
    if ($fenceStart -lt 0) {
        throw "${Label}: no fenced code block found after the expected start."
    }

    $fenceEnd = -1
    for ($i = $fenceStart + 1; $i -lt $Lines.Count; $i++) {
        if ($Lines[$i] -match '^```\s*$') { $fenceEnd = $i; break }
    }
    if ($fenceEnd -lt 0) {
        throw "${Label}: fenced code block starting at line $($fenceStart + 1) is never closed."
    }

    $codeBlockLines = $Lines[$fenceStart..$fenceEnd]

    $paraStart = $fenceEnd + 1
    while ($paraStart -lt $Lines.Count -and $Lines[$paraStart].Trim() -eq '') { $paraStart++ }
    if ($paraStart -ge $Lines.Count) {
        throw "${Label}: no paragraph follows the fenced code block starting at line $($fenceStart + 1)."
    }
    $paraEnd = $paraStart
    while ($paraEnd -lt $Lines.Count -and $Lines[$paraEnd].Trim() -ne '') { $paraEnd++ }
    $paragraphLines = $Lines[$paraStart..($paraEnd - 1)]

    [pscustomobject]@{
        CodeBlock     = (($codeBlockLines -join "`n").Trim())
        Paragraph     = (($paragraphLines -join "`n").Trim())
        CodeBlockLine = $fenceStart + 1
        ParagraphLine = $paraStart + 1
    }
}

function Invoke-FactoryVersionChainSyncCheckMain {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$FactoryPath,
        [Parameter(Mandatory = $true)][string]$ChainPath
    )

    try {
        $factoryFull = Join-Path $RepoRoot ($FactoryPath -replace '/', [System.IO.Path]::DirectorySeparatorChar)
        $chainFull = Join-Path $RepoRoot ($ChainPath -replace '/', [System.IO.Path]::DirectorySeparatorChar)

        $scanned = 0
        foreach ($pair in @(@{ Path = $FactoryPath; Full = $factoryFull }, @{ Path = $ChainPath; Full = $chainFull })) {
            if (-not (Test-Path -LiteralPath $pair.Full -PathType Leaf)) {
                Write-Host "FACTORY VERSION-CHAIN SYNC CHECK FAILED: $($pair.Path) is missing." -ForegroundColor Red
                return 2
            }
            $scanned++
        }
        Write-GateScanCount -Gate 'factory-version-chain-sync-check' -What 'compared file(s)' -Scanned $scanned -Candidates 2

        $factoryLines = @((Get-Content -LiteralPath $factoryFull -Raw -Encoding UTF8) -split "`r?`n")
        $chainLines = @((Get-Content -LiteralPath $chainFull -Raw -Encoding UTF8) -split "`r?`n")

        $factoryPayload = Get-VersionChainPayload -Lines $factoryLines -Label $FactoryPath -RequireHeading
        $chainPayload = Get-VersionChainPayload -Lines $chainLines -Label $ChainPath

        $findings = [System.Collections.Generic.List[string]]::new()
        if ($factoryPayload.CodeBlock -ne $chainPayload.CodeBlock) {
            $findings.Add("${FactoryPath}:$($factoryPayload.CodeBlockLine) version-chain code block does not match ${ChainPath}:$($chainPayload.CodeBlockLine)")
        }
        if ($factoryPayload.Paragraph -ne $chainPayload.Paragraph) {
            $findings.Add("${FactoryPath}:$($factoryPayload.ParagraphLine) version-chain paragraph does not match ${ChainPath}:$($chainPayload.ParagraphLine)")
        }

        if ($findings.Count -gt 0) {
            Write-Host 'FACTORY VERSION-CHAIN SYNC CHECK FAILED:' -ForegroundColor Red
            $findings | ForEach-Object { Write-Host "  - $_" -ForegroundColor Red }
            Write-Host "Edit both $FactoryPath and $ChainPath together (docs/process/gate-canon.md, 'one thing, one place')." -ForegroundColor Red
            return 1
        }

        Write-Host "factory-version-chain-sync-check: $FactoryPath and $ChainPath agree on the version-chain payload" -ForegroundColor Green
        return 0
    }
    catch {
        Write-Host "factory-version-chain-sync-check.ps1 failed: $($_.Exception.Message)" -ForegroundColor Red
        return 2
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    exit (Invoke-FactoryVersionChainSyncCheckMain -RepoRoot $RepoRoot -FactoryPath $FactoryPath -ChainPath $ChainPath)
}
