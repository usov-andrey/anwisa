# Pure check for a commit message that contradicts itself about closing an issue.
#
# `chore(#N): ... (part of #N)` is fine; `fix(#N): ... (part of #N)` is not: GitHub (and
# scripts/linked-issue-check.ps1) reads `fix(#N)` as a closing keyword, so the PR that says
# "part of #N" goes red on linked-issue. The parsing is scripts/lib/issue-references.ps1, the
# same code linked-issue-check uses.

. (Join-Path $PSScriptRoot "issue-references.ps1")

# Returns the issue numbers referenced BOTH as "part of/refs/see/progress on #N" and with a
# closing keyword; empty when there is no contradiction.
#
# Round-4 review: the closing-keyword side is scanned on Remove-MarkdownCodeSpans'd
# text, same as scripts/linked-issue-check.ps1:298/304/312-313 do for the gate this hook mirrors -
# otherwise the hook hard-denies a commit that only quotes a keyword+#N pair verbatim (e.g.
# documenting a past finding), which the gate itself already treats as not a real closing
# reference. The part-of side stays on raw text, same as linked-issue-check.ps1's
# Get-NonClosingReferenceNumbers calls: a "part of #N" declaration inside a code span is not a
# case either side of this check has ever needed to handle.
function Get-PartOfClosingConflict {
    param([AllowEmptyString()][string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return @() }
    $partOf = @(Get-NonClosingReferenceNumbers $Text)
    $closing = @(Get-ClosingKeywordIssueNumbers (Remove-MarkdownCodeSpans $Text))
    return @($closing | Where-Object { $partOf -contains $_ } | Sort-Object -Unique)
}
