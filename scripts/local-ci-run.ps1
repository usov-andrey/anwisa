# Runs a caller-supplied table of gates against one PR's head commit and publishes a commit
# status (via scripts/publish-ci-status.ps1) for each.
#
# This is the EXECUTOR/PUBLISHER SCAFFOLDING only. It does not know what a "gate" is, does not
# hardcode which gates exist, and does not decide what passes or fails - that logic already
# lives in the gate scripts themselves (scripts/verify.ps1, scripts/pr-overlap-gate.ps1,
# scripts/review-independence-check.ps1, ...). Hardcoding any of that here would be exactly the
# forbidden "second implementation of a gate's logic". -Gates is the connection point: a later
# change ("Part B") wires it to the real gate list - now `.github/workflows/pr-gates.yml`'s job
# names plus `verify`, not the deleted `merge-pr.ps1`'s internal list. Until then, callers
# (including this script's own tests) build their own -Gates table by hand.
#
# Context-name convention (also documented in docs/local-ci.md): a gate's `Name` is used
# VERBATIM as the published commit status's `-Context` - this script
# does not prepend or reshape it. Callers are expected to pass an already-qualified name, e.g.
# "local-ci/verify", "local-ci/linked-issue" - the "local-ci/" prefix originally distinguished
# these from the context names GitHub Actions published for the same gate, back when Actions
# was unused and its workflows were deleted. Actions runs again and is authoritative now
# (`.github/workflows/verify.yml`, one job, its own native check - not a commit status this script publishes), so a "local-ci/"-prefixed commit
# status and the Actions check are two different GitHub API objects on the same PR today, not
# the only kind of entry either way; the prefix stays as the naming convention regardless.
#
# Exit codes - deliberately a three-way split, not the usual 0/2 pair most scripts in this repo
# use:
#   0 - every gate passed.
#   1 - the script itself ran fine end-to-end (every gate got its pending -> success/failure
#       sequence published), but AT LEAST ONE GATE FAILED. This is a normal, expected outcome -
#       the whole point of running gates is that they can say no - so it gets its own code,
#       distinct from 2, so a caller can tell "ran fine, gate said no" apart from "could not run
#       at all".
#   2 - usage/infra error: couldn't resolve the repo, couldn't resolve the head SHA (-PR given,
#       -Sha not given, and `gh pr view` failed), -Gates was malformed, or some other error
#       happened OUTSIDE the per-gate loop. Once the per-gate loop starts, individual gate
#       failures never produce exit 2 - only a problem in the scaffolding itself does.
#
# AC-5's requirement ("a deliberately failing gate gives `failure` in the status AND a nonzero
# exit code") is satisfied by exit 1: the failing gate's own published context ends at
# `failure` (a per-gate fact, visible in the PR's checks list), and THIS SCRIPT's own exit code
# is also nonzero (a per-run fact, visible to whatever invoked local-ci-run.ps1) - two different
# signals for two different consumers, not the same number reused for both.

[CmdletBinding()]
param(
    # The PR number being evaluated. Used for the log filename/context and to resolve the head
    # SHA via `gh pr view` when -Sha is not given.
    [Parameter(Mandatory = $true)]
    [int]$PR,

    # owner/repo. Optional, default-resolved from `git remote get-url origin` via the shared
    # `Resolve-Repo` in scripts/lib/gh.ps1 (the same helper
    # scripts/publish-ci-status.ps1 dot-sources, not a per-script duplicate).
    [string]$Repo,

    # Explicit head-SHA override. Exists so tests (and any caller that already knows the SHA)
    # never need a real PR or network access - when given, `gh pr view` is never called at all.
    [string]$Sha,

    # The connection point (see header comment). No default - an empty array is valid (see
    # Do Not Change: leaving the real gate list to a later PR is deliberate, not an
    # oversight to "helpfully" fill in here). Each element is expected to carry a `Name`
    # (string - becomes the published -Context) and a `Command` (string - a shell command line
    # run as a child process, e.g. "pwsh -NoProfile -File .\scripts\verify.ps1" for a real gate
    # or "exit 1" for a synthetic one in a test). Accepts hashtables or PSCustomObjects
    # interchangeably - see Get-GateField below.
    [Parameter(Mandatory = $true)]
    [AllowEmptyCollection()]
    [object[]]$Gates,

    # Where this run's log file is written. Same %LOCALAPPDATA%\anwisa\... convention
    # every other machine-local state root in this project uses, including an env var override
    # for tests (ANWISA_LOCAL_CI_LOG_ROOT) so a test run never has to
    # touch the machine's real log directory. Resolution order: explicit -LogDir param (a
    # caller's deliberate override) beats the env var (a test's redirect) beats the default.
    [string]$LogDir,

    # Test seam, passed straight through to publish-ci-status.ps1 and to the direct `gh pr view`
    # call this script makes itself when resolving -Sha.
    [string]$GhPath,

    # Where scripts/publish-ci-status.ps1 lives. Defaults to resolving it as a sibling of this
    # script's own location - not really a test seam (it is a fixed sibling file), kept
    # overridable anyway per the issue's own ask, in case a future caller needs to point at a
    # different copy.
    [string]$PublishScriptPath
)

