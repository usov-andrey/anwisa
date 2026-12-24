#!/bin/bash
# Optional issue reports; cleanup is owned by watchdog.sh, never duplicated here.
set -u
DIR="$(cd "$(dirname "$0")" && pwd)"
@HOOK_WATCHDOG_EXTRA@
[ -x "$DIR/runs-sync.sh" ] && "$DIR/runs-sync.sh"
exit 0
