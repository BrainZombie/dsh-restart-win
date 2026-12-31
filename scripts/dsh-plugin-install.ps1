#Requires -Version 5.1
<#
.SYNOPSIS
  dsh-restart-win 的插件安装通道：装一个插件而不把宿主弄坏。
  用于安装和升级插件。重建共享投影、查遮蔽是独立入口。

.DESCRIPTION
  为什么需要它（2026-11 本机实测过三次同族事故）：
    * 运行中 `pnpm add` / `dsh plugin add` 会整棵树重建（prune + relink），宿主正握着里面的路径，
      重写到一半就以 ENOENT 整个进程退出；
    * pnpm 每次 install 都把 `<DSH_HOME>\profiles\node_modules` 当 extraneous 清掉 —— 那是桌面宿主
      解析 `@deepseek-ai/*` 的**共享投影**，清掉后 App 连基础包都 import 不到，直接打不开；
    * 第三方插件把 `@deepseek-ai/*` 当普通依赖提升进 profile，**遮蔽** App 自带的同名包，
      settings 服务永远不注册，界面只剩「Web RPC failed」。

  安装流程
    空窗闸门 → 锁预检 → 备份工具 → 停机并复查 → 快照和安全修复 → pnpm add → 核验 → 拉起和健康检查
    安装失败后尝试冻结恢复。写入者或恢复结果不明时保留现场，不自动启动。

  所有路径都在运行时解析（`dsh-restart-win -Status -Json` 给出 exe / profile / node / pnpm），
  不接受任何一条写死的安装路径；解析失败就明确报错，不猜。

.EXAMPLE
  .\dsh-plugin-install.ps1 -CensusOnly
.EXAMPLE
  .\dsh-plugin-install.ps1 -Spec '@scope/some-plugin@1.2.3' -WhatIfPlan
.EXAMPLE
  .\dsh-plugin-install.ps1 -Spec '@scope/some-plugin@1.2.3' -Confirm -Detach
.EXAMPLE
  .\dsh-plugin-install.ps1 -RepairScope -Confirm      # 只重建共享投影
.EXAMPLE
  .\dsh-plugin-install.ps1 -CheckShadowed             # 只查遮蔽
.EXAMPLE
  .\dsh-plugin-install.ps1 -Spec './x.tgz' -OnDemand -Confirm   # 宿主由 agent 先停好，装完不拉起
#>
[CmdletBinding(DefaultParameterSetName = 'Install')]
param(
  # 要装的 spec：npm 名 / 带版本 / github: / 本地目录 / link: 路径
  [Parameter(ParameterSetName = 'Install')]
  [string]$Spec = '',

  # 只做一件修复事（与 -Spec 互斥）
  [Parameter(ParameterSetName = 'Repair')]
  [Alias('RepairSharedScope')]
  [switch]$RepairScope,
  [Parameter(ParameterSetName = 'Repair')]
  [switch]$CheckShadowed,

  # 会话空窗闸门
  [string]$SessionId = $(if ($env:DSH_SESSION_ID) { $env:DSH_SESSION_ID } else { '' }),
  [int]$QuietSec = 20,
  [int]$WaitQuietSec = 180,
  [switch]$Force,

  # 由外部维护者负责停机与拉起。install_plugin 工具默认用 -Detach。
  #   - 不做会话空窗闸门（调用方已停宿主，不存在「会话还在跑」）；
  #   - 不再 & engine -Stop / -Start（宿主要已经停了，-Stop 会失败退出）；
  #   - 不写续跑通知（`-Detach` 默认要写，这里由调用方决定）。
  # 确认停机后只验落盘，健康校验随启动交给调用方，报告 healthy=null。
  [Parameter(ParameterSetName = 'Install')]
  [switch]$OnDemand,

  # 动作
  [switch]$CensusOnly,
  [switch]$Confirm,
  [switch]$Detach,
  [switch]$WhatIfPlan,

  # 判定与修复
  [int]$HealthSec = 30,
  [switch]$Bundle,
  [switch]$SkipHealth,

  # 覆盖自动解析（一般不需要）
  [string]$Profile = '',
  [string]$DshHome = '',
  [string]$NodeExe = '',
  [string]$PnpmMjs = '',
  # pnpm 单次运行的上限。宿主已经停了，pnpm 卡住就等于整台机器一直关着，所以必须有上限：
  # 2026-11-25 实测 lockfile 17:50:38 就写完了，进程到 18:06 仍 0% CPU 挂着不退。
  [int]$PnpmTimeoutSec = 600,
  [string]$StateDir = '',
  [string]$Engine = '',

  [string]$Reason = '',
  [string]$TaskName = '',
  # 机器可读报告落盘（UTF-8，无 BOM）：调用方不用去解析控制台输出
  [string]$Report = ''
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

$script:Stamp = (Get-Date -Format 'yyyyMMdd-HHmmss-fff') + '-' + $PID
$script:LastProbe = ''

# ---------------------------------------------------------------- 解析（不写死任何安装路径）

function Get-Field {
  # StrictMode 2.0 下访问不存在的属性会抛异常；读引擎 JSON 一律走这里。
  param($Object, [string]$Name, $Default = $null)
  if ($null -eq $Object) { return $Default }
  $prop = $Object.PSObject.Properties[$Name]
  if ($prop -and $null -ne $prop.Value) { return $prop.Value }
  return $Default
}

function Resolve-FullPath {
  # 相对路径按 PowerShell 当前位置解析（不是进程 cwd），供报告/原子写/脱离子进程使用。
  param([string]$Path)
  if (-not $Path) { return $Path }
  if ([System.IO.Path]::IsPathRooted($Path)) { return [System.IO.Path]::GetFullPath($Path) }
  return [System.IO.Path]::GetFullPath((Join-Path (Get-Location).Path $Path))
}

function Write-Utf8FileAtomic {
  # 先写同目录临时文件再替换，读方永远看不到半截 JSON；显式无 BOM（PS 5.1 的
  # Set-Content -Encoding utf8 会写 BOM，Node 的 JSON.parse 会直接失败）。
  param([string]$Path, [string]$Text)
  $full = Resolve-FullPath $Path
  $dir = Split-Path -Path $full -Parent
  if ($dir -and -not (Test-Path -LiteralPath $dir)) {
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
  }
  $tmp = $full + '.tmp-' + [guid]::NewGuid().ToString('N')
  try {
    [System.IO.File]::WriteAllText($tmp, $Text, (New-Object System.Text.UTF8Encoding($false)))
    try { Move-Item -LiteralPath $tmp -Destination $full -Force }
    catch {
      [System.IO.File]::Copy($tmp, $full, $true)
      Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    }
  }
  finally {
    if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
  }
}

function ConvertTo-CmdLineArg {
  # 把单个 argv 元素拼成 Windows 命令行片段（cmd 批处理或计划任务参数）。
  param([string]$Value, [switch]$ForCmdFile)
  $v = if ($null -eq $Value) { '' } else { [string]$Value }
  if ($ForCmdFile) { $v = $v.Replace('%', '%%') }
  if ($v -eq '') { return '""' }
  if ($v -notmatch '[\s"&|<>^()%!]') { return $v }
  $escaped = [regex]::Replace($v, '(\\*)"', '$1$1\"')
  $escaped = [regex]::Replace($escaped, '(\\+)$', '$1$1')
  return '"' + $escaped + '"'
}

function Invoke-EngineJson {
  # 引擎的机器接口：stdout 是单个 JSON（契约 §3.3），stderr 是给人看的诊断。
  param([string[]]$EngineArgs)
  $pwshExe = (Get-Process -Id $PID).Path
  $tmp = Join-Path $env:TEMP ('dsh-plugin-install-status-' + [guid]::NewGuid().ToString('N') + '.json')
  try {
    $line = (@('-NoProfile', '-NonInteractive', '-File', ('"' + $script:Engine + '"'), '-Json') +
      @($EngineArgs | ForEach-Object { '"' + $_ + '"' }) +
      @('-ResultFile', ('"' + $tmp + '"'))) -join ' '
    Write-Verbose ('invoke: ' + $pwshExe + ' ' + $line)
    # 不用 `& $pwsh --flag` 直接拼数组：PowerShell 会把 -Json/-Status 当成**本进程**的参数绑定
    # （参数名撞车时直接绑错或报错），必须交给一个独立的命令行。
    $window = if ($env:OS -eq 'Windows_NT') { @{ WindowStyle = 'Hidden' } } else { @{ NoNewWindow = $true } }
    $proc = Start-Process -FilePath $pwshExe -ArgumentList $line -PassThru @window -Wait
    $lost = -not (Test-Path -LiteralPath $tmp)
    if ($lost) { $script:LastProbe = ('exit=' + $proc.ExitCode + ' file=' + $tmp + ' line=' + $line) ; return $null }
    $raw = Get-Content -LiteralPath $tmp -Raw -Encoding UTF8
    if (-not $raw) { $script:LastProbe = ('empty=' + $tmp); return $null }
    return ($raw | ConvertFrom-Json)
  }
  catch {
    $script:LastProbe = ('invoke-failed: ' + $_.Exception.Message)
    return $null
  }
  finally { if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue } }
}

