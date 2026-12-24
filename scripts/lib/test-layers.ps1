# Test-layer manifest reader and selector.
#
# WHAT THIS IS. scripts/test-layers.json declares, for every scripts/tests/*.tests.ps1 file,
# WHICH LAYER it executes in: `pr` (every pull request, i.e. the required `verify` check) or
# `daily` (deferred to the daily full run, .github/workflows/verify-daily.yml). This file is
# the only code that reads that manifest; scripts/verify.ps1 calls Get-TestLayerSelection and
# acts on the result, exactly as it already calls Get-VerifyAutoScope for the diff-based
# narrowing that is a DIFFERENT mechanism (see "why not auto-narrowing" below).
#
# WHY A MANIFEST AND NOT CODE (AC-1). The layering decision from the verify-duration audit
# (docs/process/verify-duration-audit-728.md) is a per-file judgment call
# ("this check's breakage costs a day, that one's costs the whole system"), and a judgment call
# recorded as data can be re-read, diffed, reviewed and reverted one line at a time. The same
# reasoning already produced scripts/gates.json, and AC-7 is a direct consequence: moving a file
# back from `daily` to `pr` is a one-field edit of one entry here, with no code change anywhere.
#
# WHY THE MANIFEST IS MANDATORY, NOT OPTIONAL (AC-2). A file with no entry could only be handled
# two ways: default it to `pr` (safe, but then a new test silently opts out of the layering
# decision every new test must make) or default it to `daily` (unsafe: a new test could
# vanish from every PR run by accident). Both defaults hide a decision nobody made. So a file
# without an entry is a hard failure that names the file - the same "a missing thing is a
# FAILURE, not a skip" rule verify.ps1's own header states for a missing tool. Get-TestLayerProblems
# reports the reverse direction too: an entry naming a file that no longer exists is a stale
# record whose layer decision nobody can act on.
#
# WHY `daily` NEEDS A JUSTIFICATION AND `pr` DOES NOT. Deferring a file is what costs something:
# the window between a break and its detection grows from one PR to one day. Keeping a file on
# every PR costs nothing anyone has to defend. So the schema requires `damageClass` (D1..D4 from
# the audit's own table) and `durationSeconds` (the measurement the deferral is meant to buy back) on
# a `daily` entry only, and allows both to be null on a `pr` entry. That asymmetry is deliberate:
# it makes the manifest impossible to fill with plausible-looking invented numbers on the 145
# files nobody has measured yet, while making every actual deferral state its own price.
#
# WHY NOT AUTO-NARROWING (explicitly out of scope). Get-VerifyAutoScope /
# Get-IncrementalTestSelection narrow by DIFF: "your change cannot have broken these files".
# That mechanism is deliberately declined on the required `verify` check (see
# scripts/verify.ps1's own comment) and this file does not re-enable it. Layering
# narrows by POLICY: "this file's breakage is worth finding a day later".
# The two answer different questions, and the coverage line says which one produced a given run's
# scope - `scope=narrowed` (by diff, an accident of what you touched) versus `scope=tiered` (by
# the manifest, the same set for every PR). docs/roles/reviewer.md rules on them differently for
# exactly that reason.

# Transient fixtures are NOT declarable and must never be required to be (found live, running
# the full suite against this mechanism's first version: a since-deleted test
# created a real `zzz-transient-*.tests.ps1` file under scripts/tests, ran a nested verify.ps1,
# then deleted it - and that nested run died on this file's own "declared nowhere" failure, for a
# file that exists for two seconds and belongs to no layer at all). scripts/lib/transient-fixture.ps1
# is the single source for that name pattern; this file consumes it rather than
# hardcoding a seventh copy. Test-Path guard for the same fixture-repo reason the caller's own
# dot-source has one.
$script:TestLayerTransientLib = Join-Path $PSScriptRoot "transient-fixture.ps1"
if ((Test-Path $script:TestLayerTransientLib) -and -not (Get-Command Test-TransientFixtureName -ErrorAction SilentlyContinue)) {
    . $script:TestLayerTransientLib
}

$script:TestLayerNames = @('pr', 'daily')
$script:TestLayerDamageClasses = @('D1', 'D2', 'D3', 'D4')

function Get-TestLayerManifestPath {
    param([Parameter(Mandatory = $true)][string]$Root)
    return (Join-Path $Root "scripts/test-layers.json")
}

