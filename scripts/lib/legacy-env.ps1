# Transition reader for environment variables renamed to the ANWISA_ prefix (plan 3.1, O6): a
# renamed variable is read under both names until the cut-over.
#
# The variables listed below cross a process or repository boundary: a runner, a hook, a live
# session or a game repository that runs these scripts from anwisa@pin may still set the old
# name. Until the cut-over to the public repository (3.1 O10) Get-AnwisaEnv reads the old name
# when the new one is unset; the new name wins when both are set. Variables that only anwisa's
# own tests set and read were renamed outright and are not listed. Set-AnwisaEnv is the writer
# for a child that may still read the old name: a game's own test runner. This is the only file
# outside its test that names the old prefix.
#
# Reading mode is unchanged: both names come only from the process environment,
# never from the repository, a prompt or a command line that reaches a log.

$script:LegacyEnvPrefix = 'RFG_'
$script:LegacyEnvSuffixes = @(
    'AGENT',
    'AGENT_MODEL',
    'HOST_SLOT_DIR',
    'LOCAL_CI_LOG_ROOT',
    'SCHEDULED_TASKS_ROOT',
    'TEST_SEMAPHORE_SLOTS',
    'TESTS_MAX_PARALLEL',
    'VERIFY_ONLY_FILES',
    'VERIFY_SELECTION_MODE'
)

# The old name of an ANWISA_ variable that is still read under it, or $null.
function Get-AnwisaLegacyEnvName {
    param([Parameter(Mandatory)][string]$Name)
    if ($Name -cnotmatch '^ANWISA_(?<suffix>[A-Z0-9_]+)$') { throw "legacy-env: '$Name' is not an ANWISA_ variable name" }
    if ($script:LegacyEnvSuffixes -ccontains $Matches['suffix']) { return $script:LegacyEnvPrefix + $Matches['suffix'] }
    return $null
}

# The value of an ANWISA_ variable, falling back to its old name; $null when neither is set.
# An empty value counts as unset, as `$env:NAME = ''` removes the variable in PowerShell.
function Get-AnwisaEnv {
    param([Parameter(Mandatory)][string]$Name)
    $value = [Environment]::GetEnvironmentVariable($Name)
    if (-not [string]::IsNullOrEmpty($value)) { return $value }
    $legacy = Get-AnwisaLegacyEnvName -Name $Name
    if ($legacy) {
        $value = [Environment]::GetEnvironmentVariable($legacy)
        if (-not [string]::IsNullOrEmpty($value)) { return $value }
    }
    return $null
}

# Removes the variable under both names, so a child process cannot read a stale old-name value
# after the caller cleared the new one.
function Clear-AnwisaEnv {
    param([Parameter(Mandatory)][string]$Name)
    [Environment]::SetEnvironmentVariable($Name, $null)
    $legacy = Get-AnwisaLegacyEnvName -Name $Name
    if ($legacy) { [Environment]::SetEnvironmentVariable($legacy, $null) }
}

# Sets the variable under both names, for a child process that may still read the old one (the
# game-main-red retry step runs the game's own scripts/tests/run-tests.ps1).
function Set-AnwisaEnv {
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][AllowEmptyString()][string]$Value)
    [Environment]::SetEnvironmentVariable($Name, $Value)
    $legacy = Get-AnwisaLegacyEnvName -Name $Name
    if ($legacy) { [Environment]::SetEnvironmentVariable($legacy, $Value) }
}