$ErrorActionPreference = "Stop"

# Log root without %LOCALAPPDATA% - that variable is Windows-only.
. "$PSScriptRoot/lib/platform.ps1"

# Set-GhOutputEncoding moved to scripts/lib/gh-encoding.ps1 (same "moves, not copies" rule
# already applied to Register-LegacyCodePagesIfNeeded).
. "$PSScriptRoot\lib\gh-encoding.ps1"

# Resolve-GhExe/Resolve-Repo moved to scripts/lib/gh.ps1 (shared `gh` CLI layer,
# "moves, not copies").
. "$PSScriptRoot\lib\gh.ps1"
# The log root is also read under its pre-3.1 variable name.
. "$PSScriptRoot/lib/legacy-env.ps1"

# Reads a caller-supplied gate table entry regardless of whether it's a Hashtable or a
# PSCustomObject - the header comment's "-Gates ... hashtable or PSCustomObject
# interchangeably" promise. A plain [hashtable]'s .Name/.Command property syntax does not do
# key lookup in PowerShell (it would look for a *member* named Name, which a Hashtable does not
# have), so the two shapes need different access paths.
function Get-GateField($gate, [string]$name) {
    if ($gate -is [System.Collections.IDictionary]) { return $gate[$name] }
    return $gate.$name
}

# Same technique as scripts/tests/_harness.ps1's Start-Child, duplicated rather than sourced:
# that file is test-only harness code (it also seeds $env:ANWISA_LOCK_ROOT/$env:ANWISA_AGENT test
# defaults that have no business affecting a production run), so this script rebuilds just the
# child-process mechanics it actually needs. Whole command wrapped in a block so `*>` captures
# ALL of its output, not just the last statement; a trailing `exit $LASTEXITCODE` reports success
# via the PROCESS's own exit code so callers never have to parse output to learn it.
#
# `&`/`Start-Process` are avoided for the same reason _harness.ps1's Start-Child avoids them:
# `Start-Process` in Windows PowerShell builds a case-insensitive environment dictionary and
# throws "Item has already been added" in any environment carrying both `Path` and `PATH` (seen
# live in a sandboxed CI environment) - a plain ProcessStartInfo with StartInfo.Environment left
# untouched inherits the parent's environment block as-is and never builds that dictionary.
#
# Used for BOTH a gate's own -Command AND for invoking publish-ci-status.ps1 itself: that script
# also ends in `exit N`, and running it via the `&` call operator IN-PROCESS (instead of as a
# child process) would terminate THIS script's entire host process on the very first gate,
# rather than just that one call - exactly the bug this helper exists to avoid.
function Start-ChildCommand([string]$command, [string]$outFile) {
    # `$LASTEXITCODE = $null` up front, then an explicit null-check after the block runs, not a
    # bare `exit $LASTEXITCODE` - found live running this script against a real open PR: a
    # -Gates entry whose Command names a program that cannot be resolved at all (a typo, a tool not installed on this machine - e.g. this repo's own CI
    # yml assumes `pwsh` is on PATH, which it is on GitHub's windows-latest runners but is NOT
    # guaranteed on a given local machine) raises CommandNotFoundException, which is a
    # NON-terminating error under this wrapper's default $ErrorActionPreference ('Continue') -
    # it prints to the error stream (captured into $outFile by `*>` same as any real failure
    # would be) and execution falls through to the next statement, same as if nothing had gone
    # wrong. Critically, a command that never actually started never touches $LASTEXITCODE
    # either - so the OLD `exit $LASTEXITCODE` picked up whatever this fresh process's
    # $LASTEXITCODE already was (unset = $null), and PowerShell's `exit $null` coerces to exit
    # code 0. Observed live: a gate command with a typo published `success` to the PR - the
    # exact silent-false-green failure mode AC-5 exists to rule out, just one level below the
    # gate's own logic (in the scaffolding that runs it at all, not in any gate script).
    #
    # The fix is deliberately NOT `$ErrorActionPreference = 'Stop'` in this wrapper - that would
    # escalate ANY non-terminating error (including a real gate tool's routine informational
    # stderr output, e.g. the linter's own `[INFO] Loading definitions file: ...` line, seen live
    # in this repo's own `verify.ps1` output) into a terminating exception the instant `*>`
    # captures it, which would make plenty of currently-passing gates falsely report `failure`
    # instead - trading a false-green bug for a false-red one, not fixing anything. Explicitly
    # resetting $LASTEXITCODE to $null before the block and checking for $null afterward instead
    # only changes behavior for the ONE case that used to silently coerce to 0: nothing that
    # already sets a real exit code (0 or otherwise) is affected, because a completed native
    # process invocation always sets $LASTEXITCODE to something non-null regardless of what it
    # wrote to stderr along the way.
    #
    # Residual, accepted ambiguity: a Command that is pure PowerShell logic with no native call
    # and no explicit `exit` of its own (unlikely for a real gate, which always wraps a tool or
    # script) would previously have "succeeded" by falling through to $LASTEXITCODE=$null=0; it
    # now reports failure instead, since there is no way to tell that case apart from
    # command-not-found from out here. Failing safe - "can't confirm this gate passed" reads as
    # failure, not success - matches AC-5's own spirit better than the alternative.
    $full = "`$LASTEXITCODE = `$null; & { $command } *> '$outFile'; if (`$null -eq `$LASTEXITCODE) { exit 1 } else { exit `$LASTEXITCODE }"
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $script:PsExe
    $psi.Arguments = '-NoProfile -ExecutionPolicy Bypass -Command "' + ($full -replace '"', '\"') + '"'
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $p = [System.Diagnostics.Process]::Start($psi)
    $p.WaitForExit()
    return $p.ExitCode
}

