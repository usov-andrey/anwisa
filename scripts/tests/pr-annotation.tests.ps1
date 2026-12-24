# Pester regression for scripts/lib/pr-annotation.ps1: the reader of
# `<Marker>: <justification>` lines in a PR body, comments and review bodies.

if (-not $env:ANWISA_PESTER_SELFRUN) {
    . (Join-Path $PSScriptRoot "helpers\invoke-pester-selfrun.ps1")
    Invoke-PesterSelfRunOrExit -ScriptPath $PSCommandPath
}

Describe "pr-annotation.ps1" {

    BeforeAll {
        . (Join-Path (Split-Path -Parent $PSScriptRoot) "lib\pr-annotation.ps1")
    }

    Context "Get-PullRequestAnnotationText" {
        It "joins comment and review bodies" {
            $payload = [pscustomobject]@{
                comments = @([pscustomobject]@{ body = 'c1' })
                reviews  = @([pscustomobject]@{ body = 'r1' })
            }
            Get-PullRequestAnnotationText -Payload $payload | Should -Be "c1`nr1"
        }

        It "reads a payload with only reviews" {
            $payload = [pscustomobject]@{ reviews = @([pscustomobject]@{ body = 'r1' }) }
            Get-PullRequestAnnotationText -Payload $payload | Should -Be 'r1'
        }

        It "returns empty text for a null payload and for one without comments or reviews" {
            Get-PullRequestAnnotationText -Payload $null | Should -Be ''
            Get-PullRequestAnnotationText -Payload ([pscustomobject]@{}) | Should -Be ''
        }
    }

    Context "Find-PullRequestAnnotation" {
        It "finds the line in the body and trims the justification" {
            $r = Find-PullRequestAnnotation -Marker 'Evidence-Harness-Review' -Body "x`n  Evidence-Harness-Review :  reviewed by hand  `ny"
            $r.Present | Should -BeTrue
            $r.Justification | Should -Be 'reviewed by hand'
        }

        It "finds the line in the comment text" {
            (Find-PullRequestAnnotation -Marker 'M' -Body '' -CommentText "a`r`nM: ok").Present | Should -BeTrue
        }

        It "accepts a one-character justification" {
            (Find-PullRequestAnnotation -Marker 'M' -Body 'M: x').Justification | Should -Be 'x'
        }

        It "rejects a bare marker with no justification" {
            (Find-PullRequestAnnotation -Marker 'M' -Body 'M:').Present | Should -BeFalse
            (Find-PullRequestAnnotation -Marker 'M' -Body 'M:   ').Present | Should -BeFalse
        }

        It "rejects a marker that is not at the start of a line" {
            (Find-PullRequestAnnotation -Marker 'M' -Body 'see M: ok').Present | Should -BeFalse
        }

        It "does not take another marker with the same prefix" {
            (Find-PullRequestAnnotation -Marker 'M' -Body 'MM: ok').Present | Should -BeFalse
        }

        It "treats regex characters in the marker literally" {
            (Find-PullRequestAnnotation -Marker 'A.B' -Body 'AxB: ok').Present | Should -BeFalse
            (Find-PullRequestAnnotation -Marker 'A.B' -Body 'A.B: ok').Present | Should -BeTrue
        }

        It "is absent when there is no text at all" {
            (Find-PullRequestAnnotation -Marker 'M').Present | Should -BeFalse
        }

        It "matches the marker case-insensitively" {
            $r = Find-PullRequestAnnotation -Marker 'Evidence-Harness-Review' -Body 'evidence-harness-review: lowercase still counts'
            $r.Present | Should -BeTrue
            $r.Justification | Should -Be 'lowercase still counts'
        }

        It "finds the line in a review body and rejects an empty justification there" {
            $ok = [pscustomobject]@{ reviews = @([pscustomobject]@{ body = "verdict`nEvidence-Harness-Review: checked" }) }
            $empty = [pscustomobject]@{ reviews = @([pscustomobject]@{ body = 'Evidence-Harness-Review:   ' }) }
            $okText = Get-PullRequestAnnotationText -Payload $ok
            $emptyText = Get-PullRequestAnnotationText -Payload $empty
            (Find-PullRequestAnnotation -Marker 'Evidence-Harness-Review' -Body '' -CommentText $okText).Present | Should -BeTrue
            (Find-PullRequestAnnotation -Marker 'Evidence-Harness-Review' -Body '' -CommentText $emptyText).Present | Should -BeFalse
        }
    }
}
