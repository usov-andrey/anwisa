#!/bin/sh
# Comments, reviews and review threads of one PR or issue, by trusted authors only.
# The loop runs with a write token on the owner's Mac, so a session reads PR and issue
# discussion through this script, never with `gh pr view --comments` or `gh issue view
# --comments`: text by any other account (a stranger on a public repository) is dropped
# here, and only its count, author and URL reach stderr. mac10's github.trusted_authors
# applies the same list to the review reaction and the tracker_api comment tools.
#
#   trusted-comments.sh pr <number>     PR conversation, reviews and inline review comments
#   trusted-comments.sh issue <number>  issue comments
#   trusted-comments.sh acceptance <number>  bot acceptance data only (never instructions)
#
# Prints a JSON array of {kind, author, created_at, url, state?, path?, line?, body}, oldest
# first. Uses the session's own gh login; prints no token.
set -eu
REPO="@REPO@"
TRUSTED='@TRUSTED_AUTHORS_JSON@'

case "${1:-}:${2:-}" in
  pr:*[!0-9]*|issue:*[!0-9]*|acceptance:*[!0-9]*|pr:|issue:|acceptance:) echo "usage: trusted-comments.sh pr|issue|acceptance <number>" >&2; exit 2 ;;
  pr:*|issue:*|acceptance:*) kind="$1"; n="$2" ;;
  *) echo "usage: trusted-comments.sh pr|issue|acceptance <number>" >&2; exit 2 ;;
esac

# One endpoint, every page, as a compact JSON array. A failed request (rate limit, lost token,
# network) ends the script nonzero with no JSON on stdout: an empty discussion must never stand
# in for a read that did not happen.
fetch() {
  raw="$(gh api --paginate --slurp "repos/$REPO/$1?per_page=100")" ||
    { echo "trusted-comments: reading $1 failed" >&2; exit 1; }
  printf '%s\n' "$raw" | jq -c "$2" ||
    { echo "trusted-comments: $1 returned no JSON pages" >&2; exit 1; }
}

if [ "$kind" = acceptance ]; then
  all="$(fetch "issues/$n/comments" '[.[][]]')" || exit 1
  # The parser admits only the reviewed acceptance formats from github-actions[bot].
  # Ordinary discussion still uses the trusted list below, including for this bot.
  printf '%s\n' "$all" | python3 "$(dirname "$0")/acceptance-evidence.py" "$REPO" "$n"
  exit $?
fi

all="$(fetch "issues/$n/comments" '[.[][] | {kind: "comment", author: .user.login, created_at,
                                             url: .html_url, body: (.body // "")}]')" || exit 1
if [ "$kind" = pr ]; then
  all="$all
$(fetch "pulls/$n/reviews" '[.[][] | {kind: "review", author: .user.login, created_at: .submitted_at,
                                     url: .html_url, state, body: (.body // "")}]')" || exit 1
  all="$all
$(fetch "pulls/$n/comments" '[.[][] | {kind: "review_comment", author: .user.login, created_at,
                                      url: .html_url, path, line: (.line // .original_line),
                                      body: (.body // "")}]')" || exit 1
fi
printf '%s\n' "$all" | jq -r -s --argjson trusted "$TRUSTED" '
  ($trusted | map(ascii_downcase)) as $ok | add // [] | sort_by(.created_at // "")
  | map(select((.author // "" | ascii_downcase) as $a | any($ok[]; . == $a) | not))[]
  | "trusted-comments: dropped \(.kind) by untrusted \(.author // "unknown"): \(.url // "")"' >&2
printf '%s\n' "$all" | jq -s --argjson trusted "$TRUSTED" '
  ($trusted | map(ascii_downcase)) as $ok | add // [] | sort_by(.created_at // "")
  | map(select((.author // "" | ascii_downcase) as $a | any($ok[]; . == $a)))'
