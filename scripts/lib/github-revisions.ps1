# GitHub resolves ancestry even when the caller has a shallow checkout or no checkout.
function Get-GhCommitComparison {
    param([string]$GhExe, [string]$Repo, [string]$BaseSha, [string]$HeadSha)

    if ($BaseSha -cnotmatch '^[a-f0-9]{40}$' -or $HeadSha -cnotmatch '^[a-f0-9]{40}$') {
        throw 'Commit comparison requires two complete GitHub commit SHAs.'
    }
    Write-Host "Compare $Repo $BaseSha...$HeadSha"
    $result = Invoke-Gh -GhExe $GhExe -GhArgs @('api', "repos/$Repo/compare/$BaseSha...${HeadSha}?per_page=1")
    if ($result.ExitCode -ne 0) { throw "Commit comparison failed: $($result.StdErr)" }
    $comparison = $result.Output | ConvertFrom-Json
    if ($comparison.base_commit.sha -cne $BaseSha -or $comparison.merge_base_commit.sha -cnotmatch '^[a-f0-9]{40}$') {
        throw 'Commit comparison did not resolve the requested base and a merge base.'
    }
    return $comparison
}

# Read one trusted revision's file without materializing a repository checkout.
function Get-GhRevisionFileBytes {
    param([string]$GhExe, [string]$Repo, [string]$Sha, [string]$Path, [switch]$AllowMissing)

    if ($Sha -cnotmatch '^[a-f0-9]{40}$') { throw "A full commit SHA is required to read $Path." }
    $encoded = ($Path.Split('/') | ForEach-Object { [uri]::EscapeDataString($_) }) -join '/'
    $result = Invoke-Gh -GhExe $GhExe -GhArgs @('api', "repos/$Repo/contents/${encoded}?ref=$Sha")
    if ($result.ExitCode -ne 0) {
        if ($AllowMissing -and $result.StdErr -match '\(HTTP 404\)') { return $null }
        throw "Cannot read $Path at ${Sha}: $($result.StdErr)"
    }
    $file = $result.Output | ConvertFrom-Json
    if ($file.type -ne 'file' -or $file.encoding -ne 'base64') { throw "Expected a regular file at ${Sha}:$Path." }
    return ,([Convert]::FromBase64String($file.content))
}
