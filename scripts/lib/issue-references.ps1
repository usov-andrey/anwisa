# Closing-keyword and part-of reference parsing, moved out of scripts/linked-issue-check.ps1
# so scripts/lib/commit-message-guard.ps1 uses the same expressions instead of a
# copy. The provenance comments below travelled with the code unchanged.

# NOT identical to pr-hygiene.yml's original grep -qiE pattern anymore: that
# pattern, and this function's own earlier comment, claimed to accept "GitHub's
# own closing-keyword set" but only allowed `\s*` (plain whitespace, including none) between
# the keyword and `#N`. GitHub's own closing-keyword parser is looser than that - confirmed
# live on a PR whose body used `Closes: #N` (keyword, colon, space, `#N`) and had the
# issue close on merge while this gate reported red. Explicit list of what this expression
# accepts, keyword-side unchanged from before (close/closes/closed/fix/fixes/fixed/
# resolve/resolves/resolved, case-insensitive) plus an optional colon before the whitespace:
#   Closes #N           Closes:#N           Closes: #N           Closes : #N
#   Fixed #N            fixed:#N            FIXED :  #N
# i.e. keyword, then optional whitespace, then an optional `:`, then optional whitespace, then
# `#<number>`. Still narrower than GitHub's actual parser could in principle be (e.g. GitHub
# also accepts a full "owner/repo#N" cross-repo form this gate does not special-case) - this
# fix closes the one gap found there (the colon), not a claim of byte-for-byte parity with
# GitHub's parser. A future gap is a new PR, not a reason to keep this comment vaguer than the
# code.
#
# The whitespace gap between keyword and `#N` used to be plain `\s*`, which in
# .NET regex matches `\n` too - so a markdown-wrapped PR body line like "...that also closed\n
# #N)." (prose, past tense, describing an issue already closed by something else) matched as
# if "closed" were a real GitHub closing keyword pointing at #N, purely because the line wrap
# happened to land right after the word. GitHub's own closing-keyword parser requires the
# keyword and `#N` on the same physical line (it is line-oriented, same as e.g. "Co-authored-by:"
# trailers), so this was a false positive, not a looser-but-still-correct reading. Fixed by
# restricting the whitespace gap to `[^\S\r\n]` (any whitespace character that is not a newline)
# instead of bare `\s` - keeps every same-line form above working (space, tab, colon, mixed)
# while a keyword and `#N` split across a line break no longer match at all.
#
# The separator between keyword and `#N` used to accept only an optional colon -
# `fix(#N): ...` (parenthesis directly against the keyword,
# no colon, no space) did not match, so this gate stayed green while GitHub's real parser closed
# the issue on merge anyway (confirmed via `gh api .../issues/<number>/events`, commit_id equal to
# the PR's own squash SHA). Widened the separator from `:?` to `[:(]?` - a bare `(` is now an
# accepted separator alongside the colon, same "found on a real PR, then widened" shape as the
# colon and newline fixes above. Every previously-matching form still matches
# unchanged; this only adds `fix(#N)`, `Closes(#N)`, etc.
function Get-ClosingKeywordPattern { return '(?im)\b(?:close[sd]?|fix(?:e[sd])?|resolve[sd]?)\b[^\S\r\n]*[:(]?[^\S\r\n]*#([0-9]+)' }

function Get-ClosingKeywordIssueNumbers([string]$body) {
    if ([string]::IsNullOrEmpty($body)) { return @() }
    $matches = [regex]::Matches($body, (Get-ClosingKeywordPattern))
    return @($matches | ForEach-Object { [int]$_.Groups[1].Value } | Select-Object -Unique)
}

# Rewrites every closing reference to issue $IssueNumber into `part of #N`, so a
# tranche PR cannot close a task that still has open siblings. Same expression as the reader above.
# The keyword's own opening bracket is inside the match (`fix(#N`) while its closing one is not, so
# the rewrite also consumes a `)` that follows the number in that case - otherwise `fix(#N): x` came
# out as `part of #N): x`, an orphan bracket in the one place a human reads. A `)` after a keyword
# that opened none (`Closes #N)`) is kept.
function Convert-ClosingKeywordsToPartOf([string]$body, [int]$IssueNumber) {
    if ([string]::IsNullOrEmpty($body)) { return $body }
    $evaluator = [System.Text.RegularExpressions.MatchEvaluator] {
        param($m)
        if ([int]$m.Groups[1].Value -ne $IssueNumber) { return $m.Value }
        $tail = if ($m.Groups['bracket'].Success -and -not $m.Value.Contains('(')) { ')' } else { '' }
        return "part of #$IssueNumber$tail"
    }
    return [regex]::Replace($body, ((Get-ClosingKeywordPattern) + '(?<bracket>\))?'), $evaluator)
}

# The body's own declared NON-closing intent - "this PR does not close #N,
# it is only progress on it". Same keyword-set/number/optional-colon shape as the closing-keyword
# regex above (`refs?`, `part of`, `see`, `progress on`), deliberately narrower than free
# prose: a plain mention of "#N" elsewhere in the body (e.g. "see the discussion on #N") is not
# a declared intent this check has any business contradicting, only these specific phrasings are.
function Get-NonClosingReferenceNumbers([string]$body) {
    if ([string]::IsNullOrEmpty($body)) { return @() }
    $matches = [regex]::Matches($body, '(?im)\b(?:refs?|part\s+of|see|progress\s+on)\b[^\S\r\n]*:?[^\S\r\n]*#([0-9]+)')
    return @($matches | ForEach-Object { [int]$_.Groups[1].Value } | Select-Object -Unique)
}

