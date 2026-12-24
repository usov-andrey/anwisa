# Shared, fail-loud wrapper for bounded `gh ... list` calls (moved up from the first game repository,
# ADR-012).
# A list whose count reaches its limit may be truncated, so callers must not treat it as complete.
# The default of 200 is the single policy value for all consumers. A tracker beyond this bound is
# reported as an error rather than silently missed; raising the bound is an explicit caller decision.
#
# Keep assignment and array normalization as separate statements. Windows PowerShell 5.1
# collapses `@(ConvertFrom-Json -InputObject ...)` to an outer array of Count 1; collecting the
# parsed value first and wrapping that value separately preserves the real item count.
#
# $InvokeGh is called as `& $InvokeGh -GhArgs <string[]>` and returns an object with
# ExitCode, Output and (optionally) StdErr.

$script:GhListDefaultLimit = 200

function Invoke-GhListComplete {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)] [scriptblock]$InvokeGh,
        [Parameter(Mandatory = $true)] [string[]]$GhArgs,
        [Parameter(Mandatory = $true)] [string]$EntityName,
        [int]$Limit = $script:GhListDefaultLimit
    )

    if ($Limit -le 0) { throw "gh $EntityName list limit must be positive, got $Limit." }
    $boundedArgs = @($GhArgs) + @("--limit", "$Limit")
    $result = & $InvokeGh -GhArgs $boundedArgs
    if ($null -eq $result -or $result.ExitCode -ne 0) {
        $detail = if ($null -eq $result) { "no result" } else { @($result.Output, $result.StdErr) -join " " }
        throw "gh $EntityName list failed: $detail"
    }
    try {
        $items = ConvertFrom-Json -InputObject ([string]$result.Output)
        $items = @($items)
    }
    catch { throw "gh $EntityName list returned invalid JSON: $($_.Exception.Message)" }
    if ($items.Count -ge $Limit) {
        throw "gh $EntityName list returned $($items.Count) items, which is >= the $Limit limit - the real count may be higher and some results may have been silently dropped. Raise the limit rather than trust a possibly-incomplete list."
    }
    return $items
}
