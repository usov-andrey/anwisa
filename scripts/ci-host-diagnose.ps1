#Requires -Version 7
# Read-only SSH diagnostics of the CI hosts.
#
# WHAT THIS DOES: for each host (-HostAlias, default both) and each section (-Section, default
# 'all'), it opens ONE non-interactive `ssh -o BatchMode=yes <alias>` session and runs a FIXED,
# read-only remote command. Hosts are addressed only by their SSH aliases, anwisa-vps1 and
# anwisa-vps2. Each device's own ~/.ssh/config maps an alias to the host address, port, user and
# key (scripts/vps/README.md, "Access from every device"), so neither this script nor the tree
# holds any of them.
#
# There is no free-text remote-command parameter on purpose: the permitted read-only categories
# are fixed (docs/process/ci-host-ssh-access.md), and a fixed allowlist is the simplest thing that
# cannot drift into a write path by accident. A new read-only lookup becomes a new section here.
#
# WHAT THIS DOES NOT DO: no write or mutating command of any kind (no `systemctl restart`, no
# `kill`, no file edits, no package installs). The scripts in scripts/vps/ and their runbook do
# that work. Not a CI gate - not wired into verify.ps1 or any workflow; agents run it by hand.
#
# Advisory only: a missing ssh client is SKIPPED, an unreachable host or an alias missing from
# the device's SSH config is reported, and nothing is thrown - the exit code stays 0, so this can
# never turn a caller's own run red. Every IPv4 address in the printed output is masked as <ipv4>:
# ssh's own error lines name the address an alias resolves to, and host addresses stay out of
# logs, issues and pull requests.

[CmdletBinding()]
param(
    # Which read-only category to run. 'all' runs every section in sequence.
    [ValidateSet('all', 'runners', 'load', 'processes', 'work-size', 'logs')]
    [string]$Section = 'all',

    # Which hosts, by SSH alias. Default: both.
    [ValidateSet('anwisa-vps1', 'anwisa-vps2')]
    [string[]]$HostAlias = @('anwisa-vps1', 'anwisa-vps2'),

    # SSH connect timeout, seconds.
    [int]$ConnectTimeoutSec = 10,

    # Injectable for tests: receives (hostAlias, remoteCommand, connectTimeoutSec) and must return
    # @{ ExitCode = <int>; Output = <string> }, the same shape Invoke-SshCommand produces.
    # Production callers never pass this.
    [scriptblock]$SshInvoker
)

$ErrorActionPreference = "Stop"

# The only hosts this script talks to: SSH aliases, resolved by each device's own SSH config.
$script:HostAliases = @('anwisa-vps1', 'anwisa-vps2')

# One fixed, read-only remote command per section - see the header for why this is not a
# free-text parameter. Each command is self-contained bash, so a single `ssh <alias> '<cmd>'`
# invocation covers it; sections that enumerate several things (runners, logs) loop remotely
# rather than needing N round trips.
# Single-quoted PowerShell strings on purpose: PowerShell does not interpolate `$` or backticks
# inside them, so the bash below can use ordinary `$u` and quoting with no escaping between the
# two languages.
$script:Sections = [ordered]@{
    'runners'   = 'echo "--- actions-runner services ---"; systemctl list-units --type=service --all "actions.runner.*" --no-legend --no-pager 2>&1; systemctl list-units --type=service --all "actions.runner.*" --no-legend --no-pager 2>/dev/null | while read -r u _; do [ -n "$u" ] && systemctl status "$u" --no-pager -l 2>&1 | head -n 8; done'
    'load'      = 'echo "--- uptime / load ---"; uptime; echo; echo "--- /proc/loadavg ---"; cat /proc/loadavg; echo; echo "--- free -h ---"; free -h'
    'processes' = 'echo "--- runner processes ---"; ps aux | grep -i -E "Runner\.(Listener|Worker)" | grep -v grep'
    'work-size' = 'echo "--- _work directory sizes ---"; du -sh /home/rfg/actions-runner*/_work 2>/dev/null; echo; echo "--- actions-runner* top-level sizes ---"; du -sh /home/rfg/actions-runner* 2>/dev/null'
    'logs'      = 'echo "--- last 50 lines per actions-runner unit ---"; systemctl list-units --type=service --all "actions.runner.*" --no-legend --no-pager 2>/dev/null | while read -r u _; do [ -n "$u" ] && { echo "== $u =="; journalctl -u "$u" -n 50 --no-pager 2>&1; }; done'
}

# Masks every run of four or more 1-3 digit groups joined by dots or dashes: a dotted-quad IPv4
# literal, one inside a longer dotted run (v1.203.0.113.5) and the dashed reverse-DNS form
# (ip-203-0-113-5). A three-part version such as 2.336.0 is not touched.
function Hide-Ipv4Address([string]$Text) {
    if (-not $Text) { return $Text }
    return [regex]::Replace($Text, '(?<!\d)\d{1,3}(?:[.-]\d{1,3}){3,}(?!\d)', '<ipv4>')
}

