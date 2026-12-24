#Requires -Version 7
# PreToolUse hook: mechanizes "never write directly into the main git checkout" (gate-canon.md
# Rule 1 item 5: agent prohibitions currently held only as SKILL.md prose become Claude Code
# hooks instead).
#
# Incident this closes (owner's own root-cause comment): a reviewer's mutation-testing
# proof mutated the LIVE .githooks/pre-push in the shared main checkout instead of their own
# worktree copy, and the mutated hook gated every session's `git push` on the machine for
# several minutes. The reviewer was, by every visible sign, working inside their worktree -
# the actual mechanism was `[System.IO.File]::ReadAllText('relative/path')`: .NET resolves a
# relative path against [Environment]::CurrentDirectory, which PowerShell's `Set-Location`/`cd`
# does NOT update. Two independent entry points produce the same outcome, so this hook guards
# both:
#
#   (a) Claude's own Edit/Write tools, called with an absolute `file_path` that lands inside
#       the main checkout instead of a worktree - the direct case.
#   (b) A Bash- or PowerShell-invoked one-liner using `[System.IO.File]::<Method>('literal/rel')`
#       with a bare relative-looking string literal - the exact mechanism of that incident,
#       independent of whatever the session's nominal working directory is. Both tool names are
#       checked (a `Bash`-only matcher left the PowerShell
#       tool - this project's primary shell, per AGENTS.md - completely unguarded for the exact
#       mechanism the owner named).
#   (c) A Bash- or PowerShell-invoked git write verb (checkout/switch/reset/restore/stash pop
#       or apply/merge/rebase/cherry-pick/pull/clean/apply/am), filesystem write cmdlet
#       (Set-Content/Add-Content/Out-File/New-Item -ItemType File), or output redirection
#       (`>`/`>>`/`*>`/`&>`, optionally with a trailing bash noclobber-override `|`, excluding
#       genuine fd-duplication like `2>&1`/`1>&2` and an explicit `$null`/null-device target) run
#       with the session's own `cwd` already inside the main checkout, redirection included.
#       Added later than (a)/(b): the original incident was
#       specifically the .NET-CurrentDirectory bug shape (b) exists for, so (a)/(b) were a
#       complete fix for THAT incident, but said nothing about a session whose own working
#       directory genuinely IS the main checkout running an ordinary git, write, or redirect
#       command there.
#
#       The redirect half of shape (c) went through three independent-review rounds before
#       landing on its current design - see shape (c)'s own comment at its call site for the
#       full history (a character-class regex kept closing one hole and opening the next: a
#       quoted `>` misread as an operator, then a quoted redirect TARGET vanishing into a
#       "no target -> allow" branch, then a real second redirect silently swallowed right after
#       an `fd>&N` duplication, a PowerShell subexpression or bash noclobber-override target
#       reading as "no target" through the SAME branch a different way, and the quote-masker
#       itself never modeling escaping). The design that finally closed the whole class is a
#       real single-pass tokenizer (`ConvertTo-ShellTokens`) tracking quote/escape STATE instead
#       of pattern-matching flat text, feeding a decision loop that is fail-CLOSED (not
#       fail-open) for a redirect operator with no exempting fd-dup suffix and no recognizable
#       target token right after it - endorsed by the round-3 reviewer as the right point to stop
#       widening the fail-open branch that kept reopening. Named, accepted residual after all
#       three rounds (this hook's mechanism genuinely cannot close either one in principle, not
#       narrowed further, see the redirect design note for the full list): this hook only ever
#       sees the outer command line text, so a write performed by ANY program the line invokes -
#       whether by spawning a child process (`pwsh -File some-script.ps1`, a child git hook, ...)
#       or by writing internally itself (`tee`, `cp`, `sh -c '... > f'`, ...) - is invisible to
#       it, same root cause either way - and an unquoted numeric-comparison idiom using a
#       literal `>` (e.g. inside a bare `(( a > b ))` arithmetic context), which this project's
#       own actual command surface does not use unquoted. Whether prevention needed to
#       go further, given detection already caught the ORIGINAL recorded case
#       (`main-checkout-drift-check.ps1`, correctly, same day): (Historical: tag anwisa-2.x-final.)
#       prevention was worth closing for this shape, so it is closed here (through three review
#       rounds) rather than left to detection alone; the true residuals above still rely on the
#       detector, unchanged.
#
# Deliberately NOT covered (scope discipline, gate-canon.md Rule 2 - this issue mechanizes one
# named prohibition, not every conceivable one): variable-driven .NET File calls
# (`[System.IO.File]::WriteAllText($path, ...)`) are never flagged - grep across this repo's
# ~20 existing call sites (worklog.ps1, the
# test harness, ...) at the time this was written showed every one of them already uses a
# variable or Join-Path, never a bare relative literal - so this hook adds zero friction to
# the code already here, while still catching the exact shape that caused the incident. Closing the
# variable-flows-from-a-relative-literal case too would need real data-flow analysis, not a
# regex, and is out of scope here.
#
# AC-4 false positive closed in review round 1: the shape-(b) regex used to scan the RAW
# command text, so a command that merely QUOTES the pattern as data - `git commit -m "...
# [System.IO.File]::ReadAllText('relative/path') ..."`, `gh pr create --body "..."` - was
# denied even though nothing in it executes .NET code. That is not hypothetical: this hook's own PR
# and issue bodies both quote the pattern near-verbatim, so posting a review
# verdict ABOUT this hook via `-Body`/`-BodyFile` risked tripping the hook it was reviewing.
# Fix: before running the shape-(b) regex, mask out the argument value of every recognized
# "this is literal text, not code" flag (`-m`, `--body`/`-Body`, `-BodyFile`/`--body-file`,
# `-Message`, `-Title`, `-Comment` and their long forms) - Remove-TextArgumentNoise below. Not
# a general parser (out of scope, same reasoning as the variable-flow case above): it only
# silences the exact flag shapes this repo's own tooling (`git commit -m`, `gh pr`/`gh issue`,
# `scripts/gh-reviewer.ps1 -Body`) actually uses to carry free text next to a shell command.
#
# Round 2 (same PR, same review round-trip) found the round-1 masking incomplete: it used `.`
# (never matches `\n` in .NET) to span the quoted value, so a MULTI-line `-m "..."` argument -
# the actual common case, not the exception: 37 of this branch's last 40 commits carry a
# multi-line message - matched nothing and stayed fully unmasked. The two ways this project
# actually spells a multi-line flag value, a PowerShell here-string (`-m @'...'@`, this repo's
# own style - see how this very commit's message was likely written) and a Bash heredoc
# (`--body-file - <<'EOF' ... EOF`), are masked by their own dedicated patterns below (`[\s\S]`
# instead of `.` everywhere a value can span lines, per the reviewer's own minimal-fix
# suggestion). Round 2 also found a real false NEGATIVE the round-1 masking introduced:
# PowerShell evaluates `$(...)` and backtick escapes even INSIDE a double-quoted argument to
# another program, so `git commit -m "$([System.IO.File]::WriteAllText('.githooks/pre-push',
# 'x'))"` really executes the incident's mechanism while looking, to a naive mask, like inert text -
# masking it away would have turned a genuine violation into a silent allow. Test-HasLiveSubst
# below refuses to mask any value that contains `$(` or a backtick for exactly this reason:
# masking can only ever make the dangerous-pattern regex see LESS text, never MORE, so this
# guard can only push a borderline case toward still being flagged, never away from it.
#
# Fail-open by construction (AC-4, "no false positives" - a hook that blocks normal work gets
# disabled and becomes worse than no hook at all): any parse error, missing git, a target
# outside a git repo, or a target in a DIFFERENT repo entirely all fall through to allow. Only
# the two narrowly-defined shapes above ever produce a deny. This mirrors the project's own
# "missing tool = failure" rule in the other direction on purpose: a gate that cannot prove a
# violation must never assert one.
#
# Cross-platform by construction (requirement: this must land on
# Windows AND macOS from one shared .claude/settings.json). No path is hardcoded anywhere in
# this file - the main checkout root is discovered at run time via `git rev-parse
# --git-common-dir`, which behaves identically on both platforms, and pwsh 7 itself already
# runs on both (gate-canon.md Rule 1 item 1). What is NOT verified here: this script has
# only been executed on Windows - see the PR/issue for what remains for the macOS lane.
#
# Claude Code's PreToolUse contract (verified against the shipped CLI, not assumed): the tool
# call's JSON arrives as this process's stdin exactly once; the decision goes to stdout as
# `{ hookSpecificOutput: { hookEventName, permissionDecision, permissionDecisionReason } }`
# with exit 0. "allow" is never emitted explicitly - printing nothing and exiting 0 lets
# Claude Code's normal permission flow decide, so this hook can only ever ADD a deny, never
# widen a permission a human or another rule already narrowed.

