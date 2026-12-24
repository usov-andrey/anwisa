#Requires -Version 7
# Local checkout of anwisa@pin for a game repository (ADR-012).
#
# Run from a game repository: reads `.anwisa/factory.json` (`pin`, `anwisaRepo`), materialises
# that commit into `.anwisa/checkout/<pin12>/` (a git-ignored cache keyed by the pin) and prints
# the directory. A game script reaches the library through it:
#
#     $AnwisaRoot = & (Join-Path $PSScriptRoot 'anwisa-checkout.ps1')
#     . (Join-Path $AnwisaRoot 'scripts/lib/platform.ps1')
#
# This file is the one bootstrap a game keeps (it cannot fetch itself); everything else is taken
# from the checkout. Same logic on Windows, macOS and Linux: paths are built with Join-Path, the
# only external tool is git. The cache is reused when its HEAD is the pin; a damaged or half-made
# directory is rebuilt. Token: $env:ANWISA_READ_PAT, else $env:GH_TOKEN / $env:GITHUB_TOKEN, else
# whatever git credentials the machine has. With no network and no cache the script exits 1 with
# a message; it never prints an empty path.
[CmdletBinding()]
param(
    # Root of the game repository. Default: the repository containing the current directory.
    [string]$RepoRoot,
    # Overrides factory.json `pin` (tests, manual use).
    [string]$Pin,
    # Overrides factory.json `anwisaRepo`: owner/repo, or any git URL / local path.
    [string]$AnwisaRepo
)

$ErrorActionPreference = 'Stop'

function Get-AnwisaCheckoutDir {
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string]$Pin)
    if ($Pin -notmatch '^[0-9a-f]{12,40}$') { throw "pin '$Pin' is not a commit sha (12-40 hex characters)." }
    return (Join-Path (Join-Path (Join-Path $RepoRoot '.anwisa') 'checkout') $Pin.Substring(0, 12))
}

function Test-AnwisaCheckoutAtPin {
    param([Parameter(Mandatory)][string]$Dir, [Parameter(Mandatory)][string]$Pin)
    if (-not (Test-Path -LiteralPath (Join-Path $Dir '.git'))) { return $false }
    $head = (& git -C $Dir rev-parse HEAD 2>$null | Out-String).Trim()
    return ($LASTEXITCODE -eq 0 -and $head -and $head.StartsWith($Pin))
}

function Get-AnwisaCloneUrl {
    param([Parameter(Mandatory)][string]$AnwisaRepo)
    if ($AnwisaRepo -match '^[\w.-]+/[\w.-]+$' -and -not (Test-Path -LiteralPath $AnwisaRepo)) {
        return "https://github.com/$AnwisaRepo.git"
    }
    return $AnwisaRepo
}

function Get-AnwisaToken {
    foreach ($name in 'ANWISA_READ_PAT', 'GH_TOKEN', 'GITHUB_TOKEN') {
        $v = [Environment]::GetEnvironmentVariable($name)
        if ($v) { return $v }
    }
    return $null
}

function Install-AnwisaCheckout {
    param([Parameter(Mandatory)][string]$Dir, [Parameter(Mandatory)][string]$Pin, [Parameter(Mandatory)][string]$Url)
    $parent = Split-Path -Parent $Dir
    New-Item -ItemType Directory -Force -Path $parent | Out-Null
    $tmp = Join-Path $parent (".tmp-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
    $gitArgs = @()
    $token = Get-AnwisaToken
    if ($token -and $Url -like 'https://*') {
        $basic = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("x-access-token:$token"))
        $gitArgs += @('-c', "http.extraHeader=Authorization: Basic $basic")
    }
    try {
        $null = & git @gitArgs clone --quiet --no-checkout $Url $tmp 2>&1
        if ($LASTEXITCODE -ne 0) {
            throw "cannot clone '$Url' (no network, or no access: set ANWISA_READ_PAT, ADR-007 item 4)."
        }
        $null = & git -C $tmp @gitArgs checkout --quiet --detach $Pin 2>&1
        if ($LASTEXITCODE -ne 0) { throw "pin $Pin is not in '$Url'." }
        if (Test-Path -LiteralPath $Dir) { Remove-Item -LiteralPath $Dir -Recurse -Force }
        Move-Item -LiteralPath $tmp -Destination $Dir
    }
    finally {
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

# Returns the checkout directory for the pin, creating it if the cache has no good copy.
function Resolve-AnwisaRoot {
    param([string]$RepoRoot, [string]$Pin, [string]$AnwisaRepo)
    if (-not $RepoRoot) {
        $RepoRoot = (& git rev-parse --show-toplevel 2>$null | Out-String).Trim()
        if (-not $RepoRoot) { throw "not inside a git repository; pass -RepoRoot." }
    }
    if (-not $Pin -or -not $AnwisaRepo) {
        $manifest = Join-Path (Join-Path $RepoRoot '.anwisa') 'factory.json'
        if (-not (Test-Path -LiteralPath $manifest)) { throw "no .anwisa/factory.json in '$RepoRoot'; run scripts/onboard.ps1 from anwisa first." }
        $json = Get-Content -LiteralPath $manifest -Raw | ConvertFrom-Json
        if (-not $Pin) { $Pin = [string]$json.pin }
        if (-not $Pin) { throw ".anwisa/factory.json has no 'pin'; onboard the repository (ADR-012)." }
    }
    if (-not $AnwisaRepo) { $AnwisaRepo = [string]$json.anwisaRepo }
    if (-not $AnwisaRepo) { throw ".anwisa/factory.json has no 'anwisaRepo'; set it or pass -AnwisaRepo." }
    $dir = Get-AnwisaCheckoutDir -RepoRoot $RepoRoot -Pin $Pin
    if (Test-AnwisaCheckoutAtPin -Dir $dir -Pin $Pin) { return $dir }
    Install-AnwisaCheckout -Dir $dir -Pin $Pin -Url (Get-AnwisaCloneUrl -AnwisaRepo $AnwisaRepo)
    if (-not (Test-AnwisaCheckoutAtPin -Dir $dir -Pin $Pin)) { throw "checkout of $Pin into '$dir' did not produce that commit." }
    return $dir
}

if ($MyInvocation.InvocationName -ne '.') {
    try {
        $root = Resolve-AnwisaRoot -RepoRoot $RepoRoot -Pin $Pin -AnwisaRepo $AnwisaRepo
        Write-Output $root
    }
    catch {
        [Console]::Error.WriteLine("anwisa-checkout: $($_.Exception.Message)")
        exit 1
    }
}
