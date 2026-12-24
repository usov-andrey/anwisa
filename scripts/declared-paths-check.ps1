#Requires -Version 7
# Gate: declared-paths-check.ps1.
#
# THE DEFECT CLASS. A gate script or a rule file names a path it guards. Nothing compares
# that name to the tree. The path is deleted, renamed or was never there, and the declaration
# stays - green, load-bearing in appearance, guarding nothing. Both sources this gate reads can
# drift this way:
#
#   * a gate script declares a rule file it reads; the file is deleted or renamed, and the gate
#     keeps printing its name on every green run while checking nothing.
#   * .gitattributes keeps rules for files that have left the tree.
#
# An exact path can also deliberately name a file that must not exist (a resurrection tripwire).
# That third category, between "pattern" and "dead path", is handled by $script:AbsentByDesign
# below, not by silence, and every entry there is checked from three sides - absent, still
# declared by some source, and still cited by a file that still says so - so the exemption list
# cannot become the next hand-kept thing nobody verifies. See that list's own header.
#
# The canon `links` gate does not see any of this: it reads markdown links, not PowerShell array
# literals and not .gitattributes patterns.
#
# ONE GATE, NOT TWO. The sources have different syntax but one statement - "a path this
# repository declares must be a path this repository has" - and one mechanism: compare against
# `git ls-files`, ordinal. The per-source parsing differences live in two readers below;
# everything after them is shared.
#
# EXISTENCE IS `git ls-files`, NEVER Test-Path. Test-Path is case-insensitive on Windows, so it
# would happily confirm `docs/Roles/Coordinator.md` for a tree that has no such file - a path no
# other checkout in the world can open. Same rule, same reason, as scripts/lib/canon-gates.ps1's
# Get-CanonTrackedSet, and the comparer here is [StringComparer]::Ordinal for the same reason.
#
# --- What is checked, per source ---------------------------------------------------------------
#
# 1. scripts/rule-answer-check.ps1, `$script:TargetFiles`. Read through PowerShell's own parser,
#    not a regex: that file is mostly prose, and a regex cannot tell the declaration from the
#    header discussing it. Every element must be a literal string (an element built by expression
#    is a finding, not a skip - this gate cannot compare what it cannot read) and every element
#    must be a tracked path, case exact. The list is that script's single declaration of its own
#    scope.
#
# 2. .gitattributes, every rule line's pattern (pattern, whitespace, attributes; `#` starts a
#    comment). Here the distinction that matters is PATTERN vs EXACT PATH, and the two are not
#    the same kind of claim:
#
#      glob        contains * ? [ ]      - matches a SET. Matching nothing today is legitimate:
#                                          the files it is written for may not exist yet.
#                                          NOT checked for existence.
#      directory   ends with /           - also a set, same reasoning. NOT checked.
#      exact path  has an internal /,    - names ONE file at ONE location. Either that file is
#                  no metacharacter        in the tree or the rule is dead. CHECKED, case exact.
#      bare name   no / at all,          - matches anywhere in the tree, so the location is open
#                  no metacharacter        but the FILENAME is exact. CHECKED by basename: some
#                                          tracked file must be called that.
#
#    A leading `/` (root-anchored) is stripped before the comparison and does not by itself make
#    a pattern anything other than an exact path. An exact path may still be legitimately
#    absent, but only by being named in $script:AbsentByDesign with a reason - see that list.
#
# WHY THE SOURCES ARE NAMED HERE BY HAND. There is no honest way to discover "a declaration
# of a guarded path" across the tree - any string in any script could be one. A source becomes
# subject to this gate by being added to $script:Sources below, deliberately, the same opt-in
# contract scripts/gate-scan-declared.json and scripts/pwsh7-gates.json use.
#
# EXIT CODES, the convention every gate script here states in its own header: 0 - every declared
# exact path exists; 1 - at least one does not (a gate finding, every one named); 2 -
# usage/config error: a source file is missing, does not parse, carries no declaration, or
# `git ls-files` could not be read. A run that cannot determine the answer is a failure, not a
# silent pass (skill dev-process 1.4).

