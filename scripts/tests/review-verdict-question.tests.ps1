# The review "question" verdict marker in scripts/lib/review-verdict.ps1.
BeforeAll {
    . "$PSScriptRoot/../lib/review-verdict.ps1"
    function script:New-Rev($state, $body, $id, $login = 'reviewer-login') {
        [pscustomobject]@{ id = $id; state = $state; body = $body; commit_id = 'head1'; submitted_at = "2026-09-29T10:0$id:00Z"; user = [pscustomobject]@{ login = $login } }
    }
}

Describe 'review question marker' {
    It 'round-trips through Add-/Get-ReviewQuestionIssue' {
        $b = Add-ReviewQuestionMarker -Body 'text' -IssueNumber 1400
        $b | Should -Match '(?m)^review-question: 1400$'
        Get-ReviewQuestionIssue -Body $b | Should -Be 1400
        Test-ReviewQuestionMarker -Body $b | Should -BeTrue
    }
    It 'free text and a non-positive number are not a question' {
        Get-ReviewQuestionIssue -Body 'this is a review-question: about #5 inline' | Should -BeNullOrEmpty
        Test-ReviewQuestionMarker -Body '' | Should -BeFalse
        { New-ReviewQuestionMarker -IssueNumber 0 } | Should -Throw
    }
    It 'a question is not a decisive verdict and not a ci-only marker' {
        $b = Add-ReviewQuestionMarker -Body 'q' -IssueNumber 7
        Test-CiOnlyPendingMarker -Body $b | Should -BeFalse
        $rv = @((New-Rev 'COMMENTED' $b 1))
        @(Get-LatestDecisiveReviewAtHead -ReviewsData $rv -HeadSha 'head1' -ExpectedLogin 'reviewer-login').Count | Should -Be 0
        Test-ApprovalStandsAtHead -ReviewsData $rv -HeadSha 'head1' -ExpectedLogin 'reviewer-login' | Should -BeFalse
    }
    It 'Get-ReviewQuestionsAtHead finds only the reviewer''s COMMENTED questions at head' {
        $q = Add-ReviewQuestionMarker -Body 'q' -IssueNumber 7
        $rv = @((New-Rev 'COMMENTED' $q 1), (New-Rev 'COMMENTED' $q 2 'someone'), (New-Rev 'APPROVED' $q 3), (New-Rev 'COMMENTED' 'plain' 4))
        @(Get-ReviewQuestionsAtHead -ReviewsData $rv -HeadSha 'head1' -ExpectedLogin 'reviewer-login').Count | Should -Be 1
        @(Get-ReviewQuestionsAtHead -ReviewsData $rv -HeadSha 'other' -ExpectedLogin 'reviewer-login').Count | Should -Be 0
    }
}
