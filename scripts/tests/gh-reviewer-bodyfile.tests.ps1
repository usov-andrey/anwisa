# Pester regression for scripts/gh-reviewer.ps1's -Body/-BodyFile handling (migrated off the
# fake-gh PATH shim under gate-canon.md Rule 1 item 2 / Rule 2).
#
# This file REPLACES the previous scripts/tests/gh-reviewer-bodyfile.tests.ps1, which drove the
# real script as a child process against scripts/tests/helpers/fake-gh-reviewer.ps1/.cmd. See
# scripts/tests/gh-reviewer.tests.ps1's own header for the full displacement rationale (shared
# verbatim by all three gh-reviewer test files that migrate together in this same change) - not
# repeated here.
#
# What this file proves, per the acceptance criteria of the -Body/-BodyFile task:
#   AC-1: a -Body that names a file which actually exists on disk, on a single line, is
#         refused (not silently posted, not silently read either - the issue calls for picking
#         exactly one behavior, and refuse is the one picked).
#   AC-2: the explicit, unambiguous way to source a body from a file is a differently-named
#         parameter, -BodyFile - visible at the call site, not a convention someone has to know.
#
# Every case below is a straight port of the old harness file's own scenario (same fixture
# review file, same assertions) - only the mechanism changed, per this task's own boundary (do
# not change the check's logic - only the wiring around it moves). The old file's own
# $env:ANWISA_GH_REVIEWER_SCRIPT_OVERRIDE seam (AC-3: comparing the fixed script against an old
# copy to prove the regression test itself goes red on code before the fix) is not carried forward -
# it existed to point a real child process at an alternate script file; Invoke-GhReviewerMain is
# called directly here, in-process, so there is no separate "which script file" axis left to
# vary. AC-3 was a one-time historical proof at the time the fix shipped, not an
# ongoing property this suite re-checks on every run.

if (-not $env:ANWISA_PESTER_SELFRUN) {
    . (Join-Path $PSScriptRoot "helpers\invoke-pester-selfrun.ps1")
    Invoke-PesterSelfRunOrExit -ScriptPath $PSCommandPath
}

