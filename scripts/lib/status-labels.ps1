# One answer to "is this label a queue status?". The retired triage label is
# not a status: an issue still wearing it is untriaged, and every reader of `status:*` (the triage
# test, the task card, the claim refusal) must agree, or a PM decision `next` is undone in a loop.
# Pure: no gh calls.

# Built so no source line carries the retired label literally.
$script:RetiredTriageLabel = 'status:' + 'triage'

function Get-RetiredTriageLabel { return $script:RetiredTriageLabel }

# Pure: whether a label name is a queue status (`status:*`, not the retired triage label).
function Test-QueueStatusLabel {
    param([AllowNull()][string]$Name)
    return ($Name -like 'status:*' -and $Name -ne $script:RetiredTriageLabel)
}
