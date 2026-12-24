# Parses and builds the MODEL stamps that name which model actually ran a worker and a
# reviewer.
#
# Why this exists
# ----------------
# A shift that runs every worker and reviewer on Opus exists to compare its defect-regression
# rate against Sonnet shifts. That comparison was impossible to make: the model a subagent ran on was
# written down nowhere at all - not in the PR body, not in the review verdict, not in
# `task-brief-v1`/`worker-result-v1`. `scripts/gates.json` carries the configured default
# ("worker: sonnet, reviewer: opus"), and a default is not a record: it says what should have
# happened, never what did.
#
# So the model becomes a protocol field, stamped into the two artifacts GitHub keeps forever:
#
#   rfg-implementer-model: sonnet      <- in the PR body ("Provenance" section)
#   rfg-reviewer-model: opus           <- in the review verdict body, next to rfg-review-session:
#
# Both use the same "`key: value` line anywhere in the body" shape that
# `scripts/lib/claim-holder.ps1`'s `rfg-review-session:` stamp and
# `scripts/lib/review-remediation.ps1`'s `rfg-remediation:` stamp already use - an anchored
# regex over one line, never an interpretation of the surrounding prose. Nothing here parses
# markdown; a stamp inside a fenced code block counts exactly as much as one in a bullet,
# which is the honest cost of the shape all three stamps share.
#
# The value is a free string on purpose, not a closed vocabulary. It is whatever the launcher
# typed into the `Agent model:` field of the call it launched (`sonnet`, `opus`, ...). Model
# names are a vendor's namespace, they change without asking this repository, and a validated
# whitelist here would turn a new model name into a red gate on a PR that did nothing wrong.
# What IS normalized: trimming and lowercasing on read, so `Opus` and `opus ` compare equal.
# The loop now stamps the exact id (`claude-opus-5-5`); older `opus` / `sonnet`
# stamps were served as Opus 5 / Sonnet 5 by the alias and are deliberately NOT merged into the
# exact-id rows - they are a different model (docs/protocol.md, `model` field).
#
# What a MISSING stamp means, and why it is never a refusal
# ---------------------------------------------------------
# Same posture `claim-holder.ps1` documents for `rfg-review-session: (unset)`: a stamp that is
# absent is a FINDING (the removed advisory PR stamp checker), never a blocked merge.
# Blocking a merge over a missing provenance line would cost a shift for a configuration slip,
# while the thing actually being measured here - a regression rate over dozens of PRs - is not
# harmed by a handful of unattributed rows as long as they are VISIBLE as unattributed rather
# than silently folded into some model's count. `Get-UnattributedModelMarker` is that visible
# value for a verdict posted with no model known.
#
# The backfill window
# --------------------------------------
# The comparison needs the sonnet side of it, and the sonnet side was merged before this file
# existed - no PR merged on 01-02.09 carries a stamp, and none ever will. Those rows are
# resolved from `dispatcher.md` step 4's default AS IT STOOD ON THOSE DATES (worker sonnet,
# reviewer opus) and marked `assumed`. The mark is not decoration: an assumed row is a claim
# about a default nobody verified per-PR, and `scripts/model-regression-report.ps1` prints it (Historical: tag anwisa-2.x-final.)
# in its own column so an assumed sonnet is never added into an explicitly stamped sonnet
# count. The window is deliberately CLOSED at both ends (not "everything before today"):
# outside it, an unstamped PR resolves to `unknown`, because the further back you go the less
# the recorded default has to do with what actually ran.
#
# No `#Requires -Version 7`: pure string/date work, dot-sourced by scripts that require 7
# themselves, kept version-agnostic for the same reason `scripts/lib/claim-holder.ps1` and
# `scripts/lib/review-remediation.ps1` document for themselves.

# `[ \t]*` after the colon, never `\s*`: `.github/pull_request_template.md` ships
# `rfg-implementer-model:` empty, and `\s*` would cross the line break and read the next line
# of the body as the model.
$script:ImplementerModelStampPrefix = 'rfg-implementer-model:'
$script:ImplementerModelStampPattern = '(?m)^\s*rfg-implementer-model:[ \t]*(\S.*?)\s*$'
$script:ReviewerModelStampPrefix = 'rfg-reviewer-model:'
$script:ReviewerModelStampPattern = '(?m)^\s*rfg-reviewer-model:[ \t]*(\S.*?)\s*$'

