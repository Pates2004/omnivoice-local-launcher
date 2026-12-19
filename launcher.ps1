[CmdletBinding()]
param(
    [ValidateSet("Auto", "System", "Portable")]
    [string]$Mode = "Auto",
    [ValidateSet("Auto", "CUDA", "ROCm", "XPU", "CPU")]
    [string]$Backend = "Auto",
    [ValidateRange(1, 3600)]
    [int]$ProbeTimeoutSeconds = 300,
    [ValidateRange(1, 300)]
    [int]$DiscoveryTimeoutSeconds = 10,
    [switch]$NoBrowser,
    [switch]$BootstrapOnly,
    [switch]$InstallOnly,
    [switch]$SelfTest,
    [switch]$HardwareOnly
)

$ModeWasExplicit = $PSBoundParameters.ContainsKey("Mode")
$BackendWasExplicit = $PSBoundParameters.ContainsKey("Backend")

Set-StrictMode -Version 2.0
$ErrorActionPreference = "Stop"

$ProjectRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$PortableDir = Join-Path $ProjectRoot "env"
$VenvDir = Join-Path $ProjectRoot "venv"
$WorkDir = Join-Path $ProjectRoot ".launcher"
$ModeFile = Join-Path $WorkDir "python-mode.txt"
$BackendMatrixPath = Join-Path $ProjectRoot "installer_backends.json"
$RuntimeRequirementsPath = Join-Path $ProjectRoot "requirements-launcher.txt"
$PythonVersion = "3.12.10"
$PythonArchiveUrl = "https://api.nuget.org/v3-flatcontainer/python/$PythonVersion/python.$PythonVersion.nupkg"
$PythonArchiveSha256 = "0EB85C2DFCCCCF1B17352DE4C397F69194035B7D37149EACC16F1147D93DE3B8"
$LauncherRevision = 8
$script:LastRuntimeError = ""
$script:SelectedAdapterName = ''
$script:SelectedRuntimeChoice = $null
$script:ValidatedAccelerator = $null

function Write-Step {
    param([string]$Message)
    Write-Host "[INFO] $Message" -ForegroundColor Cyan
}

function Write-WarningMessage {
    param([string]$Message)
    Write-Host "[WARNING] $Message" -ForegroundColor Yellow
}

function Show-LauncherConsole { }

