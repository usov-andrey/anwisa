# Pester regression for the three harness canon gates - required-reading, links, and the
# platform-free scan - through scripts/lib/canon-gates.ps1.
#
# WHY THERE WAS NOTHING HERE BEFORE. All three were inline Invoke-Step bodies in
# scripts/verify.ps1 with no seam to call: exercising them meant running the whole runner. So
# nothing did, and that produced the finding behind this file - the three newest gates in the
# repository were also the only three with no test at all, and one of them is the instrument the
# repository split was measured by. The gate bodies moved into a library in
# this same change so these tests can drive them directly.
#
# EVERY DESCRIBE CARRIES A NEGATIVE CASE. A test that only proves a gate is green on a healthy
# tree proves nothing about the gate: an `exit 0` with the body deleted would pass it. Each block
# below builds the state the gate exists to catch and asserts it is caught, by message.
#
# NO FORBIDDEN TERM IS EVER WRITTEN DOWN HERE. The platform-free gate scans every
# tracked file under docs/ and scripts/, and this file lives under scripts/tests - so spelling a
# term out in a fixture literal would make the gate fail on its own test. The boundary is
# explicit that the gate does not get an exemption to suit a test, so every term is read at runtime
# out of scripts/verify.ps1's own configuration instead. That is strictly better than a hardcoded
# copy would have been: the fixture is then built from the pattern(s) the gate actually runs with,
# and the test cannot drift into passing against a copy of a pattern the gate no longer uses.
#
# THAT SAME RE-DERIVATION IS ALSO A HOLE (found in independent review). Every fixture
# below is built from $canonForbiddenTermPatterns, read fresh out of scripts/verify.ps1 at BeforeAll
# time - so a quiet substitution of the live term (the reviewer's reproduction:
# swap the pattern for a different unrelated word entirely) changes what every fixture asserts
# against right along with it, and the whole suite stays green. The "platform-free scan" Context's
# digest test below is the one exception: it hashes
# the reconstructed term and compares the digest against a value pinned once, here, off the term
# this repository actually adopted - not re-derived, so a substitution has nothing agreeing with it
# to hide behind. A second question merged into this one on the same finding: the platform this
# repository will eventually hide more than one target project's name behind, so
# $canonForbiddenTermPatterns became an array and Get-CanonForbiddenTermProblems takes -Patterns
# (plural); the same Context's second-term tests prove a second term is caught and that the exemption
# list - still exactly scripts/verify.ps1, still one entry - needed no new member to make that true.
#
# FOUR REVIEW ROUNDS. Each of the first three closed a set of
# enumerated mutations over verify.ps1's TEXT or AST and left a next one open (see the "review
# finding" It blocks' own comments for the full B1/B2/B3/B5 history). Round 4's own finding was
# that this shape cannot end by enumeration: a check over what the file SAYS is bounded by what
# its author thought to name, while a mutation that changes only what running the file DOES (the
# gate's own output filtered away after the fact, or its function name shadowed by another
# definition elsewhere in the same script) leaves no trace for that kind of check to find. The
# "review finding B4" It block below is the fix: it runs verify.ps1 for real, in an
# isolated worktree, against a file staged with the actual live term, and asserts the gate
# reports it - the same manual probe every review round already used to FIND each new mutation,
# now run automatically so the next one is caught the same way without a fifth round.
#
# NOT registered in scripts/pester-gates.json: that manifest declares
# gates whose tests are built around Pester's `Mock`, and scripts/pester-gate-check.ps1 fails any
# entry that does not call it. There is nothing here to mock - the library functions are pure over
# a directory and a path set. Adding a token `Mock` to satisfy a manifest would be the "look
# verified" move these gates exist to prevent. The file still runs on every push:
# scripts/tests/run-tests.ps1 discovers the directory, it does not read that manifest.

# Self-relaunch under pwsh 7 before anything else, same shape as
# scripts/tests/declared-paths-check.tests.ps1.
if ($PSVersionTable.PSVersion.Major -lt 7) {
    $pwsh7 = Get-Command pwsh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $pwsh7) {
        Write-Host "::error::pwsh (PowerShell 7) was not found on PATH."
        exit 1
    }
    $proc = Start-Process -FilePath $pwsh7.Source -ArgumentList @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $PSCommandPath) -NoNewWindow -PassThru -Wait
    exit $proc.ExitCode
}

if (-not $env:ANWISA_PESTER_SELFRUN) {
    . (Join-Path $PSScriptRoot "helpers\invoke-pester-selfrun.ps1")
    Invoke-PesterSelfRunOrExit -ScriptPath $PSCommandPath
}

