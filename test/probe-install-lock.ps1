# End-to-end contract for the Windows installer. Only Node and PowerShell are
# real executables. The fake engine and pnpm never access the network or DSH.
param([string]$Scratch = [IO.Path]::GetTempPath())
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
if ($env:OS -ne 'Windows_NT') { Write-Host 'skip: Windows installer'; return }

$installer = Join-Path (Split-Path $PSScriptRoot -Parent) 'scripts/dsh-plugin-install.ps1'
$node = (Get-Command node.exe -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
$shell = (Get-Process -Id $PID).Path
$root = [IO.Directory]::CreateDirectory($Scratch).FullName.TrimEnd('\')
$run = Join-Path $root ('install lock ' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $run -ErrorAction Stop | Out-Null
$engine = Join-Path $run 'fixture engine.ps1'
$pnpm = Join-Path $run 'fixture pnpm.mjs'
$detachedProbe = Join-Path $run 'blocked handoff.ps1'
$encoding = [Text.UTF8Encoding]::new($false)

function Assert-Probe([bool]$Ok, [string]$Label) {
  if (-not $Ok) { throw "install lock probe failed: $Label" }
}

# Each status probe is launched in a new host. No PID or port ever resolves.
$fakeEngine = @'
param([switch]$Status,[switch]$Json,[switch]$Stop,[switch]$Start,[switch]$CheckShadowed,
      [string]$Profile,[string]$DshHome,[string]$StateDir,[string]$ResultFile,
      [string]$HostKind,[int]$Port,[switch]$DryRun)
$ErrorActionPreference = 'Stop'
if ($Profile -ne 'web' -or (Split-Path $DshHome -Parent) -ne $PSScriptRoot) { throw 'foreign host' }
$trace = Join-Path $DshHome 'trace.log'
if ($Status) {
  $serving = (Split-Path $DshHome -Leaf) -eq 'still-live'
  $facts = @{ status = @{ dshHome = $DshHome; profile = 'web'; hostKind = 'web';
                         instances = @(); serving = $serving; resolvedPort = 0 } }
  [IO.File]::WriteAllText($ResultFile, ($facts | ConvertTo-Json -Depth 5))
} elseif ($Stop) {
  [IO.File]::AppendAllText($trace, 'stop;')
  if ((Split-Path $DshHome -Leaf) -eq 'stop-failed') { exit 6 }
  if ((Split-Path $DshHome -Leaf) -eq 'stop-drift') {
    [IO.File]::WriteAllText((Join-Path $DshHome 'profiles/web/node_modules/neighbor/package.json'),
                           '{"name":"neighbor","version":"4.0.0"}')
  }
} elseif ($Start) {
  [IO.File]::AppendAllText($trace, 'start;')
  if ((Split-Path $DshHome -Leaf) -eq 'bad-start' -and [IO.File]::ReadAllText($trace) -notmatch 'restore;') { exit 3 }
} elseif (-not $CheckShadowed) { throw 'unexpected engine action' }
exit 0
'@

# Do not dispatch a real WMI process or task even if the preflight regresses.
$blockedHandoff = @'
param($Installer, $Engine, $MockPnpm, $NodeExe, $Base, $State, $Report)
function Invoke-CimMethod { throw 'unexpected WMI launch' }
function Register-ScheduledTask { throw 'unexpected scheduled task' }
function Start-ScheduledTask { throw 'unexpected scheduled task' }
& $Installer -Engine $Engine -PnpmMjs $MockPnpm -NodeExe $NodeExe -DshHome $Base -Profile web -StateDir $State -Report $Report -Spec widget@1.1.0 -Force -Confirm -Detach -SkipHealth
exit $LASTEXITCODE
'@

# A JSON document is also YAML. Keep the fixture independent of a globally
# installed package manager, its caches, and package lifecycle scripts.
$fakePnpm = @'
import { strict as assert } from 'node:assert'
import { createHash } from 'node:crypto'
import { appendFileSync, mkdirSync, readFileSync, realpathSync, unlinkSync, writeFileSync } from 'node:fs'
import { basename, dirname, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'

const web = realpathSync.native(process.cwd())
const home = resolve(web, '../..')
assert.equal(dirname(home), realpathSync.native(dirname(fileURLToPath(import.meta.url))))
assert.equal(web, resolve(home, 'profiles/web'))
const scenario = basename(home)
const trace = resolve(home, 'trace.log')
const write = (file, obj) => {
  mkdirSync(dirname(file), { recursive:true })
  writeFileSync(file, JSON.stringify(obj, null, 2) + '\n')
}
const read = file => JSON.parse(readFileSync(file, 'utf8'))
const target = 'widget'
const old = '1.0.0'
const next = '1.1.0'
const lockfile = 'pnpm-lock.yaml'
const hidden = 'node_modules/.pnpm/lock.yaml'
function populate(version, seed) {
  const deps = { widget:version, neighbor:'3.0.0' }
  if (scenario === 'new-bundle' && seed) delete deps.widget
  const importer = { dependencies:{} }
  const lock = { lockfileVersion:'9.0', importers:{ '.':importer }, packages:{}, snapshots:{} }
  const layout = { nodeLinker:'hoisted', packageManager:'pnpm@11.7.0', hoistedLocations:{} }
  for (const [name, v] of Object.entries(deps)) {
    const key = name + '@' + v
    importer.dependencies[name] = { specifier:v, version:v }
    lock.packages[key] = { resolution:{ integrity:'sha512-' + createHash('sha512').update(key).digest('base64') } }
    lock.snapshots[key] = {}
    layout.hoistedLocations[key] = ['node_modules/' + name]
    const conflict = name === 'neighbor' && ((seed && ['drift','plan-drift','detach-drift'].includes(scenario)) ||
      (!seed && scenario === 'post-drift' && version === next))
    write('node_modules/' + name + '/package.json', { name, version:conflict ? '4.0.0' : v })
  }
  const bundles = scenario === 'new-bundle' ? [] : [target]
  write('package.json', { name:'dsh-profile-web', private:true, dependencies:deps, dsh:{profile:{bundles}} })
  write(lockfile, lock)
  write(hidden, lock)
  write('node_modules/.modules.yaml', layout)
}
const [action, ...args] = process.argv.slice(2)
if (action === 'seed') {
  writeFileSync(trace, '')
  write('pnpm-workspace.yaml', { packages:['.'], nodeLinker:'hoisted', autoInstallPeers:false })
  populate(old, true)
  if (scenario === 'repair') unlinkSync(hidden)
} else if (action === 'add') {
  appendFileSync(trace, 'add;')
  assert.ok(args.includes('widget@1.1.0') && args.includes('--save-exact'))
  // The installer, not pnpm add, must have repaired the missing mirror.
  if (scenario === 'repair') assert.deepEqual(read(hidden), read(lockfile))
  if (scenario === 'timeout') await new Promise(resolve => setTimeout(resolve, 20000))
  if (scenario !== 'wrong-target') populate(next, false)
} else if (action === 'install') {
  appendFileSync(trace, 'restore;')
  assert.ok(args.includes('--frozen-lockfile'))
  // Recovery must first restore the original importer and desired version.
  assert.equal(read('package.json').dependencies.widget, old)
  assert.equal(read(lockfile).importers['.'].dependencies.widget.version, old)
  populate(old, false)
} else throw Error('unexpected fake pnpm action')
'@

function Invoke-Probe([string]$Case) {
  $base = Join-Path $run $Case
  $state = Join-Path $base 'state'
  $web = Join-Path $base 'profiles/web'
  $report = Join-Path $base 'report.json'
  [void][IO.Directory]::CreateDirectory($state)
  [void][IO.Directory]::CreateDirectory($web)
  Push-Location -LiteralPath $web
  try {
    & $node $pnpm seed
    Assert-Probe ($LASTEXITCODE -eq 0) "$Case seed"
    $tracked = @('package.json', 'pnpm-workspace.yaml', 'pnpm-lock.yaml', 'node_modules/.pnpm/lock.yaml',
                 'node_modules/.modules.yaml','node_modules/widget/package.json','node_modules/neighbor/package.json')
    $before = @(foreach ($key in $tracked) {
      if (Test-Path -LiteralPath $key) { (Get-FileHash -LiteralPath $key).Hash }
    })
    $options = @('-NoProfile','-NonInteractive','-File',$installer,'-Spec','widget@1.1.0',
      '-Engine',$engine,'-NodeExe',$node,'-PnpmMjs',$pnpm,'-DshHome',$base,'-Profile','web',
      '-StateDir',$state,'-Report',$report,'-SessionId','fixture','-Force','-SkipHealth')
    if ($Case -in 'plan','plan-drift') { $options += '-WhatIfPlan' } else { $options += '-Confirm' }
    if ($Case -eq 'timeout') { $options += @('-PnpmTimeoutSec', '2') }
    if ($Case -eq 'new-bundle') { $options += '-Bundle' }
    if ($Case -in 'on-demand','still-live') { $options += '-OnDemand' }
    if ($Case -eq 'detach-drift') {
      $options = @('-NoProfile','-NonInteractive','-File',$detachedProbe,$installer,$engine,$pnpm,$node,$base,$state,$report)
    }
    $log = @(& $shell @options 2>&1)
    $rc = $LASTEXITCODE
    if (-not (Test-Path -LiteralPath $report)) { throw "$Case no report ($rc): $($log -join ' ')" }
    $result = Get-Content -LiteralPath $report -Raw -Encoding UTF8 | ConvertFrom-Json
    $trace = [IO.File]::ReadAllText((Join-Path $base 'trace.log'))
    $label = "$Case rc=$rc trace=$trace report=$($result | ConvertTo-Json -Depth 6 -Compress)"
    $success = $Case -in 'plan','clean','on-demand','repair','new-bundle'
    Assert-Probe (($rc -eq 0) -eq $success -and $result.ok -eq $success) $label
    if ($Case -in 'plan','plan-drift') {
      Assert-Probe ($result.mode -eq 'plan' -and $result.saveExact -and $result.lock.ok -eq $success -and $trace -eq '') $label
    } elseif ($success) {
      $expected = if ($Case -eq 'on-demand') { 'add;' } else { 'stop;add;start;' }
      Assert-Probe ($trace -eq $expected -and $result.status -eq 'ok' -and $result.landed -and $result.lock.verify.ok) $label
      Assert-Probe ((Get-Content -LiteralPath 'node_modules/widget/package.json' -Raw | ConvertFrom-Json).version -eq '1.1.0') $label
      if ($Case -eq 'on-demand') { Assert-Probe ($null -eq $result.healthy) $label }
      if ($Case -eq 'new-bundle') {
        & $node -e "require('node:assert/strict').deepEqual(require('./package.json').dsh.profile.bundles,['widget'])"
        Assert-Probe ($LASTEXITCODE -eq 0) "$Case inactive or malformed bundle"
      }
    } elseif ($Case -in 'drift','detach-drift') {
      Assert-Probe ($trace -eq '' -and -not $result.lock.inspect.ok) $label
      Assert-Probe (@(Get-ChildItem -LiteralPath $state -Filter '*.run.cmd').Count -eq 0) "$Case launched a handoff"
    } elseif ($Case -eq 'still-live') {
      Assert-Probe ($trace -eq '' -and $null -eq $result.pnpmExit) $label
    } elseif ($Case -eq 'stop-failed') {
      Assert-Probe ($trace -eq 'stop;' -and $null -eq $result.pnpmExit) $label
    } elseif ($Case -eq 'stop-drift') {
      Assert-Probe ($trace -eq 'stop;start;' -and -not $result.lock.prepare.ok) $label
    } elseif ($Case -eq 'bad-start') {
      Assert-Probe ($trace -eq 'stop;add;start;stop;restore;start;' -and $result.status -eq 'unhealthy' -and
                    $result.rollbackOk -and $result.healthy -and -not $result.installed) $label
    } else {
      $expectedExit = if ($Case -eq 'timeout') { 124 } else { 0 }
      Assert-Probe ($trace -eq 'stop;add;restore;start;' -and $result.status -eq 'failed' -and
                    $result.pnpmExit -eq $expectedExit -and $result.rollbackOk -and -not $result.landed) $label
    }
    if ($Case -notin 'clean','on-demand','repair','new-bundle','stop-drift') {
      $after = @(foreach ($key in $tracked) { (Get-FileHash -LiteralPath $key).Hash })
      Assert-Probe (($before -join ',') -eq ($after -join ',')) "$Case changed original bytes"
    }
    Write-Host "ok   $Case ($trace)"
  } finally { Pop-Location }
}

$original = @{}
try {
  foreach ($key in 'TEMP','TMP','LOCALAPPDATA','DSH_HOME','DSH_RESTART_HOME') {
    $original[$key] = [Environment]::GetEnvironmentVariable($key)
    [Environment]::SetEnvironmentVariable($key, $run)
  }
  [IO.File]::WriteAllText($engine, $fakeEngine, $encoding)
  [IO.File]::WriteAllText($pnpm, $fakePnpm, $encoding)
  [IO.File]::WriteAllText($detachedProbe, $blockedHandoff, $encoding)
  foreach ($case in 'plan','plan-drift','clean','on-demand','still-live','drift','detach-drift','repair','stop-drift','stop-failed',
                    'wrong-target','post-drift','timeout','bad-start','new-bundle') {
    Invoke-Probe $case
  }
} finally {
  foreach ($key in $original.Keys) { [Environment]::SetEnvironmentVariable($key, $original[$key]) }
  $actual = (Resolve-Path -LiteralPath $run).ProviderPath
  if ($actual -ne $run -or (Split-Path $actual -Parent) -ne $root -or
      (Split-Path $actual -Leaf) -notmatch '^install lock [a-f0-9]{32}$') { throw 'unexpected probe directory' }
  Remove-Item -LiteralPath $actual -Recurse -Force
}