# Reads the manifest into a plain array of entries. Deliberately does NOT validate: validation is
# Get-TestLayerProblems' single job, so a test can feed it hand-built entries without a file on
# disk, and so a malformed file produces one clear failure here (a JSON parse error naming the
# path) rather than a cascade of shape errors further down.
function Read-TestLayerManifest {
    param([Parameter(Mandatory = $true)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) {
        throw "test layer manifest not found: $Path - without it no run can honestly name its coverage"
    }
    $raw = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
    $parsed = $null
    try { $parsed = $raw | ConvertFrom-Json }
    catch { throw "test layer manifest $Path does not parse as JSON: $($_.Exception.Message)" }
    if ($null -eq $parsed.tests) {
        throw "test layer manifest $Path has no tests[] array"
    }
    return @($parsed.tests)
}

# The whole completeness contract (AC-2), as a pure function over two lists so it is testable
# without a repository: what the manifest says, and what is actually on disk. Returns a list of
# human-readable problems - empty means the manifest is complete and well-formed. Every message
# names the offending file, because "the manifest is incomplete" without a name is a bug report
# nobody can act on.
function Get-TestLayerProblems {
    param(
        [Parameter(Mandatory = $true)][AllowNull()][AllowEmptyCollection()][object[]]$Entries,
        [Parameter(Mandatory = $true)][AllowNull()][AllowEmptyCollection()][string[]]$ExistingFiles
    )
    $Entries = @($Entries | Where-Object { $null -ne $_ })
    $ExistingFiles = @($ExistingFiles | Where-Object { $_ })
    $problems = [System.Collections.Generic.List[string]]::new()

    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($e in $Entries) {
        $name = [string]$e.file
        if (-not $name) {
            $problems.Add("manifest entry without a file field - it is unclear which file the decision is about")
            continue
        }
        if (-not $seen.Add($name)) {
            $problems.Add("$name - two entries for one file: there is no way to tell which one is the decision")
        }
        $layer = [string]$e.layer
        if ($layer -notin $script:TestLayerNames) {
            $problems.Add("$name - layer '$layer' is not one of $($script:TestLayerNames -join '/')")
            continue
        }
        if (-not [string]$e.reason) {
            $problems.Add("$name - entry without a reason field: a layer decision without a reason cannot be revisited")
        }
        if ($layer -eq 'daily') {
            # See this file's header: only a deferral has to pay for itself.
            if ([string]$e.damageClass -notin $script:TestLayerDamageClasses) {
                $problems.Add("$name - daily layer without a damageClass from $($script:TestLayerDamageClasses -join '/') (the audit's damage table): a check cannot be deferred without naming the cost of it breaking")
            }
            if ($null -eq $e.durationSeconds -or [double]$e.durationSeconds -le 0) {
                $problems.Add("$name - daily layer without durationSeconds > 0: the move is justified by time saved, and nobody measured it")
            }
        }
    }

    foreach ($file in $ExistingFiles) {
        if (-not $seen.Contains($file)) {
            $problems.Add("$file - the file exists in scripts/tests, but scripts/test-layers.json has no entry for it: a new test must name its layer explicitly")
        }
    }
    $existingSet = [System.Collections.Generic.HashSet[string]]::new([string[]]$ExistingFiles, [System.StringComparer]::OrdinalIgnoreCase)
    foreach ($e in $Entries) {
        $name = [string]$e.file
        if ($name -and -not $existingSet.Contains($name)) {
            $problems.Add("$name - the manifest has an entry, but the file is not in scripts/tests: a stale layer decision")
        }
    }

    return @($problems)
}

# The one call scripts/verify.ps1 makes. Throws (never narrows silently) if the manifest is
# incomplete - a run that cannot prove WHICH files its layer contains has no business printing a
# scope at all.
function Get-TestLayerSelection {
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [ValidateSet('pr', 'daily')][string]$Layer = 'pr',
        [string]$ManifestPath,
        # Injection point for regression tests only; real callers let this read the real directory.
        [AllowNull()][string[]]$ExistingFiles
    )
    if (-not $ManifestPath) { $ManifestPath = Get-TestLayerManifestPath -Root $Root }
    $entries = Read-TestLayerManifest -Path $ManifestPath
    if ($null -eq $ExistingFiles) {
        $testsDir = Join-Path $Root "scripts/tests"
        $ExistingFiles = @(Get-ChildItem -LiteralPath $testsDir -Filter "*.tests.ps1" -File | Select-Object -ExpandProperty Name)
    }
    # See this file's header: a transient fixture is scratch another test creates and deletes
    # inside one test case, belongs to no layer, and cannot be declared in advance. It is not
    # selected into the `pr` layer either - the same exclusion scripts/verify-staged.ps1 already
    # applies against its plan-vs-disk race.
    if (Get-Command Test-TransientFixtureName -ErrorAction SilentlyContinue) {
        $ExistingFiles = @($ExistingFiles | Where-Object { -not (Test-TransientFixtureName -Name $_) })
    }

    $problems = Get-TestLayerProblems -Entries $entries -ExistingFiles $ExistingFiles
    if ($problems.Count -gt 0) {
        throw ("test layer manifest $ManifestPath is incomplete or invalid, run stopped:`n  - " + ($problems -join "`n  - "))
    }

    # `pr` is a subset of every file; `daily` means "the whole set", not "only the deferred ones":
    # the daily run's contract (AC-5) is a COMPLETE unnarrowed suite, so asking for that layer
    # returns everything and defers nothing. Anything else would make the daily run a second
    # partial run and leave no run at all that covers the whole set.
    $selected = if ($Layer -eq 'daily') { @($ExistingFiles) }
    else { @($entries | Where-Object { $_.layer -eq 'pr' } | ForEach-Object { [string]$_.file }) }
    $deferred = if ($Layer -eq 'daily') { @() }
    else { @($entries | Where-Object { $_.layer -eq 'daily' } | ForEach-Object { [string]$_.file }) }

    return [pscustomobject]@{
        Layer         = $Layer
        Files         = @($selected | Sort-Object)
        DeferredFiles = @($deferred | Sort-Object)
        TotalFiles    = @($ExistingFiles).Count
    }
}
