# Pester regression for scripts/ci-host-diagnose.ps1.
#
# The SSH transport is injected via -SshInvoker (Invoke-CiHostDiagnoseMain's own test seam)
# rather than mocked at the ssh-executable layer: a real ssh call from a Pester run would make
# the suite's result depend on this machine's network, SSH config and key, and on the live CI
# hosts. The real transport (Invoke-SshCommand and the fixed remote command strings in
# $script:Sections) is exercised by hand against the hosts.
#
# This file dot-sources the checked script, which declares `#Requires -Version 7` - relaunch under
# a real pwsh up front.
if ($PSVersionTable.PSVersion.Major -lt 7) {
    $pwsh7 = Get-Command pwsh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $pwsh7) {
        Write-Host "::error::pwsh (PowerShell 7) was not found on PATH - scripts/ci-host-diagnose.ps1 requires it (#Requires -Version 7, gate-canon.md Rule 1) and this test file cannot prove anything about it without pwsh 7 to run it under (skill dev-process 1.4)." -ForegroundColor Red
        exit 1
    }
    $proc = Start-Process -FilePath $pwsh7.Source -ArgumentList @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $PSCommandPath) -NoNewWindow -PassThru -Wait
    exit $proc.ExitCode
}

if (-not $env:ANWISA_PESTER_SELFRUN) {
    . (Join-Path $PSScriptRoot "helpers\invoke-pester-selfrun.ps1")
    Invoke-PesterSelfRunOrExit -ScriptPath $PSCommandPath
}

