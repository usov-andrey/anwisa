# Shared "which files does this PR touch" source for PR gates (moved up from a consumer game
# repository, ADR-012).
#
# `gh pr view --json files` (and `gh pr list --json files`) returns at most 100 entries, and
# nothing at all (`{"files":[]}`) on a very large PR. A gate that believes such a list reads a big
# PR as "touches nothing" and lets it through. This is the one place that decides whether gh's
# list is complete - it is when its length equals gh's own `changedFiles` count - and otherwise
# falls back to `git diff --name-status -M origin/<base>...<head>`, which has no limit and, via
# Get-RenameAwareChangedPaths, keeps both names of a rename. Every caller asks gh for
# `files,changedFiles` together.
#
# Dot-sourced after scripts/lib/gh.ps1 (needs Invoke-Gh):
#   . "$PSScriptRoot/lib/pr-files.ps1"

. "$PSScriptRoot/git-diff-paths.ps1"

# The limit-free source: `git diff` on a checkout with the necessary refs and merge base. Separate
# function so tests can stand in for git.
function Get-GitDiffFile {
    param([string]$BaseRef, [string]$HeadSha)

    $out = & git diff --name-status -M "origin/$BaseRef...$HeadSha" 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "git diff --name-status -M origin/$BaseRef...$HeadSha failed (exit $LASTEXITCODE): $($out -join "`n")"
    }
    return @(Get-RenameAwareChangedPaths -NameStatusLines @($out | ForEach-Object { "$_" }))
}

# $GhFile: the `files` array as `gh pr view --json files` returned it (may be $null).
# $ChangedFiles: gh's `changedFiles` count for the same PR (may be $null).
# Returns the trusted list of paths: gh's own when it is non-empty and as long as $ChangedFiles,
# otherwise the git diff.
function Resolve-PullRequestFilePath {
    param(
        [string]$TargetRepo,
        [int]$Number,
        $GhFile,
        $ChangedFiles = $null,
        [string]$GhExe = 'gh'
    )

    $ghFiles = @($GhFile | Where-Object { $null -ne $_ } | ForEach-Object { $_.path } | Where-Object { $_ })
    if ($ghFiles.Count -gt 0 -and $null -ne $ChangedFiles -and $ghFiles.Count -eq [int]$ChangedFiles) {
        return $ghFiles
    }

    # Empty, short of changedFiles, or no count: the list cannot be trusted, read it from git instead.
    $refs = Invoke-Gh -GhExe $GhExe -GhArgs @('pr', 'view', "$Number", '--repo', $TargetRepo, '--json', 'baseRefName,headRefOid')
    if ($refs.ExitCode -ne 0) {
        throw "gh pr view $Number returned no usable file list and its refs could not be read (exit $($refs.ExitCode)): $($refs.Output)"
    }
    $r = $refs.Output | ConvertFrom-Json
    if ($null -eq $r -or -not $r.baseRefName -or -not $r.headRefOid) {
        throw "gh pr view $Number returned no file list and no base/head refs."
    }
    return @(Get-GitDiffFile $r.baseRefName $r.headRefOid)
}
