# Confirm-WorkingTreeRoot (moved up from the first game repository, ADR-012).
#
# Check scripts default their root to "the directory the SCRIPT FILE lives in"
# (`Split-Path -Parent $PSScriptRoot`) when no explicit root parameter is given. That is wrong
# when a worker inside a task worktree invokes a check script BY ABSOLUTE PATH into the main
# checkout: the script silently answers for the tree it lives in, not the tree of the caller's
# `cwd`, and the answer looks normal.
#
# The fix is NOT "default to $cwd" (that silently answers for another wrong tree when invoked
# from outside any relevant worktree). It requires the two answers to AGREE and throws instead
# of picking one - fail-closed over guessing. It only guards the fallback branch a script
# takes when its root parameter is omitted; an explicit root keeps behaving as before.
function Confirm-WorkingTreeRoot {
    param(
        # Already computed by the caller as `Split-Path -Parent $PSScriptRoot` (or equivalent).
        [Parameter(Mandatory)][string]$ScriptRoot
    )

    $cwd = (Get-Location).Path
    # Function-scoped Continue: a caller with $ErrorActionPreference = "Stop" would otherwise
    # turn `git`'s non-zero exit into a terminating exception before $LASTEXITCODE is checked.
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $top = & git rev-parse --show-toplevel 2>$null }
    finally { $ErrorActionPreference = $prevEap }
    $gitExit = $LASTEXITCODE
    $global:LASTEXITCODE = 0

    if ($gitExit -ne 0 -or -not $top) {
        throw "Confirm-WorkingTreeRoot: the current directory ('$cwd') is not inside a git working tree, so this run cannot confirm which checkout it is meant to answer for (a silent wrong answer here is worse than an explicit failure). Run this script from inside the worktree/checkout you mean to check, or pass its root explicitly if this script accepts one."
    }

    $cwdTop = [System.IO.Path]::GetFullPath(($top.Trim() -replace '/', [System.IO.Path]::DirectorySeparatorChar))
    $scriptRootFull = [System.IO.Path]::GetFullPath($ScriptRoot)

    # git reports the symlink-resolved path (macOS: /private/var/... for a /var/... temp dir), so
    # the script root is canonicalised the same way before comparing.
    $scriptRootCanon = $scriptRootFull
    try {
        $ErrorActionPreference = 'Continue'
        $canon = & git -C $ScriptRoot rev-parse --show-toplevel 2>$null
        if ($LASTEXITCODE -eq 0 -and $canon) { $scriptRootCanon = [System.IO.Path]::GetFullPath(($canon.Trim() -replace '/', [System.IO.Path]::DirectorySeparatorChar)) }
    }
    catch { }
    finally { $ErrorActionPreference = $prevEap; $global:LASTEXITCODE = 0 }

    if (-not $cwdTop.Equals($scriptRootFull, [System.StringComparison]::OrdinalIgnoreCase) -and
        -not $cwdTop.Equals($scriptRootCanon, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw ("Confirm-WorkingTreeRoot: this script's own copy lives in '$scriptRootFull', but the current directory ('$cwd') belongs to a different checkout ('$cwdTop'). Running the copy from OUTSIDE the tree you mean to check would silently answer for the wrong one. Either run the copy that lives INSIDE '$cwdTop' (cd there first), or pass this script's root parameter explicitly naming '$cwdTop'.")
    }

    return $scriptRootFull
}
