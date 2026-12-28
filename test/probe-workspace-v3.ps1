# probe-workspace-v3.ps1
# 真函数验证 Test-StoragePreflight 对 workspace.json v2/v3 的判定：
#   - 从引擎 AST 抽出 Test-StoragePreflight，原样执行（不是复制逻辑）；
#   - 在临时 DshHome 下放 v2/v3 fixture，覆盖有效 v3、悬空环境引用、环境被重复占用、坏资源、有效 v2。
# 不碰生产宿主、不写真实 DshHome。
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

$engine = Join-Path (Split-Path $PSScriptRoot -Parent) 'scripts/dsh-restart.ps1'
if (-not (Test-Path -LiteralPath $engine)) { throw "找不到 $engine" }
$tokens = $null; $parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($engine, [ref]$tokens, [ref]$parseErrors)
Write-Host ("[1] ParseFile scripts/dsh-restart.ps1  errors={0}" -f $parseErrors.Count)
if ($parseErrors.Count -ne 0) { foreach ($e in $parseErrors) { Write-Host ("    {0} @ {1}" -f $e.ErrorId, $e.Extent.StartLineNumber) }; exit 1 }

$hits = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Test-StoragePreflight' }, $true)
if ($hits.Count -ne 1) { throw "期望恰好 1 个 Test-StoragePreflight 定义，实际 $($hits.Count)" }
. ([scriptblock]::Create($hits[0].Extent.Text))
Write-Host ("[2] 已抽出 Test-StoragePreflight（{0} 字符）" -f $hits[0].Extent.Text.Length)

$work = Join-Path ([System.IO.Path]::GetTempPath()) ('storage-v3-probe-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $work -Force | Out-Null
$script:failures = 0
$script:cases = 0
function Assert-True([string]$Label, [bool]$Cond, [string]$Detail) {
  $script:cases++
  if ($Cond) { Write-Host ("      ok   {0}" -f $Label) }
  else { Write-Host ("      FAIL {0} — {1}" -f $Label, $Detail); $script:failures++ }
}
function Set-Fixture([string]$Name, [string]$Json) {
  $homeDir = Join-Path $work $Name
  $storageDir = Join-Path $homeDir 'storages'
  New-Item -ItemType Directory -Path $storageDir -Force | Out-Null
  [System.IO.File]::WriteAllText((Join-Path $storageDir 'workspace.json'), $Json, (New-Object System.Text.UTF8Encoding($false)))
  return $homeDir
}

$v3Valid = @'
{
  "unit": { "name": "workspace", "version": 3 },
  "global": { "initialized": true, "workspaceIds": ["w-a", "w-b"], "archivedSessionIds": [], "pinnedSessionIds": [] },
  "tables": {
    "workspaces": {
      "w-a": { "title": "A", "defaultEnvironmentId": "env-a", "sessionIds": [], "createdAt": "2026-12-28T00:00:00.000Z", "updatedAt": "2026-12-28T00:00:00.000Z" },
      "w-b": { "title": "B", "defaultEnvironmentId": "env-b", "sessionIds": [], "createdAt": "2026-12-28T00:00:00.000Z", "updatedAt": "2026-12-28T00:00:00.000Z" }
    },
    "environments": {
      "env-a": { "resources": [{ "kind": "dir", "path": "C:\\work\\a" }], "createdAt": "2026-12-28T00:00:00.000Z", "updatedAt": "2026-12-28T00:00:00.000Z" },
      "env-b": { "resources": [{ "kind": "dir", "path": "C:\\work\\b" }], "createdAt": "2026-12-28T00:00:00.000Z", "updatedAt": "2026-12-28T00:00:00.000Z" }
    }
  }
}
'@
$v2Valid = @'
{
  "unit": { "name": "workspace", "version": 2 },
  "global": { "initialized": true, "workspaceIds": ["w-a"], "archivedSessionIds": [], "pinnedSessionIds": [] },
  "tables": {
    "workspaces": {
      "w-a": { "path": "C:\\work\\a", "title": "A", "sessionIds": [], "createdAt": "2026-12-28T00:00:00.000Z", "updatedAt": "2026-12-28T00:00:00.000Z" }
    }
  }
}
'@

Write-Host '[3] v3 有效 fixture'
$DshHome = Set-Fixture 'v3-valid' $v3Valid
$r = Test-StoragePreflight -WorkspaceOnly
Assert-True 'v3 合法数据通过' ($r.ok -and @($r.errors).Count -eq 0) ($r | ConvertTo-Json -Depth 6 -Compress)

Write-Host '[4] v3 悬空环境引用'
$DshHome = Set-Fixture 'v3-dangling' ($v3Valid.Replace('"defaultEnvironmentId": "env-b"', '"defaultEnvironmentId": "env-missing"'))
$r = Test-StoragePreflight -WorkspaceOnly
Assert-True '报告不存在的环境 env-missing' ((-not $r.ok) -and (@($r.errors | Where-Object { $_.message -like '*不存在的环境 env-missing*' }).Count -ge 1)) (($r.errors | ForEach-Object { $_.message }) -join '; ')

Write-Host '[5] v3 环境被两个 workspace 共用'
$DshHome = Set-Fixture 'v3-shared' ($v3Valid.Replace('"defaultEnvironmentId": "env-b"', '"defaultEnvironmentId": "env-a"'))
$r = Test-StoragePreflight -WorkspaceOnly
Assert-True '报告环境被重复引用' ((-not $r.ok) -and (@($r.errors | Where-Object { $_.message -like '*同时被*引用*' }).Count -ge 1)) (($r.errors | ForEach-Object { $_.message }) -join '; ')

Write-Host '[6] v3 坏目录资源'
$DshHome = Set-Fixture 'v3-badres' ($v3Valid.Replace('"kind": "dir"', '"kind": "file"'))
$r = Test-StoragePreflight -WorkspaceOnly
Assert-True '报告 resources 不是目录资源数组' ((-not $r.ok) -and (@($r.errors | Where-Object { $_.message -like '*resources*目录资源*' }).Count -ge 1)) (($r.errors | ForEach-Object { $_.message }) -join '; ')

Write-Host '[7] v2 仍兼容'
$DshHome = Set-Fixture 'v2-valid' $v2Valid
$r = Test-StoragePreflight -WorkspaceOnly
Assert-True 'v2 合法数据通过' ($r.ok -and @($r.errors).Count -eq 0) ($r | ConvertTo-Json -Depth 6 -Compress)

Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
Write-Host ("cases={0} failures={1}" -f $script:cases, $script:failures)
if ($script:failures -ne 0) { exit 1 }
Write-Host 'RESULT: ALL PASS'
