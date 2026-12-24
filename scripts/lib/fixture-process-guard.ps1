# Processes a fixture run left behind.
#
# 31.10.2026: the Mac had 254 fake Sortie processes from test_install_update.py, each with its own
# caffeinate, all started by test runs that had ended days before. A fixture runner gives its
# fixtures one fresh temp directory as TMPDIR (Python's tempfile reads it on every platform) and,
# when they are done, asks which processes still run from it: their command lines name a path
# under it.

. "$PSScriptRoot/platform.ps1"
. "$PSScriptRoot/process-tree.ps1"

# Every live process whose command line names $Path, as "<pid> <command line>". A process list
# that cannot be read throws: an agent sandbox hides every process, and an empty answer there
# would pass a run that leaked.
function Get-ProcessesUnderPath {
    param([Parameter(Mandatory)][string]$Path)
    if (Test-IsWindowsPlatform) {
        return @(Get-ProcessesByCommandLineMarker -Marker $Path | Where-Object { $_.Id -ne $PID } |
                ForEach-Object { "$($_.Id) $($_.CommandLine)" })
    }
    $ps = Resolve-PosixPs
    if (-not $ps) { throw "no ps at $($script:PosixPsCandidates -join ', '): the process list cannot be read" }
    # /tmp and /var are symlinks on macOS: a process may name either form of the directory.
    $physical = & /bin/sh -c 'cd "$1" && pwd -P' sh $Path
    $pattern = '(' + ((@($Path.TrimEnd('/'), $physical) | Where-Object { $_ } | Select-Object -Unique |
                ForEach-Object { [regex]::Escape($_) }) -join '|') + ')(/|\s|$)'
    $saved = $global:LASTEXITCODE
    try {
        $lines = @(& $ps -A -o pid=,args= 2>$null)
        $code = $LASTEXITCODE
    }
    catch { throw "the process list cannot be read: $($_.Exception.Message)" }
    finally { $global:LASTEXITCODE = $saved }
    if ($code -ne 0 -or $lines.Count -eq 0) { throw "the process list cannot be read: $ps exited $code" }
    return @($lines | ForEach-Object { $_.Trim() } | Where-Object {
            $_ -match $pattern -and [int]($_ -split '\s+', 2)[0] -ne $PID })
}

# Waits up to $GraceSeconds for processes under $Path to end (a fixture process may be on its way
# out as its test returns), then stops the rest. Returns the "<pid> <command line>" lines of the
# processes it had to stop: each one is a leak.
function Stop-ProcessesUnderPath {
    param([Parameter(Mandatory)][string]$Path, [double]$GraceSeconds = 10)
    $deadline = [DateTime]::UtcNow.AddSeconds($GraceSeconds)
    while (($found = @(Get-ProcessesUnderPath -Path $Path)).Count -gt 0 -and [DateTime]::UtcNow -lt $deadline) {
        Start-Sleep -Milliseconds 250
    }
    foreach ($line in $found) { Stop-ProcessTreeHard ([int]($line -split '\s+', 2)[0]) }
    return $found
}
