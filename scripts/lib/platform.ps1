# Cross-platform primitives the scripts here need before they can do anything: "am I on
# Windows", "where is the home folder", "where is per-user application data", "what is an
# executable called", "where does this platform keep third-party programs".
#
# Why a separate file. The scripts here resolved those two directories by
# reading %USERPROFILE% and %LOCALAPPDATA% directly - twelve places in total. Both variables
# exist only on Windows, so on macOS every one of them silently produced $null: verify.ps1
# died where it builds the rokit bin path ("Cannot bind argument to parameter 'Path' because
# it is null"), the resource queue refused to start ("nowhere to keep the locks"), and
# gh-reviewer.ps1 could not even find the reviewer token - i.e. the review cycle of this very
# task did not run. One definition, used everywhere, is what keeps that from drifting back
# apart.
#
# [Environment]::GetFolderPath is the .NET call underneath those variables on Windows and has
# a real answer on every platform: on macOS UserProfile is /Users/<user> and
# LocalApplicationData is /Users/<user>/Library/Application Support.
#
# Dot-sourced as: . "$PSScriptRoot/lib/platform.ps1"

# "Is this a Windows host?" - the one place that knows the tri-state $IsWindows rule.
#
# $IsWindows exists from PowerShell 6 on; Windows PowerShell 5.1 leaves it $null and only ever
# runs on Windows, hence the $null branch. That subtlety was written out longhand inside
# Get-ToolFileName, and the same test was then needed in three more places
# (the program-files roots below, and the test harness's shim selection). Three more copies of
# a tri-state test is exactly how a platform rule drifts apart, so it is named once here.
function Test-IsWindowsPlatform {
    return ($null -eq $IsWindows -or $IsWindows)
}

# Home directory of the current user, or $null if the platform cannot name one.
#
# $null rather than a throw, deliberately: every call site already has its own failure
# message, tailored to what it was about to do and naming the override (-TargetRoot,
# ANWISA_SCHEDULED_TASKS_ROOT, ...) the caller can set instead. A throw from here would replace
# all of them with one generic sentence.
function Get-UserHomeDir {
    $path = [Environment]::GetFolderPath([Environment+SpecialFolder]::UserProfile)
    if ([string]::IsNullOrWhiteSpace($path)) { return $null }
    return $path
}

# Per-user application data directory, or $null if the platform cannot name one. This is where
# everything that must live OUTSIDE the repository goes: locks, secrets, local-ci logs.
function Get-LocalAppDataDir {
    $path = [Environment]::GetFolderPath([Environment+SpecialFolder]::LocalApplicationData)
    if ([string]::IsNullOrWhiteSpace($path)) { return $null }
    return $path
}

# File name of a tool inside the rokit bin: "tool.exe" on Windows, plain "tool" everywhere
# else. The callers hardcoded the .exe form, so on macOS the fallback
# looked for a file that rokit never installs and verify.ps1 threw "tool not found"
# before running a single check.
#
# Windows keeps asking for .exe only: an extensionless file there is not executable, so
# falling back to one would trade a clear "not found" for a confusing "cannot run".
function Get-ToolFileName([string]$name) {
    if (Test-IsWindowsPlatform) { return "$name.exe" }
    return $name
}

# Directories where Windows keeps installed 64-bit and 32-bit programs, in preference order,
# skipping any the host does not define. Empty array on POSIX - not an error: there is no such
# directory layout there, and every caller of this falls through to a PATH lookup.
#
# Why this exists. scripts/tests/_harness.ps1's Resolve-Bash built its two
# candidate paths straight from $env:ProgramFiles and $env:ProgramW6432. Both are Windows-only,
# so on macOS Join-Path got $null and threw "Cannot bind argument to parameter 'Path' because
# it is null" - killing pr-hygiene.tests.ps1 and pre-push-nothing-to-push.tests.ps1 before
# either printed a single verdict line, even though the bash they were looking for sits at
# /bin/bash on every mac. These were the last 2 of the 12 sites an earlier platform audit
# catalogued; they were left alone then because that task excluded the harness.
#
# Returned rather than tested inside, because the Windows lookup order is the caller's
# business: ProgramW6432 is 64-bit Program Files as seen even from a 32-bit process, and only
# the caller knows whether the tool it wants is the 64-bit one.
function Get-ProgramFilesDirs {
    if (-not (Test-IsWindowsPlatform)) { return @() }
    # The inner @(...) is defensive, not load-bearing - measured after a review said so:
    # `@($a, $b | Where-Object {...})` filters both elements exactly like the wrapped form. It
    # stays because it makes the argument list unambiguous to read, not because removing it
    # would change the result. The OUTER @(...) is the one that matters: it keeps a single
    # surviving root an array rather than a bare string, so the caller's foreach behaves the
    # same for one root as for two.
    return @(@($env:ProgramFiles, ${env:ProgramW6432}) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
}