function Publish-GateStatus([string]$repoArg, [string]$shaArg, [string]$context, [string]$state, [string]$description) {
    $outFile = Join-Path ([System.IO.Path]::GetTempPath()) "rfg-local-ci-publish-$PID-$([guid]::NewGuid().ToString('N').Substring(0,8)).txt"
    $parts = @(
        "& '$script:PublishScriptPath'",
        "-Repo '$repoArg'",
        "-Sha '$shaArg'",
        "-Context '$context'",
        "-State '$state'"
    )
    if ($description) { $parts += "-Description '$description'" }
    if ($GhPath) { $parts += "-GhPath '$GhPath'" }
    $cmd = $parts -join " "
    try {
        $code = Start-ChildCommand $cmd $outFile
        $out = if (Test-Path $outFile) { Get-Content -LiteralPath $outFile -Raw -Encoding UTF8 } else { "" }
        if ($code -ne 0) {
            # A publish failure must be visible in the run's own log, not swallowed - but it is
            # NOT treated as a per-gate failure (the gate itself may have passed fine) and it is
            # NOT escalated to this script's own exit 2 either: a status that failed to publish
            # is a degraded run, not proof that infra is broken beyond use, and the gate's own
            # verdict (recorded in the log either way) still has value even if GitHub never saw
            # it this time.
            Write-Warning "publish-ci-status.ps1 failed for context '$context' (state '$state', exit $code): $out"
        }
        return [pscustomobject]@{ ExitCode = $code; Output = $out }
    }
    finally {
        Remove-Item -LiteralPath $outFile -Force -ErrorAction SilentlyContinue
    }
}

function Resolve-LogRoot {
    if ($LogDir) { return $LogDir }
    $logRootEnv = Get-AnwisaEnv -Name 'ANWISA_LOCAL_CI_LOG_ROOT'
    if ($logRootEnv) { return $logRootEnv }
    $appData = Get-LocalAppDataDir
    if ($appData) { return Join-Path $appData "anwisa\local-ci\logs" }
    throw "-LogDir and ANWISA_LOCAL_CI_LOG_ROOT are unset, and this platform reports no local application data directory - nowhere to write local-ci logs."
}

# First/last N lines only - a gate's own full output already lives in whatever the gate itself
# logs (e.g. verify.ps1's own console output); this run log's job is to make a PASS/FAIL history
# scannable, not to duplicate a gate's complete transcript.
function Get-OutputExcerpt([string]$text, [int]$n = 10) {
    if (-not $text) { return @("(no output)") }
    $lines = $text -split "`r`n|`n"
    if ($lines.Count -le ($n * 2)) { return $lines }
    $head = $lines[0..($n - 1)]
    $tail = $lines[($lines.Count - $n)..($lines.Count - 1)]
    return @($head + @("... ($($lines.Count - $n * 2) lines omitted) ...") + $tail)
}

