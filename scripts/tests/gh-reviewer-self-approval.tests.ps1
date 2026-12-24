# Pester regression for the self-approval refusal in scripts/gh-reviewer.ps1 (migrated off the
# fake-gh PATH shim under gate-canon.md Rule 1 item 2 / Rule 2).
#
# This file REPLACES the previous scripts/tests/gh-reviewer-self-approval.tests.ps1, which drove
# the real script as a child process against scripts/tests/helpers/fake-gh-reviewer.ps1/.cmd. See
# scripts/tests/gh-reviewer.tests.ps1's own header for the full displacement rationale (shared
# verbatim by all three gh-reviewer test files that migrate together in this same change) - not
# repeated here.
#
# This is the AC-2 proof, and it is deliberately end-to-end (through Invoke-GhReviewerMain, not
# a unit test of Test-SameSessionAgent alone) rather than a unit test of the comparison
# function: the claim in the issue is "self-approval is REFUSED", and a refusal is an exit code
# plus an absence of a posted review, not a boolean returned somewhere inside. Both are asserted
# here - the function's own return code, and the mocked `gh`'s own recorded review list showing
# zero reviews were ever posted. The old file's header explained why Pester+Mock was NOT usable
# here at the time it was written ("gh-reviewer.ps1 has no dot-sourceable main function, so
# there is no in-process seam to mock") - Invoke-GhReviewerMain, added in the same change as
# this file, is exactly that seam. The Pester-and-Mock half of the coverage over the
# pure functions themselves still lives separately in scripts/tests/self-approval-notice-check.tests.ps1 (Historical: tag anwisa-2.x-final.)
# and was never part of this migration.
#
# What this file does NOT claim to prove, and cannot: that a review was independent. The
# refusal below fires on a session that declares its own name honestly. A session that lies
# about $env:ANWISA_AGENT walks straight past it - see scripts/lib/claim-holder.ps1's header for
# why that is the honest ceiling rather than a gap to be patched.

if (-not $env:ANWISA_PESTER_SELFRUN) {
    . (Join-Path $PSScriptRoot "helpers\invoke-pester-selfrun.ps1")
    Invoke-PesterSelfRunOrExit -ScriptPath $PSCommandPath
}

