# Required checks belong to the PR's target repository. A target's checked-in manifest
# is its canon when present; otherwise use live branch protection.
# Never substitute anwisa's manifest for an existing target without one.
function Get-TargetRequiredContextSources {
    param([string]$Root, [string]$Repo, $GhExe)
    if (-not (Test-Path -LiteralPath $Root -PathType Container)) { throw "Target repository root does not exist: $Root" }
    $manifestPath = Join-Path $Root 'scripts/required-checks-manifest.json'
    $sources = [ordered]@{}
    if (Test-Path -LiteralPath $manifestPath -PathType Leaf) {
        $manifest = Get-Content -Raw -LiteralPath $manifestPath | ConvertFrom-Json
        foreach ($prop in $manifest.PSObject.Properties) {
            if ($prop.Value.required) { $sources[$prop.Name] = $prop.Value.source }
        }
        return $sources
    }

    if (-not $Repo) { throw "Target $Root has no required-checks manifest; -Repo is required for live protection" }
    if (-not $GhExe) { $GhExe = Resolve-GhExe }
    $repoResult = Invoke-Gh -GhExe $GhExe -GhArgs @('api', "repos/$Repo")
    if ($repoResult.ExitCode -ne 0) { throw "Cannot resolve default branch for $Repo`: $($repoResult.Output) $($repoResult.StdErr)" }
    $defaultBranch = ($repoResult.Output | ConvertFrom-Json).default_branch
    if (-not $defaultBranch) { throw "GitHub did not return default_branch for $Repo" }
    $protection = Invoke-Gh -GhExe $GhExe -GhArgs @('api', "repos/$Repo/branches/$([uri]::EscapeDataString($defaultBranch))/protection/required_status_checks")
    if ($protection.ExitCode -ne 0) { throw "Cannot read required checks for $Repo/$defaultBranch`: $($protection.Output) $($protection.StdErr)" }
    $rule = $protection.Output | ConvertFrom-Json
    foreach ($name in @($rule.contexts) + @($rule.checks | ForEach-Object context)) {
        if ($name) { $sources[[string]$name] = $null }
    }
    return $sources
}
