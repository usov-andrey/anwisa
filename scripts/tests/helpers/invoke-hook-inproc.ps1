# In-process runner for PreToolUse/Stop hooks under test.
#
# Why: the hook self-tests used to start one `pwsh` (via cmd.exe on Windows) per case - 50 to
# 135 per file - and on the CI runner that process start alone was ~1.4 s a case, which made
# stop-guard / deny-main-checkout-writes the
# slowest infra-test files. A hook is a plain script: JSON on stdin, decision on stdout/stderr,
# an exit code. This helper runs the SAME hook source in a fresh runspace of the current
# process and hands back the same {ExitCode, Stdout, Stderr} triple, so every assertion of the
# file stays exactly as it was.
#
# What is deliberately NOT identical to a real child process, and is therefore still covered by
# a handful of real-process cases per file (the callers keep `Invoke-HookProcess` for them):
#   - the BOM / code page contract of the child's own stdin and stdout: the two
#     `[Console]::InputEncoding/OutputEncoding =` lines are removed from the hook text, because
#     assigning either one makes .NET drop the redirected Console.In/Out this runner installs;
#   - `$PSScriptRoot` is substituted with the hook's directory (a runspace has no script file);
#   - `exit N` is captured by a tiny PSHost instead of ending a process.
# Nothing else of the hook is rewritten, and an unparsable rewrite fails loudly, never silently
# allows.

if (-not ('InprocHookHost' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Collections.ObjectModel;
using System.Globalization;
using System.Management.Automation;
using System.Management.Automation.Host;
using System.Security;
using System.Text;

public class InprocHookUi : PSHostUserInterface
{
    public StringBuilder Text = new StringBuilder();
    public override PSHostRawUserInterface RawUI { get { return null; } }
    public override string ReadLine() { return string.Empty; }
    public override SecureString ReadLineAsSecureString() { return new SecureString(); }
    public override void Write(string value) { Text.Append(value); }
    public override void Write(ConsoleColor foregroundColor, ConsoleColor backgroundColor, string value) { Text.Append(value); }
    public override void WriteLine(string value) { Text.Append(value).Append('\n'); }
    public override void WriteErrorLine(string value) { }
    public override void WriteDebugLine(string message) { }
    public override void WriteProgress(long sourceId, ProgressRecord record) { }
    public override void WriteVerboseLine(string message) { }
    public override void WriteWarningLine(string message) { }
    public override Dictionary<string, PSObject> Prompt(string caption, string message, Collection<FieldDescription> descriptions) { return new Dictionary<string, PSObject>(); }
    public override PSCredential PromptForCredential(string caption, string message, string userName, string targetName) { return null; }
    public override PSCredential PromptForCredential(string caption, string message, string userName, string targetName, PSCredentialTypes allowedCredentialTypes, PSCredentialUIOptions options) { return null; }
    public override int PromptForChoice(string caption, string message, Collection<ChoiceDescription> choices, int defaultChoice) { return defaultChoice; }
}

public class InprocHookHost : PSHost
{
    public int ExitCode = 0;
    public InprocHookUi HostUi = new InprocHookUi();
    private readonly Guid _id = Guid.NewGuid();
    public override string Name { get { return "InprocHookHost"; } }
    public override Version Version { get { return new Version(1, 0); } }
    public override Guid InstanceId { get { return _id; } }
    public override PSHostUserInterface UI { get { return HostUi; } }
    public override CultureInfo CurrentCulture { get { return CultureInfo.InvariantCulture; } }
    public override CultureInfo CurrentUICulture { get { return CultureInfo.InvariantCulture; } }
    public override void SetShouldExit(int exitCode) { ExitCode = exitCode; }
    public override void EnterNestedPrompt() { }
    public override void ExitNestedPrompt() { }
    public override void NotifyBeginApplication() { }
    public override void NotifyEndApplication() { }
}
'@
}

$script:InprocHookSources = @{}

function Get-InprocHookSource([string]$HookPath) {
    if (-not $script:InprocHookSources.ContainsKey($HookPath)) {
        $text = [System.IO.File]::ReadAllText($HookPath, [System.Text.UTF8Encoding]::new($false))
        $text = [regex]::Replace($text, '(?m)^[ \t]*try \{ \[Console\]::(?:Input|Output)Encoding\s*=[^\r\n]*\}\s*catch \{\s*\}[ \t]*\r?$', '')
        $text = [regex]::Replace($text, '\$PSScriptRoot\b', '$InprocHookRoot')
        $script:InprocHookSources[$HookPath] = $text
    }
    return $script:InprocHookSources[$HookPath]
}

# Same result shape as the per-file Invoke-ProcessWithStdin: ExitCode, Stdout, Stderr.
function Invoke-HookInProcess {
    param(
        [Parameter(Mandatory = $true)][string]$HookPath,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$StdinText,
        [hashtable]$Environment = @{}
    )
    $source = Get-InprocHookSource $HookPath
    $stdoutWriter = [System.IO.StringWriter]::new()
    $stderrWriter = [System.IO.StringWriter]::new()
    $savedIn = [Console]::In
    $savedOut = [Console]::Out
    $savedErr = [Console]::Error
    $savedEnv = @{}
    foreach ($key in $Environment.Keys) {
        $savedEnv[$key] = [Environment]::GetEnvironmentVariable($key)
        [Environment]::SetEnvironmentVariable($key, $Environment[$key])
    }
    $hookHost = [InprocHookHost]::new()
    $runspace = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace($hookHost)
    $runspace.Open()
    $ps = [powershell]::Create()
    $ps.Runspace = $runspace
    $exitCode = $null
    $pipelineOutput = @()
    try {
        [Console]::SetIn([System.IO.StringReader]::new($StdinText))
        [Console]::SetOut($stdoutWriter)
        [Console]::SetError($stderrWriter)
        $runspace.SessionStateProxy.SetVariable('InprocHookRoot', (Split-Path -Parent $HookPath))
        $null = $ps.AddScript($source)
        try {
            $pipelineOutput = @($ps.Invoke())
            $exitCode = $hookHost.ExitCode
        }
        catch {
            # A terminating error escaping the hook is what `pwsh -File` reports as exit 1.
            $stderrWriter.Write($_.Exception.Message)
            $exitCode = 1
        }
        foreach ($errorRecord in $ps.Streams.Error) {
            $stderrWriter.Write(([string]$errorRecord))
        }
    }
    finally {
        [Console]::SetIn($savedIn)
        [Console]::SetOut($savedOut)
        [Console]::SetError($savedErr)
        foreach ($key in $savedEnv.Keys) {
            [Environment]::SetEnvironmentVariable($key, $savedEnv[$key])
        }
        $ps.Dispose()
        $runspace.Dispose()
    }
    $stdout = $stdoutWriter.ToString() + $hookHost.HostUi.Text.ToString()
    if ($pipelineOutput.Count -gt 0) { $stdout += (($pipelineOutput | Out-String).TrimEnd("`r", "`n")) }
    return [pscustomobject]@{ ExitCode = [int]$exitCode; Stdout = $stdout; Stderr = $stderrWriter.ToString() }
}