Describe "gh-reviewer.ps1 self-approval refusal (Mock Invoke-Gh, no fake-gh PATH shim)" {

    BeforeAll {
        $env:ANWISA_REPOSITORY_INPUTS = Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'examples/consumer/repository-inputs'
        $script:CheckScript = Join-Path (Split-Path -Parent $PSScriptRoot) "gh-reviewer.ps1"
        . $script:CheckScript -Action approve -Repo "owner/repo" -PR 0

        $script:WorkerAgent = "worker-808-2026-08-26"
        $script:ReviewerSession = "reviewer-808-2026-08-26"

        # The exact comment scripts/task-claim.ps1 posts when it claims an issue - copied in
        # shape, not paraphrased, because scripts/lib/claim-holder.ps1 parses it as data.
        function script:New-ClaimCommentBody([string]$agent, [string]$branch) {
            return @(
                '**Task holder** (claimed via `scripts/task-claim.ps1`).'
                ''
                '- Role: implementer'
                "- Agent: $agent"
                "- Branch: ``$branch``"
                '- Time: 2026-08-26T09:00:00.0000000Z UTC'
            ) -join "`n"
        }

        function script:New-ReleaseCommentBody([string]$agent) {
            return "**Task released** (``scripts/task-claim.ps1 -Release``).`n`n- Agent: $agent`n- Time: 2026-08-26T10:00:00.0000000Z UTC"
        }
    }

    BeforeEach {
        $script:Reviews = [System.Collections.Generic.List[object]]::new()
        $script:ClosingIssues = @()
        $script:ClaimCommentBodies = @()
        # Controls to make the claim-holder lookup itself fail (as opposed to
        # succeeding and finding nothing), distinct from the ClosingIssues/ClaimCommentBodies
        # controls above which drive the legitimate 'NoClaim' path.
        $script:FailPrView = $false
        $script:FailIssueView = $false
        $script:PrAuthorLogin = "owner-login"
        # Real process ancestry is not consulted by default in this file.
        Mock Get-RegisteredAgentIdsInCallerAncestry { return @() }
        # Fed into every 'gh pr view' response below so Get-ClaimHolderForPr's
        # unconditional head lookup (now made for every -Action, not just approve) has something
        # real to stamp verdicts with.
        $script:PrHeadSha = "selfapprovalheadsha0000000000000000000"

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

            # Get-ClaimHolderForPr's own two read-only lookups. Each can
            # be made to fail independently, to distinguish 'LookupFailed' from 'NoClaim'.
            if ($GhArgs[0] -eq "pr" -and $GhArgs[1] -eq "view") {
                if ($script:FailPrView) { return [pscustomobject]@{ ExitCode = 1; Output = "gh: some transient error" } }
                $refs = @($script:ClosingIssues | ForEach-Object { [pscustomobject]@{ number = [int]$_ } })
                return [pscustomobject]@{ ExitCode = 0; Output = (([pscustomobject]@{ closingIssuesReferences = $refs; headRefOid = $script:PrHeadSha; author = [pscustomobject]@{ login = $script:PrAuthorLogin } }) | ConvertTo-Json -Depth 6 -Compress) }
            }

            if ($GhArgs[0] -eq "issue" -and $GhArgs[1] -eq "view") {
                if ($script:FailIssueView) { return [pscustomobject]@{ ExitCode = 1; Output = "gh: some transient error" } }
                $comments = @($script:ClaimCommentBodies | ForEach-Object { [pscustomobject]@{ body = "$_" } })
                return [pscustomobject]@{ ExitCode = 0; Output = (([pscustomobject]@{ comments = $comments }) | ConvertTo-Json -Depth 6 -Compress) }
            }

            throw "unexpected gh invocation in this test: $($GhArgs -join ' ')"
        }
    }

    function script:New-ScratchSecretFile {
        $path = Join-Path ([System.IO.Path]::GetTempPath()) "rfg-gh-reviewer-selfapproval-secret-$([guid]::NewGuid().ToString('N')).env"
        [System.IO.File]::WriteAllText($path, "GH_TOKEN=tok-self-approval", (New-Object System.Text.UTF8Encoding($false)))
        return $path
    }

    function script:Invoke-GhReviewerCaptured {
        param(
            [string]$Action = "approve",
            [string]$Body = "",
            [string]$ReviewerAgent,
            # Empty by default so every pre-existing case in this file keeps
            # exercising the "no model declared" path, which is the one that must never refuse.
            [string]$ReviewerModel = "",
            [string]$ReviewedSha = $script:PrHeadSha
        )
        if ($ReviewedSha -eq "-") { $ReviewedSha = "" }
        $script:exitCodeCapture = $null
        $secretPath = New-ScratchSecretFile
        $configDir = Join-Path ([System.IO.Path]::GetTempPath()) "rfg-cfg-selfapproval-$([guid]::NewGuid().ToString('N'))"
        $out = & {
            $script:exitCodeCapture = Invoke-GhReviewerMain -ReviewedSha $ReviewedSha -Action $Action -Repo "owner/repo" -PR 1 -Body $Body `
                -ExpectedLogin "reviewer-login" -WarnDays 14 -SecretPath $secretPath -GhConfigDir $configDir -ReviewerAgent $ReviewerAgent -ReviewerModel $ReviewerModel
        } *>&1 | Out-String
        return (($out -replace '\s+', ' ').Trim())
    }

    It "AC-2: an approve from the session that holds the claim on the PR's issue is refused" {
        $script:ClosingIssues = @(808)
        $script:ClaimCommentBodies = @((New-ClaimCommentBody $script:WorkerAgent "fix/issue-808"))

        $out = Invoke-GhReviewerCaptured -ReviewerAgent $script:WorkerAgent

        $script:exitCodeCapture | Should -Be 1
        $out | Should -Match "self-approval refused"
        $out | Should -Match "issue #808"
        $script:Reviews.Count | Should -Be 0
        $out | Should -Match "report the block to the dispatcher"
        $out | Should -Match "different agent-id"
        $out | Should -Match "waiting will not help"
    }

    It "AC-2 counterpart: a different session's approve goes through, and is stamped with that session's name" {
        $script:ClosingIssues = @(808)
        $script:ClaimCommentBodies = @((New-ClaimCommentBody $script:WorkerAgent "fix/issue-808"))

        Invoke-GhReviewerCaptured -ReviewerAgent $script:ReviewerSession | Out-Null

        $script:exitCodeCapture | Should -Be 0
        $script:Reviews.Count | Should -Be 1
        $script:Reviews[0].Verdict | Should -Be "--approve"
        $script:Reviews[0].Body | Should -Match ([regex]::Escape("rfg-review-session: $($script:ReviewerSession)"))
    }

    It "Model stamp: a declared reviewer model is stamped into the verdict, next to the session stamp" {
        $script:ClosingIssues = @(808)
        $script:ClaimCommentBodies = @((New-ClaimCommentBody $script:WorkerAgent "fix/issue-808"))

        Invoke-GhReviewerCaptured -ReviewerAgent $script:ReviewerSession -ReviewerModel "opus" | Out-Null

        $script:exitCodeCapture | Should -Be 0
        $script:Reviews[0].Body | Should -Match ([regex]::Escape("rfg-reviewer-model: opus"))
        $script:Reviews[0].Body | Should -Match ([regex]::Escape("rfg-review-session: $($script:ReviewerSession)"))
    }

    It "Model stamp: an undeclared model is stamped 'unattributed' and never refuses the verdict" {
        # The distinction the AC is explicit about: a missing SESSION refuses an approve,
        # a missing MODEL costs one row of a statistics table and nothing else.
        $script:ClosingIssues = @(808)
        $script:ClaimCommentBodies = @((New-ClaimCommentBody $script:WorkerAgent "fix/issue-808"))

        Invoke-GhReviewerCaptured -ReviewerAgent $script:ReviewerSession | Out-Null

        $script:exitCodeCapture | Should -Be 0
        $script:Reviews.Count | Should -Be 1
        $script:Reviews[0].Body | Should -Match ([regex]::Escape("rfg-reviewer-model: unattributed"))
    }

    It "Head stamp: the verdict is stamped with the PR's actual current head, next to the session/model stamps" {
        $script:ClosingIssues = @(808)
        $script:ClaimCommentBodies = @((New-ClaimCommentBody $script:WorkerAgent "fix/issue-808"))

        Invoke-GhReviewerCaptured -ReviewerAgent $script:ReviewerSession | Out-Null

        $script:exitCodeCapture | Should -Be 0
        $script:Reviews[0].Body | Should -Match ([regex]::Escape("rfg-review-head: $($script:PrHeadSha)"))
    }

    It "Head stamp: a head-lookup failure refuses the approve (fail-closed) - nothing is posted" {
        $script:ClosingIssues = @()
        $script:ClaimCommentBodies = @()
        $script:FailPrView = $true

        $out = Invoke-GhReviewerCaptured -ReviewerAgent $script:WorkerAgent

        $script:exitCodeCapture | Should -Be 1
        $script:Reviews.Count | Should -Be 0
    }

    It "The stamp is appended to real review text, never replaces it" {
        $script:ClosingIssues = @(808)
        $script:ClaimCommentBodies = @((New-ClaimCommentBody $script:WorkerAgent "fix/issue-808"))
        $prose = "AC-1..AC-4 reproduced from a clean context; verify green on head."

        Invoke-GhReviewerCaptured -ReviewerAgent $script:ReviewerSession -Body $prose | Out-Null

        $script:exitCodeCapture | Should -Be 0
        $script:Reviews[0].Body | Should -Match ([regex]::Escape($prose))
        $script:Reviews[0].Body | Should -Match ([regex]::Escape("rfg-review-session: $($script:ReviewerSession)"))
    }

    It "A released claim is not a holder: the same agent name no longer collides once the claim is released" {
        $script:ClosingIssues = @(808)
        $script:ClaimCommentBodies = @(
            (New-ClaimCommentBody $script:WorkerAgent "fix/issue-808"),
            (New-ReleaseCommentBody $script:WorkerAgent)
        )

        Invoke-GhReviewerCaptured -ReviewerAgent $script:WorkerAgent | Out-Null

        $script:exitCodeCapture | Should -Be 0
        $script:Reviews.Count | Should -Be 1
    }

    It "Scope: the refusal is approve-only - the claim holder may still record findings on its own PR" {
        $script:ClosingIssues = @(808)
        $script:ClaimCommentBodies = @((New-ClaimCommentBody $script:WorkerAgent "fix/issue-808"))

        Invoke-GhReviewerCaptured -Action "request-changes" -Body "found a defect in my own diff`n`nrfg-remediation: FIX_CODE" -ReviewerAgent $script:WorkerAgent | Out-Null

        $script:exitCodeCapture | Should -Be 0
        $script:Reviews[0].Body | Should -Match ([regex]::Escape("rfg-review-session: $($script:WorkerAgent)"))
    }

    It "A PR that closes no issue is not blocked - the lookup is best-effort, and knowing nothing is not a refusal" {
        $script:ClosingIssues = @()
        $script:ClaimCommentBodies = @()

        $out = Invoke-GhReviewerCaptured -ReviewerAgent $script:WorkerAgent

        $script:exitCodeCapture | Should -Be 0
        $script:Reviews.Count | Should -Be 1
        $script:Reviews[0].Body | Should -Match "rfg-review-session:"
        # This is the legitimate 'NoClaim' path, not a lookup failure - it must
        # NOT be reported as one. Left unasserted once, which is exactly how the two cases
        # stayed indistinguishable.
        $out | Should -Not -Match "claim-holder lookup failed"
    }

    # The two new cases below are the AC-3 proof. Before this issue,
    # Get-ClaimHolderForPr returned a bare $null for a failed 'gh pr view'/'gh issue view' call,
    # identical to the $null it returned for a genuinely unclaimed issue - both let the approve
    # through with zero trace of which one happened. The fix (Get-ClaimHolderForPr's own header,
    # gh-reviewer.ps1) tags the failure as a distinct 'LookupFailed' status and surfaces it as a
    # warning, without blocking the merge (a `gh`/network hiccup is not evidence of self-approval
    # - see that function's own priced comparison of refuse/warn/silent-skip).

    It "Fail-closed approve: a failed 'gh pr view' call (closing-issue lookup) refuses the approve - fail-closed, nothing posted" {
        $script:FailPrView = $true

        $out = Invoke-GhReviewerCaptured -ReviewerAgent $script:WorkerAgent

        $script:exitCodeCapture | Should -Be 1
        $script:Reviews.Count | Should -Be 0
        $out | Should -Match "claim-holder lookup failed|head could not be read"
    }

    It "Fail-closed approve: a failed 'gh issue view' call on the PR's linked issue refuses the approve - fail-closed, even when the same session holds the claim" {
        $script:ClosingIssues = @(808)
        $script:FailIssueView = $true

        $out = Invoke-GhReviewerCaptured -ReviewerAgent $script:WorkerAgent

        $script:exitCodeCapture | Should -Be 1
        $script:Reviews.Count | Should -Be 0
        $out | Should -Match "claim-holder lookup failed"
        $out | Should -Match "fail-closed"
    }

    It "Fail-closed approve: request-changes/comment still post when the claim-holder lookup fails - only approve is gated" {
        $script:FailPrView = $true

        Invoke-GhReviewerCaptured -Action "comment" -Body "note" -ReviewedSha "-" -ReviewerAgent $script:WorkerAgent | Out-Null

        $script:exitCodeCapture | Should -Be 0
        $script:Reviews.Count | Should -Be 1
    }

    It "Fail-closed approve: a spoofed ANWISA_AGENT does not defeat the check - a claim-holder process in the caller's ancestry refuses the approve" {
        $script:ClosingIssues = @(808)
        $script:ClaimCommentBodies = @((New-ClaimCommentBody $script:WorkerAgent "fix/issue-808"))
        Mock Get-RegisteredAgentIdsInCallerAncestry { return @($script:WorkerAgent) }

        # The caller declares an innocent-looking name; the process table says otherwise.
        $out = Invoke-GhReviewerCaptured -ReviewerAgent "totally-independent-reviewer"

        $script:exitCodeCapture | Should -Be 1
        $out | Should -Match "self-approval refused"
        $out | Should -Match "registered to"
        $script:Reviews.Count | Should -Be 0
    }

    It "Fail-closed approve: an ancestry that names some other session does not refuse" {
        $script:ClosingIssues = @(808)
        $script:ClaimCommentBodies = @((New-ClaimCommentBody $script:WorkerAgent "fix/issue-808"))
        Mock Get-RegisteredAgentIdsInCallerAncestry { return @("some-other-reviewer") }

        Invoke-GhReviewerCaptured -ReviewerAgent $script:ReviewerSession | Out-Null

        $script:exitCodeCapture | Should -Be 0
        $script:Reviews.Count | Should -Be 1
    }

    It "Fail-closed approve: the approving ACCOUNT being the PR author refuses the approve, whatever ANWISA_AGENT says" {
        $script:ClosingIssues = @(808)
        $script:ClaimCommentBodies = @((New-ClaimCommentBody $script:WorkerAgent "fix/issue-808"))
        $script:PrAuthorLogin = "reviewer-login"

        $out = Invoke-GhReviewerCaptured -ReviewerAgent $script:ReviewerSession

        $script:exitCodeCapture | Should -Be 1
        $out | Should -Match "same account"
        $script:Reviews.Count | Should -Be 0
    }

    It "Pinned approve: the approval is posted pinned to the reviewed sha (commit_id)" {
        Invoke-GhReviewerCaptured -ReviewerAgent $script:ReviewerSession | Out-Null

        $script:exitCodeCapture | Should -Be 0
        $script:Reviews[0].CommitId | Should -Be $script:PrHeadSha
    }

    It "Pinned approve: a head that moved after the review refuses the approve - nothing is posted" {
        $out = Invoke-GhReviewerCaptured -ReviewerAgent $script:ReviewerSession -ReviewedSha "oldreviewedsha000000000000000000000000000"

        $script:exitCodeCapture | Should -Be 1
        $out | Should -Match "head moved"
        $script:Reviews.Count | Should -Be 0
    }

    It "Pinned approve: an approve without -ReviewedSha is refused" {
        $out = Invoke-GhReviewerCaptured -ReviewerAgent $script:ReviewerSession -ReviewedSha "-"

        $script:exitCodeCapture | Should -Be 1
        $out | Should -Match "ReviewedSha is required"
        $script:Reviews.Count | Should -Be 0
    }

    # An approve with no ANWISA_AGENT set used to be a Write-Warning
    # (the verdict posted anyway, stamped '(unset)') - this is the regression proving it is now
    # a Deny (exit 1, nothing posted), same refusal shape as the self-approval case above.

    It "Missing ANWISA_AGENT: an approve with no ANWISA_AGENT set is refused, not warned - nothing is posted" {
        $script:ClosingIssues = @()
        $script:ClaimCommentBodies = @()

        $out = Invoke-GhReviewerCaptured -ReviewerAgent $null

        $script:exitCodeCapture | Should -Be 1
        $out | Should -Match "ANWISA_AGENT is not set"
        $out | Should -Match "cannot be attributed to a named session"
        $script:Reviews.Count | Should -Be 0
    }

    It "Missing ANWISA_AGENT: request-changes/comment are unaffected by the missing-ANWISA_AGENT refusal - only approve closes the gate" {
        $script:ClosingIssues = @()
        $script:ClaimCommentBodies = @()

        Invoke-GhReviewerCaptured -Action "request-changes" -Body "found a defect, no ANWISA_AGENT set`n`nrfg-remediation: FIX_CODE" -ReviewerAgent $null | Out-Null

        $script:exitCodeCapture | Should -Be 0
        $script:Reviews.Count | Should -Be 1
    }
}

# A cloud reviewer in the reviewer-only environment, whose proxy attaches the reviewer
# credential. No token is read or set, and every call is REST: the mock refuses any `gh pr`/`gh issue`
# subcommand, which is GraphQL and answers 403 in a cloud session.
Describe "gh-reviewer.ps1 -TokenFromProxy" {
    BeforeAll {
        $env:ANWISA_REPOSITORY_INPUTS = Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'examples/consumer/repository-inputs'
        $script:CheckScript = Join-Path (Split-Path -Parent $PSScriptRoot) "gh-reviewer.ps1"
        . $script:CheckScript -Action approve -Repo "owner/repo" -PR 0
        $script:Head = "proxyhead000000000000000000000000000000"
    }

    BeforeEach {
        $script:Reviews = [System.Collections.Generic.List[object]]::new()
        $script:Login = "reviewer-login"
        $script:PrBody = "Closes #3222"
        $script:ClaimAgent = "wrk-3222-cloud"
        $script:SeenToken = "unset"
        Mock Get-RegisteredAgentIdsInCallerAncestry { return @() }
        Mock Invoke-Gh {
            param([string[]]$GhArgs)
            if ($GhArgs[0] -ne "api") { throw "GraphQL-backed gh call in -TokenFromProxy mode: $($GhArgs -join ' ')" }
            if ($GhArgs[1] -eq "user") {
                $script:SeenToken = $env:GH_TOKEN
                return [pscustomobject]@{ ExitCode = 0; Output = "HTTP/2.0 200 OK`nContent-Type: application/json`n`n$((@{ login = $script:Login } | ConvertTo-Json -Compress))" }
            }
            if ($GhArgs[1] -eq "-X" -and $GhArgs[3] -eq "repos/owner/repo/pulls/1/reviews") {
                $bodyIdx = [array]::IndexOf($GhArgs, "-F")
                $script:Reviews.Add([pscustomobject]@{
                        Event = (@($GhArgs | Where-Object { $_ -like "event=*" })[0] -replace '^event=', '')
                        CommitId = (@($GhArgs | Where-Object { $_ -like "commit_id=*" })[0] -replace '^commit_id=', '')
                        Body = "$(Get-Content -LiteralPath ($GhArgs[$bodyIdx + 1] -replace '^body=@', '') -Raw -Encoding UTF8)"
                    })
                return [pscustomobject]@{ ExitCode = 0; Output = "{}" }
            }
            if ($GhArgs[1] -eq "repos/owner/repo/pulls/1") {
                return [pscustomobject]@{ ExitCode = 0; Output = (@{ title = "#3222: x"; body = $script:PrBody; head = @{ sha = $script:Head }; user = @{ login = "owner-login" } } | ConvertTo-Json -Compress) }
            }
            if ($GhArgs[1] -eq "repos/owner/repo/issues/3222/comments") {
                $claim = "**Task holder** (claimed via ``scripts/task-claim.ps1``).`n`n- Role: implementer`n- Agent: $($script:ClaimAgent)`n- Branch: ``feature/issue-3222```n- Time: 2026-10-10T09:42:29.0000000Z UTC"
                return [pscustomobject]@{ ExitCode = 0; Output = (@{ id = 1; body = $claim; url = "u"; author = @{ login = "owner-login" } } | ConvertTo-Json -Compress) }
            }
            if ($GhArgs[1] -like "repos/*") { return [pscustomobject]@{ ExitCode = 0; Output = "{}" } }
            throw "unexpected gh invocation in this test: $($GhArgs -join ' ')"
        }

        function script:Invoke-Proxy {
            param([string]$Action = "approve", [string]$Body = "", [string]$Agent = "rev-3222-cloud")
            $script:exitCodeCapture = $null
            $priorToken = $env:GH_TOKEN
            $env:GH_TOKEN = "session-placeholder"
            try {
                $out = & {
                    $script:exitCodeCapture = Invoke-GhReviewerMain -Action $Action -Repo "owner/repo" -PR 1 -Body $Body -ReviewedSha $script:Head `
                        -ExpectedLogin "reviewer-login" -TokenFromProxy -SecretPath (Join-Path $TestDrive "no-such-reviewer.env") `
                        -GhConfigDir (Join-Path $TestDrive "cfg-$([guid]::NewGuid().ToString('N'))") -ReviewerAgent $Agent -ReviewerModel "cloud"
                } *>&1 | Out-String
                $script:TokenAfter = $env:GH_TOKEN
            }
            finally { $env:GH_TOKEN = $priorToken }
            return (($out -replace '\s+', ' ').Trim())
        }
    }

    It "an approve posts through the reviews API pinned to the head, reading no secret file and leaving the session's GH_TOKEN" {
        Invoke-Proxy | Out-Null
        $script:exitCodeCapture | Should -Be 0
        $script:SeenToken | Should -Be "session-placeholder"
        $script:TokenAfter | Should -Be "session-placeholder"
        $script:Reviews.Count | Should -Be 1
        $script:Reviews[0].Event | Should -Be "APPROVE"
        $script:Reviews[0].CommitId | Should -Be $script:Head
        $script:Reviews[0].Body | Should -Match ([regex]::Escape("rfg-review-head: $($script:Head)"))
    }

    It "request-changes goes through the reviews API (REST), with the remediation-marker check intact" {
        Invoke-Proxy -Action "request-changes" -Body "defect" | Out-Null
        $script:exitCodeCapture | Should -Be 2
        $script:Reviews.Count | Should -Be 0
        Invoke-Proxy -Action "request-changes" -Body "defect`n`nrfg-remediation: FIX_CODE" | Out-Null
        $script:exitCodeCapture | Should -Be 0
        $script:Reviews[0].Event | Should -Be "REQUEST_CHANGES"
        $script:Reviews[0].CommitId | Should -Be $script:Head
    }

    It "a worker environment (another account behind the proxy) is refused before anything is posted" {
        $script:Login = "owner-login"
        $out = Invoke-Proxy
        $script:exitCodeCapture | Should -Be 1
        $out | Should -Match "identity check failed"
        $script:Reviews.Count | Should -Be 0
    }

    It "the claim holder is found through REST and its own approve is refused" {
        $out = Invoke-Proxy -Agent "wrk-3222-cloud"
        $script:exitCodeCapture | Should -Be 1
        $out | Should -Match "self-approval refused"
        $script:Reviews.Count | Should -Be 0
    }

    It "-TokenFromProxy with -TokenFromEnv is a usage error" {
        $script:exitCodeCapture = Invoke-GhReviewerMain -Action approve -Repo "owner/repo" -PR 1 -ReviewedSha $script:Head -TokenFromProxy -TokenFromEnv -ReviewerAgent "r" *>&1 | Select-Object -Last 1
        $script:exitCodeCapture | Should -Be 2
        $script:Reviews.Count | Should -Be 0
    }
}

Describe "Get-ClosingIssueNumbersFromText" {
    BeforeAll { . (Join-Path (Split-Path -Parent $PSScriptRoot) "lib\claim-holder.ps1") }
    It "<Case>" -ForEach @(
        @{ Case = 'bare keyword'; Text = "Closes #12"; Want = @(12) }
        @{ Case = 'keyword variants, one each'; Text = "fixes #1, Resolved: #2`nclose #1"; Want = @(1, 2) }
        @{ Case = 'same repo by name'; Text = "Fixes owner/repo#7"; Want = @(7) }
        @{ Case = 'other repo is skipped'; Text = "Fixes other/repo#7 and closes #8"; Want = @(8) }
        @{ Case = 'a mention is not a close'; Text = "Refs #9, see #10"; Want = @() }
    ) {
        @(Get-ClosingIssueNumbersFromText -Text $Text -Repo "owner/repo") | Should -Be $Want
    }
}
