# `Set-GhOutputEncoding`: forcing this process's own [Console]::OutputEncoding to UTF-8 before
# reading a native child process's captured stdout/stderr (gh, git, bash all write UTF-8; this
# process must decode it as UTF-8 too, regardless of the host's console codepage).
#
# Split out of scripts/lib/proc.ps1: that file mixed three unrelated domains -
# gh-output encoding, TCP-port probing, and Win32/POSIX process-tree walking - under one name,
# at 71 call sites that each pulled in all three to use one. This file carries only the
# encoding concern; scripts/lib/ports.ps1 and scripts/lib/process-tree.ps1 carry the other two.
# Same "moves, not copies" precedent as the gh CLI layer (scripts/lib/gh.ps1).
#
# Dot-sourced: . "$PSScriptRoot/lib/gh-encoding.ps1"

# PowerShell decodes a native child process's captured stdout/stderr through
# [Console]::OutputEncoding, not through whatever encoding the child actually wrote in. `gh`,
# `git`, and `bash` in this project always write UTF-8; on a host whose console codepage is
# not UTF-8 (437, 866, 1252 reproduced; also GitHub Actions windows-latest's default before it
# is set explicitly) that decode step silently mangles Cyrillic before the calling code ever
# sees it (the old claim script's holder detection; pr-hygiene.tests.ps1's step marker).
# Forcing the console's OUTPUT decode to UTF-8 is not a workaround for gh/git/bash - it is a fix
# for how this process reads them.
#
# This exact code used to live, word for word, in six places under two names:
# `Set-GhOutputEncoding` in the old claim script, review-independence-check.ps1,
# publish-independent-approve-check.ps1, gh-reviewer.ps1, merge-pr.ps1, and
# `Set-TestConsoleOutputEncoding` in scripts/tests/_harness.ps1 (sourced by every
# *.tests.ps1). The copies were identical debt, removed with the same principle applied to
# `Register-LegacyCodePagesIfNeeded`: it moved to scripts/lib/proc.ps1, a single definition,
# not a seventh copy, and then again into this file, its cohesive home.
# Kept the name `Set-GhOutputEncoding` - five of the six original copies already used it;
# `_harness.ps1` calls this same function under this same name.
function Set-GhOutputEncoding {
    try {
        [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
    }
    catch {
        # Swallowing this would silently reintroduce the exact bug it exists to prevent: gh/git/
        # bash output with Cyrillic content would go on decoding through whatever the host's
        # default happens to be, and Cyrillic holder detection would quietly break again on the
        # right host. The codepage 866/437 proof for THIS call site (_harness.ps1's own
        # top-of-file call) is scripts/tests/harness-codepage.tests.ps1 - that file, not this
        # comment, is the live guard. Fail loudly instead (skill dev-process 1.4: missing
        # capability is a failure, not a skip).
        throw "Could not set [Console]::OutputEncoding to UTF-8 ($($_.Exception.Message)). Without this, native child process output (gh/git/bash) with Cyrillic content can decode incorrectly on this host."
    }
}
