# Marker annotations on a PR (moved up from a game repository's scripts/lib/evidence-harness-paths.ps1).
#
# A gate may accept an explicit reviewer line `<Marker>: <justification>` as an override. The line
# can sit in the PR body, a PR comment or a review body: gh-reviewer.ps1 publishes verdicts only
# as reviews, so a line written there must count. This file is the one reader of those sources.
# Which marker a gate honours and which paths it guards stay in the game's own adapter.

# The text of every PR comment and review body, from a parsed `gh pr view --json comments,reviews`.
function Get-PullRequestAnnotationText {
    param($Payload)
    $parts = @()
    if ($null -ne $Payload) {
        if ($Payload.PSObject.Properties['comments']) { $parts += @($Payload.comments | ForEach-Object { "$($_.body)" }) }
        if ($Payload.PSObject.Properties['reviews']) { $parts += @($Payload.reviews | ForEach-Object { "$($_.body)" }) }
    }
    return ($parts -join "`n")
}

# The first `<Marker>: <justification>` line in the body or the comment text. A bare marker with
# nothing after the colon is not an override: the gate must fail closed, not accept it.
function Find-PullRequestAnnotation {
    param(
        [Parameter(Mandatory)][string]$Marker,
        [string]$Body,
        [string]$CommentText
    )
    $pattern = '^\s*' + [regex]::Escape($Marker) + '\s*:\s*(\S.*\S|\S)\s*$'
    foreach ($line in ("$Body`n$CommentText" -split "`r?`n")) {
        if ($line -match $pattern) {
            return [pscustomobject]@{ Present = $true; Justification = $Matches[1].Trim() }
        }
    }
    return [pscustomobject]@{ Present = $false; Justification = '' }
}
