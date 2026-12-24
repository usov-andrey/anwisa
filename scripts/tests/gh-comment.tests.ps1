# Pester regression for scripts/gh-comment.ps1: a `gh` call that exits 0 is not
# evidence that the published content is correct. The concrete incident: restoring a lost
# review verdict via `gh api repos/.../issues/PR/comments -f body=@path.md` posted
# the literal path string as the comment body - `-f`/`--raw-field` never expands `@file`, only
# `-F`/`--field` does. The call succeeded, nothing turned red, and the corruption was found by
# accident a day later, when a coordinator happened to diff the API response against the
# intended text.
#
# This file REPLACES the previous scripts/tests/gh-comment.tests.ps1, which drove the real
# script as a child process against scripts/tests/helpers/fake-gh-comment.ps1/.cmd - migrated
# off that fake-gh PATH shim under gate-canon.md Rule 1 item 2 / Rule 2. Same
# displacement shape as scripts/tests/rule-answer-check.tests.ps1 (the migration's first
# tranche): `Mock Invoke-Gh` stands in for `gh`, the whole scenario runs in-process.
#
# Deviation from the old file's AC-3 "RED" case, noted here as well as in the PR that makes
# this change: the old case reproduced the `-f body=@file` defect directly against the fake
# `gh` binary, entirely bypassing gh-comment.ps1 - demonstrating a property of the REAL `gh`
# CLI's own argument parsing, not of anything this repo's code controls. With no fake `gh`
# binary left to invoke that way, this file proves the same point differently but no less
# directly: it asserts gh-comment.ps1 itself never constructs a `-f`/`-F` raw-field call at
# all (see "AC-3: gh-comment.ps1 never uses the ambiguous -f/-F form" below) - the structural
# guarantee that keeps that defect class from recurring through this script, which is what
# AC-2 point 1/3 actually require. The old file's other AC-3 case - gh-comment.ps1 refusing a
# post that round-trips wrong (AC-2 point 2) - is unchanged in substance below.
#
# What this file proves, per the task's acceptance criteria:
#   AC-2 point 1: scripts/gh-comment.ps1 has NO parameter that accepts literal comment text -
#       -BodyFile is the only way in, structurally, not by convention.
#   AC-2 point 2 (RFC-2's "main point"): after posting, the script reads the comment back
#       through the API and refuses (non-zero exit, not a warning) on any mismatch against the
#       source file.
#   AC-3: gh-comment.ps1's own Invoke-Gh calls always use `--body-file` (gh's dedicated
#       file-reading flag), never the ambiguous `-f`/`-F` raw-field form - the mechanism that
#       makes the incident's defect structurally unreachable through this script.

if (-not $env:ANWISA_PESTER_SELFRUN) {
    . (Join-Path $PSScriptRoot "helpers\invoke-pester-selfrun.ps1")
    Invoke-PesterSelfRunOrExit -ScriptPath $PSCommandPath
}