function Resolve-Engine {
  <#
    只要**引擎脚本**（.ps1），不要 PATH 上的 CLI 垫片：垫片是 .cmd，拿它当 -File 参数交给 pwsh
    会得到 exit=64（"启动参数不合法"）。搜索顺序：环境变量 → 本包 scripts\ → PATH 上垫片旁
    （%LOCALAPPDATA%\dsh-restart\bin\ 下的引擎副本）。
  #>
  $envEngine = [string]$env:DSH_RESTART_ENGINE
  if ($envEngine -and (Test-Path -LiteralPath $envEngine)) { return $envEngine }
  $near = Join-Path $PSScriptRoot 'dsh-restart.ps1'
  if (Test-Path -LiteralPath $near) { return $near }
  $shim = Get-Command dsh-restart-win -ErrorAction SilentlyContinue
  if ($null -ne $shim -and $shim.Source) {
    $beside = Join-Path (Split-Path $shim.Source -Parent) 'dsh-restart.ps1'
    if (Test-Path -LiteralPath $beside) { return $beside }
  }
  throw '找不到引擎脚本 dsh-restart.ps1：用 -Engine 指定，或把它放在本脚本同级目录'
}

function Get-DshFacts {
  <#
    一次 -Status -Json 拿到宿主形态、安装根、profile、pnpm 与 node。
    dsh-restart-win 的 desktop 分支会实测端口、并从运行中的宿主 / 启动档案推导安装位置，
    所以「这台机器上 dsh 装在哪」以它为准 —— 本脚本不自己再写一套推导。
  #>
  $probeArgs = @('-Status')
  if ($Profile) { $probeArgs += @('-Profile', $Profile) }
  if ($Profile -eq 'web') { $probeArgs += @('-HostKind', 'web') }
  if ($DshHome) { $probeArgs += @('-DshHome', (Resolve-FullPath ([string]$DshHome))) }
  if ($stateDir) { $probeArgs += @('-StateDir', (Resolve-FullPath ([string]$stateDir))) }
  $st = Invoke-EngineJson -EngineArgs $probeArgs
  if (-not $st) { throw ('无法从 dsh-restart-win -Status -Json 取得机器事实（引擎不可用或输出不可解析）：' + [string]$script:LastProbe) }
  # 富对象在信封的 status 键下（契约 §3.3）；直接调用方若只拿到扁平结构也能用。
  $rich = $st
  if ($st.PSObject.Properties['status'] -and $st.status) { $rich = $st.status }
  $probeProfile = [string](Get-Field $rich 'profile' '')
  $probeHome = [string](Get-Field $rich 'dshHome' '')
  if (($Profile -and $probeProfile -and $Profile -ne $probeProfile) -or
      ($DshHome -and $probeHome -and (Resolve-FullPath $DshHome) -ne (Resolve-FullPath $probeHome))) {
    throw '引擎报告的 profile 或 DSH_HOME 与指定目标不同'
  }
  $facts = [ordered]@{
    hostKind     = [string](Get-Field $rich 'hostKind' '')
    profile      = $(if ($Profile) { $Profile } elseif ($probeProfile) { $probeProfile } else { 'desktop' })
    dshHome      = $(if ($DshHome) { Resolve-FullPath ([string]$DshHome) } elseif ($probeHome) { $probeHome } else { Join-Path $env:USERPROFILE '.dsh' })
    appRoot      = ''
    pnpm         = ''
    nodeExe      = ''
    nodeBin      = ''
    resolvedPort = (Get-Field $rich 'resolvedPort' 0)
    desktopApp   = [string](Get-Field $rich 'desktopApp' '')
    runtimeDir   = [string](Get-Field $rich 'runtimeDir' '')
    nodeFromHost = [string](Get-Field $rich 'nodeExe' '')
    pnpmFromHost = [string](Get-Field $rich 'pnpm' '')
  }
  $inst = $null
  $instancePnpm = ''
  $instances = @(Get-Field $rich 'instances' @())
  if ($instances.Count -gt 0) { $inst = $instances[0] }
  if ($inst) {
    if ($inst.PSObject.Properties['appRoot'] -and $inst.appRoot) { $facts.appRoot = [string]$inst.appRoot }
    if ($inst.PSObject.Properties['pnpm'] -and $inst.pnpm) { $instancePnpm = [string]$inst.pnpm }
    if ($inst.PSObject.Properties['nodeBin'] -and $inst.nodeBin) { $facts.nodeBin = [string]$inst.nodeBin }
  }
  if (-not $facts.appRoot) { $facts.appRoot = [string](Get-Field $rich 'appRoot' '') }
  # 宿主没在跑时 instances 为空：从 -Status 给出的 appRoot / desktopApp 推导安装根
  if (-not $facts.appRoot -and $facts.desktopApp) { $facts.appRoot = Split-Path -Path $facts.desktopApp -Parent }

  # node.exe：显式覆盖优先；否则先验证引擎/宿主给的路径存在，最后才退回 PATH 上的 node。
  if ($NodeExe) {
    $facts.nodeExe = $NodeExe
  }
  else {
    $nodeCandidates = [System.Collections.Generic.List[string]]::new()
    foreach ($cand in @(
        $facts.nodeFromHost,
        $(if ($facts.nodeBin) { Join-Path $facts.nodeBin 'node.exe' } else { '' }),
        $(if ($facts.appRoot) { Join-Path $facts.appRoot 'resources\runtime\bin\node.exe' } else { '' })
      )) {
      $text = [string]$cand
      if ($text -and -not $nodeCandidates.Contains($text)) { $nodeCandidates.Add($text) }
    }
    foreach ($cand in $nodeCandidates) {
      if (Test-Path -LiteralPath $cand -PathType Leaf) { $facts.nodeExe = $cand; break }
    }
    if (-not $facts.nodeExe) {
      $nodeCmd = Get-Command node -ErrorAction SilentlyContinue
      if ($nodeCmd) {
        $nodeSource = [string](Get-Field $nodeCmd 'Source' '')
        if ($nodeSource) { $facts.nodeExe = $nodeSource }
      }
    }
  }
  if (-not $facts.nodeExe) { throw '找不到 node.exe：宿主未运行且 PATH 上没有 node；用 -NodeExe 指定' }
  if (-not (Test-Path -LiteralPath $facts.nodeExe -PathType Leaf)) { throw ('node.exe 不可用：' + $facts.nodeExe) }

  # pnpm.mjs：显式 -PnpmMjs 优先；否则按「引擎实测存在（pnpmResolved，桌面版优先自带）
  # → 运行实例自带 → status.pnpm → appRoot 两种布局」顺序取第一个真实存在的文件。
  # 不能先信 status.pnpm：解包布局/版本变化时它可能指向不存在的官方路径。
  $pnpmCandidates = [System.Collections.Generic.List[string]]::new()
  foreach ($cand in @(
      [string](Get-Field $rich 'pnpmResolved' ''),
      $instancePnpm,
      $facts.pnpmFromHost,
      $(if ($facts.appRoot) { Join-Path $facts.appRoot 'resources\runtime\primary-runtime\dependencies\pnpm\bin\pnpm.mjs' } else { '' }),
      $(if ($facts.appRoot) { Join-Path $facts.appRoot 'resources\app\runtime\primary-runtime\dependencies\pnpm\bin\pnpm.mjs' } else { '' })
    )) {
    $text = [string]$cand
    if ($text -and -not $pnpmCandidates.Contains($text)) { $pnpmCandidates.Add($text) }
  }
  if ($PnpmMjs) {
    $facts.pnpm = $PnpmMjs
  }
  else {
    $facts.pnpm = ''
    foreach ($cand in $pnpmCandidates) {
      if (Test-Path -LiteralPath $cand -PathType Leaf) { $facts.pnpm = $cand; break }
    }
    if (-not $facts.pnpm -and $pnpmCandidates.Count -gt 0) { $facts.pnpm = $pnpmCandidates[0] }
  }
  if (-not $facts.pnpm -or -not (Test-Path -LiteralPath $facts.pnpm -PathType Leaf)) {
    $tried = if ($pnpmCandidates.Count -gt 0) { '；候选：' + ($pnpmCandidates -join '；') } else { '' }
    throw ('找不到 pnpm.mjs：' + $(if ($facts.pnpm) { $facts.pnpm } else { '(未解析)' }) + $tried + '；用 -PnpmMjs 指定')
  }
  $facts.profileDir = Join-Path $facts.dshHome ('profiles\' + $facts.profile)
  return [pscustomobject]$facts
}

if ($Profile -and ($Profile -in '.', '..' -or $Profile -match '[\\/:*?"<>|]')) { throw 'Profile 必须是单个目录名' }
if ($Spec -match '^[-\s]|[\r\n"]') { throw '无效的插件 spec' }
$engineCandidate = if ($Engine) { $Engine } else { Resolve-Engine }
$script:Engine = Resolve-FullPath ([string]$engineCandidate)
if (-not (Test-Path -LiteralPath $script:Engine)) { throw ('引擎脚本不存在：' + $script:Engine) }
$stateDirCandidate = if ($StateDir) { $StateDir } elseif ($env:DSH_RESTART_HOME) { $env:DSH_RESTART_HOME } else { Join-Path $env:LOCALAPPDATA 'dsh-restart' }
$stateDir = Resolve-FullPath ([string]$stateDirCandidate)
$Facts = [pscustomobject](Get-DshFacts)
$profileDir = $Facts.profileDir
$dshHome = $Facts.dshHome
$nodeExe = Resolve-FullPath $Facts.nodeExe
$pnpmMjs = Resolve-FullPath $Facts.pnpm
$script:LockHelper = Join-Path $PSScriptRoot 'profile-lock.mjs'
$engineCtxParams = @{
  Profile  = [string]$Facts.profile
  DshHome  = (Resolve-FullPath ([string]$dshHome))
  StateDir = (Resolve-FullPath ([string]$stateDir))
}
$engineCtxArgs = @('-Profile', [string]($engineCtxParams['Profile']), '-DshHome', [string]($engineCtxParams['DshHome']), '-StateDir', [string]($engineCtxParams['StateDir']))
# Automatic host detection may change once Desktop or web is no longer running.
if ($Facts.hostKind -in 'web','desktop') {
  $engineCtxParams.HostKind = $Facts.hostKind
  $engineCtxArgs += @('-HostKind', $Facts.hostKind)
  if ($Facts.hostKind -eq 'web' -and [int]$Facts.resolvedPort -gt 0) {
    $engineCtxParams.Port = [int]$Facts.resolvedPort
    $engineCtxArgs += @('-Port', [string]$Facts.resolvedPort)
  }
}
$logPath = Join-Path $stateDir "dsh-plugin-install-$($script:Stamp).log"
# -Report 是调用方（install_plugin / 自动化）指定的结果路径：它拿不到子进程的 stamp，
# 只能按这个路径去读。默认名只在没人指定时用。
$resultPathCandidate = if ($Report) { $Report } else { Join-Path $stateDir "dsh-plugin-install-$($script:Stamp).json" }
$resultPath = Resolve-FullPath ([string]$resultPathCandidate)
$snapDir = Join-Path $stateDir "dsh-plugin-install-$($script:Stamp).snapshot"
$noticePath = Join-Path $dshHome '.smart-restart\pending-notice.json'

if (-not $Reason) { $Reason = if ($Spec) { "installed $Spec" } else { 'dsh-plugin-install' } }

# 控制台编码：本机是中文 Windows，宿主/终端是 UTF-8，而控制台默认 OEM 代码页（GBK），
# 中文会以乱码落到日志里；-Report 再把机器可读结果写成 UTF-8 文件。
try {
  [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false)
  $OutputEncoding = New-Object System.Text.UTF8Encoding($false)
} catch { }

function Get-Fact {
  # 机器事实对象的取值器：缺字段时给默认值，而不是在 StrictMode 下抛异常。
  param([string]$Name, $Default = '')
  return [string](Get-Field $Facts $Name $Default)
}

function Write-Log {
  param([string]$Message)
  $line = '[{0}] {1}' -f (Get-Date -Format 'HH:mm:ss'), $Message
  if (-not (Test-Path -LiteralPath $stateDir)) { New-Item -ItemType Directory -Path $stateDir -Force | Out-Null }
  Add-Content -LiteralPath $logPath -Value $line -Encoding utf8
  Write-Host $line
}

function Set-MachineConfig {
  <#
    把这份机器事实落盘到 <StateDir>\machine.json。App 装在非默认目录、又正好停着时，
    引擎靠它才能找到 exe（否则只能靠用户 -Record 或登记处反查）。写失败不影响本次流程。
  #>
  param($Facts)
  try {
    if (-not $Facts.desktopApp -or -not (Test-Path -LiteralPath $Facts.desktopApp)) { return }
    $payload = [ordered]@{
      version     = 1
      writtenAt   = (Get-Date).ToString('o')
      hostKind    = [string]$Facts.hostKind
      profile     = [string]$Facts.profile
      dshHome     = [string]$Facts.dshHome
      appRoot     = [string]$Facts.appRoot
      desktopApp  = [string]$Facts.desktopApp
      desktopAppSource = 'dsh-repair'
      runtimeDir  = [string]$Facts.runtimeDir
      pnpm        = [string]$Facts.pnpm
      nodeExe     = [string]$Facts.nodeExe
    }
    $path = Join-Path $stateDir 'machine.json'
    Write-Utf8FileAtomic -Path $path -Text (($payload | ConvertTo-Json -Depth 4) + "`n")
  } catch { }
}

function Get-SpecPackageName {
  param([string]$Value)
  if ($Value -match '^(link:|file:)') {
    $path = $Value -replace '^(link:|file:)', ''
    $pj = Join-Path $path 'package.json'
    if (Test-Path -LiteralPath $pj) {
      try {
        $pkg = Get-Content -LiteralPath $pj -Raw -Encoding UTF8 | ConvertFrom-Json
        $nameProp = $pkg.PSObject.Properties['name']
        if ($nameProp -and $nameProp.Value) { return [string]$nameProp.Value }
      } catch { }
    }
    return $null
  }
  # 裸本地目录（C:\tools\foo、.\foo）：按它的 package.json.name 解析。
  # 直接把路径当包名会让落盘检查永远找不到目录（实测：pnpm 装出 @local/some-plugin，
  # 检查器却拿本地目录名去 node_modules 里找）。
  if ([System.IO.Path]::IsPathRooted($Value) -or $Value -match '^\.{1,2}[\\/]') {
    if (Test-Path -LiteralPath $Value -PathType Container) {
      $pj = Join-Path $Value 'package.json'
      if (Test-Path -LiteralPath $pj) {
        try {
          $pkg = Get-Content -LiteralPath $pj -Raw -Encoding UTF8 | ConvertFrom-Json
          $nameProp = $pkg.PSObject.Properties['name']
          if ($nameProp -and $nameProp.Value) { return [string]$nameProp.Value }
        } catch { }
      }
    }
    return $null
  }
  if ($Value -match '^(github:|git\+|https?:)') { return $null }
  if ($Value.StartsWith('@')) {
    $second = $Value.IndexOf('@', 1)
    if ($second -gt 0) { return $Value.Substring(0, $second) }
    return $Value
  }
  $at = $Value.IndexOf('@')
  if ($at -gt 0) { return $Value.Substring(0, $at) }
  return $Value
}

function Set-BundleEntry([string]$Pkg) {
  # 把包名挂进 dsh.profile.bundles（唯一激活开关）。改前备份到 profile 之外，改后回读断言。
  if (-not $Pkg) { return 'skipped-no-name' }
  $pjPath = Join-Path $profileDir 'package.json'
  if (-not (Test-Path -LiteralPath $pjPath)) { return 'no-profile-package-json' }
  $raw = Get-Content -LiteralPath $pjPath -Raw -Encoding UTF8
  $json = $raw | ConvertFrom-Json
  $dshNode = Get-Field $json 'dsh' $null
  $profileNode = Get-Field $dshNode 'profile' $null
  $bundles = @(Get-Field $profileNode 'bundles' @())
  if ($bundles -contains $Pkg) { return 'already' }

  $backupRoot = Join-Path $dshHome ('profile-backups\' + [string]$Facts.profile + '-' + $script:Stamp)
  New-Item -ItemType Directory -Path $backupRoot -Force | Out-Null
  Copy-Item -LiteralPath $pjPath -Destination (Join-Path $backupRoot 'package.json') -Force

  $m = [regex]::Match($raw, '"bundles"\s*:\s*\[(?:\s*"(?:\\.|[^"\\])*"\s*,?)*\s*\]')
  if (-not $m.Success) { return 'no-array' }
  $at = $raw.Substring(0, $m.Index + $m.Length - 1).TrimEnd().Length
  $comma = if ($bundles.Count -gt 0) { ',' } else { '' }
  $next = $raw.Substring(0, $at) + "$comma`n      `"$Pkg`"" + $raw.Substring($at)

  $ok = $false
  try {
    $check = $next | ConvertFrom-Json
    $checkDsh = Get-Field $check 'dsh' $null
    $checkProfile = Get-Field $checkDsh 'profile' $null
    $after = @(Get-Field $checkProfile 'bundles' @())
    $jsonDeps = Get-Field $json 'dependencies' $null
    $checkDeps = Get-Field $check 'dependencies' $null
    $jsonDepCount = if ($null -ne $jsonDeps) { @($jsonDeps.PSObject.Properties).Count } else { 0 }
    $checkDepCount = if ($null -ne $checkDeps) { @($checkDeps.PSObject.Properties).Count } else { 0 }
    $ok = ($after -contains $Pkg) -and
          ($after.Count -eq $bundles.Count + 1) -and
          ([string](Get-Field $check 'name' '') -eq [string](Get-Field $json 'name' '')) -and
          ($checkDepCount -eq $jsonDepCount)
  }
  catch { $ok = $false }

  if (-not $ok) { return 'verify-failed' }
  Write-Utf8FileAtomic -Path $pjPath -Text $next
  return 'added'
}

<#
  会话空窗闸门。
  会话库是 <DshHome>\sessions\<workspace>\<sessionId>\session.v4.jsonl.zstd，
  正文是 zstd 压缩的，脚本不去解压：一次真实回合里这个文件会边跑边写，
  所以「mtime 安静 N 秒」足以判定该会话不在干活。
  局限：一个回合卡在长工具调用里、且工具不产生任何写入时，会被误判为空闲；
        所以闸门之外还有宿主健康校验与快照回滚兜底。
#>
function Get-SessionCensus {
  $root = Join-Path $dshHome 'sessions'
  $now = Get-Date
  $rows = [System.Collections.Generic.List[object]]::new()
  if (-not (Test-Path -LiteralPath $root)) { return $rows }
  $files = Get-ChildItem -LiteralPath $root -Recurse -File -Filter 'session*.jsonl*' -ErrorAction SilentlyContinue
  foreach ($f in $files) {
    $age = ($now - $f.LastWriteTime).TotalSeconds
    if ($age -gt 3600) { continue }   # 一小时没动的不参与判定
    $id = Split-Path $f.DirectoryName -Leaf
    $rows.Add([pscustomobject]@{
        sessionId = $id
        workspace = Split-Path (Split-Path $f.DirectoryName -Parent) -Leaf
        ageSec    = [math]::Round($age, 1)
        busy      = ($age -lt $QuietSec)
        self      = ($SessionId -and ($id -eq $SessionId -or $id -eq "session-$SessionId"))
      })
  }
  return ($rows | Sort-Object ageSec)
}

function Show-Census {
  param($Rows)
  if (-not $Rows -or @($Rows).Count -eq 0) { Write-Host '  （没有活跃会话）'; return }
  foreach ($r in @($Rows)) {
    $tag = if ($r.self) { '自身' } elseif ($r.busy) { '在跑' } else { '安静' }
    Write-Host ("  {0,-6} {1,7:N1}s  {2}  {3}" -f $tag, $r.ageSec, $r.sessionId, $r.workspace)
  }
}

function Wait-InstallWindow {
  $deadline = (Get-Date).AddSeconds($WaitQuietSec)
  while ($true) {
    $rows = @(Get-SessionCensus)
    $others = @($rows | Where-Object { $_.busy -and -not $_.self })
    if ($others.Count -eq 0) {
      Write-Log "闸门通过：除自身外没有会话在写（quiet=${QuietSec}s）"
      Show-Census $rows
      return $true
    }
    if ((Get-Date) -ge $deadline) {
      Write-Log "闸门超时：仍有 $($others.Count) 个会话在跑（等待 ${WaitQuietSec}s）"
      Show-Census $rows
      return $false
    }
    Write-Log ("闸门等待：{0} 个会话在跑，10s 后重试" -f $others.Count)
    Start-Sleep -Seconds 10
  }
}

function Get-AuthUrlPort {
  # 引擎每次成功拉起都会把新实例的访问地址写进 web-auth-url.txt（字段含 port）。
  # Desktop 实例是动态端口：写死 -Port 会把「已经起来了」误判成「不健康」。
  # 只认本次停机之后写入的那份，避免上个实例的旧文件冒充。
  $authFile = Join-Path $stateDir 'web-auth-url.txt'
  if (-not (Test-Path -LiteralPath $authFile)) { return $null }
  try {
    if ($script:StopTime) {
      if ((Get-Item -LiteralPath $authFile).LastWriteTime -lt $script:StopTime) { return $null }
    }
    $j = Get-Content -LiteralPath $authFile -Raw | ConvertFrom-Json
    $port = Get-Field $j 'port' $null
    if ($port) { return [int]$port }
  }
  catch { }
  return $null
}

function Get-DshListenPorts {
  # 兜底：找宿主进程自己的监听端口。判据是「可执行文件在安装根下」或进程名像 dsh/DeepSeek，
  # 不依赖某个具体的安装目录名（不同机器可能装在别处）。
  $found = [System.Collections.Generic.List[int]]::new()
  try {
    foreach ($c in (Get-NetTCPConnection -State Listen -ErrorAction SilentlyContinue)) {
      if ($found.Contains([int]$c.LocalPort)) { continue }
      $p = Get-Process -Id $c.OwningProcess -ErrorAction SilentlyContinue
      if (-not $p) { continue }
      $exe = ''
      try { $exe = [string]$p.Path } catch { }
      $underRoot = ($Facts.appRoot -and $exe -and $exe.StartsWith($Facts.appRoot, [System.StringComparison]::OrdinalIgnoreCase))
      if ($underRoot -or $p.ProcessName -like 'dsh*' -or $p.ProcessName -like 'DeepSeek*') {
        $found.Add([int]$c.LocalPort)
      }
    }
  }
  catch { }
  return $found
}

function Test-PortServesDsh([int]$p) {
  try {
    $iwr = Get-Command Invoke-WebRequest -ErrorAction Stop
    $params = @{ Uri = "http://127.0.0.1:$p/"; TimeoutSec = 3; ErrorAction = 'Stop' }
    if ($iwr.Parameters.ContainsKey('SkipHttpErrorCheck')) {
      $params['SkipHttpErrorCheck'] = $true
    }
    elseif ($iwr.Parameters.ContainsKey('UseBasicParsing')) {
      $params['UseBasicParsing'] = $true
    }
    $r = Invoke-WebRequest @params
    return ($r.StatusCode -in 200, 401, 403)
  }
  catch {
    try {
      $resp = $_.Exception.Response
      if ($resp -and $resp.StatusCode) {
        $code = [int]$resp.StatusCode
        return ($code -in 200, 401, 403)
      }
    } catch { }
    return $false
  }
}

function Test-HostHealthy {
  if ($SkipHealth) { return $true }
  $deadline = (Get-Date).AddSeconds($HealthSec)
  while ((Get-Date) -lt $deadline) {
    $cand = [System.Collections.Generic.List[int]]::new()
    $authPort = Get-AuthUrlPort
    if ($authPort) { $cand.Add($authPort) }
    foreach ($p in (Get-DshListenPorts)) { if (-not $cand.Contains($p)) { $cand.Add($p) } }
    if ($Facts.resolvedPort -and -not $cand.Contains([int]$Facts.resolvedPort)) { $cand.Add([int]$Facts.resolvedPort) }

    foreach ($p in $cand) {
      $listen = $null
      try { $listen = Get-NetTCPConnection -LocalPort $p -State Listen -ErrorAction SilentlyContinue } catch { }
      if (-not $listen) { continue }
      if (Test-PortServesDsh $p) {
        $script:HealthyPort = $p
        Write-Log ("健康校验命中端口 {0}（候选 {1}）" -f $p, ($cand -join ','))
        return $true
      }
    }
    Start-Sleep -Seconds 2
  }
  return $false
}

# Keep the guard and recovery engine outside the tree pnpm may relink, even on a self-upgrade.
function Save-RecoveryEngine {
  $root = (Resolve-FullPath $profileDir).TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar
  if (-not $script:Engine.StartsWith($root, [StringComparison]::OrdinalIgnoreCase)) { return }
  $src = Split-Path -Parent (Split-Path -Parent $script:Engine)
  $dst = Join-Path $snapDir '.engine'
  $engineFile = 'scripts/' + (Split-Path -Leaf $script:Engine)
  foreach ($rel in @($engineFile,'scripts/dsh-ctrlc-sender.ps1','lib/desktop-verify.mjs','package.json')) {
    $source = Join-Path $src $rel
    $target = Join-Path $dst $rel
    if (-not (Test-Path -LiteralPath $source -PathType Leaf)) { continue }
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $target))
    [IO.File]::Copy($source, $target, $false)
  }
  $saved = Join-Path $dst $engineFile
  if ((Get-FileHash -LiteralPath $saved).Hash -ne (Get-FileHash -LiteralPath $script:Engine).Hash) { throw '备份引擎不一致' }
  $script:Engine = $saved
}

function Invoke-ProfileLock([string]$Phase, [switch]$AfterStart) {
  # Only the guard's structured output is reportable. Never forward a raw lock or a registry error.
  $body = $null
  try {
    $extra = @()
    if ($AfterStart) { $extra += 'after-start' }
    if ($Phase -eq 'seal' -and $Bundle) { $extra += 'bundle' }
    $raw = & $nodeExe $script:LockHelper $Phase $profileDir $snapDir $Spec $pnpmMjs @extra 2>$null
    $code = $LASTEXITCODE
    $body = ($raw -join '') | ConvertFrom-Json -ErrorAction Stop
    if ($body.phase -ne $Phase -or $body.ok -isnot [bool] -or ($body.ok -and $code -ne 0)) { $body = $null }
  } catch { $body = $null }
  if ($null -eq $body) {
    $body = [pscustomobject]@{ ok=$false; phase=$Phase; issues=@(@{code='guard-unavailable'}); repairs=@(); checked=0 }
  }
  return $body
}

function Confirm-ProfileLock([string]$Phase, [switch]$AfterStart) {
  $answer = Invoke-ProfileLock $Phase -AfterStart:$AfterStart
  $lockChecks[$Phase] = $answer
  $steps.Add([pscustomobject]@{step="lock-$Phase"; code=$(if ($answer.ok) {0} else {1})})
  if (-not $answer.ok) {
    $why = @($answer.issues | ForEach-Object { $_.code } | Select-Object -Unique -First 5) -join ', '
    throw "pnpm 锁检查失败 ($Phase) $why"
  }
}

function Assert-HostStopped {
  $probe = Invoke-EngineJson -EngineArgs (@('-Status') + $engineCtxArgs)
  if (-not $probe) { throw '无法确认宿主已停机' }
  $status = Get-Field $probe 'status' $probe
  if ((Get-Field $status 'profile') -ne $Facts.profile -or (Get-Field $status 'hostKind') -ne $Facts.hostKind -or
      (Resolve-FullPath (Get-Field $status 'dshHome')) -ne (Resolve-FullPath $dshHome) -or
      ($engineCtxParams.ContainsKey('Port') -and (Get-Field $status 'resolvedPort') -ne $engineCtxParams.Port)) {
    throw '停机复检时宿主身份与原目标不符'
  }
  if (-not $status.PSObject.Properties['instances'] -or (Get-Field $status 'serving' $false) -or
      @(Get-Field $status 'instances' @()).Count -gt 0 -or (Get-Field $status 'cimOk' $true) -eq $false) {
    throw '目标宿主可能仍在运行，禁止修改依赖'
  }
}

function Invoke-InstallPnpm([string]$Label, [string[]]$Arguments, [int]$LimitSec) {
  $prefix = Join-Path $stateDir ("dsh-plugin-install-$($script:Stamp).$Label")
  $line = (@($pnpmMjs) + $Arguments | ForEach-Object { ConvertTo-CmdLineArg ([string]$_) }) -join ' '
  $window = if ($env:OS -eq 'Windows_NT') { @{ WindowStyle = 'Hidden' } } else { @{ NoNewWindow = $true } }
  $process = Start-Process -FilePath $nodeExe -ArgumentList $line -WorkingDirectory $profileDir -PassThru @window -RedirectStandardOutput "$prefix.out.log" -RedirectStandardError "$prefix.err.log"
  $script:WriterActive = $true
  try {
    # Windows PowerShell 5.1 can drop ExitCode unless the process handle is
    # retained before WaitForExit. A missing exit code is never a success.
    [void]$process.Handle
    $waitMs = [Math]::Max(1, [Math]::Min(2147483, $LimitSec)) * 1000
    if ($process.WaitForExit($waitMs)) {
      $script:WriterActive = $false
      if ($null -eq $process.ExitCode) { throw '未取得 pnpm 的退出码' }
      return $process.ExitCode
    }
    Write-Log "pnpm $Label 超时，终止进程树，退出码记 124"
    try { $process.Kill($true) }
    catch {
      # Windows PowerShell 5.1 has no Kill(entireProcessTree).
      if (-not $process.HasExited) {
        $taskkill = Join-Path ([Environment]::SystemDirectory) 'taskkill.exe'
        & $taskkill /PID $process.Id /T /F 2>&1 | Out-Null
        if ($LASTEXITCODE -ne 0) { throw '无法确认 pnpm 进程树已终止' }
      }
    }
    if ($process.WaitForExit(10000)) { $script:WriterActive = $false }
    return 124
  } finally { $process.Dispose() }
}

function Restore-Snapshot([switch]$AfterStart) {
  try {
    if ($script:WriterActive) { throw 'pnpm 退出未确认，禁止重叠写入' }
    Assert-HostStopped
    Confirm-ProfileLock 'rollback' -AfterStart:$AfterStart
    if (Get-Field $lockChecks.rollback 'fresh' $false) { throw '原来没有锁，只还原了清单和工作区，请人工核对安装树' }
    $code = Invoke-InstallPnpm 'restore' @('install','--frozen-lockfile') $PnpmTimeoutSec
    $steps.Add([pscustomobject]@{step='pnpm-restore'; code=$code})
    if ($code -ne 0) { throw "pnpm 恢复失败，退出码 $code" }
    Confirm-ProfileLock 'restored'
    return $true
  } catch {
    Write-Log ('快照恢复未完成：' + $_.Exception.Message)
    return $false
  }
}

function Start-InstalledHost {
  if (-not $OnDemand) {
    Write-Log '拉起宿主'
    try {
      & $script:Engine -Start @engineCtxParams | Out-Null
      $code = $LASTEXITCODE
      $steps.Add([pscustomobject]@{step='start'; code=$code})
      if ($code -ne 0) { throw "引擎启动失败，退出码 $code" }
      return (Test-HostHealthy)
    } catch {
      Write-Log ('启动或健康检查失败：' + $_.Exception.Message)
      return $false
    }
  }
}

<#
  写续跑通知（停机之前调用）。
  契约：{ sessionId, reason, when(ISO8601 以 Z 结尾), attempts, extra{package,resultPath,logPath} }
  - 键序固定 sessionId → reason → when → attempts → extra；宿主的 waker 按这份契约读。
  - 先写同目录 pending-notice.json.tmp（UTF-8 无 BOM），再 Move-Item -Force 覆盖正式文件：
    waker 永远看不到半截 JSON；失败时清掉 .tmp，不留残渣。
#>
function Write-PendingNoticeSafe {
  if (-not $SessionId) {
    Write-Log '未拿到会话 id，跳过续跑通知'
    return
  }
  # 通知里的 sessionId 必须是 DSH 认的规范形态 `session-<id>`：waker 拿它直接调
  # sessionPersistence.stat()/agents.resume()，裸 uuid 会被判 not found 并归档成
  # dropped。两种输入都收，统一写成规范形态（2026-11-25 实测）。
  $noticeSessionId = 'session-' + ($SessionId -replace '^session-', '')
  $tmpPath = $noticePath + '.tmp'
  try {
    $dir = Split-Path $noticePath -Parent
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $noticePkg = if ($pkgName) { $pkgName } elseif ($Spec) { Get-SpecPackageName $Spec } else { $null }
    $payload = [ordered]@{
      sessionId = $noticeSessionId
      reason    = $Reason
      when      = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
      attempts  = 0
      extra     = [ordered]@{
        package    = $noticePkg
        resultPath = $resultPath
        logPath    = $logPath
      }
    } | ConvertTo-Json -Compress -Depth 4
    [System.IO.File]::WriteAllText($tmpPath, $payload, [System.Text.UTF8Encoding]::new($false))
    Move-Item -LiteralPath $tmpPath -Destination $noticePath -Force
    Write-Log "已写续跑通知 $noticePath（attempts=0，停机前写；waker 起来后消费）"
  }
  catch {
    if (Test-Path -LiteralPath $tmpPath) { Remove-Item -LiteralPath $tmpPath -Force -ErrorAction SilentlyContinue }
    Write-Log ('写续跑通知失败：' + $_.Exception.Message)
  }
}

$pkgName = if ($Spec) { Get-SpecPackageName $Spec } else { $null }

Write-Host ("机器事实：hostKind={0}  profile={1}  home={2}" -f $Facts.hostKind, $Facts.profile, $dshHome)
Write-Host ("  engine={0}" -f $script:Engine)
Write-Host ("  profileDir={0}" -f $profileDir)
Write-Host ("  node={0}" -f $nodeExe)
Write-Host ("  pnpm={0}" -f $pnpmMjs)
if ($Facts.appRoot) { Write-Host ("  appRoot={0}" -f $Facts.appRoot) }

# dsh-config：把探测到的机器事实落盘（引擎的 Resolve-DesktopAppPath 优先读它）。可选、失败不阻塞。
if ($Confirm -and ($RepairScope -or $CheckShadowed)) { Set-MachineConfig -Facts $Facts }

# ---------------------------------------------------------------- 只读/单项模式

if ($CensusOnly) {
  Write-Host "会话库 $(Join-Path $dshHome 'sessions')："
  Show-Census (Get-SessionCensus)
  Write-Host ''
  Write-Host ("判定：quiet=${QuietSec}s，自身 sessionId='" + $(if ($SessionId) { $SessionId } else { '(未指定)' }) + "'")
  if ($Report) {
    $census = @(Get-SessionCensus | ForEach-Object { [ordered]@{ sessionId = $_.sessionId; workspace = $_.workspace; ageSec = $_.ageSec; busy = $_.busy; self = $_.self } })
    $censusPayload = [ordered]@{ mode = 'census'; quietSec = $QuietSec; dshHome = $dshHome; sessions = $census }
    Write-Utf8FileAtomic -Path $Report -Text (($censusPayload | ConvertTo-Json -Depth 5) + "`n")
    Write-Host ("报告 $Report")
  }
  return
}

if ($RepairScope -or $CheckShadowed) {
  $modeFlag = if ($RepairScope) { '-RepairSharedScope' } else { '-CheckShadowed' }
  $engineArgs = @($modeFlag, '-Json') + $engineCtxArgs
  if (-not $Confirm) {
    Write-Host '未加 -Confirm，什么都不做。将执行：'
    Write-Host ("  {0} {1}" -f $script:Engine, ($engineArgs -join ' '))
    return
  }
  $pwshExe = (Get-Process -Id $PID).Path
  $engineResultTmp = ''
  if ($Report) {
    $reportDir = Split-Path -Path (Resolve-FullPath $resultPath) -Parent
    if ($reportDir -and -not (Test-Path -LiteralPath $reportDir)) {
      New-Item -ItemType Directory -Path $reportDir -Force | Out-Null
    }
    $engineResultTmp = Join-Path $reportDir ('.dsh-plugin-install-result-' + [guid]::NewGuid().ToString('N') + '.json')
    $engineArgs += @('-ResultFile', $engineResultTmp)
  }
  $out = & $pwshExe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $script:Engine @engineArgs
  $code = if ($null -ne $LASTEXITCODE) { [int]$LASTEXITCODE } else { 0 }
  $out | ForEach-Object { Write-Host $_ }
  if ($Report) {
    try {
      $reportText = ''
      if ($engineResultTmp -and (Test-Path -LiteralPath $engineResultTmp)) {
        $reportText = [System.IO.File]::ReadAllText($engineResultTmp)
      }
      if ([string]::IsNullOrWhiteSpace($reportText)) {
        $stdoutText = (@($out | ForEach-Object { [string]$_ }) -join "`n").Trim()
        if ($stdoutText) {
          try {
            $parsedOut = $stdoutText | ConvertFrom-Json
            $reportText = (($parsedOut | ConvertTo-Json -Depth 8 -Compress) + "`n")
          } catch { $reportText = '' }
        }
      }
      if (-not [string]::IsNullOrWhiteSpace($reportText)) {
        Write-Utf8FileAtomic -Path $resultPath -Text $reportText
      }
      else {
        $modeName = if ($RepairScope) { 'repair_scope' } else { 'check_shadowed' }
        $fallback = [ordered]@{
          mode = $modeName
          ok = $false
          status = 'failed'
          exitCode = $code
          engine = $script:Engine
          profile = [string]$Facts.profile
          dshHome = [string]$dshHome
          stateDir = [string]$stateDir
          error = 'engine did not write its result file'
        }
        Write-Utf8FileAtomic -Path $resultPath -Text (($fallback | ConvertTo-Json -Depth 5) + "`n")
        if ($code -eq 0) { $code = 1 }
      }
    }
    finally {
      if ($engineResultTmp -and (Test-Path -LiteralPath $engineResultTmp)) {
        Remove-Item -LiteralPath $engineResultTmp -Force -ErrorAction SilentlyContinue
      }
    }
    Write-Host ("报告 {0}" -f $resultPath)
  }
  exit $code
}

if (-not $Spec) { throw '需要 -Spec（或只用 -CensusOnly / -RepairScope / -CheckShadowed）' }

$saveExact = $Spec -match '^(?:@[^/]+/)?[^@/]+@\d+\.\d+\.\d+(?:[-+][a-zA-Z0-9.+-]+)?$'
if ($WhatIfPlan -or ($Detach -and $Confirm)) {
  $inspection = Invoke-ProfileLock 'inspect'
  Write-Host ("pnpm 锁预检  ok={0}  issues={1}  repairs={2}" -f $inspection.ok, (@($inspection.issues | ForEach-Object { $_.code }) -join ','), ($inspection.repairs -join ','))
}
if ($WhatIfPlan) {
  Write-Host '计划（不执行）：'
  Write-Host "  0) 会话空窗闸门：quiet=${QuietSec}s，最多等 ${WaitQuietSec}s（超时中止，什么都不碰）"
  Write-Host "  1) 复核 profile 和 pnpm 锁，备份恢复工具 → $snapDir"
  Write-Host "  1b) 写续跑通知 $noticePath（停机前原子写：sessionId/reason/when/attempts=0/extra{package,resultPath,logPath}）"
  if ($OnDemand) {
    Write-Host '  2) （-OnDemand）跳过：宿主由调用方停好'
  }
  else {
    Write-Host "  2) & '$script:Engine' -Stop -Profile $($Facts.profile)"
  }
  Write-Host '  2b) 确认已停机，保存清单、workspace、双锁和安装布局，只修复可验证的差异'
  Write-Host "  3) cd '$profileDir'; & '$nodeExe' '$pnpmMjs' add $Spec --prefer-offline$(if ($saveExact) {' --save-exact'})"
  Write-Host "  3b) 失败 → 还原快照 + pnpm install --frozen-lockfile，再查恢复后的锁与实际依赖"
  Write-Host "  4) 核对目标 $pkgName 的来源与版本，复查其他直接依赖、双锁和实装"
  $scopeArg = if ($Facts.hostKind -eq 'web') { ' -DryRun（无共享投影则跳过）' } else { '' }
  Write-Host ("  5) & '{0}' -CheckShadowed{1}" -f $script:Engine, $scopeArg)
  if ($Bundle) { Write-Host "  5b) 把 $pkgName 挂进 dsh.profile.bundles（校验不过就还原）" }
  if ($OnDemand) { Write-Host '  6) （-OnDemand）跳过拉起，健康检查由调用方负责' }
  else { Write-Host "  6) & '$script:Engine' -Start -Profile $($Facts.profile)，然后健康校验（先取 web-auth-url.txt 的 port，退回 -Status 的 resolvedPort，${HealthSec}s）；不健康 → 回滚再起" }
  Write-Host "  7) 写结果 $resultPath"
  if ($Report) {
    $planPayload = [ordered]@{
        ok = $inspection.ok; lock = $inspection; saveExact = $saveExact
        mode = 'plan'; spec = $Spec; package = $pkgName; profile = $Facts.profile; hostKind = $Facts.hostKind
        dshHome = $dshHome; profileDir = $profileDir; engine = $script:Engine; nodeExe = $nodeExe; pnpm = $pnpmMjs
        appRoot = $Facts.appRoot; snapshot = $snapDir; result = $resultPath; log = $logPath
        quietSec = $QuietSec; waitQuietSec = $WaitQuietSec; healthSec = $HealthSec; bundle = [bool]$Bundle
        steps = @('gate','lock-inspect','lock-stage','notice','stop','lock-prepare','pnpm-add','lock-verify','check-shadowed','lock-verify','lock-seal','start','health')
      }
    Write-Utf8FileAtomic -Path $Report -Text (($planPayload | ConvertTo-Json -Depth 5) + "`n")
    Write-Host ("报告 $Report")
  }
  if (-not $inspection.ok) { exit 1 }
  return
}

if (-not $Confirm) {
  Write-Host '未加 -Confirm，什么都不做。先看：-CensusOnly / -WhatIfPlan'
  return
}

if ($Detach) {
  if (-not $inspection.ok) {
    $blocked = [ordered]@{
      ok=$false; status='failed'; stage='lock-inspect'; spec=$Spec; lock=@{inspect=$inspection}
      error='pnpm lock preflight failed'; installed=$false; pnpmExit=$null
    }
    Write-Utf8FileAtomic -Path $resultPath -Text ($blocked | ConvertTo-Json -Depth 8)
    Write-Host "pnpm 锁预检拒绝，未启动安装。报告 $resultPath"
    exit 1
  }
  $outLog = Join-Path $stateDir "dsh-plugin-install-$($script:Stamp).out.log"
  $runner = Join-Path $stateDir "dsh-plugin-install-$($script:Stamp).run.cmd"
  $pwshExe = (Get-Process -Id $PID).Path

  # 宿主侧调用方（install_plugin）拿不到子进程的 stamp，必须把最终解析出的
  # home/profile/state/report 与引擎、node、pnpm 路径都显式传给子进程；否则
  # 子进程重新探测，自定义值会丢，甚至写到另一个默认报告文件。
  $childArgs = @(
    '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Resolve-FullPath ([string]$PSCommandPath)),
    '-Spec', [string]$Spec, '-Confirm', '-Reason', [string]$Reason,
    '-Profile', [string]$Facts.profile,
    '-DshHome', (Resolve-FullPath ([string]$dshHome)),
    '-StateDir', (Resolve-FullPath ([string]$stateDir)),
    '-Engine', (Resolve-FullPath ([string]$script:Engine)),
    '-NodeExe', (Resolve-FullPath ([string]$nodeExe)),
    '-PnpmMjs', (Resolve-FullPath ([string]$pnpmMjs)),
    '-HealthSec', [string]$HealthSec,
    '-Report', (Resolve-FullPath ([string]$resultPath))
  )
  if ($SessionId) { $childArgs += @('-SessionId', [string]$SessionId) }
  if ($Bundle) { $childArgs += '-Bundle' }
  if ($Force) { $childArgs += '-Force' }
  if ($OnDemand) { $childArgs += '-OnDemand' }
  if ($SkipHealth) { $childArgs += '-SkipHealth' }
  if ($PSBoundParameters.ContainsKey('PnpmTimeoutSec')) { $childArgs += @('-PnpmTimeoutSec', [string]$PnpmTimeoutSec) }
  if ($PSBoundParameters.ContainsKey('QuietSec')) { $childArgs += @('-QuietSec', [string]$QuietSec) }
  if ($PSBoundParameters.ContainsKey('WaitQuietSec')) { $childArgs += @('-WaitQuietSec', [string]$WaitQuietSec) }

  # 用 .cmd 落地再执行，避免 cmd 的嵌套引号解析问题
  $cmdChildLine = @($childArgs | ForEach-Object { ConvertTo-CmdLineArg ([string]$_) -ForCmdFile }) -join ' '
  $body = @(
    '@echo off',
    ('{0} {1} > {2} 2>&1' -f `
      (ConvertTo-CmdLineArg $pwshExe -ForCmdFile),
      $cmdChildLine,
      (ConvertTo-CmdLineArg $outLog -ForCmdFile))
  ) -join "`r`n"
  [System.IO.File]::WriteAllBytes($runner, (New-Object System.Text.ASCIIEncoding).GetBytes($body + "`r`n"))

  # WMI 创建进程：父进程是 WmiPrvSE，不在宿主进程树里，宿主被停时不会连带杀掉
  $launched = $false
  try {
    $r = Invoke-CimMethod -ClassName Win32_Process -MethodName Create `
      -Arguments @{ CommandLine = ('cmd.exe /c "{0}"' -f $runner) } -ErrorAction Stop
    if ($r.ReturnValue -eq 0) { $launched = $true }
    else { Write-Host ("WMI 返回 $($r.ReturnValue)，回退计划任务") }
  }
  catch { Write-Host ('WMI 脱离失败（' + $_.Exception.Message + '），回退计划任务') }

  if (-not $launched) {
    if (-not $TaskName) { $TaskName = "DSH Plugin Install $($script:Stamp)" }
    try {
      $taskArgs = @($childArgs) + @('-TaskName', [string]$TaskName)
      $argLine = @($taskArgs | ForEach-Object { ConvertTo-CmdLineArg ([string]$_) }) -join ' '
      Register-ScheduledTask -TaskName $TaskName -Action (New-ScheduledTaskAction -Execute $pwshExe -Argument $argLine) `
        -Trigger (New-ScheduledTaskTrigger -Once -At (Get-Date).AddYears(1)) -Force | Out-Null
      Start-ScheduledTask -TaskName $TaskName
      $launched = $true
      Write-Host "已注册并启动计划任务：$TaskName"
    }
    catch { Write-Host ('计划任务也不可用：' + $_.Exception.Message) }
  }

  if ($launched) {
    Write-Host "已脱离启动（脚本 $runner）"
    Write-Host ("结果 {0}；日志 {1}" -f $resultPath, $outLog)
    Write-Host '宿主会停一次再起来，本轮对话会断 —— 需要先约一次唤醒'
  }
  else {
    $blocked = [ordered]@{
      ok=$false; status='failed'; stage='detach'; spec=$Spec; lock=@{inspect=$inspection}
      error='failed to launch installer'; installed=$false; pnpmExit=$null
    }
    Write-Utf8FileAtomic -Path $resultPath -Text ($blocked | ConvertTo-Json -Depth 8)
    Write-Host '两种脱离方式都失败，未执行任何安装动作'
    exit 1
  }
  return
}

# ---------------------------------------------------------------- 正式链路

$steps = [System.Collections.Generic.List[object]]::new()
$lockChecks = [ordered]@{}
$pnpmExit = $null
$rollbackOk = $null
$health = $null
$landed = $false
$installed = $false
$restoreHost = $false
$wroteTree = $false
$script:WriterActive = $false
$script:HealthyPort = $null
$script:StopTime = $null
$startedAt = (Get-Date).ToString('o')
$status = 'failed'
$errorMessage = $null
$stage = 'mutex'
$mutex = $null
$ownsMutex = $false
try {
  # Different profiles share the parent node_modules projection. One writer per DSH home.
  $sha = [Security.Cryptography.SHA256]::Create()
  try {
    $homeKey = $dshHome.TrimEnd('\','/').ToUpperInvariant()
    $key = [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($homeKey))).Replace('-','')
  } finally { $sha.Dispose() }
  $mutex = [Threading.Mutex]::new($false, "Global\dsh-plugin-install-$key")
  try { $ownsMutex = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $ownsMutex = $true }
  if (-not $ownsMutex) { throw '同一 DSH_HOME 已有安装器在运行' }

  Write-Log "pkg = $pkgName ／ profile = $($Facts.profile)"
  $stage = 'gate'
  if ($OnDemand) {
    Write-Log '跳过闸门（-OnDemand：调用方负责停机）'
  }
  elseif (-not $Force -and -not (Wait-InstallWindow)) {
    $steps.Add([pscustomobject]@{step='gate'; code=2})
    $status = 'aborted'
    throw '会话闸门未通过，未停机'
  }
  $steps.Add([pscustomobject]@{step='gate'; code=0})
  $stage = 'lock-inspect'
  Confirm-ProfileLock 'inspect'
  $stage = 'lock-stage'
  Confirm-ProfileLock 'stage'
  $script:LockHelper = Join-Path $snapDir '.runtime/profile-lock.mjs'
  if (-not (Test-Path -LiteralPath $script:LockHelper -PathType Leaf)) { throw '缺少离线验收工具' }
  Save-RecoveryEngine
  Set-MachineConfig -Facts $Facts

  if (-not $OnDemand) { Write-PendingNoticeSafe }
  $stage = 'stop'
  if (-not $OnDemand) {
    Write-Log '停止宿主'
    & $script:Engine -Stop @engineCtxParams | Out-Null
    $stopCode = $LASTEXITCODE
    $steps.Add([pscustomobject]@{step='stop'; code=$stopCode})
    if ($stopCode -ne 0) { throw "停止失败，退出码 $stopCode，未写入 profile" }
    $restoreHost = $true
  }
  $script:StopTime = Get-Date
  Assert-HostStopped
  $stage = 'lock-prepare'
  Confirm-ProfileLock 'prepare'
  Write-Log "已校验停机状态下的锁和快照 $snapDir"

  $stage = 'pnpm-add'
  $addArgs = @('add', $Spec, '--prefer-offline')
  if ($saveExact) { $addArgs += '--save-exact' }
  $wroteTree = $true
  $pnpmExit = Invoke-InstallPnpm 'pnpm' $addArgs $PnpmTimeoutSec
  $steps.Add([pscustomobject]@{step='pnpm-add'; code=$pnpmExit})
  if ($pnpmExit -ne 0) { throw "pnpm add 退出码 $pnpmExit" }

  $stage = 'lock-verify'
  Confirm-ProfileLock 'verify'
  $pkgName = $lockChecks.verify.package
  if (-not $pkgName -or -not $lockChecks.verify.version) { throw '无法确认已落盘的目标包和版本' }
  $landed = $true
  $steps.Add([pscustomobject]@{step='landed'; code=0})
  # Desktop's CheckShadowed can move directories. Check again after it runs.
  $stage = 'check-shadowed'
  $shared = Join-Path $dshHome 'profiles/node_modules/@deepseek-ai'
  if ($Facts.hostKind -eq 'web' -and -not (Test-Path -LiteralPath $shared -PathType Container)) {
    $steps.Add([pscustomobject]@{step='check-shadowed'; code=0; skipped='web-no-shared-scope'})
  } else {
    Assert-HostStopped
    if ($Facts.hostKind -eq 'web') { & $script:Engine -CheckShadowed -DryRun @engineCtxParams | Out-Null }
    else { & $script:Engine -CheckShadowed @engineCtxParams | Out-Null }
    $shadowCode = $LASTEXITCODE
    $steps.Add([pscustomobject]@{step='check-shadowed'; code=$shadowCode})
    if ($shadowCode -ne 0) { throw "检查遮蔽失败，退出码 $shadowCode" }
  }
  $stage = 'lock-verify'
  Confirm-ProfileLock 'verify'
  if ($Bundle) {
    $stage = 'bundles'
    $bundleResult = Set-BundleEntry $pkgName
    $bundled = $bundleResult -in @('added', 'already')
    $steps.Add([pscustomobject]@{step='bundles'; code=$(if ($bundled) {0} else {1})})
    if (-not $bundled) { throw "无法确认 bundles 挂载：$bundleResult" }
  }
  $stage = 'lock-seal'
  Confirm-ProfileLock 'seal'
  $installed = $true
} catch {
  $errorMessage = $_.Exception.Message
  Write-Log ("安装中止 ($stage) " + $errorMessage)
  if ($wroteTree) {
    $rollbackOk = Restore-Snapshot
    $steps.Add([pscustomobject]@{step='rollback'; code=$(if ($rollbackOk) {0} else {1})})
    $landed = $false
  }
} finally {
  try {
    # Do not start a host against a tree that is still being written. Do not
    # allow successful recovery of the OLD version to mask an install failure.
    if ($restoreHost -and -not $script:WriterActive -and $rollbackOk -ne $false) {
      $health = Start-InstalledHost
      if ($installed -and -not $health) {
        $stage = 'health'
        $installed = $false
        $errorMessage = '新安装启动或健康检查失败'
        $status = 'unhealthy'
        try {
          & $script:Engine -Stop @engineCtxParams | Out-Null
          $stopCode = $LASTEXITCODE
          $steps.Add([pscustomobject]@{step='stop-before-rollback'; code=$stopCode})
          if ($stopCode -ne 0) { throw "回滚前停止失败，退出码 $stopCode" }
          $script:StopTime = Get-Date
          $rollbackOk = Restore-Snapshot -AfterStart
          $landed = $false
          if ($rollbackOk -and -not $script:WriterActive) { $health = Start-InstalledHost }
        } catch {
          $rollbackOk = $false
          $errorMessage += '；' + $_.Exception.Message
        }
        $steps.Add([pscustomobject]@{step='rollback'; code=$(if ($rollbackOk) {0} else {1})})
      }
    }
    if ($script:WriterActive) { $errorMessage += '；写入进程退出未确认，禁止并发恢复或拉起' }
    if ($rollbackOk -eq $false) { $errorMessage += '；回滚未确认，未自动拉起，请核对快照和安装树' }
    if ($installed -and ($OnDemand -or $health)) {
      $status = 'ok'
      $stage = 'complete'
      Write-Log "安装已核验：$pkgName@$($lockChecks.verify.version)"
    }
    $result = [pscustomobject]@{
      ok = ($status -eq 'ok'); status = $status; stage = $stage; error = $errorMessage
      spec = $Spec; package = $pkgName; profile = $Facts.profile; hostKind = $Facts.hostKind
      appRoot = $Facts.appRoot; onDemand = [bool]$OnDemand; sessionId = $SessionId
      pnpmExit = $pnpmExit; landed = $landed; installed = $installed; rollbackOk = $rollbackOk
      healthy = $health; lock = $lockChecks; steps = $steps; snapshot = $snapDir
      startedAt = $startedAt; finishedAt = (Get-Date).ToString('o'); log = $logPath
    }
    Write-Utf8FileAtomic -Path $resultPath -Text ($result | ConvertTo-Json -Depth 9)
    Write-Log "结果 $resultPath"
  } finally {
    if ($ownsMutex) { $mutex.ReleaseMutex() }
    if ($mutex) { $mutex.Dispose() }
    if ($TaskName) {
      try { Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false } catch { }
    }
  }
}
if ($status -eq 'aborted') { exit 2 }
if ($status -ne 'ok') { exit 1 }
exit 0
