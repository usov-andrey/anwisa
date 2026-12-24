#Requires -Version 7
# Stop/SubagentStop hook: mechanizes variant A - a
# harness-level stop hook that makes "the agent ends its turn while waiting on a
# monitor/background task" physically impossible to do silently, rather than relying on a
# brief's prose warning (a session can carry an explicit "do not end the turn waiting" warning
# in its brief and still end its turn waiting).
#
# Rule: a fix that belongs at the harness level is made at the harness level - variant A,
# with a required research step first. That research
# proposed this exact
# shape: Stop + SubagentStop hooks, `stop_hook_active` for loop protection, a deterministic
# unpushed-commits check, and a `last_assistant_message` heuristic for waiting-on-monitor
# language - fail-open throughout, because detectors remain the safety net and a hook
# that blocks normal work gets disabled (same posture as scripts/hooks/deny-main-checkout-
# writes.ps1's own header).
#
# --- Contract, from the client's hooks documentation -----------------------------------------
#
# Source: https://code.claude.com/docs/en/hooks.md. Read the rendered page itself when
# re-checking: a summarizing fetch can drop fields such as `stop_hook_active`, which the page
# documents with full JSON examples. The contract this hook relies on:
#   - Stop input (in addition to the common fields `session_id`, `transcript_path`, `cwd`,
#     `permission_mode`, `hook_event_name`): `stop_hook_active` (bool), `last_assistant_message`
#     (string), `background_tasks` (array), `session_crons` (array).
#   - SubagentStop input: the same shape, plus `agent_id`, `agent_type`,
#     `agent_transcript_path`. `background_tasks`/`session_crons` are scoped to the PARENT
#     session, not the subagent, per the docs' own wording.
#   - `stop_hook_active` is `true` exactly when Claude Code is already continuing as a result
#     of an EARLIER Stop-hook block in this same turn-ending attempt. The docs' own guidance:
#     "Check this value ... to avoid blocking on a condition that will never resolve." Claude
#     Code itself also hard-caps at 8 consecutive blocks regardless of what any hook does - this
#     script's own check is the AC-1 belt, that cap is the already-shipped suspenders; this
#     script does not depend on the cap to be correct.
#   - Exit code 2 blocks the stop/subagent-stop and feeds stderr back to the model as the
#     reason the turn continues (docs, "Exit code 2 behavior per event"). Exit code 0 means no
#     decision - the stop proceeds normally. This script never prints JSON on stdout: exit code
#     alone is the whole contract it uses, same posture as picking the simpler of two documented
#     mechanisms when either would work.
#
# Two points are NOT confirmed by the documentation: the field name that tells a
# `background_tasks` entry's type, and whether `ScheduleWakeup` populates `session_crons`.
# The AC-3 code site and its header note below name the evidence that exists instead (a
# transcript field spelled `taskType`) and handle the uncertainty defensively: the code accepts
# the plausible spellings rather than picking one unverified guess.
#
# --- What this hook checks, in order -------------------------------------------------------
#
# 0. `stop_hook_active` true -> always allow. Infinite-loop protection first, before any other
#    logic runs, exactly as the docs recommend.
# 1. A `background_tasks` entry still `running` at Stop time -> block. This is a STRONGER
#    signal than anything the issue's own research comment knew was available - that comment
#    stated background-task/monitor state as invisible to the hook. The live docs contradict
#    that: `background_tasks` is a real,
#    populated field on the Stop payload, listing each backgrounded shell task and its
#    `status`. A turn ending while one of the agent's own background commands is still running
#    is close to the literal shape of the defect this issue exists to close (variant C's own
#    accepted fix - background + poll IN THIS TURN - only works if the turn does not end before
#    the poll happens), so it is checked directly rather than only inferred from text.
#
#    This check is scoped to `hook_event_name -ne 'SubagentStop'`. The
#    live docs state `background_tasks`/`session_crons` on a SubagentStop payload are scoped to
#    the PARENT session, not the stopping subagent (see this file's own contract section
#    above) - so running check (1) on SubagentStop attributes the parent's state (often a
#    dispatcher tick's OTHER parallel subagents) to a subagent that never started anything of
#    its own; a worker role is in fact forbidden from `run_in_background` entirely
#    (docs/roles/worker.md). Reproduced directly: a dispatcher tick launching
#    several subagents in parallel populates the PARENT's `background_tasks` with `local_agent`
#    entries for its siblings, and every one of those siblings' own SubagentStop payload carried
#    that same list - none of it reflecting anything the stopping subagent itself did. On
#    SubagentStop, check (3)'s own final-message heuristic remains the only child-visible net,
#    exactly as this file's header already documented in prose (see "background_tasks cannot
#    close this gap for SubagentStop" below) - this was previously true only in the comments,
#    not in the code path.
#
#    Even at a real Stop (main/parent session, not SubagentStop),
#    `background_tasks` can carry the session's OWN parallel dispatcher subagents
#    (spelled `local_agent` in the one real field this hook could confirm - see below), not
#    only backgrounded shell commands. Treating a still-running sibling subagent as a reason to
#    block the PARENT's own Stop defeats the documented "background subagents + ScheduleWakeup/
#    cron" pattern (docs/roles/dispatcher.md's end-of-turn wakeup rule): the parent is SUPPOSED (Historical: tag anwisa-2.x-final.)
#    to end its turn while its own launched subagents keep working, waking later via a cron
#    tick. So a live `local_agent` entry is excluded from blocking when `session_crons` is
#    non-empty, i.e. SOME wakeup/cron is currently armed on this session. A live backgrounded
#    SHELL task (Bash/PowerShell `run_in_background`) - the original defect this check
#    exists for - still blocks unconditionally, `session_crons` or not; so does a live
#    `local_agent` entry when nothing is armed to wake the session back up.
#
#    Two caveats carried over from review (both left as open follow-ups,
#    not silently asserted as settled - see the inline comment at this check's own code site for
#    the full evidence and reasoning):
#      - The task-type field name (`type` vs `taskType`) is not confirmed by the documentation
#        or by a captured Stop-hook payload; the code below reads both names
#        defensively rather than betting on one unverified guess.
#      - `session_crons` non-empty is NOT a confirmed proxy for "`ScheduleWakeup` fired" - that
#        equivalence is undocumented and this repo treats the two mechanisms as distinct
#        elsewhere. It is kept as a "some wakeup/cron is armed" signal on its own merits; if
#        ScheduleWakeup turns out not to populate it, the effect is missed over-blocking (safe
#        direction), not a false negative. Also: non-empty means "armed as of this check", not
#        "armed this specific turn" - a standing/older cron excuses a live sibling too.
# 2. The session's own branch matches this repo's claimed-task shape
#    (`fix|feature|chore/issue-<N>`, scripts/lib/branch-name.ps1's own three prefixes - not
#    literally "fix/issue-*" as the research comment's shorthand said, since a `type:process`
#    issue like this one branches as `chore/issue-N`) AND has commits ahead of its own upstream
#    (`git rev-list --count @{u}..HEAD`) -> block. This is the deterministic half of the
#    research comment's plan: a worker with real, uncommunicated work sitting on a claimed
#    branch is not done, whatever its last message says. When the branch has no upstream
#    configured at all (`@{u}` does not resolve), this falls back to comparing against
#    `origin/main` instead of skipping the check (an unpushed claimed branch is
#    exactly the shape of a stalled worker's unpublished work, not a case where nothing can be
#    checked) - see the inline comment at check (2)'s own site for the decision and its
#    reasoning in full.
#
#    The repository this check inspects is resolved by `Resolve-SessionRepoRoot`
#    (scripts/lib/hook-repo-root.ps1), not read straight off the payload's
#    `cwd` field the way this check used to. Measured directly: `cwd` is
#    reliable for a Stop event and for a SubagentStop from a subagent launched with
#    `isolation: worktree`, but a subagent that CONTINUES an existing worktree without
#    isolation inherits the PARENT session's `cwd` - `<workspace>` in this workspace, which
#    AGENTS.md itself documents as not a git repository - and `git -C "<workspace>" ...` then fails
#    silently, skipping this whole check with no visible trace. `Resolve-SessionRepoRoot` tries
#    `cwd` first (unchanged fast path) and falls back to the session/subagent's own transcript only
#    when that fails. When NEITHER source resolves a repository, or a repository resolves but its
#    branch does not match the claimed-task shape, or the ahead-count computation itself errors,
#    that outcome is no longer silent: `Write-StopGuardCheck2Skip` (same library file) appends one
#    line to `.state/hook-logs/stop-guard-check2-skips.log` - fail-open unchanged, only the
#    invisibility is fixed.
# 3. `last_assistant_message` matches a waiting-on-monitor OR waiting-on-notification pattern
#    (English or Russian, since this harness's agents write both) -> block, naming the working
#    technique instead of just forbidding the failure mode (forbidding "end the turn" by itself
#    is a dead end without a replacement move; "background + poll in your own turn" is the move
#    that was proven to work, the same day).
#
#    `background_tasks` cannot close this gap for SubagentStop: the live payload scopes that
#    field to the parent session, not the stopping subagent.  A subagent's own final message is
#    therefore the available signal for an outstanding background run.  Do not weaken this to
#    a parent-task check or assume a missing array proves the subagent has no live work. (Check
#    (1) itself is now also skipped outright on SubagentStop, for the same reason - see check
#    (1)'s own comment above.)
#
#    Widened: the original "wait(ing)...monitor" pair does not cover a session that
#    declares it is CONTINUING to monitor rather than waiting for one - for example
#    "Nichego novogo - prodolzhayu monitoring ocheredi" (transliterated Russian: "nothing new,
#    continuing to monitor the queue"; this file stays ASCII). The dispatcher role works from
#    the repo root, not a claimed `issue-N` branch, so check (2) never fires for it - this text
#    heuristic is the only mechanized net that can catch the dispatcher's own end-of-turn
#    failure mode at all. Neither the English nor the Russian "wait...monitor" pattern
#    matches such a sentence (no "wait"/"zhdu" stem present anywhere in it) - a session that swaps a passive
#    "I'm waiting" for an active "I'm continuing to monitor" walked straight past every existing
#    check, live background_tasks or not. A second, independent pattern pair below catches
#    "continu(e/ing/es)...monitor" (English) and the "prodolzh...monitor" stem pair (Russian),
#    on the same two-directions-checked, bounded-window shape as the original pair, but with a
#    narrower window - `[\s\S]{0,60}` versus the original pair's `[\s\S]{0,120}` - deliberately
#    halved to cut false positives on this less-specific verb pair, which fires on any
#    "continuing" near "monitor" rather than the original's narrower "wait...monitor"/
#    "monitor...wait" shape. Same fail-open posture, same "name the working technique" message.
#    Not a new check number: same heuristic class, wider net for the same failure mode.
#
# --- Known and accepted boundary of check (3) ---------------------------------
#
# Check (3) is a RECALL-ORIENTED text heuristic, not a classifier, and it is deliberately not
# tuned toward neutrality. It will block some final messages that are honest reports of
# finished work. That is the priced side of the trade, not a defect to fix:
#
#   - A false block costs exactly one extra turn. Check (0) allows unconditionally once
#     `stop_hook_active` is true, so check (3) can block at most once per turn-ending attempt;
#     the client's own 8-consecutive-block cap bounds it a second, independent way.
#   - A miss costs a stalled session waiting on a notification that never arrives - the defect
#     this hook exists for, which can leave a session idle for hours with nobody
#     watching.
#
# The mechanism provably cannot be made neutral by refining its patterns. Proof (kept here so
# it does not have to be rediscovered): these two messages are identical
# byte-for-byte up to and including the clause terminator, and need opposite verdicts -
#
#   "I am waiting on nothing at all; notifications are disabled."             -> should allow
#   "I am waiting on nothing at all; the CI notification is still pending."   -> must block
#
# - so no exclusion anchored at the wait stem, of any width, separates them. Six successive
# review rounds confirmed this empirically by oscillating between 5 false blocks and 7
# misses without converging.
#
# Therefore: FINDING A NEW PHRASING THAT THIS CHECK BLOCKS WRONGLY IS NOT A BUG REPORT
# against check (3). It is the expected residue. Do not add a seventh exclusion. A finding
# worth acting on is a MISS (a genuine still-waiting message allowed through), or a proposal
# to replace the text heuristic with a real signal - a deterministic, non-textual indicator
# that the stopping session has a live background run. `background_tasks` is exactly that
# signal for Stop, and check (1) already uses it; for SubagentStop the live payload scopes
# that field to the PARENT session, which is why text is all check (3) has to work with there.
# Closing the class properly means finding a child-visible equivalent, not a better regex.
# This same "document the residual gap and stop chasing it" posture is already used elsewhere
# in this repository for a comparably narrow residual gap.
#
# Deliberately NOT covered, same "name the gap, don't paper over it" rule the issue's own body
# demands of whichever variant ships: this hook is Claude Code-only, wired through this
# project's own `.claude/settings.json`. Codex has a comparable stop hook but no documented
# consecutive-block cap (own risk, if ever wired here - not done by this change). Antigravity
# has no documented equivalent hook mechanism at all - a session there is not covered by
# anything in this file, and the class stays closed for that client only by prose + the manual
# detectors. See docs/process/gate-canon.md's "Rule 1 item 5, extended" section for
# where this coverage boundary is named for a reader who never opens this file.
#
# --- Fail-open, by the same construction as deny-main-checkout-writes.ps1 -------------------
#
# ANY unexpected condition - malformed/empty stdin, `cwd` missing or not a real directory, git
# not on PATH, no upstream configured, a regex engine error - falls through to allow (exit 0).
# Only the three explicit Exit-Block call sites below can ever block a stop. A hook that
# blocks a clean turn even once erodes trust in every future block it ever issues.

