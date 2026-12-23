# probe-stale-shell.ps1
# 从引擎 AST 抽出 Get-JsonField / Get-StaleDesktopShells，用假的进程表验证冷启动残留壳判据：
#   - 同 exe、无 --type=、无 --user-data-dir=、无宿主子进程 → 命中残留壳
#   - GPU/renderer 子进程（--type=）忽略
#   - gui-smoke/deep-verify 的隔离实例（--user-data-dir=）忽略
#   - 仍有 dsh-desktop-host 子进程的活实例忽略（主进程和宿主行都不算残留）
#   - 不同安装路径、缺少创建时间、同一 exe 的子进程忽略
# 不启动/不杀任何真实进程；只读 AST 与内存假数据。
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

$engine = Join-Path (Split-Path $PSScriptRoot -Parent) 'scripts/dsh-restart.ps1'
if (-not (Test-Path -LiteralPath $engine)) { throw "找不到 $engine" }
$tokens = $null; $parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($engine, [ref]$tokens, [ref]$parseErrors)
Write-Host ("[1] ParseFile scripts/dsh-restart.ps1  errors={0}" -f $parseErrors.Count)
if ($parseErrors.Count -ne 0) { exit 1 }

function Get-FunctionText([string]$Name) {
  $hits = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $Name }, $true)
  if ($hits.Count -ne 1) { throw "期望恰好 1 个 $Name 定义，实际 $($hits.Count)" }
  return $hits[0].Extent.Text
}

. ([scriptblock]::Create((Get-FunctionText 'Get-JsonField')))
. ([scriptblock]::Create((Get-FunctionText 'Get-StaleDesktopShells')))
. ([scriptblock]::Create((Get-FunctionText 'Stop-StaleDesktopShells')))

$script:FakeRows = @()
$script:Steps = @()
function Find-DesktopHostRows { param([switch]$Refresh) return @($script:FakeRows) }
function Add-Step([string]$Name, [string]$Detail, [string]$State) {
  $script:Steps += [pscustomobject]@{ name = $Name; detail = $Detail; state = $State }
}

$script:failures = 0
function Assert-True([string]$Label, [bool]$Cond, [string]$Detail) {
  if ($Cond) { Write-Host ("      ok   {0}" -f $Label) }
  else { Write-Host ("      FAIL {0} - {1}" -f $Label, $Detail); $script:failures++ }
}
function New-Row([int]$Id, [int]$Parent, [string]$Exe, [string]$Cmd, $Created = (Get-Date '2026-12-24T01:55:00')) {
  return [pscustomobject]@{
    ProcessId      = $Id
    ParentProcessId = $Parent
    Name           = 'DeepSeek Harness.exe'
    ExecutablePath = $Exe
    CommandLine    = $Cmd
    CreationDate   = $Created
  }
}

try {
  $exe = 'C:\Program Files\DSH\DeepSeek Harness.exe'
  $other = 'C:\Other\DSH\DeepSeek Harness.exe'
  $script:FakeRows = @(
    (New-Row 100 10 $exe ('"' + $exe + '"')),
    (New-Row 101 100 $exe ('"' + $exe + '" --type=gpu-process --user-data-dir="C:\Users\x\AppData\Roaming\@deepseek-ai\dsh-desktop"')),
    (New-Row 102 10 $exe ('"' + $exe + '" --user-data-dir="C:\Temp\dsh-gui-smoke-123"')),
    (New-Row 103 10 $exe ('"' + $exe + '"')),
    (New-Row 104 103 $exe ('"' + $exe + '" --expose-internals C:\deepseekharness\resources\dsh-runtime\node_modules\@deepseek-ai\dsh-desktop-host\lib\index.js C:\deepseekharness\resources\dsh-runtime C:\Users\Administrator\.dsh\profiles\desktop')),
    (New-Row 105 10 $other ('"' + $other + '"')),
    (New-Row 106 10 'c:\program files\dsh\deepseek harness.exe' ('"' + $exe + '"')),
    (New-Row 107 100 $exe ('"' + $exe + '"')),
    (New-Row 108 10 $exe ('"' + $exe + '"') $null)
  )
  $res = @(Get-StaleDesktopShells -ExePath $exe)
  $pids = @($res | ForEach-Object { [int]$_.pid })
  Assert-True '只命中两个真正的残留主进程（100 与大小写不同的 106）' (($pids -join ',') -eq '100,106') ($pids -join ',')
  Assert-True 'GPU 子进程被忽略' (-not ($pids -contains 101)) ($pids -join ',')
  Assert-True '隔离 userData 实例被忽略' (-not ($pids -contains 102)) ($pids -join ',')
  Assert-True '有宿主子进程的活实例被忽略' (-not ($pids -contains 103) -and -not ($pids -contains 104)) ($pids -join ',')
  Assert-True '不同安装路径被忽略' (-not ($pids -contains 105)) ($pids -join ',')
  Assert-True '残留主进程的无 --type= 子进程被忽略' (-not ($pids -contains 107)) ($pids -join ',')
  Assert-True '缺少创建时间的进程被忽略' (-not ($pids -contains 108)) ($pids -join ',')
  Assert-True '结果包含 exe/start 等身份字段' ($res.Count -eq 2 -and $res[0].exe -eq $exe -and [string]$res[0].start -ne '') ($res | ConvertTo-Json -Compress)

  $script:FakeRows = @((New-Row 200 10 $other ('"' + $other + '"')))
  $none = @(Get-StaleDesktopShells -ExePath $exe)
  Assert-True '没有同 exe 残留时返回空数组' ($none.Count -eq 0) (($none | ForEach-Object { $_.pid }) -join ',')

  $script:FakeRows = @((New-Row 300 10 $exe ('"' + $exe + '"')))
  $script:Steps = @()
  $dry = Stop-StaleDesktopShells -ExePath $exe -DryRunOnly
  Assert-True '-DryRunOnly 只报告不杀进程' ($dry.ok -and $dry.found -eq 1 -and @($dry.killed).Count -eq 0) ($dry | ConvertTo-Json -Compress)
  $drySteps = @($script:Steps | Where-Object { $_.name -eq 'stale-gui' })
  Assert-True '-DryRunOnly 写入 stale-gui warn 步骤' ($drySteps.Count -eq 1 -and $drySteps[0].state -eq 'warn' -and $drySteps[0].detail -match '-DryRun') ($drySteps | ConvertTo-Json -Compress)
} finally {
  $script:FakeRows = @()
  $script:Steps = @()
}

if ($script:failures -ne 0) { Write-Host ("RESULT: FAIL（{0} 项）" -f $script:failures); exit 1 }
Write-Host 'RESULT: ALL PASS'
