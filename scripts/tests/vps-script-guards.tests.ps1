# The CI host scripts refuse a repository they were not pointed at, before they change anything.
#
# - bootstrap-ci-runner.sh and bootstrap-gates-runner.sh have no default REPO_URL: a default would
#   register the runner to whatever repository it names, and this public repository must never
#   get one. Without REPO_URL they stop.
# - register-pipeline-runner.sh registers only into a repository of the owner whose job runs it
#   (GITHUB_REPOSITORY_OWNER), so a job can never place a runner into another owner's repository.
#
# Each case runs the real script's own lines under bash, from the top down to and including the
# guard line, plus one marker line. Nothing after the guard runs, so even a broken guard cannot
# reach the steps that install or register a runner on the machine that runs this test. Every
# value is made up.

. "$PSScriptRoot\_harness.ps1"

$script:BashExe = Resolve-Bash
$script:Temp = Join-Path ([System.IO.Path]::GetTempPath()) ("vps-script-guards-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $script:Temp | Out-Null
$script:Marker = 'GUARDS-PASSED'

function Invoke-ScriptPrefix([string]$Relative, [string]$GuardPattern, [hashtable]$Vars) {
    $lines = @(Get-Content -LiteralPath (Join-Path $script:RepoRoot $Relative))
    $guard = $lines | Select-String -Pattern $GuardPattern | Select-Object -First 1
    if (-not $guard) { return [pscustomobject]@{ Found = $false; Code = $null; Output = "no line matches $GuardPattern" } }
    $body = (($lines[0..($guard.LineNumber - 1)] + "echo $($script:Marker)") -join "`n") + "`n"
    $file = Join-Path $script:Temp ([guid]::NewGuid().ToString('N') + '.sh')
    [System.IO.File]::WriteAllText($file, $body)
    $saved = @{}
    foreach ($name in $Vars.Keys) {
        $saved[$name] = [Environment]::GetEnvironmentVariable($name)
        [Environment]::SetEnvironmentVariable($name, $Vars[$name])
    }
    try {
        # Forward slashes: Git Bash on Windows accepts C:/... as a script path, and POSIX paths stay as they are.
        $output = & $script:BashExe ($file -replace '\\', '/') 2>&1 | Out-String
        $code = $LASTEXITCODE
    }
    finally {
        foreach ($name in $Vars.Keys) { [Environment]::SetEnvironmentVariable($name, $saved[$name]) }
    }
    return [pscustomobject]@{ Found = $true; Code = $code; Output = $output }
}

function Test-Refused([string]$Name, $Result, [string]$Expected) {
    $ok = $Result.Found -and $Result.Code -ne 0 -and $Result.Output.Contains($Expected) -and -not $Result.Output.Contains($script:Marker)
    Test-Case $Name $ok ("exit {0}: {1}" -f $Result.Code, $Result.Output.Trim())
}

function Test-Passed([string]$Name, $Result) {
    $ok = $Result.Found -and $Result.Code -eq 0 -and $Result.Output.Contains($script:Marker)
    Test-Case $Name $ok ("exit {0}: {1}" -f $Result.Code, $Result.Output.Trim())
}

try {
    foreach ($bootstrap in 'scripts/vps/bootstrap-ci-runner.sh', 'scripts/vps/bootstrap-gates-runner.sh') {
        $guard = '^: "\$\{REPO_URL:\?'
        $missing = Invoke-ScriptPrefix $bootstrap $guard @{ RUNNER_TOKEN = 'made-up-token'; REPO_URL = $null }
        Test-Refused "$bootstrap stops without REPO_URL" $missing 'REPO_URL must be set'
        $given = Invoke-ScriptPrefix $bootstrap $guard @{ RUNNER_TOKEN = 'made-up-token'; REPO_URL = 'https://github.com/example-owner/example-repo' }
        Test-Passed "$bootstrap goes on with REPO_URL given" $given
    }

    $register = 'scripts/vps/register-pipeline-runner.sh'
    $repoGuard = 'FAIL: bad repo'
    $base = @{ RUNNER_TOKEN = 'made-up-token'; NEW_NAME = 'example-runner'; RUNNER_TEMP = (Join-Path $script:Temp 'none/_work/_temp') }
    $other = $base.Clone(); $other.GITHUB_REPOSITORY_OWNER = 'example-owner'; $other.TARGET_REPO = 'other-owner/example-repo'
    Test-Refused 'register-pipeline-runner.sh refuses a repository of another owner' (Invoke-ScriptPrefix $register $repoGuard $other) "FAIL: bad repo 'other-owner/example-repo'"
    $prefix = $base.Clone(); $prefix.GITHUB_REPOSITORY_OWNER = 'example'; $prefix.TARGET_REPO = 'example-owner/example-repo'
    Test-Refused 'register-pipeline-runner.sh refuses an owner that only starts with the job owner' (Invoke-ScriptPrefix $register $repoGuard $prefix) "FAIL: bad repo 'example-owner/example-repo'"
    $badOwner = $base.Clone(); $badOwner.GITHUB_REPOSITORY_OWNER = 'example.*'; $badOwner.TARGET_REPO = 'example-owner/example-repo'
    Test-Refused 'register-pipeline-runner.sh refuses an owner that is not a GitHub login' (Invoke-ScriptPrefix $register $repoGuard $badOwner) "FAIL: bad owner 'example.*'"
    $noOwner = $base.Clone(); $noOwner.GITHUB_REPOSITORY_OWNER = $null; $noOwner.TARGET_REPO = 'example-owner/example-repo'
    Test-Refused 'register-pipeline-runner.sh stops without GITHUB_REPOSITORY_OWNER' (Invoke-ScriptPrefix $register $repoGuard $noOwner) 'GITHUB_REPOSITORY_OWNER'
    $own = $base.Clone(); $own.GITHUB_REPOSITORY_OWNER = 'example-owner'; $own.TARGET_REPO = 'example-owner/example-repo'
    Test-Passed 'register-pipeline-runner.sh goes on for a repository of the job owner' (Invoke-ScriptPrefix $register $repoGuard $own)
}
finally {
    Remove-Item -LiteralPath $script:Temp -Recurse -Force -ErrorAction SilentlyContinue
}

Complete-Tests