# The task a PR DECLARES it is a tranche of - `part of #N` / `progress on #N` only.
# Not Get-NonClosingReferenceNumbers: that is a contradiction detector whose set includes
# `refs?`/`see`, i.e. citations (`Refs #N` on a no-issue PR is provenance, not "this PR works on
# #N"). Reading a citation as the PR's task would make the loop reopen or freeze on a task the
# PR never named. Code spans are stripped, as for the closing-keyword scan. `see` is left out on
# purpose: it is as often a citation as a declaration.
function Get-TrancheReferenceNumbers([string]$body) {
    if ([string]::IsNullOrEmpty($body)) { return @() }
    $matches = [regex]::Matches((Remove-MarkdownCodeSpans $body), '(?im)\b(?:part\s+of|progress\s+on)\b[^\S\r\n]*:?[^\S\r\n]*#([0-9]+)')
    return @($matches | ForEach-Object { [int]$_.Groups[1].Value } | Select-Object -Unique)
}

# Strips fenced (```...```) and inline (`...`) Markdown code spans before a
# title/commit-message is fed to the closing-keyword scan above. GitHub's own body parser is
# already known not to count a backtick-wrapped closing keyword (linked-issue-check.ps1's header:
# `` `Closes: #N` `` in backticks did not close anything); this repository's own
# commit messages routinely quote a keyword+#N pair verbatim while documenting THIS gate's own
# history (e.g. a commit message quoting `` `Closes #N` `` as a direct example of
# the finding it was fixing) - left unstripped, that quotation would self-trigger the title/commit
# cross-check on a PR that changed nothing about its own closing behavior.
# This used to say "not applied to the PR body's own Get-ClosingKeywordIssueNumbers call" -
# that was wrong. The body-scan call in
# linked-issue-check.ps1 (its body closing-keyword check) also runs on a stripped body, for
# the same reason: a PR's own body quoting `` `fix(#N): ...` `` as an example made the widened
# separator match a code-span citation of a CLOSED issue and go red.
# `Get-NonClosingReferenceNumbers` above and `Get-AffirmativeClosingLineIssueNumbers` in
# linked-issue-check.ps1 still read the raw body deliberately: they only ever gate on the RESULT
# of that scan matching title/commits/closingIssuesReferences, and stripping code spans out of the
# body's own Refs/Closes detection was not part of either round of findings - narrowing that
# further is a separate change.
function Remove-MarkdownCodeSpans([string]$text) {
    if ([string]::IsNullOrEmpty($text)) { return $text }
    $noFence = [regex]::Replace($text, '(?s)```.*?```', ' ')
    return [regex]::Replace($noFence, '`[^`]*`', ' ')
}

# The issues/PRs a free-text answer names as what it waits for. Returns {Repo; Number}
# objects, Repo '' for a bare `#N` (the answer's own repo) and `owner/repo` for `owner/repo#N` or a
# github.com .../issues|pull/N link. Code spans are stripped.
function Get-TextIssueReferences {
    param([string]$Text)
    if ([string]::IsNullOrEmpty($Text)) { return @() }
    $t = Remove-MarkdownCodeSpans $Text
    $seen = @{}
    $out = New-Object System.Collections.Generic.List[object]
    $add = {
        param([string]$Repo, [int]$Number)
        $k = "$Repo#$Number"
        if ($Number -gt 0 -and -not $seen.ContainsKey($k)) { $seen[$k] = $true; $out.Add([pscustomobject]@{ Repo = $Repo; Number = $Number }) }
    }
    foreach ($m in [regex]::Matches($t, 'github\.com/([\w.-]+/[\w.-]+)/(?:issues|pull)/([0-9]+)')) { & $add $m.Groups[1].Value ([int]$m.Groups[2].Value) }
    $rest = [regex]::Replace($t, 'github\.com/[\w.-]+/[\w.-]+/(?:issues|pull)/[0-9]+', ' ')
    foreach ($m in [regex]::Matches($rest, '(?<![\w/])(?:([\w.-]+/[\w.-]+))?#([0-9]+)\b')) { & $add $m.Groups[1].Value ([int]$m.Groups[2].Value) }
    return $out.ToArray()
}

# The tasks a PR works on, for reading their labels (urgency, wave) - never for closing.
# GitHub's closingIssuesReferences is empty for a `part of #N` body (every tranche PR), so
# the urgency of #N never reached the PR. The set is the closing references plus the tranche
# references of the body (`part of` / `progress on`; `Refs` stays a citation, see
# Get-TrancheReferenceNumbers). $Pr carries closingIssuesReferences and, optionally, body.
function Get-PrTaskNumbers {
    param($Pr)
    if (-not $Pr) { return @() }
    $closing = @(@($Pr.closingIssuesReferences) | Where-Object { $_ -and $_.number } | ForEach-Object { [int]$_.number })
    $body = if ($Pr.PSObject.Properties['body']) { [string]$Pr.body } else { '' }
    return @(@($closing) + @(Get-TrancheReferenceNumbers $body) | Select-Object -Unique)
}
