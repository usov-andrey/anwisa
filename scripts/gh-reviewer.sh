#!/bin/sh
# The pre-PowerShell boundary for gh-reviewer.ps1: startup protection + one retry.
set -eu
scripts="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
exec python3 -B "$scripts/anwisa/mac/pwsh-startup.py" --reviewer "$@"
