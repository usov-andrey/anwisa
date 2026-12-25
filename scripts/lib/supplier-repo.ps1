# The source checkout and each onboarded checkout record the supplier in their factory manifest.
function Get-AnwisaSupplierRepo {
    param([string]$RepoRoot = (Join-Path $PSScriptRoot '../..'))

    $manifest = Join-Path $RepoRoot '.anwisa/factory.json'
    $config = Get-Content -LiteralPath $manifest -Raw -ErrorAction Stop | ConvertFrom-Json
    $repo = [string]$config.anwisaRepo
    if ([string]::IsNullOrWhiteSpace($repo)) {
        throw ".anwisa/factory.json has no 'anwisaRepo'; set it or pass the repository explicitly."
    }
    return $repo
}

# A repository as owner/name in lower case, so one repository matches however it is written:
# owner/name, github.com/owner/name, an https or ssh URL, git@github.com:owner/name, a trailing
# .git or slash, any case.
function ConvertTo-AnwisaRepoKey {
    param([string]$Repo)
    $key = ([string]$Repo).Trim().ToLowerInvariant()
    $key = $key -replace '^[a-z][a-z0-9+.-]*://', '' -replace '^[^@/:]+@', '' -replace '^(www\.)?github\.com[:/]', ''
    $key = $key.TrimEnd('/') -replace '\.git$', ''
    return $key.TrimEnd('/')
}

# The supplier repository accepts no automatically filed issues or automated report comments on
# issues (ADR-014, amendment of 2026-12-25): its findings go to the run log and the job summary.
# A consumer's own repository is not the supplier, so filing there is unchanged. False when no
# manifest names the supplier, so a checkout without one keeps filing into its own repository.
function Test-AnwisaSupplierRepo {
    param([string]$Repo, [string]$RepoRoot = (Join-Path $PSScriptRoot '../..'))
    $key = ConvertTo-AnwisaRepoKey -Repo $Repo
    if (-not $key) { return $false }
    try { $supplier = Get-AnwisaSupplierRepo -RepoRoot $RepoRoot } catch { return $false }
    return ($key -ceq (ConvertTo-AnwisaRepoKey -Repo $supplier))
}

# The one-line refusal every filing path prints for the supplier repository.
function Get-AnwisaSupplierNoFilingMessage {
    param([Parameter(Mandatory)][string]$Repo)
    return "$Repo accepts no automatically filed issues or automated report comments on issues (ADR-014): report the finding in the run log, the job summary or the PR body instead."
}
