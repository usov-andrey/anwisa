# Pester regression for scripts/publish-scan.ps1 (AC-3, AC-4).
# Tests scanner behavior on clean trees, forbidden IPs, secrets, markers,
# high-entropy tokens, forbidden hostnames, and allowlist exemptions.

if ($PSVersionTable.PSVersion.Major -lt 7) {
    $pwsh7 = Get-Command pwsh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $pwsh7) {
        Write-Host "::error::pwsh (PowerShell 7) was not found on PATH - scripts/publish-scan.ps1 requires it (#Requires -Version 7, gate-canon.md Rule 1) and this test file cannot prove anything without pwsh 7 to run it under (skill dev-process 1.4)." -ForegroundColor Red
        exit 1
    }
    $proc = Start-Process -FilePath $pwsh7.Source -ArgumentList @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $PSCommandPath) -NoNewWindow -PassThru -Wait
    exit $proc.ExitCode
}

if (-not $env:ANWISA_PESTER_SELFRUN) {
    . (Join-Path $PSScriptRoot "helpers\invoke-pester-selfrun.ps1")
    Invoke-PesterSelfRunOrExit -ScriptPath $PSCommandPath
}

Describe "publish-scan.ps1" {
    BeforeAll {
        $script:ScanScript = Join-Path (Split-Path -Parent $PSScriptRoot) "publish-scan.ps1"
        $script:Utf8NoBom = [System.Text.UTF8Encoding]::new($false)
        $script:TestRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("publish-scan-test-" + [guid]::NewGuid().ToString("N"))
        New-Item -ItemType Directory -Force -Path $script:TestRoot | Out-Null
    }

    AfterAll {
        if (Test-Path -LiteralPath $script:TestRoot) {
            Remove-Item -LiteralPath $script:TestRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    Context "clean tree" {
        It "exits 0 and passes when no violations exist" {
            $fixtureDir = Join-Path $script:TestRoot "clean"
            New-Item -ItemType Directory -Force -Path $fixtureDir | Out-Null
            $dummyFile = Join-Path $fixtureDir "README.md"
            [System.IO.File]::WriteAllText($dummyFile, "# Clean project`n`nDocumentation without secrets.", $script:Utf8NoBom)

            $proc = Start-Process -FilePath "pwsh" -ArgumentList @("-NoProfile", "-File", $script:ScanScript, "-Root", $fixtureDir) -NoNewWindow -PassThru -Wait
            $proc.ExitCode | Should -Be 0
        }
    }

    Context "forbidden IP addresses" {
        It "detects an unallowed IPv4 address and exits 1" {
            $fixtureDir = Join-Path $script:TestRoot "bad-ip"
            New-Item -ItemType Directory -Force -Path $fixtureDir | Out-Null
            $file = Join-Path $fixtureDir "config.txt"
            # 198.18.0.1 is RFC 2544 benchmarking space: never routed, never a real host,
            # and deliberately outside manifest allowedNetworks so the scanner must reject it.
            [System.IO.File]::WriteAllText($file, "connect to 198.18.0.1 port 22", $script:Utf8NoBom)

            $proc = Start-Process -FilePath "pwsh" -ArgumentList @("-NoProfile", "-File", $script:ScanScript, "-Root", $fixtureDir) -NoNewWindow -PassThru -Wait
            $proc.ExitCode | Should -Be 1
        }

        It "allows loopback and the three documentation ranges" {
            $fixtureDir = Join-Path $script:TestRoot "allowed-ip"
            New-Item -ItemType Directory -Force -Path $fixtureDir | Out-Null
            $file = Join-Path $fixtureDir "doc.txt"
            [System.IO.File]::WriteAllText($file, "test 203.0.113.10 and 198.51.100.7 and 192.0.2.44 and 127.0.0.1", $script:Utf8NoBom)

            $proc = Start-Process -FilePath "pwsh" -ArgumentList @("-NoProfile", "-File", $script:ScanScript, "-Root", $fixtureDir) -NoNewWindow -PassThru -Wait
            $proc.ExitCode | Should -Be 0
        }

        It "rejects a private-network address: <Ip>" -ForEach @(
            @{ Ip = "10.20.30.40" }
            @{ Ip = "192.168.77.5" }
        ) {
            # A host reached over a private network is still a real host address, and the tree
            # names hosts only by SSH alias (scripts/vps/README.md).
            $fixtureDir = Join-Path $script:TestRoot ("private-ip-" + $Ip.Replace('.', '-'))
            New-Item -ItemType Directory -Force -Path $fixtureDir | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $fixtureDir "hosts.txt"), "HostName $Ip", $script:Utf8NoBom)

            $proc = Start-Process -FilePath "pwsh" -ArgumentList @("-NoProfile", "-File", $script:ScanScript, "-Root", $fixtureDir) -NoNewWindow -PassThru -Wait
            $proc.ExitCode | Should -Be 1
        }
    }

    Context "secret marker strings" {
        It "detects OPENSSH private key marker" {
            $fixtureDir = Join-Path $script:TestRoot "marker-ssh"
            New-Item -ItemType Directory -Force -Path $fixtureDir | Out-Null
            $file = Join-Path $fixtureDir "key.txt"
            [System.IO.File]::WriteAllText($file, "-----BEGIN OPENSSH PRIVATE KEY-----`nsomething`n-----END OPENSSH PRIVATE KEY-----", $script:Utf8NoBom)

            $proc = Start-Process -FilePath "pwsh" -ArgumentList @("-NoProfile", "-File", $script:ScanScript, "-Root", $fixtureDir) -NoNewWindow -PassThru -Wait
            $proc.ExitCode | Should -Be 1
        }

        It "detects GH_TOKEN= marker" {
            $fixtureDir = Join-Path $script:TestRoot "marker-ghtoken"
            New-Item -ItemType Directory -Force -Path $fixtureDir | Out-Null
            $file = Join-Path $fixtureDir "env.txt"
            [System.IO.File]::WriteAllText($file, "GH_TOKEN=ghp_fakeTokenValue12345", $script:Utf8NoBom)

            $proc = Start-Process -FilePath "pwsh" -ArgumentList @("-NoProfile", "-File", $script:ScanScript, "-Root", $fixtureDir) -NoNewWindow -PassThru -Wait
            $proc.ExitCode | Should -Be 1
        }
    }

    Context "forbidden hostnames and personal data" {
        It "detects .ru domain suffix" {
            $fixtureDir = Join-Path $script:TestRoot "forbidden-host"
            New-Item -ItemType Directory -Force -Path $fixtureDir | Out-Null
            $file = Join-Path $fixtureDir "hosts.txt"
            [System.IO.File]::WriteAllText($file, "server: internal-box.example.ru", $script:Utf8NoBom)

            $proc = Start-Process -FilePath "pwsh" -ArgumentList @("-NoProfile", "-File", $script:ScanScript, "-Root", $fixtureDir) -NoNewWindow -PassThru -Wait
            $proc.ExitCode | Should -Be 1
        }

        It "detects personal email address" {
            $fixtureDir = Join-Path $script:TestRoot "personal-email"
            New-Item -ItemType Directory -Force -Path $fixtureDir | Out-Null
            $file = Join-Path $fixtureDir "contact.md"
            [System.IO.File]::WriteAllText($file, "Contact me at personal_user@gmail.com for help.", $script:Utf8NoBom)

            $proc = Start-Process -FilePath "pwsh" -ArgumentList @("-NoProfile", "-File", $script:ScanScript, "-Root", $fixtureDir) -NoNewWindow -PassThru -Wait
            $proc.ExitCode | Should -Be 1
        }

        It "allows permitted emails like noreply@anthropic.com and example.com" {
            $fixtureDir = Join-Path $script:TestRoot "allowed-email"
            New-Item -ItemType Directory -Force -Path $fixtureDir | Out-Null
            $file = Join-Path $fixtureDir "contact.md"
            [System.IO.File]::WriteAllText($file, "Bot: noreply@anthropic.com or test@example.com or user@users.noreply.github.com", $script:Utf8NoBom)

            $proc = Start-Process -FilePath "pwsh" -ArgumentList @("-NoProfile", "-File", $script:ScanScript, "-Root", $fixtureDir) -NoNewWindow -PassThru -Wait
            $proc.ExitCode | Should -Be 0
        }
    }

    Context "value-scoped exceptions" {
        It "exempts only the declared literal, not every address in the same file" {
            # This is the property that lets fixture files carry a fake secret without
            # becoming blind spots. A file-wide exemption would have hidden the real CI
            # host address that the first version of this test file shipped.
            $fixtureDir = Join-Path $script:TestRoot "value-scoped"
            New-Item -ItemType Directory -Force -Path $fixtureDir | Out-Null
            $manifestPath = Join-Path $script:TestRoot "value-scoped-manifest.json"
            $manifest = @{
                allowedNetworks  = @("127.0.0.0/8")
                markerExceptions = @(
                    @{ pattern = "ipv4"; path = "sample.txt"; value = "198.18.0.1"; reason = "fixture" }
                )
            } | ConvertTo-Json -Depth 5
            [System.IO.File]::WriteAllText($manifestPath, $manifest, $script:Utf8NoBom)

            $file = Join-Path $fixtureDir "sample.txt"
            [System.IO.File]::WriteAllText($file, "allowed 198.18.0.1", $script:Utf8NoBom)
            $proc = Start-Process -FilePath "pwsh" -ArgumentList @("-NoProfile", "-File", $script:ScanScript, "-Root", $fixtureDir, "-ManifestPath", $manifestPath) -NoNewWindow -PassThru -Wait
            $proc.ExitCode | Should -Be 0

            [System.IO.File]::WriteAllText($file, "allowed 198.18.0.1 but also 198.18.0.2", $script:Utf8NoBom)
            $proc = Start-Process -FilePath "pwsh" -ArgumentList @("-NoProfile", "-File", $script:ScanScript, "-Root", $fixtureDir, "-ManifestPath", $manifestPath) -NoNewWindow -PassThru -Wait
            $proc.ExitCode | Should -Be 1
        }
    }

    Context "publication text in tracked files" {
        BeforeAll {
            $repo = Join-Path $script:TestRoot "publication-text"
            # The path of the one recorded bare-login exception in scripts/publish-scan.json.
            $allowedPath = "docs/decisions/ADR-011-client-repos-tracker-vs-code-hosting.md"
            $allowedFile = Join-Path $repo $allowedPath
            $notes = Join-Path $repo "notes.md"
            New-Item -ItemType Directory -Force -Path (Split-Path -Parent $allowedFile) | Out-Null
            [System.IO.File]::WriteAllText($allowedFile, '', $script:Utf8NoBom)
            [System.IO.File]::WriteAllText($notes, '', $script:Utf8NoBom)
            & git -C $repo init -q
            if ($LASTEXITCODE -ne 0) { throw "Could not initialize the tracked text fixture" }
            & git -C $repo add -- $allowedPath notes.md
            if ($LASTEXITCODE -ne 0) { throw "Could not stage the tracked text fixture" }

            function Invoke-PublicationTextScan([string]$Text, [string]$AllowedPathText = '') {
                [System.IO.File]::WriteAllText($notes, $Text, $script:Utf8NoBom)
                [System.IO.File]::WriteAllText($allowedFile, $AllowedPathText, $script:Utf8NoBom)
                $output = & pwsh -NoProfile -File $script:ScanScript -Root $repo -TrackedOnly | Out-String
                return [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = $output }
            }
        }

        # Construct the characters the source-language and platform-name gates forbid in this file.
        It "reports <Label> as <Rule> on a planted line" -ForEach @(
            @{ Label = 'reviewer login'; Rule = 'owner-login'; Value = 'ANDUSOV' }
            @{ Label = 'GitHub login'; Rule = 'owner-login'; Value = 'USOV-ANDREY' }
            @{ Label = 'Cyrillic letter'; Rule = 'cyrillic-text'; Value = "`u{0416}" }
            @{ Label = 'supplementary Cyrillic letter'; Rule = 'cyrillic-text'; Value = "`u{1E030}" }
            @{ Label = 'dotted date attribution'; Rule = 'owner-quote'; Value = 'Owner, 21.11.2099' }
            @{ Label = 'ISO date attribution'; Rule = 'owner-quote'; Value = 'Owner, 2099-11-21' }
            @{ Label = 'verbal attribution'; Rule = 'owner-quote'; Value = 'owner said' }
            @{ Label = 'editor term'; Rule = 'platform-term'; Value = 'Studio' }
            @{ Label = 'platform term'; Rule = 'platform-term'; Value = "`u{52}OBLOX" }
        ) {
            $r = Invoke-PublicationTextScan "Planted text: $Value."
            $r.ExitCode | Should -Be 1 -Because $r.Output
            $r.Output | Should -Match ([regex]::Escape("[notes.md] Forbidden text ($Rule): $Value"))
        }

        It "allows the public repository slug in any path as <Label>" -ForEach @(
            @{ Label = 'a bare slug'; Text = 'Source: usov-andrey/anwisa' }
            @{ Label = 'a clone URL'; Text = 'git clone https://github.com/usov-andrey/anwisa.git here' }
            @{ Label = 'a link into the repository'; Text = 'https://github.com/usov-andrey/anwisa/security/advisories/new' }
            @{ Label = 'the end of a sentence'; Text = 'Development happens in usov-andrey/anwisa.' }
        ) {
            $r = Invoke-PublicationTextScan $Text
            $r.ExitCode | Should -Be 0 -Because $r.Output
            $r.Output | Should -Match '0 findings'
        }

        It "reports the bare owner login next to the allowed slug, except at the recorded path" {
            $slug = 'usov-andrey/anwisa'
            $login = $slug.Split('/')[0]
            $r = Invoke-PublicationTextScan "$slug by $login" "$slug by $login"
            $r.ExitCode | Should -Be 1 -Because $r.Output
            $r.Output | Should -Match '1 issue\(s\)'
            $r.Output | Should -Match ([regex]::Escape("[notes.md] Forbidden text (owner-login): $login"))
        }

        # Built from parts: this file is itself scanned.
        It "reports a longer slug that ends in <Suffix>" -ForEach @(
            @{ Suffix = '-x' }, @{ Suffix = '_x' }, @{ Suffix = '.x' }, @{ Suffix = 'x' }, @{ Suffix = '.git-x' }
        ) {
            $slug = 'usov-andrey/anwisa'
            $r = Invoke-PublicationTextScan "Source: $slug$Suffix"
            $r.ExitCode | Should -Be 1 -Because $r.Output
            $r.Output | Should -Match ([regex]::Escape("[notes.md] Forbidden text (owner-login): $($slug.Split('/')[0])"))
        }

        It "rejects an exception that has no reason" {
            $manifestPath = Join-Path $script:TestRoot "unreasoned-exception.json"
            $manifest = @{
                textRules = @(@{ name = 'example-word'; pattern = 'planted' })
                markerExceptions = @(@{ pattern = 'example-word'; path = 'notes.md'; value = 'planted' })
            } | ConvertTo-Json -Depth 5
            [System.IO.File]::WriteAllText($manifestPath, $manifest, $script:Utf8NoBom)

            $output = & pwsh -NoProfile -File $script:ScanScript -Root $repo -TrackedOnly -ManifestPath $manifestPath | Out-String
            $LASTEXITCODE | Should -Be 2
            $output | Should -Match 'must name a matched value and a reason'
        }
    }

    Context "owner-specific content" {
        BeforeAll {
            # A config of its own: the private slug is invented, listed only by its hash, the
            # same way scripts/publish-scan.json lists the real ones.
            $sha = [System.Security.Cryptography.SHA256]::Create()
            $hash = [System.Convert]::ToHexString($sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes('example-owner/private-game'))).ToLowerInvariant()
            $script:OwnerManifest = Join-Path $script:TestRoot "owner-manifest.json"
            $manifest = @{
                allowedNetworks         = @("127.0.0.0/8", "192.0.2.0/24")
                privateRepositoryHashes = @($hash)
                homePathPlaceholders    = @("user")
            } | ConvertTo-Json -Depth 5
            [System.IO.File]::WriteAllText($script:OwnerManifest, $manifest, $script:Utf8NoBom)

            function Invoke-OwnerScan([string]$Name, [string]$FileName, [string]$Text) {
                $dir = Join-Path $script:TestRoot $Name
                New-Item -ItemType Directory -Force -Path $dir | Out-Null
                [System.IO.File]::WriteAllText((Join-Path $dir $FileName), $Text, $script:Utf8NoBom)
                $out = Join-Path $script:TestRoot "$Name.out"
                $proc = Start-Process -FilePath "pwsh" -ArgumentList @("-NoProfile", "-File", $script:ScanScript, "-Root", $dir, "-ManifestPath", $script:OwnerManifest) -NoNewWindow -PassThru -Wait -RedirectStandardOutput $out
                return [pscustomobject]@{ ExitCode = $proc.ExitCode; Output = (Get-Content -LiteralPath $out -Raw) }
            }
        }

        It "is red on a planted home path with a real user name, on every OS shape" {
            foreach ($path in @('/Users/someone/notes.md', '/home/someone/.ssh', 'C:\Users\someone\AppData', 'C:/Users/someone/x')) {
                $r = Invoke-OwnerScan "home-$([math]::Abs($path.GetHashCode()))" "doc.md" "Open $path first."
                $r.ExitCode | Should -Be 1 -Because $path
                $r.Output | Should -Match 'Home directory path found'
            }
        }

        It "accepts placeholder home paths" {
            $r = Invoke-OwnerScan "home-placeholder" "doc.md" 'Use /Users/user/x, /home/<you>/x, C:\Users\<you>\x, $HOME/x or %USERPROFILE%\x.'
            $r.ExitCode | Should -Be 0 -Because $r.Output
        }

        It "is red on the owner's workspace drive path in either slash style" {
            foreach ($path in @('D:\SD\personal', 'D:/SD/work', 'C:\\SD\\x')) {
                $r = Invoke-OwnerScan "owner-root-$([math]::Abs($path.GetHashCode()))" "hook.ps1" "# cwd was $path"
                $r.ExitCode | Should -Be 1 -Because $path
                $r.Output | Should -Match 'Owner workspace path found'
            }
        }

        It "is red on a VPS address" {
            $r = Invoke-OwnerScan "vps" "ci-host.json" '{ "address": "198.18.7.7", "sshUser": "deploy" }'
            $r.ExitCode | Should -Be 1
            $r.Output | Should -Match 'Forbidden IPv4 address found: 198\.18\.7\.7'
        }

        It "is red on a private repository slug outside a History section, green inside it" {
            $outside = "# Tool`n`nCloned from https://github.com/Example-Owner/private-game.git for tests.`n"
            $r = Invoke-OwnerScan "slug-out" "README.md" $outside
            $r.ExitCode | Should -Be 1
            $r.Output | Should -Match 'Private repository slug found outside a History section: Example-Owner/private-game'

            $r = Invoke-OwnerScan "slug-json" "factory.json" '{ "repo": "example-owner/private-game" }'
            $r.ExitCode | Should -Be 1 -Because "only Markdown has a History section"

            $inside = "# Tool`n`n## History`n`nExtracted from example-owner/private-game.`n`n### Earlier`n`nStill example-owner/private-game.`n`n## Usage`n`nNothing private here: example-owner/public-tool.`n"
            $r = Invoke-OwnerScan "slug-in" "README.md" $inside
            $r.ExitCode | Should -Be 0 -Because $r.Output

            $after = $inside + "Then example-owner/private-game again.`n"
            $r = Invoke-OwnerScan "slug-after" "README.md" $after
            $r.ExitCode | Should -Be 1 -Because "the History section ends at the next heading of its level"

            # A History heading inside a fenced example is not a section.
            $fenced = "# Tool`n`n{0}markdown`n## History`n{0}`n`nCloned from example-owner/private-game.`n" -f ('`' * 3)
            $r = Invoke-OwnerScan "slug-fenced" "README.md" $fenced
            $r.ExitCode | Should -Be 1 -Because "a fenced heading opens no History section"

            $fencedInside = "# Tool`n`n## History`n`n~~~`n## Usage`n~~~`n`nExtracted from example-owner/private-game.`n"
            $r = Invoke-OwnerScan "slug-fenced-in" "README.md" $fencedInside
            $r.ExitCode | Should -Be 0 -Because "a fenced heading closes no History section: $($r.Output)"

            $setextHistory = "# Tool`n`nHistory`n-------`n`nExtracted from example-owner/private-game.`n"
            $r = Invoke-OwnerScan "slug-setext-history" "README.md" $setextHistory
            $r.ExitCode | Should -Be 0 -Because "a Setext History heading opens a History section: $($r.Output)"
        }

        # CommonMark section boundaries: each of these ends or never opens
        # the History section, so the slug after it is outside History.
        It "is red on a private slug after an indented ATX heading closes History" {
            $doc = "## History`n`nOld note.`n`n  ## Usage`n`nexample-owner/private-game`n"
            $r = Invoke-OwnerScan "slug-indented-atx" "README.md" $doc
            $r.ExitCode | Should -Be 1 -Because "up to three spaces of indent still make a heading: $($r.Output)"
            $r.Output | Should -Match 'Private repository slug found outside a History section'
        }

        It "is red on a private slug after a Setext heading closes History" {
            $doc = "## History`n`nOld note.`n`nUsage`n-----`n`nexample-owner/private-game`n"
            $r = Invoke-OwnerScan "slug-setext-close" "README.md" $doc
            $r.ExitCode | Should -Be 1 -Because "Usage over dashes is a level-2 heading: $($r.Output)"
            $r.Output | Should -Match 'Private repository slug found outside a History section'
        }

        It "is red on a private slug under a heading titled History# that is not History" {
            $doc = "## History#`n`nexample-owner/private-game`n"
            $r = Invoke-OwnerScan "slug-history-hash" "README.md" $doc
            $r.ExitCode | Should -Be 1 -Because "a closing hash run needs whitespace before it: $($r.Output)"
            $r.Output | Should -Match 'Private repository slug found outside a History section'
        }

        # HTML in Markdown: a History line inside an HTML comment or a raw
        # HTML block is not a heading, so the slug after the block is outside History.
        It "is red on a private slug after a History line inside an HTML comment" {
            $doc = "# Tool`n`n<!--`n## History`n-->`n`nexample-owner/private-game`n"
            $r = Invoke-OwnerScan "slug-html-comment" "README.md" $doc
            $r.ExitCode | Should -Be 1 -Because "an HTML comment opens no History section: $($r.Output)"
            $r.Output | Should -Match 'Private repository slug found outside a History section'
        }

        It "is red on a private slug after a History line inside a raw HTML block" {
            $doc = "# Tool`n`n<pre>`n## History`n</pre>`n`nexample-owner/private-game`n"
            $r = Invoke-OwnerScan "slug-html-pre" "README.md" $doc
            $r.ExitCode | Should -Be 1 -Because "a raw HTML block opens no History section: $($r.Output)"
            $r.Output | Should -Match 'Private repository slug found outside a History section'
        }

        It "is red on a non-noreply e-mail and accepts noreply addresses" {
            $r = Invoke-OwnerScan "mail-bad" "AUTHORS" "Maintainer: jane.doe@mail.example.org"
            $r.ExitCode | Should -Be 1
            $r.Output | Should -Match 'Personal email address found: jane\.doe@mail\.example\.org'

            $r = Invoke-OwnerScan "mail-ok" "AUTHORS" "noreply@anthropic.com, no-reply@vendor.example.net, 1+bot@users.noreply.github.com"
            $r.ExitCode | Should -Be 0 -Because $r.Output
        }

        It "with -TrackedOnly skips the tracked manifest and untracked runtime state" {
            $repo = Join-Path $script:TestRoot "tracked"
            New-Item -ItemType Directory -Force -Path (Join-Path $repo ".state") | Out-Null
            New-Item -ItemType Directory -Force -Path (Join-Path $repo "rules") | Out-Null
            $manifestPath = Join-Path $repo "rules/publish-scan.json"
            $manifest = @{
                markerExceptions = @(@{ pattern = "ipv4"; path = "sample.txt"; value = "198.18.0.1" })
            } | ConvertTo-Json -Depth 5
            [System.IO.File]::WriteAllText($manifestPath, $manifest, $script:Utf8NoBom)
            & git -C $repo init -q
            [System.IO.File]::WriteAllText((Join-Path $repo "README.md"), "# Clean`n", $script:Utf8NoBom)
            [System.IO.File]::WriteAllText((Join-Path $repo ".gitignore"), ".state/`n", $script:Utf8NoBom)
            & git -C $repo add README.md .gitignore rules/publish-scan.json
            $LASTEXITCODE | Should -Be 0
            [System.IO.File]::WriteAllText((Join-Path $repo ".state/session.log"), "cwd D:\SD\personal", $script:Utf8NoBom)
            $scanArgs = @("-NoProfile", "-File", $script:ScanScript, "-Root", $repo, "-ManifestPath", $manifestPath, "-TrackedOnly")
            $proc = Start-Process -FilePath "pwsh" -ArgumentList $scanArgs -NoNewWindow -PassThru -Wait
            $proc.ExitCode | Should -Be 0

            [System.IO.File]::WriteAllText((Join-Path $repo ".hidden.md"), "cwd D:\SD\personal", $script:Utf8NoBom)
            & git -C $repo add .hidden.md
            $proc = Start-Process -FilePath "pwsh" -ArgumentList $scanArgs -NoNewWindow -PassThru -Wait
            $proc.ExitCode | Should -Be 1 -Because "a tracked dot-file is part of the published tree"
        }
    }
}