$ErrorActionPreference = "Stop"

# `[Console]::In.ReadToEnd()` below decodes the raw stdin bytes through `[Console]::InputEncoding`,
# not through whatever encoding Claude Code actually wrote in. On a host whose console codepage
# is not UTF-8 (the same defect class documented in scripts/lib/gh-encoding.ps1's
# `Set-GhOutputEncoding` - output side there, stdin here - and already
# fixed the same way in scripts/hooks/stop-guard.ps1), the PreToolUse JSON's
# `tool_input.command` can carry Cyrillic (this repo's own commit/PR/review text is Russian,
# AGENTS.md; several call sites in this very file mask `-m`/`--body`-style flags that commonly
# carry it) and would silently decode as mojibake before any pattern here ever sees it - found
# by analogy while writing stop-guard.ps1's own stdin test, not independently
# reproduced against a non-UTF-8 codepage on this file specifically. Fail-open, same posture as
# everything else in this file: if setting the encoding itself throws, the outer catch allows the
# tool call rather than denying on a host this hook cannot correctly read on.
try { [Console]::InputEncoding = [System.Text.Encoding]::UTF8 } catch { }

# Write-Decision / Exit-Deny / Exit-Allow moved to scripts/lib/hook-decision.ps1 (a second
# PreToolUse hook needed the same three, and function-duplication-check forbids a second
# copy). Fail-open on a missing lib, same posture as the rest of this file.
try { . (Join-Path $PSScriptRoot "../lib/hook-decision.ps1") } catch { exit 0 }

