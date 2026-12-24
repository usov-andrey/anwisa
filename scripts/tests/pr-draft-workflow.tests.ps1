# Exercise the worker contract after the production renderer expands both install profiles.
. "$PSScriptRoot/_harness.ps1"
$python = Get-Command python3 -CommandType Application -ErrorAction Stop | Select-Object -First 1
foreach ($mode in @('external', 'generic')) {
    $output = Join-Path $script:LockRoot "draft-$mode"
    $renderArgs = @('-B', (Join-Path $script:RepoRoot 'scripts/anwisa/mac/render.py'),
        '--repo', 'owner/draft', '--dir', $output, '--name', 'draft', '--slots', '1',
        '--output', $output,
        '--trusted-author', 'owner-login', '--trusted-author', 'reviewer-login', '--reviewer-login', 'reviewer-login')
    if ($mode -eq 'external') {
        $profile = Join-Path $script:LockRoot 'external-profile'
        New-Item -ItemType Directory -Path $profile | Out-Null
        Set-Content -LiteralPath (Join-Path $profile 'anwisa-profile.json') -Value '{}'
        $renderArgs += @('--profile-dir', $profile)
    }
    $result = & $python.Source @renderArgs 2>&1 | Out-String
    Test-Case "$mode profile renders" ($LASTEXITCODE -eq 0) $result
    $workflow = Get-Content -LiteralPath (Join-Path $output 'WORKFLOW.md') -Raw
    $rule = @($workflow -split "`n" | Where-Object { $_ -like '- Draft-first.*' }) -join "`n"
    Test-Case "$mode one draft-first rule prevents delay and supplier cycles" (
        $rule.Contains('frames upload, Blind-Read, PR comments') -and
        $rule.Contains('never a reason to delay the PR or file prerequisite or supplier issues') -and
        $rule.Contains('Use this supported order:')) $rule
    $steps = @('gh pr create --draft', 'body passing every pre-publication check except the parts that need the PR',
        'upload the frames and run the independent Blind-Read against that PR number, publishing its receipt',
        'gh pr edit --body-file', 'run the full check with `-PRNumber <N>`',
        'only after it passes, `gh pr ready`')
    $position = -1
    foreach ($step in $steps) {
        $next = $rule.IndexOf($step, [StringComparison]::Ordinal)
        Test-Case "$mode ordered step: $step" ($next -gt $position) $rule
        $position = $next
    }
    Test-Case "$mode full gate and accepted carry-over reading" (
        $rule.Contains('a read of the same ordered frames at an earlier head counts when the carry-over rule accepts that head') -and
        $rule.Contains('otherwise repeat the independent reading for the new head') -and
        $rule.Contains('A draft is never reviewed or merged until it passes the full check')) $rule
    Test-Case "$mode pre-publication checks explicitly allow only the PR-dependent exception" (
        $workflow.Contains('The draft-first exception below applies only to failures that need an existing PR.') -and
        $workflow.Contains('Fix every nonzero exit, subject only to the draft-first rule below.')) $workflow
    Test-Case "$mode handoff follows readiness and the full check" (
        $workflow.Contains('After the PR is ready and the full check passes, write `.sortie/scm.json`')) $workflow
    $resumeRule = @($workflow -split "`n" | Where-Object { $_ -like '*If an open pull request on that branch already exists*' }) -join "`n"
    Test-Case "$mode existing drafts complete evidence and readiness before handoff" (
        $resumeRule.Contains('Check whether the PR is a draft (`gh pr view <number> --json isDraft`); if so, complete draft-first steps (2)-(5)') -and
        $resumeRule.Contains('including the full `-PRNumber <N>` check and, only after it passes, `gh pr ready`. Only then write `.sortie/scm.json`')) $resumeRule
    Test-Case "$mode no reader receipts required before PR creation" (
        $workflow -notmatch 'Before a new PR,.*reader receipts' -and
        $workflow -notmatch '-CommentsFile') $workflow
}
Complete-Tests