[CmdletBinding()]
param(
    # Defaults are the real project; the overrides exist so
    # scripts/tests/declared-paths-check.tests.ps1 can drive this against throwaway fixtures with
    # no git and no real tree - the same override-for-tests pattern
    # scripts/verify-stage-id-map-check.ps1 and scripts/pester-gate-check.ps1 use.
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot),
    [string]$RuleAnswerScriptPath,
    [string]$GitattributesPath,

    # Tracked-path list. When not given, read from `git ls-files` in -RepoRoot. Tests pass an
    # explicit set instead of building a git repository per case.
    [string[]]$TrackedPaths
)

$ErrorActionPreference = "Stop"

. "$PSScriptRoot\lib\gate-scan.ps1"

# The declaration sources this gate is responsible for. See the header for why this list is
# written down rather than discovered.
$script:Sources = @{
    RuleAnswerScript = "scripts/rule-answer-check.ps1"
    Gitattributes    = ".gitattributes"
}

# Exact paths that are deliberately declared while absent, with the reason each one is here.
# This is the third category the header describes.
#
# THIS LIST IS NOT ALLOWED TO BECOME THE NEXT HAND-KEPT THING NOBODY VERIFIES - that is the exact
# failure mode this whole line of work exists to remove, and the first version of this list had
# it. A review deleted every mention of scripts/merge-pr.ps1 from the declaring sources
# and ran the gate: exit 0, silent. The exemption had become an orphan excusing nothing
# and nothing said so. So every entry is now checked from three sides, each able to redden alone:
#
#   1. ABSENT. The path must NOT be tracked. If the file comes back, the tripwire has fired and
#      someone has to decide what the rules naming it now mean.
#   2. STILL DECLARED. At least one of the sources must still name the path.
#   3. CITED. The Citation path must be tracked AND must still mention the exempted path by name.
#      The reason below rests on a specific assertion in a specific test; without this, that
#      citation could quietly stop being true - the same defect one more level up.
#
# Adding an entry is a deliberate act with a written reason and a citation, the same opt-in
# contract scripts/gate-scan-declared.json and scripts/pwsh7-gates.json use. "The file is gone
# and the rule is stale" is not a reason - delete the rule instead. That is what happened to
# scripts/lock.ps1 and docs/roles/coordinator.md in the PR that added this gate.
#
# Empty now: its one entry, scripts/merge-pr.ps1, was declared only by the deleted
# review-required manifest and cited by that gate's deleted test, so no source names the path any
# more and direction 2 would redden.
$script:AbsentByDesign = @{}

# `return ,$set`, NOT `return $set`, in this function and the next - and the comma is the whole
# reason the case-exactness claimed above is real rather than accidental (a review
# finding). PowerShell ENUMERATES an IEnumerable return value, so `return $set` handed the caller an
# Object[] and the StringComparer built one line earlier was discarded at the return statement.
# The gate stayed case-exact anyway, because Object[].Contains on strings happens to be ordinal -
# which is to say the property this file's header claims was held by something the header does
# not name. Swapping every Ordinal here for OrdinalIgnoreCase changed no test result at all, so
# the discriminating pair in scripts/tests/declared-paths-check.tests.ps1 was a statement about
# what a check guards that nothing verified: this gate's own defect class, inside the PR that
# adds the gate.
#
# The unroll had a second, quieter effect. A ONE-element set unrolls to a bare String, and
# String.Contains is substring matching, so a tracked set of exactly one path answered True to
# any substring of it. Unreachable against the real tree, reachable through the -TrackedPaths
# seam the tests use. A zero-element set unrolled to $null, which the empty-scan guard caught.
#
# The unary comma wraps the set in a one-element array, which PowerShell unrolls back to the set
# itself - the standard idiom for returning a collection whole. scripts/lib/canon-gates.ps1's
# Get-CanonTrackedSet, cited above as the precedent for the ordinal rule, was this fix's
# remaining, deliberately-untouched twin - it now carries the same fix too, so the
# pair reads consistently from either end.
function Get-TrackedSet {
    [CmdletBinding()]
    param([string[]]$Paths)

    $set = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
    foreach ($p in @($Paths)) {
        if (-not [string]::IsNullOrWhiteSpace($p)) { [void]$set.Add(($p.Trim() -replace '\\', '/')) }
    }
    return , $set
}