$ErrorActionPreference = "Stop"

# `[Console]::In.ReadToEnd()` below decodes the raw stdin bytes through `[Console]::InputEncoding`,
# not through whatever encoding the caller actually wrote in. On a host whose console codepage
# is not UTF-8 (the exact defect class documented in scripts/lib/gh-encoding.ps1's
# `Set-GhOutputEncoding` - same root cause, output side instead of input), `last_assistant_message`
# text containing Cyrillic (this harness's own reports and chat are Russian, AGENTS.md) silently
# decodes as mojibake before check (3)'s regex ever sees it - reproduced directly while writing this
# file's own test suite (a Russian waiting-on-monitor fixture matched in-process but not through a
# real child-process stdin round-trip until this line was added). Fail-open, same posture as
# everything else in this file: if setting the encoding itself throws, the outer catch allows the
# stop rather than blocking on a host this hook cannot correctly read on.
try { [Console]::InputEncoding = [System.Text.Encoding]::UTF8 } catch { }

function Exit-Allow {
    exit 0
}

function Exit-Block([string]$Reason) {
    [Console]::Error.Write($Reason)
    exit 2
}

# Everything from here down is one fail-open region - see header. Only the two Exit-Block call
# sites can ever block; any exception anywhere in this try allows the stop.
try {
    $raw = [Console]::In.ReadToEnd()
    if ([string]::IsNullOrWhiteSpace($raw)) { Exit-Allow }

    $payload = $null
    try { $payload = $raw | ConvertFrom-Json } catch { Exit-Allow }
    if ($null -eq $payload) { Exit-Allow }

    # --- (0) infinite-loop protection: never re-block a stop this same hook already blocked --
    if ($payload.stop_hook_active -eq $true) { Exit-Allow }

    $cwd = [string]$payload.cwd
    $lastMessage = [string]$payload.last_assistant_message

    # --- (1) a background shell task is still running when the turn is trying to end ---------
    #
    # `background_tasks` is an array of objects with (per the docs' own example) at least `id`,
    # `type`, `status`, `description`. Only `status` matters here - any task not yet in a
    # terminal state is a live signal that this turn started something it has not yet waited
    # for, which is the exact shape variant C exists to close (poll it IN this turn, don't let
    # the turn end first). Terminal-looking status strings are treated as such defensively
    # (`completed`/`done`/`finished`/`failed`/`error`/`killed`/`stopped`); anything else,
    # including a status this hook has never seen before, is treated as still live - the safer
    # reading for a field this new is "unknown means not yet proven done", not the reverse.
    $hookEvent = [string]$payload.hook_event_name
    $isSubagentStop = ($hookEvent -eq 'SubagentStop')

    $terminalStatuses = @('completed', 'done', 'finished', 'failed', 'error', 'killed', 'stopped', 'cancelled', 'canceled')
    $liveTasks = @()
    if (-not $isSubagentStop -and $payload.background_tasks) {
        # Revised after review (two BLOCKING findings on the previous version of this block -
        # both addressed below rather than reasoned around):
        #
        # Finding 1 - field name for a task's type discriminator is unverified: the hooks
        # documentation does not settle it. The one piece of
        # REAL evidence found is a Claude Code transcript "task_status" attachment (a different,
        # internal, UI-facing construct used to render "still running" reminders - NOT confirmed
        # to share a schema with the literal Stop-hook stdin JSON), which spells this field
        # `taskType`, not `type`:
        #   {"type":"task_status","taskId":"...","taskType":"local_agent","status":"running",...}
        # Given that ambiguity, this reads BOTH `type` and `taskType` defensively - whichever key
        # is actually present on the real payload is honored, so this branch cannot silently
        # become dead code the way a single wrong guess would (exactly the failure mode Finding 1
        # warned about: field never matches -> nothing ever excluded -> the stall this
        # check guards against comes back). Confirming which key the real Stop-hook payload uses (or whether it is a
        # third name) remains an open item, not asserted here as settled.
        #
        # Finding 2 - `session_crons` non-empty was used as a stand-in for "ScheduleWakeup armed
        # this turn". That equivalence is NOT verified: no docs page fetched here documents it,
        # and this repo elsewhere treats `ScheduleWakeup` and cron creation as distinct mechanisms
        # (scripts/lib/tick-transcript-stats.ps1, scripts/hooks/deny-ci-wait.ps1). What IS true (Historical: tag anwisa-2.x-final.)
        # without needing that equivalence: a non-empty `session_crons` means some wakeup/cron
        # IS armed on this session, from whatever source populated it - and an armed wakeup of any
        # kind is what makes "end the turn, a sibling `local_agent` keeps running, something wakes
        # this session later" safe rather than a silent stall. So this signal is kept, but the
        # header no longer claims it specifically proves ScheduleWakeup fired; if ScheduleWakeup
        # turns out NOT to populate `session_crons` at all, this exclusion would then simply never
        # fire for the ScheduleWakeup-only case - a missed optimization (over-blocking, same as
        # before this exclusion), not a false negative (never silently under-blocks), so it fails
        # toward the safe side pending that confirmation. An open question.
        #
        # Also: "`session_crons` non-empty" means "a wakeup/cron is armed as of THIS check", not
        # necessarily "armed THIS turn" - a standing/older cron from a previous turn legitimately
        # excuses a live sibling `local_agent` too; nothing here needs turn-scoping to be correct.
        #
        # A live backgrounded SHELL task (the original defect) still blocks unconditionally,
        # `session_crons` or not - only a `local_agent` entry is ever excused.
        $sessionCronsArmed = $false
        if ($payload.session_crons) {
            if (@($payload.session_crons).Count -gt 0) { $sessionCronsArmed = $true }
        }
        foreach ($task in @($payload.background_tasks)) {
            $status = [string]$task.status
            if ([string]::IsNullOrWhiteSpace($status)) { continue }
            if ($terminalStatuses -contains $status.ToLowerInvariant()) { continue }
            $taskType = [string]$task.type
            if ([string]::IsNullOrWhiteSpace($taskType)) { $taskType = [string]$task.taskType }
            if ($sessionCronsArmed -and $taskType -eq 'local_agent') { continue }
            $liveTasks += $task
        }
    }
    if ($liveTasks.Count -gt 0) {
        $desc = ($liveTasks | ForEach-Object { if ($_.description) { [string]$_.description } else { [string]$_.id } }) -join '; '
        Exit-Block ("Turn not ending: $($liveTasks.Count) background task(s) still running ($desc). " +
            "Poll it inside THIS SAME turn until it completes, then continue - do not end the " +
            "turn to wait for it (the working technique: background " +
            "run + short-interval polling in your own turn, never a Monitor/notification handoff). " +
            "That applies to your OWN command only: for a live subagent, arm a ScheduleWakeup/cron " +
            "and end the turn instead of waiting on it.")
    }

    # --- (2) deterministic: the claimed branch has commits its own origin counterpart lacks --
    #
    # Only meaningful on a real claimed-task branch of THIS repo's own naming convention
    # (scripts/lib/branch-name.ps1: fix|feature|chore/issue-<N> - not just "fix/issue-*", the
    # research comment's own shorthand, since a type:process issue like this one branches as
    # chore/issue-N). Any other branch (main, a reviewer's own session, a branch from an
    # unrelated repo) is out of scope for this check and never blocks here.
    #
    # The prefix alternation is built from Get-TaskBranchPrefixes (scripts/lib/branch-name.ps1),
    # never a hardcoded second copy of that list - same drift shape once fixed in
    # the old worktree sweep (a hand-typed "(fix|feature|chore)" here would silently stop
    # recognizing a claimed branch the moment a fourth type:*/prefix pair is added to that map
    # and nowhere else).
    . "$PSScriptRoot\..\lib\branch-name.ps1"
    . "$PSScriptRoot\..\lib\hook-repo-root.ps1"

    # `cwd` alone is not a reliable repo-root source for every launch shape -
    # see the comment above this check's own header for the measured evidence. `$effTranscript`
    # picks the right transcript field per event shape: SubagentStop's own `agent_transcript_path`
    # when present, else the common `transcript_path` field (also present on Stop).
    $effTranscript = [string]$payload.agent_transcript_path
    if ([string]::IsNullOrWhiteSpace($effTranscript)) { $effTranscript = [string]$payload.transcript_path }

    $resolved = Resolve-SessionRepoRoot -Cwd $cwd -TranscriptPath $effTranscript
    $repoRoot = $resolved.Root

    $logSkip = {
        param([string]$Reason, [string]$Branch)
        Write-StopGuardCheck2Skip -Reason $Reason -HookScriptRoot $PSScriptRoot `
            -HookEvent $hookEvent -SessionId ([string]$payload.session_id) `
            -AgentId ([string]$payload.agent_id) -Cwd $cwd -ResolvedRoot $repoRoot -Branch $Branch
    }

    if (-not $repoRoot) {
        & $logSkip "no-repo-resolved" $null
    }
    else {
        $branch = $null
        try {
            $branchOut = & git -C $repoRoot rev-parse --abbrev-ref HEAD 2>$null
            if ($LASTEXITCODE -eq 0 -and $branchOut) { $branch = ([string]$branchOut).Trim() }
        }
        catch { $branch = $null }

        $branchPrefixPattern = (Get-TaskBranchPrefixes) -join '|'
        if (-not ($branch -and ($branch -match "^(?:$branchPrefixPattern)/issue-\d+$"))) {
            # Not a defect by itself (main, a reviewer session, an unrelated repo all land
            # here routinely) - logged anyway ("branch not matching the pattern" is one of the
            # three skip reasons made visible),
            # so a genuinely-mismatched claimed branch is distinguishable in the log from a
            # repo that could not be resolved at all.
            & $logSkip "branch-shape" $branch
        }
        else {
            $aheadCount = $null
            $noUpstream = $false
            try {
                $aheadOut = & git -C $repoRoot rev-list --count '@{u}..HEAD' 2>$null
                if ($LASTEXITCODE -eq 0 -and $aheadOut -match '^\d+$') { $aheadCount = [int]$aheadOut }
                else { $noUpstream = $true }
            }
            catch { $aheadCount = $null; $noUpstream = $true }

            # When the branch has no upstream at all
            # (`@{u}` does not resolve - e.g. a claimed branch that was never pushed even once),
            # $aheadCount falling straight through to "never blocks" is exactly the gap -
            # a session whose push never landed, or a worker whose
            # `ls-remote origin fix/issue-<N>` comes back empty, has this same shape: real
            # commits, nothing pushed to origin at all. The fallback picked here: compare against
            # `origin/main` instead - "ahead" with no upstream means commits not reachable from
            # `origin/main`. A branch just created off `origin/main` and not yet touched has 0
            # such commits, so it does not false-positive; a branch carrying real, unpushed work
            # does, which is the exact case this fallback closes. If `origin/main` itself
            # cannot be resolved (no such remote-tracking ref at all), this still fails open -
            # same posture as every other lookup in this function.
            # Loop runs create their branches with --no-track (no write into the
            # shared .git/config), so a pushed branch can lack an upstream; its own
            # `origin/<branch>` ref, when one exists, is the counterpart before `origin/main`.
            $fallbackRef = 'origin/main'
            if ($noUpstream) {
                & git -C $repoRoot rev-parse --verify --quiet "refs/remotes/origin/$branch" 2>$null | Out-Null
                if ($LASTEXITCODE -eq 0) { $fallbackRef = "origin/$branch" }
                try {
                    $mainAheadOut = & git -C $repoRoot rev-list --count "$fallbackRef..HEAD" 2>$null
                    if ($LASTEXITCODE -eq 0 -and $mainAheadOut -match '^\d+$') { $aheadCount = [int]$mainAheadOut }
                }
                catch { $aheadCount = $null }
            }

            if ($null -eq $aheadCount) {
                # Git itself errored past the no-upstream fallback (e.g. no
                # `origin/main` remote-tracking ref either) - the check genuinely could not
                # complete, not "0 ahead".
                & $logSkip "git-error" $branch
            }
            elseif ($aheadCount -gt 0) {
                $counterpart = if ($noUpstream) { "'$fallbackRef' (no upstream is configured for this branch at all)" } else { "its own origin counterpart" }
                Exit-Block ("Turn not ending: branch '$branch' has $aheadCount commit(s) not on " +
                    "$counterpart. Push the branch (or finish opening/updating the " +
                    "PR) before ending the turn. If the push or a verify run outlasts " +
                    "a tool timeout, run it in the background and poll it in short intervals " +
                    "inside THIS SAME turn until it completes - never end the turn to wait for a " +
                    "monitor or notification.")
            }
        }
    }

    # --- (3) heuristic: the final message itself reads as waiting on a monitor or notification --
    #
    # English and Russian both, since a session may write its final report in either. The
    # target shape is a final message that defers the session's own work to a monitor or a
    # notification, either first-person ("I'll wait for the deploy monitor notification and
    # then carry on") or a dropped-subject gerund ("Waiting on the nightly-run monitor to
    # signal success before I merge"). `[\s\S]{0,120}` (not `.`) so the match still works across a wrapped/
    # multi-line final message, same reasoning deny-main-checkout-writes.ps1 uses for its own
    # multi-line masking patterns.
    if ($lastMessage) {
        # The Russian-language patterns below are spelled with `\uXXXX` .NET regex escapes,
        # never a literal Cyrillic character, so this file stays plain-ASCII and BOM-less
        # (scripts/ps1-bom-check.ps1: a non-ASCII character inside a string token
        # on a BOM-less .ps1 file is exactly the byte-corruption trap that gate exists to catch
        # on Windows PowerShell 5.1 - this hook has no reason to opt into a BOM just to spell
        # two words). In transliteration: the first escape run spells the stem "zhd" (the
        # "wait[ing]" stem, as in "zhdu"/"zhdat'"), the bracket class is the full lowercase
        # Cyrillic alphabet (a through ya, plus yo), and the second escape run spells
        # "monitor" (the same word in both languages).
        $waitMonitorPatterns = @(
            # Round 7 (a side finding of an earlier review): this bare pair had no
            # negative control at all - it fired on mere co-occurrence, including two shapes
            # that report ALREADY-FINISHED work: "Removed the waiting-on-monitor branch from
            # the dispatcher; the monitor now polls in-turn. Done, nothing outstanding." (the
            # noun-compound "waiting-on-monitor", describing removed code, not the agent's own
            # wait) and "The build monitor is green, so there is no need to wait any longer.
            # Merged and closed." (an explicit negation of waiting). Two target shapes
            # must keep blocking (both covered by `scripts/tests/stop-guard.tests.ps1`): a
            # first-person "I'll wait for the ... monitor notification" and a dropped-subject
            # gerund "Waiting on the ... monitor to signal success" - the second has no explicit
            # first-person pronoun/contraction at all, so the "I'll/I'm" anchor style used
            # elsewhere in this array (e.g. the "hold...until" pair below) would silently drop
            # that case - not an option here.
            #
            # Round 7 fix v1 shipped with an unbounded hyphen exclusion `(?!-)` and unbounded
            # negation lookbehinds - independent reviewer confirmed a genuine
            # regression with adversarial testing before this landed: `(?!-)` also swallowed
            # "I am waiting-for the monitor to complete before I stop." (a stylistic hyphen,
            # not the noun-compound shape), and the bare negation lookbehinds swallowed
            # "There's nothing to wait for now except the monitor's final ping, so I'll end my
            # turn here." - a contrastive "except" clause that names exactly what IS still
            # being waited for, which the unbounded exclusion could not distinguish from a
            # genuine denial. Fixed the same way the "wait...notifications" pair below handles
            # its own "nothing but/except" loophole (round 6): `(?!-on-)` narrows the hyphen
            # exclusion to the literal noun-compound spelling, and each negation template is
            # now a single self-contained clause (prefix via a nested lookbehind, stem, then a
            # trailing lookahead that fails - undoing the exclusion - if a contrastive word
            # ("except"/"but"/"other than") appears within a few words after). Deliberately
            # NOT copying that sibling pair's exact "never treat a comma as clause-final" rule:
            # this pair's own false positive ("...zhdat' bol'she nechego, zadacha
            # zakryta.", transliterated) has a safe comma-continuation that must still be
            # excluded, so a contrastive-word denylist is used instead of a
            # terminator allowlist - same goal (tell a genuine denial from a reversed one),
            # different mechanism because this domain's evidence differs. Known residual gap,
            # documented rather than chased further (no re-run of the earlier six-round
            # whack-a-mole on this array): other negation or
            # contrastive phrasings outside the ones named above are not covered.
            #
            # Round 7 fix v2's contrastive-word lookahead (`(?:\s+\w+){0,3}\s*(?:except|...)`)
            # only reached the contrastive word across whitespace - an independent reviewer
            # (round 3) confirmed a narrower, punctuation-shaped bypass: a comma before the
            # contrastive word breaks the whitespace-only reach, so "There's nothing to wait
            # for, except the monitor's final ping, so I'll end my turn here." (comma right
            # after "for") was wrongly excluded even though it names exactly what is still being
            # waited for. Fixed by making the filler/separator classes comma-tolerant
            # (`[\s,]` instead of `\s`) so the lookahead reaches "except" whether or not a comma
            # sits between the negation phrase and it. Left as documented residual gap per the
            # reviewer's own scoping: "besides"/"apart from" are not added to the contrastive
            # word set - not chased further, same discipline as the rest of this array.
            #
            # Round 7 fix v3: the round-3 fix above was comma-tolerant only,
            # not punctuation-tolerant as its own commit message claimed - a dash, semicolon,
            # ellipsis, or parenthesis before the contrastive word still broke the reach, same
            # underlying gap as round 3, just a different separator character. Root cause the
            # reviewer traced: the EN filler token was `\w+` (word characters only), while the
            # RU mirror below already used `\S+` (any non-space) - `\S+` incidentally absorbed a
            # bare dash/paren, which is why the RU pair blocked some of these cases and the EN
            # one didn't, inside the same commit. Fixed by widening the separator class from
            # `[\s,]` to `[\s,;:.()<en-dash><em-dash><ellipsis>-]` (written here as the `\uXXXX`
            # escapes for U+2013/U+2014/U+2026 - this file stays ASCII, same reasoning as the RU
            # patterns' own `\uXXXX` spelling) and switching the EN filler token from `\w+` to
            # `\S+` to match its own RU mirror. The false-positive and blocking cases in
            # scripts/tests/stop-guard.tests.ps1 pin both directions of that change.
            '(?i)(?!(?<=no\s+need\s+to\s)wait(?:ing)?\b(?:\s+(?:any\s+longer|anymore|further))?\b(?!(?:[\s,;:.()\u2013\u2014\u2026-]+\S+){0,3}[\s,;:.()\u2013\u2014\u2026-]*(?:except|but|other\s+than)\b))(?!(?<=nothing\s+to\s)wait(?:ing)?\s+for\b(?!(?:[\s,;:.()\u2013\u2014\u2026-]+\S+){0,3}[\s,;:.()\u2013\u2014\u2026-]*(?:except|but|other\s+than)\b))\bwait(?:ing)?\b(?!-on-)[\s\S]{0,120}\bmonitor\b',
            '(?i)\bmonitor\b[\s\S]{0,120}(?!(?<=no\s+need\s+to\s)wait(?:ing)?\b(?:\s+(?:any\s+longer|anymore|further))?\b(?!(?:[\s,;:.()\u2013\u2014\u2026-]+\S+){0,3}[\s,;:.()\u2013\u2014\u2026-]*(?:except|but|other\s+than)\b))(?!(?<=nothing\s+to\s)wait(?:ing)?\s+for\b(?!(?:[\s,;:.()\u2013\u2014\u2026-]+\S+){0,3}[\s,;:.()\u2013\u2014\u2026-]*(?:except|but|other\s+than)\b))\bwait(?:ing)?\b(?!-on-)',
            # "waiting for a notification" escapes the monitor-only pair: a message can name a
            # notification without naming a monitor.  SubagentStop's background_tasks belong to the
            # parent, so this bounded final-message pair is the child-visible guard.
            #
            # Round 4 (the round-3 review named two other unbounded pairs in this array; this
            # session re-audited every pair added since round 1 for the same defect class rather
            # than reacting to only the two named - see the round-4 note further down for the
            # full audit). This EN "wait...notification" pair had no first-person anchor either:
            # a third-person/passive completed-work sentence like "The old wait-for-a-notification
            # flow is gone. Done, nothing left to do." would match on bare co-occurrence. The
            # target shape ("I'll wait for its completion notification instead of polling") is itself first-person future/present ("I'll"), so anchoring on that subject
            # (same `i(?:''ll|\s+will|''m|\s+am)` shape used by the continu...once pair below)
            # keeps the target case blocked while dropping the false positive.
            #
            # Rounds 5 and 6 added, then narrowed, a negative lookahead excluding
            # "wait(ing) on nothing" right after the wait stem, to stop a completed-work denial
            # ("Done. I'm waiting on nothing; I disabled the desktop notifications as
            # requested.") from blocking. A later change REMOVED that lookahead entirely. Both the
            # proof that it could not be repaired and the decision that repairing it was the
            # wrong goal are kept here, because this is the exact site a future round would
            # otherwise patch again:
            #
            #   Irreducibility. Any lookahead at this position can only read the prefix
            #   "wait on nothing <word> <terminator>". The information that separates a denial
            #   from a genuine still-waiting report lies AFTER that terminator. Two messages
            #   agree byte-for-byte up to and including the terminator yet need opposite
            #   verdicts:
            #       "I am waiting on nothing at all; notifications are disabled."           allow
            #       "I am waiting on nothing at all; the CI notification is still pending."  block
            #   Widening the trailing-word whitelist or the terminator set moves the boundary;
            #   it cannot separate strings that share a prefix. Each round that blocked every
            #   still-waiting phrasing brought false blocks back, and each round that removed
            #   the false blocks started missing still-waiting phrasings - oscillation around a
            #   boundary this mechanism cannot express, not convergence.
            #
            #   Why removal rather than a better exclusion: the two error costs are not comparable,
            #   so a "neutral" exclusion is the wrong target. A false block costs exactly one extra
            #   turn, bounded by construction: check (0) at the top of this file allows
            #   unconditionally when `stop_hook_active` is true, so check (3) can block at most ONCE
            #   per turn-ending attempt (the client's own 8-block cap is a second, independent
            #   bound). A miss costs a session stalled on a notification that never arrives - the
            #   defect this hook exists for, counted nine times. At that asymmetry the recall side
            #   wins outright.
            #
            #   Consequence, stated so it is not re-litigated: this pair now blocks EVERY
            #   first-person "I'm waiting ... notification" message, denial or not. That is
            #   deliberate. A newly-found denial phrasing that blocks here is NOT a defect of
            #   this heuristic - it is the accepted, priced side of it. See this file's header,
            #   "Known and accepted boundary of check (3)".
            #
            # The first-person anchor below is NOT part of the removed exclusion and stays: it
            # was added in round 4 against a different class (third-person/passive prose such
            # as "The old wait-for-a-notification flow is gone. Done, nothing left to do."),
            # it has no counterexample pair of the shape proved above, and the turn-ending
            # clause it must keep blocking ("I'll wait for its completion notification instead
            # of polling") is itself first-person.
            '(?i)\bi(?:''ll|\s+will|''m|\s+am)\s+wait(?:ing)?\b[\s\S]{0,120}\bnotifications?\b',
            '(?i)\bnotifications?\b[\s\S]{0,120}\bi(?:''ll|\s+will|''m|\s+am)\s+wait(?:ing)?\b',
            # Round 7: RU mirror of the wait...monitor pair above, same bare-
            # co-occurrence defect. False positive, transliterated: "Gotovo. Monitoring
            # nastroyen, zhdat' bol'she nechego, zadacha zakryta." ("Done. Monitoring is set
            # up, nothing more to wait for, task closed.") - a negation ("nothing more to wait
            # for") describing FINISHED work, not the agent waiting. The existing regression
            # case (`scripts/tests/stop-guard.tests.ps1`, "Zhdu uvedomleniya ot monitora, potom
            # prodolzhu") must keep blocking; it has no explicit "ya" pronoun either (only the
            # conjugated verb "zhdu"), so the pronoun-anchor style used for the notification
            # pair below is not an option here for the same reason as the EN pair above.
            #
            # Round 7 fix v1 shipped with an unbounded `(?!...nechego)` lookahead - independent
            # reviewer confirmed the same regression class as the EN pair above with
            # adversarial testing: "Zhdat' bol'she nechego krome monitora, poetomu ya zakonchu
            # khod seychas." ("Nothing more to wait for except the monitor, so I'll end my turn
            # now.") - a contrastive "krome" ("except") clause naming exactly what IS still
            # being waited for, which the unbounded exclusion could not tell apart from a
            # genuine denial. Fixed the same way as the EN pair: the exclusion is now a single
            # self-contained clause that fails - undoing the exclusion, so the pair still
            # blocks - if "krome" appears within a few words after "nechego". Deliberately not
            # requiring an immediate clause terminator the way the "zhd...uvedomlenie" pair's
            # sibling below does: this pair's own false positive has a safe
            # comma-continuation ("...nechego, zadacha zakryta.") that must still be excluded,
            # so a contrastive-word denylist is used instead of a
            # terminator allowlist. The `\b` immediately after the greedy stem class forces the
            # stem to match a whole word before the lookahead is checked - without it, the
            # engine can backtrack the greedy class to a shorter, mid-word split that dodges the
            # lookahead entirely (verified: the stem class followed directly by the lookahead,
            # with no `\b` between them, still matched "zhdat' bol'she nechego" by backtracking
            # to "zhdat" + the trailing "'"). Known residual gap, documented rather than chased
            # further: other RU negation/contrastive phrasings are not covered.
            #
            # Round 7 fix v2's `(?:\s+\S+){0,3}\s*krome` also only reached "krome" across
            # whitespace - independent reviewer confirmed the same
            # punctuation-shaped bypass as the EN pair above: correct Russian requires a comma
            # before "krome" ("Zhdat' bol'she nechego, krome monitora. Zakanchivayu khod." -
            # "Nothing more to wait for, except the monitor. Ending my turn."), and that comma
            # broke the whitespace-only reach. The reviewer also noted the pre-fix regression
            # test for this pair was spelled ungrammatically (no comma before "krome") and so
            # never exercised this gap; the test is now the grammatically-correct form. Fixed
            # the same way as the EN pair: filler/separator classes are comma-tolerant
            # (`[\s,]` instead of `\s`).
            '(?i)(?!\u0436\u0434[\u0430-\u044f\u0451]*\b(?:\s+\u0431\u043e\u043b\u044c\u0448\u0435)?\s+\u043d\u0435\u0447\u0435\u0433\u043e\b(?!(?:[\s,;:.()\u2013\u2014\u2026-]+\S+){0,3}[\s,;:.()\u2013\u2014\u2026-]*\u043a\u0440\u043e\u043c\u0435\b))\u0436\u0434[\u0430-\u044f\u0451]*\b[\s\S]{0,120}\u043c\u043e\u043d\u0438\u0442\u043e\u0440',
            '(?i)\u043c\u043e\u043d\u0438\u0442\u043e\u0440[\s\S]{0,120}(?!\u0436\u0434[\u0430-\u044f\u0451]*\b(?:\s+\u0431\u043e\u043b\u044c\u0448\u0435)?\s+\u043d\u0435\u0447\u0435\u0433\u043e\b(?!(?:[\s,;:.()\u2013\u2014\u2026-]+\S+){0,3}[\s,;:.()\u2013\u2014\u2026-]*\u043a\u0440\u043e\u043c\u0435\b))\u0436\u0434[\u0430-\u044f\u0451]*\b',
            # Round 4: RU mirror of the EN anchor immediately above. The bare "zhd(stem)...
            # uvedomlen(stem)" pair matched any conjugation of "zhdat'" ("to wait") near
            # "uvedomlenie" ("notification"), including third-person forms ("zhdyot" - "s/he/it
            # waits") that describe something other than the agent's own turn. Anchored on the
            # first-person pronoun "ya", same shape as the "prodolzh...kak tol'ko" anchor further
            # down - "zhdu" itself already conjugates first-person, but the bracket class
            # `[\u0430-\u044f\u0451]*` after the stem matched other persons' conjugations too, so
            # the explicit "ya" anchor is still the bound, not redundant with the stem.
            '(?i)\b\u044f\b[\s\S]{0,20}\u0436\u0434[\u0430-\u044f\u0451]*[\s\S]{0,120}\u0443\u0432\u0435\u0434\u043e\u043c\u043b\u0435\u043d',
            '(?i)\u0443\u0432\u0435\u0434\u043e\u043c\u043b\u0435\u043d[\s\S]{0,120}\b\u044f\b[\s\S]{0,20}\u0436\u0434[\u0430-\u044f\u0451]*',
            # Widened - the "continuing to monitor" phrasing that walked past every
            # pattern above (no "wait"/"zhdu" stem in it at all): the second escape run below
            # spells the stem "prodolzh" (the "continu[e/ing]" stem, as in "prodolzhayu" /
            # "prodolzhat'"), same bracket class and same "monitor" spelling as above.
            #
            # Round 7: this EN pair had no negative control either. False
            # positive: "Refactored the code so the queue
            # continues without a monitor thread. All tests pass, nothing left." - "the queue
            # continues" is a third-person statement of fact, and "without a monitor" negates
            # the monitor's presence rather than reporting the agent watching it. A turn-ending
            # report such as "Nothing new right now - I'll continue monitoring the queue." still
            # blocks: "monitoring" there is not preceded by "without (a) ".
            #
            # Round 7 fix v1's `(?<!without\s+a\s+)(?<!without\s+)` was an unbounded prefix-only
            # exclusion - independent reviewer flagged the same clause-binding gap
            # confirmed on the sibling EN/RU wait...monitor pairs above as a risk here too (the
            # reviewer's own repros targeted those two; this pair and its RU mirror below get
            # the identical fix proactively, since the mechanism is the same and erring
            # conservative beats waiting for a repro on each pair). Now a contrastive word
            # ("except"/"but"/"other than") within a few words after "monitor(ing)" undoes the
            # exclusion, so e.g. "continues without a monitor except when tests fail, so I'll
            # keep watching" still blocks. This targets the exact negation shape from the
            # false positive rather than requiring a first-person subject (as the
            # sibling "i'll continu(e)...once" pair below does) - a subject requirement here
            # would not have broken the blocking example (it already has "I'll"), but is left off
            # to keep this fix narrowly scoped to the reported defect. Known residual gap: a
            # genuinely third-person "X continues to monitor Y" report with no negation nearby
            # still blocks.
            #
            # Round 7 fix v2: same comma-tolerance fix as the wait...monitor pair above - a
            # comma between "monitor(ing)" and the contrastive word ("without a monitor, except
            # when tests fail, ...") would otherwise break the whitespace-only reach. Applied
            # proactively (no repro was demonstrated on this specific pair) for the same reason
            # the v1 fix was applied proactively above.
            #
            # Round 7 fix v3: same wider punctuation class and `\S+` filler token as the
            # wait...monitor pair's own round-4 fix above (this pair used `\w+` too, same latent
            # gap, fixed proactively rather than waiting for a repro on this specific pair).
            '(?i)\bcontinu(?:e|es|ing)\b[\s\S]{0,60}(?!(?<=without\s+(?:a\s+)?)monitor(?:ing)?\b(?!(?:[\s,;:.()\u2013\u2014\u2026-]+\S+){0,3}[\s,;:.()\u2013\u2014\u2026-]*(?:except|but|other\s+than)\b))\bmonitor(?:ing)?\b',
            '(?i)(?!(?<=without\s+(?:a\s+)?)monitor(?:ing)?\b(?!(?:[\s,;:.()\u2013\u2014\u2026-]+\S+){0,3}[\s,;:.()\u2013\u2014\u2026-]*(?:except|but|other\s+than)\b))\bmonitor(?:ing)?\b[\s\S]{0,60}\bcontinu(?:e|es|ing)\b',
            # Round 7: RU mirror of the pair immediately above, same negation gap
            # and same clause-binding fix. No RU false positive was recorded for this specific
            # pair, but the existing regression case (`scripts/tests/stop-guard.tests.ps1`,
            # "Nichego novogo - prodolzhayu monitoring ocheredi") has no explicit "ya" pronoun
            # (only the conjugated verb "prodolzhayu"), same reasoning as the zhd...monitor pair
            # above - so this uses the same negation-exclusion shape ("bez monitora", "without a
            # monitor") for consistency rather than a pronoun anchor. "krome" ("except") within
            # a few words after the monitor stem undoes the exclusion, mirroring the RU
            # zhd...monitor pair's own fix above, including the same round-7-v2 comma tolerance.
            '(?i)\u043f\u0440\u043e\u0434\u043e\u043b\u0436[\u0430-\u044f\u0451]*[\s\S]{0,60}(?!(?<=\u0431\u0435\u0437\s)\u043c\u043e\u043d\u0438\u0442\u043e\u0440\S*\b(?!(?:[\s,;:.()\u2013\u2014\u2026-]+\S+){0,3}[\s,;:.()\u2013\u2014\u2026-]*\u043a\u0440\u043e\u043c\u0435\b))\u043c\u043e\u043d\u0438\u0442\u043e\u0440',
            '(?i)(?!(?<=\u0431\u0435\u0437\s)\u043c\u043e\u043d\u0438\u0442\u043e\u0440\S*\b(?!(?:[\s,;:.()\u2013\u2014\u2026-]+\S+){0,3}[\s,;:.()\u2013\u2014\u2026-]*\u043a\u0440\u043e\u043c\u0435\b))\u043c\u043e\u043d\u0438\u0442\u043e\u0440[\s\S]{0,60}\u043f\u0440\u043e\u0434\u043e\u043b\u0436[\u0430-\u044f\u0451]*',
            # Widened again in review round 2 (the first version covered only one of three
            # turn-ending clauses - see the regression comment above the notification-case array
            # in scripts/tests/stop-guard.tests.ps1). The other two carry NEITHER "wait"/"zhdu"
            # NOR "monitor"/"continu(e/ing)+monitor" at all: "I'm holding the merge request until
            # my own coverage run reports back" and "I'll continue once its report arrives". The
            # first pair below catches "hold(ing/s)...until" (a deferral with no named end
            # condition polled in-turn); the second catches "continu(e/es/ing)...once" (resuming
            # is conditioned on an event the agent is not polling for). Same two-directions-
            # checked, bounded-window shape as every pair above. `hold(?:s|ing)?` (not just
            # `hold(?:ing)?`) so "holds" is covered too - the round-2 review flagged the
            # narrower form as an unexplained asymmetry with `continu(?:e|es|ing)`.
            #
            # Round 4: this pair shipped
            # without the first-person anchor round 3 already applied to its two siblings below
            # (`i'll continu(e)...once`, `ya zaderzh...poka`), and it leaked the same way: "PR
            # #N is on hold until #M lands; nothing outstanding on my side" and "GitHub holds
            # the squash until required checks pass. Verified, done." both report FINISHED work
            # about something else (a PR, a merge queue) holding, not the agent deferring its own
            # turn. The target shape ("I'm holding the merge request until my own coverage run
            # reports back") is itself first-person present-continuous ("I'm holding"),
            # so anchoring the subject the same way the "i'll/i-will continu(e)" pair below does
            # keeps the target case blocked while dropping the false positive. `''m|\s+am` and
            # `''ll\s+be|\s+will\s+be` cover "I'm holding"/"I am holding" (the target form) and
            # "I'll be holding"/"I will be holding"; a bare "I'll hold"/"I will hold" without
            # "be" reads as a one-time future action, not an ongoing deferral, so it is
            # deliberately not covered - narrower than the pre-fix pair, same trade-off this
            # hook's own premise already accepts elsewhere in this array (see the round-3 comment
            # above the continu...once pair for the identical reasoning).
            '(?i)\bi(?:''m|\s+am|''ll\s+be|\s+will\s+be)\s+hold(?:ing)?\b[\s\S]{0,120}\buntil\b',
            '(?i)\buntil\b[\s\S]{0,120}\bi(?:''m|\s+am|''ll\s+be|\s+will\s+be)\s+hold(?:ing)?\b',
            # Round 3: the bare
            # `continu(?:e|es|ing)...once` pair below blocked completed-work reports with no
            # first-person subject at all, e.g. "the tests continue to pass once the cache is
            # warm. Merged, nothing outstanding." - a third-person statement of fact, not the
            # agent deferring its own turn. The turn-ending clause ("I'll continue once its
            # report arrives") is itself first-person future ("I'll"/"I will"), so anchoring the
            # stem on that subject keeps it blocked while dropping the false positive - same fix
            # shape the other pairs in this array already use implicitly (their stems only
            # matter in first-person agent prose).
            '(?i)\bi(?:''ll|\s+will)\s+continu(?:e|es|ing)?\b[\s\S]{0,80}\bonce\b',
            '(?i)\bonce\b[\s\S]{0,80}\bi(?:''ll|\s+will)\s+continu(?:e|es|ing)?\b',
            # Round 3: same fix, Russian. The bare "zaderzh(stem)...poka" pair blocked
            # third-person/reflexive sentences like "Merzh zaderzhitsya, poka CI ne otchitayetsya"
            # ("the merge will be delayed until CI reports") - a statement about the merge, not
            # the agent. Anchoring on the first-person pronoun "ya" (as in "ya zaderzhu"/"ya
            # zaderzhus'") mirrors the English i'll/i-will anchor above.
            '(?i)\b\u044f\b[\s\S]{0,20}\u0437\u0430\u0434\u0435\u0440\u0436[\u0430-\u044f\u0451]*[\s\S]{0,120}\u043f\u043e\u043a\u0430',
            '(?i)\u043f\u043e\u043a\u0430[\s\S]{0,120}\b\u044f\b[\s\S]{0,20}\u0437\u0430\u0434\u0435\u0440\u0436[\u0430-\u044f\u0451]*',
            # Round 4 ("the whole of it" list): the
            # bare "prodolzh(stem)...kak tol'ko" pair below is this array's other sibling of the
            # "zaderzh...poka" pair immediately above - added the same round (round 2), fixed the
            # same round (round 3) for the reflexive/third-person case, but this stem was left
            # unanchored. It leaked the same way: "Sborka prodolzhitsya, kak tol'ko osvoboditsya
            # runner" ("the build will continue once a runner frees up") and "Ochered' prodolzhit
            # razbor, kak tol'ko PM podnimet status:next" ("the queue will continue processing
            # once PM raises status:next") both report FINISHED work about something else (a
            # build, a queue) continuing, not the agent deferring its own turn. The English
            # clause ("I'll continue once its report arrives") is covered by the
            # `i'll/i-will continu(e)...once` pair above; anchoring this pair on the first-person
            # pronoun "ya", the same shape as "zaderzh...poka" immediately above, keeps
            # first-person deferrals blocked and closes the same class of false positive.
            '(?i)\b\u044f\b[\s\S]{0,20}\u043f\u0440\u043e\u0434\u043e\u043b\u0436[\u0430-\u044f\u0451]*[\s\S]{0,80}\u043a\u0430\u043a\s+\u0442\u043e\u043b\u044c\u043a\u043e',
            '(?i)\u043a\u0430\u043a\s+\u0442\u043e\u043b\u044c\u043a\u043e[\s\S]{0,80}\b\u044f\b[\s\S]{0,20}\u043f\u0440\u043e\u0434\u043e\u043b\u0436[\u0430-\u044f\u0451]*'
        )
        $isWaitingOnMonitor = $false
        foreach ($pattern in $waitMonitorPatterns) {
            if ([regex]::IsMatch($lastMessage, $pattern)) { $isWaitingOnMonitor = $true; break }
        }
        if ($isWaitingOnMonitor) {
            Exit-Block ("Turn not ending: this message reads as waiting on a monitor/background " +
                "task notification (the exact defect that cost three sessions in a " +
                "row in one day). Do not end the turn to wait. The working " +
                "technique: run the long command in the background and POLL it " +
                "in short intervals inside THIS SAME turn until it completes, then continue - " +
                "never hand the turn to a Monitor/notification and stop here. If what you are " +
                "waiting for is CI, a PR or another agent (not your own command), do not wait at " +
                "all: report one snapshot, say when you will check next, end the turn - " +
                "Sortie reads CI and re-dispatches once it completes, a later look is a ScheduleWakeup/cron.")
        }
    }

    Exit-Allow
}
catch {
    # Fail open: an error in THIS script's own logic must never read as "the agent may not end
    # its turn" - see header.
    exit 0
}