Describe "harness canon gates" {

    BeforeAll {
        $script:ScriptsDir = Split-Path -Parent $PSScriptRoot
        $script:RepoRootReal = Split-Path -Parent $script:ScriptsDir
        $script:VerifyPath = Join-Path $script:ScriptsDir "verify.ps1"

        . (Join-Path $script:ScriptsDir "lib/canon-gates.ps1")

        # A throwaway tree plus the "tracked" path set the gates are given. No git: the gates take
        # the tracked set as an argument precisely so a fixture does not need a repository.
        function New-CanonFixture {
            param([hashtable]$Files)

            $dir = Join-Path ([System.IO.Path]::GetTempPath()) ("canon-gates-" + [guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
            foreach ($rel in $Files.Keys) {
                $full = Join-Path $dir ($rel -replace '/', [System.IO.Path]::DirectorySeparatorChar)
                $parent = Split-Path -Parent $full
                if ($parent -and -not (Test-Path -LiteralPath $parent)) {
                    New-Item -ItemType Directory -Path $parent -Force | Out-Null
                }
                Set-Content -LiteralPath $full -Value $Files[$rel] -Encoding utf8NoBOM
            }
            return [pscustomobject]@{
                Root    = $dir
                Tracked = (Get-CanonTrackedSet -Paths @($Files.Keys))
            }
        }

        function Remove-CanonFixture {
            param([string]$Root)
            if ($Root -and (Test-Path -LiteralPath $Root)) {
                Remove-Item -LiteralPath $Root -Recurse -Force -ErrorAction SilentlyContinue
            }
        }

        # The live configuration of the platform-free gate, read out of the runner rather than
        # copied here. See this file's header for why no term is ever a literal in this file.
        # $canonForbiddenTermPatterns is now an array (N terms, not one),
        # spelled with its own "@(" and closing ")" each alone on a line in scripts/verify.ps1.
        # Parsed line-by-line, not with a single dot-matching regex across the block: a regex
        # entry itself contains parentheses (the "(?i)" case-insensitive flag every entry opens
        # with), so a lazy ".*?" stops at THAT ")" instead of the array's own closing one - this
        # broke on the very first pattern tried. Scanning line-by-line for the literal opening and
        # closing lines sidesteps the ambiguity entirely: it only cares that verify.ps1 keeps the
        # array's brackets each on their own line, not what characters appear inside an entry.
        $script:VerifyText = Get-Content -LiteralPath $script:VerifyPath -Raw
        $script:VerifyLines = @(Get-Content -LiteralPath $script:VerifyPath)
        $patternsStart = -1
        for ($i = 0; $i -lt $script:VerifyLines.Count; $i++) {
            if ($script:VerifyLines[$i].Trim() -eq '$canonForbiddenTermPatterns = @(') { $patternsStart = $i; break }
        }
        if ($patternsStart -lt 0) {
            throw "scripts/verify.ps1 no longer opens `$canonForbiddenTermPatterns = @( alone on its own line - these tests read the live patterns from there and cannot run without it."
        }
        $patternsEnd = -1
        for ($i = $patternsStart + 1; $i -lt $script:VerifyLines.Count; $i++) {
            if ($script:VerifyLines[$i].Trim() -eq ')') { $patternsEnd = $i; break }
        }
        if ($patternsEnd -lt 0) {
            throw "scripts/verify.ps1's `$canonForbiddenTermPatterns array never closes with a lone ')' line - cannot bound where its entries end."
        }
        $script:ForbiddenPatterns = @(
            ($patternsStart + 1)..($patternsEnd - 1) | ForEach-Object {
                $m = [regex]::Match($script:VerifyLines[$_], "'([^']*)'")
                if ($m.Success) { $m.Groups[1].Value }
            } | Where-Object { $_ }
        )
        if ($script:ForbiddenPatterns.Count -eq 0) {
            throw "scripts/verify.ps1's `$canonForbiddenTermPatterns array has no single-quoted pattern literal - cannot read a live pattern to test against."
        }

        $exemptMatch = [regex]::Match($script:VerifyText, "(?m)^\s*\`$canonForbiddenTermExempt\s*=\s*@\((?<v>[^)]*)\)")
        if (-not $exemptMatch.Success) {
            throw "scripts/verify.ps1 no longer assigns `$canonForbiddenTermExempt as an inline array literal."
        }
        $script:ForbiddenExempt = @(
            $exemptMatch.Groups['v'].Value -split ',' |
                ForEach-Object { $_.Trim().Trim('"', "'") } |
                Where-Object { $_ }
        )

        # The bare terms each live pattern matches, reconstructed from the patterns themselves.
        # $script:ForbiddenTerm (singular) is kept for the fixtures below that only need one term
        # to build a single-file violation; $script:ForbiddenPatterns (the full live array) is what
        # every call into Get-CanonForbiddenTermProblems exercises, so these tests run against
        # whatever the real gate runs against, one term or N.
        $script:ForbiddenTerms = @($script:ForbiddenPatterns | ForEach-Object { $_ -replace '^\(\?i\)', '' })
        $script:ForbiddenTerm = $script:ForbiddenTerms[0]

        # Digests, not the terms. Every other assertion in this file
        # re-derives its fixtures from whatever $canonForbiddenTermPatterns happens to say right
        # now, which is exactly the circularity an independent reviewer demonstrated:
        # replacing the live pattern with '(?i)wombat' left the whole suite green, because the
        # tests and the gate agreed with each other while agreeing with nothing external. Pinning
        # the SHA-256 of the term this repository is actually supposed to forbid - computed once,
        # here, never written as a literal so it never becomes a second occurrence under scripts/ -
        # is the one assertion below that a quiet substitution reddens on its own.
        $script:ExpectedForbiddenTermSha256 = @(
            'd36e5a1a7a3c45ce282d8aaaf7dd105ca8ef48e0bf10c8f855fdcca4c5029871'
        )

        $script:RealTracked = Get-CanonTrackedSet -Paths @(& git -C $script:RepoRootReal ls-files)
    }

    Context "required-reading" {

        It "passes a tree whose Required Reading Order links only at docs/roles/*.md" {
            $fx = New-CanonFixture @{
                'AGENTS.md'           = "# Router`n`n## Required Reading Order`n`n- [worker](docs/roles/worker.md) - carries a task.`n`n## Next`n"
                'docs/roles/worker.md' = "worker`n"
            }
            try {
                @(Get-CanonRequiredReadingProblems -Root $fx.Root -Tracked $fx.Tracked) | Should -BeNullOrEmpty
            }
            finally { Remove-CanonFixture $fx.Root }
        }

        It "reddens when AGENTS.md is not tracked at the repository root" {
            $fx = New-CanonFixture @{ 'docs/roles/worker.md' = "worker`n" }
            try {
                $problems = @(Get-CanonRequiredReadingProblems -Root $fx.Root -Tracked $fx.Tracked)
                $problems | Should -Contain "AGENTS.md is not tracked at the repository root"
            }
            finally { Remove-CanonFixture $fx.Root }
        }

        It "reddens when the Required Reading Order section is gone" {
            $fx = New-CanonFixture @{ 'AGENTS.md' = "# Router`n`n## Protocol`n`nnothing required here.`n" }
            try {
                $problems = @(Get-CanonRequiredReadingProblems -Root $fx.Root -Tracked $fx.Tracked)
                $problems | Should -Contain "AGENTS.md has no 'Required Reading Order' section"
            }
            finally { Remove-CanonFixture $fx.Root }
        }

        It "reddens when the section links at nothing" {
            $fx = New-CanonFixture @{ 'AGENTS.md' = "# Router`n`n## Required Reading Order`n`nRead everything, somehow.`n" }
            try {
                $problems = @(Get-CanonRequiredReadingProblems -Root $fx.Root -Tracked $fx.Tracked)
                $problems | Should -Contain "'Required Reading Order' links at nothing"
            }
            finally { Remove-CanonFixture $fx.Root }
        }

        It "reddens on an external URL in the section - the violation the gate most needs to catch" {
            $fx = New-CanonFixture @{ 'AGENTS.md' = "# Router`n`n## Required Reading Order`n`n- [worker](https://example.invalid/worker.md)`n" }
            try {
                $problems = @(Get-CanonRequiredReadingProblems -Root $fx.Root -Tracked $fx.Tracked)
                ($problems -join "`n") | Should -Match "points outside docs/roles/"
            }
            finally { Remove-CanonFixture $fx.Root }
        }

        It "reddens on a required-reading link that leaves docs/roles/" {
            $fx = New-CanonFixture @{
                'AGENTS.md'              = "# Router`n`n## Required Reading Order`n`n- [process](docs/process/gate-canon.md)`n"
                'docs/process/gate-canon.md' = "canon`n"
            }
            try {
                $problems = @(Get-CanonRequiredReadingProblems -Root $fx.Root -Tracked $fx.Tracked)
                ($problems -join "`n") | Should -Match "points outside docs/roles/: docs/process/gate-canon\.md"
            }
            finally { Remove-CanonFixture $fx.Root }
        }

        It "reddens on a reference-style link, which hides the target away from the obligation" {
            $fx = New-CanonFixture @{
                'AGENTS.md'            = "# Router`n`n## Required Reading Order`n`n- [worker][w]`n`n[w]: https://example.invalid/worker.md`n"
                'docs/roles/worker.md' = "worker`n"
            }
            try {
                $problems = @(Get-CanonRequiredReadingProblems -Root $fx.Root -Tracked $fx.Tracked)
                ($problems -join "`n") | Should -Match "non-inline link or bracket"
            }
            finally { Remove-CanonFixture $fx.Root }
        }

        It "reddens on an autolink, which renders as a link with no brackets at all" {
            $fx = New-CanonFixture @{
                'AGENTS.md'            = "# Router`n`n## Required Reading Order`n`n- [worker](docs/roles/worker.md) and <https://example.invalid/x>`n"
                'docs/roles/worker.md' = "worker`n"
            }
            try {
                $problems = @(Get-CanonRequiredReadingProblems -Root $fx.Root -Tracked $fx.Tracked)
                ($problems -join "`n") | Should -Match "contains an autolink"
            }
            finally { Remove-CanonFixture $fx.Root }
        }

        It "is green against this repository as it stands" {
            @(Get-CanonRequiredReadingProblems -Root $script:RepoRootReal -Tracked $script:RealTracked) | Should -BeNullOrEmpty
        }
    }

    Context "links" {

        It "passes a tree whose relative links all resolve to tracked files" {
            $fx = New-CanonFixture @{
                'AGENTS.md'            = "[worker](docs/roles/worker.md)`n"
                'docs/roles/worker.md' = "[router](../../AGENTS.md) and [site](https://example.invalid/x) and [anchor](#here)`n"
            }
            try {
                @(Get-CanonLinkProblems -Root $fx.Root -Tracked $fx.Tracked) | Should -BeNullOrEmpty
            }
            finally { Remove-CanonFixture $fx.Root }
        }

        It "reddens on a link to a file git does not track" {
            $fx = New-CanonFixture @{ 'docs/a.md' = "[gone](missing.md)`n" }
            try {
                $problems = @(Get-CanonLinkProblems -Root $fx.Root -Tracked $fx.Tracked)
                ($problems -join "`n") | Should -Match "docs/a\.md -> missing\.md does not resolve to a tracked file"
            }
            finally { Remove-CanonFixture $fx.Root }
        }

        It "reddens on a case mismatch - the reason existence is checked against git, not Test-Path" {
            $fx = New-CanonFixture @{
                'AGENTS.md'            = "[worker](docs/Roles/Worker.md)`n"
                'docs/roles/worker.md' = "worker`n"
            }
            try {
                $problems = @(Get-CanonLinkProblems -Root $fx.Root -Tracked $fx.Tracked)
                ($problems -join "`n") | Should -Match "does not resolve to a tracked file"
            }
            finally { Remove-CanonFixture $fx.Root }
        }

        It "reddens on a dangling reference-style definition, which no inline pattern sees" {
            $fx = New-CanonFixture @{ 'docs/a.md' = "see [it][ref]`n`n[ref]: sibling.md`n" }
            try {
                $problems = @(Get-CanonLinkProblems -Root $fx.Root -Tracked $fx.Tracked)
                ($problems -join "`n") | Should -Match "docs/a\.md -> sibling\.md does not resolve to a tracked file"
            }
            finally { Remove-CanonFixture $fx.Root }
        }

        It "reddens on a target that climbs out of the repository root" {
            $fx = New-CanonFixture @{ 'docs/a.md' = "[out](../../elsewhere.md)`n" }
            try {
                $problems = @(Get-CanonLinkProblems -Root $fx.Root -Tracked $fx.Tracked)
                ($problems -join "`n") | Should -Match "does not resolve to a tracked file"
            }
            finally { Remove-CanonFixture $fx.Root }
        }

        It "is green against this repository as it stands" {
            @(Get-CanonLinkProblems -Root $script:RepoRootReal -Tracked $script:RealTracked) | Should -BeNullOrEmpty
        }
    }

    Context "platform-free scan (measuring instrument of the platform-free split)" {

        It "reads a usable term and a single-entry exemption list out of the live runner" {
            foreach ($term in $script:ForbiddenTerms) { $term | Should -Match '^[A-Za-z]{4,}$' }
            $script:ForbiddenExempt | Should -Be @('scripts/verify.ps1')
        }

        It "the live term hashes to what this repository is pinned to forbid - a quiet substitution reddens here" {
            # This is the reproduction from an independent reviewer, made into an
            # assertion: they replaced the live pattern with '(?i)wombat' and the whole suite (23
            # tests at the time) stayed green, because every fixture above re-derives itself from
            # $canonForbiddenTermPatterns - the tests and the gate agreed with each other, not with
            # anything outside the two of them. This assertion is the one thing in the file that
            # does not re-derive: $script:ExpectedForbiddenTermSha256 was computed once, off the
            # term this repository actually adopted, and is compared against whatever
            # $script:ForbiddenTerms holds today. Swap the value inside the parsed array's own
            # entries in scripts/verify.ps1 and this block goes red on its own, independent of
            # whether the rest of the file's fixtures happen to agree with the swap. It does NOT
            # by itself catch every way the term could be substituted - see the "review findings"
            # It block below for the two structural cases this one cannot see (a second
            # assignment elsewhere, or a call site no longer wired to this variable at all).
            $sha256 = [System.Security.Cryptography.SHA256]::Create()
            try {
                $actual = @($script:ForbiddenTerms | ForEach-Object {
                    $bytes = $sha256.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($_.ToLowerInvariant()))
                    ([System.BitConverter]::ToString($bytes) -replace '-', '').ToLowerInvariant()
                })
            }
            finally {
                $sha256.Dispose()
            }
            $actual | Should -Be $script:ExpectedForbiddenTermSha256
        }

        It "review findings B1/B2/B3/B5: the gate is checked as code, via PowerShell's own parser, not as text this file re-tokenizes by hand" {
            # The independent reviewer's finding on the first version of this fix: pinning the
            # digest of the block this file PARSES proves nothing about whether that block is what
            # Get-CanonForbiddenTermProblems is actually CALLED with. Three single-line edits to
            # scripts/verify.ps1 reproduced the original headline - a term swap that reddens nothing -
            # with every assertion above still 28/28 green:
            #   (a) a SECOND `$canonForbiddenTermPatterns = @(...)` assignment added further down,
            #       overwriting the one this file's BeforeAll reads (which always takes the FIRST);
            #   (b) the call site's `-Patterns $canonForbiddenTermPatterns` swapped for an inline
            #       array literal, e.g. `-Patterns @('(?i)wombat')`;
            #   (c) the call site's argument swapped for a derived expression, e.g.
            #       `-Patterns ($canonForbiddenTermPatterns -replace 'THE-LIVE-TERM','wombat')`.
            #
            # Round 2: (a)/(b)/(c) were an ENUMERATION of edits, not
            # a bound on the class - two further one-line edits reproduced that headline again:
            #   D - `$canonForbiddenTermPatterns[0] = '(?i)zqxjkv'` inserted as its own line after
            #       the array literal (an indexed mutation, not a `$name =` reassignment);
            #   E - the call site's `-Exempt $canonForbiddenTermExempt` swapped for
            #       `-Exempt $canonLsFiles`, exempting every tracked file, leaving
            #       $canonForbiddenTermExempt's own declaration untouched.
            # The round-2 fix replaced the two line-specific assertions with a text-based
            # "non-comment mention count" over `$script:VerifyLines`, filtering out any line whose
            # trimmed text started with `#`.
            #
            # Round 3: that filter is wrong on both sides.
            #   - It is closed over only two of Get-CanonForbiddenTermProblems's four parameters:
            #     G - the call site's `-Tracked $canonTracked` swapped for `-Tracked @()`;
            #     I - the call site's `-Root $root` swapped for `-Root (Join-Path $root 'nope')`.
            #     Neither touches -Patterns/-Exempt, so both left every assertion green while the
            #     live gate scanned nothing (reviewer's own `docs/zz-probe.md` + `git add -N`
            #     probe: `ok` under the mutation, `FAIL` on the clean head).
            #   - `^#` is not "this line is a comment": `#>` also begins with `#`, and `#>` CLOSES
            #     a block comment - everything after it on the same line is executable code that
            #     the line-text filter nonetheless discarded as a comment.
            #     H - `<#x` then, on the next line, `#>$canonForbiddenTermPatterns[0] = '(?i)...'`
            #         - line 2 starts with `#>` so the old filter dropped it from every mention
            #           count, even though PowerShell executes the assignment.
            #     J - the same trick against `$canonForbiddenTermExempt`.
            #     Every one of (a)/(b)/(c)/D/E/F could be replayed behind a leading `#>` and pass
            #     green again - the filter added to close the set is what reopened it as a class.
            #
            # The remedy: stop re-tokenizing verify.ps1's text by hand and ask PowerShell's own
            # parser instead. Parser::ParseFile() returns an AST built from real tokens - a block
            # comment's body is consumed at parse time and never becomes a node, so code following
            # a `#>` on the same line is simply an ordinary node in the tree, indistinguishable
            # from the same code written on its own line. The same AST also answers "what is this
            # call's Nth argument bound to" directly and by construction, so all four of the gate's
            # parameters are pinned here, not just the two (b)/(c)/E happened to be about.
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:VerifyPath, [ref]$null, [ref]$null)

            function Find-CanonAstNodes {
                param($Ast, [scriptblock]$Predicate)
                @($Ast.FindAll($Predicate, $true))
            }

            # Every AST node that IS a reference to $Name, in any shape: a bare read, the target of
            # a plain assignment, an indexed-element assignment ($name[0] = ...), a `+=`, a
            # `Set-Variable -Name Name -Value ...` argument if ever used, or an argument at a call
            # site - FindAll walks the whole tree regardless of what wraps the node, and comments
            # (block or line, `#>`-closed or not) never produce nodes at all.
            $patternsRefs = Find-CanonAstNodes -Ast $ast -Predicate {
                param($node)
                $node -is [System.Management.Automation.Language.VariableExpressionAst] -and
                $node.VariablePath.UserPath -eq 'canonForbiddenTermPatterns'
            }
            $exemptRefs = Find-CanonAstNodes -Ast $ast -Predicate {
                param($node)
                $node -is [System.Management.Automation.Language.VariableExpressionAst] -and
                $node.VariablePath.UserPath -eq 'canonForbiddenTermExempt'
            }

            # N6 (round 4, non-blocking): an exact `-Be 2` here used to redden a
            # legitimate second CONSUMER too - e.g. a warn-only pre-scan calling
            # Get-CanonForbiddenTermProblems a second time with a different -Exempt - because that
            # call's own bare read of $canonForbiddenTermPatterns is a third reference, same shape
            # as the mutations this count exists to catch. A lower bound plus a dedicated
            # mutation-shaped check below (indexed-assignment) keeps D/H closed - both write
            # through an IndexExpressionAst, not a plain read - while a second, unrelated READ
            # (a real second consumer) no longer trips anything here; mutation 12/13's class
            # (the call's OWN wiring made to lie about what it does) is the runtime probe's job
            # (finding B4 below), not this count's.
            $patternsRefs.Count | Should -BeGreaterOrEqual 2
            # Closes E/F/J the same way, for the exemption list; same N6 relaxation.
            $exemptRefs.Count | Should -BeGreaterOrEqual 2

            # Closes D/H specifically (an indexed-element WRITE, `$name[0] = ...`, optionally
            # hidden behind a `#>`): a plain second read (N6) is never the Left side of an
            # assignment, so it never matches this predicate regardless of how many extra reads
            # exist.
            function Get-CanonIndexedAssignmentCount {
                param($Ast, [string]$Name)
                $predicate = [scriptblock]::Create(@"
                    param(`$node)
                    `$node -is [System.Management.Automation.Language.AssignmentStatementAst] -and
                    `$node.Left -is [System.Management.Automation.Language.IndexExpressionAst] -and
                    `$node.Left.Target -is [System.Management.Automation.Language.VariableExpressionAst] -and
                    `$node.Left.Target.VariablePath.UserPath -eq '$Name'
"@)
                (Find-CanonAstNodes -Ast $Ast -Predicate $predicate).Count
            }
            (Get-CanonIndexedAssignmentCount -Ast $ast -Name 'canonForbiddenTermPatterns') | Should -Be 0
            (Get-CanonIndexedAssignmentCount -Ast $ast -Name 'canonForbiddenTermExempt') | Should -Be 0

            # root and canonTracked feed three and eight call sites respectively across the whole
            # runner for gates unrelated to this one, so pinning their TOTAL reference count would
            # break on the next unrelated legitimate use of either. What matters for closing G/I's
            # class is narrower: each is assigned exactly once in the whole file - a second,
            # value-altering assignment to either (the canonTracked/root analogue of (a)/D/H) is
            # what the count below catches, without caring how many places later read the result.
            # A plain scriptblock predicate cannot close over a loop variable via `$using:` (that
            # scoping is a runspace-job feature, not a closure) - [scriptblock]::Create builds a
            # fresh predicate per name instead, with the name substituted as a literal.
            function Get-CanonAssignmentCount {
                param($Ast, [string]$Name)
                $predicate = [scriptblock]::Create(@"
                    param(`$node)
                    `$node -is [System.Management.Automation.Language.AssignmentStatementAst] -and
                    `$node.Left -is [System.Management.Automation.Language.VariableExpressionAst] -and
                    `$node.Left.VariablePath.UserPath -eq '$Name'
"@)
                (Find-CanonAstNodes -Ast $Ast -Predicate $predicate).Count
            }
            (Get-CanonAssignmentCount -Ast $ast -Name 'root') | Should -Be 1
            (Get-CanonAssignmentCount -Ast $ast -Name 'canonTracked') | Should -Be 1
            (Get-CanonAssignmentCount -Ast $ast -Name 'canonForbiddenTermPatterns') | Should -Be 1
            (Get-CanonAssignmentCount -Ast $ast -Name 'canonForbiddenTermExempt') | Should -Be 1

            # N6 (round 4, non-blocking): pinning "exactly one call in the WHOLE
            # FILE" used to redden a legitimate second, differently-purposed call too (the
            # reviewer's own example: a warn-only pre-scan with a different -Exempt). The one call
            # this test actually needs to pin is the CANONICAL one - the step that decides the real
            # gate's pass/fail - identified structurally by its own Invoke-Step title, built from
            # $script:ForbiddenTerm rather than typed here (same reason as everywhere else in this
            # file: the literal title would itself be a second occurrence of the term under
            # scripts/). Scoping the search to that one step's own scriptblock body, rather than the
            # whole file, is what lets an unrelated second call elsewhere exist without tripping
            # this test - while still catching a mutation that duplicates or removes the call
            # WITHIN the canonical step itself.
            $canonicalStepTitle = "$($script:ForbiddenTerm)-free (harness canon)"
            $canonicalSteps = @($ast.FindAll({
                param($node)
                $node -is [System.Management.Automation.Language.CommandAst] -and
                $node.GetCommandName() -eq 'Invoke-Step' -and
                $node.CommandElements.Count -ge 2 -and
                $node.CommandElements[1] -is [System.Management.Automation.Language.StringConstantExpressionAst] -and
                $node.CommandElements[1].Value -eq $canonicalStepTitle
            }, $true))
            $canonicalSteps.Count | Should -Be 1
            $canonicalStepBody = $canonicalSteps[0].CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.ScriptBlockExpressionAst] } | Select-Object -First 1
            $canonicalStepBody | Should -Not -BeNullOrEmpty

            # Exactly one call into the gate WITHIN the canonical step, and every one of its four
            # named arguments is a bare reference to the expected variable - not a literal
            # (G: `-Tracked @()`), not an expression built from one
            # (I: `-Root (Join-Path $root 'nope')`), not a different variable
            # (E: `-Exempt $canonLsFiles`) - closing all four parameters at once instead of the two
            # (b)/(c)/E happened to touch.
            $callAsts = Find-CanonAstNodes -Ast $canonicalStepBody -Predicate {
                param($node)
                $node -is [System.Management.Automation.Language.CommandAst] -and
                $node.GetCommandName() -eq 'Get-CanonForbiddenTermProblems'
            }
            $callAsts.Count | Should -Be 1

            $expectedArgs = [ordered]@{
                Root     = 'root'
                Tracked  = 'canonTracked'
                Patterns = 'canonForbiddenTermPatterns'
                Exempt   = 'canonForbiddenTermExempt'
            }
            $elements = $callAsts[0].CommandElements
            $boundParams = @{}
            for ($i = 0; $i -lt $elements.Count; $i++) {
                $el = $elements[$i]
                if ($el -isnot [System.Management.Automation.Language.CommandParameterAst]) { continue }
                if (-not $expectedArgs.Contains($el.ParameterName)) { continue }
                $argAst = $el.Argument
                if (-not $argAst -and ($i + 1) -lt $elements.Count) { $argAst = $elements[$i + 1] }
                $argAst | Should -BeOfType ([System.Management.Automation.Language.VariableExpressionAst])
                $argAst.VariablePath.UserPath | Should -Be $expectedArgs[$el.ParameterName]
                $boundParams[$el.ParameterName] = $true
            }
            @($boundParams.Keys).Count | Should -Be $expectedArgs.Count

            # Round 4, finding B5: the PREVIOUS version of this last check
            # compared the gate step's enclosing statement list against its two untouched
            # siblings' - decidable, but only as strong as "at least one sibling stays outside
            # whatever wraps this call." Mutation 14 defeats exactly that: wrap all three
            # `(harness canon)` steps together in one `if ($false) { ... }`. All three siblings'
            # enclosing block then moves together, the equality holds, and the gate never even
            # prints its header (reviewer's own `docs/zz-probe.md` + `git add -N` probe: `ok`,
            # exit 0, with the two neighbor harness-canon gates blinded along with it). This
            # version decides it without a neighbour at all: walk $callAsts[0]'s own Parent chain
            # to the file's root and refuse any conditional or loop ancestor. That is strictly
            # stronger than "matches my siblings" (it does not depend on a sibling surviving
            # outside the branch), and it closes mutation 11 (wrapping this gate's own step alone)
            # the same way it closes 14 (wrapping the trio together) - both put an
            # IfStatementAst between the call and the script root, and this check does not care
            # how many other Invoke-Step calls share that ancestor. The script's own top-level
            # `try` (verify.ps1 line ~46) is not in the deny-list and is the only wrapper this
            # call has today.
            $ancestor = $callAsts[0].Parent
            while ($null -ne $ancestor) {
                $ancestor | Should -Not -BeOfType ([System.Management.Automation.Language.IfStatementAst])
                $ancestor | Should -Not -BeOfType ([System.Management.Automation.Language.WhileStatementAst])
                $ancestor | Should -Not -BeOfType ([System.Management.Automation.Language.ForStatementAst])
                $ancestor | Should -Not -BeOfType ([System.Management.Automation.Language.ForEachStatementAst])
                $ancestor | Should -Not -BeOfType ([System.Management.Automation.Language.SwitchStatementAst])
                $ancestor = $ancestor.Parent
            }
        }

        It "review finding B4: the gate is caught red-handed at runtime, not just parsed as code" {
            # B4: every check above, including the ancestor walk just
            # above, is a claim about what verify.ps1's SOURCE says. Two one-line mutations change
            # only what running it DOES, and neither leaves a trace the AST can see:
            #   12 - `Set-CanonGateResult -Problems @(Get-CanonForbiddenTermProblems ... |
            #        Where-Object { $false })` at the call site - all four arguments stay bare
            #        reads of the expected variables, so every assertion above stays green, but
            #        the result is discarded before Set-CanonGateResult ever sees it.
            #   13 - `function Get-CanonForbiddenTermProblems { param($Root,$Tracked,$Patterns,
            #        $Exempt) return @() }` defined anywhere else in verify.ps1 - a
            #        FunctionDefinitionAst is not a CommandAst and its own parameter names don't
            #        match `canonForbiddenTermPatterns`/`canonForbiddenTermExempt`, so neither the
            #        call-count nor the reference-count assertions above move at all.
            # Both were reproduced by the reviewer with the reviewer's own manual probe: stage
            # `docs/zz-probe.md` naming the live term via `git add -N`, run verify.ps1 for real,
            # and check whether the platform-free gate step actually reports it. That probe
            # caught every one of the fourteen mutations tried across all four rounds - the two
            # above included - because it checks a RESULT, not a shape. This block is that same
            # probe, made into a test, so the next variant in this class (whatever it turns out to
            # be) is caught the same way without needing its own enumerated assertion.
            #
            # No forbidden term is a literal here, same rule as everywhere else in this file: the
            # probe's content is built from $script:ForbiddenTerm (read out of verify.ps1's own
            # array, never typed here), and the check below re-derives the digest comparison
            # on its own rather than trusting that the earlier digest It already ran - Pester does
            # not guarantee It order is meaningful to rely on across a file that could grow more
            # Its later.
            $sha256 = [System.Security.Cryptography.SHA256]::Create()
            try {
                $liveDigest = ([System.BitConverter]::ToString(
                    $sha256.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($script:ForbiddenTerm.ToLowerInvariant()))
                ) -replace '-', '').ToLowerInvariant()
            }
            finally {
                $sha256.Dispose()
            }
            if ($liveDigest -ne $script:ExpectedForbiddenTermSha256[0]) {
                throw "`$script:ForbiddenTerm's digest does not match the AC-1 pin - refusing to build a runtime probe out of an unverified term."
            }

            # Isolation: a LINKED git worktree (`git worktree add`), not the real checkout in
            # place and not a from-scratch `git init`. A linked worktree shares this repository's
            # own object store, remotes and config, while getting its own index and
            # working directory, so this probe's own `git add -N` cannot collide with a sibling
            # *.tests.ps1 file's git operations running concurrently in the same parallel
            # infra-tests batch (scripts/tests/run-tests.ps1's own header: one process per file,
            # several in flight at once). Checked out at HEAD, then scripts/verify.ps1 and
            # scripts/lib/canon-gates.ps1 are overwritten with TODAY's actual on-disk bytes - the
            # same files $script:VerifyPath/$script:ScriptsDir already read directly off disk for
            # every other It in this file - so an uncommitted one-line mutation, tested the same
            # way every review round tested one by hand, is what this probe actually runs.
            $wtName = "canon-probe-" + [guid]::NewGuid().ToString('N').Substring(0, 12)
            $wtPath = Join-Path ([System.IO.Path]::GetTempPath()) $wtName
            $stdOutFile = "$wtPath.out.log"
            $stdErrFile = "$wtPath.err.log"
            $probeRel = "docs/zz-canon-probe-$([guid]::NewGuid().ToString('N').Substring(0, 8)).md"
            # Review finding B6, round 5 (blocking): the child inherited
            # $env:ANWISA_PESTER_SELFRUN from THIS process (set at the top of this file, so
            # Invoke-Pester does not relaunch itself forever) - the ONLY verify.ps1 invocation in
            # the whole repository that ever runs with that variable set. A one-line mutation in
            # the library (`if (-not $env:ANWISA_PESTER_SELFRUN) { return $problems }`, inserted at
            # the top of Get-CanonForbiddenTermProblems) reads that inherited label to tell "the
            # probe is watching me" from "this is a real run" and goes blind only for the probe -
            # 30/0 green while a live staged term goes unreported at runtime (`ok`, exit 0).
            # Fixed by not handing the child anything to recognise: snapshot-remove-restore this
            # process's own value around the launch, so the nested verify.ps1 sees exactly the
            # environment a genuine invocation has (unset), never a label this file put there for
            # its own unrelated self-relaunch guard. This closes the class, not just this
            # variable's name - the child's environment carries nothing that distinguishes it from
            # a real run.
            $savedSelfRun = $env:ANWISA_PESTER_SELFRUN
            Remove-Item Env:\ANWISA_PESTER_SELFRUN -ErrorAction SilentlyContinue
            try {
                & git -C $script:RepoRootReal worktree add --detach --quiet $wtPath HEAD 2>&1 | Out-Null
                if ($LASTEXITCODE -ne 0) { throw "git worktree add failed - cannot run the end-to-end probe without an isolated checkout." }

                Copy-Item -LiteralPath $script:VerifyPath -Destination (Join-Path $wtPath "scripts/verify.ps1") -Force
                Copy-Item -LiteralPath (Join-Path $script:ScriptsDir "lib/canon-gates.ps1") -Destination (Join-Path $wtPath "scripts/lib/canon-gates.ps1") -Force

                $probeFull = Join-Path $wtPath ($probeRel -replace '/', [System.IO.Path]::DirectorySeparatorChar)
                Set-Content -LiteralPath $probeFull -Value "this fixture names $($script:ForbiddenTerm) on purpose, for the runtime probe`n" -Encoding utf8NoBOM

                & git -C $wtPath add -N -- $probeRel
                if ($LASTEXITCODE -ne 0) { throw "git add -N failed inside the probe worktree." }

                # N7 (non-blocking but addressed): no step in this chain - this
                # It, run-tests.ps1, verify.ps1 itself - bounded how long the nested run could take,
                # so a hang anywhere inside it (the reviewer's own example: label-dictionary-check's
                # unbounded `gh label list` network call) hung the whole suite with no
                # ceiling, and a host that force-kills a hung run skips this block's own `finally`
                # (the orphaned-worktree shape). No -Wait here: WaitForExit(ms) below gives this
                # block a chance to kill the child and its worktree itself before Pester's own
                # timeout (if any) would have to, or before a human reaches for Stop-Process.
                $psExe = (Get-Process -Id $PID).Path
                # The three canon gates run unconditionally, including with these existing
                # switches. Skip unrelated gates: the full nested verify hit its 600s guard
                # on the loaded daily runner. The real entry point, staged violation
                # and required gate-specific FAIL verdict below remain unchanged.
                $proc = Start-Process -FilePath $psExe -ArgumentList @(
                    "-NoProfile", "-ExecutionPolicy", "Bypass",
                    "-File", (Join-Path $wtPath "scripts/verify.ps1"),
                    "-SkipInfraTests", "-SkipLightGates"
                ) -WorkingDirectory $wtPath -NoNewWindow -PassThru `
                    -RedirectStandardOutput $stdOutFile -RedirectStandardError $stdErrFile

                # 180s was a wall-clock ceiling on a ~45s run; the daily verify
                # (infra tests in parallel on a loaded runner) took >180s and killed a healthy
                # probe. Still a hang guard, not a speed assertion - hence a generous bound.
                $probeTimeoutMs = 600000
                if (-not $proc.WaitForExit($probeTimeoutMs)) {
                    try { Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue } catch {}
                    throw "the nested verify.ps1 probe did not exit within $($probeTimeoutMs / 1000)s - killed it rather than hang the whole suite."
                }

                $stdout = @(Get-Content -LiteralPath $stdOutFile -ErrorAction SilentlyContinue)
                $stderrText = @(Get-Content -LiteralPath $stdErrFile -ErrorAction SilentlyContinue)
                $combined = ($stdout + $stderrText) -join "`n"

                # The exact message Get-CanonForbiddenTermProblems produces for this file, and the
                # step-level FAIL line Invoke-Step prints for it - proof the LIVE run, not a copy
                # of the logic, found the probe. The step title is rebuilt from $script:ForbiddenTerm
                # rather than typed here, same reason as everywhere else in this file: a literal
                # "$($script:ForbiddenTerm)-free" would itself be a second occurrence of the term
                # under scripts/, which the gate scanning THIS file would then catch on its own.
                $gateStepTitle = "$($script:ForbiddenTerm)-free (harness canon)"

                # Review round 5, "does the probe tell the right gate went red from the
                # run fell over": a pre-canon crash in the nested run (an unrelated step throwing
                # before the harness-canon gates even start) produces the same "neither assertion
                # below matched" failure as a genuinely blind gate, and reads to whoever debugs it
                # as "the gate did not report the probe" when the truth is "the run never got
                # there" - misattributing a plumbing failure to this gate. Disambiguate before
                # asserting the gate's own content: if none of the three canon-gate step headers
                # printed at all, the nested run never reached them.
                if ($combined -notmatch [regex]::Escape('(harness canon)')) {
                    throw "the nested verify.ps1 probe never reached the harness-canon gates (exit $($proc.ExitCode)) - this is a plumbing failure in the probe's own isolated run, not evidence the $gateStepTitle gate is blind. Output:`n$combined"
                }
                $combined | Should -Match ([regex]::Escape("${probeRel}:1 mentions the game platform"))
                $combined | Should -Match ([regex]::Escape("FAIL: $gateStepTitle"))
                $proc.ExitCode | Should -Not -Be 0
            }
            finally {
                $env:ANWISA_PESTER_SELFRUN = $savedSelfRun
                Remove-Item -LiteralPath $stdOutFile, $stdErrFile -ErrorAction SilentlyContinue
                & git -C $script:RepoRootReal worktree remove --force $wtPath 2>$null
                if ($LASTEXITCODE -ne 0) {
                    Remove-Item -LiteralPath $wtPath -Recurse -Force -ErrorAction SilentlyContinue
                    & git -C $script:RepoRootReal worktree prune 2>$null
                }
            }
        }

        It "review finding B7: the library detects the live term under the real repository root" {
            # Round 6 found that B4's linked-worktree probe still has one unavoidable label: its
            # -Root lives below the system temp directory, while the deployed gate's -Root is this
            # repository. A library mutation could therefore return no problems only when -Root is
            # outside temp; every earlier positive library fixture and the B4 probe stayed green,
            # while the only earlier real-root assertions expected an empty result and accepted the
            # blind gate for free.
            #
            # Exercise the missing quadrant directly: the real root, the real tracked set, the real
            # live patterns and the real exemption list, plus one unique non-exempt probe file under
            # scripts/. The file is never added to the index, so concurrent worktrees keep their own
            # index untouched; Get-CanonForbiddenTermProblems receives it explicitly in its tracked
            # set and cleanup is unconditional. As everywhere else in this file, the forbidden term
            # is reconstructed at runtime rather than written as a second tracked literal.
            $probeRel = "scripts/tests/.canon-real-root-probe-$([guid]::NewGuid().ToString('N').Substring(0, 12)).tmp"
            $probeFull = Join-Path $script:RepoRootReal ($probeRel -replace '/', [System.IO.Path]::DirectorySeparatorChar)
            $trackedWithProbe = Get-CanonTrackedSet -Paths (@($script:RealTracked) + @($probeRel))
            try {
                Set-Content -LiteralPath $probeFull -Value "this fixture names $($script:ForbiddenTerm) on purpose, under the deployed root`n" -Encoding utf8NoBOM
                $problems = @(Get-CanonForbiddenTermProblems -Root $script:RepoRootReal -Tracked $trackedWithProbe -Patterns $script:ForbiddenPatterns -Exempt $script:ForbiddenExempt)
                $problems.Count | Should -Be 1
                $problems[0] | Should -Be "${probeRel}:1 mentions the game platform"
            }
            finally {
                Remove-Item -LiteralPath $probeFull -Force -ErrorAction SilentlyContinue
            }
        }

        It "a second forbidden term is caught, without writing it under docs/ or scripts/" {
            # Proves the library itself (Get-CanonForbiddenTermProblems) is not limited to one
            # term - the mechanics half of the merged N-terms question. The second term is
            # generated at runtime (never a real word, never a tracked-file literal) purely so a
            # fixture can demonstrate detection without adding a second real target-project name to
            # this repository, which is a decision for the owner to make when a second project
            # actually exists, not something this test should pre-empt.
            $secondTerm = "canaryterm" + ([guid]::NewGuid().ToString('N').Substring(0, 8))
            $patterns = @($script:ForbiddenPatterns) + @("(?i)$secondTerm")
            $fx = New-CanonFixture @{
                'docs/second.md' = "this file names $secondTerm directly`n"
                'docs/clean.md'  = "nothing forbidden in here`n"
            }
            try {
                $problems = @(Get-CanonForbiddenTermProblems -Root $fx.Root -Tracked $fx.Tracked -Patterns $patterns -Exempt $script:ForbiddenExempt)
                ($problems -join "`n") | Should -Match '^docs/second\.md:1 mentions the game platform$'
                ($problems -join "`n") | Should -Not -Match 'docs/clean\.md'
            }
            finally { Remove-CanonFixture $fx.Root }
        }

        It "this repository's own tree stays green with a second term added, and the exemption list needed no new entry" {
            # The other half of the merged question: does the SOURCE of a longer term list create
            # a violation by itself? Here the "source" is $canonForbiddenTermPatterns growing to two
            # entries inside scripts/verify.ps1 - still the one file on $canonForbiddenTermExempt.
            # If genericity to N terms required a second exempt entry (a data file carrying the
            # list, living under docs/ or scripts/ and therefore itself scanned), that would be the
            # gate weakening this file's header warns against; this asserts the exemption list is
            # exactly what it always was, unchanged, while the gate still runs clean against real
            # tracked content with two terms live.
            $secondTerm = "canaryterm" + ([guid]::NewGuid().ToString('N').Substring(0, 8))
            $patterns = @($script:ForbiddenPatterns) + @("(?i)$secondTerm")
            @(Get-CanonForbiddenTermProblems -Root $script:RepoRootReal -Tracked $script:RealTracked -Patterns $patterns -Exempt $script:ForbiddenExempt) | Should -BeNullOrEmpty
            $script:ForbiddenExempt | Should -Be @('scripts/verify.ps1')
        }

        It "AC-4: a file under docs/ naming the target platform drops the gate" {
            $fx = New-CanonFixture @{ 'docs/a.md' = "This harness ships a $($script:ForbiddenTerm) place adapter.`n" }
            try {
                $problems = @(Get-CanonForbiddenTermProblems -Root $fx.Root -Tracked $fx.Tracked -Patterns $script:ForbiddenPatterns -Exempt $script:ForbiddenExempt)
                $problems.Count | Should -Be 1
                $problems[0] | Should -Match '^docs/a\.md:1 mentions the game platform$'
            }
            finally { Remove-CanonFixture $fx.Root }
        }

        It "AC-4: a file under scripts/ naming the target platform drops the gate" {
            $fx = New-CanonFixture @{ 'scripts/b.ps1' = "# comment`n`$x = 1  # $($script:ForbiddenTerm) preview`n" }
            try {
                $problems = @(Get-CanonForbiddenTermProblems -Root $fx.Root -Tracked $fx.Tracked -Patterns $script:ForbiddenPatterns -Exempt $script:ForbiddenExempt)
                $problems.Count | Should -Be 1
                $problems[0] | Should -Match '^scripts/b\.ps1:2 mentions the game platform$'
            }
            finally { Remove-CanonFixture $fx.Root }
        }

        It "matches regardless of case" {
            $fx = New-CanonFixture @{ 'docs/a.md' = "$($script:ForbiddenTerm.ToUpperInvariant()) again`n" }
            try {
                @(Get-CanonForbiddenTermProblems -Root $fx.Root -Tracked $fx.Tracked -Patterns $script:ForbiddenPatterns -Exempt $script:ForbiddenExempt).Count | Should -Be 1
            }
            finally { Remove-CanonFixture $fx.Root }
        }

        It "evaluates anchored patterns against each line of a multi-line file" {
            $fx = New-CanonFixture @{ 'docs/anchors.md' = "first line`r`ncanaryterm`r`nlast line`r`n" }
            try {
                $problems = @(Get-CanonForbiddenTermProblems -Root $fx.Root -Tracked $fx.Tracked -Patterns @('^canaryterm$'))
                $problems | Should -Be @('docs/anchors.md:2 mentions the game platform')
            }
            finally { Remove-CanonFixture $fx.Root }
        }

        It "reports every offending line, not just the first file" {
            $fx = New-CanonFixture @{
                'docs/a.md'    = "$($script:ForbiddenTerm)`nclean`n$($script:ForbiddenTerm)`n"
                'scripts/c.ps1' = "$($script:ForbiddenTerm)`n"
            }
            try {
                @(Get-CanonForbiddenTermProblems -Root $fx.Root -Tracked $fx.Tracked -Patterns $script:ForbiddenPatterns -Exempt $script:ForbiddenExempt).Count | Should -Be 3
            }
            finally { Remove-CanonFixture $fx.Root }
        }

        It "honours the single exemption, and only for the exact exempt path" {
            $fx = New-CanonFixture @{
                'scripts/verify.ps1'      = "`$pattern = '$($script:ForbiddenTerm)'`n"
                'scripts/verify-copy.ps1' = "`$pattern = '$($script:ForbiddenTerm)'`n"
            }
            try {
                $problems = @(Get-CanonForbiddenTermProblems -Root $fx.Root -Tracked $fx.Tracked -Patterns $script:ForbiddenPatterns -Exempt $script:ForbiddenExempt)
                $problems.Count | Should -Be 1
                $problems[0] | Should -Match '^scripts/verify-copy\.ps1:1'
            }
            finally { Remove-CanonFixture $fx.Root }
        }

        It "scans docs/ and scripts/ only - AGENTS.md is outside the roots by construction, not by exemption" {
            $fx = New-CanonFixture @{ 'AGENTS.md' = "$($script:ForbiddenTerm)`n" }
            try {
                @(Get-CanonForbiddenTermProblems -Root $fx.Root -Tracked $fx.Tracked -Patterns $script:ForbiddenPatterns -Exempt $script:ForbiddenExempt) | Should -BeNullOrEmpty
            }
            finally { Remove-CanonFixture $fx.Root }
        }

        It "is green against this repository as it stands" {
            @(Get-CanonForbiddenTermProblems -Root $script:RepoRootReal -Tracked $script:RealTracked -Patterns $script:ForbiddenPatterns -Exempt $script:ForbiddenExempt) | Should -BeNullOrEmpty
        }
    }

    Context "The tracked set is a real set, with the comparer the header names" {

        # scripts/declared-paths-check.ps1's "tracked set is a real set" context is the precedent
        # for this one, added for the identical defect in that file's Get-TrackedSet. The pair of case cases in the "links" context above proves the gate
        # behaves case-exactly, but that proved WHY only once this comparer assertion existed:
        # before this fix, `return $set` handed the caller an Object[], the StringComparer built
        # one line earlier was discarded at the return statement, and case-exactness held only
        # because Object[].Contains on strings happens to be ordinal - replacing Ordinal with
        # OrdinalIgnoreCase in Get-CanonTrackedSet changed no result in this file at all. This
        # context asserts the type and the comparer directly, so the property has a case of its
        # own instead of depending on being implied by a behavioural pair that could not tell the
        # difference.

        It "returns a HashSet, not an unrolled array, with an ordinal comparer" {
            # NOT `$set | Should -BeOfType`: piping a collection enumerates it, and the assertion
            # would then see a String (for one element) or an Object[] (for more) and pass on the
            # very shape this case exists to reject. Test the reference itself.
            $set = Get-CanonTrackedSet -Paths @("AGENTS.md", "docs/roles/worker.md")
            ($set -is [System.Collections.Generic.HashSet[string]]) | Should -BeTrue
            $set.Comparer | Should -Be ([System.StringComparer]::Ordinal)
        }

        It "returns a HashSet for a ONE-element input too, where the unroll used to produce a bare String" {
            # A bare String would answer .Contains() by substring: the one-element set below would
            # have said True to "docs/roles/worker" (a "latent side effect", reproduced
            # here through the -Paths seam - unreachable against the real tree, which always has
            # more than one tracked path).
            $set = Get-CanonTrackedSet -Paths @("docs/roles/worker.md")
            ($set -is [System.Collections.Generic.HashSet[string]]) | Should -BeTrue
            $set.Contains("docs/roles/worker") | Should -BeFalse
            $set.Contains("docs/roles/worker.md") | Should -BeTrue
        }
    }
}
