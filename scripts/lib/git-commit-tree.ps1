# One tree comparison for every BuildMarker-vs-branch-HEAD check (moved up from
# the first game repository, ADR-012). An empty run commit on top of the
# published main has main's tree, so a build of main IS that branch's code. Any git failure or
# any other tree is "not equal", i.e. the caller's prior refusal. Self-contained so each caller
# can dot-source it directly without a load-order contract.

function Test-CommitTreesEqual {
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string]$ShaA, [Parameter(Mandatory)][string]$ShaB)

    $treeA = (& git -C $RepoRoot rev-parse "$($ShaA.Trim())^{tree}" 2>$null)
    if ($LASTEXITCODE -ne 0 -or -not $treeA) { return $false }
    $treeB = (& git -C $RepoRoot rev-parse "$($ShaB.Trim())^{tree}" 2>$null)
    if ($LASTEXITCODE -ne 0 -or -not $treeB) { return $false }
    return ("$treeA".Trim() -eq "$treeB".Trim())
}