function Get-TrackedBasenameSet {
    [CmdletBinding()]
    param($Tracked)

    $set = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
    foreach ($p in $Tracked) {
        $name = if ($p.Contains('/')) { $p.Substring($p.LastIndexOf('/') + 1) } else { $p }
        [void]$set.Add($name)
    }
    return , $set
}

# `$script:TargetFiles = @( "a", "b" )` out of a PowerShell file, via the parser. Returns $null
# when the assignment or its array is absent - the caller turns that into exit 2, because a gate
# that reads no declaration has not checked the declaration.
function Get-DeclaredRuleFilePaths {
    [CmdletBinding()]
    param([string]$Path, [ref]$Unreadable)

    $tokens = $null
    $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile(
        (Resolve-Path -LiteralPath $Path).ProviderPath, [ref]$tokens, [ref]$parseErrors)
    if ($parseErrors -and $parseErrors.Count -gt 0) {
        throw "$Path does not parse: $($parseErrors[0].Message)"
    }

    $assignments = $ast.FindAll({
            param($n)
            $n -is [System.Management.Automation.Language.AssignmentStatementAst] -and
            $n.Left.Extent.Text -eq '$script:TargetFiles'
        }, $true)
    if ($assignments.Count -eq 0) { return $null }

    # Two shapes, because PowerShell's own parser produces two: `@( "a", "b" )` carries an
    # ArrayLiteralAst (the comma list) inside an ArrayExpressionAst, while `@( "a" )` and `@()`
    # carry no ArrayLiteralAst at all - a one-element list is not a comma list. Reading only the
    # first shape would make this gate silently return "no declaration" (exit 2) the day the list
    # shrinks to one entry, which is exactly the kind of quiet degradation it exists to prevent.
    $right = $assignments[0].Right
    $arrayLiteral = $right.Find({
            param($n) $n -is [System.Management.Automation.Language.ArrayLiteralAst]
        }, $true)
    $elements = @()
    if ($arrayLiteral) {
        $elements = @($arrayLiteral.Elements)
    }
    else {
        $arrayExpression = $right.Find({
                param($n) $n -is [System.Management.Automation.Language.ArrayExpressionAst]
            }, $true)
        if (-not $arrayExpression) { return $null }
        foreach ($statement in $arrayExpression.SubExpression.Statements) {
            if ($statement -isnot [System.Management.Automation.Language.PipelineAst]) { continue }
            foreach ($pipelineElement in $statement.PipelineElements) {
                if ($pipelineElement -is [System.Management.Automation.Language.CommandExpressionAst]) {
                    $elements += $pipelineElement.Expression
                }
            }
        }
    }

    $paths = [System.Collections.Generic.List[string]]::new()
    foreach ($element in $elements) {
        if ($element -is [System.Management.Automation.Language.StringConstantExpressionAst]) {
            $paths.Add($element.Value)
        }
        else {
            $Unreadable.Value += "$($script:Sources.RuleAnswerScript):$($element.Extent.StartLineNumber): declared rule file '$($element.Extent.Text)' is not a literal string"
        }
    }
    return $paths
}

# One rule line of a pattern file (.gitattributes): the pattern, plus the line number for
# reporting. Comment lines and blank lines produce nothing. Escaped `\#` is not handled because no such pattern
# exists here and inventing support for one would be untested code.
function Get-PatternFileRules {
    [CmdletBinding()]
    param([string[]]$Lines)

    $rules = [System.Collections.Generic.List[object]]::new()
    for ($i = 0; $i -lt $Lines.Count; $i++) {
        $line = $Lines[$i]
        $hash = $line.IndexOf('#')
        if ($hash -ge 0) { $line = $line.Substring(0, $hash) }
        $line = $line.Trim()
        if ($line.Length -eq 0) { continue }
        $tokens = @($line -split '\s+')
        $rules.Add([pscustomobject]@{ Pattern = $tokens[0]; Owners = @($tokens | Select-Object -Skip 1); LineNumber = $i + 1 })
    }
    return $rules
}

