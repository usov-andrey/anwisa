# Dumps the raw bytes this process received on stdin as an uppercase hex string, with no
# interpretation or decoding of any kind.
#
# Why this exists (regression for a BOM defect class found earlier). That
# investigation proved that merely ACCESSING $proc.StandardInput - the StreamWriter .NET's
# Process class builds around a redirected child stdin pipe - silently injects a UTF-8 BOM
# (EF BB BF) ahead of the real payload on Windows PowerShell 5.1, discovered by instrumenting a
# child exactly like this one to dump the RAW bytes it received via
# [Console]::OpenStandardInput() rather than the char-based [Console]::In (which would already
# have had the BOM stripped/decoded away by the time this script saw it, hiding the defect).
# This script is that same instrumentation, kept as a small standalone fixture so
# deny-main-checkout-writes.tests.ps1 can point Invoke-ProcessWithStdin's new macOS/Linux branch
# at it and prove - by measuring actual bytes on the wire, not by trusting the .NET API surface
# - that the direct $psi.StandardInputEncoding path introduced for macOS/Linux delivers a payload with
# no extra preamble on pwsh 7, the only engine that ever runs this file on macOS/Linux.
#
# [Console]::OpenStandardInput() rather than [Console]::In: the former is the raw byte stream
# straight off the OS pipe, before any Console text-encoding/decoding touches it. The latter is
# a TextReader that would already have consumed and hidden a leading BOM (that is literally what
# a BOM is for), which is exactly the layer that investigation had to bypass to see the bug.

$stdin = [Console]::OpenStandardInput()
$buffer = New-Object System.IO.MemoryStream
$stdin.CopyTo($buffer)
$bytes = $buffer.ToArray()

$hex = [BitConverter]::ToString($bytes).Replace("-", "")
[Console]::Out.Write($hex)
