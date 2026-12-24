# Shared input contract for the reviewer launcher and protection audit.
function Get-AnwisaRepositoryProfile {
    param([string]$InputDirectory, [string]$Repo)

    if (-not $InputDirectory -or -not [IO.Path]::IsPathFullyQualified($InputDirectory)) {
        throw 'Set ANWISA_REPOSITORY_INPUTS to an absolute repository input directory. The audit also accepts -RepositoryInputs.'
    }
    $path = Join-Path $InputDirectory 'reviewer-repositories.json'
    $profiles = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json -AsHashtable -NoEnumerate
    if ($profiles -isnot [System.Collections.IDictionary]) { throw "Expected a JSON object in $path." }
    foreach ($digest in $profiles.Keys) {
        $row = $profiles[$digest]
        if ($digest -cnotmatch '\A[0-9a-f]{64}\z' -or $row -isnot [System.Collections.IDictionary] -or
            ($row.Contains('appRequired') -and $row.appRequired -isnot [bool]) -or
            ($row.Contains('ciHistory') -and $row.ciHistory -isnot [bool]) -or
            ($row.Contains('canon') -and ($row.canon -isnot [string] -or $row.canon -cnotmatch '\A[a-zA-Z0-9_-]+\z'))) {
            throw "Invalid repository profile in $path."
        }
    }
    $repoDigest = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($Repo.ToLowerInvariant()))).ToLowerInvariant()
    return $profiles[$repoDigest]
}
