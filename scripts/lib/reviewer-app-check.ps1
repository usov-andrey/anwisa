# App verdict checks share the authenticated gh transport with the review itself.
# Never call /user with an installation token: authenticate the publisher using the
# server's check-run.app.id before posting any review.
function Get-ReviewerAppContext {
    param([string]$Repo)
    $id = 0L
    $expires = 0L
    if (-not [long]::TryParse($env:ANWISA_REVIEWER_APP_ID, [ref]$id) -or $id -lt 1 -or
        -not [long]::TryParse($env:ANWISA_REVIEWER_APP_EXPIRES, [ref]$expires) -or
        $env:ANWISA_REVIEWER_APP_REPO -ine $Repo -or
        $env:ANWISA_REVIEWER_APP_LOGIN -notmatch '^[a-z0-9][a-z0-9-]*\[bot\]$' -or
        [string]::IsNullOrWhiteSpace($env:GH_TOKEN)) {
        Deny 'reviewer App context is missing; use the reviewer launcher.'
    }
    $left = $expires - [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    if ($left -le 0 -or $left -gt 3600) { Deny 'reviewer App token must expire within one hour.' }
    return @{ Id = $id; Login = $env:ANWISA_REVIEWER_APP_LOGIN }
}

function Invoke-ReviewerCheckApi {
    param([string]$Method, [string]$Path, [hashtable]$Body)
    $file = [IO.Path]::GetTempFileName()
    try {
        [IO.File]::WriteAllText($file, ($Body | ConvertTo-Json -Depth 6 -Compress), [Text.UTF8Encoding]::new($false))
        $r = Invoke-Gh -GhExe $script:GhExe -GhArgs @('api', '-X', $Method, $Path, '--input', $file)
        if ($r.ExitCode -ne 0) { Deny "reviewer check API failed (exit $($r.ExitCode)): $(Protect-Secret "$($r.Output) $($r.StdErr)")" }
        return ($r.Output | ConvertFrom-Json)
    }
    finally { Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue }
}

function Start-ReviewerAppCheck {
    param([string]$Repo, [string]$Head, [hashtable]$App)
    $check = Invoke-ReviewerCheckApi -Method POST -Path "repos/$Repo/check-runs" -Body @{
        name = 'anwisa/review-required'; head_sha = $Head; status = 'in_progress'
    }
    if ($check.app.id -ne $App.Id -or "$($check.app.slug)[bot]" -ine $App.Login -or
        $check.head_sha -ine $Head -or -not $check.id) {
        Deny 'reviewer check publisher does not match the configured reviewer App and examined SHA.'
    }
    return $check.id
}

function Complete-ReviewerAppCheck {
    param([string]$Repo, [long]$Id, [string]$Conclusion, [string]$Summary)
    $completed = Invoke-ReviewerCheckApi -Method PATCH -Path "repos/$Repo/check-runs/$Id" -Body @{
        status = 'completed'; conclusion = $Conclusion
        output = @{ title = 'anwisa/review-required'; summary = $Summary }
    }
    if ($completed.id -ne $Id -or $completed.status -ne 'completed' -or $completed.conclusion -ne $Conclusion) {
        Deny 'reviewer check completion was not confirmed by GitHub.'
    }
}