Describe "gh-reviewer.ps1 -Body/-BodyFile (Mock Invoke-Gh, no fake-gh PATH shim)" {

    BeforeAll {
        $script:SavedRepositoryInputs = $env:ANWISA_REPOSITORY_INPUTS
        $env:ANWISA_REPOSITORY_INPUTS = Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'examples/consumer/repository-inputs'
        $script:CheckScript = Join-Path (Split-Path -Parent $PSScriptRoot) "gh-reviewer.ps1"
        . $script:CheckScript -Action approve -Repo "owner/repo" -PR 0

        $script:ScratchDir = Join-Path ([System.IO.Path]::GetTempPath()) "rfg-gh-reviewer-bodyfile-scratch"
        New-Item -ItemType Directory -Force -Path $script:ScratchDir | Out-Null

        # Deliberately shaped like the real thing that broke: a genuine review file, sitting on
        # disk, containing real review prose.
        $script:ReviewFilePath = Join-Path $script:ScratchDir "review-127.md"
        $script:ReviewFileContent = "Measured live on the target platform: two claims in the platform notes do not hold.`nRequesting changes before merge.`n`nrfg-remediation: FIX_CODE"
        Set-Content -LiteralPath $script:ReviewFilePath -Value $script:ReviewFileContent -Encoding UTF8 -NoNewline
    }

    AfterAll {
        $env:ANWISA_REPOSITORY_INPUTS = $script:SavedRepositoryInputs
    }

    BeforeEach {
        $script:Reviews = [System.Collections.Generic.List[object]]::new()
        $script:HeadSha = "bodyfileheadsha00000000000000000000000"

        Mock Invoke-Gh {
            param([string[]]$GhArgs)

            if ($GhArgs[0] -eq "api" -and $GhArgs[1] -eq "user") {
                $bodyJson = ([pscustomobject]@{ login = "reviewer-login" }) | ConvertTo-Json -Compress
                return [pscustomobject]@{ ExitCode = 0; Output = "HTTP/2.0 200 OK`nContent-Type: application/json`n`n$bodyJson" }
            }

            if ($GhArgs[0] -eq "api" -and $GhArgs[1] -like "repos/*") {
                return [pscustomobject]@{ ExitCode = 0; Output = "{}" }
            }

            if ($GhArgs[0] -eq "api" -and $GhArgs[1] -eq "-X" -and $GhArgs[3] -like "repos/*/pulls/*/reviews") {
                # Approve now goes through the reviews API pinned to commit_id.
                $commitArg = @($GhArgs | Where-Object { $_ -like "commit_id=*" })[0]
                $bodyIdx = [array]::IndexOf($GhArgs, "-F")
                $body = if ($bodyIdx -ge 0) { "$(Get-Content -LiteralPath ($GhArgs[$bodyIdx + 1] -replace '^body=@','') -Raw -Encoding UTF8)" } else { "" }
                $script:Reviews.Add([pscustomobject]@{ Repo = $GhArgs[3].Split('/')[1..2] -join '/'; Verdict = "--approve"; Body = $body; CommitId = ($commitArg -replace '^commit_id=','') })
                return [pscustomobject]@{ ExitCode = 0; Output = "{}" }
            }

            if ($GhArgs[0] -eq "pr" -and $GhArgs[1] -eq "review") {
                $verdict = $null
                foreach ($v in @("--approve", "--request-changes", "--comment")) {
                    if ($GhArgs -contains $v) { $verdict = $v; break }
                }
                $bodyFileIdx = [array]::IndexOf($GhArgs, "--body-file")
                $body = if ($bodyFileIdx -ge 0) { "$(Get-Content -LiteralPath $GhArgs[$bodyFileIdx + 1] -Raw -Encoding UTF8)" } else { "" }
                $script:Reviews.Add([pscustomobject]@{ Verdict = $verdict; Body = $body })
                return [pscustomobject]@{ ExitCode = 0; Output = "https://example.invalid/owner/repo/pull/1#pullrequestreview-1" }
            }

            if ($GhArgs[0] -eq "pr" -and $GhArgs[1] -eq "view") {
                return [pscustomobject]@{ ExitCode = 0; Output = (@{closingIssuesReferences = @(); headRefOid = $script:HeadSha } | ConvertTo-Json -Compress) }
            }

            throw "unexpected gh invocation in this test: $($GhArgs -join ' ')"
        }
    }

    function script:New-ScratchPath([string]$name) {
        return Join-Path $script:ScratchDir $name
    }

    function script:New-ScratchSecretFile([string]$content = "GH_TOKEN=tok-bodyfile-suite") {
        $path = New-ScratchPath "secret-$([guid]::NewGuid().ToString('N')).env"
        [System.IO.File]::WriteAllText($path, $content, (New-Object System.Text.UTF8Encoding($false)))
        return $path
    }

    function script:Invoke-GhReviewerCaptured {
        param(
            [string]$Action = "approve",
            [string]$Body = "",
            [string]$BodyFile = "",
            [string]$SecretPath
        )
        $script:exitCodeCapture = $null
        $configDir = New-ScratchPath "cfg-$([guid]::NewGuid().ToString('N'))"
        $out = & {
            $script:exitCodeCapture = Invoke-GhReviewerMain -ReviewedSha $script:HeadSha -Action $Action -Repo "owner/repo" -PR 1 -Body $Body -BodyFile $BodyFile `
                -ExpectedLogin "reviewer-login" -WarnDays 14 -SecretPath $SecretPath -GhConfigDir $configDir -ReviewerAgent "someone"
        } *>&1 | Out-String
        return (($out -replace '\s+', ' ').Trim())
    }

    It "AC-1/AC-3: -Body pointing at an existing file is refused, not silently posted as text" {
        $secretPath = New-ScratchSecretFile

        $out = Invoke-GhReviewerCaptured -Action "request-changes" -Body $script:ReviewFilePath -SecretPath $secretPath

        $script:exitCodeCapture | Should -Not -Be 0
        $script:Reviews.Count | Should -Be 0
        $out | Should -Match "BodyFile"
        $out | Should -Match ([regex]::Escape((Split-Path -Leaf $script:ReviewFilePath)))
    }

    It "AC-2: -BodyFile actually reads the file's content as the review body" {
        $secretPath = New-ScratchSecretFile

        $out = Invoke-GhReviewerCaptured -Action "request-changes" -BodyFile $script:ReviewFilePath -SecretPath $secretPath

        $script:exitCodeCapture | Should -Be 0 -Because $out
        $script:Reviews.Count | Should -Be 1
        $script:Reviews[0].Body | Should -Match ([regex]::Escape("Measured live on the target platform"))
        $script:Reviews[0].Body | Should -Not -Match ([regex]::Escape($script:ReviewFilePath))
    }

    It "Usage error: -Body and -BodyFile together are rejected, not one silently winning" {
        $secretPath = New-ScratchSecretFile

        $out = Invoke-GhReviewerCaptured -Action "comment" -Body "literal text" -BodyFile $script:ReviewFilePath -SecretPath $secretPath

        $script:exitCodeCapture | Should -Be 2
        $out | Should -Match "mutually exclusive"
        $script:Reviews.Count | Should -Be 0
    }

    It "Usage error: -BodyFile pointing at a nonexistent file is refused with a clear reason" {
        $secretPath = New-ScratchSecretFile
        $missingPath = New-ScratchPath "does-not-exist-review.md"

        $out = Invoke-GhReviewerCaptured -Action "comment" -BodyFile $missingPath -SecretPath $secretPath

        $script:exitCodeCapture | Should -Be 2
        $out | Should -Match ([regex]::Escape((Split-Path -Leaf $missingPath)))
        # The refusal above was already asserted, but only by exit code - the
        # property that actually matters is that NOTHING was published. Asserted here for
        # -Action approve too, because approve is the case where a body is optional: a missing
        # -BodyFile must not degrade into "post a bare approve" just because approve tolerates
        # an empty body.
        $script:Reviews.Count | Should -Be 0

        $out = Invoke-GhReviewerCaptured -Action "approve" -BodyFile $missingPath -SecretPath $secretPath
        $script:exitCodeCapture | Should -Be 2
        $script:Reviews.Count | Should -Be 0
    }

    It "AC-2: an existing but EMPTY -BodyFile is refused, not posted as a content-free approve" {
        $secretPath = New-ScratchSecretFile
        $emptyPath = New-ScratchPath "empty-review-$([guid]::NewGuid().ToString('N')).md"
        Set-Content -LiteralPath $emptyPath -Value "" -Encoding UTF8 -NoNewline

        $out = Invoke-GhReviewerCaptured -Action "approve" -BodyFile $emptyPath -SecretPath $secretPath

        $script:exitCodeCapture | Should -Be 2
        $script:Reviews.Count | Should -Be 0
        $out | Should -Match "empty"
    }

    It "AC-2: a whitespace-only -BodyFile is refused the same way" {
        $secretPath = New-ScratchSecretFile
        $blankPath = New-ScratchPath "blank-review-$([guid]::NewGuid().ToString('N')).md"
        Set-Content -LiteralPath $blankPath -Value "   `r`n`t`r`n   " -Encoding UTF8 -NoNewline

        $out = Invoke-GhReviewerCaptured -Action "approve" -BodyFile $blankPath -SecretPath $secretPath

        $script:exitCodeCapture | Should -Be 2
        $script:Reviews.Count | Should -Be 0
        $out | Should -Match "empty"
    }

    # AC-3 of the stale-body guard. The body below is the shape of the real thing: a complete
    # round-2 CHANGES_REQUESTED verdict, sitting on disk at a path that EXISTS (the round-3 text
    # having been written elsewhere), handed to -Action approve. Every check before this guard
    # passed on it - the file exists, is non-empty, is not itself a path - and an APPROVED
    # review went out carrying a blocking finding as its text.
    It "AC-3: a stale previous-round CHANGES_REQUESTED body is refused under -Action approve, with nothing published" {
        $secretPath = New-ScratchSecretFile
        $stalePath = New-ScratchPath "stale-round2-$([guid]::NewGuid().ToString('N')).md"
        $staleBody = @"
## CHANGES_REQUESTED - one finding, everything else is clean

rfg-remediation: FIX_CODE

One test in this PR can force-kill an arbitrary process on the CI host.

``````yaml
schema: review-verdict-v1
issue: 1159
pr: 1160
head: 6c609b2
verdict: CHANGES_REQUESTED
``````
"@
        Set-Content -LiteralPath $stalePath -Value $staleBody -Encoding UTF8

        $out = Invoke-GhReviewerCaptured -Action "approve" -BodyFile $stalePath -SecretPath $secretPath

        $script:exitCodeCapture | Should -Not -Be 0
        $script:Reviews.Count | Should -Be 0
        $out | Should -Match "CHANGES_REQUESTED"
        $out | Should -Match ([regex]::Escape("-Action is 'approve'"))
    }

    It "AC-3: the mirror case - a body declaring APPROVE is refused under -Action request-changes" {
        $secretPath = New-ScratchSecretFile
        # Carries a valid rfg-remediation stamp on purpose, so the refusal under test cannot be
        # the pre-existing missing-stamp error wearing this test's name.
        $body = "## APPROVE - round 3`n`nrfg-remediation: FIX_CODE`n`nverdict: APPROVE"

        $out = Invoke-GhReviewerCaptured -Action "request-changes" -Body $body -SecretPath $secretPath

        $script:exitCodeCapture | Should -Not -Be 0
        $script:Reviews.Count | Should -Be 0
        $out | Should -Match ([regex]::Escape("-Action is 'request-changes'"))
    }

    It "No false positive: an approve body that QUOTES the superseded CHANGES_REQUESTED verdict still posts" {
        $secretPath = New-ScratchSecretFile
        # The real corrective round-3 shape: it declares its own APPROVE and also reproduces the
        # round-2 block it supersedes. A rule of "every declared verdict must match" would refuse
        # this legitimate body; the rule is "at least one must".
        $body = @"
## APPROVE - round 3, head ``0ba2cde``

The round-2 finding below is fixed.

Superseded round-2 block, quoted for the record:
verdict: CHANGES_REQUESTED

``````yaml
schema: review-verdict-v1
pr: 1160
verdict: APPROVE
``````
"@

        Invoke-GhReviewerCaptured -Action "approve" -Body $body -SecretPath $secretPath | Out-Null

        $script:exitCodeCapture | Should -Be 0
        $script:Reviews.Count | Should -Be 1
        $script:Reviews[0].Verdict | Should -Be "--approve"
    }

    # Verdict lines cloud reviewers actually wrote on two real PRs.
    # Each was refused with exit 2 because the whole rest of the line was read as the verdict.
    # The heads are shortened: a full 40-hex sha here is a pin the pin reachability check refuses.
    It "No false positive: a verdict line followed by prose posts: '<_>'" -ForEach @(
        'Verdict: approve at head 10edd95. The diff against main is one line.',
        '**Verdict: approve** at head `3a815d5`. This is an independent session.',
        '## Verdict: approve (head c281d63)',
        '**Verdict: approve**, bound to head 4f702ac.'
    ) {
        $secretPath = New-ScratchSecretFile

        Invoke-GhReviewerCaptured -Action "approve" -Body "<!-- marker -->`n$_`n`nAC-1: done." -SecretPath $secretPath | Out-Null

        $script:exitCodeCapture | Should -Be 0
        $script:Reviews.Count | Should -Be 1
    }

    It "The verdict-line parsing keeps the stale-body guard: a verdict line followed by prose that names the other verdict is still refused" {
        $secretPath = New-ScratchSecretFile

        $out = Invoke-GhReviewerCaptured -Action "approve" -Body "**Verdict: request-changes** at head ``abc1234``.`n`nrfg-remediation: FIX_CODE" -SecretPath $secretPath

        $script:exitCodeCapture | Should -Not -Be 0
        $script:Reviews.Count | Should -Be 0
        $out | Should -Match "REQUEST_CHANGES"
    }

    It "No false positive: a body with no 'verdict:' line at all is unaffected" {
        $secretPath = New-ScratchSecretFile

        Invoke-GhReviewerCaptured -Action "approve" -Body "LGTM - tests have real teeth." -SecretPath $secretPath | Out-Null

        $script:exitCodeCapture | Should -Be 0
        $script:Reviews.Count | Should -Be 1
    }

    It "Regression safety: ordinary literal review text (not a path to a real file) still goes through -Body untouched" {
        $secretPath = New-ScratchSecretFile
        $plainBody = "LGTM, nice test coverage on the bot AI edge case."

        Invoke-GhReviewerCaptured -Action "approve" -Body $plainBody -SecretPath $secretPath | Out-Null

        $script:exitCodeCapture | Should -Be 0
        $script:Reviews.Count | Should -Be 1
        $script:Reviews[0].Body | Should -Match ([regex]::Escape($plainBody))
    }

    It "Regression safety: multi-line body text that happens to start like a path is never refused" {
        $secretPath = New-ScratchSecretFile
        $multilineBody = "$($script:ReviewFilePath) is the file the OLD bug would have posted verbatim.`nThis message is not that bug - it is real review text spanning two lines."

        Invoke-GhReviewerCaptured -Action "comment" -Body $multilineBody -SecretPath $secretPath | Out-Null

        $script:exitCodeCapture | Should -Be 0
        $script:Reviews.Count | Should -Be 1
        $script:Reviews[0].Body | Should -Match ([regex]::Escape("real review text spanning two lines"))
    }
}