Describe "gh-comment.ps1 (Mock Invoke-Gh, no fake-gh PATH shim)" {

    BeforeAll {
        $script:CheckScript = Join-Path (Split-Path -Parent $PSScriptRoot) "gh-comment.ps1"
        $script:ScratchDir = Join-Path ([System.IO.Path]::GetTempPath()) "rfg-gh-comment-pester-$([guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Force -Path $script:ScratchDir | Out-Null

        # Dot-sourced with placeholder mandatory args, same reason roadmap-link-check.tests.ps1
        # dot-sources with -PRNumber 0: it only satisfies this file's own top-level
        # [Parameter(Mandatory)] binding for THIS dot-source statement, never actually read -
        # the bottom-of-file guard only runs the top-level call when the file is invoked as a
        # program. Every real scenario below calls Invoke-GhCommentMain directly.
        . $script:CheckScript -Number 0 -Kind issue -BodyFile (Join-Path $script:ScratchDir "unused.md")

        function script:New-ScratchPath([string]$name) { Join-Path $script:ScratchDir $name }

        function script:Write-BodyFile([string]$path, [string]$content) {
            [System.IO.File]::WriteAllText($path, $content, (New-Object System.Text.UTF8Encoding($false)))
        }

        # Builds "test kirillicy" (Cyrillic for "Cyrillic test") from raw Unicode code points
        # instead of literal Cyrillic characters in this file's own source - same reason (and
        # same construction) as the pre-migration file: the documented Windows PowerShell 5.1
        # pitfall where a non-ASCII .ps1 without a BOM can fail to parse.
        function script:Get-CyrillicSample {
            $codePoints = @(0x0442, 0x0435, 0x0441, 0x0442, 0x0020, 0x043A, 0x0438, 0x0440, 0x0438, 0x043B, 0x043B, 0x0438, 0x0446, 0x044B)
            return -join ($codePoints | ForEach-Object { [char]$_ })
        }
    }

    BeforeEach {
        # In-memory stand-in for the fake-gh JSON comment store: commentId -> body text, plus
        # switches the mock consults to reproduce the old fake-gh's -Corrupt/-WarnAfterUrl
        # behaviors.
        $script:CommentStore = @{}
        $script:NextCommentId = 9000
        $script:CorruptNextPost = $false
        $script:WarnAfterUrlNextPost = $false
        $script:LastPostArgs = $null

        Mock Invoke-Gh {
            param([string[]]$GhArgs)

            if (($GhArgs[0] -eq 'issue' -or $GhArgs[0] -eq 'pr') -and $GhArgs[1] -eq 'comment') {
                $script:LastPostArgs = $GhArgs
                $idx = [Array]::IndexOf($GhArgs, '--body-file')
                if ($idx -lt 0) { throw "test mock: gh $($GhArgs[0]) comment called without --body-file - $($GhArgs -join ' ')" }
                $bodyFilePath = $GhArgs[$idx + 1]
                $content = if (Test-Path -LiteralPath $bodyFilePath) { [System.IO.File]::ReadAllText($bodyFilePath, [System.Text.Encoding]::UTF8) } else { "" }
                if ($script:CorruptNextPost) {
                    # Simulates a post that silently round-trips WRONG - not something the
                    # client controls (a GitHub-side or transport-level corruption), which is
                    # exactly why gh-comment.ps1's read-back exists: a green `gh` exit code is
                    # not proof the published content matches.
                    $content = "CORRUPTED - published content does not match the source file"
                }
                $id = $script:NextCommentId
                $script:NextCommentId++
                $script:CommentStore[$id] = $content
                $repoArg = $GhArgs[$GhArgs.IndexOf('--repo') + 1]
                $numArg = $GhArgs[2]
                $url = "https://github.com/$repoArg/issues/$numArg#issuecomment-$id"
                $out = if ($script:WarnAfterUrlNextPost) { "$url`n::warning::a trailing deprecation notice printed after the URL" } else { $url }
                return [pscustomobject]@{ ExitCode = 0; Output = $out }
            }

            if ($GhArgs[0] -eq 'api' -and $GhArgs[1] -match 'issues/comments/(\d+)$') {
                $id = [int]$Matches[1]
                if ($script:CommentStore.ContainsKey($id)) {
                    $json = ([pscustomobject]@{ body = $script:CommentStore[$id] } | ConvertTo-Json -Depth 5 -Compress)
                    return [pscustomobject]@{ ExitCode = 0; Output = $json }
                }
                return [pscustomobject]@{ ExitCode = 1; Output = "comment not found" }
            }

            throw "unexpected gh invocation in this test: $($GhArgs -join ' ')"
        }
    }

    It "AC-3: gh-comment.ps1 never uses the ambiguous -f/-F form - it always posts via --body-file" {
        $file = New-ScratchPath "restore-pr125-round3.md"
        Write-BodyFile $file "Measured live on the target platform: two claims in the platform notes do not hold.`nRequesting changes before merge."

        $exitCode = Invoke-GhCommentMain -Number 125 -Kind "pr" -BodyFile $file -Repo "owner/repo"

        $exitCode | Should -Be 0
        $script:LastPostArgs | Should -Contain "--body-file"
        $script:LastPostArgs | Should -Not -Contain "-f"
        $script:LastPostArgs | Should -Not -Contain "-F"
    }

    It "AC-2 point 2 / AC-3 GREEN: gh-comment.ps1 refuses (not warns) when a post silently round-trips wrong" {
        $file = New-ScratchPath "restore-pr125-round3.md"
        Write-BodyFile $file "Measured live on the target platform: two claims in the platform notes do not hold.`nRequesting changes before merge."
        $script:CorruptNextPost = $true

        $out = & { $script:exitCodeCapture = Invoke-GhCommentMain -Number 125 -Kind "pr" -BodyFile $file -Repo "owner/repo" } 6>&1 | Out-String

        $script:exitCodeCapture | Should -Be 1
        $out | Should -Match "does NOT match"
        $out | Should -Match "issuecomment-"
    }

    It "AC-2 point 1: -BodyFile is the only way in - -Body is refused by name, never treated as text" {
        $file = New-ScratchPath "restore-pr125-round3.md"
        Write-BodyFile $file "content, never actually read - the -Body refusal fires first"

        $out = & { $script:exitCodeCapture = Invoke-GhCommentMain -Number 1 -Kind "issue" -Body "literal text" -BodyFile $file } 6>&1 | Out-String

        $script:exitCodeCapture | Should -Be 2
        $out | Should -Match "-Body is not accepted"
    }

    It "Happy path: -BodyFile posts correctly and the read-back verification passes" {
        $file = New-ScratchPath "digest.md"
        $content = "Coordinator digest for 2026-08-12.`n`n- PR #142 merged.`n- Issue #144 in progress."
        Write-BodyFile $file $content

        $out = & { $script:exitCodeCapture = Invoke-GhCommentMain -Number 42 -Kind "issue" -BodyFile $file -Repo "owner/repo" } 6>&1 | Out-String

        $script:exitCodeCapture | Should -Be 0
        $script:CommentStore.Count | Should -Be 1
        ($script:CommentStore.Values | Select-Object -First 1) | Should -Be $content
        $out | Should -Match "issuecomment-"
    }

    It "Happy path: -Kind pr uses gh pr comment, not gh issue comment" {
        $file = New-ScratchPath "pr-comment.md"
        Write-BodyFile $file "PR-level restoration comment, single line but real content."

        $exitCode = Invoke-GhCommentMain -Number 127 -Kind "pr" -BodyFile $file -Repo "owner/repo"

        $exitCode | Should -Be 0
        $script:LastPostArgs[0] | Should -Be "pr"
        $script:LastPostArgs[1] | Should -Be "comment"
    }

    It "Non-ASCII round trip: Cyrillic content (the actual use case) posts and verifies correctly" {
        $file = New-ScratchPath "cyrillic-restore.md"
        $content = "Restoration comment.`n" + (Get-CyrillicSample) + "`nDone."
        Write-BodyFile $file $content

        $exitCode = Invoke-GhCommentMain -Number 42 -Kind "issue" -BodyFile $file -Repo "owner/repo"

        $exitCode | Should -Be 0
        ($script:CommentStore.Values | Select-Object -First 1) | Should -Be $content
    }

    It "Robustness: a gh warning printed AFTER the comment URL does not break id extraction" {
        $file = New-ScratchPath "warn-after-url.md"
        $content = "Content posted despite a trailing gh warning line."
        Write-BodyFile $file $content
        $script:WarnAfterUrlNextPost = $true

        $exitCode = Invoke-GhCommentMain -Number 99 -Kind "issue" -BodyFile $file -Repo "owner/repo"

        $exitCode | Should -Be 0
        $script:CommentStore.Count | Should -Be 1
        ($script:CommentStore.Values | Select-Object -First 1) | Should -Be $content
    }

    It "Usage error: -BodyFile pointing at a nonexistent file is refused with a clear reason (exit 2, before any post)" {
        $missingPath = New-ScratchPath "does-not-exist.md"

        $out = & { $script:exitCodeCapture = Invoke-GhCommentMain -Number 1 -Kind "issue" -BodyFile $missingPath -Repo "owner/repo" } 6>&1 | Out-String

        $script:exitCodeCapture | Should -Be 2
        $out | Should -Match ([regex]::Escape((Split-Path -Leaf $missingPath)))
        $script:CommentStore.Count | Should -Be 0
    }

    It "Usage error: an empty -BodyFile is refused before posting (GitHub itself rejects an empty body)" {
        $emptyPath = New-ScratchPath "empty.md"
        Write-BodyFile $emptyPath ""

        $out = & { $script:exitCodeCapture = Invoke-GhCommentMain -Number 1 -Kind "issue" -BodyFile $emptyPath -Repo "owner/repo" } 6>&1 | Out-String

        $script:exitCodeCapture | Should -Be 2
        $out | Should -Match "empty"
        $script:CommentStore.Count | Should -Be 0
    }
}
