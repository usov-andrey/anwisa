# Pester regression for scripts/linked-issue-check.ps1 (ported from the
# `linked-issue` job in .github/workflows/pr-hygiene.yml; closed-issue references
# now rejected, `Fixes-partial #N` recognized for an open umbrella; migrated off
# the fake-gh PATH shim under gate-canon.md Rule 1 item 2 / Rule 2, same shape as
# scripts/tests/roadmap-link-check.tests.ps1 for the sibling gate script the two
# share their label/keyword-extraction logic with).
#
# This file REPLACES the previous scripts/tests/linked-issue-check.tests.ps1, which drove the
# real script as a child process against scripts/tests/helpers/fake-gh-pr.ps1/.cmd (a
# hand-written stand-in program selected via Get-TestShim/PATH). `Mock Invoke-Gh` stands in for
# `gh` instead, and every scenario runs in-process instead of spawning a child
# powershell/pwsh per case. scripts/linked-issue-check.ps1 was the last remaining consumer of
# that shim (scripts/tests/helpers/fake-gh-pr{,.cmd,.ps1}) - migrating this file lets that
# triad be deleted outright, not merely left in place for a future caller.
#
# Self-bootstrapping for the same reason as roadmap-link-check.tests.ps1 (that file's own
# comment, not repeated in full here): scripts/tests/run-tests.ps1 discovers and runs every
# scripts/tests/*.tests.ps1 file directly rather than calling Invoke-Pester itself, so this file
# calls Invoke-Pester on itself once, guarded by $env:ANWISA_PESTER_SELFRUN against Pester's own
# discovery pass re-dot-sourcing it and recursing.
if (-not $env:ANWISA_PESTER_SELFRUN) {
    . (Join-Path $PSScriptRoot "helpers\invoke-pester-selfrun.ps1")
    Invoke-PesterSelfRunOrExit -ScriptPath $PSCommandPath
}

