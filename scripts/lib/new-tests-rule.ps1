# The one "New tests" rule in anwisa. new-tests-check.ps1 (required rule-answer-check
# context) and pr-body-check.ps1 (pr-body) both call these two functions, so one body cannot pass
# one script and fail the other. The rule is the reviewer's (docs/roles/reviewer.md), checked by
# a replay of approved merged PRs: each changed test file is named in the section, and
# the section holds answers beyond the file names. Shared answers, prose and tables count;
# numbering, layout and the truth of the four answers remain the reviewer's judgment.

. (Join-Path $PSScriptRoot 'issue-body-requirements.ps1')

# Whether a changed path is test code that needs the four answers. A Pester/unit/spec name or a
# tests dir makes a candidate; only executable code counts, not fixtures or data.
# A test-named file is always a test (test_template.py under fixtures too), while
# sample trees, helpers/libraries and runners inside a tests dir are support code.
function Test-NewTestsFilePath([string]$Path) {
    $Path = $Path -replace '\\', '/'
    if ($Path -notmatch '\.(ps1|py|[cm]?[jt]sx?|go|rs|lua[u]?|sh|cs|java|rb|php|[ch](pp)?)$') { return $false }
    if ($Path -notmatch '\.(tests?|spec)\.[A-Za-z0-9]+$' -and $Path -notmatch '(^|/)(tests?|__tests__)/') { return $false }
    $name = [IO.Path]::GetFileName($Path)
    if ($name -match '\.(tests?|spec)\.' -or $name -match '^test_.*\.py$') { return $true }
    if ($name -match '^_' -or $name -match '^run(-tests)?\.') { return $false }
    return $Path -notmatch '(^|/)(tests?|__tests__)/(.+/)?(fixtures|tree|src|places|kit|helpers|lib)/'
}

# Returns $null when the body answers for every test file (or there is none), else the reason
# the section is not filled. HTML comments, such as the template's hints, are not answers.
# Anwisa's own bodies use the English heading only. -AcceptLegacyHeading is for consumer
# game bodies (pr-body-check under a consumer policy), which keep the legacy Russian heading
# \u041d\u043e\u0432\u044b\u0435 \u0442\u0435\u0441\u0442\u044b = "New tests".
function Get-NewTestsSectionProblem([string]$Body, [string[]]$TestFiles, [switch]$AcceptLegacyHeading) {
    if (-not @($TestFiles | Where-Object { $_ }).Count) { return $null }
    $clean = [regex]::Replace([string]$Body, '(?s)<!--.*?-->', '')
    $heading = if ($AcceptLegacyHeading) { '^(New tests|\u041d\u043e\u0432\u044b\u0435 \u0442\u0435\u0441\u0442\u044b)$' } else { '^New tests$' }
    $section = Get-PrBodyReviewSection $clean $heading
    if (-not $section) {
        return 'fill ## New tests with the four review answers for each changed test file.'
    }
    $rationale = $section
    foreach ($file in @($TestFiles | Where-Object { $_ })) {
        $name = [IO.Path]::GetFileName($file)
        if ($section.IndexOf($name, [StringComparison]::OrdinalIgnoreCase) -lt 0) {
            return "name '$name' and answer the four review questions; shared answers and prose are accepted."
        }
        $rationale = $rationale.Replace($file, '').Replace($name, '')
    }
    if ($rationale -notmatch '\p{L}') { return 'file names alone are not review answers.' }
    return $null
}
