# Pester regression for scripts/standalone-docs-check.ps1 (plan 3.1, O8). Fixtures are written
# to a temp directory and passed through the script's -Files parameter, so no git repository is
# needed except for the stale-entry case. References and quote marks are built at run time:
# this file is itself a tracked file the gate scans.

if ($PSVersionTable.PSVersion.Major -lt 7) {
    $pwsh7 = Get-Command pwsh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $pwsh7) {
        Write-Host "::error::pwsh (PowerShell 7) was not found on PATH - scripts/standalone-docs-check.ps1 requires it (#Requires -Version 7, gate-canon.md Rule 1) and this test file cannot prove anything without pwsh 7 to run it under (skill dev-process 1.4)." -ForegroundColor Red
        exit 1
    }
    $proc = Start-Process -FilePath $pwsh7.Source -ArgumentList @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $PSCommandPath) -NoNewWindow -PassThru -Wait
    exit $proc.ExitCode
}

if (-not $env:ANWISA_PESTER_SELFRUN) {
    . (Join-Path $PSScriptRoot "helpers\invoke-pester-selfrun.ps1")
    Invoke-PesterSelfRunOrExit -ScriptPath $PSCommandPath
}

Describe "standalone-docs-check.ps1" {
    BeforeAll {
        $script:RepoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
        $script:CheckScript = Join-Path $script:RepoRoot "scripts/standalone-docs-check.ps1"
        $script:Utf8NoBom = [System.Text.UTF8Encoding]::new($false)
        $script:TestRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("standalone-docs-test-" + [guid]::NewGuid().ToString("N"))
        New-Item -ItemType Directory -Force -Path $script:TestRoot | Out-Null

        $script:H = [string][char]35
        $script:Open = [string][char]0xAB
        $script:Close = [string][char]0xBB
        $script:PublicIssue = 'https://github.com/usov-andrey/anwisa/' + 'issues/' + '12'
        $script:PublicPull = 'https://github.com/usov-andrey/anwisa/' + 'pull/' + '34' + $script:H + 'issuecomment-56'
        $script:PrivateIssue = 'https://github.com/example-owner/example-private/' + 'issues/' + '320'
        $script:PrivateMilestone = 'https://github.com/example-owner/example-private/' + 'milestone/' + '10'
        $script:PublicMilestone = 'https://github.com/usov-andrey/anwisa/' + 'milestone/' + '3'

        function script:New-Fixture([string]$name, [hashtable]$files) {
            $root = Join-Path $script:TestRoot $name
            New-Item -ItemType Directory -Force -Path $root | Out-Null
            foreach ($rel in $files.Keys) {
                $full = Join-Path $root $rel
                New-Item -ItemType Directory -Force -Path (Split-Path -Parent $full) | Out-Null
                [System.IO.File]::WriteAllText($full, [string]$files[$rel], $script:Utf8NoBom)
            }
            return $root
        }

        # Runs the real script as a child process; returns its exit code and combined output.
        function script:Invoke-Check([string]$root, [string[]]$files, [string]$checkScript = $script:CheckScript) {
            $out = Join-Path $script:TestRoot ("out-" + [guid]::NewGuid().ToString("N") + ".txt")
            $err = "$out.err"
            $argList = @("-NoProfile", "-File", $checkScript, "-RepoRoot", $root)
            if ($files -and $files.Count -gt 0) { $argList += @("-Files", ($files -join ',')) }
            $proc = Start-Process -FilePath "pwsh" -ArgumentList $argList -NoNewWindow -PassThru -Wait `
                -RedirectStandardOutput $out -RedirectStandardError $err
            $text = [string](Get-Content -LiteralPath $out -Raw -ErrorAction SilentlyContinue) + [string](Get-Content -LiteralPath $err -Raw -ErrorAction SilentlyContinue)
            return [pscustomobject]@{ ExitCode = $proc.ExitCode; Output = $text }
        }
    }

    AfterAll {
        if (Test-Path -LiteralPath $script:TestRoot) {
            Remove-Item -LiteralPath $script:TestRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    Context "tracker references are red in every file type" {
        It "reports a bare issue number with file, line and the reference" {
            $root = New-Fixture "bare" @{ "script.ps1" = "`$x = 1`n# Added for $($script:H)1234.`n" }
            $r = Invoke-Check $root @("script.ps1")
            $r.ExitCode | Should -Be 1
            $r.Output | Should -Match ('script\.ps1:2 \[' + $script:H + '1234\]')
            $r.Output | Should -Match 'Tracker references or quote marks: 1 line'
        }

        It "scans Markdown, JSON, YAML, Python and shell files" {
            $names = @("doc.md", "data.json", "ci.yml", "tool.py", "hook.sh")
            $files = @{}
            foreach ($n in $names) { $files[$n] = "line one`nsee $($script:H)77`n" }
            $root = New-Fixture "file-types" $files
            $r = Invoke-Check $root $names
            $r.ExitCode | Should -Be 1
            foreach ($n in $names) { $r.Output | Should -Match ([regex]::Escape($n) + ':2') }
            $r.Output | Should -Match 'Tracker references or quote marks: 5 line'
        }

        It "reports repository-prefixed references, private tracker URLs and pull paths" {
            $root = New-Fixture "forms" @{
                "a.md" = "example sample$($script:H)614 was red`n"
                "b.md" = "[the issue]($script:PrivateIssue)`n"
                "c.md" = "/repos/o/r/" + "pull" + "/9 in a test`n"
            }
            $r = Invoke-Check $root @("a.md", "b.md", "c.md")
            $r.ExitCode | Should -Be 1
            $r.Output | Should -Match ('a\.md:1 \[' + $script:H + '614\]')
            $r.Output | Should -Match ('b\.md:1 \[' + 'issues' + '/320\]')
            $r.Output | Should -Match ('c\.md:1 \[' + 'pull' + '/9\]')
        }

        It "reports a milestone link in a document like an issue link, web and API forms" {
            $root = New-Fixture "milestone" @{
                "ROADMAP.md" = "| Milestone | Purpose |`n|---|---|`n| [3.0]($script:PrivateMilestone) | Done |`n"
                "api.md"     = "/repos/o/r/" + "milestones" + "/4 in a script`n"
            }
            $r = Invoke-Check $root @("ROADMAP.md", "api.md")
            $r.ExitCode | Should -Be 1
            $r.Output | Should -Match ('ROADMAP\.md:3 \[' + 'milestone' + '/10\]')
            $r.Output | Should -Match ('api\.md:1 \[' + 'milestones' + '/4\]')
            $r.Output | Should -Match 'Tracker references or quote marks: 2 line'
        }

        It "does not let a public link hide a second, private reference on the same line" {
            $root = New-Fixture "mixed" @{ "mixed.md" = "Moved to $script:PublicIssue from $($script:H)3689.`n" }
            $r = Invoke-Check $root @("mixed.md")
            $r.ExitCode | Should -Be 1
            $r.Output | Should -Match ('mixed\.md:1 \[' + $script:H + '3689\]')
        }
    }

    Context "what is not a tracker reference" {
        It "passes public repository links, character references, placeholders and anchors" {
            $root = New-Fixture "not-references" @{ "ok.md" = (@(
                        "Filed as [an issue]($script:PublicIssue); discussed in $script:PublicPull.",
                        "Planned in [a milestone]($script:PublicMilestone); premilestone/5 is a word.",
                        "An HTML quote is &$($script:H)34; in markup.",
                        "Write the closing keyword as Closes $($script:H)N or Closes $($script:H)<number>.",
                        "See [the line](scripts/verify.ps1$($script:H)L42) and [a section](README.md$($script:H)history).",
                        "The C$($script:H) language; prefix/issues-list and repull/x are words."
                    ) -join "`n") }
            $r = Invoke-Check $root @("ok.md")
            $r.ExitCode | Should -Be 0 -Because $r.Output
            $r.Output | Should -Match 'ok: no tracker references or quote marks'
        }

        It "skips binary files, by extension and by a NUL byte" {
            $root = New-Fixture "binary" @{ "clean.md" = "plain text`n" }
            $refBytes = [System.Text.Encoding]::UTF8.GetBytes("see $($script:H)99")
            [System.IO.File]::WriteAllBytes((Join-Path $root "image.png"), $refBytes)
            [System.IO.File]::WriteAllBytes((Join-Path $root "blob.dat"), ([byte[]](0, 1, 2) + $refBytes))
            $r = Invoke-Check $root @("image.png", "blob.dat", "clean.md")
            $r.ExitCode | Should -Be 0 -Because $r.Output
        }
    }

    Context "owner quotes" {
        It "is red on a guillemet quote outside docs/decisions/ and green inside it" {
            $root = New-Fixture "quotes" @{
                "docs/process/rule.md"        = "The owner said $($script:Open)do it now$($script:Close).`n"
                "docs/decisions/ADR-001-x.md" = "Owner, verbatim: $($script:Open)do it now$($script:Close).`n"
            }
            $outside = Invoke-Check $root @("docs/process/rule.md")
            $outside.ExitCode | Should -Be 1
            $outside.Output | Should -Match 'rule\.md:1 \[quote mark\]'
            $inside = Invoke-Check $root @("docs/decisions/ADR-001-x.md")
            $inside.ExitCode | Should -Be 0 -Because $inside.Output
        }

        It "still flags tracker references inside a decision record" {
            $root = New-Fixture "decision-refs" @{ "docs/decisions/ADR-002-y.md" = "Decided in $($script:H)1065.`n" }
            (Invoke-Check $root @("docs/decisions/ADR-002-y.md")).ExitCode | Should -Be 1
        }

        It "flags a single, unbalanced guillemet" {
            $root = New-Fixture "half-quote" @{ "note.md" = "closing mark only$($script:Close)`n" }
            (Invoke-Check $root @("note.md")).ExitCode | Should -Be 1
        }
    }

    Context "archive and allowlist" {
        BeforeAll {
            # The gate loads config next to its script, so copy the real entry point and helper.
            $gateRoot = New-Fixture "fixture-gate" @{
                "standalone-docs.json" = @'
{
  "archive": [
    {"path": "archived/", "why": "Fixture directory."},
    {"path": "history.md", "why": "Fixture file."}
  ],
  "allowlist": [
    {"path": "data.txt", "why": "Fixture data."}
  ]
}
'@
            }
            $gateLib = New-Item -ItemType Directory -Path (Join-Path $gateRoot "lib")
            Copy-Item -LiteralPath (Join-Path $script:RepoRoot "scripts/lib/gate-scan.ps1") -Destination $gateLib.FullName
            $script:FixtureCheckScript = Join-Path $gateRoot "standalone-docs-check.ps1"
            Copy-Item -LiteralPath $script:CheckScript -Destination $script:FixtureCheckScript
        }

        It "does not read archive paths, and an exact archive file covers no look-alike name" {
            $root = New-Fixture "archive" @{
                "archived/plan.md" = "Plan for $($script:H)12, owner: $($script:Open)yes$($script:Close)`n"
                "history.md"       = "See $($script:H)13`n"
                "history.md.bak"   = "See $($script:H)14`n"
                "clean.md"         = "plain text`n"
            }
            $archived = Invoke-Check $root @("archived/plan.md", "history.md", "clean.md") $script:FixtureCheckScript
            $archived.ExitCode | Should -Be 0 -Because $archived.Output
            $lookAlike = Invoke-Check $root @("history.md.bak", "clean.md") $script:FixtureCheckScript
            $lookAlike.ExitCode | Should -Be 1 -Because $lookAlike.Output
            $lookAlike.Output | Should -Match 'history\.md\.bak:1'
        }

        It "accepts references in an allowlisted data file and names its reason; a look-alike prefix is red" {
            $root = New-Fixture "allowlist" @{
                "tests/fixtures/pr-body-consumers/game/AGENTS.md.txt" = "Closes $($script:H)42`nin $script:PrivateMilestone`n"
                "tests/fixtures/pr-body-consumers-copy/AGENTS.md.txt" = "in $script:PrivateMilestone`n"
            }
            $allowed = Invoke-Check $root @("tests/fixtures/pr-body-consumers/game/AGENTS.md.txt")
            $allowed.ExitCode | Should -Be 0 -Because $allowed.Output
            $allowed.Output | Should -Match 'Allowlisted file\(s\) with references as data: 1'
            $allowed.Output | Should -Match 'pr-body-consumers/ - Synthetic consumer repositories'
            $copy = Invoke-Check $root @("tests/fixtures/pr-body-consumers-copy/AGENTS.md.txt")
            $copy.ExitCode | Should -Be 1
            $copy.Output | Should -Match ('AGENTS\.md\.txt:1 \[' + 'milestone' + '/10\]')
        }

        It "accepts the mocked routes and log lines of a Sortie patch but is red on a provenance comment in it" {
            $rel = "scripts/anwisa/mac/sortie-trusted-authors.patch"
            $data = @(
                "+		case `"/repos/owner/repo/" + "issues/" + "7/comments`":",
                "+	if !strings.Contains(logs.String(), `"ref=owner/repo$($script:H)7 id=12`") {"
            ) -join "`n"
            $clean = New-Fixture "patch-data" @{ $rel = "+// mac10: trusted authors only.`n$data`n" }
            $ok = Invoke-Check $clean @($rel)
            $ok.ExitCode | Should -Be 0 -Because $ok.Output
            $ok.Output | Should -Match 'Allowlisted file\(s\) with references as data: 1'

            $dirty = New-Fixture "patch-provenance" @{ $rel = "+// mac10 ($($script:H)3684): trusted authors only.`n$data`n" }
            $red = Invoke-Check $dirty @($rel)
            $red.ExitCode | Should -Be 1
            $red.Output | Should -Match ('sortie-trusted-authors\.patch:1 \[' + $script:H + '3684\]')
            $red.Output | Should -Match 'Tracker references or quote marks: 1 line'
        }

        It "does not let a data match on a line hide a second reference on it" {
            $rel = "scripts/anwisa/mac/sortie-trusted-authors.patch"
            $line = "+	mux.HandleFunc(`"/repos/owner/repo/" + "issues/" + "42`", h) // see $($script:H)3596"
            $root = New-Fixture "patch-mixed" @{ $rel = "$line`n" }
            $r = Invoke-Check $root @($rel)
            $r.ExitCode | Should -Be 1
            $r.Output | Should -Match ('sortie-trusted-authors\.patch:1 \[' + $script:H + '3596\]')
        }

        It "has no whole-file exemption for a Sortie patch" {
            $config = Get-Content -LiteralPath (Join-Path $script:RepoRoot "scripts/standalone-docs.json") -Raw | ConvertFrom-Json
            $whole = @(@($config.allowlist) | Where-Object { $_.path -like 'scripts/anwisa/*' -and @($_.data).Count -eq 0 })
            $whole.path | Should -BeNullOrEmpty
        }

        It "gives every allowlist entry a path and a reason" {
            $config = Get-Content -LiteralPath (Join-Path $script:RepoRoot "scripts/standalone-docs.json") -Raw | ConvertFrom-Json
            @($config.allowlist).Count | Should -BeGreaterThan 0
            $unexplained = @($config.allowlist | Where-Object { [string]::IsNullOrWhiteSpace($_.path) -or [string]::IsNullOrWhiteSpace($_.why) })
            $unexplained.Count | Should -Be 0
        }

        It "is red on stale entries in a full scan of a tree without the listed paths" {
            $root = New-Fixture "stale" @{ "readme.md" = "Plain text.`n" }
            & git -C $root init --quiet
            $LASTEXITCODE | Should -Be 0
            & git -C $root add readme.md
            $LASTEXITCODE | Should -Be 0
            $r = Invoke-Check $root @() $script:FixtureCheckScript
            $r.ExitCode | Should -Be 1
            $r.Output | Should -Match 'Stale list entr'
            $r.Output | Should -Match '(?m)^  archived/\r?$'
            $r.Output | Should -Match '(?m)^  history\.md\r?$'
            $r.Output | Should -Match '(?m)^  data\.txt\r?$'
        }
    }

    Context "the real tree" {
        It "passes, and every list entry is still in use" {
            $r = Invoke-Check $script:RepoRoot @()
            $r.ExitCode | Should -Be 0 -Because $r.Output
            $r.Output | Should -Not -Match 'Stale list entr'
        }
    }
}