Describe "linked-issue-check.ps1 (Mock Invoke-Gh, no fake-gh PATH shim)" {

    BeforeAll {
        $script:CheckScript = Join-Path (Split-Path -Parent $PSScriptRoot) "linked-issue-check.ps1"

        # Dot-sourced, not invoked: linked-issue-check.ps1's own bottom-of-file guard
        # (`$MyInvocation.InvocationName -ne '.'`) only runs its top-level check when the file
        # is invoked as a program, not when dot-sourced like this - see that file's comment
        # above the guard. Dot-sourcing here is what makes `Invoke-LinkedIssueCheckMain` and
        # `Invoke-Gh` visible to `Mock` in this scope. -PRNumber 0 only satisfies the script's
        # own [Parameter(Mandatory)] binding for THIS dot-source statement - it is never read:
        # the guard's InvocationName check is what actually gates the top-level call that would
        # use it, and dot-sourcing skips that call entirely. Every real scenario below supplies
        # its own -PRNumber straight to Invoke-LinkedIssueCheckMain. Done inside BeforeAll, not
        # at file top level, and the two helper functions below likewise defined inside
        # BeforeAll: same Discovery-vs-Run scope split roadmap-link-check.tests.ps1's own
        # BeforeAll comment documents (reproduced there: a top-level dot-source or function left
        # Invoke-Gh / the helper undiscoverable to Mock/It with "CommandNotFoundException").
        . $script:CheckScript -PRNumber 0

        # Extended with three optional fields the OLD helper never carried
        # (Title, ClosingIssueRefs, CommitMessages) - every pre-existing call site below passes
        # none of them, so it gets title="", closingIssuesReferences=[] and commits=[], exactly
        # as if the field were absent from a real `gh pr view` response missing those keys;
        # Invoke-LinkedIssueCheckMain's new title/commit/ground-truth cross-check reads all
        # three as empty and never fires, so no pre-existing test's expected outcome changes.
        function script:New-PrJson(
            [string]$Body,
            [string[]]$Labels = @(),
            [string]$Title = "",
            [int[]]$ClosingIssueRefs = @(),
            [string[]]$CommitMessages = @(),
            [string]$CreatedAt = ""
        ) {
            $obj = [pscustomobject]@{
                createdAt               = $CreatedAt
                body                    = $Body
                labels                  = @($Labels | ForEach-Object { [pscustomobject]@{ name = $_ } })
                title                   = $Title
                closingIssuesReferences = @($ClosingIssueRefs | ForEach-Object { [pscustomobject]@{ number = $_ } })
                commits                 = @($CommitMessages | ForEach-Object {
                        $parts = $_ -split "`n`n", 2
                        [pscustomobject]@{
                            # Fixture placeholder, not a real commit SHA (low-entropy on purpose:
                            # descriptive text + zero-padding, so scripts/publish-scan.ps1's
                            # high-entropy-token scan does not flag it - see other scripts/tests
                            # fixtures for the same convention, e.g. gh-reviewer.tests.ps1).
                            oid             = "fixturecommitoid0000000000000000000000"
                            messageHeadline = $parts[0]
                            messageBody     = if ($parts.Count -gt 1) { $parts[1] } else { "" }
                        }
                    })
            }
            return ($obj | ConvertTo-Json -Depth 10 -Compress)
        }

        # The exact GraphQL error text `gh issue view` returns for a number that does
        # not resolve to a real issue in the target repository - reproduced verbatim from a
        # real incident (another repository's issue named without a repo prefix in a PR
        # body). Defined here, not inline in an It block, for the same
        # Discovery-vs-Run scoping reason New-PrJson above is.
        function script:New-UnresolvableGhResult([string]$n) {
            return [pscustomobject]@{
                ExitCode = 1
                Output   = ""
                StdErr   = "GraphQL: Could not resolve to an issue or pull request with the number of $n. (repository.issue)"
            }
        }
    }

    BeforeEach {
        # A capture, not a constant: each It below reassigns $script:PrJson / $script:IssueStates
        # before the call it drives, and the mock body (a closure over these two script-scoped
        # variables) reads whatever the current test just set - this is what replaces the old
        # shim's per-PR-number JSON scratch files, same as roadmap-link-check.tests.ps1's own
        # BeforeEach.
        $script:PrJson = $null
        $script:IssueStates = @{}
        $script:IssueLabels = @{}
        $script:IssuePulls = @()
        $script:IssueEvents = @{}

        Mock Invoke-Gh {
            param([string[]]$GhArgs)
            if ($GhArgs[0] -eq 'pr' -and $GhArgs[1] -eq 'view') {
                return [pscustomobject]@{ ExitCode = 0; Output = $script:PrJson; StdErr = '' }
            }
            if ($GhArgs[0] -eq 'issue' -and $GhArgs[1] -eq 'view') {
                $n = $GhArgs[2]
                # Throws rather than defaulting to a state, same "a run that cannot determine
                # the answer is a failure, not a silent pass" contract the old shim's own
                # comment named (skill dev-process 1.4) - a test case that forgets to
                # seed an issue number fails loudly instead of quietly reading the wrong state.
                if (-not $script:IssueStates.ContainsKey($n)) {
                    throw "unseeded issue #$n in this test - seed it via `$script:IssueStates"
                }
                $lbls = if ($script:IssueLabels.ContainsKey($n)) { @($script:IssueLabels[$n] | ForEach-Object { [pscustomobject]@{ name = $_ } }) } else { @() }
                $kind = if ($script:IssuePulls -contains $n) { 'pull' } else { 'issues' }
                $json = ([pscustomobject]@{ state = $script:IssueStates[$n]; labels = $lbls; url = "https://github.com/example/repo/$kind/$n" } | ConvertTo-Json -Compress -Depth 5)
                return [pscustomobject]@{ ExitCode = 0; Output = $json; StdErr = '' }
            }
            if ($GhArgs[0] -eq 'api' -and $GhArgs[1] -match '/issues/(?<n>\d+)/events$') {
                $ev = if ($script:IssueEvents.ContainsKey($Matches['n'])) { @($script:IssueEvents[$Matches['n']]) } else { @() }
                return [pscustomobject]@{ ExitCode = 0; Output = (ConvertTo-Json -InputObject @(, $ev) -Compress -Depth 5); StdErr = '' }
            }
            throw "unexpected gh invocation in this test: $($GhArgs -join ' ')"
        }
    }

    It "A PR body with 'Closes #N' pointing at an OPEN issue passes" {
        $script:PrJson = New-PrJson -Body "Closes #12`n`nSome description."
        $script:IssueStates["12"] = "OPEN"

        $exitCode = Invoke-LinkedIssueCheckMain -PRNumber 701 -Repo "example/repo"

        $exitCode | Should -Be 0
    }

    It "A PR body with 'Closes: #N' (colon form GitHub itself accepts) passes - regression for a real false red" {
        $script:PrJson = New-PrJson -Body "Closes: #676`n`nSome description."
        $script:IssueStates["676"] = "OPEN"

        $exitCode = Invoke-LinkedIssueCheckMain -PRNumber 708 -Repo "example/repo"

        $exitCode | Should -Be 0
    }

    It "A PR body with narrative past tense 'Fixed #N' passes (same keyword set GitHub recognizes), open issue" {
        $script:PrJson = New-PrJson -Body "This PR: Fixed #45 finally."
        $script:IssueStates["45"] = "OPEN"

        $exitCode = Invoke-LinkedIssueCheckMain -PRNumber 702 -Repo "example/repo"

        $exitCode | Should -Be 0
    }

    It "a keyword split across a markdown line wrap ('...also closed`n#N).') is NOT treated as a closing keyword - a real false positive, #N already CLOSED" {
        # Reproduces a real PR body shape verbatim: a real 'Closes #N' reference plus separate
        # prose, wrapped by markdown, where the word "closed" happens to end one line and
        # "#M)." begins the next - #M is already CLOSED (correctly, by a different PR) and was
        # never meant as a closing keyword here. Before the fix, `\s*` matched the `\n`
        # between them, the gate misread this as 'Closes #M', and failed the whole PR outright
        # because #M was already CLOSED - even though the real 'Closes #N' below was fine.
        $script:PrJson = New-PrJson -Body @'
Closes #91

Also ports the deeper worker/dispatcher/reviewer/skill cut that also closed
#55). Verified against the current harness.
'@
        $script:IssueStates["91"] = "OPEN"
        $script:IssueStates["55"] = "CLOSED"

        $exitCode = Invoke-LinkedIssueCheckMain -PRNumber 517 -Repo "example/repo"

        # Passes on the real 'Closes #N' - #M must never even be looked up, because the
        # line-wrapped "closed`n#M" no longer matches the closing-keyword regex at all.
        $exitCode | Should -Be 0
        Should -Invoke Invoke-Gh -ParameterFilter { $GhArgs[0] -eq 'issue' -and $GhArgs[2] -eq '55' } -Times 0 -Exactly
    }

    It "a keyword and '#N' split across a line break, with NO other valid closing keyword, is treated as no closing keyword at all (falls through to the plain 'does not close any issue' failure, not the already-CLOSED message)" {
        $script:PrJson = New-PrJson -Body @'
Also ports the deeper worker/dispatcher/reviewer/skill cut that also closed
#55). Verified against the current harness.
'@
        $script:IssueStates["55"] = "CLOSED"

        $script:exitCodeCapture = $null
        $out = & { $script:exitCodeCapture = Invoke-LinkedIssueCheckMain -PRNumber 51701 -Repo "example/repo" } 6>&1 | Out-String

        $script:exitCodeCapture | Should -Be 1
        $out | Should -Match "does not close any issue"
        $out | Should -Not -Match "already CLOSED"
    }

    It "A PR body with no closing keyword and no no-issue label fails" {
        $script:PrJson = New-PrJson -Body "Just a description, no issue reference."

        $script:exitCodeCapture = $null
        $out = & { $script:exitCodeCapture = Invoke-LinkedIssueCheckMain -PRNumber 703 -Repo "example/repo" } 6>&1 | Out-String

        $script:exitCodeCapture | Should -Be 1
        $out | Should -Match "Closes\s+#N"
    }

    It "The no-issue label exempts a PR with no closing keyword, with no issue lookup" {
        $script:PrJson = New-PrJson -Body "Typo fix, no issue." -Labels @("no-issue")

        $exitCode = Invoke-LinkedIssueCheckMain -PRNumber 704 -Repo "example/repo"

        $exitCode | Should -Be 0
        # Only the "pr view" call happens - the no-issue exemption returns before any "issue
        # view" lookup, so Invoke-Gh is called exactly once, not twice.
        Should -Invoke Invoke-Gh -Times 1 -Exactly
    }

    It "A label that merely CONTAINS no-issue as a substring (x-no-issue) does NOT exempt" {
        $script:PrJson = New-PrJson -Body "no closing keyword here" -Labels @("x-no-issue")

        $exitCode = Invoke-LinkedIssueCheckMain -PRNumber 705 -Repo "example/repo"

        $exitCode | Should -Be 1
    }

    It "A null PR body does not crash - treated as empty, still red without no-issue" {
        $script:PrJson = New-PrJson -Body $null

        $exitCode = Invoke-LinkedIssueCheckMain -PRNumber 706 -Repo "example/repo"

        $exitCode | Should -Be 1
    }

    It "gh pr view failing (network/auth/rate limit) surfaces as an infra error, exit 2" {
        # The stderr-banner concern (a realistic non-error stderr line on an
        # otherwise-successful gh call) lived in the OLD harness mechanism, which parsed raw
        # stdout+stderr text through ConvertFrom-Json - a real failure mode of driving `gh` as a
        # child process. Under `Mock Invoke-Gh`, Invoke-Gh itself (including its own
        # stdout/stderr-splitting internals) is replaced outright, so that
        # split is no longer reachable from a test at this level - the same displacement
        # scripts/tests/roadmap-link-check.tests.ps1 and scripts/tests/pr-overlap-gate.tests.ps1
        # already accepted for the identical function shape. What IS still reachable and still
        # worth pinning here: a `gh` call that fails outright must not be swallowed into a false
        # green.
        Mock Invoke-Gh {
            param([string[]]$GhArgs)
            return [pscustomobject]@{ ExitCode = 1; Output = ""; StdErr = "gh: rate limit exceeded" }
        }

        $exitCode = Invoke-LinkedIssueCheckMain -PRNumber 707 -Repo "example/repo"

        $exitCode | Should -Be 2
    }

    # --- closed-issue closing keywords rejected; Fixes-partial for an open umbrella ---

    It "'Closes #N' pointing at an ALREADY-CLOSED issue is a hard failure, named in the message" {
        $script:PrJson = New-PrJson -Body "Closes #351's own migration-progress gap named in #677 (umbrella stays open)."
        $script:IssueStates["351"] = "CLOSED"
        $script:IssueStates["677"] = "OPEN"

        $script:exitCodeCapture = $null
        $out = & { $script:exitCodeCapture = Invoke-LinkedIssueCheckMain -PRNumber 709 -Repo "example/repo" } 6>&1 | Out-String

        $script:exitCodeCapture | Should -Be 1
        $out | Should -Match "#351"
        $out | Should -Match "CLOSED"
    }

    It "'Closes #N' pointing at a MERGED pull request is a hard failure, not a valid closing reference" {
        $script:PrJson = New-PrJson -Body "Closes #12`n`nThe number resolves to a merged pull request, not an open issue."
        $script:IssueStates["12"] = "MERGED"

        $script:exitCodeCapture = $null
        $out = & { $script:exitCodeCapture = Invoke-LinkedIssueCheckMain -PRNumber 542 -Repo "example/repo" } 6>&1 | Out-String

        $script:exitCodeCapture | Should -Be 1
        $out | Should -Match "#12"
        $out | Should -Match "MERGED"
    }

    It "'Fixes-partial #N' pointing at an OPEN umbrella passes, with no closing keyword at all" {
        $script:PrJson = New-PrJson -Body "Fixes-partial #677`n`nSecond migration tranche under the open umbrella."
        $script:IssueStates["677"] = "OPEN"

        $exitCode = Invoke-LinkedIssueCheckMain -PRNumber 710 -Repo "example/repo"

        $exitCode | Should -Be 0
    }

    It "'Fixes-partial #N' pointing at a CLOSED issue fails, with a distinct message" {
        $script:PrJson = New-PrJson -Body "Fixes-partial #351`n`nBogus - #351 isn't a live umbrella."
        $script:IssueStates["351"] = "CLOSED"

        $script:exitCodeCapture = $null
        $out = & { $script:exitCodeCapture = Invoke-LinkedIssueCheckMain -PRNumber 711 -Repo "example/repo" } 6>&1 | Out-String

        $script:exitCodeCapture | Should -Be 1
        $out | Should -Match "Fixes-partial"
    }

    It "historical: a real PR body as actually merged - Fixes-partial #N (open) as first line, PLUS the ritual 'Closes #M...' sentence - does NOT pass. The bad closing-keyword reference is a hard failure independent of the valid Fixes-partial elsewhere." {
        $pr736Body = @'
Fixes-partial #677 (umbrella stays open per AC-3 - counter not yet at N)

Second migration tranche under issue #677's own AC-2 (gate-canon.md Rule 2, gate migration by
displacement), continuing past PR #688's first tranche.

Closes #351's own migration-progress gap named in #677 (umbrella stays open).
'@
        $script:PrJson = New-PrJson -Body $pr736Body
        $script:IssueStates["677"] = "OPEN"
        $script:IssueStates["351"] = "CLOSED"

        $exitCode = Invoke-LinkedIssueCheckMain -PRNumber 736 -Repo "example/repo"

        $exitCode | Should -Be 1
    }

    It "if that body dropped the ritual 'Closes #M...' sentence and kept only its own Fixes-partial #N line, the gate WOULD pass - proving the legitimate form alone is sufficient" {
        $pr736FixedBody = @'
Fixes-partial #677 (umbrella stays open per AC-3 - counter not yet at N)

Second migration tranche under issue #677's own AC-2 (gate-canon.md Rule 2, gate migration by
displacement), continuing past PR #688's first tranche.
'@
        $script:PrJson = New-PrJson -Body $pr736FixedBody
        $script:IssueStates["677"] = "OPEN"

        $exitCode = Invoke-LinkedIssueCheckMain -PRNumber 73601 -Repo "example/repo"

        $exitCode | Should -Be 0
    }

    # --- negation ("does not fix #N") and a cross-repository issue number no longer
    # hard-fail the check with exit 2 ---

    It "a real 'Closes #N' PLUS a negated 'does not fix #M' naming a cross-repo/nonexistent issue - passes, not exit 2" {
        $script:PrJson = New-PrJson -Body @'
Closes #38.

What this PR intentionally does NOT do: Does not fix #718 (auto-narrowing works as designed).
'@
        $script:IssueStates["38"] = "OPEN"

        Mock Invoke-Gh {
            param([string[]]$GhArgs)
            if ($GhArgs[0] -eq 'pr' -and $GhArgs[1] -eq 'view') {
                return [pscustomobject]@{ ExitCode = 0; Output = $script:PrJson; StdErr = '' }
            }
            if ($GhArgs[0] -eq 'issue' -and $GhArgs[1] -eq 'view') {
                $n = $GhArgs[2]
                if ($n -eq '718') { return (New-UnresolvableGhResult $n) }
                if (-not $script:IssueStates.ContainsKey($n)) {
                    throw "unseeded issue #$n in this test - seed it via `$script:IssueStates"
                }
                $json = ([pscustomobject]@{ state = $script:IssueStates[$n] } | ConvertTo-Json -Compress)
                return [pscustomobject]@{ ExitCode = 0; Output = $json; StdErr = '' }
            }
            throw "unexpected gh invocation in this test: $($GhArgs -join ' ')"
        }

        $exitCode = Invoke-LinkedIssueCheckMain -PRNumber 745 -Repo "example/repo"

        $exitCode | Should -Be 0
    }

    It "a lone 'does not fix #N' with N unresolvable and no other closing reference is a plain semantic failure (exit 1), not exit 2" {
        $script:PrJson = New-PrJson -Body "Does not fix #718 (out of scope, see the umbrella issue's own boundaries)."

        Mock Invoke-Gh {
            param([string[]]$GhArgs)
            if ($GhArgs[0] -eq 'pr' -and $GhArgs[1] -eq 'view') {
                return [pscustomobject]@{ ExitCode = 0; Output = $script:PrJson; StdErr = '' }
            }
            if ($GhArgs[0] -eq 'issue' -and $GhArgs[1] -eq 'view') {
                return (New-UnresolvableGhResult $GhArgs[2])
            }
            throw "unexpected gh invocation in this test: $($GhArgs -join ' ')"
        }

        $exitCode = Invoke-LinkedIssueCheckMain -PRNumber 746 -Repo "example/repo"

        $exitCode | Should -Be 1
    }

    It "an unresolvable number inside 'Fixes-partial #N' is likewise skipped, not a hard fail - falls through to the plain 'does not close any issue' failure" {
        $script:PrJson = New-PrJson -Body "Fixes-partial #718`n`nProse referencing a number this repo does not have."

        Mock Invoke-Gh {
            param([string[]]$GhArgs)
            if ($GhArgs[0] -eq 'pr' -and $GhArgs[1] -eq 'view') {
                return [pscustomobject]@{ ExitCode = 0; Output = $script:PrJson; StdErr = '' }
            }
            if ($GhArgs[0] -eq 'issue' -and $GhArgs[1] -eq 'view') {
                return (New-UnresolvableGhResult $GhArgs[2])
            }
            throw "unexpected gh invocation in this test: $($GhArgs -join ' ')"
        }

        $exitCode = Invoke-LinkedIssueCheckMain -PRNumber 747 -Repo "example/repo"

        $exitCode | Should -Be 1
    }

    It "A real gh failure unrelated to issue resolution (rate limit) still surfaces as exit 2, even when it happens inside the closing-keyword lookup - only the ONE 'Could not resolve' case is narrowed" {
        $script:PrJson = New-PrJson -Body "Closes #12`n`nSome description."

        Mock Invoke-Gh {
            param([string[]]$GhArgs)
            if ($GhArgs[0] -eq 'pr' -and $GhArgs[1] -eq 'view') {
                return [pscustomobject]@{ ExitCode = 0; Output = $script:PrJson; StdErr = '' }
            }
            if ($GhArgs[0] -eq 'issue' -and $GhArgs[1] -eq 'view') {
                return [pscustomobject]@{ ExitCode = 1; Output = ""; StdErr = "gh: rate limit exceeded" }
            }
            throw "unexpected gh invocation in this test: $($GhArgs -join ' ')"
        }

        $exitCode = Invoke-LinkedIssueCheckMain -PRNumber 748 -Repo "example/repo"

        $exitCode | Should -Be 2
    }

    # --- `gh pr view --json body` returns the PR body
    # VERBATIM, HTML comments included - a worker who opens a PR and leaves
    # .github/pull_request_template.md's own guidance comment untouched (never filled in
    # "Closes #") must NOT accidentally pass this gate just because the template's own example
    # text happens to contain a keyword+#N shape. This drives the actual template file on disk
    # through the real gate, not a hand-typed fixture - a future edit to the template that
    # reintroduces a real "#<digits>" next to fix/close/resolve/Fixes-partial (even inside an
    # HTML comment) fails this test immediately.
    It "the PR template's own untouched body (Closes # left blank) does not false-pass the gate via its own guidance comment" {
        $repoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
        $templateBody = Get-Content (Join-Path $repoRoot ".github/pull_request_template.md") -Raw

        $script:PrJson = New-PrJson -Body $templateBody

        $script:exitCodeCapture = $null
        $out = & { $script:exitCodeCapture = Invoke-LinkedIssueCheckMain -PRNumber 96601 -Repo "example/repo" } 6>&1 | Out-String

        # Must fail (no real issue reference yet) - and, more specifically, must NOT fail via an
        # unseeded-issue-state exception (which would mean the template's own comment WAS parsed
        # as a closing/partial reference, only failing here because the test's mock has no state
        # seeded for whatever number it grabbed).
        $script:exitCodeCapture | Should -Be 1
        $out | Should -Match "does not close any issue"
    }

    # --- docs/roles/worker.md step 4 must prescribe forms this gate actually
    # accepts, in both directions - a full-issue PR's `Closes #<issue>` and a partial/umbrella
    # tranche's `part of #<issue>` + `no-issue` label (`Fixes-partial #N` self-
    # closes on merge via GitHub's own parser, so worker.md must NOT recommend it for new PRs,
    # even though this gate still recognizes it for old, already-merged PRs - see the
    # Get-FixesPartialIssueNumbers comment in linked-issue-check.ps1). ---

    It "case 1: worker.md's prescribed full-issue form - 'Closes #N' against an OPEN issue - passes" {
        $script:PrJson = New-PrJson -Body "Closes #1012`n`nFixes the step-4 PR-reference wording."
        $script:IssueStates["1012"] = "OPEN"

        $exitCode = Invoke-LinkedIssueCheckMain -PRNumber 101201 -Repo "example/repo"

        $exitCode | Should -Be 0
    }

    It "case 2: worker.md's prescribed partial-tranche form - 'part of #N' plus the no-issue label - passes without any issue lookup (part of, not Fixes-partial)" {
        $script:PrJson = New-PrJson -Body "part of #677`n`nOne tranche of the still-open umbrella." -Labels @("no-issue")
        $script:IssueStates["677"] = "OPEN"
        $script:IssueLabels["677"] = @("umbrella")

        $exitCode = Invoke-LinkedIssueCheckMain -PRNumber 101202 -Repo "example/repo"

        $exitCode | Should -Be 0
    }

    # --- part of / progress on / see + no-issue is for an umbrella only ---

    It "'part of #N' + no-issue on an OPEN non-umbrella task fails" {
        $script:PrJson = New-PrJson -Body "part of #2700`n`nA tranche." -Labels @("no-issue")
        $script:IssueStates["2700"] = "OPEN"
        $script:IssueLabels["2700"] = @("type:process")

        $script:exitCodeCapture = $null
        $out = & { $script:exitCodeCapture = Invoke-LinkedIssueCheckMain -PRNumber 280201 -Repo "example/repo" } 6>&1 | Out-String

        $script:exitCodeCapture | Should -Be 1
        $out | Should -Match "non-umbrella"
        $out | Should -Match "#2700"
    }

    It "'progress on' and 'see' on an OPEN non-umbrella task fail the same way" {
        $script:IssueStates["2700"] = "OPEN"
        foreach ($phrase in @("progress on #2700", "see #2700")) {
            $script:PrJson = New-PrJson -Body "$phrase`n`nText." -Labels @("no-issue")
            $script:exitCodeCapture = $null
            & { $script:exitCodeCapture = Invoke-LinkedIssueCheckMain -PRNumber 280202 -Repo "example/repo" } 6>&1 | Out-Null
            $script:exitCodeCapture | Should -Be 1
        }
    }

    It "a CLOSED task named with 'part of' is not a task to resolve - passes" {
        $script:PrJson = New-PrJson -Body "part of #2700" -Labels @("no-issue")
        $script:IssueStates["2700"] = "CLOSED"

        Invoke-LinkedIssueCheckMain -PRNumber 280203 -Repo "example/repo" | Should -Be 0
    }

    It "a cross-repo 'part of owner/repo#N' is not read as a task of this repo - passes without lookup" {
        $script:PrJson = New-PrJson -Body "part of other/repo#2700" -Labels @("no-issue")

        Invoke-LinkedIssueCheckMain -PRNumber 280204 -Repo "example/repo" | Should -Be 0
        Should -Invoke Invoke-Gh -Times 1 -Exactly
    }

    It "several references - one umbrella and one non-umbrella - fail on the non-umbrella" {
        $script:PrJson = New-PrJson -Body "part of #677`n`nsee #2700" -Labels @("no-issue")
        $script:IssueStates["677"] = "OPEN"
        $script:IssueLabels["677"] = @("umbrella")
        $script:IssueStates["2700"] = "OPEN"

        Invoke-LinkedIssueCheckMain -PRNumber 280205 -Repo "example/repo" | Should -Be 1
    }

    It "an umbrella label added after the PR was opened does not exempt 'part of #N' - fails, text says Closes + follow-up" {
        $script:PrJson = New-PrJson -Body "part of #57`n`nA tranche." -Labels @("no-issue") -CreatedAt "2026-10-13T14:00:00Z"
        $script:IssueStates["57"] = "OPEN"
        $script:IssueLabels["57"] = @("umbrella")
        $script:IssueEvents["57"] = @([pscustomobject]@{ event = "labeled"; label = [pscustomobject]@{ name = "umbrella" }; created_at = "2026-10-13T14:27:00Z" })

        $script:exitCodeCapture = $null
        $out = & { $script:exitCodeCapture = Invoke-LinkedIssueCheckMain -PRNumber 330301 -Repo "example/repo" } 6>&1 | Out-String

        $script:exitCodeCapture | Should -Be 1
        $out | Should -Match "Closes #N"
        $out | Should -Match "follow-up issue"
        $out | Should -Not -Match "labeled umbrella"
    }

    It "an umbrella label that predates the PR still exempts 'part of #N'" {
        $script:PrJson = New-PrJson -Body "part of #677" -Labels @("no-issue") -CreatedAt "2026-10-13T14:00:00Z"
        $script:IssueStates["677"] = "OPEN"
        $script:IssueLabels["677"] = @("umbrella")
        $script:IssueEvents["677"] = @([pscustomobject]@{ event = "labeled"; label = [pscustomobject]@{ name = "umbrella" }; created_at = "2026-09-01T10:00:00Z" })

        Invoke-LinkedIssueCheckMain -PRNumber 330302 -Repo "example/repo" | Should -Be 0
    }

    It "'see #N' where N is an OPEN pull request (not a task) + no-issue passes" {
        $script:PrJson = New-PrJson -Body "see #2790`n`nSibling PR." -Labels @("no-issue")
        $script:IssueStates["2790"] = "OPEN"
        $script:IssuePulls = @("2790")

        Invoke-LinkedIssueCheckMain -PRNumber 280206 -Repo "example/repo" | Should -Be 0
    }

    It "'Refs #N' (a citation) + no-issue on a non-umbrella task still passes" {
        $script:PrJson = New-PrJson -Body "Refs #2700" -Labels @("no-issue")

        Invoke-LinkedIssueCheckMain -PRNumber 280206 -Repo "example/repo" | Should -Be 0
    }

    It "a PR that closes an OPEN task and cites another with 'see' passes" {
        $script:PrJson = New-PrJson -Body "Closes #2701`n`nsee #2700" -Labels @("no-issue")
        $script:IssueStates["2700"] = "OPEN"

        Invoke-LinkedIssueCheckMain -PRNumber 280207 -Repo "example/repo" | Should -Be 0
    }

    It "case 2 (negative): 'part of #N' WITHOUT the no-issue label is not a recognized closing/partial reference and fails, guided toward 'part of #N' + the label" {
        $script:PrJson = New-PrJson -Body "part of #677`n`nOne tranche of the still-open umbrella."

        $script:exitCodeCapture = $null
        $out = & { $script:exitCodeCapture = Invoke-LinkedIssueCheckMain -PRNumber 101203 -Repo "example/repo" } 6>&1 | Out-String

        $script:exitCodeCapture | Should -Be 1
        $out | Should -Match "part of #N"
        $out | Should -Match "no-issue"
    }

    It "case 2 (negative): 'Refs #N' without the no-issue label fails the same way - a form the gate rejects" {
        $script:PrJson = New-PrJson -Body "Refs #677`n`nSee the umbrella issue for context."

        $script:exitCodeCapture = $null
        $out = & { $script:exitCodeCapture = Invoke-LinkedIssueCheckMain -PRNumber 101204 -Repo "example/repo" } 6>&1 | Out-String

        $script:exitCodeCapture | Should -Be 1
        $out | Should -Match "does not close any issue"
    }

    It "case 3: Sortie prompt closes the issue, worker.md scopes the no-closing-keyword rule to a PR number" {
        $repoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
        $workerRoleDoc = Get-Content (Join-Path $repoRoot "docs/roles/worker.md") -Raw
        $sortiePrompt = Get-Content (Join-Path $repoRoot "scripts/anwisa/mac/WORKFLOW.md") -Raw

        # The exact defect once reported: "references the issue without a closing keyword"
        # (no qualifier at all) must never reappear.
        $workerRoleDoc | Should -Not -Match "references the issue without a closing"
        $sortiePrompt | Should -Not -Match "references the issue without a closing"
        # The corrected text names the accepted issue-closing form and scopes the
        # no-closing-keyword rule to a PR number, not the issue.
        $sortiePrompt | Should -Match 'body starts with `Closes #<issue number>`'
        $workerRoleDoc | Should -Match "PR \*\*number\*\*"
        # worker.md must not name the deprecated `Fixes-partial` form
        # at all, even as a "don't do this" aside - it self-closes on merge regardless of the
        # suffix, so any mention risks a worker copy-pasting it.
        $workerRoleDoc | Should -Not -Match "Fixes-partial"
        $sortiePrompt | Should -Not -Match "Fixes-partial"
    }

    # --- the body's declared "not closing" intent (Refs/Part of/see/
    # progress on #N) cross-checked against the PR TITLE, every branch COMMIT, and GitHub's own
    # closingIssuesReferences - any one of the three contradicting the declared intent is a hard
    # failure, unconditionally (even under the no-issue label), naming where the contradiction
    # sits. Reproduces the three real cases in linked-issue-check.ps1's header: title+commit,
    # title only (keyword directly against `(#N)` with no colon or space), and the reviewer's
    # negated-heading case (a negated body heading is still keyword+#N to GitHub's real
    # parser, hidden from the OLD check by the no-issue label). ---

    It "body says 'Refs #N' but the PR TITLE carries a closing keyword for the same #N - hard failure naming the title, even though no branch commit does" {
        # A real PR's exact shape: title is 'fix(#N): ...' - keyword directly against '(#N)',
        # no colon or space at all (the gap a sweep found this gate's old regex missed).
        $script:PrJson = New-PrJson `
            -Body "Refs #1117 (AC-2)`n`nProgress on the shift-velocity commit path." `
            -Title "fix(#1117): shift-velocity CSV commit path" `
            -CommitMessages @("fix: shift-velocity CSV commit path`n`nNo issue keyword in this commit body at all.")

        $script:exitCodeCapture = $null
        $out = & { $script:exitCodeCapture = Invoke-LinkedIssueCheckMain -PRNumber 116101 -Repo "example/repo" } 6>&1 | Out-String

        $script:exitCodeCapture | Should -Be 1
        $out | Should -Match "#1117"
        $out | Should -Match "PR title"
    }

    It "body says 'Refs #N' but a BRANCH COMMIT carries a closing keyword for the same #N - hard failure naming the commit, even though the title does not" {
        # A real PR's exact shape: body said 'Refs #N', a branch commit (written before the
        # body's intent changed to Refs) still said 'Closes #N' - folded into the squash
        # commit message on merge regardless of the body's later, corrected intent.
        $script:PrJson = New-PrJson `
            -Body "Refs #949`n`nverify-profile.ps1 -Repo comma split for bash-step callers." `
            -Title "fix: verify-profile.ps1 -Repo comma split for bash-step callers" `
            -CommitMessages @("Closes #949`n`nEarlier commit, written before the body's intent changed to Refs.")

        $script:exitCodeCapture = $null
        $out = & { $script:exitCodeCapture = Invoke-LinkedIssueCheckMain -PRNumber 116102 -Repo "example/repo" } 6>&1 | Out-String

        $script:exitCodeCapture | Should -Be 1
        $out | Should -Match "#949"
        $out | Should -Match "branch commit"
    }

    It "body says 'Refs #N' and GitHub's own closingIssuesReferences already names #N - hard failure naming GitHub's ground truth, even under the no-issue label (negated-heading case)" {
        # The reviewer's neighbor case: a negated body heading ('...why this PR does not close
        # #N...') is still keyword+#N to GitHub's real parser. The no-issue label used to
        # skip this whole check before it ever looked - this proves it no longer does.
        $script:PrJson = New-PrJson `
            -Body "Refs #1154`n`n## Remaining work / why this PR does not close #1154 yet`n`nDetails." `
            -Labels @("no-issue") `
            -ClosingIssueRefs @(1154)

        $script:exitCodeCapture = $null
        $out = & { $script:exitCodeCapture = Invoke-LinkedIssueCheckMain -PRNumber 116103 -Repo "example/repo" } 6>&1 | Out-String

        $script:exitCodeCapture | Should -Be 1
        $out | Should -Match "#1154"
        $out | Should -Match "closingIssuesReferences"
    }

    It "consistent case: body says 'Closes #N' (not Refs/Part of) and a branch commit ALSO says 'Closes #N' for the same issue - no contradiction, passes green" {
        $script:PrJson = New-PrJson `
            -Body "Closes #1161`n`nAdds the title/commit/ground-truth cross-check." `
            -Title "feat(#1161): title/commit/ground-truth cross-check for linked-issue-check" `
            -CommitMessages @("feat: title/commit/ground-truth cross-check`n`nCloses #1161 as intended - consistent with the body.") `
            -ClosingIssueRefs @(1161)
        $script:IssueStates["1161"] = "OPEN"

        $exitCode = Invoke-LinkedIssueCheckMain -PRNumber 116104 -Repo "example/repo"

        $exitCode | Should -Be 0
    }

    It "a commit message quoting a keyword+#N pair in BACKTICKS while discussing this gate's own history does not self-trigger the cross-check (a real commit quoted `` `Closes #N` `` verbatim as an example)" {
        $script:PrJson = New-PrJson `
            -Body "part of #1117 (AC-2/AC-3)`n`nLight-gates cleanup, no behavior change to #1117's own status." `
            -Labels @("no-issue") `
            -Title "fix: address round-2 review on PR #1131" `
            -CommitMessages @("fix: address round-2 review`n`nThe PR body's ``Refs #1117`` vs ``Closes #1117`` finding (linked-issue check) is left untouched here.")
        $script:IssueStates["1117"] = "OPEN"
        $script:IssueLabels["1117"] = @("umbrella")

        $exitCode = Invoke-LinkedIssueCheckMain -PRNumber 116105 -Repo "example/repo"

        $exitCode | Should -Be 0
    }

    # --- review findings on the cross-check ---

    It "a body that mentions 'Refs #N' mid-body AND separately, affirmatively closes the same #N is the gate's own consistent case, not a contradiction - passes green" {
        $script:PrJson = New-PrJson `
            -Body "Refs #970 (background).`n`nSome unrelated narrative text.`n`nCloses #970" `
            -Title "feat(#970): the actual fix" `
            -CommitMessages @("feat(#970): the actual fix`n`nCloses #970 as intended.") `
            -ClosingIssueRefs @(970)
        $script:IssueStates["970"] = "OPEN"

        $exitCode = Invoke-LinkedIssueCheckMain -PRNumber 109001 -Repo "example/repo"

        $exitCode | Should -Be 0
    }

    It "the negated-heading neighbor case still fails - a negated 'does not close #N' heading is NOT an affirmative closing line and must not be subtracted from the declared non-closing set" {
        $script:PrJson = New-PrJson `
            -Body "Refs #1154`n`n## Remaining work / why this PR does not close #1154 yet`n`nDetails." `
            -Labels @("no-issue") `
            -ClosingIssueRefs @(1154)

        $script:exitCodeCapture = $null
        $out = & { $script:exitCodeCapture = Invoke-LinkedIssueCheckMain -PRNumber 115401 -Repo "example/repo" } 6>&1 | Out-String

        $script:exitCodeCapture | Should -Be 1
        $out | Should -Match "#1154"
    }

    It "body declares 'part of #N' but a branch commit carries 'Fixes-partial #N' - GitHub's real parser still closes on Fixes-partial - hard failure naming the commit" {
        $script:PrJson = New-PrJson `
            -Body "part of #1161`n`nOne tranche of the still-open umbrella." `
            -Title "feat: one tranche of #1161" `
            -CommitMessages @("feat: one tranche`n`nFixes-partial #1161 as this tranche's contribution.")

        $script:exitCodeCapture = $null
        $out = & { $script:exitCodeCapture = Invoke-LinkedIssueCheckMain -PRNumber 116106 -Repo "example/repo" } 6>&1 | Out-String

        $script:exitCodeCapture | Should -Be 1
        $out | Should -Match "#1161"
        $out | Should -Match "branch commit"
    }

    It "a body that closes an OPEN #N and separately quotes a conventional-commit subject for a CLOSED #M inside a code span (``fix(#M): ...`` as an example) does not false-fail the closed-issue body scan - passes green" {
        $script:PrJson = New-PrJson `
            -Body "Closes #1161`n`nSee the PR #1131 case: its title quoted a code span, ``fix(#1117): ...``, as a direct example of the gap this PR fixes." `
            -ClosingIssueRefs @(1161)
        $script:IssueStates["1161"] = "OPEN"
        $script:IssueStates["1117"] = "CLOSED"

        $exitCode = Invoke-LinkedIssueCheckMain -PRNumber 117201 -Repo "example/repo"

        $exitCode | Should -Be 0
    }
}