# Masks what ssh's own messages add to an address: the SSH user in `<user>@<host>` and the port in
# `port <n>` or `[<host>]:<n>` (for example "Permission denied (publickey)", "connect to host ...
# port 22" or "Permanently added '[<host>]:2222'"). Before an IPv4 literal or an alias the user is
# masked wherever it appears. Before any other host name it is masked only in ssh's own forms,
# `<user>@<host>: Permission denied` and `<user>@<host>'`, so a systemd unit such as
# user@<uid>.service in status or journal lines stays as printed.
function Hide-HostDetails([string]$Text) {
    if (-not $Text) { return $Text }
    $masked = Hide-Ipv4Address $Text
    $masked = [regex]::Replace($masked, '[A-Za-z0-9._-]+@(?=<ipv4>|anwisa-vps[12]\b)', '<user>@')
    $masked = [regex]::Replace($masked,
        "[A-Za-z0-9._-]+@(?=[A-Za-z0-9](?:[A-Za-z0-9.-]*[A-Za-z0-9])?(?::\s+Permission denied\b|'))", '<user>@')
    $masked = [regex]::Replace($masked, '(?<=\[[^\[\]\s]+)\]:\d{1,5}(?!\d)', ']:<port>')
    return [regex]::Replace($masked, '\b[Pp]ort \d{1,5}\b', 'port <port>')
}

function Invoke-SshCommand {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateSet('anwisa-vps1', 'anwisa-vps2')][string]$HostAlias,
        [Parameter(Mandatory)][string]$RemoteCommand,
        [Parameter(Mandatory)][int]$ConnectTimeoutSec
    )

    # The remote command is shipped base64-encoded rather than as a literal quoted argument.
    # Windows argv re-quoting (Start-Process -> Win32 CreateProcess command-line encoding) mangles
    # a single argument that mixes double quotes, backslashes and parentheses: the 'processes'
    # section's `grep -E "Runner\.(Listener|Worker)"` arrives at the remote end with its quotes
    # stripped and fails with a bash syntax error. Base64 is alnum + `+/=` only, so it survives
    # Win32 argv encoding unchanged whatever the decoded script contains; the remote side is one
    # fixed, quote-free decode-and-run.
    $encoded = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($RemoteCommand))
    $wrappedCommand = "echo $encoded | base64 -d | bash"

    $sshArgs = @(
        '-o', 'BatchMode=yes',
        '-o', "ConnectTimeout=$ConnectTimeoutSec",
        '-o', 'StrictHostKeyChecking=accept-new',
        $HostAlias,
        $wrappedCommand
    )

    $outFile = [System.IO.Path]::GetTempFileName()
    try {
        $psi = Start-Process -FilePath 'ssh' -ArgumentList $sshArgs -NoNewWindow -Wait `
            -RedirectStandardOutput $outFile -RedirectStandardError "$outFile.err" -PassThru
        $stdout = Get-Content -LiteralPath $outFile -Raw -ErrorAction SilentlyContinue
        $stderr = Get-Content -LiteralPath "$outFile.err" -Raw -ErrorAction SilentlyContinue
        return @{
            ExitCode = $psi.ExitCode
            Output   = "$stdout$stderr"
        }
    }
    finally {
        Remove-Item -LiteralPath $outFile, "$outFile.err" -ErrorAction SilentlyContinue
    }
}

function Invoke-CiHostDiagnoseMain {
    [CmdletBinding()]
    param(
        [ValidateSet('all', 'runners', 'load', 'processes', 'work-size', 'logs')]
        [string]$Section = 'all',
        [ValidateSet('anwisa-vps1', 'anwisa-vps2')]
        [string[]]$HostAlias = @('anwisa-vps1', 'anwisa-vps2'),
        [int]$ConnectTimeoutSec = 10,
        [scriptblock]$SshInvoker
    )

    try {
        if (-not $SshInvoker -and -not (Get-Command ssh -CommandType Application -ErrorAction SilentlyContinue)) {
            Write-Host "SKIPPED: no ssh client on PATH - install OpenSSH (scripts/vps/README.md, 'Access from every device')." -ForegroundColor DarkYellow
            return 0
        }

        $sectionsToRun = if ($Section -eq 'all') { @($script:Sections.Keys) } else { @($Section) }

        foreach ($alias in $HostAlias) {
            foreach ($name in $sectionsToRun) {
                $remoteCommand = $script:Sections[$name]
                Write-Host ""
                Write-Host "=== $name ($alias) ===" -ForegroundColor Cyan

                $result = if ($SshInvoker) {
                    & $SshInvoker $alias $remoteCommand $ConnectTimeoutSec
                }
                else {
                    Invoke-SshCommand -HostAlias $alias -RemoteCommand $remoteCommand -ConnectTimeoutSec $ConnectTimeoutSec
                }

                if ($result.ExitCode -ne 0) {
                    Write-Host "!! ssh exited $($result.ExitCode) for section '$name' on $alias - the host may be unreachable, the alias missing from ~/.ssh/config, or the command failed remotely." -ForegroundColor Red
                }
                Write-Host (Hide-HostDetails ([string]$result.Output))
            }
        }
    }
    catch {
        # Advisory diagnostics, not a gate: it never throws out to a caller.
        Write-Host "SKIPPED: $(Hide-HostDetails $_.Exception.Message)" -ForegroundColor DarkYellow
    }

    return 0
}

# Runs only when this file is executed directly, never when dot-sourced.
if ($MyInvocation.InvocationName -ne '.') {
    exit (Invoke-CiHostDiagnoseMain -Section $Section -HostAlias $HostAlias `
            -ConnectTimeoutSec $ConnectTimeoutSec -SshInvoker $SshInvoker)
}
