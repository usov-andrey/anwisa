# Shared "overlap-ok label + explanation" check for the pr-overlap question.
#
# Why this file exists. scripts/pr-overlap-gate.ps1 and
# scripts/pr-overlap-unstick-check.ps1 both need the exact same answer to "does this
# PR's overlap-ok label actually lift the failure" - the unstick script has to recognize the
# SAME unexplained-label shape the gate itself fails on, or it will keep requesting rerun after
# rerun for a cause a rerun can never fix (two PRs once saw several ticks of `RERUN REQUESTED`
# that never cleared, misread as staleness until the run log was read in full). Before this file, `pr-overlap-unstick-check.ps1` carried its own copy of these two
# functions - `scripts/function-duplication-check.ps1` failed on exactly that shape
# (two files defining `Test-OverlapOkLabel`/`Test-OverlapOkExplanation`, baseline allows 0) - same
# lesson scripts/lib/pr-overlap-exclusions.ps1's own header already recorded for the exclusion
# list: a copy nothing keeps in sync is worse than no copy, once a second consumer needs the same
# answer. This file is now the ONLY place either function is defined; both scripts dot-source it.
#
# Dot-sourced: . "$PSScriptRoot\lib\pr-overlap-ok.ps1"
#
# The exemption itself: a PR labeled `overlap-ok` is exempted from failing on its
# OWN overlaps, but only together with a one-line explanation in its own body. The label alone does
# NOT lift the failure - a silent label is exactly the kind of unexplained override that turned
# into ignored noise before (duplicate check runs nobody investigated). Label matching is
# anchored on comma/string boundaries, not a bare substring test - the earlier `-w`-treats-hyphen-as-a-
# boundary defect (a label like "x-overlap-ok-extra" or "overlap-ok-2" must NOT match) is not
# repeated here. The exemption is per-PR: it silences THIS PR's own failure, it does not remove this
# PR from being named as the conflicting counterpart in some OTHER, non-exempt PR's failure message
# - overlap-ok says "I accept this", not "this collision does not exist".
function Test-OverlapOkLabel([string[]]$labels) {
    $joined = ($labels -join ',')
    return ($joined -match '(^|,)overlap-ok(,|$)')
}

# A line starting with "overlap-ok:" followed by at least one non-whitespace character.
# Multiline body, case-insensitive, anchored per-line (`(?im)^...`) so it does not accidentally
# match "overlap-ok:" appearing mid-sentence inside unrelated prose.
#
# The anchor above used to require the literal characters "overlap-ok:" right at
# the start of the line, with nothing else allowed before the colon. A real PR body
# wrote the same explanation the gate asks for, but formatted the key the same way it formatted
# every other key in that body - bold Markdown, `**overlap-ok**:` - and the gate silently failed
# to recognize it as an explanation at all, then printed "label but no explanation", which sent
# the reader to write an explanation that was already there (see this file's own git history
# for the two-PR side-by-side proof). Fixed by tolerating an optional list marker
# (`- `/`* `) and an optional PAIR of Markdown emphasis/code delimiters (`**`, `__`, `` ` ``)
# around the key - the forms actually seen in PR bodies - while keeping the
# line-start anchor that AC-2 exists to protect: "overlap-ok:" appearing mid-sentence, with real
# prose words before it on the same line, still does not match, because those words are not one
# of the tolerated prefixes.
function Test-OverlapOkExplanation([string]$body) {
    if ([string]::IsNullOrEmpty($body)) { return $false }
    # Each alternative pairs its own opening/closing delimiter - "**overlap-ok__" (mismatched
    # wrapping) is deliberately NOT one of them, only the plain key and the three matched-pair
    # forms AC-1 names.
    return ($body -match '(?im)^\s*(?:[-*]\s+)?(?:overlap-ok|\*\*overlap-ok\*\*|__overlap-ok__|`overlap-ok`)\s*:\s*\S')
}

# The gate's refusal message used to say "label but no explanation"
# unconditionally whenever Test-OverlapOkExplanation returned false - true when the body has no
# such line at all, but a misleading lie when the body DOES have a line that is clearly trying to
# be the explanation (recognizable key, wrong/unsupported wrapping or missing colon) - the reader
# is told to write something that, from their point of view, is already on the screen. This helper
# gives the gate a second, looser signal to tell the two situations apart for its message text
# ONLY - it never lifts the gate itself; Test-OverlapOkExplanation above remains the sole
# acceptance check (Do Not Change: the label+explanation mechanism). Looser than the
# strict pattern: allows up to 3 non-alphanumeric characters (any Markdown wrapper, not just the
# three forms accepted above) immediately around the key, and does not require a colon - it only
# asks "does a line here look like someone tried to write an explanation, not merely mention the
# label". It DOES require something (on the same line) after the key/wrapper, so a bare label-list
# line like "- overlap-ok" (no colon, no reason, nothing after the word at all) is NOT a candidate -
# without that requirement, such a line made the gate claim "an explanation is already there, reword
# it" for a body that has no explanation attempt whatsoever (non-blocking review note).
function Test-OverlapOkExplanationCandidate([string]$body) {
    if ([string]::IsNullOrEmpty($body)) { return $false }
    return ($body -match '(?im)^\s*(?:[-*]\s+)?[^a-zA-Z0-9\r\n]{0,3}overlap-ok[^a-zA-Z0-9\r\n]{0,3}[ \t]*\S')
}