# Stamped when a verdict is posted by a session that declared no model at all (neither -Model
# nor ANWISA_AGENT_MODEL). Distinct string from claim-holder.ps1's '(unset)' session marker on
# purpose: the two answer different questions, and a report that shows them both should never
# make the reader work out which column an '(unset)' belongs to.
$script:UnattributedModelMarker = 'unattributed'

# Resolution source of a model value, as reported by Resolve-PrModel below.
#   stamp   - read from an explicit stamp line in the artifact itself.
#   assumed - no stamp; filled from the recorded dispatcher default for a merge date inside
#             the backfill window (AC-5).
#   unknown - no stamp and no applicable default.
$script:ModelSourceStamp = 'stamp'
$script:ModelSourceAssumed = 'assumed'
$script:ModelSourceUnknown = 'unknown'

# The backfill window (AC-5), half-open [Start, End) in UTC: PRs merged on 2026-09-01 and
# 2026-09-02. 2026-09-03 is excluded because that is the day the Opus shift starts AND the day
# this stamp lands - a PR merged that day is either stamped, or genuinely unknown.
$script:AssumedWindowStartUtc = [datetime]::SpecifyKind([datetime]'2026-09-01T00:00:00', [System.DateTimeKind]::Utc)
$script:AssumedWindowEndUtc = [datetime]::SpecifyKind([datetime]'2026-09-03T00:00:00', [System.DateTimeKind]::Utc)

# docs/roles/dispatcher.md step 4's default as it stood over the window above. A copy of a
# value that lives in prose, which is exactly what makes it a defensible constant here: the
# report needs the default OF THOSE DATES, so it must not follow a later edit of that file.
$script:AssumedWindowModels = @{
    implementer = 'sonnet'
    reviewer    = 'opus'
}

function Get-ImplementerModelStampPrefix { return $script:ImplementerModelStampPrefix }
function Get-ReviewerModelStampPrefix { return $script:ReviewerModelStampPrefix }
function Get-UnattributedModelMarker { return $script:UnattributedModelMarker }
function Get-AssumedModelWindow {
    return [pscustomobject]@{
        StartUtc = $script:AssumedWindowStartUtc
        EndUtc   = $script:AssumedWindowEndUtc
        Models   = $script:AssumedWindowModels.Clone()
    }
}

# Normalizes a model name for comparison and reporting: trimmed, lowercased, and mapped to the
# unattributed marker when there is nothing to report. Returns the marker, never $null, so a
# caller building a stamp line always has a value to write.
function ConvertTo-ModelName {
    param([string]$Model)

    if ([string]::IsNullOrWhiteSpace($Model)) { return $script:UnattributedModelMarker }
    # Strip control characters (newlines included) before this value is ever interpolated
    # into a body that gets posted externally (e.g. a GitHub review) - an embedded newline
    # would let a forged extra line (a spurious verdict, a fake stamp) ride into a real,
    # permanent, public post. \p{Cc} covers C0/C1 control codes, which includes \r and \n.
    $sanitized = [regex]::Replace($Model.Trim(), '\p{Cc}', '')
    if ([string]::IsNullOrWhiteSpace($sanitized)) { return $script:UnattributedModelMarker }
    return $sanitized.ToLowerInvariant()
}

function New-ImplementerModelStamp {
    param([string]$Model)
    return "$($script:ImplementerModelStampPrefix) $(ConvertTo-ModelName -Model $Model)"
}

function New-ReviewerModelStamp {
    param([string]$Model)
    return "$($script:ReviewerModelStampPrefix) $(ConvertTo-ModelName -Model $Model)"
}