# Everything from here down is one fail-open region: ANY unexpected exception (git missing,
# a native command exiting non-zero under $PSNativeCommandUseErrorActionPreference, malformed
# JSON, a null field) falls through to allow, never to deny. Only the two explicit Exit-Deny
# call sites below can ever block a tool call.
try {
    $raw = [Console]::In.ReadToEnd()
    if ([string]::IsNullOrWhiteSpace($raw)) { Exit-Allow }
    $payload = $raw | ConvertFrom-Json

    $toolName = $payload.tool_name
    $toolInput = $payload.tool_input

    # --- shared: where does THIS hook script's own repo consider its main checkout root? ----
    #
    # Deliberately derived from $PSScriptRoot, not from any path baked into settings.json or
    # this file: a worker's worktree carries its own copy of this exact script (same branch
    # content), and `git rev-parse --git-common-dir` from inside a worktree still resolves to
    # the ONE shared `.git` directory that physically lives inside the main checkout - so this
    # answer is correct whether the running session's project root is the main checkout or any
    # worktree under it.
    function Get-GitCommonDir([string]$anchorDir) {
        if ([string]::IsNullOrWhiteSpace($anchorDir) -or -not (Test-Path -LiteralPath $anchorDir)) { return $null }
        $out = $null
        try {
            $out = & git -C $anchorDir rev-parse --path-format=absolute --git-common-dir 2>$null
        }
        catch { return $null }
        if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($out)) { return $null }
        return ([string]$out).Trim()
    }

    $thisRepoCommonDir = Get-GitCommonDir $PSScriptRoot
    if (-not $thisRepoCommonDir) { Exit-Allow }   # can't self-locate in a repo -> never deny

    # True only if $targetPath resolves into THIS SAME repo's main checkout, outside any
    # worktree under .claude/worktrees/**. A target in an unrelated repo, or with no git
    # ancestry at all, returns $false (out of scope, not a violation).
    function Test-PathInsideMainCheckout([string]$targetPath) {
        if ([string]::IsNullOrWhiteSpace($targetPath)) { return $false }
        $targetDir = if (Test-Path -LiteralPath $targetPath -PathType Container) {
            $targetPath
        }
        else {
            Split-Path -Parent $targetPath
        }
        if ([string]::IsNullOrWhiteSpace($targetDir)) { return $false }

        $targetCommon = Get-GitCommonDir $targetDir
        if (-not $targetCommon) { return $false }
        if ($targetCommon -ne $thisRepoCommonDir) { return $false }

        $mainRoot = Split-Path -Parent $thisRepoCommonDir
        $worktreesRoot = Join-Path (Join-Path $mainRoot ".claude") "worktrees"

        $sep = [System.IO.Path]::DirectorySeparatorChar
        $normFile = [System.IO.Path]::GetFullPath($targetPath)
        $normMain = [System.IO.Path]::GetFullPath($mainRoot).TrimEnd($sep) + $sep
        $normWorktrees = [System.IO.Path]::GetFullPath($worktreesRoot).TrimEnd($sep) + $sep

        $insideMain = $normFile.StartsWith($normMain, [System.StringComparison]::OrdinalIgnoreCase)
        $insideWorktrees = $normFile.StartsWith($normWorktrees, [System.StringComparison]::OrdinalIgnoreCase)
        return ($insideMain -and -not $insideWorktrees)
    }

    # A SEPARATE function from Test-PathInsideMainCheckout above, not a reuse: that function's
    # $normFile is built from the raw $targetPath with no trailing
    # separator, which is correct for a FILE argument (never itself equal to $mainRoot) but
    # silently wrong for a DIRECTORY argument that *is* $mainRoot exactly - "...\the-
    # repo" (no trailing separator) never satisfies StartsWith("...\the-repo\") (WITH
    # one), so the main-checkout case itself - the exact one shape (c) below needs to detect -
    # would always read $false. Ensuring a trailing separator on both sides before comparing
    # fixes this for the directory case Test-PathInsideMainCheckout was never asked to handle.
    function Test-CwdInsideMainCheckout([string]$cwdPath) {
        if ([string]::IsNullOrWhiteSpace($cwdPath)) { return $false }
        if (-not (Test-Path -LiteralPath $cwdPath -PathType Container)) { return $false }

        $cwdCommon = Get-GitCommonDir $cwdPath
        if (-not $cwdCommon) { return $false }
        if ($cwdCommon -ne $thisRepoCommonDir) { return $false }

        $mainRoot = Split-Path -Parent $thisRepoCommonDir
        $worktreesRoot = Join-Path (Join-Path $mainRoot ".claude") "worktrees"

        $sep = [System.IO.Path]::DirectorySeparatorChar
        $normCwd = [System.IO.Path]::GetFullPath($cwdPath).TrimEnd($sep) + $sep
        $normMain = [System.IO.Path]::GetFullPath($mainRoot).TrimEnd($sep) + $sep
        $normWorktrees = [System.IO.Path]::GetFullPath($worktreesRoot).TrimEnd($sep) + $sep

        $insideMain = $normCwd.StartsWith($normMain, [System.StringComparison]::OrdinalIgnoreCase)
        $insideWorktrees = $normCwd.StartsWith($normWorktrees, [System.StringComparison]::OrdinalIgnoreCase)
        return ($insideMain -and -not $insideWorktrees)
    }

    # Shared with shape (c) below: the session's own working directory for THIS
    # tool call, as reported in the real PreToolUse payload's `cwd` field - computed once here
    # since it only ever needs the yes/no answer, not the resolved path. A missing/blank `cwd`
    # (older payload shape, or a caller that omits it) answers $false, same fail-open posture
    # as every other check in this file.
    $cwdInsideMain = $payload.cwd -and (Test-CwdInsideMainCheckout $payload.cwd)

    # --- (a) native edit tools ---------------------------------------------------------------

    if ($toolName -in @("Edit", "Write")) {
        $filePath = $toolInput.file_path
        # PR text files a launcher hands the worker under <main>/.state/runs/ are
        # run artifacts (git-ignored state), not tracked tree, so writing them is the contract.
        $runArtifact = $false
        if ($filePath) {
            $mainRootForState = Split-Path -Parent $thisRepoCommonDir
            $runsDir = [System.IO.Path]::GetFullPath((Join-Path (Join-Path $mainRootForState '.state') 'runs')).TrimEnd([System.IO.Path]::DirectorySeparatorChar) + [System.IO.Path]::DirectorySeparatorChar
            $fullFile = [System.IO.Path]::GetFullPath($filePath)
            $runArtifact = $fullFile.StartsWith($runsDir, [System.StringComparison]::OrdinalIgnoreCase) -and
                (Split-Path -Leaf $fullFile) -match '^[^\\/]+\.(pr-body\.md|pr-title\.txt)$'
        }
        if ($filePath -and -not $runArtifact -and (Test-PathInsideMainCheckout $filePath)) {
            Exit-Deny ("Write blocked: '$filePath' resolves inside the main checkout, not a " +
                "worktree. Work only inside a git worktree under .claude/worktrees/** " +
                "(the main checkout is shared - a mutation left applied to the live main " +
                "checkout gated every session's git push for several minutes on 2026-08-15).")
        }
        Exit-Allow
    }

    # Codex reports its native patch tool as `apply_patch` and passes patch text rather than a
    # single file_path. Its cwd is authoritative for this guard: every patch launched from the
    # shared main checkout is forbidden, while the same tool in an isolated worktree remains
    # allowed. This is deliberately one boundary adaptation, not a copied decision rule.
    if ($toolName -eq 'apply_patch') {
        if ($cwdInsideMain) {
            Exit-Deny ("Write blocked: Codex apply_patch runs from the main checkout, not a worktree. " +
                "Work only inside a git worktree (same main-checkout boundary as Edit/Write).")
        }
        Exit-Allow
    }

    # --- (b) Bash/PowerShell: a relative-literal path passed to [System.IO.File]::<Method>(...) -

    # Strips the argument VALUE of known "free text, not code" flags before the
    # dangerous-pattern regex ever sees the command - see the AC-4 false-positive note in this
    # file's header. Only the flag's own value is removed (replaced with a single space), so
    # the rest of the command still gets scanned normally. Three value shapes, one per regex,
    # covering how this repo's own tooling actually spells a text argument:
    #   1. A same-line or multi-line quoted string right after the flag (`-m "..."`, incl. an
    #      embedded literal newline inside the quotes - `[\s\S]` spans lines, `.` does not).
    #   2. A PowerShell here-string (`-m @'...'@` / `-m @"..."@`) - this repo's own style for a
    #      multi-line message passed through a `.ps1` call.
    #   3. A Bash heredoc feeding a `-file`-style flag's stdin placeholder
    #      (`--body-file - <<'EOF' ... EOF`).
    # All three require the flag to sit at a word boundary ((?:^|\s) before the dash) so a
    # `-m`-shaped substring inside an unrelated token (a filename like `notes-m.txt`) can never
    # anchor a mask - round-3 review found patterns 2/3 missing this left boundary, which could
    # have hidden a REAL heredoc-fed invocation behind an unrelated `-m` earlier on the line.
    #
    # Every pattern refuses to mask a value that is genuinely still LIVE despite living inside a
    # "text" flag - round-2's finding. But "live" is quote- and shell-specific, not just
    # "contains a certain character" - round-3 finding: a bare backtick is not evidence of
    # anything by itself. `$(...)` command substitution is evaluated inside a DOUBLE-quoted
    # value in both Bash and PowerShell, and inside an UNQUOTED heredoc body - never inside a
    # single-quoted value/here-string/heredoc (neither shell expands anything there), so that
    # part of the check is quote-scoped but tool-independent. A bare backtick is only a genuine
    # command-substitution risk in BASH double-quoted text specifically (PowerShell's backtick
    # is an escape character, not substitution - it cannot invoke `[System.IO.File]::...`); a
    # markdown code span quoting this exact mechanism - which is exactly what this hook's own
    # PR and issue bodies and this file's own commit history do - is not evidence of
    # anything when the tool is PowerShell or the value is single-quoted, and masking it away is
    # correct, not a loophole.
    function Remove-TextArgumentNoise([string]$cmd, [string]$toolName) {
        $evaluator = [System.Text.RegularExpressions.MatchEvaluator]{
            param($m)
            $val = $m.Groups['val'].Value
            $quoteChar = $null
            foreach ($groupName in @('q', 'hq', 'dq')) {
                if ($m.Groups[$groupName].Success -and $m.Groups[$groupName].Value) {
                    $quoteChar = $m.Groups[$groupName].Value
                    break
                }
            }
            $isSingleQuoted = ($quoteChar -eq "'")
            $hasParenSubst = -not $isSingleQuoted -and $val.Contains('$(')
            $hasBacktickRisk = -not $isSingleQuoted -and ($toolName -eq 'Bash') -and $val.Contains('`')
            if ($hasParenSubst -or $hasBacktickRisk) { return $m.Value }
            return ' '
        }.GetNewClosure()

        # Built via a FLAGS placeholder + string .Replace(), not PowerShell double-quote
        # interpolation: the patterns below are otherwise plain single-quoted strings (same
        # style as the rest of this file - '' for a literal single quote, no backslash-escaping
        # surprises), which a double-quoted string embedding a literal `"` character class
        # (`['"]`) cannot be without its own escaping hazard.
        $flagNames = '(?:m|message|body|body-?file|title|comment)'
        $leftBoundary = '(?i)(?:^|[\s])'

        # 1. `-m "..."` / `--body '...'` - value may span multiple lines.
        $quotedPattern = ('{0}-{{1,2}}FLAGS\b\s*[:=]?\s*(?<q>[''"])(?<val>(?:(?!\k<q>)[\s\S])*)\k<q>' -f $leftBoundary).Replace('FLAGS', $flagNames)
        $cmd = [regex]::Replace($cmd, $quotedPattern, $evaluator)

        # 2. `-m @'...'@` / `-m @"..."@` - PowerShell here-string.
        $hereStringPattern = ('{0}-{{1,2}}FLAGS\s+@(?<hq>[''"])(?<val>[\s\S]*?)\k<hq>@' -f $leftBoundary).Replace('FLAGS', $flagNames)
        $cmd = [regex]::Replace($cmd, $hereStringPattern, $evaluator)

        # 3. `--body-file - <<'EOF' ... EOF` - Bash heredoc, anchored to one of the known
        #    flags earlier on the same line so an unrelated heredoc elsewhere in the command
        #    (not carrying a review/commit body) is left fully visible. `dq` is the heredoc
        #    delimiter's own quoting (`<<'EOF'` vs `<<EOF`/`<<"EOF"`) - only a single-quoted
        #    delimiter suppresses expansion inside the body, matching real Bash semantics.
        #    Both the flag and the `<<` must sit outside quotes: otherwise a quoted
        #    `"... --body <<'EOF'"` would mask the real command lines that follow it.
        $heredocPattern = ('{0}-{{1,2}}FLAGS\b[^\n]*?(?<op><<)-?\s*(?<dq>[''"]?)(?<delim>\w+)\k<dq>\s*\r?\n(?<val>[\s\S]*?)\r?\n\s*\k<delim>\b' -f $leftBoundary).Replace('FLAGS', $flagNames)
        $acceptedHeredocs = [System.Collections.Generic.List[object]]::new()
        $heredocEvaluator = [System.Text.RegularExpressions.MatchEvaluator]{
            param($m)
            $flagIdx = $m.Index + $m.Value.IndexOf('-')
            if (-not (Test-OutsideQuotes $cmd $flagIdx $toolName $acceptedHeredocs) -or
                -not (Test-OutsideQuotes $cmd $m.Groups['op'].Index $toolName $acceptedHeredocs)) { return $m.Value }
            $acceptedHeredocs.Add(@($m.Index, ($m.Index + $m.Length)))
            return $evaluator.Invoke($m)
        }.GetNewClosure()
        $cmd = [regex]::Replace($cmd, $heredocPattern, $heredocEvaluator)

        return $cmd
    }

    if ($toolName -in @("Bash", "PowerShell")) {
        $command = $toolInput.command
        if ([string]::IsNullOrWhiteSpace($command)) { Exit-Allow }

        $scanTarget = Remove-TextArgumentNoise $command $toolName

        $pattern = '\[\s*(?:System\.)?IO\.File\s*\]::\s*(?<method>\w+)\s*\(\s*(?<q>[''"])(?<arg>(?:(?!\k<q>).)+)\k<q>'
        $regexMatches = [regex]::Matches($scanTarget, $pattern)
        foreach ($m in $regexMatches) {
            $argVal = $m.Groups['arg'].Value
            $looksAbsolute = ($argVal -match '^[A-Za-z]:[\\/]') -or ($argVal -match '^\\\\') -or ($argVal -match '^/')
            # Round-1 review, non-blocking note: a double-quoted arg starting with `$` is
            # PowerShell string interpolation (`"$RequestFile.done"`), i.e. already
            # variable-driven, not a bare literal - the exact shape this hook's header already
            # says is out of scope (variable-flow analysis). Single quotes never interpolate in
            # PowerShell, so a leading `$` there stays a literal character, not a variable - the
            # quote-type check (`$q`) matters, this is not a blanket "starts with $" skip.
            $q = $m.Groups['q'].Value
            $isInterpolatedVariable = ($q -eq '"') -and $argVal.StartsWith('$')
            if (-not $looksAbsolute -and -not $isInterpolatedVariable) {
                $method = $m.Groups['method'].Value
                Exit-Deny ("$toolName command uses a relative-path literal in " +
                    "[System.IO.File]::$method('$argVal', ...). PowerShell's Set-Location " +
                    "does not update .NET's CurrentDirectory, so this resolves against the " +
                    "process's real working directory, not where 'cd' left you - the exact " +
                    "mechanism that mutated the live main-checkout .githooks/pre-push on " +
                    "2026-08-15. Use an absolute path (Resolve-Path, or a " +
                    "`$PSScriptRoot`-derived join) instead.")
            }
        }

        # --- (c) Bash/PowerShell: a git or filesystem write op, or an output redirection, run
        # with the SESSION'S OWN cwd already inside the main checkout, redirection included.
        # Shape (b) above only ever caught one narrow
        # literal call shape ([System.IO.File]::Method('relative/path')) - it says nothing about
        # `git checkout`/`git stash pop`/`git apply`/... or plain `Set-Content`/`Out-File`/
        # `New-Item -ItemType File`, or a shell output redirect. Unlike shape (b)'s
        # .NET-CurrentDirectory bug, these commands genuinely DO resolve against the process's
        # real working directory (`Set-Location`'s own target) - which is exactly the danger
        # when that directory is the main checkout: `git checkout`/`stash pop`/`reset`/... there
        # moves the SHARED HEAD (worker.md step 2's own prohibition, previously only prose), and
        # a plain write cmdlet or redirect there lands a file straight in the shared tree. This
        # is the mechanism a by-hand check found (two BOM-only empty files and a stale
        # tracked test file, undetected by shape (a) or (b)) and that was found again in the
        # redirect shape specifically: a `cmd > path` redirect whose `path` was assembled with
        # the wrong platform's separators, landing a zero-length file straight in the main
        # checkout, only found after the fact by main-checkout-drift-check.ps1. (Historical: tag anwisa-2.x-final.)
        #
        # $payload.cwd is part of the real PreToolUse contract (this file's own test fixture,
        # New-ToolUseJson, has always sent it) but was never read before shape (c) was added. When
        # it resolves inside the main checkout, no relative-vs-absolute distinction is needed
        # the way shape (b) needs one: nothing should move the main checkout's HEAD or write its
        # tree AT ALL, regardless of how the path or ref is spelled.
        #
        # Deliberately exempted from the git-write-verb and write-cmdlet checks specifically:
        # any command containing a `-C` flag anywhere. `git -C <worktree>` is this project's own
        # sanctioned way to operate on a worktree from a session whose cwd is the main checkout
        # (this file's own test suite creates its fixture worktree exactly that way) - a blanket
        # exemption is far safer than trying to parse whether a given `-C` target is or is not
        # the main checkout itself (same "fail open on anything not provably in scope" posture
        # as shape (b)'s own relative/absolute check).
        #
        # `-C` is deliberately NOT extended to the redirect check below (round-1
        # finding B2): `-C` only changes where the named PROGRAM (git, or - the flag match has
        # no idea which program it is attached to - coincidentally any other program) operates,
        # never where the SHELL's own `>`/`>>` sends its output: `git -C <worktree> status >
        # .probe.txt` still writes `.probe.txt` relative to THIS session's own cwd, the main
        # checkout - exactly the redirect shape above, just with an extra `-C` token in front.
        #
        # Deliberately NOT covered by this shape either (named, not silently missed - the
        # compensating measure was scripts/main-checkout-drift-check.ps1): a command that
        # merely invokes ANOTHER script or process
        # (`pwsh -File some-script.ps1`, a child git hook, ...) which then performs the write
        # itself - this hook only ever sees the outer command LINE text, never traces what a
        # spawned child process goes on to do.
        #
        # --- Redirect check design ------------------------------------------------
        #
        # History (rounds 1-3, kept short - the design that replaced them is below, this is why
        # it looks different from a plain regex): round 1 matched `>` on raw text (false-denied a
        # quoted `>`, e.g. `gh pr list --search 'created:>...'` - B1); round 2 fixed that by
        # masking quoted spans to a single space, which then let a QUOTED redirect target vanish
        # into "no target -> allow" (`echo x > "out.txt"` - B4); round 3's independent review
        # named the actual pattern: each regex patch closed one hole and opened the next one over
        # (B1 -> B4; the fd-duplication regex's own target group not excluding `>` let a REAL
        # second redirect get silently swallowed right after a `2>&1` - B5; the target character
        # class excluding `(`/`)`/`|` meant a PowerShell subexpression target
        # (`> (Join-Path . f.txt)`) or a bash noclobber override (`>|`) had "no target" the regex
        # could see, which fell into the same fail-open branch B4 already exploited by a
        # different door - B6/B7; and the quote MASKER itself never modeled escaping, so an
        # escaped quote could mis-toggle its notion of "am I inside a string" - B8) - because a
        # character-class regex is fundamentally the wrong tool for a question that is actually
        # "is this character inside a shell string, honoring quotes AND escapes, or not" - that
        # question needs a tokenizer with real quote/escape STATE, not a pattern matched against
        # flat text. ConvertTo-ShellTokens below is that tokenizer: a single left-to-right pass
        # that tracks single-quote state, double-quote state, and (tool-specific) escape-char
        # state, and emits `word`/`op` tokens - the same shape of answer
        # `[System.Management.Automation.Language.Parser]::ParseInput` would give for the
        # PowerShell tool specifically (not used here, to keep one code path for both tools; a
        # future narrowing to the real parser on the PowerShell side is possible but not done -
        # named, not silently missed).
        #
        # Escape char is tool-specific: `\` for Bash, the backtick for PowerShell - both are only
        # "live" outside a single-quoted span (neither shell lets ANYTHING escape inside single
        # quotes; PowerShell's backtick and Bash's backslash both still escape inside a
        # double-quoted span). An escaped quote character therefore never toggles quote state
        # (closes B8: `echo \"a\" > out.txt`'s `\"` stays a literal character, the state machine
        # never enters "inside a double-quoted span" for it, so the real `>` right after is still
        # read as a genuine operator, not masked away by a naive "any quote char toggles state"
        # rule).
        #
        # Operator recognition happens only OUTSIDE quotes (inside quotes, every character - `>`
        # included - is appended to the current word verbatim, dequoted). An operator run starts
        # at `>`, `&`, or `*`, and is built greedily, left to right, consuming exactly the
        # characters real shell grammar would: `>` optionally doubled (`>>`), `&`/`*` only treated
        # as an operator start when immediately followed by `>` (otherwise `&` becomes its own
        # separate `op` token - a statement separator, not a redirect - and a bare `*` falls
        # through to being an ordinary WORD character, i.e. a glob, exactly the case this needs to
        # NOT treat as an operator), then an optional trailing `|` (bash noclobber override, `>|`/
        # `>>|` - closes B6), then an optional trailing `&<digits>` with NO intervening whitespace
        # (fd duplication, `>&1`), folded into the SAME operator token rather than left to be
        # re-matched separately, ONLY when the digit run ends at a token boundary - whitespace,
        # another operator-starting character, or end of command (`>&1real.txt` is
        # NOT fd-dup grammar - a digit run followed by more non-whitespace text - so it is left
        # unfolded and re-tokenized as its own `&` op plus a `word`, which the decision loop below
        # then reads as fail-closed rather than as an exempt fd-dup with no target to inspect).
        # This is what closes B5: because the dup suffix is consumed character-by-character as
        # part of building ONE operator token, scanning resumes exactly at the position after that
        # operator, so a second, unrelated `>` immediately following (`2>&1 > real.txt`) starts its
        # own fresh operator token instead of being swallowed as part of a wrongly-greedy target
        # capture on the first one.
        #
        # A leading fd digit (`2` in `2>$null`) is left as its own ordinary WORD token, not folded
        # into the operator - the decision loop below never inspects it (same reasoning as before
        # round 1's B3 fix: exemption is decided by the DESTINATION, never by which fd
        # number precedes the operator, so there is nothing to gain from parsing it out - and
        # nothing lost by leaving it as an unrelated, ignored word token).
        #
        # Word tokens include `(` and `)` as ordinary characters (round-1/2's regex excluded them
        # defensively; that exclusion is exactly what produced B7's "no target" opening for a
        # PowerShell subexpression target `(Join-Path . f.txt)` - a real word starting with `(`
        # is still a real, non-null target, and should read as one).
        #
        # Decision loop: for every `op` token whose text contains `>` (i.e. an output-redirect
        # shape, not a bare `&`/`|`/`;`/`<` separator) - skip it if its own text already folded in
        # a `&<digits>` fd-duplication suffix (not a real write, no target to inspect); otherwise
        # look at the VERY NEXT token. A `word` token there is the target: skip (exempt) only for
        # a null-device destination (`$null`, `/dev/null`, `/dev/stdout`, `/dev/stderr`,
        # `nul`/`NUL`, case-insensitive) - the project's own routine discard idiom
        # (`2>$null` throughout `_harness.ps1` and nearly every gate script) - anything else is a
        # real write and is denied. Anything OTHER than a `word` immediately after the operator
        # (another operator, or nothing - end of command) is now FAIL-CLOSED, not fail-open: round
        # 3's own reviewer endorsed this as the accepted fallback, reasoning that after a real
        # tokenizer replaces the regex-masking approach this branch is genuinely rare (B4's own
        # fix already made a MISSING target rare; a properly-tokenized command missing a target
        # after a real redirect operator is closer to a syntax error or an intentionally
        # unclassifiable shape like `> &file` than to a legitimate idiom this project's own
        # command surface actually uses) - and the earlier fail-open version of this exact branch
        # is what let B6/B7 through a second, different door than B4's original hole.
        #
        # Accepted residual, kept current so this comment never overstates coverage relative to
        # AC-2 (round 2's own finding: a stale residual list reads as a completeness claim):
        #   - a doubled-quote escape used to embed a literal quote character inside a same-type
        #     quoted string (`'it''s a test > file'`) - the tokenizer's single-quote state ends at
        #     the FIRST `'`, same limitation Remove-TextArgumentNoise above already accepts for
        #     the unrelated .NET-literal check; out of scope, same "no general parser" posture.
        #   - an unquoted numeric-comparison idiom using a literal `>` outside any recognized
        #     quoting (e.g. inside a bare `(( a > b ))` arithmetic context) - read as a genuine
        #     redirect operator by this tokenizer the same as shell grammar itself would need
        #     deeper context (construct-awareness, not just quote/escape state) to rule out; this
        #     project's own actual command surface (git, gh, gate scripts) does not use that idiom
        #     unquoted.
        #   - nested command substitution/subshell content (`$(...)`) is tokenized inline, not
        #     recursively scoped - a `>` inside a SUBSTITUTION's own arguments is read the same as
        #     a top-level one; unquoted use of this shape in this project's own command surface is
        #     rare enough that this has not been observed to false-positive, but it is not proven
        #     absent either.
        #   - this hook only ever sees the outer command line text, so a write performed by ANY
        #     program the line invokes is invisible to it - whether by spawning a child process
        #     (`pwsh -File some-script.ps1`, a child git hook, ...) or by writing internally
        #     itself (`tee`, `cp`, `sh -c '... > f'`, ...); see the paragraph above (still
        #     open, compensating measure is main-checkout-drift-check.ps1). (Historical: tag anwisa-2.x-final.)
        function ConvertTo-ShellTokens([string]$cmd, [string]$toolName) {
            $escChar = if ($toolName -eq 'PowerShell') { '`' } else { '\' }
            $tokens = New-Object System.Collections.Generic.List[pscustomobject]
            $cur = ''
            $inSingle = $false
            $inDouble = $false
            $len = $cmd.Length
            $i = 0
            while ($i -lt $len) {
                $ch = $cmd[$i]
                if ($inSingle) {
                    if ($ch -eq "'") { $inSingle = $false } else { $cur += $ch }
                    $i++; continue
                }
                if ($inDouble) {
                    if ($ch -eq '"') { $inDouble = $false }
                    elseif ($ch -eq $escChar -and ($i + 1) -lt $len) { $cur += $cmd[$i + 1]; $i++ }
                    else { $cur += $ch }
                    $i++; continue
                }
                if ($ch -eq "'") { $inSingle = $true; $i++; continue }
                if ($ch -eq '"') { $inDouble = $true; $i++; continue }
                if ($ch -eq $escChar -and ($i + 1) -lt $len) { $cur += $cmd[$i + 1]; $i += 2; continue }
                if ($ch -match '\s') {
                    if ($cur -ne '') { $tokens.Add([pscustomobject]@{ Type = 'word'; Value = $cur }); $cur = '' }
                    $i++; continue
                }
                if ($ch -eq ';' -or $ch -eq '|' -or $ch -eq '<') {
                    if ($cur -ne '') { $tokens.Add([pscustomobject]@{ Type = 'word'; Value = $cur }); $cur = '' }
                    $tokens.Add([pscustomobject]@{ Type = 'op'; Value = [string]$ch })
                    $i++; continue
                }
                if ($ch -eq '>' -or $ch -eq '&' -or $ch -eq '*') {
                    if ($ch -eq '*' -and -not (($i + 1) -lt $len -and $cmd[$i + 1] -eq '>')) {
                        $cur += $ch; $i++; continue
                    }
                    if ($cur -ne '') { $tokens.Add([pscustomobject]@{ Type = 'word'; Value = $cur }); $cur = '' }
                    $op = ''
                    if ($ch -eq '&' -or $ch -eq '*') {
                        if (($i + 1) -lt $len -and $cmd[$i + 1] -eq '>') { $op = [string]$ch + '>'; $i += 2 }
                        else { $tokens.Add([pscustomobject]@{ Type = 'op'; Value = [string]$ch }); $i++; continue }
                    }
                    else {
                        $op = '>'; $i++
                        if ($i -lt $len -and $cmd[$i] -eq '>') { $op += '>'; $i++ }
                    }
                    if ($i -lt $len -and $cmd[$i] -eq '|') { $op += '|'; $i++ }
                    if ($i -lt $len -and $cmd[$i] -eq '&') {
                        $j = $i + 1
                        $digits = ''
                        while ($j -lt $len -and $cmd[$j] -match '\d') { $digits += $cmd[$j]; $j++ }
                        # Only fold the digit run into the operator when it ends at a token
                        # boundary - whitespace, another operator-starting character, or end of
                        # command. `>&1` is genuine fd-dup; `>&1real.txt` is NOT -
                        # the digits run right into more non-whitespace text, so this is `>&1`
                        # immediately followed by a glued-on bareword, not the fd-dup grammar.
                        # Leaving `&`/digits unconsumed here lets them re-tokenize as their own
                        # `op`/`word` tokens below, which the decision loop then reads as a
                        # redirect operator with no `word` target immediately after it (the next
                        # token is the `&` op, not a word) - fail-closed, same as any other
                        # operator with an unrecognized shape following it.
                        $boundaryOk = ($j -ge $len) -or ($cmd[$j] -match '\s') -or ($cmd[$j] -match '[;|<>&*]')
                        if ($digits -ne '' -and $boundaryOk) { $op += '&' + $digits; $i = $j }
                    }
                    $tokens.Add([pscustomobject]@{ Type = 'op'; Value = $op })
                    continue
                }
                $cur += $ch
                $i++
            }
            if ($cur -ne '') { $tokens.Add([pscustomobject]@{ Type = 'word'; Value = $cur }) }
            return $tokens
        }

        # A redirect target is resolved before the cwd-based deny fires. An ABSOLUTE
        # target outside this repo's main checkout (`/tmp/x`, the session scratchpad under
        # %LOCALAPPDATA%\Temp\claude, %TEMP%\x) cannot touch the shared tree, whatever the cwd is.
        # Known temp-directory variables are expanded; any other variable (`> $out`) cannot be
        # resolved and stays denied. A relative target, or one under the main checkout (worktrees
        # included), keeps the old behaviour.
        function Test-RedirectTargetOutsideRepo([string]$target) {
            $t = $target
            $expansions = @{
                'TEMP' = [System.IO.Path]::GetTempPath(); 'TMP' = [System.IO.Path]::GetTempPath()
                'TMPDIR' = [System.IO.Path]::GetTempPath()
                'LOCALAPPDATA' = [Environment]::GetFolderPath('LocalApplicationData')
            }
            $varPattern = '(?i)^(?:\$\{?env:(?<n>TEMP|TMP|TMPDIR|LOCALAPPDATA)\}?|%(?<n>TEMP|TMP|LOCALAPPDATA)%|\$\{?(?<n>TMPDIR|TEMP|TMP)\}?)(?=[\\/]|$)'
            if ($t -match $varPattern) {
                $value = [string]$expansions[$Matches['n'].ToUpperInvariant()]
                if ([string]::IsNullOrWhiteSpace($value)) { return $false }
                $t = $value.TrimEnd('\', '/') + $t.Substring($Matches[0].Length)
            }
            if ($t -match '[\$%]') { return $false }
            $isWinAbs = ($t -match '^[A-Za-z]:[\\/]') -or ($t -match '^\\\\')
            if (-not ($isWinAbs -or $t.StartsWith('/'))) { return $false }
            $sep = [System.IO.Path]::DirectorySeparatorChar
            # A drive-letter or UNC path on a non-Windows host cannot lie inside the repo.
            if ($isWinAbs -and $sep -ne '\') { return $true }
            # Git Bash / Cygwin / WSL drive forms (/d/..., /cygdrive/d/..., /mnt/d/...) name a
            # Windows drive; GetFullPath would read them as D:\d\... and miss the repo.
            if ($sep -eq '\' -and $t -match '^/(?:(?:cygdrive|mnt)/)?(?<d>[A-Za-z])(?:/|$)') {
                $t = $Matches['d'] + ':' + $t.Substring($Matches[0].Length - $(if ($Matches[0].EndsWith('/')) { 1 } else { 0 }))
                if ($t.Length -eq 2) { $t += '\' }
            }
            $mainRoot = Split-Path -Parent $thisRepoCommonDir
            $normMain = [System.IO.Path]::GetFullPath($mainRoot).TrimEnd($sep) + $sep
            $full = [System.IO.Path]::GetFullPath($t)
            return -not $full.StartsWith($normMain, [System.StringComparison]::OrdinalIgnoreCase)
        }

        # Masks the body of a heredoc with a QUOTED delimiter (`<<'EOF'`): nothing in it is
        # shell syntax, so a `>` in the text (markdown quote, comparison) is not a redirect.
        # Only removes characters, so it cannot add a deny or hide a redirect on the command line.
        function Remove-QuotedHeredocBody([string]$cmd, [string]$toolName) {
            # The `<<` must sit outside quotes: `echo "<<'EOF'"` opens no heredoc.
            $accepted = [System.Collections.Generic.List[object]]::new()
            $ev = [System.Text.RegularExpressions.MatchEvaluator]{
                param($m)
                if (-not (Test-OutsideQuotes $cmd $m.Index $toolName $accepted)) { return $m.Value }
                $accepted.Add(@($m.Index, ($m.Index + $m.Length)))
                return $m.Groups[1].Value + $m.Groups[4].Value
            }.GetNewClosure()
            return [regex]::Replace($cmd, '(<<-?\s*([\x27"])(\w+)\2[^\n]*\r?\n)[\s\S]*?(\r?\n\s*\3\b)', $ev)
        }

        function Find-UnsafeRedirect([string]$cmd, [string]$toolName) {
            $tokens = ConvertTo-ShellTokens (Remove-QuotedHeredocBody $cmd $toolName) $toolName
            for ($idx = 0; $idx -lt $tokens.Count; $idx++) {
                $t = $tokens[$idx]
                if ($t.Type -ne 'op') { continue }
                if ($t.Value -notmatch '>') { continue }
                if ($t.Value -match '&\d+$') { continue }
                $targetTok = if (($idx + 1) -lt $tokens.Count) { $tokens[$idx + 1] } else { $null }
                if ($targetTok -and $targetTok.Type -eq 'word') {
                    if ($targetTok.Value -match '(?i)^(?:\$null|/dev/null|/dev/stdout|/dev/stderr|nul|NUL)$') { continue }
                    if (Test-RedirectTargetOutsideRepo $targetTok.Value) { continue }
                    return "$($t.Value) $($targetTok.Value)"
                }
                return "$($t.Value) <no target>"
            }
            return $null
        }

        if ($cwdInsideMain) {
            $gitWritePattern = '(?i)(?:^|[\s;&|])git\s+(?:checkout|switch|reset|restore|merge|rebase|cherry-pick|pull|clean|apply|am|stash\s+(?:pop|apply))\b'
            $cmdletWritePattern = '(?i)(?:^|[\s;&|(])(Set-Content|Add-Content|Out-File|New-Item\s+(?:-ItemType|-Type)\s+File)\b'
            $hasDashC = $scanTarget -match '(?:^|\s)-C\b'

            $writeMatch = $null
            if (-not $hasDashC) {
                $writeMatch = [regex]::Match($scanTarget, $gitWritePattern)
                if (-not $writeMatch.Success) { $writeMatch = [regex]::Match($scanTarget, $cmdletWritePattern) }
            }

            $redirectHit = $null
            # Redirect check runs regardless of `-C` and regardless of
            # whether the git/cmdlet check above already ran - only skipped once a git/cmdlet
            # match already succeeded, since that already earns a deny on its own. It tokenizes
            # the flag-masked $scanTarget, NOT the raw $command (this used to
            # tokenize $command directly, reasoning that the tokenizer's own quote/escape
            # handling already did everything Remove-TextArgumentNoise's masking did for this
            # purpose; that reasoning held for ordinary quoted/escaped text but not for the two
            # multi-line shapes Remove-TextArgumentNoise's own patterns 2/3 exist for - a
            # PowerShell here-string (`-m @'...'@`) or a Bash heredoc body
            # (`--body-file - <<'EOF' ... EOF`). The tokenizer has no concept of either
            # construct: it only tracks single-quote/double-quote/escape state character by
            # character, so free text inside a heredoc/here-string body - a markdown blockquote
            # `>`, or prose containing an apostrophe that the tokenizer reads as CLOSING the
            # here-string's outer `'...'` early - can register as a live redirect operator and
            # produce a false DENY from the main checkout cwd. $scanTarget already has exactly
            # those spans masked to a single space by Remove-TextArgumentNoise (which IS
            # heredoc/here-string-aware, per patterns 2/3 above), so scanning it instead removes
            # the false-operator source at the root while still catching a real redirect
            # anywhere else on the line - masking only ever removes characters, never adds a
            # `>` that was not already there, so this cannot introduce a new false ALLOW.
            if (-not $writeMatch -or -not $writeMatch.Success) {
                $redirectHit = Find-UnsafeRedirect $scanTarget $toolName
            }

            if (($writeMatch -and $writeMatch.Success) -or $redirectHit) {
                $hitText = if ($writeMatch -and $writeMatch.Success) { $writeMatch.Value.Trim() } else { $redirectHit }
                Exit-Deny ("$toolName command runs a write operation ('" + $hitText +
                    "') with this session's own working directory already inside the main " +
                    "checkout, outside any worktree (worker.md step 2 - never " +
                    "run git checkout/reset, write a file, or redirect output in the main " +
                    "checkout, its HEAD and tree are shared across every session on the " +
                    "machine). Work only inside a git worktree under .claude/worktrees/**." +
                    $(if ($redirectHit -and $redirectHit -match '^\S+ [\$%]') {
                        " Unresolvable target: a variable redirect target cannot be checked - " +
                        "use an absolute path (outside the repo, or inside a worktree)."
                    } else { "" }))
            }
        }

        Exit-Allow
    }

    Exit-Allow
}
catch {
    # Fail open: an error in THIS script's own logic must never read as a denial of the
    # agent's actual tool call.
    Exit-Allow
}