# See the header's table. The four kinds are mutually exclusive and every pattern is one of them.
function Get-PatternKind {
    [CmdletBinding()]
    param([string]$Pattern)

    if ($Pattern -match '[*?\[\]]') { return 'glob' }
    if ($Pattern.EndsWith('/')) { return 'directory' }
    if ($Pattern.TrimStart('/').Contains('/')) { return 'exact-path' }
    return 'bare-name'
}

function Invoke-DeclaredPathsCheckMain {
    [CmdletBinding()]
    param(
        [string]$RepoRoot,
        [string]$RuleAnswerScriptPath,
        [string]$GitattributesPath,
        [string[]]$TrackedPaths
    )

    try {
        if (-not $RuleAnswerScriptPath) { $RuleAnswerScriptPath = Join-Path $RepoRoot $script:Sources.RuleAnswerScript }
        if (-not $GitattributesPath) { $GitattributesPath = Join-Path $RepoRoot $script:Sources.Gitattributes }

        foreach ($p in @($RuleAnswerScriptPath, $GitattributesPath)) {
            if (-not (Test-Path -LiteralPath $p -PathType Leaf)) {
                throw "declaration source not found: $p - this gate cannot check a file it cannot read."
            }
        }

        if ($null -eq $TrackedPaths) {
            Push-Location $RepoRoot
            try {
                $TrackedPaths = @(& git ls-files)
                if ($LASTEXITCODE -ne 0) { throw "'git ls-files' failed in $RepoRoot - without the tracked-file list this gate would be guessing." }
            }
            finally { Pop-Location }
        }

        $tracked = Get-TrackedSet -Paths $TrackedPaths
        if ($tracked.Count -eq 0) {
            throw "'git ls-files' returned nothing in $RepoRoot - there is no tree to compare declarations against."
        }
        $trackedNames = Get-TrackedBasenameSet -Tracked $tracked

        $unreadable = @()
        $problems = @()

        # Every EXACT path any source names, whether or not the tree has it. Only the exemption
        # mirror below reads this: an $script:AbsentByDesign entry appearing in none of these is
        # excusing a rule nobody writes any more. Patterns are deliberately not collected - an
        # exemption is per-path, and a glob was never a path.
        $declared = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)

        # --- Source 1: the rule-file list -----------------------------------------------------
        $ruleFiles = Get-DeclaredRuleFilePaths -Path $RuleAnswerScriptPath -Unreadable ([ref]$unreadable)
        if ($null -eq $ruleFiles) {
            throw "$RuleAnswerScriptPath carries no readable `$script:TargetFiles array literal - the list of rule files is what this gate exists to compare against the tree, and it is not there."
        }
        foreach ($rel in $ruleFiles) {
            [void]$declared.Add($rel)
            if (-not $tracked.Contains($rel)) {
                $problems += "$($script:Sources.RuleAnswerScript) declares rule file '$rel', which git does not track (case-exact) - the gate names it on every run and guards nothing"
            }
        }

        # --- Source 2: .gitattributes ----------------------------------------------------------
        $gaLines = @(Get-Content -LiteralPath $GitattributesPath)
        $gaRules = Get-PatternFileRules -Lines $gaLines
        foreach ($rule in $gaRules) {
            $kind = Get-PatternKind -Pattern $rule.Pattern
            $bare = $rule.Pattern.TrimStart('/')
            switch ($kind) {
                'exact-path' {
                    [void]$declared.Add($bare)
                    if (-not $tracked.Contains($bare) -and -not $script:AbsentByDesign.ContainsKey($bare)) {
                        $problems += "$($script:Sources.Gitattributes):$($rule.LineNumber) declares '$($rule.Pattern)', an exact path git does not track (case-exact) - the rule can never fire. If it is meant to guard a file that must NOT exist, name it in scripts/declared-paths-check.ps1's `$script:AbsentByDesign with the reason."
                    }
                }
                'bare-name' {
                    if (-not $trackedNames.Contains($bare)) {
                        $problems += "$($script:Sources.Gitattributes):$($rule.LineNumber) declares '$($rule.Pattern)', and no tracked file has that name (case-exact) - the rule can never fire"
                    }
                }
                default { }
            }
        }

        # --- The exemptions, checked from all sides ---------------------------------------------
        # See $script:AbsentByDesign's own header for why one direction was not enough. $declared
        # is every EXACT path any of the sources named above, tracked or not - which is
        # precisely what direction 2 asks about.
        foreach ($absent in @($script:AbsentByDesign.Keys | Sort-Object)) {
            $entry = $script:AbsentByDesign[$absent]
            $reason = $entry.Reason
            $citation = $entry.Citation

            # 1. Absent.
            if ($tracked.Contains($absent)) {
                $problems += "'$absent' is listed as absent by design in scripts/declared-paths-check.ps1, but the tree now tracks it - the tripwire fired. Remove the exemption and confirm the rules that name this path still say what they should. Reason on record: $reason"
            }

            # 2. Still declared by something. An orphan exemption excuses nothing.
            if (-not $declared.Contains($absent)) {
                $problems += "'$absent' is listed as absent by design in scripts/declared-paths-check.ps1, but no source declares it any more - not $($script:Sources.RuleAnswerScript), not $($script:Sources.Gitattributes). The exemption outlived its subject: delete it, or restore the rule it was written for."
            }

            # 3. Cited, and the citation still says what it is cited for.
            if ([string]::IsNullOrWhiteSpace($citation)) {
                $problems += "'$absent' is listed as absent by design in scripts/declared-paths-check.ps1 with no Citation - an exemption resting on a claim about another file has to name that file, so this gate can check the claim is still true."
            }
            elseif (-not $tracked.Contains($citation)) {
                $problems += "'$absent' is listed as absent by design in scripts/declared-paths-check.ps1 and cites '$citation', which git does not track (case-exact) - the exemption rests on a file that is gone."
            }
            else {
                $citationText = Get-Content -LiteralPath (Join-Path $RepoRoot ($citation -replace '/', [System.IO.Path]::DirectorySeparatorChar)) -Raw
                if ($null -eq $citationText -or -not $citationText.Contains($absent)) {
                    $problems += "'$absent' is listed as absent by design in scripts/declared-paths-check.ps1 and cites '$citation', but that file no longer mentions '$absent' - the citation stopped being true and nothing else would have said so."
                }
            }
        }

        # A scan that read nothing would pass by reading nothing, which is this gate's own defect
        # class turned on itself.
        Assert-GateScanNonEmpty -Gate 'declared-paths' -Scanned ($ruleFiles.Count + $gaRules.Count) `
            -What 'declared path(s) across the rule-file list and .gitattributes' `
            -Hint 'the declarations moved, were renamed, or this gate is pointed at the wrong files'

        if ($unreadable.Count -gt 0) {
            Write-Host ""
            Write-Host "FAIL: a declaration cannot be read as written:" -ForegroundColor Red
            foreach ($u in $unreadable) { Write-Host "  - $u" -ForegroundColor Red }
            return 1
        }

        if ($problems.Count -eq 0) {
            Write-Host ("OK: all {0} declared rule file(s) and every exact path in {1} ({2} rule(s)) exist in the tree." -f $ruleFiles.Count, $script:Sources.Gitattributes, $gaRules.Count) -ForegroundColor Green
            return 0
        }

        Write-Host ""
        foreach ($p in $problems) { Write-Host "  - $p" -ForegroundColor Red }
        Write-Host ""
        Write-Host "FAIL: a declared path does not exist in the tree." -ForegroundColor Red
        return 1
    }
    catch {
        Write-Host ""
        Write-Host "declared-paths-check.ps1 failed: $($_.Exception.Message)" -ForegroundColor Red
        return 2
    }
}

# Runs only when this file is executed directly, never when dot-sourced - same guard as
# scripts/rule-answer-check.ps1 and scripts/roadmap-link-check.ps1.
if ($MyInvocation.InvocationName -ne '.') {
    exit (Invoke-DeclaredPathsCheckMain -RepoRoot $RepoRoot -RuleAnswerScriptPath $RuleAnswerScriptPath -GitattributesPath $GitattributesPath -TrackedPaths $TrackedPaths)
}