Describe "ci-host-diagnose.ps1" {

    BeforeAll {
        $script:CheckScript = Join-Path (Split-Path -Parent $PSScriptRoot) "ci-host-diagnose.ps1"

        # Dot-sourced with no arguments - Invoke-CiHostDiagnoseMain is called directly by every
        # scenario below.
        . $script:CheckScript
    }

    Context "host addressing: SSH aliases only" {
        It "defaults to both aliases, in order, one transport call per alias" {
            $script:invokedAliases = [System.Collections.Generic.List[string]]::new()
            $invoker = { param($alias, $cmd, $timeout) $script:invokedAliases.Add($alias); @{ ExitCode = 0; Output = "" } }
            $null = Invoke-CiHostDiagnoseMain -Section "load" -ConnectTimeoutSec 5 -SshInvoker $invoker
            ($script:invokedAliases -join ',') | Should -Be 'anwisa-vps1,anwisa-vps2'
        }

        It "runs only the alias named by -HostAlias" {
            $script:invokedAliases = [System.Collections.Generic.List[string]]::new()
            $invoker = { param($alias, $cmd, $timeout) $script:invokedAliases.Add($alias); @{ ExitCode = 0; Output = "" } }
            $null = Invoke-CiHostDiagnoseMain -Section "load" -HostAlias "anwisa-vps2" -ConnectTimeoutSec 5 -SshInvoker $invoker
            ($script:invokedAliases -join ',') | Should -Be 'anwisa-vps2'
        }

        It "rejects a host that is not one of the two aliases, such as an address" {
            $invoker = { param($alias, $cmd, $timeout) @{ ExitCode = 0; Output = "" } }
            { Invoke-CiHostDiagnoseMain -Section "load" -HostAlias "203.0.113.10" -SshInvoker $invoker } | Should -Throw
            { Invoke-CiHostDiagnoseMain -Section "load" -HostAlias "anwisa-vps3" -SshInvoker $invoker } | Should -Throw
        }

        It "names the alias in each section header" {
            $invoker = { param($alias, $cmd, $timeout) @{ ExitCode = 0; Output = "" } }
            $output = Invoke-CiHostDiagnoseMain -Section "load" -HostAlias "anwisa-vps1" -ConnectTimeoutSec 5 -SshInvoker $invoker 6>&1 | Out-String
            $output | Should -Match "=== load \(anwisa-vps1\) ==="
        }

        It "reads no host config file and takes no address, port, user or key parameter" {
            $text = Get-Content -LiteralPath $script:CheckScript -Raw
            $text | Should -Not -Match 'ci-host[-0-9]*\.json'
            $params = (Get-Command $script:CheckScript).Parameters.Keys
            foreach ($forbidden in 'ConfigPath', 'KeyPath', 'Address', 'Port', 'User') {
                $params | Should -Not -Contain $forbidden
            }
        }

        It "the production transport passes the alias as the ssh destination with BatchMode" {
            $text = Get-Content -LiteralPath $script:CheckScript -Raw
            $text | Should -Match "'-o', 'BatchMode=yes'"
            $text | Should -Not -Match '@\$Address|\$User@'
        }

        It "masks IPv4 addresses in the printed output (ssh names the resolved address in its errors)" {
            $invoker = { param($alias, $cmd, $timeout) @{ ExitCode = 255; Output = "ssh: connect to host 203.0.113.77 port 2222: Connection refused" } }
            $output = Invoke-CiHostDiagnoseMain -Section "load" -HostAlias "anwisa-vps1" -ConnectTimeoutSec 5 -SshInvoker $invoker 6>&1 | Out-String
            $output | Should -Not -Match '203\.0\.113\.77'
            $output | Should -Match 'connect to host <ipv4> port <port>'
            $output | Should -Not -Match '2222'
        }

        It "leaves three-part version numbers alone" {
            Hide-Ipv4Address "runner 2.336.0 at 198.51.100.4." | Should -Be "runner 2.336.0 at <ipv4>."
        }

        It "masks an address inside a longer dotted run and in the dashed reverse-DNS form" {
            Hide-Ipv4Address "v1.203.0.113.5 and 203.0.113.5.1" | Should -Be "v<ipv4> and <ipv4>"
            Hide-Ipv4Address "host ip-203-0-113-5.example" | Should -Be "host ip-<ipv4>.example"
            Hide-Ipv4Address "on 2026-12-25 at 10:20" | Should -Be "on 2026-12-25 at 10:20"
        }

        It "masks the SSH user and port that ssh's own messages print" {
            $invoker = { param($alias, $cmd, $timeout) @{ ExitCode = 255; Output = "ops-user@203.0.113.77: Permission denied (publickey).`nssh: connect to host anwisa-vps1 port 2201: Connection timed out`nops-user@anwisa-vps1: Permission denied" } }
            $output = Invoke-CiHostDiagnoseMain -Section "load" -HostAlias "anwisa-vps1" -ConnectTimeoutSec 5 -SshInvoker $invoker 6>&1 | Out-String
            $output | Should -Not -Match 'ops-user'
            $output | Should -Not -Match '2201'
            $output | Should -Match '<user>@<ipv4>: Permission denied'
            $output | Should -Match 'connect to host anwisa-vps1 port <port>'
            $output | Should -Match '<user>@anwisa-vps1: Permission denied'
        }

        It "masks the SSH user before any host name in ssh's Permission denied and quoted forms" {
            # An alias whose HostName is a DNS name makes ssh print that name, not an address.
            $invoker = { param($alias, $cmd, $timeout) @{ ExitCode = 255; Output = "ops-user@example.com: Permission denied (publickey).`nops-user@ci-host: Permission denied (publickey,password).`nops-user@example.invalid's password:" } }
            $output = Invoke-CiHostDiagnoseMain -Section "load" -HostAlias "anwisa-vps1" -ConnectTimeoutSec 5 -SshInvoker $invoker 6>&1 | Out-String
            $output | Should -Not -Match 'ops-user'
            $output | Should -Match '<user>@example\.com: Permission denied \(publickey\)\.'
            $output | Should -Match '<user>@ci-host: Permission denied \(publickey,password\)\.'
            $output | Should -Match "<user>@example\.invalid's password:"
        }

        It "masks the port in ssh's bracketed [host]:port form" {
            # accept-new prints the first form on a host's first connection; -v prints the second.
            Hide-HostDetails "Warning: Permanently added '[203.0.113.7]:2222' (ED25519) to the list of known hosts." |
                Should -Be "Warning: Permanently added '[<ipv4>]:<port>' (ED25519) to the list of known hosts."
            Hide-HostDetails "Authenticated to example.com ([example.com]:2201) using `"publickey`"." |
                Should -Be "Authenticated to example.com ([example.com]:<port>) using `"publickey`"."
        }

        It "leaves words ending in 'port' and systemd's per-user unit alone" {
            # systemd names each user's manager unit user@<uid>.service; status and journal lines print it.
            $uid = 1000
            $text = "Report 12 lines; Support 3 hosts`nCGroup: /user.slice/user-$uid.slice/user@$uid.service/init.scope`nuser@$uid.service: Deactivated successfully."
            Hide-HostDetails $text | Should -Be $text
        }
    }

    Context "happy path (one section)" {
        It "runs the requested section, prints its output, and exits 0" {
            $invoker = { param($alias, $cmd, $timeout) @{ ExitCode = 0; Output = "load average: 1.0" } }
            $output = Invoke-CiHostDiagnoseMain -Section "load" -HostAlias "anwisa-vps1" -ConnectTimeoutSec 5 -SshInvoker $invoker 6>&1 | Out-String
            $output | Should -Match "load average: 1.0"
            $output | Should -Match "=== load"
        }

        It "passes the section's own fixed remote command to the invoker unchanged (no free-text injection point)" {
            $script:capturedCommand = $null
            $invoker = { param($alias, $cmd, $timeout) $script:capturedCommand = $cmd; @{ ExitCode = 0; Output = "" } }
            $null = Invoke-CiHostDiagnoseMain -Section "processes" -HostAlias "anwisa-vps1" -ConnectTimeoutSec 5 -SshInvoker $invoker
            $script:capturedCommand | Should -Be $script:Sections['processes']
            $script:capturedCommand | Should -Not -Match "rm -rf|systemctl restart|kill "
        }
    }

    Context "'all' runs every fixed section" {
        It "invokes the transport once per section and host" {
            $script:invokedSections = [System.Collections.Generic.List[string]]::new()
            $sectionsRef = $script:Sections
            $invoker = {
                param($alias, $cmd, $timeout)
                $name = ($sectionsRef.GetEnumerator() | Where-Object { $_.Value -eq $cmd } | Select-Object -First 1).Key
                $script:invokedSections.Add("$alias/$name")
                @{ ExitCode = 0; Output = "" }
            }
            $null = Invoke-CiHostDiagnoseMain -Section "all" -ConnectTimeoutSec 5 -SshInvoker $invoker
            $script:invokedSections.Count | Should -Be ($script:Sections.Count * 2)
            foreach ($alias in 'anwisa-vps1', 'anwisa-vps2') {
                foreach ($name in $script:Sections.Keys) {
                    $script:invokedSections | Should -Contain "$alias/$name"
                }
            }
        }
    }

    Context "transport failure (advisory-only, never a thrown gate failure)" {
        It "flags a non-zero ssh exit code but still returns 0" {
            $invoker = { param($alias, $cmd, $timeout) @{ ExitCode = 255; Output = "ssh: Could not resolve hostname anwisa-vps1" } }
            $output = Invoke-CiHostDiagnoseMain -Section "load" -HostAlias "anwisa-vps1" -ConnectTimeoutSec 5 -SshInvoker $invoker 6>&1 | Out-String
            $output | Should -Match "!!.*255.*anwisa-vps1"
        }

        It "returns exit code 0 even when every section's transport fails" {
            $invoker = { param($alias, $cmd, $timeout) @{ ExitCode = 255; Output = "" } }
            $exitCode = Invoke-CiHostDiagnoseMain -Section "all" -ConnectTimeoutSec 5 -SshInvoker $invoker
            $exitCode | Should -Be 0
        }

        It "reports SKIPPED and returns 0 when the transport itself throws" {
            $invoker = { param($alias, $cmd, $timeout) throw "transport broke for 192.0.2.9" }
            $output = Invoke-CiHostDiagnoseMain -Section "load" -HostAlias "anwisa-vps1" -ConnectTimeoutSec 5 -SshInvoker $invoker 6>&1 | Out-String
            $output | Should -Match "SKIPPED"
            $output | Should -Not -Match '192\.0\.2\.9'
        }
    }

    Context "fixed section list matches docs/process/ci-host-ssh-access.md's permitted categories" {
        It "has exactly the five read-only categories, none else" {
            $script:Sections.Keys | Sort-Object | Should -Be @('load', 'logs', 'processes', 'runners', 'work-size')
        }

        It "none of the fixed remote commands contain an obviously mutating verb" {
            foreach ($entry in $script:Sections.GetEnumerator()) {
                $entry.Value | Should -Not -Match "systemctl (restart|stop|start|disable)|\brm \b|\bkill\b|config\.sh|apt-get|yum |chmod|chown"
            }
        }

        It "the doc names the same five categories" {
            $doc = Get-Content -LiteralPath (Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) "docs/process/ci-host-ssh-access.md") -Raw
            foreach ($name in $script:Sections.Keys) {
                $doc | Should -Match ("\*\*{0}\*\*" -f [regex]::Escape($name))
            }
        }
    }
}
