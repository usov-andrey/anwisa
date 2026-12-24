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
