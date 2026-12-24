# Test-OverlapOkExplanation used to require the literal characters
# "overlap-ok:" at the very start of the line, with nothing else tolerated before the colon. A
# real PR body formatted the same explanation key the gate asks for as **overlap-ok**: -
# bold Markdown, matching how every other key in that body was formatted - and the gate silently
# rejected it, then told the author "label but no explanation" even though the explanation was
# on the screen. Two open PRs differing ONLY in that Markdown wrapping got opposite verdicts from
# the same gate (one accepted plain `overlap-ok:`, the other rejected `**overlap-ok**:`) - this
# file proves the fix from both directions:
#   - AC-1: the forms actually seen in PR bodies (plain, **bold**, __underline__, `code`, each
#     optionally with a list marker) are now accepted, including the real bold string.
#   - AC-2: the line-start anchor this function exists to protect is still enforced -
#     "overlap-ok:" appearing mid-sentence, with real prose words before it on the same line,
#     still does not count as an explanation. Test-OverlapOkLabel's own anchoring (no match
#     across a hyphen boundary) is untouched by this issue and is not re-tested here.
#   - AC-4's messaging helper, Test-OverlapOkExplanationCandidate, only used by
#     scripts/pr-overlap-gate.ps1 to choose which of two error messages to print - it never lifts
#     the gate itself.
#
# Not listed in scripts/pester-gates.json (docs/process/gate-canon.md Rule 1 item 2): this file
# calls no external process and uses no fake-`gh` PATH shim - pure function behavior against text
# fixtures already in this file. Auto-discovered by scripts/tests/run-tests.ps1's glob regardless.

if (-not $env:ANWISA_PESTER_SELFRUN) {
    . (Join-Path $PSScriptRoot "helpers\invoke-pester-selfrun.ps1")
    Invoke-PesterSelfRunOrExit -ScriptPath $PSCommandPath
}

