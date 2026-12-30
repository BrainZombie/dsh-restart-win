# Only open and close a handle to this probe process. All other PIDs, access
# errors and task checks below are synthetic. Never invoke a stop or a task.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

$path = Join-Path (Split-Path -Parent $PSScriptRoot) 'scripts/dsh-restart.ps1'
$tokens = $null
$errors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$errors)
if ($errors.Count) { throw $errors[0].Message }
foreach ($name in 'Test-Elevation', 'Get-TerminateAccessError', 'Get-TargetElevation', 'Test-StopPermission', 'Test-StopAccessGate') {
  $matchesFound = $ast.FindAll({
    param($item)
    $item -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $item.Name -eq $name
  }, $true)
  if ($matchesFound.Count -ne 1) { throw "Expected one $name definition" }
  . ([scriptblock]::Create($matchesFound[0].Extent.Text))
}

function Assert-Check([bool]$Condition, [string]$Message) {
  if (-not $Condition) { throw $Message }
}

$real = Test-StopPermission $PID
Assert-Check ($real.verified -and $real.ok -and -not $real.denied) "native self probe failed: $($real.reason)"
Assert-Check ((Get-TargetElevation $PID) -eq [int]$real.elevated) 'target and caller elevation disagree on self'
Assert-Check ((Get-Process -Id $PID).Id -eq $PID) 'native probe must not stop the process'
Write-Host "ok   native PROCESS_TERMINATE self probe, elevated=$($real.elevated)"

$script:HostKind = 'web'
$script:TargetPid = 123
$script:MainPid = 456
$script:Stop = $false
$script:ViaTaskInner = $false
$script:steps = @()
$script:taskQueries = 0
$script:seenPid = 0
$script:admin = $false
$script:targetElevation = 0
$script:present = $true
$script:code = 5
function Test-Elevation { return [pscustomobject]@{ok = $true; elevated = $script:admin} }
function Get-TargetElevation([int]$Pid_) { return $script:targetElevation }
function Get-Process { param($Id, $ErrorAction) if ($script:present) { return [pscustomobject]@{ Id=$Id } } }
function Get-TerminateAccessError([int]$Pid_) {
  $script:seenPid = $Pid_
  if ($script:code -eq -1) { throw 'native probe unavailable' }
  if ($script:code -eq -2) { $script:present = $false; return 5 }
  return $script:code
}
function Add-Step($Name, $Detail, $State) { $script:steps += "$Name $State $Detail" }
function Get-TaskRegistered { $script:taskQueries++; return $true }

Assert-Check (-not (Test-StopAccessGate -BeforeVerify)) 'web: access denied must block before verification'
Assert-Check ($script:seenPid -eq 123 -and $script:steps[0] -match 'elev-gate fail.*PROCESS_TERMINATE.*Win32=5') 'web: wrong PID or reason'
Assert-Check ($script:taskQueries -eq 1 -and ($script:steps -match '-ViaTask').Count -eq 1) 'registered task is an explicit restart option'
$script:HostKind = 'desktop'
$script:admin = $true
$script:Stop = $true
$script:steps = @()
Assert-Check (-not (Test-StopAccessGate)) 'desktop: elevation must not override a real access denial'
Assert-Check ($script:seenPid -eq 456) 'desktop: check main process'
Assert-Check ($script:taskQueries -eq 1 -and ($script:steps -match '-ViaTask').Count -eq 0) 'stop-only must not suggest a full restart'
$script:Stop = $false
$script:ViaTaskInner = $true
Assert-Check (-not (Test-StopAccessGate)) 'denial on task path'
Assert-Check ($script:taskQueries -eq 1) 'do not suggest recursive task dispatch'
$script:code = 0
Assert-Check (Test-StopAccessGate) 'known granted access'
$script:admin = $false
$script:targetElevation = 1
$script:steps = @()
Assert-Check (-not (Test-StopAccessGate -BeforeVerify)) 'filtered engine must stop before verification even when a handle was granted'
Assert-Check ($script:steps[0] -match 'elev-gate fail.*宿主已提升') 'explain loss of elevation'
$script:targetElevation = -1
$script:steps = @()
Assert-Check (Test-StopAccessGate) 'unknown target elevation alone must not block'
Assert-Check ($script:steps[0] -match 'elev-gate warn') 'unknown target elevation is not affirmative'
$script:targetElevation = 0
$script:steps = @()
Assert-Check (Test-StopAccessGate) 'non-elevated caller can still restart a non-elevated host'
Assert-Check ($script:steps[0] -match 'elev-gate ok') 'matching non-elevated tokens and granted access'
foreach ($code in 87, -1) {
  $script:code = $code
  $script:steps = @()
  Assert-Check (Test-StopAccessGate) 'inconclusive probe keeps the normal checks'
  Assert-Check ($script:steps[0] -match 'elev-gate warn') 'inconclusive is not affirmative'
}
$script:code = -2
Assert-Check (Test-StopAccessGate) 'target can disappear while probing'
$script:seenPid = 0
Assert-Check (Test-StopAccessGate) 'already exited'
Assert-Check ($script:seenPid -eq 0) 'do not probe a missing process'
Write-Host 'ok   permission gates, task advice, unknown errors and process exit races'
