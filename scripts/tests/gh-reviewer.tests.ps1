# Pester regression for scripts/gh-reviewer.ps1 (migrated off the fake-gh PATH shim under
# gate-canon.md Rule 1 item 2 / Rule 2).
#
# This file REPLACES the previous scripts/tests/gh-reviewer.tests.ps1, which drove the real
# script as a child process against scripts/tests/helpers/fake-gh-reviewer.ps1/.cmd (a
# hand-written stand-in program selected via Get-TestShim/PATH, seeded through a JSON state
# file at $env:ANWISA_GH_REVIEWER_STATE). That mechanism is not touched here - gate-canon.md Rule 2
# is migration by displacement, one gate at a time. This file, scripts/tests/gh-reviewer-bodyfile.tests.ps1
# and scripts/tests/gh-reviewer-self-approval.tests.ps1 together displace the fake-gh-reviewer
# case entirely: `Mock Invoke-Gh` stands in for `gh` instead of a PATH shim + a real child
# `powershell.exe`/`pwsh` process, and every scenario runs in-process. Same shape as
# scripts/tests/pr-overlap-gate.tests.ps1 and scripts/tests/task-claim.tests.ps1.
#
# scripts/gh-reviewer.ps1 gained an in-process seam (Invoke-GhReviewerMain) in the same PR that
# adds this file - before that, all three gh-reviewer test files said so explicitly in their own
# headers ("no dot-sourceable main function, so there is no in-process seam to mock"). All three
# consumers of scripts/tests/helpers/fake-gh-reviewer.{ps1,cmd} migrate together so that triad
# can be deleted in the same change - migrating only some of them would leave the shim still
# required by whichever file was left behind.
#
# Every case below is a straight port of the old harness file's own scenario (same secret-file
# shapes, same assertions) - only the mechanism changed, per this task's own boundary (do not
# change the check's logic - only the wiring around it moves).
#
# AC-6 requires the single-line-file case specifically, because that is the exact
# shape that broke the manual procedure this script replaces (see gh-reviewer.ps1's own header
# comment): a reviewer.env with exactly one line made `Get-Content` (no -Raw) return a bare
# [string] instead of a 1-element array, and the old code's `-match` silently switched from
# array-filter semantics to scalar-boolean semantics as a result. "Single line" is covered
# both in isolation (a secret file with exactly one line, no trailing newline) and combined
# with the other edge cases (BOM, CRLF, quoted value, surrounding whitespace).
#
# What is deliberately NOT ported: the old file's own "GH_TOKEN reached gh only via the
# environment, never argv" and "every call used the isolated GH_CONFIG_DIR" scenarios. Both
# were proven from OUTSIDE the script, by a real child process's own diagnostic side-channel
# (fake-gh-reviewer's $env:ANWISA_GH_REVIEWER_DIAG) - the exact mechanism `Mock Invoke-Gh`
# displaces. Under a mock, gh-reviewer.ps1's own $env:GH_TOKEN/$env:GH_CONFIG_DIR assignments
# (immediately before Get-IdentityInfo, in the same function) are still exercised - a wrong
# secret file still produces a wrong Protect-Secret redaction target, which the token-redaction
# scenarios below still catch - but the specific claim "gh, as a distinct process, received the
# right environment" is no longer independently checkable at this level once gh itself is
# mocked out; it never was Invoke-GhReviewerMain's own logic to begin with; a defect there would
# have to reappear in the (real gh, real process) shape, not through this seam.

if (-not $env:ANWISA_PESTER_SELFRUN) {
    . (Join-Path $PSScriptRoot "helpers\invoke-pester-selfrun.ps1")
    Invoke-PesterSelfRunOrExit -ScriptPath $PSCommandPath
}