Describe "pr-overlap-ok.ps1 (Markdown-wrapped overlap-ok explanation key)" {

    BeforeAll {
        $script:ScriptsDir = Split-Path -Parent $PSScriptRoot
        $script:RepoRootDir = Split-Path -Parent $script:ScriptsDir
        $script:LibScript = Join-Path $script:ScriptsDir "lib\pr-overlap-ok.ps1"
        . (Join-Path $script:ScriptsDir "lib\tracked-scan.ps1")
        . $script:LibScript

        # The exact string from the rejected PR's body - the concrete case that motivated this fix.
        $script:Pr994Line = '**overlap-ok**: `scripts/test-layers.json` is concurrently held by open PRs #990/#987/#952. This PR''s change to that file is a disjoint single-entry append.'
    }

    Context "Test-OverlapOkExplanation - accepted forms" {
        It "accepts the plain form (the accepted PR's actual line)" {
            Test-OverlapOkExplanation "overlap-ok: PR #998 touches docs/roles/dispatcher.md for an unrelated reason." | Should -BeTrue
        }
        It "accepts the real rejected-PR line, wrapped in **bold**" {
            Test-OverlapOkExplanation $script:Pr994Line | Should -BeTrue
        }
        It "accepts the key wrapped in __underline__" {
            Test-OverlapOkExplanation "__overlap-ok__: shared file, disjoint edits." | Should -BeTrue
        }
        It "accepts the key wrapped in a single pair of backticks" {
            $backtick = [char]96
            $line = "$backtick" + "overlap-ok" + "$backtick" + ": shared file, disjoint edits."
            Test-OverlapOkExplanation $line | Should -BeTrue
        }
        It "accepts a '- ' list marker before the plain form" {
            Test-OverlapOkExplanation "- overlap-ok: shared file, disjoint edits." | Should -BeTrue
        }
        It "accepts a '* ' list marker before the **bold** form" {
            Test-OverlapOkExplanation "* **overlap-ok**: shared file, disjoint edits." | Should -BeTrue
        }
        It "accepts the plain form on a later line of a multi-line body" {
            $body = "Some summary.`n`n**AC-1**: done.`noverlap-ok: shared file, disjoint edits.`n"
            Test-OverlapOkExplanation $body | Should -BeTrue
        }
        It "is case-insensitive on the key" {
            Test-OverlapOkExplanation "Overlap-OK: shared file, disjoint edits." | Should -BeTrue
        }
    }

    Context "Test-OverlapOkExplanation - still rejected (does not loosen the line-start anchor)" {
        It "rejects 'overlap-ok:' appearing mid-sentence, with prose words before it on the same line" {
            Test-OverlapOkExplanation "This PR carries the overlap-ok: label already." | Should -BeFalse
        }
        It "rejects an empty body" {
            Test-OverlapOkExplanation "" | Should -BeFalse
        }
        It "rejects a null body" {
            Test-OverlapOkExplanation $null | Should -BeFalse
        }
        It "rejects the key with no colon at all" {
            Test-OverlapOkExplanation "overlap-ok shared file, disjoint edits." | Should -BeFalse
        }
        It "rejects the key with nothing after the colon" {
            Test-OverlapOkExplanation "overlap-ok:   " | Should -BeFalse
        }
        It "rejects mismatched wrapping (bold open, underline close)" {
            Test-OverlapOkExplanation "**overlap-ok__: shared file, disjoint edits." | Should -BeFalse
        }
        It "rejects a body with no overlap-ok line at all" {
            Test-OverlapOkExplanation "Just a normal PR description with no special line." | Should -BeFalse
        }
    }

    Context "Test-OverlapOkExplanationCandidate - gate message diagnosis only" {
        It "is true for the accepted bold line too (candidate is a superset of accepted)" {
            Test-OverlapOkExplanationCandidate $script:Pr994Line | Should -BeTrue
        }
        It "is true for an unsupported wrapping the strict function rejects" {
            Test-OverlapOkExplanation "**overlap-ok__: shared file, disjoint edits." | Should -BeFalse
            Test-OverlapOkExplanationCandidate "**overlap-ok__: shared file, disjoint edits." | Should -BeTrue
        }
        It "is true for the key present but missing its colon" {
            Test-OverlapOkExplanation "overlap-ok shared file, disjoint edits." | Should -BeFalse
            Test-OverlapOkExplanationCandidate "overlap-ok shared file, disjoint edits." | Should -BeTrue
        }
        It "is false when the body has no overlap-ok line at all (true 'missing', not 'wrong form')" {
            Test-OverlapOkExplanationCandidate "Just a normal PR description with no special line." | Should -BeFalse
        }
        It "is false for 'overlap-ok:' buried mid-sentence (still not a candidate line, matches AC-2)" {
            Test-OverlapOkExplanationCandidate "This PR carries the overlap-ok: label already." | Should -BeFalse
        }
        It "is false for a bare label-list line with nothing after the key (non-blocking review note)" {
            Test-OverlapOkExplanationCandidate "- overlap-ok" | Should -BeFalse
            Test-OverlapOkExplanationCandidate "overlap-ok" | Should -BeFalse
        }
        It "is still true when the key is followed by trailing content on the same line" {
            Test-OverlapOkExplanationCandidate "- overlap-ok reason follows" | Should -BeTrue
        }
    }

    Context "Test-OverlapOkLabel - untouched by this issue (label+explanation mechanism, hyphen-boundary anchor precision)" {
        It "still matches a bare overlap-ok label" {
            Test-OverlapOkLabel @("overlap-ok", "type:defect") | Should -BeTrue
        }
        It "still rejects a label that merely contains overlap-ok as a substring" {
            Test-OverlapOkLabel @("x-overlap-ok-extra") | Should -BeFalse
            Test-OverlapOkLabel @("overlap-ok-2") | Should -BeFalse
        }
    }

    Context "single source: scripts/lib/pr-overlap-ok.ps1 remains the only definer (function duplication gate)" {
        BeforeAll {
            $script:AllPs1 = @(
                Get-TrackedFiles -RepoRoot $script:RepoRootDir -ScopeRelative "scripts" -Filter "*.ps1" |
                    Where-Object { $_.FullName -notmatch '[\\/]tests[\\/]' }
            )
        }

        It "only lib/pr-overlap-ok.ps1 defines Test-OverlapOkExplanation" {
            $definitionPattern = '(?m)^function\s+Test-OverlapOkExplanation\b'
            $definers = @($script:AllPs1 | Where-Object { (Get-Content -LiteralPath $_.FullName -Raw) -match $definitionPattern })
            $relPaths = @($definers | ForEach-Object { $_.FullName.Substring($script:ScriptsDir.Length + 1).Replace('\', '/') })
            $relPaths | Should -Be @("lib/pr-overlap-ok.ps1") -Because "found the function definition in: $($relPaths -join ', ')"
        }

        It "only lib/pr-overlap-ok.ps1 defines Test-OverlapOkExplanationCandidate" {
            $definitionPattern = '(?m)^function\s+Test-OverlapOkExplanationCandidate\b'
            $definers = @($script:AllPs1 | Where-Object { (Get-Content -LiteralPath $_.FullName -Raw) -match $definitionPattern })
            $relPaths = @($definers | ForEach-Object { $_.FullName.Substring($script:ScriptsDir.Length + 1).Replace('\', '/') })
            $relPaths | Should -Be @("lib/pr-overlap-ok.ps1") -Because "found the function definition in: $($relPaths -join ', ')"
        }
    }
}