function Assert-ProjectChildPath {
    param([string]$Path)
    $root = [IO.Path]::GetFullPath($ProjectRoot).TrimEnd('\')
    $target = [IO.Path]::GetFullPath($Path).TrimEnd('\')
    if ($target -eq $root -or -not $target.StartsWith(
        $root + '\', [StringComparison]::OrdinalIgnoreCase
    )) {
        throw "Refusing to modify a directory outside OmniVoice: $target"
    }
    $current = $target
    while ($current -ne $root) {
        try { $item = Get-Item -LiteralPath $current -Force -ErrorAction Stop }
        catch [System.Management.Automation.ItemNotFoundException] { $item = $null }
        if ($null -ne $item) { Assert-LauncherNonRedirectingEntry $current $item.Attributes }
        $current = [IO.Path]::GetDirectoryName($current)
    }
    return $target
}

function Get-LauncherReparseTag {
    param([string]$Path)
    if (-not ('LauncherReparseMetadata' -as [type])) {
        Add-Type -TypeDefinition @"
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;
public static class LauncherReparseMetadata {
    [StructLayout(LayoutKind.Sequential)]
    private struct AttributeTagInfo {
        public uint Attributes;
        public uint Tag;
    }
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern SafeFileHandle CreateFile(
        string path, uint access, uint share, IntPtr security,
        uint creation, uint flags, IntPtr template);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetFileInformationByHandleEx(
        SafeFileHandle handle, int infoClass, out AttributeTagInfo info, uint size);
    public static uint GetTag(string path) {
        using (SafeFileHandle handle = CreateFile(
            path, 0, 7, IntPtr.Zero, 3, 0x02200000, IntPtr.Zero)) {
            if (handle.IsInvalid) { throw new Win32Exception(Marshal.GetLastWin32Error()); }
            AttributeTagInfo info;
            if (!GetFileInformationByHandleEx(handle, 9, out info, 8)) {
                throw new Win32Exception(Marshal.GetLastWin32Error());
            }
            return info.Tag;
        }
    }
}
"@
    }
    # Read metadata on the reparse point itself, never its destination.
    return [LauncherReparseMetadata]::GetTag($Path)
}

function Assert-LauncherNonRedirectingEntry {
    param([string]$Path, [IO.FileAttributes]$Attributes)
    if ($Attributes -band [IO.FileAttributes]::ReparsePoint) {
        $tag = Get-LauncherReparseTag $Path
        # NAME_SURROGATE identifies path redirection (symlinks/junctions).
        # Cloud placeholders without this bit do not redirect the path.
        if ($tag -band 0x20000000) { throw (New-UnsafeLauncherPathError $Path) }
    }
}

function New-UnsafeLauncherPathError {
    param([string]$Path)
    $failure = New-Object InvalidOperationException("Managed runtime paths cannot contain links/junctions: $Path. / Katalogi srodowiska nie moga zawierac dowiazan ani punktow polaczen.")
    $failure.Data['LauncherUnsafePath'] = $true
    return $failure
}

function Test-UnsafeLauncherPathError {
    param([Exception]$Exception)
    while ($null -ne $Exception) {
        if ($Exception.Data['LauncherUnsafePath']) { return $true }
        $Exception = $Exception.InnerException
    }
    return $false
}

function Remove-LauncherDirectory {
    param([string]$Path)
    $target = Assert-ProjectChildPath $Path
    if (-not (Test-Path -LiteralPath $target)) { return }
    # Windows PowerShell recursive deletion can traverse directory junctions.
    # Inspect the entire tree before deleting anything; never follow a link.
    $pending = New-Object 'Collections.Generic.Stack[string]'
    $pending.Push($target)
    while ($pending.Count -gt 0) {
        foreach ($entry in [IO.Directory]::EnumerateFileSystemEntries($pending.Pop())) {
            $attributes = [IO.File]::GetAttributes($entry)
            Assert-LauncherNonRedirectingEntry $entry $attributes
            if ($attributes -band [IO.FileAttributes]::Directory) { $pending.Push($entry) }
        }
    }
    Remove-Item -LiteralPath $target -Recurse -Force
}


function Enter-LauncherLock {
    $lockPath = Assert-ProjectChildPath (Join-Path $WorkDir 'runtime.lock')
    New-Item -ItemType Directory -Path $WorkDir -Force | Out-Null
    try {
        return [IO.File]::Open($lockPath, [IO.FileMode]::OpenOrCreate,
            [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
    }
    catch [IO.IOException] {
        if (($_.Exception.HResult -band 0xFFFF) -in @(32, 33)) {
            throw 'Another OmniVoice launcher is preparing this project or running its web interface. Close the existing launcher before retrying. / Inny launcher OmniVoice przygotowuje ten projekt lub uruchomil interfejs WWW. Zamknij poprzedni launcher przed ponowna proba.'
        }
        throw
    }
}

function Test-RuntimeInUseError {
    param([Exception]$Exception)
    while ($null -ne $Exception) {
        if ($Exception.Data['OmniSonicRuntimeInUse']) { return $true }
        $Exception = $Exception.InnerException
    }
    return $false
}

function Assert-RuntimeNotInUse {
    param([string[]]$EnvironmentRoots)
    $roots = @($EnvironmentRoots | ForEach-Object {
        (Assert-ProjectChildPath $_).TrimEnd('\')
    })
    foreach ($process in @(Get-CimInstance Win32_Process -ErrorAction Stop)) {
        $candidates = @([string]$process.ExecutablePath)
        $commandLine = [string]$process.CommandLine
        if ($commandLine -match '^\s*"([^"\r\n]+)"(?:\s|$)') {
            $candidates += $Matches[1]
        }
        elseif ($commandLine -match '^\s*([^\s"]+)(?:\s|$)') {
            $candidates += $Matches[1]
        }
        foreach ($candidate in $candidates) {
            if ($candidate -notmatch '^(?:[A-Za-z]:[\\/]|\\\\)') { continue }
            try { $executable = [IO.Path]::GetFullPath($candidate) }
            catch { continue }
            foreach ($root in $roots) {
                if ($executable.StartsWith($root + '\', [StringComparison]::OrdinalIgnoreCase)) {
                    $message = "Close the program using this OmniVoice environment before repairing or switching it (PID $($process.ProcessId)): $root. / Zamknij program korzystajacy z tego srodowiska OmniVoice przed jego naprawa lub zmiana."
                    $failure = New-Object InvalidOperationException($message)
                    $failure.Data['OmniSonicRuntimeInUse'] = $true
                    throw $failure
                }
            }
        }
    }
}

function Invoke-WithIsolatedPythonEnvironment {
    param([scriptblock]$Action)
    # Interpreter flags do not sanitize variables inherited by build/model
    # subprocesses. Limit this to Python paths/startup; preserve proxy, TLS,
    # pip repository/policy, accelerator, and application settings.
    $names = @('PYTHONHOME', 'PYTHONPATH', 'PYTHONUSERBASE', 'PYTHONSTARTUP',
        'PYTHONINSPECT', 'PYTHONPLATLIBDIR', 'PYTHONPYCACHEPREFIX', 'PYTHONNOUSERSITE')
    $previous = @{}
    foreach ($name in $names) {
        $previous[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
    }
    try {
        foreach ($name in $names) { [Environment]::SetEnvironmentVariable($name, $null, 'Process') }
        [Environment]::SetEnvironmentVariable('PYTHONNOUSERSITE', '1', 'Process')
        & $Action
    }
    finally {
        foreach ($name in $names) { [Environment]::SetEnvironmentVariable($name, $previous[$name], 'Process') }
    }
}

function Invoke-TimedPythonProbe {
    param(
        [string]$Python, [string[]]$Arguments, [string]$Phase,
        [ValidateRange(1, 3600)][int]$TimeoutSeconds = 300
    )
    if (-not ('LauncherProbeProcess' -as [type])) {
        Add-Type -TypeDefinition @"
using System;
using System.ComponentModel;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32.SafeHandles;
public static class LauncherProbeProcess {
    [StructLayout(LayoutKind.Sequential)]
    private struct SecurityAttributes {
        public int Length;
        public IntPtr Descriptor;
        [MarshalAs(UnmanagedType.Bool)] public bool Inherit;
    }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct StartupInfo {
        public int Size;
        public string Reserved, Desktop, Title;
        public uint X, Y, XSize, YSize, XChars, YChars, Fill, Flags;
        public ushort Show, ReservedSize;
        public IntPtr ReservedPointer, Input, Output, Error;
    }
    [StructLayout(LayoutKind.Sequential)]
    private struct ProcessInformation {
        public IntPtr Process, Thread;
        public uint ProcessId, ThreadId;
    }
    [StructLayout(LayoutKind.Sequential)]
    private struct BasicLimit {
        public long ProcessTime, JobTime;
        public uint Flags;
        public UIntPtr MinimumWorkingSet, MaximumWorkingSet;
        public uint ActiveProcesses;
        public UIntPtr Affinity;
        public uint Priority, Scheduling;
    }
    [StructLayout(LayoutKind.Sequential)]
    private struct IoCounters { public ulong A, B, C, D, E, F; }
    [StructLayout(LayoutKind.Sequential)]
    private struct ExtendedLimit {
        public BasicLimit Basic;
        public IoCounters Io;
        public UIntPtr ProcessMemory, JobMemory, PeakProcess, PeakJob;
    }
    public sealed class Result {
        public int ExitCode;
        public uint ProcessId;
        public bool TimedOut;
    }
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr CreateJobObject(IntPtr attributes, string name);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool SetInformationJobObject(IntPtr job, int kind, ref ExtendedLimit data, uint size);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool TerminateJobObject(IntPtr job, uint code);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool CreateProcess(
        string application, StringBuilder command, IntPtr processAttributes,
        IntPtr threadAttributes, bool inheritHandles, uint flags, IntPtr environment,
        string directory, ref StartupInfo startup, out ProcessInformation info);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern SafeFileHandle CreateFile(
        string path, uint access, uint share, ref SecurityAttributes attributes,
        uint creation, uint flags, IntPtr template);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern uint ResumeThread(IntPtr thread);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern uint WaitForSingleObject(IntPtr handle, uint milliseconds);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetExitCodeProcess(IntPtr process, out uint code);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool TerminateProcess(IntPtr process, uint code);
    [DllImport("kernel32.dll")]
    private static extern bool CloseHandle(IntPtr handle);
    private static Win32Exception Failure(string phase) {
        return new Win32Exception(Marshal.GetLastWin32Error(), phase);
    }
    public static string QuoteArgument(string value) {
        StringBuilder quoted = new StringBuilder("\"");
        int slashes = 0;
        foreach (char c in value) {
            if (c == '\\') { slashes++; continue; }
            if (c == '"') { quoted.Append('\\', slashes * 2 + 1); quoted.Append(c); }
            else { quoted.Append('\\', slashes); quoted.Append(c); }
            slashes = 0;
        }
        quoted.Append('\\', slashes * 2);
        return quoted.Append('"').ToString();
    }
    private static string CommandLine(ref string application, string[] arguments) {
        string extension = Path.GetExtension(application);
        if (extension.Equals(".cmd", StringComparison.OrdinalIgnoreCase) ||
            extension.Equals(".bat", StringComparison.OrdinalIgnoreCase)) {
            // Legacy command shims are supported only when every argument can
            // remain one literal quoted CMD token. Never escape arbitrary code.
            char[] unsafeChars = { '"', '%', '!', '^', '\r', '\n', '\0' };
            if (application.IndexOfAny(unsafeChars) >= 0) {
                throw new ArgumentException("Unsupported characters in a Python command shim path.");
            }
            StringBuilder script = new StringBuilder("\"").Append(application).Append('"');
            foreach (string argument in arguments) {
                if (argument.IndexOfAny(unsafeChars) >= 0) {
                    throw new ArgumentException("Unsupported characters in Python command shim arguments.");
                }
                script.Append(" \"").Append(argument).Append('"');
            }
            application = Environment.GetEnvironmentVariable("ComSpec");
            if (String.IsNullOrEmpty(application) || !Path.IsPathRooted(application)) {
                throw new ArgumentException("A valid ComSpec is required for a Python command shim.");
            }
            return QuoteArgument(application) + " /d /s /v:off /c \"" + script + "\"";
        }
        StringBuilder command = new StringBuilder(QuoteArgument(application));
        foreach (string argument in arguments) { command.Append(' ').Append(QuoteArgument(argument)); }
        return command.ToString();
    }
    public static Result Run(
        string application, string[] arguments, string directory,
        string outputPath, string errorPath, int timeoutMilliseconds) {
        StringBuilder command = new StringBuilder(CommandLine(ref application, arguments));
        IntPtr job = CreateJobObject(IntPtr.Zero, null);
        if (job == IntPtr.Zero) { throw Failure("Could not create the owned probe job."); }
        ProcessInformation process = new ProcessInformation();
        bool assigned = false;
        try {
            ExtendedLimit limits = new ExtendedLimit();
            limits.Basic.Flags = 0x2000; // KILL_ON_JOB_CLOSE; job handle is not inheritable.
            if (!SetInformationJobObject(job, 9, ref limits, (uint)Marshal.SizeOf(limits))) {
                throw Failure("Could not configure the owned probe job.");
            }
            SecurityAttributes inherit = new SecurityAttributes();
            inherit.Length = Marshal.SizeOf(inherit);
            inherit.Inherit = true;
            using (SafeFileHandle output = CreateFile(outputPath, 0x40000000, 3, ref inherit, 1, 0x80, IntPtr.Zero))
            using (SafeFileHandle error = CreateFile(errorPath, 0x40000000, 3, ref inherit, 1, 0x80, IntPtr.Zero))
            using (SafeFileHandle input = CreateFile("NUL", 0x80000000, 3, ref inherit, 3, 0x80, IntPtr.Zero)) {
                if (output.IsInvalid || error.IsInvalid || input.IsInvalid) {
                    throw Failure("Could not open private probe streams.");
                }
                StartupInfo startup = new StartupInfo();
                startup.Size = Marshal.SizeOf(startup);
                startup.Flags = 0x100; // USESTDHANDLES
                startup.Input = input.DangerousGetHandle();
                startup.Output = output.DangerousGetHandle();
                startup.Error = error.DangerousGetHandle();
                // Suspend before first instruction, assign ownership, then resume.
                if (!CreateProcess(application, command, IntPtr.Zero, IntPtr.Zero,
                    true, 0x08000004, IntPtr.Zero, directory, ref startup, out process)) {
                    throw Failure("Could not create the read-only probe process.");
                }
                if (!AssignProcessToJobObject(job, process.Process)) {
                    throw Failure("Could not assign the suspended probe to its owned job; refusing an unprotected probe.");
                }
                assigned = true;
                if (ResumeThread(process.Thread) == UInt32.MaxValue) {
                    throw Failure("Could not resume the owned probe.");
                }
                uint wait = WaitForSingleObject(process.Process, (uint)timeoutMilliseconds);
                Result result = new Result();
                result.ProcessId = process.ProcessId;
                result.TimedOut = wait == 258;
                if (result.TimedOut) {
                    if (!TerminateJobObject(job, 124)) { throw Failure("Could not terminate the timed-out owned probe job."); }
                    WaitForSingleObject(process.Process, 5000);
                } else if (wait != 0) { throw Failure("Could not wait for the owned probe."); }
                uint code;
                if (!GetExitCodeProcess(process.Process, out code)) { throw Failure("Could not read the probe exit status."); }
                result.ExitCode = unchecked((int)code);
                return result;
            }
        } finally {
            // On assignment failure this is still the exact held, suspended
            // process; never enumerate/kill unrelated Python processes by name.
            if (process.Process != IntPtr.Zero && !assigned) {
                TerminateProcess(process.Process, 125);
                WaitForSingleObject(process.Process, 5000);
            }
            CloseHandle(job);
            if (process.Thread != IntPtr.Zero) { CloseHandle(process.Thread); }
            if (process.Process != IntPtr.Zero) { CloseHandle(process.Process); }
        }
    }
}
"@
    }
    $probeRoot = Assert-ProjectChildPath (Join-Path $WorkDir 'probes')
    New-Item -ItemType Directory -Path $probeRoot -Force | Out-Null
    $probeId = [Guid]::NewGuid().ToString('N')
    $outputPath = Join-Path $probeRoot ($probeId + '.stdout.log')
    $errorPath = Join-Path $probeRoot ($probeId + '.stderr.log')
    $keepLogs = $false
    try {
        $result = Invoke-WithIsolatedPythonEnvironment {
            [LauncherProbeProcess]::Run($Python, $Arguments, $ProjectRoot,
                $outputPath, $errorPath, $TimeoutSeconds * 1000)
        }
        $output = [IO.File]::ReadAllText($outputPath, [Text.Encoding]::UTF8)
        $errors = [IO.File]::ReadAllText($errorPath, [Text.Encoding]::UTF8)
        $global:LASTEXITCODE = [int]$result.ExitCode
        if ($result.TimedOut) {
            $keepLogs = $true
            $failure = New-Object TimeoutException("$Phase timed out after $TimeoutSeconds seconds. The owned probe process tree was stopped. Logs: $outputPath ; $errorPath. / Przekroczono limit czasu kontroli; zatrzymano tylko jej procesy. Sprawdz podane logi.")
            $failure.Data['LauncherProbeTimeout'] = $true
            throw $failure
        }
        return [pscustomobject]@{
            ExitCode = [int]$result.ExitCode
            Output = @($output -split '\r?\n' | Where-Object { $_ -ne '' })
            Errors = @($errors -split '\r?\n' | Where-Object { $_ -ne '' })
        }
    }
    finally {
        if (-not $keepLogs) {
            foreach ($path in @($outputPath, $errorPath)) {
                try { if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force } }
                catch { Write-WarningMessage "Could not remove probe log: $path. $($_.Exception.Message)" }
            }
        }
    }
}

function Test-ProbeTimeoutError {
    param([Exception]$Exception)
    while ($null -ne $Exception) {
        if ($Exception.Data['LauncherProbeTimeout']) { return $true }
        $Exception = $Exception.InnerException
    }
    return $false
}

function New-PipConfigurationError {
    param([string]$Message)
    $failure = New-Object InvalidOperationException($Message)
    $failure.Data['LauncherPipConfiguration'] = $true
    return $failure
}

function Test-PipConfigurationError {
    param([Exception]$Exception)
    while ($null -ne $Exception) {
        if ($Exception.Data['LauncherPipConfiguration']) { return $true }
        $Exception = $Exception.InnerException
    }
    return $false
}

function Assert-PipRuntimeSettings {
    param([string]$Python, [string]$Command = 'install')
    # Parse only: pip's normal main parser can re-execute another interpreter.
    # Never invoke that dispatch path or expose configuration values here.
    $check = @'
import sys
try:
    from pip._internal.cli.main_parser import create_main_parser
    from pip._internal.commands import create_command
    from pip._internal.utils.virtualenv import running_under_virtualenv
except ImportError:
    raise SystemExit(92)
try:
    command_name = sys.argv[1]
    general, _ = create_main_parser().parse_args([])
    command = None if command_name.startswith('-') else create_command(command_name)
    options = general if command is None else command.parse_args([])[0]
    redirected = bool(getattr(general, 'python', None) or getattr(options, 'python', None))
    require_venv = bool(getattr(options, 'require_venv', False))
    missing_venv = command is not None and not command.ignore_require_venv and require_venv and not running_under_virtualenv()
    conflicts = []
    if command_name in ('install', 'wheel', 'download'):
        install, _ = create_command('install').parse_args([])
        fields = {'target': 'target_dir', 'prefix': 'prefix_path', 'root': 'root_path', 'user': 'use_user_site'}
        conflicts = [name for name, field in fields.items() if getattr(install, field, None)]
except BaseException:
    print('LAUNCHER_PIP_CONFIGURATION_INVALID')
    raise SystemExit(96)
if redirected:
    print('LAUNCHER_PIP_INTERPRETER')
    raise SystemExit(94)
if conflicts:
    print('LAUNCHER_PIP_DESTINATION:' + ','.join(conflicts))
    raise SystemExit(93)
if missing_venv:
    print('LAUNCHER_PIP_REQUIRES_VENV')
    raise SystemExit(95)
'@
    $previousErrorAction = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $global:LASTEXITCODE = -1
        $probe = Invoke-TimedPythonProbe $Python @('-I', '-X', 'utf8', '-c', $check, $Command) 'Pip configuration check' $ProbeTimeoutSeconds
        $output = @($probe.Output) + @($probe.Errors)
        $exitCode = $probe.ExitCode
    }
    finally { $ErrorActionPreference = $previousErrorAction }
    if ($exitCode -eq 0) { return }
    $lines = @($output | ForEach-Object { $_.ToString() })
    if ($exitCode -eq 94 -and $lines -contains 'LAUNCHER_PIP_INTERPRETER') {
        throw (New-PipConfigurationError "External pip settings select a different Python interpreter. Review PIP_PYTHON and pip.ini before retrying. The launcher did not run that interpreter. Ustawienia pip wskazuja innego Pythona; sprawdz PIP_PYTHON oraz pip.ini.")
    }
    if ($exitCode -eq 95 -and $lines -contains 'LAUNCHER_PIP_REQUIRES_VENV') {
        throw (New-PipConfigurationError "Pip policy requires a virtual environment, but the selected Python is standalone. Use -Mode System with a compatible installed Python, or review PIP_REQUIRE_VIRTUALENV / require-virtualenv with the person responsible for that policy. The launcher did not disable the policy. Zasady pip wymagaja venv; wybierz -Mode System ze zgodnym Pythonem systemowym albo uzgodnij zmiane tej zasady.")
    }
    if ($exitCode -eq 96 -and $lines -contains 'LAUNCHER_PIP_CONFIGURATION_INVALID') {
        throw (New-PipConfigurationError "Pip configuration could not be parsed. Review pip.ini and PIP_* settings before retrying; reinstalling the accelerator will not fix this configuration. Nie mozna odczytac konfiguracji pip; sprawdz pip.ini i ustawienia PIP_*.")
    }
    $conflicts = @($output | ForEach-Object { $_.ToString() } |
        Where-Object { $_ -match '^LAUNCHER_PIP_DESTINATION:(target|prefix|root|user)(,(target|prefix|root|user))*$' })
    if ($exitCode -eq 93 -and $conflicts.Count -eq 1) {
        $names = $conflicts[0].Substring('LAUNCHER_PIP_DESTINATION:'.Length)
        throw (New-PipConfigurationError "External pip settings redirect package installation ($names). Review PIP_TARGET, PIP_PREFIX, PIP_ROOT, PIP_USER and pip.ini before retrying. No packages were installed by this command. Zewnetrzne ustawienia pip zmieniaja katalog instalacji pakietow; sprawdz je przed ponowna proba.")
    }
    throw "Could not safely verify pip installation settings (exit code $exitCode). Review the runtime's pip configuration before retrying. Nie mozna bezpiecznie sprawdzic ustawien pip; sprawdz jego konfiguracje."
}

function Invoke-Checked {
    param([string]$FilePath, [string[]]$Arguments, [string]$Description)
    Write-Step $Description
    if ($Arguments.Count -ge 3 -and $Arguments[0] -eq '-m' -and $Arguments[1] -eq 'pip') {
        Assert-PipRuntimeSettings $FilePath $Arguments[2]
    }
    $readOnlyCheck = $Arguments.Count -gt 0 -and ($Arguments[0] -eq '-c' -or (
        $Arguments.Count -ge 3 -and $Arguments[0] -eq '-m' -and
        $Arguments[1] -eq 'pip' -and $Arguments[2] -eq 'check'))
    if ($readOnlyCheck) {
        $probe = Invoke-TimedPythonProbe $FilePath (@('-I', '-X', 'utf8') + $Arguments) $Description $ProbeTimeoutSeconds
        @($probe.Output) + @($probe.Errors) | Out-Host
    }
    else { Invoke-WithIsolatedPythonEnvironment { & $FilePath -I @Arguments | Out-Host } }
    if ($LASTEXITCODE -ne 0) {
        throw "$Description failed with exit code $LASTEXITCODE."
    }
}

function Get-BackendMatrix {
    if (-not (Test-Path -LiteralPath $BackendMatrixPath)) {
        throw "Backend matrix is missing: $BackendMatrixPath"
    }
    try {
        $matrix = Get-Content -LiteralPath $BackendMatrixPath -Raw -Encoding UTF8 |
            ConvertFrom-Json
    }
    catch {
        throw "Backend matrix is not valid JSON: $($_.Exception.Message)"
    }
    if ($matrix.schema_version -ne 1) {
        throw "Unsupported backend matrix schema: $($matrix.schema_version)"
    }
    foreach ($name in @("cuda", "cuda_legacy", "rocm", "xpu", "cpu")) {
        if ($null -eq $matrix.profiles.PSObject.Properties[$name]) {
            throw "Backend matrix does not define '$name'."
        }
    }
    return $matrix
}

function Get-BackendProfile {
    param([object]$Matrix, [string]$Name)
    $property = $Matrix.profiles.PSObject.Properties[$Name.ToLowerInvariant()]
    if ($null -eq $property) { throw "Unknown backend profile: $Name" }
    return $property.Value
}

function Get-StringSha256 {
    param([string]$Value)
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [Text.Encoding]::UTF8.GetBytes($Value)
        return ([BitConverter]::ToString($sha.ComputeHash($bytes))).Replace("-", "")
    }
    finally { $sha.Dispose() }
}

function Get-ProjectFingerprint {
    $parts = foreach ($relativePath in @(
        "pyproject.toml", "requirements-launcher.txt", "installer_backends.json", "installer_runtime.py"
    )) {
        $path = Join-Path $ProjectRoot $relativePath
        if (-not (Test-Path -LiteralPath $path)) {
            throw "Required installer input is missing: $relativePath"
        }
        "$relativePath=$((Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash)"
    }
    return Get-StringSha256 ($parts -join "|")
}

function Get-ProfileFingerprint {
    param([object]$Profile)
    return Get-StringSha256 ($Profile | ConvertTo-Json -Depth 8 -Compress)
}

function Get-VideoControllers {
    try {
        return @(Get-CimInstance Win32_VideoController -ErrorAction Stop |
            Select-Object Name, PNPDeviceID, DriverVersion, InstalledDisplayDrivers, ConfigManagerErrorCode)
    }
    catch {
        try {
            return @(Get-WmiObject Win32_VideoController -ErrorAction Stop |
                Select-Object Name, PNPDeviceID, DriverVersion, InstalledDisplayDrivers, ConfigManagerErrorCode)
        }
        catch {
            throw "Windows GPU inventory could not be read. No runtime was changed. / Nie mozna odczytac listy kart graficznych."
        }
    }
}

function Get-ProcessorName {
    try {
        return [string](Get-CimInstance Win32_Processor -ErrorAction Stop |
            Select-Object -First 1 -ExpandProperty Name)
    }
    catch {
        try {
            return [string](Get-WmiObject Win32_Processor -ErrorAction Stop |
                Select-Object -First 1 -ExpandProperty Name)
        }
        catch { return [Environment]::GetEnvironmentVariable("PROCESSOR_IDENTIFIER") }
    }
}

function ConvertTo-HardwareMatchName {
    param([string]$Name)
    # Driver names can include "(TM)", "(R)", real trademark characters, or
    # multiple spaces. Keep model tokens and vendor IDs intact.
    return (($Name -replace '\(\s*(?:TM|R)\s*\)|[\u2122\u00AE]', ' ') -replace '\s+', ' ').Trim()
}

function Test-HardwarePatterns {
    param([object[]]$Patterns, [string]$Name)
    foreach ($pattern in $Patterns) {
        if ($Name -match $pattern) { return $true }
    }
    return $false
}

function Get-LauncherProperty {
    param([object]$Object, [string]$Key)
    if ($null -eq $Object) { return $null }
    $property = $Object.PSObject.Properties[$Key]
    if ($property) { return $property.Value }
    return $null
}

function Get-HardwareInventory {
    param([object[]]$Controllers, [string]$ProcessorName, [object]$Matrix, [hashtable]$NvidiaCapabilities = @{})
    $items = @()
    foreach ($controller in @($Controllers)) {
        if ($null -eq $controller) { continue }
        $name = [string]$controller.Name
        $pnp = [string]$controller.PNPDeviceID
        $matchName = ConvertTo-HardwareMatchName $name
        $vendor = "other"
        $backend = "cpu"
        $pci = [regex]::Match($pnp, '(?i)^PCI\\VEN_([0-9a-f]{4})(?=&|$)')
        if ($pci.Success) {
            # A PCI vendor is more specific than text in the driver name.
            switch ($pci.Groups[1].Value.ToUpperInvariant()) {
                '10DE' { $vendor = 'nvidia'; $backend = 'cuda' }
                '1002' { $vendor = 'amd'; $backend = 'rocm' }
                '8086' { $vendor = 'intel'; $backend = 'xpu' }
            }
        }
        elseif ($matchName -match '\bNVIDIA\b') { $vendor = 'nvidia'; $backend = 'cuda' }
        elseif ($matchName -match '\b(?:AMD|Radeon)\b') { $vendor = 'amd'; $backend = 'rocm' }
        elseif ($matchName -match '\bIntel\b') { $vendor = 'intel'; $backend = 'xpu' }

        $deviceError = Get-LauncherProperty $controller 'ConfigManagerErrorCode'
        $drivers = @(Get-LauncherProperty $controller 'InstalledDisplayDrivers') -join ','
        $fallback = ($drivers -match '\bBasicDisplay(?:\.sys)?\b') -or
            ($matchName -match '(?:Microsoft (?:Basic|Remote) Display Adapter|Podstawowa karta graficzna Microsoft)')
        $supported = $false
        $reason = 'vendor'
        $profileKey = $backend
        $cudaTooOld = $false
        if ($backend -eq 'cuda') {
            if ($NvidiaCapabilities.ContainsKey($matchName)) {
                $capability = $NvidiaCapabilities[$matchName]
                $cudaTooOld = $capability -lt [version]'5.0'
                if (-not $cudaTooOld -and $capability -lt [version]'7.5') { $profileKey = 'cuda_legacy' }
            }
            elseif ($matchName -match '\b(?:GTX\s+(?:9\d\d|10\d\d)M?|V100|Titan\s+(?:V|Xp))\b') {
                # Known legacy families when the driver cannot answer the query.
                $profileKey = 'cuda_legacy'
            }
        }
        $profile = Get-BackendProfile $Matrix $profileKey
        if ($null -ne $deviceError -and $deviceError -ne 0) { $reason = 'device-error' }
        elseif ($fallback) { $reason = 'fallback-driver' }
        elseif ($cudaTooOld) { $reason = 'model' }
        elseif ($backend -ne 'cpu') {
            $supported = $backend -eq 'cuda' -or
                (Test-HardwarePatterns @($profile.supported_hardware_patterns) $matchName)
            # A Ryzen APU may report only "AMD Radeon Graphics". Its processor
            # name is not evidence that an unrelated discrete Radeon works.
            if (-not $supported -and $backend -eq 'rocm' -and
                $matchName -match '^(?:AMD )?Radeon Graphics$') {
                $processors = $profile.PSObject.Properties['integrated_processor_patterns']
                if ($processors) {
                    $supported = Test-HardwarePatterns @($processors.Value) (ConvertTo-HardwareMatchName $ProcessorName)
                }
            }
            $reason = if ($supported) { 'candidate' } else { 'model' }
        }
        $items += [pscustomobject]@{
            Name = $name
            PNPDeviceID = $pnp
            Vendor = $vendor
            Backend = $backend
            ProfileKey = $profileKey
            Supported = [bool]$supported
            Reason = $reason
            DeviceError = $deviceError
            DriverVersion = [string](Get-LauncherProperty $controller 'DriverVersion')
            MinimumBuild = [int]$profile.windows_min_build
        }
    }
    return $items
}

function Get-NvidiaCapabilities {
    param([object[]]$Controllers)
    if (-not @($Controllers | Where-Object { $_ -and ($_.Name -match '\bNVIDIA\b' -or $_.PNPDeviceID -match '^PCI\\VEN_10DE&') }).Count) {
        return @{}
    }
    # Optional vendor information; discovery must not install a tool or require
    # nvidia-smi on PATH. Query through a bounded, owned child.
    $executable = Join-Path ([Environment]::SystemDirectory) 'nvidia-smi.exe'
    if (-not (Test-Path -LiteralPath $executable -PathType Leaf)) {
        $programFiles = [Environment]::GetFolderPath('ProgramFiles')
        $executable = Join-Path $programFiles 'NVIDIA Corporation\NVSMI\nvidia-smi.exe'
        if (-not (Test-Path -LiteralPath $executable -PathType Leaf)) { return @{} }
    }
    $process = New-Object Diagnostics.Process
    $process.StartInfo.FileName = $executable
    $process.StartInfo.Arguments = '--query-gpu=name,compute_cap --format=csv,noheader,nounits'
    $process.StartInfo.UseShellExecute = $false
    $process.StartInfo.CreateNoWindow = $true
    $process.StartInfo.RedirectStandardOutput = $true
    $process.StartInfo.RedirectStandardError = $true
    $capabilities = @{}
    try {
        if (-not $process.Start()) { return @{} }
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit(3000)) {
            try { $process.Kill() } catch [InvalidOperationException] {}
            return @{}
        }
        if ($process.ExitCode -ne 0 -or -not $stdout.Wait(250) -or -not $stderr.Wait(250)) { return @{} }
        foreach ($line in $stdout.Result -split '\r?\n') {
            if ($line -match '^\s*(.+?),\s*(\d+\.\d+)\s*$') {
                $name = ConvertTo-HardwareMatchName $Matches[1]
                $capabilities[$name] = [version]$Matches[2]
            }
        }
        return $capabilities
    }
    catch {
        # The installed runtime is the final authority when the driver cannot answer.
        return @{}
    }
    finally { $process.Dispose() }
}

function Get-EligibleAccelerators {
    param(
        [object[]]$Inventory, [object]$Matrix,
        [int]$WindowsBuild = [Environment]::OSVersion.Version.Build
    )
    return @($Inventory | Where-Object {
        $_ -and $_.Supported -and
            $WindowsBuild -ge [int](Get-BackendProfile $Matrix $_.ProfileKey).windows_min_build
    } | Sort-Object Name, PNPDeviceID)
}

function New-CpuAccelerator {
    return [pscustomobject]@{ Name='CPU'; Backend='cpu'; ProfileKey='cpu'; PNPDeviceID='' }
}

function Read-LauncherMenuIndex {
    param([string]$Prompt, [int]$Count)
    for ($attempt = 0; $attempt -lt 5; $attempt++) {
        $answer = Read-Host $Prompt
        if ([string]::IsNullOrWhiteSpace($answer) -or $answer -eq '0') { return -1 }
        $number = 0
        if ([int]::TryParse($answer, [ref]$number) -and $number -ge 1 -and $number -le $Count) {
            return $number - 1
        }
        Write-WarningMessage 'Invalid selection. / Nieprawidlowy wybor.'
    }
    return -1
}

function Read-LauncherOptions {
    param([string]$Details, [string[]]$Labels, [switch]$DetectOnly)

    if (-not $DetectOnly) { Show-LauncherConsole }
    Write-Host $Details
    for ($index = 0; $index -lt $Labels.Count; $index++) {
        Write-Host "[$($index+1)] $($Labels[$index])"
    }
    if ($DetectOnly) { return -1 }
    return Read-LauncherMenuIndex 'Number, or 0 to cancel / Numer lub 0, aby anulowac' $Labels.Count
}

function Select-StartupAccelerator {
    param([object[]]$Candidates, [object]$Matrix, [string]$RequestedBackend, [switch]$DetectOnly)
    if ($RequestedBackend -eq 'cpu') { return New-CpuAccelerator }
    $options = @($Candidates | Where-Object { $_ -and ($RequestedBackend -eq 'auto' -or $_.Backend -eq $RequestedBackend) })
    if ($options.Count -eq 0) {
        if ($RequestedBackend -eq 'auto') { return New-CpuAccelerator }
        throw "No eligible GPU for $RequestedBackend was detected. No packages were installed. / Nie wykryto pasujacej karty."
    }
    if ($options.Count -eq 1) { return $options[0] }
    $labels = @(foreach ($option in $options) {
        $profile = Get-BackendProfile $Matrix $option.ProfileKey
        $instance = if (@($options | Where-Object { $_.Name -eq $option.Name }).Count -gt 1) {
            " - $($option.PNPDeviceID)"
        } else { '' }
        "$($option.Name) ($($profile.display_name))$instance"
    })
    $choice = Read-LauncherOptions 'Choose a graphics device / Wybierz karte graficzna:' $labels -DetectOnly:$DetectOnly
    if ($choice -lt 0) { return $null }
    return $options[$choice]
}

function Get-HardwareFingerprint {
    param([object[]]$Controllers, [string]$ProcessorName)
    $devices = foreach ($controller in @($Controllers) | Sort-Object Name, PNPDeviceID) {
        "$([string]$controller.Name)|$([string]$controller.PNPDeviceID)"
    }
    return Get-StringSha256 ((@($ProcessorName) + @($devices)) -join "||")
}

function Resolve-RequestedBackend {
    param(
        [bool]$CliExplicit,
        [string]$CliValue,
        [string]$EnvironmentValue
    )
    $allowed = @("auto", "cuda", "rocm", "xpu", "cpu")
    if ($CliExplicit) { return $CliValue.ToLowerInvariant() }
    if (-not [string]::IsNullOrWhiteSpace($EnvironmentValue)) {
        $environmentBackend = $EnvironmentValue.Trim().ToLowerInvariant()
        if ($environmentBackend -notin $allowed) {
            throw "OMNIVOICE_BACKEND must be one of: auto, cuda, rocm, xpu, cpu."
        }
        return $environmentBackend
    }
    return "auto"
}

function Get-SavedText {
    param([string]$Path)
    if (Test-Path -LiteralPath $Path) {
        $value = Get-Content -LiteralPath $Path -Raw
        if ($null -eq $value) { return "" }
        return $value.Trim()
    }
    return ""
}

function Test-CompatiblePython {
    param([string]$Python, [object]$Profile = $null, [switch]$ThrowOnTimeout)
    if (-not $Python -or -not (Test-Path -LiteralPath $Python)) { return $false }
    $minimum = "3.10"
    $maximum = "3.14"
    if ($null -ne $Profile) {
        $minimum = [string]$Profile.python_min
        $maximum = [string]$Profile.python_max_exclusive
    }
    $previousErrorAction = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $global:LASTEXITCODE = -1
        $probe = Invoke-TimedPythonProbe $Python @('-I', '-X', 'utf8', '-c',
            "import sys, sysconfig; lo=tuple(map(int, sys.argv[1].split('.'))); hi=tuple(map(int, sys.argv[2].split('.'))); raise SystemExit(0 if lo <= sys.version_info[:2] < hi and sysconfig.get_platform() == 'win-amd64' else 1)",
            $minimum, $maximum) 'Python compatibility check' $DiscoveryTimeoutSeconds
        return $probe.ExitCode -eq 0
    }
    catch {
        if (Test-ProbeTimeoutError $_.Exception) {
            if ($ThrowOnTimeout) { throw }
            Write-WarningMessage $_.Exception.Message
        }
        return $false
    }
    finally { $ErrorActionPreference = $previousErrorAction }
}

function Find-SystemPython {
    param([object]$Profile)
    $seen = @{}
    $candidates = @()
    # A Windows App Execution Alias can precede a real interpreter on PATH.
    # Probe every executable match, not just the first alias/shim.
    foreach ($py in @(Get-Command 'py.exe' -All -CommandType Application -ErrorAction SilentlyContinue)) {
        foreach ($selector in @("-3.13", "-3.12", "-3.11", "-3.10", "-3")) {
            $previousErrorAction = $ErrorActionPreference
            try {
                $ErrorActionPreference = 'Continue'
                $global:LASTEXITCODE = -1
                $probe = Invoke-TimedPythonProbe $py.Source @($selector, '-I', '-X', 'utf8', '-c',
                    'import json, sys; print(json.dumps(sys.executable))') 'System Python discovery' $DiscoveryTimeoutSeconds
                $encodedPath = $probe.Output | Select-Object -Last 1
                if ($probe.ExitCode -eq 0 -and $encodedPath) {
                    # ASCII JSON avoids OEM/ANSI/UTF-8 pipe decoding differences
                    # for interpreter paths containing non-ASCII account names.
                    $path = ConvertFrom-Json -InputObject ([string]$encodedPath) -ErrorAction Stop
                    if ($path -is [string] -and [IO.Path]::IsPathRooted($path)) { $candidates += $path }
                }
            }
            catch {
                if (Test-ProbeTimeoutError $_.Exception) {
                    Write-WarningMessage $_.Exception.Message
                    break
                }
                continue
            }
            finally { $ErrorActionPreference = $previousErrorAction }
        }
    }
    foreach ($python in @(Get-Command 'python.exe' -All -CommandType Application -ErrorAction SilentlyContinue)) {
        $candidates += $python.Source
    }
    foreach ($candidate in $candidates) {
        if ($seen.ContainsKey($candidate)) { continue }
        $seen[$candidate] = $true
        if (Test-CompatiblePython $candidate $Profile) {
            return [IO.Path]::GetFullPath($candidate)
        }
    }
    return $null
}

function Get-EnvironmentRootForMode {
    param([string]$SelectedMode)
    if ($SelectedMode -eq "Portable") { return $PortableDir }
    return $VenvDir
}

function Get-EnvironmentPython {
    param([string]$SelectedMode, [string]$EnvironmentRoot)
    if ($SelectedMode -eq "Portable") { return Join-Path $EnvironmentRoot "python.exe" }
    return Join-Path $EnvironmentRoot "Scripts\python.exe"
}

function Select-FirstRunMode {
    param([string]$SystemPython, [object]$Profile)
    if ($SystemPython) {
        $choice = Read-LauncherOptions "Compatible system Python / Zgodny Python systemowy: $SystemPython" @(
            'Portable Python inside OmniVoice (recommended) / Wlasny Python w folderze programu (zalecany)',
            'Local venv based on the system Python / Lokalne venv oparte na Pythonie systemowym'
        )
        if ($choice -lt 0) { return 'Cancelled' }
        if ($choice -eq 1) { return 'System' }
        return 'Portable'
    }

    $choice = Read-LauncherOptions "No compatible system Python for $($Profile.display_name). / Brak zgodnego Pythona systemowego." @(
        "Download portable Python $PythonVersion / Pobierz przenosnego Pythona $PythonVersion",
        'Open the official Python download page and exit / Otworz oficjalna strone pobierania i zakoncz'
    )
    if ($choice -lt 0) { return 'Cancelled' }
    if ($choice -eq 1) {
        Start-Process "https://www.python.org/downloads/windows/"
        return 'Website'
    }
    return 'Portable'
}

function Resolve-PythonMode {
    param([string]$RequestedMode, [bool]$WasExplicit, [object]$Profile)
    $savedMode = Get-SavedText $ModeFile
    $preferred = $RequestedMode
    if ($preferred -eq "Auto" -and $env:OMNIVOICE_PYTHON_MODE -in @("System", "Portable")) {
        $preferred = $env:OMNIVOICE_PYTHON_MODE
    }
    if ($preferred -eq "Auto" -and $savedMode -in @("System", "Portable")) {
        $preferred = $savedMode
    }
    if ($preferred -eq "Portable") {
        return [pscustomobject]@{ Mode = "Portable"; SystemPython = $null }
    }
    foreach ($candidateMode in @("Portable", "System")) {
        if ($preferred -notin @("Auto", $candidateMode)) { continue }
        $candidateRoot = Get-EnvironmentRootForMode $candidateMode
        $candidatePython = Get-EnvironmentPython $candidateMode $candidateRoot
        if (Test-CompatiblePython $candidatePython $Profile -ThrowOnTimeout) {
            return [pscustomobject]@{ Mode = $candidateMode; SystemPython = $null }
        }
    }
    $systemPython = Find-SystemPython $Profile
    if ($preferred -eq "System" -and -not $systemPython) {
        $existingVenvPython = Get-EnvironmentPython "System" $VenvDir
        if (Test-CompatiblePython $existingVenvPython $Profile -ThrowOnTimeout) {
            return [pscustomobject]@{ Mode = "System"; SystemPython = $null }
        }
        if ($WasExplicit -or $env:OMNIVOICE_PYTHON_MODE -eq "System") {
            throw "System mode requires a compatible Python $($Profile.python_min)-$($Profile.python_max_exclusive). Run start.bat -Mode Portable to download a local Python. Uruchom start.bat -Mode Portable, aby pobrac wlasnego Pythona."
        }
        Write-WarningMessage "The saved system Python mode is incompatible with this backend; switching to portable Python $PythonVersion."
        $preferred = "Portable"
    }
    if ($preferred -eq "System") {
        return [pscustomobject]@{ Mode = "System"; SystemPython = $systemPython }
    }
    if ($preferred -eq "Portable") {
        return [pscustomobject]@{ Mode = "Portable"; SystemPython = $systemPython }
    }
    $portablePython = Get-EnvironmentPython "Portable" $PortableDir
    if (Test-CompatiblePython $portablePython $Profile -ThrowOnTimeout) {
        return [pscustomobject]@{ Mode = "Portable"; SystemPython = $systemPython }
    }
    $venvPython = Get-EnvironmentPython "System" $VenvDir
    if (Test-CompatiblePython $venvPython $Profile -ThrowOnTimeout) {
        return [pscustomobject]@{ Mode = "System"; SystemPython = $systemPython }
    }
    $selected = Select-FirstRunMode $systemPython $Profile
    return [pscustomobject]@{ Mode = $selected; SystemPython = $systemPython }
}

function Install-PortablePythonAt {
    param([string]$TargetRoot)
    Assert-ProjectChildPath $TargetRoot | Out-Null
    if (Test-Path -LiteralPath $TargetRoot) { throw "Portable target already exists: $TargetRoot" }
    New-Item -ItemType Directory -Path $WorkDir -Force | Out-Null
    $archive = Join-Path $WorkDir "python-$PythonVersion-nuget-amd64.zip"
    if (-not (Test-Path -LiteralPath $archive) -or
        (Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash -ne $PythonArchiveSha256) {
        Write-Step "Downloading official portable CPython $PythonVersion from NuGet..."
        Invoke-WebRequest -UseBasicParsing -Uri $PythonArchiveUrl -OutFile $archive
    }
    $actualHash = (Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash
    if ($actualHash -ne $PythonArchiveSha256) {
        throw "Portable Python checksum mismatch. Expected $PythonArchiveSha256, got $actualHash."
    }
    # Unlike the embedded ZIP, this official CPython package supports pip's
    # isolated build environments (including the ROCm source distribution).
    $unpack = Join-Path $WorkDir ("python-unpack-" + [Guid]::NewGuid().ToString("N"))
    Assert-ProjectChildPath $unpack | Out-Null
    $extractionError = $null
    try {
        Expand-Archive -LiteralPath $archive -DestinationPath $unpack
        $toolsRoot = Join-Path $unpack "tools"
        if (-not (Test-Path -LiteralPath (Join-Path $toolsRoot "python.exe"))) {
            throw "The CPython package does not contain tools/python.exe."
        }
        Move-Item -LiteralPath $toolsRoot -Destination $TargetRoot
    }
    catch {
        $extractionError = $_
        throw
    }
    finally {
        try { Remove-LauncherDirectory $unpack }
        catch {
            if ($null -ne $extractionError) {
                throw "Portable Python preparation failed: $($extractionError.Exception.Message) Cleanup also failed: $($_.Exception.Message) Temporary extraction files remain at $unpack. / Nie udalo sie przygotowac Pythona ani usunac plikow tymczasowych; szczegoly i ich katalog podano powyzej."
            }
            throw
        }
    }
    $python = Get-EnvironmentPython "Portable" $TargetRoot
    if (-not (Test-CompatiblePython $python -ThrowOnTimeout)) { throw "Portable Python is not compatible." }
    Invoke-Checked -FilePath $python -Arguments @(
        "-m", "ensurepip", "--upgrade"
    ) -Description "Preparing pip in the portable Python environment"
    return $python
}

function New-SystemEnvironmentAt {
    param([string]$SystemPython, [string]$TargetRoot, [object]$Profile)
    if (-not (Test-CompatiblePython $SystemPython $Profile -ThrowOnTimeout)) {
        throw "A compatible 64-bit system Python is required for $($Profile.display_name)."
    }
    Assert-ProjectChildPath $TargetRoot | Out-Null
    Invoke-Checked -FilePath $SystemPython -Arguments @(
        "-m", "venv", $TargetRoot
    ) -Description "Creating the local virtual environment"
    $python = Get-EnvironmentPython "System" $TargetRoot
    if (-not (Test-CompatiblePython $python $Profile -ThrowOnTimeout)) {
        throw "The new virtual environment is not usable for this backend."
    }
    return $python
}

function New-PythonEnvironmentAt {
    param(
        [string]$SelectedMode, [string]$TargetRoot,
        [string]$SystemPython, [object]$Profile
    )
    Remove-LauncherDirectory $TargetRoot
    if ($SelectedMode -eq "Portable") { return Install-PortablePythonAt $TargetRoot }
    if (-not $SystemPython) { $SystemPython = Find-SystemPython $Profile }
    return New-SystemEnvironmentAt $SystemPython $TargetRoot $Profile
}

function Move-ActiveRuntimeToBackup {
    param([string]$ActiveRoot, [string]$BackupRoot)
    if (-not (Test-Path -LiteralPath $ActiveRoot)) { return '' }
    $reservedRoot = ''
    if (Test-Path -LiteralPath $BackupRoot) {
        $reservedRoot = Assert-ProjectChildPath ($ActiveRoot + '.retained-' + [Guid]::NewGuid().ToString('N'))
        Assert-RuntimeNotInUse @($ActiveRoot, $BackupRoot, $reservedRoot)
        # A broken active runtime must not erase the last working .old before
        # the replacement survives validation at its final activated path.
        Move-Item -LiteralPath $BackupRoot -Destination $reservedRoot
    }
    try { Move-Item -LiteralPath $ActiveRoot -Destination $BackupRoot }
    catch {
        $moveError = $_
        if ($reservedRoot) {
            try { Restore-ReservedRuntimeBackup $BackupRoot $reservedRoot }
            catch {
                $message = "Could not prepare runtime activation or restore its original backup. Active: $ActiveRoot ; backup: $BackupRoot ; retained backup: $reservedRoot. Preparation error: $($moveError.Exception.Message) Recovery error: $($_.Exception.Message)"
                throw (New-Object InvalidOperationException -ArgumentList $message, $_.Exception)
            }
        }
        throw $moveError
    }
    return $reservedRoot
}

function Restore-ReservedRuntimeBackup {
    param([string]$BackupRoot, [string]$ReservedRoot)
    if (-not $ReservedRoot) { return }
    Assert-RuntimeNotInUse @($BackupRoot, $ReservedRoot)
    if (-not (Test-Path -LiteralPath $ReservedRoot)) { throw "The retained previous backup is missing: $ReservedRoot" }
    if (Test-Path -LiteralPath $BackupRoot) { throw "Refusing to overwrite an existing backup at $BackupRoot; retained backup: $ReservedRoot" }
    Move-Item -LiteralPath $ReservedRoot -Destination $BackupRoot
}

function Complete-ReservedRuntimeBackup {
    param([string]$ReservedRoot)
    if (-not $ReservedRoot) { return }
    try {
        Assert-RuntimeNotInUse @($ReservedRoot)
        Remove-LauncherDirectory $ReservedRoot
    }
    catch {
        Write-WarningMessage "The new runtime was validated, but an obsolete prior backup could not be removed / Nowe srodowisko dziala, ale zachowano poprzednia kopie: $ReservedRoot. $($_.Exception.Message)"
    }
}

function Install-PythonBootstrapTransaction {
    param(
        [string]$SelectedMode, [string]$SystemPython,
        [object]$Profile, [string]$ActiveRoot
    )
    $stagingRoot = "$ActiveRoot.new"
    $backupRoot = "$ActiveRoot.old"
    Assert-RuntimeNotInUse @($ActiveRoot, $stagingRoot, $backupRoot)
    $stagingPython = New-PythonEnvironmentAt $SelectedMode $stagingRoot $SystemPython $Profile
    if (-not (Test-CompatiblePython $stagingPython $Profile -ThrowOnTimeout)) {
        throw "The staged Python bootstrap is not compatible with this backend."
    }
    Assert-RuntimeNotInUse @($ActiveRoot, $stagingRoot, $backupRoot)
    $reservedBackup = Move-ActiveRuntimeToBackup $ActiveRoot $backupRoot
    try {
        Move-Item -LiteralPath $stagingRoot -Destination $ActiveRoot
        $python = Get-EnvironmentPython $SelectedMode $ActiveRoot
        if (-not (Test-CompatiblePython $python $Profile -ThrowOnTimeout)) {
            throw "The activated Python bootstrap is not usable."
        }
        Repair-EnvironmentEntryPoints $python $ActiveRoot $null | Out-Null
        Complete-ReservedRuntimeBackup $reservedBackup
        return $python
    }
    catch {
        if ((Test-RuntimeInUseError $_.Exception) -or (Test-UnsafeLauncherPathError $_.Exception)) { throw }
        $activationException = $_.Exception
        $activationError = $activationException.Message
        $activationWasProbeTimeout = Test-ProbeTimeoutError $activationException
        $restored = $false
        try {
            $recoveryRoots = @($ActiveRoot, $backupRoot)
            if ($reservedBackup) { $recoveryRoots += $reservedBackup }
            Assert-RuntimeNotInUse $recoveryRoots
            Remove-LauncherDirectory $ActiveRoot
            if (Test-Path -LiteralPath $backupRoot) {
                Move-Item -LiteralPath $backupRoot -Destination $ActiveRoot
                $restored = $true
            }
            Restore-ReservedRuntimeBackup $backupRoot $reservedBackup
        }
        catch {
            $message = "Python bootstrap failed and automatic recovery failed. Inspect the environment at $ActiveRoot and backup at $backupRoot. Retained prior backup: $reservedBackup. Bootstrap error: $activationError Recovery error: $($_.Exception.Message)"
            if ($activationWasProbeTimeout) { throw (New-Object TimeoutException -ArgumentList $message, $activationException) }
            throw (New-Object InvalidOperationException -ArgumentList $message, $_.Exception)
        }
        if ($activationWasProbeTimeout) {
            $state = if ($restored) { 'The previous environment was restored after bootstrap timeout.' }
                else { 'Python bootstrap timed out. No previous environment was available to restore.' }
            throw (New-Object TimeoutException -ArgumentList "$state $activationError", $activationException)
        }
        if ($restored) {
            throw "The previous environment was restored after bootstrap failure. $activationError"
        }
        throw "Python bootstrap failed. No previous environment was available to restore. $activationError"
    }
}

function New-AcceleratorUnavailableError {
    param([string]$Message)
    $errorRecord = New-Object InvalidOperationException($Message)
    $errorRecord.Data['LauncherAcceleratorUnavailable'] = $true
    return $errorRecord
}

function Test-AcceleratorUnavailableError {
    param([Exception]$Exception)
    while ($null -ne $Exception) {
        if ($Exception.Data['LauncherAcceleratorUnavailable']) { return $true }
        $Exception = $Exception.InnerException
    }
    return $false
}

function Invoke-AcceleratorProbe {
    param([string]$Python, [string]$ExpectedBackend, [object]$Profile = $null)
    $probeScript = Join-Path $ProjectRoot "omnivoice\accelerator.py"
    $baseArguments = @('-I', '-B', '-X', 'utf8', $probeScript, '--validate', $ExpectedBackend,
        '--requirements', $RuntimeRequirementsPath, '--json')
    if ($Profile) {
        $baseArguments += @('--torch-version', [string]$Profile.torch_version,
            '--torchaudio-version', [string]$Profile.torchaudio_version)
    }
    $previousErrorAction = $ErrorActionPreference
    $failedDevices = @{}
    try {
        $ErrorActionPreference = 'Continue'
        for ($attempt = 0; $attempt -lt 32; $attempt++) {
            $arguments = @($baseArguments)
            if ($ExpectedBackend -ne 'cpu' -and $script:SelectedAdapterName) {
                $arguments += '--choose-device'
                if ($script:SelectedRuntimeChoice) {
                    $arguments += @('--device', $script:SelectedRuntimeChoice.device,
                        "--device-name=$($script:SelectedRuntimeChoice.name)")
                } else {
                    $arguments += "--device-name=$script:SelectedAdapterName"
                }
            }
            $probe = Invoke-TimedPythonProbe $Python $arguments 'Accelerator validation' $ProbeTimeoutSeconds
            $output = @($probe.Output) + @($probe.Errors)
            $jsonLine = $output | ForEach-Object { $_.ToString() } |
                Where-Object { $_.Trim().StartsWith("{") } | Select-Object -Last 1
            if (-not $jsonLine) {
                if ($ExpectedBackend -ne 'cpu' -and $probe.ExitCode -lt 0) {
                    throw (New-AcceleratorUnavailableError "The GPU probe exited in native code (exit $($probe.ExitCode)). $($output -join [Environment]::NewLine)")
                }
                throw "Accelerator validation returned no diagnostics (exit $($probe.ExitCode)). $($output -join [Environment]::NewLine)"
            }
            try { $result = $jsonLine | ConvertFrom-Json -ErrorAction Stop }
            catch { throw "Accelerator validation returned invalid diagnostics. $($output -join [Environment]::NewLine)" }
            if ($probe.ExitCode -eq 0 -and $result.ok) {
                $script:ValidatedAccelerator = $result
                return $result
            }
            $failedThisAttempt = $result.PSObject.Properties['failed_device']
            if ($failedThisAttempt -and $failedThisAttempt.Value) {
                $failedDevices[[string]$failedThisAttempt.Value] = $true
            }
            $ambiguous = $null -ne $result.PSObject.Properties['devices']
            $choices = if ($ambiguous) { $result.devices }
                elseif ($result.PSObject.Properties['alternatives']) { $result.alternatives }
                else { @() }
            $devices = @($choices | Where-Object { $_ -and -not $failedDevices.ContainsKey([string]$_.device) })
            if ($devices.Count -gt 0) {
                $details = if ($ambiguous) {
                    "Windows selection / Wybor z Windows: $script:SelectedAdapterName"
                } else {
                    "GPU validation failed / Test GPU nie przeszedl: $($result.error)"
                }
                $labels = @($devices | ForEach-Object { "$($_.name) ($($_.device))" })
                $choice = Read-LauncherOptions $details $labels
                if ($choice -ge 0) {
                    $script:SelectedRuntimeChoice = $devices[$choice]
                    continue
                }
                if ($ambiguous) { throw (New-Object OperationCanceledException('GPU selection cancelled. / Wybor GPU anulowano.')) }
            }
            if ($result.PSObject.Properties['accelerator_unavailable'] -and $result.accelerator_unavailable) {
                throw (New-AcceleratorUnavailableError "GPU validation failed: $($result.error)")
            }
            throw "Accelerator validation failed: $($result.error)"
        }
        throw (New-AcceleratorUnavailableError 'The visible GPU list changed repeatedly during validation.')
    }
    finally { $ErrorActionPreference = $previousErrorAction }
}

function Test-ReadyMarkerData {
    param(
        [object]$Marker, [string]$ExpectedBackend, [string]$HardwareFingerprint,
        [string]$ProjectFingerprint, [string]$ProfileFingerprint, [object]$Profile
    )
    if ($null -eq $Marker) { return $false }
    foreach ($field in @('revision', 'project', 'backend', 'hardware_fingerprint',
        'profile_fingerprint', 'torch_version', 'torchaudio_version')) {
        if ($null -eq $Marker.PSObject.Properties[$field]) { return $false }
    }
    if ([string]$Marker.revision -ne [string]$LauncherRevision) { return $false }
    if ([string]$Marker.project -ne $ProjectFingerprint) { return $false }
    if ([string]$Marker.backend -ne $ExpectedBackend) { return $false }
    if ([string]$Marker.hardware_fingerprint -ne $HardwareFingerprint) { return $false }
    if ([string]$Marker.profile_fingerprint -ne $ProfileFingerprint) { return $false }
    if ([string]$Marker.torch_version -ne [string]$Profile.torch_version) { return $false }
    if ([string]$Marker.torchaudio_version -ne [string]$Profile.torchaudio_version) {
        return $false
    }
    return $true
}

function Read-ReadyMarker {
    param([string]$EnvironmentRoot)
    $path = Join-Path $EnvironmentRoot ".omnivoice-ready"
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    try { return Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json }
    catch { return $null }
}

function Get-RuntimeRepairFingerprint {
    $helper = Join-Path $ProjectRoot 'installer_runtime.py'
    return (Get-FileHash -LiteralPath $helper -Algorithm SHA256).Hash
}

function Invoke-EntryPointRepair {
    param([string]$Python, [string]$EnvironmentRoot, [switch]$Apply)
    $helper = Join-Path $ProjectRoot 'installer_runtime.py'
    $operation = if ($Apply) { '--repair' } else { '--check' }
    $previousErrorAction = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $global:LASTEXITCODE = -1
        if ($Apply) {
            # Mutation is transactional; do not interrupt a repair halfway.
            $output = @(Invoke-WithIsolatedPythonEnvironment {
                & $Python -I -B $helper --root $EnvironmentRoot $operation --json 2>&1
            })
            $exitCode = $global:LASTEXITCODE
        }
        else {
            $probe = Invoke-TimedPythonProbe $Python @('-I', '-B', '-X', 'utf8', $helper,
                '--root', $EnvironmentRoot, $operation, '--json') 'Runtime entry-point check' $ProbeTimeoutSeconds
            $output = @($probe.Output) + @($probe.Errors)
            $exitCode = $probe.ExitCode
        }
    }
    finally { $ErrorActionPreference = $previousErrorAction }
    $jsonLine = $output | ForEach-Object { $_.ToString() } |
        Where-Object { $_.Trim().StartsWith('{') } | Select-Object -Last 1
    if (-not $jsonLine) {
        throw "Runtime entry-point check returned no diagnostics (exit code $exitCode). Nie otrzymano wyniku kontroli plikow uruchamiajacych Pythona."
    }
    $result = $jsonLine | ConvertFrom-Json
    if ($exitCode -ne 0 -or -not $result.ok) {
        throw "Runtime entry-point repair failed: $($result.error). Nie udalo sie naprawic sciezek uruchamiania pakietow Pythona."
    }
    return $result
}

function Repair-EnvironmentEntryPoints {
    param([string]$Python, [string]$EnvironmentRoot, [object]$Marker)
    $runtimeRoot = Assert-ProjectChildPath $EnvironmentRoot
    $fingerprint = Get-RuntimeRepairFingerprint
    if ($null -ne $Marker -and $null -ne $Marker.PSObject.Properties['entrypoint_root'] -and
        $null -ne $Marker.PSObject.Properties['entrypoint_fingerprint'] -and
        [string]$Marker.entrypoint_root -eq $runtimeRoot -and
        [string]$Marker.entrypoint_fingerprint -eq $fingerprint) {
        return $false
    }
    $plan = Invoke-EntryPointRepair $Python $runtimeRoot
    if ($plan.needs_repair) {
        # The read-only helper has exited before checking other runtime users.
        Assert-RuntimeNotInUse @($runtimeRoot)
        Write-Step 'Repairing relocated Python entry points / Naprawianie sciezek pakietow Pythona...'
        $result = Invoke-EntryPointRepair $Python $runtimeRoot -Apply
        if ($result.backup_directory) {
            Write-WarningMessage "Recovery copies retained / Zachowano kopie odzyskiwania: $($result.backup_directory)"
        }
    }
    return $true
}

function Invoke-QuietRuntimeCheck {
    param([string]$Python, [string[]]$Arguments, [string]$FailureMessage)
    $moduleIndex = [Array]::IndexOf($Arguments, '-m')
    if ($moduleIndex -ge 0 -and $Arguments.Count -gt $moduleIndex + 2 -and
        $Arguments[$moduleIndex + 1] -eq 'pip') {
        Assert-PipRuntimeSettings $Python $Arguments[$moduleIndex + 2]
    }
    $previousErrorAction = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $global:LASTEXITCODE = -1
        $probeArguments = @($Arguments[0], '-X', 'utf8') + @($Arguments | Select-Object -Skip 1)
        $probe = Invoke-TimedPythonProbe $Python $probeArguments $FailureMessage $ProbeTimeoutSeconds
        $output = @($probe.Output) + @($probe.Errors)
        $exitCode = $probe.ExitCode
    }
    finally { $ErrorActionPreference = $previousErrorAction }
    if ($exitCode -ne 0) {
        $details = ($output | ForEach-Object { $_.ToString() }) -join [Environment]::NewLine
        throw "$FailureMessage (exit code $exitCode).`n$details"
    }
}

function Test-Runtime {
    param(
        [string]$Python, [string]$ExpectedBackend, [object]$Profile,
        [string]$HardwareFingerprint, [string]$EnvironmentRoot,
        [switch]$Quick
    )
    $script:LastRuntimeError = ""
    try {
        if (-not (Test-Path -LiteralPath $Python)) {
            throw "The application environment has not been installed yet."
        }
        if (-not (Test-CompatiblePython $Python $Profile -ThrowOnTimeout)) {
            throw "The environment uses an incompatible Python version."
        }
        $marker = Read-ReadyMarker $EnvironmentRoot
        $entryPointsChecked = Repair-EnvironmentEntryPoints $Python $EnvironmentRoot $marker
        $markerValid = Test-ReadyMarkerData -Marker $marker `
            -ExpectedBackend $ExpectedBackend -HardwareFingerprint $HardwareFingerprint `
            -ProjectFingerprint (Get-ProjectFingerprint) `
            -ProfileFingerprint (Get-ProfileFingerprint $Profile) -Profile $Profile
        if (-not $markerValid) {
            # A changed marker does not by itself mean installed packages are bad.
            # Revalidate before deciding to download another complete environment.
            Write-Step "Revalidating the existing runtime after an installer or hardware change..."
            $Quick = $false
        }
        if (-not $Quick) {
            Invoke-QuietRuntimeCheck $Python @('-I', '-m', 'pip', 'check') `
                'pip check found an inconsistent environment'
        }
        $probe = Invoke-AcceleratorProbe $Python $ExpectedBackend $Profile
        if (-not $Quick) {
            Invoke-QuietRuntimeCheck $Python @('-E', '-s', '-c',
                'import accelerate, gradio, librosa, numpy, pydub, soundfile, tensorboardX, torch, torchaudio, transformers, webdataset; import omnivoice') `
                'One or more OmniVoice runtime imports failed'
        }
        if ([string]$probe.torch_version -ne [string]$Profile.torch_version) {
            throw "Installed torch $($probe.torch_version) does not match $($Profile.torch_version)."
        }
        if ([string]$probe.torchaudio_version -ne [string]$Profile.torchaudio_version) {
            throw "Installed torchaudio $($probe.torchaudio_version) does not match $($Profile.torchaudio_version)."
        }
        $deviceChanged = $markerValid -and $probe.PSObject.Properties['device'] -and
            ((Get-LauncherProperty $marker 'device') -ne $probe.device -or
                (Get-LauncherProperty $marker 'device_name') -ne $probe.name)
        if (-not $markerValid -or $entryPointsChecked -or $deviceChanged) {
            Write-ReadyMarker $EnvironmentRoot "auto" $ExpectedBackend $Profile `
                $HardwareFingerprint $Python $probe
        }
        return $true
    }
    catch {
        $script:LastRuntimeError = $_.Exception.Message
        if ((Test-AcceleratorUnavailableError $_.Exception) -or $_.Exception -is [OperationCanceledException]) { throw }
        if ((Test-RuntimeInUseError $_.Exception) -or (Test-UnsafeLauncherPathError $_.Exception) -or (Test-ProbeTimeoutError $_.Exception)) { throw }
        if (Test-PipConfigurationError $_.Exception) { throw }
        return $false
    }
}

function Get-RuntimePythonVersion {
    param([string]$Python)
    $probe = Invoke-TimedPythonProbe $Python @('-I', '-X', 'utf8', '-c',
        'import platform; print(platform.python_version())') 'Runtime Python version' $DiscoveryTimeoutSeconds
    $versionOutput = $probe.Output
    $exitCode = $probe.ExitCode
    $version = @($versionOutput) | Select-Object -Last 1
    if ($exitCode -ne 0 -or [string]::IsNullOrWhiteSpace([string]$version)) {
        throw "Could not determine the runtime Python version (exit code $exitCode)."
    }
    return ([string]$version).Trim()
}

function Write-ReadyMarker {
    param(
        [string]$EnvironmentRoot, [string]$RequestedBackend,
        [string]$SelectedBackend, [object]$Profile, [string]$HardwareFingerprint,
        [string]$Python, [object]$Probe
    )
    $pythonVersion = Get-RuntimePythonVersion $Python
    $payload = [ordered]@{
        revision = $LauncherRevision
        project = Get-ProjectFingerprint
        entrypoint_root = [IO.Path]::GetFullPath($EnvironmentRoot).TrimEnd('\')
        entrypoint_fingerprint = Get-RuntimeRepairFingerprint
        profile_fingerprint = Get-ProfileFingerprint $Profile
        requested_backend = $RequestedBackend
        backend = $SelectedBackend
        torch_version = [string]$Probe.torch_version
        torchaudio_version = [string]$Probe.torchaudio_version
        runtime_version = [string]$Probe.runtime_version
        device_name = [string]$Probe.name
        device = [string]$Probe.device
        python_version = $pythonVersion
        hardware_fingerprint = $HardwareFingerprint
        created_utc = [DateTime]::UtcNow.ToString("o")
    }
    $marker = Join-Path $EnvironmentRoot ".omnivoice-ready"
    $temporaryMarker = "$marker.tmp"
    $payload | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $temporaryMarker -Encoding UTF8
    Move-Item -LiteralPath $temporaryMarker -Destination $marker -Force
}

function Install-BackendRuntime {
    param(
        [string]$Python, [string]$RequestedBackend, [string]$SelectedBackend,
        [object]$Profile, [string]$HardwareFingerprint, [string]$EnvironmentRoot
    )
    Invoke-Checked -FilePath $Python -Arguments @(
        "-m", "pip", "install", "--upgrade", "pip", "--no-warn-script-location"
    ) -Description "Updating pip"
    $prerequisites = @($Profile.prerequisite_packages)
    if ($prerequisites.Count -gt 0) {
        $arguments = @("-m", "pip", "install", "--no-cache-dir", "--no-warn-script-location")
        $arguments += $prerequisites
        Invoke-Checked -FilePath $Python -Arguments $arguments `
            -Description "Installing prerequisites for $($Profile.display_name)"
    }
    $torchArguments = @(
        "-m", "pip", "install", "--no-cache-dir", "--no-warn-script-location"
    )
    $torchArguments += @($Profile.packages)
    if ($null -ne $Profile.index_url -and -not [string]::IsNullOrWhiteSpace($Profile.index_url)) {
        $torchArguments += @("--index-url", [string]$Profile.index_url)
    }
    Invoke-Checked -FilePath $Python -Arguments $torchArguments `
        -Description "Installing PyTorch for $($Profile.display_name)"
    $constraints = Join-Path $EnvironmentRoot "accelerator-constraints.txt"
    @("torch==$($Profile.torch_version)", "torchaudio==$($Profile.torchaudio_version)") |
        Set-Content -LiteralPath $constraints -Encoding ASCII
    Invoke-Checked -FilePath $Python -Arguments @(
        "-m", "pip", "install", "-r", $RuntimeRequirementsPath, "-c", $constraints, "--no-warn-script-location"
    ) -Description "Installing OmniVoice web dependencies"
    Invoke-Checked -FilePath $Python -Arguments @(
        "-m", "pip", "install", "--no-deps", "--no-build-isolation",
        "--no-warn-script-location", "-e", $ProjectRoot
    ) -Description "Installing OmniVoice without replacing the selected PyTorch build"
    Invoke-Checked -FilePath $Python -Arguments @(
        "-m", "pip", "check"
    ) -Description "Checking installed dependencies"
    Invoke-Checked -FilePath $Python -Arguments @(
        "-c", "import accelerate, gradio, librosa, numpy, pydub, soundfile, tensorboardX, torch, torchaudio, transformers, webdataset; import omnivoice"
    ) -Description "Validating the complete OmniVoice web runtime"
    Write-Step "Testing $($Profile.display_name) with a real tensor operation"
    $probe = Invoke-AcceleratorProbe $Python $SelectedBackend $Profile
    if ([string]$probe.torch_version -ne [string]$Profile.torch_version) {
        throw "The PyTorch installer returned $($probe.torch_version), expected $($Profile.torch_version)."
    }
    if ([string]$probe.torchaudio_version -ne [string]$Profile.torchaudio_version) {
        throw "The TorchAudio installer returned $($probe.torchaudio_version), expected $($Profile.torchaudio_version)."
    }
    Write-ReadyMarker $EnvironmentRoot $RequestedBackend $SelectedBackend $Profile `
        $HardwareFingerprint $Python $probe
}

function Install-RuntimeTransaction {
    param(
        [string]$SelectedMode, [string]$SystemPython, [string]$RequestedBackend,
        [string]$SelectedBackend, [object]$Profile, [string]$HardwareFingerprint
    )
    $activeRoot = Get-EnvironmentRootForMode $SelectedMode
    $stagingRoot = "$activeRoot.new"
    $backupRoot = "$activeRoot.old"
    Assert-ProjectChildPath $activeRoot | Out-Null
    Assert-ProjectChildPath $stagingRoot | Out-Null
    Assert-ProjectChildPath $backupRoot | Out-Null
    Assert-RuntimeNotInUse @($activeRoot, $stagingRoot, $backupRoot, "$activeRoot.failed")
    Remove-LauncherDirectory $stagingRoot
    $stagingPython = New-PythonEnvironmentAt $SelectedMode $stagingRoot $SystemPython $Profile
    try {
        Install-BackendRuntime $stagingPython $RequestedBackend $SelectedBackend $Profile `
            $HardwareFingerprint $stagingRoot
        if (-not (Test-Runtime $stagingPython $SelectedBackend $Profile `
            $HardwareFingerprint $stagingRoot)) {
            throw "Staged runtime validation failed: $script:LastRuntimeError"
        }
    }
    catch {
        if ((Test-RuntimeInUseError $_.Exception) -or (Test-UnsafeLauncherPathError $_.Exception) -or (Test-ProbeTimeoutError $_.Exception)) { throw }
        if (Test-PipConfigurationError $_.Exception) { throw }
        if ((Test-AcceleratorUnavailableError $_.Exception) -or $_.Exception -is [OperationCanceledException]) { throw }
        throw "The staged environment was not activated. $($_.Exception.Message)"
    }
    Assert-RuntimeNotInUse @($activeRoot, $stagingRoot, $backupRoot, "$activeRoot.failed")
    $reservedBackup = Move-ActiveRuntimeToBackup $activeRoot $backupRoot
    try {
        Move-Item -LiteralPath $stagingRoot -Destination $activeRoot
        $activePython = Get-EnvironmentPython $SelectedMode $activeRoot
        if (-not (Test-Runtime $activePython $SelectedBackend $Profile `
            $HardwareFingerprint $activeRoot)) {
            throw "Activated runtime validation failed: $script:LastRuntimeError"
        }
        Complete-ReservedRuntimeBackup $reservedBackup
        return $activePython
    }
    catch {
        if ((Test-RuntimeInUseError $_.Exception) -or (Test-UnsafeLauncherPathError $_.Exception)) { throw }
        $activationException = $_.Exception
        $activationError = $activationException.Message
        $activationWasProbeTimeout = Test-ProbeTimeoutError $activationException
        $activationWasPipConfigurationError = Test-PipConfigurationError $activationException
        $failedRoot = "$activeRoot.failed"
        $restored = $false
        $priorBackupRestored = -not $reservedBackup
        try {
            $recoveryRoots = @($activeRoot, $backupRoot, $failedRoot)
            if ($reservedBackup) { $recoveryRoots += $reservedBackup }
            Assert-RuntimeNotInUse $recoveryRoots
            Remove-LauncherDirectory $failedRoot
            if (Test-Path -LiteralPath $activeRoot) {
                Move-Item -LiteralPath $activeRoot -Destination $failedRoot
            }
            if (Test-Path -LiteralPath $backupRoot) {
                Move-Item -LiteralPath $backupRoot -Destination $activeRoot
                $restored = $true
            }
            Restore-ReservedRuntimeBackup $backupRoot $reservedBackup
            $priorBackupRestored = $true
            Remove-LauncherDirectory $failedRoot
        }
        catch {
            $recoveryState = if ($restored -and -not $priorBackupRestored) { "The previous environment was restored, but its original backup could not be restored. Inspect $backupRoot and retained backup $reservedBackup." }
                elseif ($restored) { 'The previous environment was restored, but failed-runtime cleanup failed.' }
                else { "Automatic recovery failed. Inspect the environment at $activeRoot, backup at $backupRoot and failed runtime at $failedRoot." }
            if ($reservedBackup -and -not $priorBackupRestored) { $recoveryState += " Retained backup path: $reservedBackup." }
            if ($activationWasProbeTimeout) {
                throw (New-Object TimeoutException -ArgumentList "$recoveryState Activation error: $activationError Recovery error: $($_.Exception.Message)", $activationException)
            }
            if ($activationWasPipConfigurationError) {
                throw (New-PipConfigurationError "$recoveryState Activation error: $activationError Recovery error: $($_.Exception.Message)")
            }
            throw (New-Object InvalidOperationException -ArgumentList "$recoveryState Activation error: $activationError Recovery error: $($_.Exception.Message)", $_.Exception)
        }
        if ($activationWasProbeTimeout) {
            $recoveryState = if ($restored) { 'The previous environment was restored after runtime activation timeout.' }
                else { 'Runtime activation timed out. No previous environment was available to restore.' }
            throw (New-Object TimeoutException -ArgumentList "$recoveryState $activationError", $activationException)
        }
        if ($activationWasPipConfigurationError) {
            $recoveryState = if ($restored) { 'The previous environment was restored.' }
                else { 'Runtime activation failed. No previous environment was available to restore.' }
            throw (New-PipConfigurationError "$recoveryState $activationError")
        }
        if ((Test-AcceleratorUnavailableError $activationException) -or $activationException -is [OperationCanceledException]) { throw $activationException }
        if ($restored) { throw "The previous environment was restored. $activationError" }
        throw "Runtime activation failed. No previous environment was available to restore. $activationError"
    }
}

function Show-HardwareSummary {
    param(
        [object[]]$Inventory, [string]$SelectedBackend, [object]$Profile,
        [string]$RequestedBackend, [string]$RequestSource,
        [int]$WindowsBuild
    )
    Write-Step "Detecting hardware..."
    Write-Host "  Windows build: $WindowsBuild; requested / wybrano: $RequestedBackend ($RequestSource)"
    $adapters = @($Inventory | Where-Object { $null -ne $_ })
    foreach ($item in $adapters) {
        $support = switch ($item.Reason) {
            'candidate' {
                if ($WindowsBuild -lt $item.MinimumBuild) {
                    "requires Windows build $($item.MinimumBuild) / wymagany build Windows $($item.MinimumBuild)"
                } else { 'supported candidate / karta zgodna z lista profilu' }
            }
            'device-error' { "Windows device error $($item.DeviceError) / blad urzadzenia $($item.DeviceError)" }
            'fallback-driver' { 'basic or remote display driver / sterownik podstawowy lub zdalny' }
            'model' { 'model name not recognized by the profile / nazwa modelu nieznana dla profilu' }
            default { 'unsupported GPU vendor / nieobslugiwany producent GPU' }
        }
        $driver = if ($item.DriverVersion) { "; driver / sterownik: $($item.DriverVersion)" } else { '' }
        Write-Host "  $($item.Name) [$($item.Vendor), $support$driver]"
    }
    if ($adapters.Count -eq 0) { Write-Host "  No video controller was detected / Nie wykryto karty graficznej." }
    if ($SelectedBackend -eq "cpu") {
        if ($RequestedBackend -eq 'cpu') {
            Write-Step "CPU was requested ($RequestSource). / Tryb CPU wybrano wprost ($RequestSource)."
        } else {
            Write-WarningMessage "Auto found no GPU that passed the checks above. / Tryb Auto nie znalazl GPU spelniajacego wymagania powyzej."
        }
        Write-Host "OmniVoice will use CPU; generation may be slower. / OmniVoice uzyje CPU; generowanie moze byc wolniejsze."
    }
    elseif ($SelectedBackend) {
        Write-Step "$($Profile.display_name) selected."
        if ($Profile.experimental) {
            Write-WarningMessage "$($Profile.display_name) support is experimental until OmniVoice inference is verified on real hardware."
        }
    }
}

function Install-WithRecoveryChoice {
    param(
        [string]$SelectedMode, [string]$SystemPython, [string]$RequestedBackend,
        [string]$SelectedBackend, [object]$Matrix, [string]$HardwareFingerprint,
        [object]$Selection = $null, [object[]]$Candidates = @(), [Exception]$InitialFailure = $null
    )
    $profileKey = if ($Selection) { $Selection.ProfileKey } else { $SelectedBackend }
    $profile = Get-BackendProfile $Matrix $profileKey
    try {
        if ($InitialFailure) { throw $InitialFailure }
        $python = Install-RuntimeTransaction $SelectedMode $SystemPython `
            $RequestedBackend $SelectedBackend $profile $HardwareFingerprint
        return [pscustomobject]@{
            Python = $python
            Backend = $SelectedBackend
            Profile = $profile
            RequestedBackend = $RequestedBackend
        }
    }
    catch {
        if ($SelectedBackend -eq 'cpu' -or $_.Exception -is [OperationCanceledException] -or
            (Test-RuntimeInUseError $_.Exception) -or (Test-UnsafeLauncherPathError $_.Exception) -or
            (Test-ProbeTimeoutError $_.Exception) -or (Test-PipConfigurationError $_.Exception)) { throw }
        $details = $_.Exception.Message
        # The outer loop rechecks the chosen environment before installing.
        # Neither declining nor running on CPU writes a default backend.
        $options = @()
        if ($Selection) {
            $options += $Selection
            $options += @($Candidates | Where-Object { $_ -and -not [object]::ReferenceEquals($_, $Selection) })
        }
        $labels = @(for ($index = 0; $index -lt $options.Count; $index++) {
            $label = if ($index -eq 0) { 'Retry / Ponow' } else { 'Use / Uzyj' }
            $alternative = Get-BackendProfile $Matrix $options[$index].ProfileKey
            "$label $($options[$index].Name) ($($alternative.display_name))"
        })
        $labels += 'Use CPU for this launch / Uzyj CPU przy tym uruchomieniu'
        $choice = Read-LauncherOptions "GPU validation failed / Test GPU nie przeszedl: $($profile.display_name). $details" $labels
        if ($choice -lt 0) { throw (New-Object OperationCanceledException('GPU recovery cancelled. / Wybor GPU anulowano.')) }
        $next = if ($choice -eq $options.Count) { New-CpuAccelerator } else { $options[$choice] }
        return [pscustomobject]@{ NextSelection = $next }
    }
}

function Start-WebInterface {
    param([string]$Python, [string]$Device)
    $demoArguments = @('-E', '-s', '-m', 'omnivoice.cli.demo',
        '--ip', '127.0.0.1', '--port', '7860', '--device', $Device)
    if (-not $NoBrowser -and $env:OMNIVOICE_NO_BROWSER -ne '1') {
        $demoArguments += '--open-browser'
    }
    Invoke-WithIsolatedPythonEnvironment { & $Python @demoArguments }
    if ($LASTEXITCODE -ne 0) {
        throw "The OmniVoice web interface exited with code $LASTEXITCODE."
    }
}

function Invoke-SelfTest {
    $matrix = Get-BackendMatrix
    foreach ($requiredPath in @(
        "pyproject.toml", "requirements-launcher.txt", "installer_backends.json",
        "omnivoice\cli\demo.py", "omnivoice\accelerator.py", "start.bat", "installer_runtime.py"
    )) {
        if (-not (Test-Path -LiteralPath (Join-Path $ProjectRoot $requiredPath))) {
            throw "$requiredPath is missing."
        }
    }
    if ($PythonArchiveUrl -notmatch '^https://api\.nuget\.org/v3-flatcontainer/python/') {
        throw "Portable Python must use the official CPython NuGet package."
    }
    if ($PythonArchiveSha256 -notmatch '^[0-9A-F]{64}$') {
        throw "Portable Python checksum is malformed."
    }
    $projectMetadata = Get-Content -LiteralPath (Join-Path $ProjectRoot "pyproject.toml") -Raw
    if ($projectMetadata -match '\[tool\.uv\.sources\]' -or
        $projectMetadata -match 'download\.pytorch\.org/whl/cu') {
        throw "pyproject.toml still selects a binary PyTorch backend."
    }
    $runtimeRequirements = Get-Content -LiteralPath $RuntimeRequirementsPath
    if ($runtimeRequirements | Where-Object { $_ -match '^\s*torch(audio)?\s*[=<>]' }) {
        throw "requirements-launcher.txt must not install torch or torchaudio."
    }
    $nvidia = @([pscustomobject]@{ Name = "NVIDIA GeForce RTX"; PNPDeviceID = "PCI\VEN_10DE" })
    $amd = @([pscustomobject]@{ Name = "AMD Radeon RX 7900 XTX"; PNPDeviceID = "PCI\VEN_1002" })
    $intel = @([pscustomobject]@{ Name = "Intel(R) Arc(TM) Graphics"; PNPDeviceID = "PCI\VEN_8086" })
    $oldAmd = @([pscustomobject]@{ Name = "AMD Radeon RX 580"; PNPDeviceID = "PCI\VEN_1002" })
    $oldIntel = @([pscustomobject]@{ Name = "Intel(R) UHD Graphics 630"; PNPDeviceID = "PCI\VEN_8086" })
    $nvidiaInventory = Get-HardwareInventory $nvidia "Test CPU" $matrix
    $amdInventory = Get-HardwareInventory $amd "Test CPU" $matrix
    $intelInventory = Get-HardwareInventory $intel "Intel Core Ultra" $matrix
    if ((Select-StartupAccelerator @(Get-EligibleAccelerators $nvidiaInventory $matrix 26000) $matrix auto).Backend -ne "cuda") { throw "NVIDIA detection test failed." }
    if ((Select-StartupAccelerator @(Get-EligibleAccelerators $amdInventory $matrix 26000) $matrix auto).Backend -ne "rocm") { throw "AMD ROCm detection test failed." }
    if ((Select-StartupAccelerator @(Get-EligibleAccelerators $intelInventory $matrix 26000) $matrix auto).Backend -ne "xpu") { throw "Intel XPU detection test failed." }
    if ((Select-StartupAccelerator @(Get-EligibleAccelerators @() $matrix 26000) $matrix auto).Backend -ne "cpu") { throw "CPU detection test failed." }
    if ((Select-StartupAccelerator @(Get-EligibleAccelerators $amdInventory $matrix 19045) $matrix auto).Backend -ne "cpu") {
        throw "Native Windows ROCm must not be selected on Windows 10."
    }
    if ((Select-StartupAccelerator @(Get-EligibleAccelerators $intelInventory $matrix 19045) $matrix auto).Backend -ne "cpu") {
        throw "Intel client XPU must not be selected on Windows 10."
    }
    if ((Select-StartupAccelerator @(Get-EligibleAccelerators (Get-HardwareInventory $oldAmd "Test CPU" $matrix) $matrix 26000) $matrix auto).Backend -ne "cpu") {
        throw "Unsupported AMD hardware must not select ROCm."
    }
    if ((Select-StartupAccelerator @(Get-EligibleAccelerators (Get-HardwareInventory $oldIntel "Test CPU" $matrix) $matrix 26000) $matrix auto).Backend -ne "cpu") {
        throw "Unsupported Intel hardware must not select XPU."
    }
    $mixed = @($amdInventory) + @($nvidiaInventory) + @($intelInventory)
    if (@(Get-EligibleAccelerators $mixed $matrix 26000).Count -ne 3) { throw "Multi-GPU selection must expose all three devices." }
    if ((Resolve-RequestedBackend $true "CPU" "rocm") -ne "cpu") {
        throw "CLI backend override priority test failed."
    }
    if ((Resolve-RequestedBackend $false "Auto" "xpu") -ne "xpu") {
        throw "Environment backend override priority test failed."
    }
    if ((Resolve-RequestedBackend $false "Auto" "") -ne "auto") {
        throw "Default Auto test failed."
    }
    $profile = Get-BackendProfile $matrix "cuda"
    $marker = [pscustomobject]@{
        revision = $LauncherRevision
        project = "project"
        backend = "cuda"
        hardware_fingerprint = "hardware"
        profile_fingerprint = "profile"
        torch_version = $profile.torch_version
        torchaudio_version = $profile.torchaudio_version
    }
    if (-not (Test-ReadyMarkerData $marker "cuda" "hardware" "project" "profile" $profile)) {
        throw "Valid marker test failed."
    }
    if (Test-ReadyMarkerData $marker "cuda" "changed" "project" "profile" $profile) {
        throw "Hardware changes must invalidate the ready marker."
    }
    $batchLauncher = Get-Content -LiteralPath (Join-Path $ProjectRoot "start.bat") -Raw
    if ($batchLauncher -notmatch 'launcher\.ps1' -or $batchLauncher -notmatch '%\*') {
        throw "The batch launcher does not forward arguments to launcher.ps1."
    }
    Write-Host "OmniVoice launcher self-test: OK (CUDA, ROCm, XPU, CPU)"
}

function Invoke-LauncherSession {
    param([switch]$DetectOnly)
    $matrix = Get-BackendMatrix
    $requestedBackend = Resolve-RequestedBackend $BackendWasExplicit $Backend $env:OMNIVOICE_BACKEND
    $requestSource = if ($BackendWasExplicit) { '-Backend' }
        elseif (-not [string]::IsNullOrWhiteSpace($env:OMNIVOICE_BACKEND)) { 'OMNIVOICE_BACKEND' }
        else { 'default / domyslnie' }
    try { $controllers = @(Get-VideoControllers) }
    catch {
        if ($requestedBackend -ne 'cpu') { throw }
        Write-WarningMessage $_.Exception.Message
        $controllers = @()
    }
    $processorName = Get-ProcessorName
    $inventory = @(Get-HardwareInventory $controllers $processorName $matrix (Get-NvidiaCapabilities $controllers))
    $hardwareFingerprint = Get-HardwareFingerprint $controllers $processorName
    $windowsBuild = [Environment]::OSVersion.Version.Build
    $candidates = @(Get-EligibleAccelerators $inventory $matrix $windowsBuild)
    Show-HardwareSummary $inventory '' $null $requestedBackend $requestSource $windowsBuild
    $selection = Select-StartupAccelerator $candidates $matrix $requestedBackend -DetectOnly:$DetectOnly
    if ($DetectOnly) {
        if ($selection) {
            $profile = Get-BackendProfile $matrix $selection.ProfileKey
            Write-Step "$($selection.Name) ($($profile.display_name))"
        }
        Write-Step "Hardware only; the runtime was not tested or changed. / Tylko sprzet; nie zmieniano srodowiska."
        return
    }
    if (-not $selection) { return }
    while ($selection) {
        $selectedBackend = $selection.Backend
        $profile = Get-BackendProfile $matrix $selection.ProfileKey
        $script:SelectedAdapterName = if ($selectedBackend -eq 'cpu') { '' } else { $selection.Name }
        $script:SelectedRuntimeChoice = $null
        $script:ValidatedAccelerator = $null
        Write-Step "$($selection.Name) ($($profile.display_name)) selected. / Wybrano urzadzenie."
        if ($selectedBackend -eq 'cpu') {
            Write-Step "CPU is used for this launch; generation can be slower. / Wybrano procesor; generowanie moze byc wolniejsze."
        }
        $modeSelection = Resolve-PythonMode $Mode $ModeWasExplicit $profile
        if ($modeSelection.Mode -in @("Website", "Cancelled")) { return }
        $selectedMode = $modeSelection.Mode
        $systemPython = $modeSelection.SystemPython
        New-Item -ItemType Directory -Path $WorkDir -Force | Out-Null
        $activeRoot = Get-EnvironmentRootForMode $selectedMode
        $python = Get-EnvironmentPython $selectedMode $activeRoot
        if ($BootstrapOnly) {
            if (-not (Test-CompatiblePython $python $profile -ThrowOnTimeout)) {
                $python = Install-PythonBootstrapTransaction $selectedMode $systemPython $profile $activeRoot
            }

            $selectedMode | Set-Content -LiteralPath $ModeFile -Encoding ASCII
            Write-Host "Bootstrap test completed with $selectedMode Python: $python"
            return
        }

        $gpuFailure = $null
        try {
            $ready = Test-Runtime $python $selectedBackend $profile $hardwareFingerprint $activeRoot -Quick:(-not $InstallOnly)
        }
        catch [OperationCanceledException] { return }
        catch {
            if (-not (Test-AcceleratorUnavailableError $_.Exception)) { throw }
            # A matching PyTorch build which cannot reach its GPU is not a
            # corrupt Python environment. Offer a choice before any install.
            $ready = $false
            $gpuFailure = $_.Exception
        }
        if (-not $ready) {
            Show-LauncherConsole
            if (-not $gpuFailure -and $script:LastRuntimeError) {
                Write-Step "Runtime repair required: $script:LastRuntimeError"
            }
            try {
                $installed = Install-WithRecoveryChoice $selectedMode $systemPython $requestedBackend $selectedBackend $matrix $hardwareFingerprint `
                    -Selection $selection -Candidates $candidates -InitialFailure $gpuFailure
            }
            catch [OperationCanceledException] { return }
            if ($installed.PSObject.Properties['NextSelection']) {
                $selection = $installed.NextSelection
                continue
            }
            $python = $installed.Python
        }
        break
    }

    $selectedMode | Set-Content -LiteralPath $ModeFile -Encoding ASCII
    if ($InstallOnly) {
        Write-Host "Runtime installation and validation completed successfully: $python"
        Write-Host "Backend: $($profile.display_name)"
        return
    }
    $validatedDevice = if ($script:ValidatedAccelerator) { [string]$script:ValidatedAccelerator.device }
        elseif ($selectedBackend -eq 'cpu') { 'cpu' }
        else { throw 'The selected graphics device was not verified.' }
    Write-Host ""
    Write-Step "Starting OmniVoice with $($profile.display_name) on $validatedDevice at http://127.0.0.1:7860"
    $env:OMNIVOICE_ACTIVE_BACKEND = $selectedBackend
    $env:OMNIVOICE_ACTIVE_DEVICE = $validatedDevice
    Start-WebInterface $python $validatedDevice
}

function Invoke-Main {
    Set-Location -LiteralPath $ProjectRoot
    if ($SelfTest) { Invoke-SelfTest; return }
    if ($HardwareOnly) { Invoke-LauncherSession -DetectOnly; return }
    $launcherLock = Enter-LauncherLock
    try { Invoke-LauncherSession }
    finally { $launcherLock.Dispose() }
}

if ($MyInvocation.InvocationName -eq '.') { return }

try {
    Invoke-Main
    exit 0
}
catch {
    Write-Host ""
    Write-Host "[ERROR] $($_.Exception.Message)" -ForegroundColor Red
    Write-Host "Installation or startup failed. Run start.bat again to repair it." -ForegroundColor Red
    Write-Host "Instalacja lub uruchomienie nie powiodlo sie. Uruchom start.bat ponownie, aby naprawic srodowisko." -ForegroundColor Red
    exit 1
}