$script:PsExe = (Get-Process -Id $PID).Path
$script:PublishScriptPath = if ($PublishScriptPath) { $PublishScriptPath } else { Join-Path $PSScriptRoot "publish-ci-status.ps1" }

try {
    Set-GhOutputEncoding
    $script:Repo = Resolve-Repo -Repo $Repo -StartDir $PSScriptRoot

    if ($Sha) {
        $script:Sha = $Sha
    }
    else {
        $script:GhExe = Resolve-GhExe -GhPath $GhPath
        $ErrorActionPreference = "Continue"
        # Reset first - a non-terminating native-launch
        # failure never touches $LASTEXITCODE, so without this reset a stale exit code from
        # whatever gh call ran last could read as success here (the same class of bug
        # Start-ChildCommand above already guards against for gate -Command launches).
        $global:LASTEXITCODE = $null
        $prOut = & $script:GhExe pr view "$PR" --repo $script:Repo --json headRefOid 2>&1
        $prCode = $LASTEXITCODE
        $ErrorActionPreference = "Stop"
        if ($null -eq $prCode) {
            throw "gh pr view $PR --repo $script:Repo produced no exit code - the launch itself may have failed (missing/invalid gh path): $($prOut -join "`n")"
        }
        if ($prCode -ne 0) {
            throw "gh pr view $PR --repo $script:Repo failed (exit $prCode): $($prOut -join "`n")"
        }
        $prJson = ($prOut | Out-String) | ConvertFrom-Json
        if (-not $prJson.headRefOid) {
            throw "gh pr view $PR did not return headRefOid - cannot resolve a head SHA to publish statuses against."
        }
        $script:Sha = $prJson.headRefOid
    }

    if (-not (Test-Path $script:PublishScriptPath)) {
        throw "publish script not found at $script:PublishScriptPath - pass -PublishScriptPath if it lives somewhere else."
    }

    $logRoot = Resolve-LogRoot
    New-Item -ItemType Directory -Force -Path $logRoot | Out-Null
    # InvariantCulture: a custom format string renders "yyyy" through the CURRENT culture's
    # CALENDAR. On a machine with culture en-TH (Buddhist calendar), without it
    # this named every log file "pr123-25690814-..." - 543 years off, and sorting by name
    # interleaves them with any Gregorian-named file already in the directory. No test went red
    # on it, which is exactly why it is called out here. The 'o' round-trip
    # specifier used further down is ISO 8601 by definition and needs no such argument.
    $timestamp = [datetime]::UtcNow.ToString("yyyyMMdd-HHmmss", [System.Globalization.CultureInfo]::InvariantCulture)
    $logPath = Join-Path $logRoot "pr$PR-$timestamp.log"

    $logLines = @(
        "local-ci-run.ps1 - PR #$PR ($script:Repo @ $script:Sha)"
        "started (UTC): $([datetime]::UtcNow.ToString('o'))"
        "gates: $($Gates.Count)"
        ""
    )

    $results = @()

    # A positive receipt (below, after the loop) needs a positive fact behind
    # it: whether every Publish-GateStatus call this run made actually reached the Statuses
    # API, not just whether the gate commands themselves passed. Publish-GateStatus already
    # returns each call's own ExitCode/Output (it never throws on a failed publish - see its
    # own comment: "a status that failed to publish is a degraded run, not proof that infra
    # is broken beyond use"), but until now the loop below discarded that return value with
    # `| Out-Null`, so nothing here could tell "every status reached GitHub" apart from
    # "gates ran, but publishing silently failed". $publishFailed tracks it so the receipt
    # marker can stay silent when it is true.
    $publishFailed = $false

    foreach ($gate in $Gates) {
        $name = Get-GateField $gate "Name"
        $command = Get-GateField $gate "Command"

        if (-not $name -or -not $command) {
            throw "a -Gates entry is missing Name or Command (got Name='$name' Command='$command') - every gate table entry needs both."
        }

        $startedAt = [datetime]::UtcNow

        # Pending BEFORE the gate runs - this is the actual proof, when read back through
        # publish-ci-status.ps1's own recorded history, that AC-4's "pending before,
        # success/failure after" sequence really happened, not just that the final state ended
        # up correct.
        $pendingPublish = Publish-GateStatus -repoArg $script:Repo -shaArg $script:Sha -context $name -state "pending" -description "running"
        if ($pendingPublish.ExitCode -ne 0) { $publishFailed = $true }

        $gateOutFile = Join-Path ([System.IO.Path]::GetTempPath()) "rfg-local-ci-gate-$PID-$([guid]::NewGuid().ToString('N').Substring(0,8)).txt"
        $exitCode = $null
        $gateOutput = ""
        try {
            $exitCode = Start-ChildCommand $command $gateOutFile
            $gateOutput = if (Test-Path $gateOutFile) { Get-Content -LiteralPath $gateOutFile -Raw -Encoding UTF8 } else { "" }
        }
        finally {
            Remove-Item -LiteralPath $gateOutFile -Force -ErrorAction SilentlyContinue
        }

        $endedAt = [datetime]::UtcNow
        $passed = ($exitCode -eq 0)
        $state = if ($passed) { "success" } else { "failure" }

        # No -TargetUrl: a local log file path is not a valid value for the API's `target_url`
        # field (it must be a URL, or omitted) - see publish-ci-status.ps1's own param comment.
        # Nothing here has a real URL to point at yet, so it stays omitted rather than fabricated.
        $finalPublish = Publish-GateStatus -repoArg $script:Repo -shaArg $script:Sha -context $name -state $state -description "exit code $exitCode"
        if ($finalPublish.ExitCode -ne 0) { $publishFailed = $true }

        $results += [pscustomobject]@{ Name = $name; ExitCode = $exitCode; Passed = $passed }

        $logLines += "-- gate: $name"
        $logLines += "   command: $command"
        $logLines += "   start (UTC): $($startedAt.ToString('o'))"
        $logLines += "   end   (UTC): $($endedAt.ToString('o'))"
        $logLines += "   exit code: $exitCode"
        $logLines += "   output:"
        $logLines += (Get-OutputExcerpt $gateOutput | ForEach-Object { "     $_" })
        $logLines += ""

        # Deliberately no break/return here - AC-5: a failing gate must not stop the rest of the
        # table from running, the same way GitHub Actions itself shows every job's own result
        # rather than aborting the whole check suite on the first red job.
    }

    $failedGates = @($results | Where-Object { -not $_.Passed })
    $summary = if ($results.Count -eq 0) {
        "no gates configured"
    }
    else {
        ($results | ForEach-Object { "$($_.Name)=$(if ($_.Passed) { 'PASS' } else { 'FAIL' })" }) -join ", "
    }

    $logLines += "finished (UTC): $([datetime]::UtcNow.ToString('o'))"
    $logLines += "summary: $summary"
    Set-Content -LiteralPath $logPath -Value $logLines -Encoding UTF8

    Write-Host ""
    Write-Host "local-ci-run.ps1: $summary" -ForegroundColor $(if ($failedGates.Count -gt 0) { "Red" } else { "Green" })
    Write-Host "log: $logPath"

    # The positive receipt itself. A caller shelling this script out as a child
    # process (including a retired publisher) reads
    # only this process's raw exit code, and that code is structurally indistinguishable
    # from "the child process never really ran this script's body at all" (an empty, truncated,
    # or otherwise broken local-ci-run.ps1 file still lets `& '<path>' -PR ... -Repo ... -Gates
    # ...` exit 0 with no error - PowerShell accepts named arguments a parameterless/empty
    # script never declared - measured). $LOCAL_CI_RUN_RECEIPT_MARKER is
    # a fixed, greppable string that ONLY this line - reached after the real gate loop finished
    # and only when every Publish-GateStatus call in it actually succeeded - ever prints. A
    # caller that greps its captured stdout for this exact marker before trusting the exit code
    # turns "child process returned a plausible number" into "the real body ran to completion
    # AND every status it computed actually reached GitHub" - the missing positive fact. Kept as a literal (not a shared constant/lib) on purpose: the receiving side
    # (any caller parsing this output) is a different script with no
    # shared "protocol" module, and one short literal, documented in both places, is
    # cheaper than introducing a new sourced file for a single string (same "extend, don't copy
    # plumbing" judgment call this repo already applies per-script, not per-line).
    $script:LocalCiRunReceiptMarker = "LOCAL-CI-RUN-RECEIPT"
    if ($publishFailed) {
        Write-Host "local-ci-run.ps1: no receipt - at least one status publish call failed, see warnings above" -ForegroundColor Red
    }
    else {
        Write-Host "$($script:LocalCiRunReceiptMarker): pr=$PR sha=$($script:Sha) gates=$($Gates.Count) summary=$summary"
    }

    if ($failedGates.Count -gt 0) {
        exit 1
    }
    exit 0
}
catch {
    Write-Host ""
    Write-Host "local-ci-run.ps1 failed: $($_.Exception.Message)" -ForegroundColor Red
    exit 2
}