Describe "gh-reviewer.ps1 (Mock Invoke-Gh, no fake-gh PATH shim)" {

    BeforeAll {
        $env:ANWISA_REPOSITORY_INPUTS = Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'examples/consumer/repository-inputs'
        $script:CheckScript = Join-Path (Split-Path -Parent $PSScriptRoot) "gh-reviewer.ps1"

        # Dot-sourced, not invoked - the bottom-of-file `$MyInvocation.InvocationName -ne '.'`
        # guard only runs the top-level call when the file is invoked as a program. Every real
        # scenario below calls Invoke-GhReviewerMain directly with its own arguments.
        # -Action/-Repo/-PR satisfy the script's own Mandatory parameter binding at dot-source
        # time (parameter binding happens before the guard's body ever runs).
        . $script:CheckScript -Action approve -Repo "owner/repo" -PR 0

        function script:New-FakeIdentityResponse([string]$Login, [string]$ExpirationHeader) {
            $headerLines = @("HTTP/2.0 200 OK", "Content-Type: application/json; charset=utf-8")
            if ($ExpirationHeader) { $headerLines += "Github-Authentication-Token-Expiration: $ExpirationHeader" }
            $bodyJson = ([pscustomobject]@{ login = $Login }) | ConvertTo-Json -Compress
            return ($headerLines -join "`n") + "`n`n" + $bodyJson
        }
    }

    BeforeEach {
        $script:Reviews = [System.Collections.Generic.List[object]]::new()
        $script:UserExitCode = 0
        $script:Login = "reviewer-login"
        $script:ExpirationHeader = $null
        $script:AccessibleRepos = @("owner/repo")
        $script:EchoTokenInReview = $false
        $script:QuestionIssues = @{
            "77" = @{ state = "OPEN"; labels = @(@{ name = "type:process" }) }
            "78" = @{ state = "OPEN"; labels = @(@{ name = "status:next" }) }
            "79" = @{ state = "CLOSED"; labels = @(@{ name = "type:process" }) }
        }
        # The PR's current head, returned by the same `gh pr view` call
        # Get-ClaimHolderForPr already makes - used to build the rfg-review-head: stamp every
        # verdict now carries.
        $script:HeadSha = "abc123headshadefault0000000000000000000"

        Mock Invoke-Gh {
            param([string[]]$GhArgs)

            if ($GhArgs[0] -eq "api" -and $GhArgs[1] -eq "user") {
                if ($script:UserExitCode -ne 0) {
                    return [pscustomobject]@{ ExitCode = $script:UserExitCode; Output = "gh: Bad credentials" }
                }
                return [pscustomobject]@{ ExitCode = 0; Output = (New-FakeIdentityResponse -Login $script:Login -ExpirationHeader $script:ExpirationHeader) }
            }

            if ($GhArgs[0] -eq "api" -and $GhArgs[1] -like "repos/*") {
                $repo = $GhArgs[1].Substring("repos/".Length)
                if (@($script:AccessibleRepos) -contains $repo) {
                    return [pscustomobject]@{ ExitCode = 0; Output = "{}" }
                }
                return [pscustomobject]@{ ExitCode = 1; Output = "gh: 404 Not Found" }
            }

            if ($GhArgs[0] -eq "api" -and $GhArgs[1] -eq "-X" -and $GhArgs[3] -like "repos/*/pulls/*/reviews") {
                # The reviews API pins the event to a particular commit.
                $commitArg = @($GhArgs | Where-Object { $_ -like "commit_id=*" })[0]
                $event = @($GhArgs | Where-Object { $_ -like "event=*" })[0] -replace '^event=', ''
                $bodyIdx = [array]::IndexOf($GhArgs, "-F")
                $body = if ($bodyIdx -ge 0) { "$(Get-Content -LiteralPath ($GhArgs[$bodyIdx + 1] -replace '^body=@','') -Raw -Encoding UTF8)" } else { "" }
                $script:Reviews.Add([pscustomobject]@{ Repo = $GhArgs[3].Split('/')[1..2] -join '/'; Verdict = "--$($event.ToLowerInvariant())"; Body = $body; CommitId = ($commitArg -replace '^commit_id=','') })
                if ($script:EchoTokenInReview) { return [pscustomobject]@{ ExitCode = 0; Output = "{} (token was: $($env:GH_TOKEN))" } }
                return [pscustomobject]@{ ExitCode = 0; Output = "{}" }
            }

            if ($GhArgs[0] -eq "pr" -and $GhArgs[1] -eq "review") {
                $repoIdx = [array]::IndexOf($GhArgs, "--repo")
                $repo = if ($repoIdx -ge 0) { $GhArgs[$repoIdx + 1] } else { $null }
                $verdict = $null
                foreach ($v in @("--approve", "--request-changes", "--comment")) {
                    if ($GhArgs -contains $v) { $verdict = $v; break }
                }
                $bodyFileIdx = [array]::IndexOf($GhArgs, "--body-file")
                $body = if ($bodyFileIdx -ge 0) { "$(Get-Content -LiteralPath $GhArgs[$bodyFileIdx + 1] -Raw -Encoding UTF8)" } else { "" }

                $script:Reviews.Add([pscustomobject]@{ Repo = $repo; Verdict = $verdict; Body = $body })

                if ($script:EchoTokenInReview) {
                    return [pscustomobject]@{ ExitCode = 0; Output = "https://example.invalid/$repo/pull/1#pullrequestreview-1 (token was: $($env:GH_TOKEN))" }
                }
                return [pscustomobject]@{ ExitCode = 0; Output = "https://example.invalid/$repo/pull/1#pullrequestreview-1" }
            }

            if ($GhArgs[0] -eq "pr" -and $GhArgs[1] -eq "view") {
                # Get-ClaimHolderForPr's own lookup - called unconditionally for every -Action
                # (not just approve as before), so this now also feeds the
                # rfg-review-head: stamp every verdict carries. No linked issues in this file's
                # own scenarios (that lookup is scripts/tests/gh-reviewer-self-approval.tests.ps1's
                # own territory).
                return [pscustomobject]@{ ExitCode = 0; Output = (@{closingIssuesReferences = @(); headRefOid = $script:HeadSha } | ConvertTo-Json -Compress) }
            }

            if ($GhArgs[0] -eq "issue" -and $GhArgs[1] -eq "view") {
                $q = $script:QuestionIssues["$($GhArgs[2])"]
                if (-not $q) { return [pscustomobject]@{ ExitCode = 1; Output = "not found" } }
                return [pscustomobject]@{ ExitCode = 0; Output = ($q | ConvertTo-Json -Compress -Depth 4) }
            }

            throw "unexpected gh invocation in this test: $($GhArgs -join ' ')"
        }
    }

    function script:New-ScratchSecretFile([string]$Content, [bool]$WithBom = $false) {
        $path = Join-Path ([System.IO.Path]::GetTempPath()) "rfg-gh-reviewer-secret-$([guid]::NewGuid().ToString('N')).env"
        $encoding = New-Object System.Text.UTF8Encoding($WithBom)
        [System.IO.File]::WriteAllText($path, $Content, $encoding)
        return $path
    }

    function script:Invoke-GhReviewerCaptured {
        param(
            [string]$Action = "approve",
            [string]$Repo = "owner/repo",
            [int]$PR = 1,
            [string]$Body = "",
            [string]$ExpectedLogin = "reviewer-login",
            [int]$WarnDays = 14,
            [string]$SecretPath,
            [string]$ReviewerAgent = "someone-else",
            [switch]$PendingCiOnly,
            [switch]$CiRedFromMain,
            [string]$PendingEvidenceRun = "",
            [int]$QuestionIssue = 0
        )
        $script:exitCodeCapture = $null
        $configDir = Join-Path ([System.IO.Path]::GetTempPath()) "rfg-gh-reviewer-cfg-$([guid]::NewGuid().ToString('N'))"
        $out = & {
            $script:exitCodeCapture = Invoke-GhReviewerMain -ReviewedSha $script:HeadSha -Action $Action -Repo $Repo -PR $PR -Body $Body `
                -ExpectedLogin $ExpectedLogin -WarnDays $WarnDays -SecretPath $SecretPath -GhConfigDir $configDir `
                -ReviewerAgent $ReviewerAgent -PendingCiOnly:$PendingCiOnly -CiRedFromMain:$CiRedFromMain `
                -PendingEvidenceRun $PendingEvidenceRun -QuestionIssue $QuestionIssue
        } *>&1 | Out-String
        return (($out -replace '\s+', ' ').Trim())
    }

    Context "AC-1/AC-6: secret parsing survives every shape reviewer.env has actually taken" {

        $secretScenarios = @(
            @{ Name = "single line, no trailing newline (the exact shape that broke)"; Content = "GH_TOKEN=tok-single-line"; Token = "tok-single-line" }
            @{ Name = "single line with trailing CRLF"; Content = "GH_TOKEN=tok-crlf`r`n"; Token = "tok-crlf" }
            @{ Name = "single line with UTF-8 BOM"; Content = "GH_TOKEN=tok-bom"; Token = "tok-bom"; Bom = $true }
            @{ Name = "spaces around '=' and trailing spaces"; Content = "GH_TOKEN  =   tok-spaced   `r`n"; Token = "tok-spaced" }
            @{ Name = "double-quoted value"; Content = 'GH_TOKEN="tok-dquoted"'; Token = "tok-dquoted" }
            @{ Name = "single-quoted value"; Content = "GH_TOKEN='tok-squoted'"; Token = "tok-squoted" }
            @{ Name = "comment and blank lines before the real line, LF only"; Content = "# reviewer token`n`nGH_TOKEN=tok-multiline`n"; Token = "tok-multiline" }
            @{ Name = "trailing blank lines after the real line"; Content = "GH_TOKEN=tok-trailing-blanks`r`n`r`n`r`n"; Token = "tok-trailing-blanks" }
        )

        # -ForEach, not a plain `foreach ($scenario in $secretScenarios) { It ... }` - a plain
        # foreach shares ONE loop variable across every generated It block's closure, so by the
        # time Pester actually RUNS the tests (after discovery finishes building all of them),
        # every closure sees whatever $scenario happened to be last, not the value at the time
        # its own It was declared (found live while writing this file: every scenario read back
        # an empty secret file, because $scenario/$Content had already gone $null in every
        # closure by run time). -ForEach binds each hashtable's own keys fresh per test.
        It "parses OK and posts exactly one review: <Name>" -ForEach $secretScenarios {
            $secretPath = New-ScratchSecretFile -Content $Content -WithBom ([bool]$Bom)

            Invoke-GhReviewerCaptured -SecretPath $secretPath | Out-Null

            $script:exitCodeCapture | Should -Be 0
            $script:Reviews.Count | Should -Be 1
        }

        It "the token never appears in this script's own stdout/stderr: <Name>" -ForEach $secretScenarios {
            $secretPath = New-ScratchSecretFile -Content $Content -WithBom ([bool]$Bom)

            $out = Invoke-GhReviewerCaptured -SecretPath $secretPath

            $out | Should -Not -Match ([regex]::Escape($Token))
        }
    }

    Context "no built-in reviewer account" {
        It "refuses without -ExpectedLogin before any gh call (exit 2)" {
            $secretPath = New-ScratchSecretFile -Content "GH_TOKEN=tok-no-login"

            $out = Invoke-GhReviewerCaptured -SecretPath $secretPath -ExpectedLogin ""

            $script:exitCodeCapture | Should -Be 2
            $out | Should -Match "-ExpectedLogin is required"
            Should -Invoke Invoke-Gh -Times 0 -Exactly
            $script:Reviews.Count | Should -Be 0
        }
    }

    Context "-TokenFromEnv - the native-Actions reviewer's token seam" {

        AfterEach {
            Remove-Item Env:\GH_TOKEN -ErrorAction SilentlyContinue
            Remove-Item Env:\GH_CONFIG_DIR -ErrorAction SilentlyContinue
        }

        It "posts exactly one review using `$env:GH_TOKEN, with no -SecretPath at all" {
            $env:GH_TOKEN = "tok-from-actions-secret"
            $configDir = Join-Path ([System.IO.Path]::GetTempPath()) "rfg-cfg-env-$([guid]::NewGuid().ToString('N'))"

            $code = Invoke-GhReviewerMain -ReviewedSha $script:HeadSha -Action "approve" -Repo "owner/repo" -PR 1 -ExpectedLogin "reviewer-login" `
                -TokenFromEnv -GhConfigDir $configDir -ReviewerAgent "someone"

            $code | Should -Be 0
            $script:Reviews.Count | Should -Be 1
        }

        It "never touches Read-ReviewerToken/reviewer.env - a -SecretPath that does not exist is simply ignored" {
            $env:GH_TOKEN = "tok-from-actions-secret-2"
            $missingSecretPath = Join-Path ([System.IO.Path]::GetTempPath()) "rfg-does-not-exist-$([guid]::NewGuid().ToString('N')).env"
            $configDir = Join-Path ([System.IO.Path]::GetTempPath()) "rfg-cfg-env-2-$([guid]::NewGuid().ToString('N'))"

            $code = Invoke-GhReviewerMain -ReviewedSha $script:HeadSha -Action "approve" -Repo "owner/repo" -PR 1 -ExpectedLogin "reviewer-login" `
                -TokenFromEnv -SecretPath $missingSecretPath -GhConfigDir $configDir -ReviewerAgent "someone"

            $code | Should -Be 0
        }

        It "-TokenFromEnv with no `$env:GH_TOKEN set is a usage/config error (exit 2), not a silent no-op" {
            Remove-Item Env:\GH_TOKEN -ErrorAction SilentlyContinue
            $configDir = Join-Path ([System.IO.Path]::GetTempPath()) "rfg-cfg-env-3-$([guid]::NewGuid().ToString('N'))"

            $out = & {
                $script:exitCodeCapture = Invoke-GhReviewerMain -ReviewedSha $script:HeadSha -Action "approve" -Repo "owner/repo" -PR 1 -ExpectedLogin "reviewer-login" `
                    -TokenFromEnv -GhConfigDir $configDir -ReviewerAgent "someone"
            } *>&1 | Out-String

            $script:exitCodeCapture | Should -Be 2
            $out | Should -Match "GH_TOKEN is not set"
        }

        It "the env token is redacted from this script's own output, same as the file-based path" {
            $env:GH_TOKEN = "tok-from-actions-secret-secret-value"
            $configDir = Join-Path ([System.IO.Path]::GetTempPath()) "rfg-cfg-env-4-$([guid]::NewGuid().ToString('N'))"

            $out = & {
                Invoke-GhReviewerMain -ReviewedSha $script:HeadSha -Action "approve" -Repo "owner/repo" -PR 1 -ExpectedLogin "reviewer-login" `
                    -TokenFromEnv -GhConfigDir $configDir -ReviewerAgent "someone" | Out-Null
            } *>&1 | Out-String

            $out | Should -Not -Match ([regex]::Escape("tok-from-actions-secret-secret-value"))
        }

        It "the caller's own pre-existing GH_TOKEN/GH_CONFIG_DIR are restored after the call (same AC-2 guarantee as the file-based path)" {
            # Simulates the shape the workflow step actually uses: GH_TOKEN is already set to the
            # reviewer secret's value when Invoke-GhReviewerMain is called, so "prior" and
            # "reviewer's own" are the same value here - the restoration guarantee still applies,
            # it just has nothing visibly different to restore TO.
            $env:GH_TOKEN = "tok-prior-equals-reviewer"
            $priorConfigDirMarker = Join-Path ([System.IO.Path]::GetTempPath()) "caller-had-this-config-dir-before-the-call"
            $env:GH_CONFIG_DIR = $priorConfigDirMarker
            $configDir = Join-Path ([System.IO.Path]::GetTempPath()) "rfg-cfg-env-5-$([guid]::NewGuid().ToString('N'))"

            $code = Invoke-GhReviewerMain -ReviewedSha $script:HeadSha -Action "approve" -Repo "owner/repo" -PR 1 -ExpectedLogin "reviewer-login" `
                -TokenFromEnv -GhConfigDir $configDir -ReviewerAgent "someone"

            $code | Should -Be 0
            $env:GH_TOKEN | Should -Be "tok-prior-equals-reviewer"
            $env:GH_CONFIG_DIR | Should -Be $priorConfigDirMarker
        }
    }

    It "AC-6/config error: secret file missing entirely - exits 2, names the path" {
        $missingPath = Join-Path ([System.IO.Path]::GetTempPath()) "rfg-gh-reviewer-does-not-exist-$([guid]::NewGuid().ToString('N')).env"

        $out = Invoke-GhReviewerCaptured -SecretPath $missingPath

        $script:exitCodeCapture | Should -Be 2
        $out | Should -Match "secret file not found"
    }

    It "AC-6/config error: secret file has no GH_TOKEN line" {
        $secretPath = New-ScratchSecretFile -Content "# just a comment`r`nSOME_OTHER_VAR=x`r`n"

        $out = Invoke-GhReviewerCaptured -SecretPath $secretPath

        $script:exitCodeCapture | Should -Be 2
        $out | Should -Match "no 'GH_TOKEN="
    }

    It "AC-6/config error: GH_TOKEN present but empty" {
        $secretPath = New-ScratchSecretFile -Content "GH_TOKEN=`r`n"

        Invoke-GhReviewerCaptured -SecretPath $secretPath | Out-Null

        $script:exitCodeCapture | Should -Be 2
    }

    It "AC-2: wrong identity is refused, not silently actioned" {
        $script:Login = "someone-else"
        $secretPath = New-ScratchSecretFile -Content "GH_TOKEN=tok-wrong-id"

        $out = Invoke-GhReviewerCaptured -SecretPath $secretPath -ExpectedLogin "reviewer-login"

        $script:exitCodeCapture | Should -Be 1
        $out | Should -Match "someone-else"
        $out | Should -Match "reviewer-login"
        $script:Reviews.Count | Should -Be 0
    }

    It "AC-2: 'gh api user' itself failing (bad/revoked credentials) is refused with a clear reason" {
        $script:UserExitCode = 1
        $secretPath = New-ScratchSecretFile -Content "GH_TOKEN=tok-bad-cred"

        $out = Invoke-GhReviewerCaptured -SecretPath $secretPath

        $script:exitCodeCapture | Should -Be 1
        $out | Should -Match "identity check failed"
    }

    It "AC-4: no access to the target repo is refused with the exact owner remediation, not a bare 404" {
        $script:AccessibleRepos = @("someone/other-repo")
        $secretPath = New-ScratchSecretFile -Content "GH_TOKEN=tok-no-access"

        $out = Invoke-GhReviewerCaptured -SecretPath $secretPath -Repo "owner/repo"

        $script:exitCodeCapture | Should -Be 1
        $out | Should -Match "collaborator"
        $out | Should -Match "(?i)accept\s+the\s+invitation"
        $out | Should -Match ([regex]::Escape("owner/repo"))
        $script:Reviews.Count | Should -Be 0
    }

    It "AC-5: expired token refuses to work, with an explicit expiry message" {
        $script:ExpirationHeader = "2020-01-01 00:00:00 UTC"
        $secretPath = New-ScratchSecretFile -Content "GH_TOKEN=tok-expired"

        $out = Invoke-GhReviewerCaptured -SecretPath $secretPath

        $script:exitCodeCapture | Should -Be 1
        $out | Should -Match "expired"
        $out | Should -Match "2020-01-01"
        $script:Reviews.Count | Should -Be 0
    }

    It "AC-5: token expiring soon (inside the warn threshold) warns but still completes the review" {
        $warnDate = (Get-Date).ToUniversalTime().AddDays(5)
        $script:ExpirationHeader = $warnDate.ToString("yyyy-MM-dd HH:mm:ss", [cultureinfo]::InvariantCulture) + " UTC"
        $secretPath = New-ScratchSecretFile -Content "GH_TOKEN=tok-expiring-soon"

        $out = Invoke-GhReviewerCaptured -SecretPath $secretPath -WarnDays 14

        $script:exitCodeCapture | Should -Be 0
        $out | Should -Match "expires"
        $script:Reviews.Count | Should -Be 1
    }

    It "AC-5: a token expiring well outside the warn threshold gets no warning at all" {
        $farDate = (Get-Date).ToUniversalTime().AddDays(180)
        $script:ExpirationHeader = $farDate.ToString("yyyy-MM-dd HH:mm:ss", [cultureinfo]::InvariantCulture) + " UTC"
        $secretPath = New-ScratchSecretFile -Content "GH_TOKEN=tok-far"

        $out = Invoke-GhReviewerCaptured -SecretPath $secretPath -WarnDays 14

        $script:exitCodeCapture | Should -Be 0
        $out | Should -Not -Match "expires"
    }

    It "AC-5: expiration header entirely absent (e.g. not a classic PAT) warns instead of silently skipping" {
        $secretPath = New-ScratchSecretFile -Content "GH_TOKEN=tok-no-header"

        $out = Invoke-GhReviewerCaptured -SecretPath $secretPath

        $script:exitCodeCapture | Should -Be 0
        $out | Should -Match "did not include a Github-Authentication-Token-Expiration header"
    }

    It "AC-3: the Action parameter is hard-constrained to exactly the three review verdicts (static check)" {
        $scriptContent = Get-Content -LiteralPath $script:CheckScript -Raw -Encoding UTF8
        $scriptContent | Should -Match ([regex]::Escape('[ValidateSet("approve", "request-changes", "comment")]'))
        $scriptContent | Should -Not -Match "gh pr merge"
        $scriptContent | Should -Not -Match "git push"
        $scriptContent | Should -Not -Match "gh repo "
        $scriptContent | Should -Not -Match "Invoke-Expression"
    }

    It "AC-3: an -Action outside the ValidateSet is refused, not silently accepted (non-zero exit)" {
        $secretPath = New-ScratchSecretFile -Content "GH_TOKEN=tok-bad-action"
        $script:exitCodeCapture = $null
        try {
            Invoke-GhReviewerMain -ReviewedSha $script:HeadSha -Action "merge" -Repo "owner/repo" -PR 1 -ExpectedLogin "reviewer-login" `
                -SecretPath $secretPath -GhConfigDir (Join-Path ([System.IO.Path]::GetTempPath()) "rfg-cfg-bad-action") `
                -ReviewerAgent "someone" | Out-Null
            $script:exitCodeCapture = 0
        }
        catch {
            $script:exitCodeCapture = $null
        }
        # A ValidateSet violation is a terminating ParameterBindingValidationException raised
        # before the function body ever runs - it never returns an int at all, it throws. Either
        # outcome that is NOT "silently accepted as if 'merge' were valid" satisfies this case.
        $script:exitCodeCapture | Should -Not -Be 0
    }

    It "Usage error: -Body is required for request-changes/comment, not silently sent empty" {
        $secretPath = New-ScratchSecretFile -Content "GH_TOKEN=tok-no-body"

        $out = Invoke-GhReviewerCaptured -SecretPath $secretPath -Action "request-changes" -Body ""

        $script:exitCodeCapture | Should -Be 2
        $out | Should -Match "-Body is required"
    }

    It "Happy path: request-changes and comment carry their body through to the gh call" {
        $secretPath = New-ScratchSecretFile -Content "GH_TOKEN=tok-with-body"

        Invoke-GhReviewerCaptured -SecretPath $secretPath -Action "request-changes" `
            -Body "please fix the thing`n`nrfg-remediation: FIX_CODE" | Out-Null

        $script:exitCodeCapture | Should -Be 0
        $script:Reviews.Count | Should -Be 1
        $script:Reviews[0].Verdict | Should -Be "--request-changes"
        $script:Reviews[0].Body | Should -Match "please fix the thing"
    }

    It "request-changes with no rfg-remediation stamp is refused before posting, not left for NEEDS_TRIAGE later" {
        $secretPath = New-ScratchSecretFile -Content "GH_TOKEN=tok-no-remediation"

        $out = Invoke-GhReviewerCaptured -SecretPath $secretPath -Action "request-changes" -Body "please fix the thing"

        $script:exitCodeCapture | Should -Be 2
        $out | Should -Match "rfg-remediation"
        $script:Reviews.Count | Should -Be 0
    }

    It "request-changes with an unrecognized rfg-remediation value is refused" {
        $secretPath = New-ScratchSecretFile -Content "GH_TOKEN=tok-bad-remediation"

        $out = Invoke-GhReviewerCaptured -SecretPath $secretPath -Action "request-changes" `
            -Body "please fix the thing`n`nrfg-remediation: FIX_REVIEW"

        $script:exitCodeCapture | Should -Be 2
        $out | Should -Match "rfg-remediation"
        $script:Reviews.Count | Should -Be 0
    }

    It "each valid rfg-remediation value is accepted for request-changes: <Remediation>" -ForEach @(
        @{ Remediation = "FIX_CODE" }
        @{ Remediation = "RETRY_REVIEW" }
        @{ Remediation = "FIX_ENV" }
    ) {
        $secretPath = New-ScratchSecretFile -Content "GH_TOKEN=tok-valid-remediation-$Remediation"

        Invoke-GhReviewerCaptured -SecretPath $secretPath -Action "request-changes" `
            -Body "finding text`n`nrfg-remediation: $Remediation" | Out-Null

        $script:exitCodeCapture | Should -Be 0
        $script:Reviews.Count | Should -Be 1
    }

    It 'a task-scope route is refused without reason code and evidence coordinates' {
        $secretPath = New-ScratchSecretFile -Content 'GH_TOKEN=tok-incomplete-scope-route'
        $out = Invoke-GhReviewerCaptured -SecretPath $secretPath -Action 'request-changes' -Body 'rfg-remediation: UPDATE_TASK_SCOPE'
        $script:exitCodeCapture | Should -Be 2
        $out | Should -Match 'rfg-remediation-reason'
        $script:Reviews.Count | Should -Be 0
    }

    It 'a fully structured task-scope route is accepted' {
        $secretPath = New-ScratchSecretFile -Content 'GH_TOKEN=tok-complete-scope-route'
        Invoke-GhReviewerCaptured -SecretPath $secretPath -Action 'request-changes' -Body "rfg-remediation: ARCHITECTURE_REVIEW`nrfg-remediation-reason: new-boundary-multiple-options`nrfg-remediation-evidence: contracts/modules.md:18" | Out-Null
        $script:exitCodeCapture | Should -Be 0
        $script:Reviews.Count | Should -Be 1
    }

    It "-Action comment does not require an rfg-remediation stamp" {
        $secretPath = New-ScratchSecretFile -Content "GH_TOKEN=tok-comment-no-remediation"

        Invoke-GhReviewerCaptured -SecretPath $secretPath -Action "comment" -Body "just a note, no verdict" | Out-Null

        $script:exitCodeCapture | Should -Be 0
        $script:Reviews.Count | Should -Be 1
    }

    It "-Action comment -PendingCiOnly writes the pending-ci-only: yes marker into the posted body, recognized by Test-CiOnlyPendingMarker" {
        $secretPath = New-ScratchSecretFile -Content "GH_TOKEN=tok-pending-ci-only"

        Invoke-GhReviewerCaptured -SecretPath $secretPath -Action "comment" -Body "every AC checked, nothing to flag" -PendingCiOnly | Out-Null

        $script:exitCodeCapture | Should -Be 0
        $script:Reviews.Count | Should -Be 1
        $script:Reviews[0].Body | Should -Match "every AC checked, nothing to flag"
        # The marker line itself isn't necessarily last - gh-reviewer.ps1 appends its own
        # rfg-review-session:/rfg-reviewer-model:/rfg-review-head: stamps after -PendingCiOnly
        # inserts the marker (scripts/gh-reviewer.ps1 line ~830 vs ~1130) - so assert the
        # marker's presence via the shared predicate (Test-CiOnlyPendingMarker), not position.
        $script:Reviews[0].Body | Should -Match '(?m)^pending-ci-only: yes$'
        Test-CiOnlyPendingMarker -Body $script:Reviews[0].Body | Should -Be $true
    }

    It "publishes a pending evidence run as a COMMENT on the reviewed commit" {
        $secretPath = New-ScratchSecretFile -Content "GH_TOKEN=tok-pending-evidence"
        Invoke-GhReviewerCaptured -SecretPath $secretPath -Action comment -Body "Waiting for evidence" -PendingEvidenceRun 73451 | Out-Null

        $script:exitCodeCapture | Should -Be 0
        $script:Reviews.Count | Should -Be 1
        $script:Reviews[0].Verdict | Should -Be '--comment'
        $script:Reviews[0].CommitId | Should -Be $script:HeadSha
        Get-ReviewHeadStamp -Body $script:Reviews[0].Body | Should -Be $script:HeadSha
        $script:Reviews[0].Body | Should -Match '(?m)^pending-evidence-run: 73451$'
    }

    It "refuses conflicting pending evidence verdict arguments before publishing" {
        $secretPath = New-ScratchSecretFile -Content "GH_TOKEN=tok-invalid-evidence"
        Invoke-GhReviewerCaptured -SecretPath $secretPath -Action request-changes -Body "Waiting" -PendingEvidenceRun 73451 | Out-Null
        $script:exitCodeCapture | Should -Be 2
        foreach ($body in @("verdict: CHANGES_REQUESTED", "verdict: CHANGES_REQUESTED_previous")) {
            Invoke-GhReviewerCaptured -SecretPath $secretPath -Action comment -Body $body -PendingEvidenceRun 73451 | Out-Null
            $script:exitCodeCapture | Should -Be 2
        }
        $script:Reviews.Count | Should -Be 0
    }

    It "still publishes the red-from-main marker on its own comment" {
        $secretPath = New-ScratchSecretFile -Content "GH_TOKEN=tok-red-from-main"
        Invoke-GhReviewerCaptured -SecretPath $secretPath -Action comment -Body "Main is red" -CiRedFromMain | Out-Null
        $script:exitCodeCapture | Should -Be 0
        $script:Reviews.Count | Should -Be 1
        Test-CiRedFromMainMarker -Body $script:Reviews[0].Body | Should -Be $true
        $script:Reviews[0].Body | Should -Not -Match 'pending-evidence-run:'
    }

    It "-Action comment -QuestionIssue writes the review-question marker, read back by Get-ReviewQuestionIssue" {
        $secretPath = New-ScratchSecretFile -Content "GH_TOKEN=tok-question"

        Invoke-GhReviewerCaptured -SecretPath $secretPath -Action "comment" -Body "I dispute the recorded decision" -QuestionIssue 77 | Out-Null

        $script:exitCodeCapture | Should -Be 0
        $script:Reviews.Count | Should -Be 1
        $script:Reviews[0].Verdict | Should -Be "--comment"
        $script:Reviews[0].Body | Should -Match '(?m)^review-question: 77$'
        Get-ReviewQuestionIssue -Body $script:Reviews[0].Body | Should -Be 77
    }

    It "a question naming a closed or missing issue is refused, nothing posted; an open one needs no owner label" {
        $secretPath = New-ScratchSecretFile -Content "GH_TOKEN=tok-question-bad"
        foreach ($n in 79, 404) {
            $out = Invoke-GhReviewerCaptured -SecretPath $secretPath -Action "comment" -Body "q" -QuestionIssue $n
            $script:exitCodeCapture | Should -Not -Be 0
            $script:Reviews.Count | Should -Be 0
        }
        Invoke-GhReviewerCaptured -SecretPath $secretPath -Action "comment" -Body "q" -QuestionIssue 78 | Out-Null
        $script:exitCodeCapture | Should -Be 0
        $script:Reviews.Count | Should -Be 1
    }

    It "-QuestionIssue with approve/request-changes or with -PendingCiOnly is refused before any gh call" {
        $secretPath = New-ScratchSecretFile -Content "GH_TOKEN=tok-question-wrong-action"
        $o = Invoke-GhReviewerCaptured -SecretPath $secretPath -Action "approve" -QuestionIssue 77
        $script:exitCodeCapture | Should -Be 2
        $o | Should -Match "-QuestionIssue only applies to -Action comment"
        $o = Invoke-GhReviewerCaptured -SecretPath $secretPath -Action "comment" -Body "q" -QuestionIssue 77 -PendingCiOnly
        $script:exitCodeCapture | Should -Be 2
        $script:Reviews.Count | Should -Be 0
    }

    It "-PendingCiOnly with -Action approve or request-changes is refused before any gh call" {
        $secretPath = New-ScratchSecretFile -Content "GH_TOKEN=tok-pending-ci-only-wrong-action"

        $outApprove = Invoke-GhReviewerCaptured -SecretPath $secretPath -Action "approve" -PendingCiOnly
        $script:exitCodeCapture | Should -Be 2
        $outApprove | Should -Match "-PendingCiOnly only applies to -Action comment"
        $script:Reviews.Count | Should -Be 0

        $outRequestChanges = Invoke-GhReviewerCaptured -SecretPath $secretPath -Action "request-changes" `
            -Body "please fix the thing`n`nrfg-remediation: FIX_CODE" -PendingCiOnly
        $script:exitCodeCapture | Should -Be 2
        $outRequestChanges | Should -Match "-PendingCiOnly only applies to -Action comment"
        $script:Reviews.Count | Should -Be 0
    }

    It "AC-2: the caller's own pre-existing GH_TOKEN/GH_CONFIG_DIR are restored after the call, not wiped" {
        $secretPath = New-ScratchSecretFile -Content "GH_TOKEN=tok-restore"
        $priorTokenMarker = "caller-had-this-token-before-the-call"
        $priorConfigDirMarker = Join-Path ([System.IO.Path]::GetTempPath()) "caller-had-this-config-dir-before-the-call"
        $configDir = Join-Path ([System.IO.Path]::GetTempPath()) "rfg-cfg-restore-$([guid]::NewGuid().ToString('N'))"

        $env:GH_TOKEN = $priorTokenMarker
        $env:GH_CONFIG_DIR = $priorConfigDirMarker
        try {
            $code = Invoke-GhReviewerMain -ReviewedSha $script:HeadSha -Action "approve" -Repo "owner/repo" -PR 1 -ExpectedLogin "reviewer-login" `
                -SecretPath $secretPath -GhConfigDir $configDir -ReviewerAgent "someone"
            $code | Should -Be 0
            $env:GH_TOKEN | Should -Be $priorTokenMarker
            $env:GH_CONFIG_DIR | Should -Be $priorConfigDirMarker
        }
        finally {
            Remove-Item Env:\GH_TOKEN -ErrorAction SilentlyContinue
            Remove-Item Env:\GH_CONFIG_DIR -ErrorAction SilentlyContinue
        }
    }

    It "AC-2: when the caller had no prior GH_TOKEN/GH_CONFIG_DIR at all, both are removed afterward, not left as the reviewer's values" {
        $secretPath = New-ScratchSecretFile -Content "GH_TOKEN=tok-no-prior"
        $configDir = Join-Path ([System.IO.Path]::GetTempPath()) "rfg-cfg-no-prior-$([guid]::NewGuid().ToString('N'))"

        Remove-Item Env:\GH_TOKEN -ErrorAction SilentlyContinue
        Remove-Item Env:\GH_CONFIG_DIR -ErrorAction SilentlyContinue

        $code = Invoke-GhReviewerMain -ReviewedSha $script:HeadSha -Action "approve" -Repo "owner/repo" -PR 1 -ExpectedLogin "reviewer-login" `
            -SecretPath $secretPath -GhConfigDir $configDir -ReviewerAgent "someone"

        $code | Should -Be 0
        (Test-Path Env:\GH_TOKEN) | Should -BeFalse
        (Test-Path Env:\GH_CONFIG_DIR) | Should -BeFalse
    }

    It "AC-3: a wrong-account token that is ALSO expired is reported as wrong identity, not as expired" {
        $script:Login = "someone-else"
        $script:ExpirationHeader = "2020-01-01 00:00:00 UTC"
        $secretPath = New-ScratchSecretFile -Content "GH_TOKEN=tok-wrong-and-expired"

        $out = Invoke-GhReviewerCaptured -SecretPath $secretPath -ExpectedLogin "reviewer-login"

        $script:exitCodeCapture | Should -Be 1
        $out | Should -Match "identity check failed"
        $out | Should -Match "someone-else"
        $out | Should -Match "reviewer-login"
        $out | Should -Not -Match "token expired"
        $script:Reviews.Count | Should -Be 0
    }

    Context "AC-4: a malformed -Repo is refused with a clear usage error, not a bare gh 404/403" {
        # -ForEach, not a plain foreach+It (see the identical note on the secret-shape scenarios
        # above) - a shared loop variable across closures means every generated It would have
        # bound the SAME $badRepo (its last value, an empty string post-loop) at run time,
        # which is exactly the "Cannot bind argument ... because it is an empty string" failure
        # this shape avoids.
        $badRepoShapes = @(
            @{ BadRepo = "owner-repo-no-slash" }
            @{ BadRepo = "/repo-empty-owner" }
            @{ BadRepo = "owner/" }
            @{ BadRepo = "owner/repo/extra" }
        )
        It "exits 2 (usage error) for -Repo '<BadRepo>'" -ForEach $badRepoShapes {
            $secretPath = New-ScratchSecretFile -Content "GH_TOKEN=tok-bad-repo"

            $out = Invoke-GhReviewerCaptured -SecretPath $secretPath -Repo $BadRepo

            $script:exitCodeCapture | Should -Be 2
            $out | Should -Match "does not look like 'owner/name'"
            $script:Reviews.Count | Should -Be 0
        }
    }

    It "AC-4: a well-shaped -Repo still reaches gh normally (the check does not reject valid slugs)" {
        $script:AccessibleRepos = @("owner/repo")
        $secretPath = New-ScratchSecretFile -Content "GH_TOKEN=tok-good-repo"

        $out = Invoke-GhReviewerCaptured -SecretPath $secretPath -Repo "usov-andrey/anwisa"

        $script:exitCodeCapture | Should -Be 1
        $out | Should -Not -Match "does not look like 'owner/name'"
    }

    It "AC-1: a -Repo with a trailing newline is refused, not silently accepted" {
        $secretPath = New-ScratchSecretFile -Content "GH_TOKEN=tok-trailing-newline-repo"

        $out = Invoke-GhReviewerCaptured -SecretPath $secretPath -Repo "owner/repo`n"

        $script:exitCodeCapture | Should -Be 2
        $out | Should -Match "does not look like 'owner/name'"
        $script:Reviews.Count | Should -Be 0
    }

    It "AC-5: successful output is redacted through Protect-Secret too, same as both refusal paths" {
        $script:EchoTokenInReview = $true
        $secretPath = New-ScratchSecretFile -Content "GH_TOKEN=tok-echo-secret"

        $out = Invoke-GhReviewerCaptured -SecretPath $secretPath

        $script:exitCodeCapture | Should -Be 0
        $out | Should -Not -Match ([regex]::Escape("tok-echo-secret"))
        $out | Should -Match "<redacted>"
    }

    Context "the per-invocation GH_CONFIG_DIR is cleaned up, not left behind" {

        It "the temporary GH_CONFIG_DIR no longer exists after a successful call" {
            $secretPath = New-ScratchSecretFile -Content "GH_TOKEN=tok-cleanup-happy"
            $configDir = Join-Path ([System.IO.Path]::GetTempPath()) "rfg-cfg-cleanup-happy-$([guid]::NewGuid().ToString('N'))"

            $code = Invoke-GhReviewerMain -ReviewedSha $script:HeadSha -Action "approve" -Repo "owner/repo" -PR 1 -ExpectedLogin "reviewer-login" `
                -SecretPath $secretPath -GhConfigDir $configDir -ReviewerAgent "someone"

            $code | Should -Be 0
            (Test-Path -LiteralPath $configDir) | Should -BeFalse
        }

        It "the temporary GH_CONFIG_DIR no longer exists after a REFUSAL (wrong identity)" {
            $script:Login = "someone-else"
            $secretPath = New-ScratchSecretFile -Content "GH_TOKEN=tok-cleanup-refusal"
            $configDir = Join-Path ([System.IO.Path]::GetTempPath()) "rfg-cfg-cleanup-refusal-$([guid]::NewGuid().ToString('N'))"

            $code = Invoke-GhReviewerMain -ReviewedSha $script:HeadSha -Action "approve" -Repo "owner/repo" -PR 1 -ExpectedLogin "reviewer-login" `
                -SecretPath $secretPath -GhConfigDir $configDir -ReviewerAgent "someone"

            $code | Should -Be 1
            (Test-Path -LiteralPath $configDir) | Should -BeFalse
        }

        It "the temporary GH_CONFIG_DIR no longer exists when the call throws mid-flight (negative case)" {
            # Mock Invoke-Gh to raise a genuine terminating exception (not a non-zero ExitCode,
            # which is the ordinary REFUSAL/error path already covered above) so this exercises
            # the exception path through the outer try/finally, not just Deny's REFUSAL path.
            Mock Invoke-Gh {
                throw "simulated mid-flight failure (negative case)"
            }
            $secretPath = New-ScratchSecretFile -Content "GH_TOKEN=tok-cleanup-throw"
            $configDir = Join-Path ([System.IO.Path]::GetTempPath()) "rfg-cfg-cleanup-throw-$([guid]::NewGuid().ToString('N'))"

            $code = Invoke-GhReviewerMain -ReviewedSha $script:HeadSha -Action "approve" -Repo "owner/repo" -PR 1 -ExpectedLogin "reviewer-login" `
                -SecretPath $secretPath -GhConfigDir $configDir -ReviewerAgent "someone"

            $code | Should -Be 2
            (Test-Path -LiteralPath $configDir) | Should -BeFalse
        }
    }

    # Recurrence (2026-09-03: 260 directories in the secrets folder, up from the 41 counted
    # before). The `finally` covered above runs on every path a process can
    # RETURN from; none of it runs when the process is KILLED, which is where the 260 came from.
    # The fix is that the next invocation sweeps the previous ones' leftovers, so these cases
    # assert on Clear-StaleGhReviewerConfigDirs directly - the "killed process" input is a
    # directory named for a PID that is no longer running, which is exactly and completely what a
    # killed reviewer leaves behind, with no need to actually kill a process to produce it.
    Context "a killed invocation's leftovers are swept by the next one" {

        BeforeEach {
            $script:SweepRoot = Join-Path ([System.IO.Path]::GetTempPath()) "rfg-cfg-sweep-$([guid]::NewGuid().ToString('N'))"
            New-Item -ItemType Directory -Force -Path $script:SweepRoot | Out-Null
        }

        AfterEach {
            Remove-Item -LiteralPath $script:SweepRoot -Recurse -Force -ErrorAction SilentlyContinue
        }

        # A PID that is not running now. Picked by exclusion from the live set rather than
        # hardcoded, so the case cannot silently turn into "skipped because it happened to be
        # alive" on a busy machine.
        function script:Get-DeadPid {
            $live = @(Get-Process -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Id)
            for ($candidate = 65536; $candidate -lt 200000; $candidate += 4) {
                if ($live -notcontains $candidate) { return $candidate }
            }
            throw "could not find an unused PID for the test"
        }

        function script:New-SweepDir([string]$Name) {
            $p = Join-Path $script:SweepRoot $Name
            New-Item -ItemType Directory -Force -Path $p | Out-Null
            # `gh` writes its own state files into GH_CONFIG_DIR; a leftover that is empty and one
            # that has content must be collected the same way.
            Set-Content -LiteralPath (Join-Path $p "hosts.yml") -Value "github.com:" -Encoding utf8
            return $p
        }

        It "removes a leftover directory whose PID is no longer running" {
            $stale = New-SweepDir "gh-reviewer-config-$(Get-DeadPid)"

            $removed = @(Clear-StaleGhReviewerConfigDirs -Root $script:SweepRoot)

            (Test-Path -LiteralPath $stale) | Should -BeFalse
            $removed | Should -Contain $stale
        }

        It "removes many leftovers in one sweep (the 260-directory shape the recurrence found)" {
            $stalePaths = @()
            $deadPid = Get-DeadPid
            foreach ($offset in 0..9) { $stalePaths += New-SweepDir "gh-reviewer-config-$($deadPid + ($offset * 4))" }

            $removed = @(Clear-StaleGhReviewerConfigDirs -Root $script:SweepRoot)

            $removed.Count | Should -Be 10
            foreach ($p in $stalePaths) { (Test-Path -LiteralPath $p) | Should -BeFalse }
        }

        It "leaves alone a directory whose PID belongs to a process that is still running" {
            # A concurrent reviewer call in another process: deleting its GH_CONFIG_DIR mid-review
            # is the one error this sweep must never make.
            $livePid = @(Get-Process | Where-Object { $_.Id -ne $PID } | Select-Object -First 1).Id
            $livePid | Should -Not -BeNullOrEmpty
            $liveDir = New-SweepDir "gh-reviewer-config-$livePid"

            $removed = @(Clear-StaleGhReviewerConfigDirs -Root $script:SweepRoot)

            (Test-Path -LiteralPath $liveDir) | Should -BeTrue
            $removed | Should -Not -Contain $liveDir
        }

        It "leaves alone the sweeping process's own directory" {
            $ownDir = New-SweepDir "gh-reviewer-config-$PID"

            Clear-StaleGhReviewerConfigDirs -Root $script:SweepRoot | Out-Null

            (Test-Path -LiteralPath $ownDir) | Should -BeTrue
        }

        It "leaves alone the un-suffixed 'gh-reviewer-config' directory" {
            # Not a per-PID temporary: it predates the scheme, nothing here knows what wrote it,
            # and identifying it is a separate question this sweep must not answer by deletion.
            $unsuffixed = New-SweepDir "gh-reviewer-config"

            $removed = @(Clear-StaleGhReviewerConfigDirs -Root $script:SweepRoot)

            (Test-Path -LiteralPath $unsuffixed) | Should -BeTrue
            $removed | Should -Not -Contain $unsuffixed
        }

        It "never touches token files in the root - both secret files survive a sweep" {
            # The hard boundary: $Root is the SECRETS directory. Two token files there must
            # survive; the second belongs to another product whose name this
            # repository's harness canon forbids in docs/scripts, so it appears here under a
            # neutral placeholder. Nothing under test depends on the literal name - the property is
            # "a file in the root is never a candidate for deletion".
            $reviewerEnv = Join-Path $script:SweepRoot "reviewer.env"
            $otherProductEnv = Join-Path $script:SweepRoot "other-product.env"
            Set-Content -LiteralPath $reviewerEnv -Value "GH_TOKEN=tok-must-survive" -Encoding utf8
            Set-Content -LiteralPath $otherProductEnv -Value "OTHER=value-must-survive" -Encoding utf8
            New-SweepDir "gh-reviewer-config-$(Get-DeadPid)" | Out-Null

            Clear-StaleGhReviewerConfigDirs -Root $script:SweepRoot | Out-Null

            (Test-Path -LiteralPath $reviewerEnv) | Should -BeTrue
            (Test-Path -LiteralPath $otherProductEnv) | Should -BeTrue
            (Get-Content -LiteralPath $reviewerEnv -Raw).Trim() | Should -Be "GH_TOKEN=tok-must-survive"
            (Get-Content -LiteralPath $otherProductEnv -Raw).Trim() | Should -Be "OTHER=value-must-survive"
        }

        It "never deletes a FILE whose name matches the per-PID pattern exactly (the -Directory filter is load-bearing)" {
            # Mutation testing showed that dropping `-Directory` from
            # the enumeration left the suite green, because every other fixture's name also failed
            # the regex - so nothing actually pinned the claim the function's own header makes
            # ("-Directory is the enumeration filter, not a check applied afterwards that a later
            # edit could drop"). This case is that pin: a FILE named exactly like a stale per-PID
            # directory, with a dead PID, so the ONLY thing standing between it and Remove-Item is
            # the -Directory filter. Remove that filter and this case fails.
            #
            # It matters beyond mutation score: the directory under sweep holds token files, and a
            # future refactor that enumerates entries first and filters later would start deleting
            # files there. This is the case that says no.
            $deadPid = Get-DeadPid
            $filePath = Join-Path $script:SweepRoot "gh-reviewer-config-$deadPid"
            Set-Content -LiteralPath $filePath -Value "not a directory - must survive" -Encoding utf8
            # A genuine stale directory alongside it, so the sweep is doing real work in this run
            # and a green result cannot come from the sweep simply finding nothing at all.
            $staleDir = New-SweepDir "gh-reviewer-config-$($deadPid + 4)"

            $removed = @(Clear-StaleGhReviewerConfigDirs -Root $script:SweepRoot)

            (Test-Path -LiteralPath $filePath) | Should -BeTrue
            (Get-Item -LiteralPath $filePath).PSIsContainer | Should -BeFalse
            (Get-Content -LiteralPath $filePath -Raw).Trim() | Should -Be "not a directory - must survive"
            $removed | Should -Not -Contain $filePath
            $removed | Should -Contain $staleDir
        }

        It "ignores directories whose names only resemble the pattern" {
            $near = @(
                New-SweepDir "gh-reviewer-config-abc"
                New-SweepDir "gh-reviewer-config-123x"
                New-SweepDir "not-gh-reviewer-config-123"
                New-SweepDir "gh-reviewer-configs-123"
            )

            $removed = @(Clear-StaleGhReviewerConfigDirs -Root $script:SweepRoot)

            $removed.Count | Should -Be 0
            foreach ($p in $near) { (Test-Path -LiteralPath $p) | Should -BeTrue }
        }

        It "does not throw on a digit run too long to be a PID" {
            # Contrived as an input, but the function's own header promises it can never turn a
            # completed review into a failure - and a plain [int] cast on the captured digits would
            # throw here, from inside the sweep that runs before every single review action.
            $absurd = New-SweepDir "gh-reviewer-config-99999999999999999999"

            $removed = @(Clear-StaleGhReviewerConfigDirs -Root $script:SweepRoot)

            (Test-Path -LiteralPath $absurd) | Should -BeTrue
            $removed | Should -Not -Contain $absurd
        }

        It "returns nothing and throws nothing when the root does not exist" {
            $missing = Join-Path ([System.IO.Path]::GetTempPath()) "rfg-cfg-sweep-absent-$([guid]::NewGuid().ToString('N'))"

            $removed = @(Clear-StaleGhReviewerConfigDirs -Root $missing)

            $removed.Count | Should -Be 0
        }

        It "an ordinary call sweeps its own -GhConfigDir's parent (end-to-end)" {
            # The regression the recurrence asks for, stated as the PM stated it: after a
            # gh-reviewer.ps1 run, no leftover temporary directory remains next to the secrets -
            # including one left by an earlier run that was killed and never got its `finally`.
            $killedLeftover = New-SweepDir "gh-reviewer-config-$(Get-DeadPid)"
            $secretPath = New-ScratchSecretFile -Content "GH_TOKEN=tok-sweep-e2e"
            $configDir = Join-Path $script:SweepRoot "gh-reviewer-config-$PID"

            $code = Invoke-GhReviewerMain -ReviewedSha $script:HeadSha -Action "approve" -Repo "owner/repo" -PR 1 -ExpectedLogin "reviewer-login" `
                -SecretPath $secretPath -GhConfigDir $configDir -ReviewerAgent "someone"

            $code | Should -Be 0
            (Test-Path -LiteralPath $killedLeftover) | Should -BeFalse
            (Test-Path -LiteralPath $configDir) | Should -BeFalse
            @(Get-ChildItem -LiteralPath $script:SweepRoot -Directory).Count | Should -Be 0
        }
    }
}