# Appends the reviewer model stamp to a verdict body, preserving whatever the reviewer wrote -
# same contract, and same blank-line separation, as Add-ReviewSessionStamp in
# scripts/lib/claim-holder.ps1. An already-stamped body is returned unchanged rather than
# double-stamped: gh-reviewer.ps1 is not the only possible caller, and two stamp lines with
# different values would give the parser below a first-match answer nobody chose.
function Add-ReviewerModelStamp {
    param([string]$Body, [string]$Model)

    if ((Get-ReviewerModel -Body $Body)) { return $Body }
    $stamp = New-ReviewerModelStamp -Model $Model
    if ([string]::IsNullOrWhiteSpace($Body)) { return $stamp }
    return ($Body.TrimEnd() + "`n" + $stamp)
}

# Returns the model named by an `rfg-implementer-model:` line in a PR body, normalized, or
# $null when the body carries no such line at all. $null and the unattributed marker are
# different answers: the first means nobody stamped anything, the second means a session
# stamped "I do not know", and only the first is eligible for the AC-5 backfill.
function Get-ImplementerModel {
    param([string]$Body)

    if ([string]::IsNullOrWhiteSpace($Body)) { return $null }
    if ($Body -match $script:ImplementerModelStampPattern) { return (ConvertTo-ModelName -Model $Matches[1]) }
    return $null
}

function Get-ReviewerModel {
    param([string]$Body)

    if ([string]::IsNullOrWhiteSpace($Body)) { return $null }
    if ($Body -match $script:ReviewerModelStampPattern) { return (ConvertTo-ModelName -Model $Matches[1]) }
    return $null
}

# The one place "which model does this artifact belong to" is decided, for both roles and for
# both the stamped and the unstamped case (AC-4 reads it for every row of its table, AC-5 is
# entirely this function's `assumed` branch).
#
# -Role is 'implementer' or 'reviewer'; -Body is the PR body or the verdict body; -MergedAt is
# the merge timestamp (any DateTime or a parseable string; $null when unknown). Returns
# { Model; Source; Assumed } - Assumed is the boolean form of Source for callers that only
# want the flag.
function Resolve-PrModel {
    param(
        [ValidateSet('implementer', 'reviewer')]
        [string]$Role,
        [string]$Body,
        $MergedAt
    )

    $stamped = if ($Role -eq 'implementer') { Get-ImplementerModel -Body $Body } else { Get-ReviewerModel -Body $Body }
    if ($stamped) {
        return [pscustomobject]@{ Model = $stamped; Source = $script:ModelSourceStamp; Assumed = $false }
    }

    if (Test-InAssumedModelWindow -MergedAt $MergedAt) {
        return [pscustomobject]@{ Model = $script:AssumedWindowModels[$Role]; Source = $script:ModelSourceAssumed; Assumed = $true }
    }

    return [pscustomobject]@{ Model = $script:ModelSourceUnknown; Source = $script:ModelSourceUnknown; Assumed = $false }
}

# True when a merge timestamp falls inside the AC-5 backfill window. Everything is compared in
# UTC: `gh pr view --json mergedAt` returns a Z-suffixed instant, and a local-time comparison
# would silently move the window by the host's offset - on this project's own Windows host
# (UTC+3) that is enough to pull 2026-09-03 03:00 local back into the window.
function Test-InAssumedModelWindow {
    param($MergedAt)

    if ($null -eq $MergedAt) { return $false }
    $value = $null
    if ($MergedAt -is [datetime]) {
        $value = $MergedAt
    }
    else {
        $text = [string]$MergedAt
        if ([string]::IsNullOrWhiteSpace($text)) { return $false }
        $parsed = [datetime]::MinValue
        $styles = [System.Globalization.DateTimeStyles]::AdjustToUniversal -bor [System.Globalization.DateTimeStyles]::AssumeUniversal
        if (-not [datetime]::TryParse($text, [System.Globalization.CultureInfo]::InvariantCulture, $styles, [ref]$parsed)) { return $false }
        $value = $parsed
    }

    $utc = if ($value.Kind -eq [System.DateTimeKind]::Utc) { $value } else { $value.ToUniversalTime() }
    return ($utc -ge $script:AssumedWindowStartUtc -and $utc -lt $script:AssumedWindowEndUtc)
}
