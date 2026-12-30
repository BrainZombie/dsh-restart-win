<#
Launches the restart engine through Win32_Process.Create.

WMI creates the process under WmiPrvSE, outside the host process tree and its
job object, while keeping the caller's token. That keeps elevation intact: an
elevated DSH host still gets an elevated engine, whereas explorer.exe/WScript
drops it to Medium, where the host's command line cannot be read and its
process tree cannot be terminated.

Inputs arrive through the environment so the command line never passes through
a second shell parser:
  DSH_RESTART_WMI_COMMAND  full engine command line (required)
  DSH_RESTART_WMI_CWD      working directory for the engine (optional)
  DSH_RESTART_WMI_ENV      JSON array of NAME=VALUE entries (optional)
Output: one JSON object on stdout: { "returnValue": 0, "processId": N }.
#>
[CmdletBinding()]
param()

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$commandLine = [string]$env:DSH_RESTART_WMI_COMMAND
if ([string]::IsNullOrWhiteSpace($commandLine)) {
    [pscustomobject]@{ returnValue = -1; processId = 0; error = 'DSH_RESTART_WMI_COMMAND is empty' } | ConvertTo-Json -Compress
    exit 2
}

$methodArgs = @{ CommandLine = $commandLine }
$cwd = [string]$env:DSH_RESTART_WMI_CWD
if (-not [string]::IsNullOrWhiteSpace($cwd)) { $methodArgs.CurrentDirectory = $cwd }

$startupProperties = @{ ShowWindow = [uint16]0 }
$envJson = [string]$env:DSH_RESTART_WMI_ENV
if (-not [string]::IsNullOrWhiteSpace($envJson)) {
    try {
        $entries = @(ConvertFrom-Json -InputObject $envJson)
        if ($entries.Count -gt 0) { $startupProperties.EnvironmentVariables = [string[]]($entries | ForEach-Object { [string]$_ }) }
    } catch {
        [pscustomobject]@{ returnValue = -1; processId = 0; error = ('invalid DSH_RESTART_WMI_ENV: ' + $_.Exception.Message) } | ConvertTo-Json -Compress
        exit 2
    }
}
try {
    $startup = New-CimInstance -ClassName Win32_ProcessStartup -Namespace root/cimv2 -ClientOnly -Property $startupProperties
    $methodArgs.ProcessStartupInformation = $startup
} catch {
    # No Create call was made. Only this pre-dispatch failure is safe to retry.
    [pscustomobject]@{ returnValue = -1; processId = 0; error = $_.Exception.Message } | ConvertTo-Json -Compress
    exit 2
}

try {
    $result = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments $methodArgs -ErrorAction Stop
    $rv = [int]$result.ReturnValue
    $pidValue = [int]$result.ProcessId
    if ($rv -eq 0 -and $pidValue -gt 0) {
        [pscustomobject]@{ returnValue = $rv; processId = $pidValue } | ConvertTo-Json -Compress
        exit 0
    }
    [pscustomobject]@{ returnValue = $rv; processId = $pidValue; error = ('Win32_Process.Create returned ' + $rv) } | ConvertTo-Json -Compress
    exit 1
} catch {
    [pscustomobject]@{ returnValue = -1; processId = 0; error = $_.Exception.Message } | ConvertTo-Json -Compress
    exit 1
}
