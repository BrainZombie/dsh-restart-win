# 变更记录

## 0.6.18 — 安装前后核对 pnpm 锁与实装

2026-12-31。

- `install_plugin` 与安装脚本增加锁预检、同一 DSH_HOME 安装互斥、停机复核和独立恢复工具。核对目标及其他直接依赖，保护明确版本、用户更新模式和自更新结果。
- 仅自动修复可以验证的隐藏锁、安装位置和 dsh-remote 自更新漂移。快照区分原件、修复后基线和启动前状态。
- 不再把残留旧包、超时或回滚后的健康状态视为安装成功。安装交接和最终结果分开报告。补充 Windows 隔离安装、异常恢复和跨平台锁测试。

## 0.6.17 — Windows 停机权限预检与重启交接

2026-12-30。

- Web 和 Desktop 在深度验证前核对引擎与宿主的提升状态，申请目标的 `PROCESS_TERMINATE` 权限后立即关闭句柄。引擎未提升而宿主已提升，或 Windows 明确拒绝访问时，提前返回 `stop-failed`（退出码 6）。只停和显式免验证重启也会在发信号前检查。目标已退出与探测失败单独报告。
- 沿用 0.6.16 的 WMI 交接。只有确认未创建进程时才尝试下一条路径。WMI 或 Explorer 回执不明确时保留原运行记录，避免启动第二个重启引擎。
- 新增权限探针和交接回归测试。Windows 集成测试实际核对启动前后的管理员权限、工作目录和环境传递。

## 0.6.16 — 提权桌面宿主下 WMI 脱离，保持引擎令牌

2026-12-28。修的是 0.6.15 在提权 DSH Desktop 宿主下的真实失败：面板/工具触发的 `stop`/`restart` 由 supervisor 通过 `explorer.exe <vbs>` 脱离进程树，WScript 以 explorer 的 Medium 令牌启动引擎。高完整性桌面宿主的命令行因此读不到（`Get-DesktopHostProcesses` 返回 0），`-Stop` 误报「端口 3080 无监听者」并以 rc=0 返回，实际未停机，`restart` 也无法继续。

### 修法

- 新增 `lib/wmi-handoff.ps1`：用 `Win32_Process.Create` 创建引擎（父进程 WmiPrvSE），继承调用者令牌与完整性级别并脱离宿主进程树/job object；通过 `Win32_ProcessStartup` 传递 cwd 与 `engineEnv`，环境与命令行只经环境变量传入，不经过第二层 shell 解析。
- `lib/delayed-spawn.mjs` 优先走 WMI handoff；WMI 不可用时保留 explorer/VBS 回退。WMI 已创建进程但未在窗口内看到 launch record 时不再二次拉起 explorer/VBS，由 `readRunState` 继续按 pid 与结果文件跟踪。
- 新增 selftest（WMI helper 契约、环境/工作目录传递、WMI 优先于 VBS）与 integration（真实 WMI 拉起引擎并回读 cwd/env）；`scripts/check-encoding.ps1` 纳入 `lib/wmi-handoff.ps1`。

## 0.6.15 — DSH 0.4.0-rc.1：workspace v3、同 pid JSON API 选面与 0.4 图标尺寸

2026-12-28。DSH `0.4.0-rc.1` 下桌面/web 宿主同时出现三个兼容面：`workspace.json` 升到 v3（目录从 workspace 记录移到 `tables.environments[id].resources[0].path`）；同一宿主进程除了 web 面还会监听 JSON-only 插件 API（本机为 `dsh-agent-api` 的 `127.0.0.1:17900`）；侧栏图标回调传入 `{ size }` 而不是数字。

### 修法

- 兼容声明 `engines.dsh` / `dsh.compatibility.dsh` 放宽为 `>=0.2.1-rc.1 <0.5.0-0`，覆盖 `0.4.0-rc.1`。
- `Test-StoragePreflight` 与 `workspace-store-doctor.mjs` 接受 `workspace.json` v2/v3：v3 校验 `tables.environments` 的 `{ kind: 'dir', path }` 目录资源、ISO 时间戳、`defaultEnvironmentId` 非空且存在、环境归属唯一；doctor 的重复路径检查与 `--reconcile` 通过 `resources[0].path` 解析 v3 工作区目录（v2 路径保持原语义）。
- `Resolve-HostPort` 增加 `Get-HostFaceScore`：状态码名次 × 10 + 内容类型权重（`text/html` 优先、`application/json` 重罚）；JSON 401/200 不再触发早退，继续探测可能存在的 HTML 宿主面；全部不就绪时仍按非 JSON → JSON 兜底，并将无响应端口排除在“已就绪”选择之外。
- `client.js` 的 `Glyph` 图标同时接受数字与 `{ size: number }`，兼容 DSH 0.4 侧栏 `guide[].icon` 调用形态。
- 新增 selftest（workspace-store-doctor v2/v3、v3 重复目录/悬空环境、client Glyph）与 `probe-hostport.ps1` 真 socket 场景（低端口 JSON 401/200 对高端口 HTML 401/200）；新增 `test/probe-workspace-v3.ps1` 真函数验证启动预检 v3 场景；parity 增加 D-23、WS-04。

## 0.6.14 — 冷启动前回收占用 userData 的残留 Electron 壳

2026-12-24。修的是 `dsh-restart-win` 0.6.13 在冷启动/桌面重启时的一个真实失败形状：旧 Electron 主进程已经没有窗口、renderer 和 `dsh-desktop-host` 子进程，但还占着 `%APPDATA%\@deepseek-ai\dsh-desktop` 的单实例/缓存锁。引擎的桌面实例发现只认带宿主子进程的实例，于是把它当成冷启动，拉起的新主进程随后因 `Unable to move the cache: 拒绝访问 (0x5)` 立刻退出，最终 `ready-failed:exited` rc=8。

### 修法

- 新增 `Get-StaleDesktopShells`：只把同一 Desktop exe 路径、命令行不含 `--type=` / `--user-data-dir=`、不是 `dsh-desktop-host` 宿主行或其父进程、且不是本次脚本自身的 Electron 主进程视为残留壳；缺少创建时间的不碰。
- 新增 `Stop-StaleDesktopShells`：fresh snapshot 核对 pid / 路径 / 创建时间，权限检查通过后 `taskkill /T /F`，失败 fail-closed 返回 `stop-failed` rc=6；`-DryRun` 只报告。
- 在冷启动停止阶段和 `-Start` 冷启动路径（仅无运行中宿主实例时）调用；步骤名 `stale-gui`。该路径仅在 `HostKind=desktop` 启用，npm 安装的 web 形态继续走原有端口发现/停机路径。同时 `Get-DesktopPaths` 支持 0.3.0-rc.4 解包后的 `resources\app\lib\main.js` → `resources\dsh-runtime` 布局。
- 新增 `test/probe-stale-shell.ps1` 与 parity 行 D-22；README / README.zh 补故障排查说明。

## 0.6.13 — 识别 heap 补丁后的桌面运行时目录

2026-12-20。桌面 host 堆上限补丁（把 host 从 Electron Node 模式换成随包官方 `node.exe`，运行时解到 `resources\dsh-runtime`）会保留 `resources\app.asar`，但宿主命令行不再包含 `app.asar\dsh`。`Get-DesktopPaths` 现在读取 asar 里 `/lib/main.js`，确认其指向 `join(process.resourcesPath, "dsh-runtime")` 且入口存在时，把 `resources\dsh-runtime` 作为 `runtimeDir`/`entry`；`-Status`、`-Stop`、重启与实例身份复核继续能发现官方 Node 宿主，老的 asar / unpacked 布局不受影响。

## 0.6.12 — 兼容范围扩到 DSH 0.3.0-rc.3 / rc.4

2026-12-20。`engines.dsh` 与 `dsh.compatibility.dsh` 统一为 `>=0.2.1-rc.1 <0.4.0-0`，不再只宣称 0.2.x 与 0.3.0-rc.2。rc.3 / rc.4 下继续使用 0.3 的桌面 IPC 握手与共享投影重建路径；完整测试与真实重启验收均通过。

## 0.6.11 — DSH 0.3.0-rc.2 适配与共享投影修复

2026-12-15。适配 DSH 0.3.0-rc.2 桌面的带鉴权宿主，修掉共享投影重建只看文件大小导致的「新旧文件混用」，补上启停安全边界。

### 根因

1. **0.3 桌面宿主需要父进程 IPC 鉴权。** `dsh-desktop-host` 启动前要求父进程完成 `desktop-auth` 握手（`desktop-runtime.json` 的 `release.hostProtocolVersion` 5）；裸 Node 模式拉起宿主入口会直接以退出码 0 退出，不进入宿主服务，旧验证路径无法建立真实实例。
2. **共享投影按大小跳过导致新旧混用。** 重建 `<DSH_HOME>\profiles\node_modules` 时旧实现仅凭文件大小相同就跳过，0.3 升级后同名同尺寸但内容不同的文件留在原处，宿主加载到旧文件，出现基础包 `ERR_MODULE_NOT_FOUND` 或行为不一致。

### 修法

- **0.3 深度验证**：新增 `lib/desktop-verify.mjs` Node IPC 助手，协议 ≥ 5 时由其完成 `desktop-auth` 握手；0.2 保留旧的直接路径。鉴权密钥只走 IPC，不进 argv、环境变量、日志或结果文件。
- **共享投影重建**（`-RepairSharedScope` 与拉起前自动修复）：按 `dsh/desktop-runtime.json` 的 sha256 清单校验，比对文件内容而非大小，改动原子写入，陈旧/多余文件隔离到备份目录而不是直接删除，清单/源缺失或读写失败 fail-closed；同时支持 asar 与解包布局，`-DryRun` 不写盘。
- **启停安全**：`-Start` 永不停掉已运行的实例；完整重启在必需验证无法执行时 fail-closed，唯一人工覆盖仍是显式 `-Fast -ForceUnverified`；停机前重新核对目标进程身份（pid、启动时间、父链）。
- **安装/修复工具**：`dsh-plugin-install.ps1` 的投影重建预算不少于 10 分钟；`-CheckShadowed` 在 StrictMode 下安全读取缺失 JSON 字段；`-DshHome` / `-Profile` / `-StateDir` / `-Report` 贯通到引擎与报告。
- **兼容元数据**：`package.json` 版本升至 0.6.11，`engines.dsh` 与 `dsh.compatibility.dsh` 同为 `>=0.2.1-rc.1 <0.3.0-0 || 0.3.0-rc.2`；README 补充桌面 0.3 自带 Node 24.22.3（无 `resources/runtime/bin/node.exe`，只有 `node\node.cmd`）及鉴权验证说明。

## 0.6.10 — 真实拉起不再被「置空」的 ELECTRON_RUN_AS_NODE 拖进 Node 模式

2026-11-28。修的是 0.6.9 引入的回归：**所有真实重启都会 `ready-failed:exited`**，而 `-VerifyOnly` 全绿。

### 现场

`dsh-restart-win` 从 PowerShell 7 直接跑：`[ ok] launch 已拉起 DSH Desktop pid=33124` 之后
立刻 `[FAIL] ready DSH Desktop 主进程 33124 已退出（未就绪）`，`host.desktop.out.log` /
`host.desktop.err.log` 都是 0 字节，`userData` 一个文件都没写，`crash-*-main.log` 也没有新记录；
`abort-cleanup` 再把「已经死掉的」pid 收一遍。带着 `-Fast`（无 deep-verify）、`-SkipGuiProbe`、
不重定向输出、`cmd /c start` 拉起都复现；同一秒用 `Start-Process` 手工拉起同一个 exe 却完全正常。

### 根因（实测三步定位）

1. `Start-Process -PassThru` 立刻检查：进程**活着**（`start=…`），但 100ms 内 `exitCode=0`。
2. 把引擎进程的环境块整份 dump 出来重放：应用能正常起来 → 环境**值**没问题；
   但 dump 里有一行 `ELECTRON_RUN_AS_NODE=`（**空值、存在**）。
3. 直接用三种环境拉起对照：不存在 → 正常；空值 → **<50ms exit=0、零输出**；`=1` → 同样。
   传一个 `--user-data-dir` 给它才把真相打印出来：`bad option: --user-data-dir=…` —— 那是 **Node** 的报错。

Electron 判的是变量**存在**（`base::Environment::HasVar`），不是值真假。所以「空值」= Node 模式：
没有脚本参数就退化成「读 stdin 的 REPL」，stdin 是 NUL/管道 → 立刻 exit 0、什么都不打印。

而 0.6.9 的 `Invoke-WithCleanGuiEnvironment` 正是用
`[Environment]::SetEnvironmentVariable('ELECTRON_RUN_AS_NODE', $null, 'Process')` 来「删除」它 ——
PowerShell 把 `$null` 强制成空串交给 `[string]` 形参，等于**置空**；`finally` 恢复时 `$had` 为 `$null`
又置空一次。于是从我方（`dsh-restart` 自己的 pwsh，继承自宿主/工具会话）拉起 GUI 的每一次，
都变成 Node 模式启动。

### 修法

`Invoke-WithCleanGuiEnvironment` 改用 Env: 提供程序真正删除（`Remove-Item Env:ELECTRON_RUN_AS_NODE`），
删除后用 `GetEnvironmentVariables('Process').Contains(...)` 复核，残留就打到 stderr 提示；
`finally` 只在 `$had` 非 null 时恢复（原本没有这个变量时不会凭空造出一个空值）。

### 验证

- 带 `ELECTRON_RUN_AS_NODE=1`（复刻 DSH 工具会话）的真实重启：rc=0，main `33368` / host `3008` /
  端口 `3854` / HTTP 401，token 已轮换。
- 新增 `test/probe-clean-env.ps1`：从引擎 AST 取 `Invoke-WithCleanGuiEnvironment` 本体点源后直调，
  断言「带 =1 时函数体内看不见 → 调用后恢复 =1」「本来没有时调用后也不会出现」「子进程 `cmd /c set`
  里没有这个键」；另把三种处置语义（置空仍存在 / `SetEnvironmentVariable($null)` 只置空 / `Remove-Item`
  真删）钉成反证，语义漂移会立刻失败。
- `npm run probe` 纳入该探针；parity 新增 D-21（静态断言 + 两处调用共用包装）；矩阵补 D-21 行。

## 0.6.9 — smoke 不再被调用环境带偏；看门狗在无 crash 日志的机器上也能发现目录；预算与文档对齐

2026-11-28。修的是 0.6.8 评审里确认的边界，不是新功能。

### 1. `gui-smoke` / 真实拉起共用干净环境

`Start-Process -Environment` 是**合并**语义：从 hashtable 里 `Remove` 掉
`ELECTRON_RUN_AS_NODE` 不会删除从调用进程继承的值。DSH 的 pwsh 工具会话带着
`ELECTRON_RUN_AS_NODE=1` 时，smoke 的 Electron 以 Node 模式启动，报
`bad option: --user-data-dir=...` 后 exit=9，原来的 stderr 还被丢掉。

现在 `Invoke-WithCleanGuiEnvironment` 在拉起前临时移除该变量、拉起后恢复；smoke 与
`Start-DesktopApp` 都走它。smoke 的 stdout/stderr 重定向到临时目录，失败时把 stderr
最后 10 行写进 `gui-smoke` step。带 `ELECTRON_RUN_AS_NODE=1` 的 shell 实测：
`-Preflight` rc=0，62.1s，gui-smoke 2s，watchdog 1.3s（不再显式传 userData），deep-verify 401。

### 2. userData 发现：不再要求先有一份 crash 日志

`Get-DesktopUserDataDir` 旧主路径读 `<appRoot>\package.json`（unpacked 布局实际在
`resources\app\package.json`），兜底又要求 `logs\crash-*-main.log` 已存在 —— 全新机器的
第一次启动失败恰恰没有这份日志。新顺序：① 调用方显式传入；② 主进程/子进程命令行里的
`--user-data-dir`（gui-smoke 的临时实例、生产 App 的渲染/GPU 子进程都带）；③
`resources\app\package.json` 的 app name；④ `%APPDATA%` 两层扫描，接受 `logs` **或**
`desktop\settings.json`，多候选时不猜。按 Electron 主进程 pid 缓存，smoke 的临时目录不会
复用生产缓存；`Wait-DesktopHostReady` 在等待循环里重试发现，10s 仍找不到才写 warn。

`Invoke-WatchdogProbe` 不再显式传 `-UserDataDir`（新增 `-Discover`），让探针真正走一遍
生产发现路径。

### 3. JSON 404 赢了也要学进 aux

0.6.8 的 `$auxJson` 条件仍排除 `$pick.port`：401 面读超时、JSON 404 成为 pick 的那一轮，
恰恰学不到它，同一故障下次还会复发。抽出纯函数 `Get-AuxPortHintPlan`：JSON 404 **即使
正好是 pick** 也进 `aux-ports.json`；`Aux` 仍只在选中面就绪时写。`test/probe-hostport.ps1`
新增四种 pick 形状的断言。

### 4. 预算文本与公式同源

旧的 `Format-BudgetParts` 与 `Set-ActionBudget` 各算一遍：预检文本 `385s = 300 + 25 + 30 + 90 + 3 + 60`
分项实际 508s。现在 `Get-ActionBudgetPlan` 一次返回 `Sec` 与 `Parts`，`Format-BudgetParts`
只渲染、`Set-ActionBudget` 只使用 `Sec`；preflight / restart / start / stop / dry-run / skip
六种模式由 `test/probe-budget.ps1` 断言“分项之和 == Sec”。

### 5. 其他

- `Get-MainCrashRecord`：`-MainPid_ > 0` 时，没有 `shell pid:` 行的 crash 文件跳过，不再
  归到本次主进程头上。
- `$script:GuiProbeTimeoutSec = 25` 收敛四处字面量（smoke deadline、预算文本、两处预算）。
- `-SkipGuiProbe` 暴露到 `win_restart` 工具（`skipGuiProbe`，默认 false），README 中英同步。
- `ready-failed` 契约补第四个原因 `main-crashed`；README、排障表、parity X-22/D-19/D-20 同步。
- `test/probe-hostport.ps1` / `probe-desktop-watchdog.ps1` / `probe-budget.ps1` 加 BOM 并纳入
  `check-encoding.ps1`；`npm run probe` 跑三项慢探针（`npm test` 仍是三套件）。
- install 探针的 plan 模式不再创建 `%TEMP%\dsh-restart-install-probe`。

验证：三套件 selftest 99 / parity 265/265 / integration 16+1；`--with-engine` 17/0；
`npm run probe` 三项全过；`check-encoding` 7 个文件双引擎 0 错误；线上 `-Status` 401/52185。

## 0.6.8 — 选面不再被 JSON 兜底面骗过；看门狗有了真机探针；`-DryRun` 真的不写

2026-11-27。三处都来自同一天的真机观察，不是推演。

### 1. `-Status` 的端口选面（`Resolve-HostPort`）

现象：重启后第一次 `-Status` 报 `resolvedPort=35877` + `http=404`，第二次才是 `35863/401` ——
两个端口都属于同一个宿主 pid。根因是 401 面偶尔读超时（连上了、5s 内没回话），而兜底路由
`35877` 8ms 就答 `404 + application/json`；`Resolve-HostPort` 把它当兜底候选，于是「谁先答谁赢」。
更糟的是这条结论学不到：`Save-AuxPortHint` 只在「本轮选中了就绪面」时才写，404 赢的那一轮
什么也没记，下次照旧。

改了三处：`Get-HttpStatusCodeDetail` 读 `content-type`；JSON+404 只做最后兜底、且无论本轮
是否就绪都学进 `aux-ports.json`（并按 pid 合并，不再覆盖掉 CDP 面）；没有任何面就绪且有人
「连上没回话」时，对这一组再探一遍。

本机实测：连续 5 次 `-Status -Json` 全部 `resolvedPort=35863 / http=401`（每次 3.3–3.6s），
`aux-ports.json` 由 `[3082,4173]` 变为 `[3082,4173,35877]`，此后该面直接 `stage=skipped`。
`test/probe-hostport.ps1`（新增，真 socket）四种形状全过：healthy 0.8s 选 401 面；busy
（401 面首次拖 6s）5.7s 经第二遍仍选 401；两个 404 时非 JSON 面胜出；401 面两次都不回时
退回 JSON 面并如实报 404。

### 2. 就绪阶段崩溃看门狗的真机探针（`watchdog` 步）

0.6.6 的看门狗只有代码和单测，从未端到端触发。新增 `Invoke-WatchdogProbe`：在 gui-smoke 的
临时 userData 里写一份带该主进程 `shell pid` 的 `crash-*-main.log`，然后调用生产用的
`Wait-DesktopHostReady`，要求秒级失败并透传 `Error:` 行。

`-Preflight` 实测：`gui-smoke` 2s（拉起宿主 pid=176），`watchdog` **0.1s** 识别
`reason=main-crashed`，`deep-verify` 43187/401，总 60.4s，rc=0。注：注入的是崩溃**记录**，
不是真崩溃；读它的是生产代码，进程是真的，userData 是隔离的。`-Preflight` 下探针不过会在
停机前中止，普通重启只记 warn。

### 3. `-RepairSharedScope -DryRun` 不再真重建

旧分支只判断 `$RepairSharedScope`，从不看 `$DryRun`：一次「演练」会重写
`<DSH_HOME>\profiles\node_modules`（本机 20570 个文件）。现在演练只报源布局与当前形状后退出
（`result=dry-run`，rc=0）。实测：3.5s，报「将用 unpacked 重建 … 当前 20570 个文件 / 434.3MB；
不写盘」，目标树 20570 文件 / 455,415,387 字节 / 最新 mtime 前后完全一致。

### 4. 残留台账被 pid 复用误报成「卡住了」

`-Status` 判「还有引擎在跑」只看 `Get-Process -Id`。Windows 复用 pid 时，一份早已结束的台账
会被报成「还在，但 3602s 没推进 —— 多半是卡住了」。新判据 `Test-ActivityProcessAlive`：
进程存在 **且** 启动时刻不晚于台账最后一次写入（容差 30s）。同一份台账（pid 指向一个刚启动的
进程）A/B：旧引擎 `进程 pid=26136 还在 … 多半是卡住了`，新引擎
`没有正在进行的动作（…进程已退出）`。

### 5. `install_plugin` 的第一次真机端到端安装

`node test/probe-install-plugin.mjs --run` 走的是工具自己的 `execute()`：校验 spec → WMI 分离
（父进程 WmiPrvSE，宿主停机杀不掉它）→ 脚本的 gate/stop/pnpm add/landed/遮蔽检查/start/健康校验。

实测（2026-11-27 15:38–15:39）：`status=ok`、`pnpmExit=0`、`steps=gate:0 stop:0 pnpm-add:0 landed:0`、
58.6s；旧实例（主 27460 / 端口 35863）确实被停掉（进程数归零）后重新拉起为宿主 16872 / 端口 49549 /
HTTP 401；遮蔽检查真实生效 —— 移走 `dsh-package-manifest@0.2.1-alpha.4`、`dsh-plugin-market-index@0.2.1-alpha.4`、
`schemastery@3.18.5` 到 `.stale-packages`。

卸载回滚也实测：`-Stop` → `pnpm remove @local/dsh-restart-install-probe` → 解掉残留符号链接 → `-Start`。
**package.json 与 pnpm-lock.yaml 与安装前快照逐字节相同**（sha256 `b7e3d59a…` / `f1815c8c…`，
8194 / 298066 字节），profile 回到原样；随后重启为宿主 28220 / 端口 52185 / HTTP 401，
`host.desktop.err.log` 0 字节（无 EPIPE）、无 JS 错误弹窗。

两个只有真跑才知道的坑，已写进驱动头注释：

- `pnpm remove` **不接受** `--prefer-offline`（`add` 接受），带上直接 `Unknown option`、rc=1。
- `link:` 依赖被移除后 pnpm 留下 `node_modules/@local/<name>` 符号链接，必须自己 unlink，
  否则 profile 里留一条指向临时目录的悬空链接。

顺带修了驱动的 `--verify`：安装报告是 `status/pnpmExit/landed/healthy/steps`，不是工具的
`ok/result` 信封；旧代码读不存在的字段，会把一次成功的安装判成 rc=1。

### 三套件

`npm test`：selftest 97 passed / parity 263/263 / integration 16 passed + 1 skipped；
`test/probe-hostport.ps1` 21.7s 全过；`test/probe-install-plugin.mjs` 真机安装 + 卸载各一轮（见 §5）。

## 0.6.7 — 重启后的访问地址能自愈补写

2026-11-27。0.6.6 的真机重启成功（`restarted-ok`，130s，新宿主 28824 / 端口 59729 / HTTP 401），
但紧接着的 `-Status` 报 `launchUrlState=unknown`：`web-auth-url.txt` 里是上一代记录
（pid=18144 / 端口 19398），而本次 boot 的 `dsh web: …?token=…` 行就在 `host.desktop.out.log` 里。
根因是 `Resolve-WebAuthUrl` 先按 pid 预筛：持久文件的 pid 对不上当前宿主就 `-NoLogScan` 直接返回，
连日志都不扫 —— 而「重启之后持久文件的 pid 必然对不上」正是它唯一该工作的场景。于是重启步骤里
那句「地址稍后由 `dsh-restart -Status` 校验并补写」永远不成立（本机 token 行实测 60~200s 才打印，
必然错过重启时的 20s 窗口）。

### 改了什么

- 删掉 pid 预筛与 `-NoLogScan` 分支：日志候选一律参与。`host.desktop.out.log` 每次拉起都由
  `Start-Process` 截断重写，最后一条 `dsh web:` 行只属于当前 boot —— 预筛本身是错的假设。
- 安全性不收窄：补写前必须先过 `Test-WebAuthUrl`（有效 token → 303；旧 token 在新实例上必被拒），
  探测通过才落盘，所以「日志里有旧 token」不会被写成「当前地址」。
- `docs/parity-matrix.md` 新增 D-18，`test/parity.mjs` 断言无 pid 预筛、探测先于落盘。

### 本机实测

- 同一实例上 `-Status`：`launchUrlState` 由 `unknown` 转 `ok`，detail 为
  「持久文件已补写（pid=28824，token 已被当前实例接受）」，`web-auth-url.txt` 刷新为
  pid=28824 / port=59729；原始 TCP 探测 `GET /?token=…` → **303**，`GET /` → 401；`auth-log` 阶段 6ms。
- 三套件：selftest 97 passed / parity 263/263 / integration 16 passed + 1 skipped。

## 0.6.6 — 停机前真起一次主进程（gui-smoke）

2026-11-27。一次重启把 DSH 留在「应用无法启动」的错误窗口上：用户环境变量
`DSH_DESKTOP_UPDATE_CHECK_INTERVAL_MS=2592000000`（30 天）超过了 App 自己的上限
2147483647，Electron 主进程在 `main()` 的启动期校验里直接抛错。工具当时的两层判断都失效：

- **深度验证通过**（隔离宿主 HTTP 401）。它起的是 `dsh-desktop-host`，主进程自己的
  环境变量/设置/policy 校验根本不在那条路径上。
- **就绪等待白等**。主进程失败后会**继续存活**（只剩错误窗口），`HasExited` 一直是 false，
  引擎只能等到预算耗尽，最后报「未发现宿主子进程的监听端口」——真正的 `Error:` 行就写在
  `%APPDATA%\<app>\logs\crash-*-main.log` 里。

### 改了什么

- 新增 `Test-DesktopGuiStartup` / `gui-smoke` 步：在停机**之前**用
  `--user-data-dir=<临时目录>` + 临时 `DSH_HOME` 真起一次 Electron 主进程。单实例锁按
  userData 分域，实测不影响正在跑的实例。判据只到「拉起自己的宿主子进程」为止（主进程
  已过启动期校验），宿主的可服务性仍由 deep-verify 负责。
- `Wait-DesktopHostReady` 每 3s 扫一次新写的 `crash-*-main.log`（按 `shell pid` 匹配本次
  启动的主进程）：拿到 `Error:` 就以 `main-crashed` 立即失败，并把原文写进 steps。
- 失败的主进程崩溃日志复制到状态目录 `gui-smoke-<stamp>.log`，临时目录清理后证据还在。
- 预算修正：旧判据把 desktop 排除在 `verifyPart` 之外，预算行写「深度验证 0s」实际却跑
  40-150s，就绪等待被总预算提前掐断。现在桌面版同样计 `2 × VerifyReadySec`，并加上
  gui-smoke 的 25s。
- 逃生开关 `-SkipGuiProbe`（显式跳过主进程冒烟，失败时只剩就绪阶段的崩溃日志兜底）。

### 本机实测

- 正向 `-Preflight`：`gui-smoke` 3s 通过（拉起宿主 pid=24824），`deep-verify` 40s 通过
  （隔离宿主 55523 / HTTP 401），总 53s。
- 反向：把两个 `DSH_DESKTOP_UPDATE_CHECK_*` 临时改回 `2592000000`，`-Preflight` 在
  **6s** 内以 rc=4 失败，steps 里就是
  `主进程启动即失败：Error: DSH_DESKTOP_UPDATE_CHECK_INTERVAL_MS must be an integer from 1000 through 2147483647`，
  没有进入深度验证，生产实例未被触碰；随后变量已恢复为 `2147483647`。

## 未发布 — 续跑通知的会话 id、Ctrl+C 路径隔离

2026-11-25。升级到 `0aada87` 之后在本机做了一次重启，暴露出两处只在真机路径上才现形的问题。

### 续跑通知写规范 session id

`-SessionId` 一路传给引擎时被剥成裸 uuid（`lib/config.js` 的 `normalizeSessionId`
与 `scripts/dsh-restart.ps1` 的 `Normalize-SessionId` 都做 `-replace '^session-'`），
写进 `.smart-restart\pending-notice.json` 的 `sessionId` 是 `c36fce12-…`。宿主的 waker
拿它调 `sessionPersistence.stat()` / `agents.resume()`，而 DSH 的持久化目录是
`sessions\<workspace>\session-<uuid>` → `not found` → notice 归档成 `dropped`，
被中断的会话不会被唤醒。

- `lib/config.js`：`normalizeSessionId` 输出规范形态 `session-<id>`，两种输入都收、幂等。
- `scripts/dsh-restart.ps1`：`Normalize-SessionId` 同样输出规范形态，`auto` 分支补前缀。
- `scripts/dsh-plugin-install.ps1`：写通知前归一化，install 与 restart 两条通道契约一致。
- 本机对照：07:41 的 install 通知写的是 `session-ff9f11e7-…`（带前缀，resume 成功）；
  10:37 的 restart 通知写的是 `c36fce12-…`（裸，dropped）。

### Ctrl+C 路径隔离到子进程（`-TryCtrlC`）

`DshCtrlC.Send` 先 `FreeConsole()` 再 `AttachConsole()`；AttachConsole 失败时直接返回，
进程此时已无控制台，紧接着的 `netstat.exe` 以
「获取控制台模式时发生 Win32 内部错误 句柄无效。0x6」终止整个 run（宿主没停）。

- 发送器独立成 `scripts/dsh-ctrlc-sender.ps1`；`Invoke-TryCtrlC` 改用 `Start-Process`
  起它并读退出码，子进程崩掉只回非零码，主引擎继续走 taskkill 强杀。
- 对照组 `test/console-probe.ps1`（无控制台环境下 `freeonly` 在第一次 netstat 后即终止，
  `baseline` 正常）、回归验证 `test/verify-ctrlc-isolation.ps1`，两者都用
  `test/run-detached-probe.ps1` 以 WMI 拉起（父进程 WmiPrvSE、无控制台）。

### 上游合并

- #6 `fix(install): write the result to -Report` —— 调用方给的 `-Report` 优先于内部 stamp 命名。

### 本机实测（2026-11-25）

| 项 | 之前 | 现在 |
|---|---|---|
| notice 的 sessionId | `c36fce12-…`（裸） | `session-c36fce12-…` |
| waker 结果 | `dropped`（not found） | 可取到会话并 resume |
| `-TryCtrlC` 的 run | aborted 0x6，宿主未停 | 子进程发 Ctrl+C，主引擎继续 |
| selftest / parity | 95/95、262/262 | 95/95、262/262 |

## 0.6.5 — 工作区存储预检、花名册重建与会话列表修复

2026-11-24。侧栏 `tools` 工作区变空的那次事故有三层，这一版把能落在本仓库的两层修掉，
第三层（宿主侧会话列表）落在本机的 `@local/dsh-local-repair` 里，见文末。

### 引擎（scripts/dsh-restart.ps1）

- **存储预检 `Test-StoragePreflight` / `Test-StorageGate`**：解析 `<DSH_HOME>\storages\*.json`，
  对 `workspace.json` 按 workspace 域 schema 逐条校验（ISO-8601 时间戳、`workspaceIds` 与表一致、
  同一会话不能挂在两个工作区）。`-Preflight` 和真实重启都会在**停机之前** fail-closed：
  坏存储 → `exit 3 storage-invalid`，旧实例不动；`-DryRun` 只报告；新增 `-ForceStorage` 显式豁免。
  `-Status -Json` 增加 `storage` 块。
- 为什么值得一个闸门：workspace.json 是**整份** zod 校验，一条记录的 `createdAt` 被外部脚本写成
  `Date.now()` 毫秒数，整个 workspace 域就 FAILED，侧栏「工作区」变空，十个依赖插件 PENDING —
  而错误只出现在宿主日志的一行 `state=FAILED` 里。
- 矩阵新增 WS 组（WS-01..WS-03），parity 262/262。

### 工具（scripts/workspace-store-doctor.mjs）

- 新增 `--reconcile`：按磁盘事实重建工作区花名册——只保留 `cwd` 匹配且 `delegationDepth === 0`
  的会话，把磁盘上未登记的主会话按 mtime 补回，ISO 写回，落盘前用 `--check` 的同一套 schema 复验，
  固定备份 `workspace.json.bak-doctor-reconcile-<stamp>`；宿主运行时默认**拒绝写盘**（exit 2）。
- 这是「写入方」的推荐路径：之前那次外部脚本直接拼 JSON，把数字 epoch 写了进去。

### 本机实测（2026-11-24）

| 项 | 之前 | 0.6.5 |
|---|---|---|
| 正常 `workspace.json` 预检 | 无此能力 | `ok=true`，4 个文件 / 0 错误 / 0 警告 |
| 伪造坏存储（数字 epoch + 非法 ISO + 重复会话） | 宿主启动后才炸 | 3 个错误全部命中；`-Preflight` rc=3、1.4s、未拉起任何实例 |
| `-Status` 的 `storage` 阶段 | — | 29ms（只查 workspace.json） |
| `tools` 花名册 | 82 条（32 条子代理 + 50 主会话） | reconcile 后 50 条，全部是主会话 |
| `Mnemon · Skills` 花名册 | 289 条（288 条子代理） | 1 条（真正属于该目录的） |
| 默认工作区 | 266 条（21 条子代理） | 245 条 |
| reconcile 写盘 | — | 备份 + schema 复验通过；宿主运行时 `--apply` 被拒（rc=2，文件哈希不变） |

### 宿主侧（@local/dsh-local-repair，不在本仓库）

会话列表这条链路上有三处本机修复，改的是 `dsh-session-persistence-jsonl` 的 overlay：

- `listBudget.limit` 200 → 1000：`C:\tools` 有 293 份会话，旧的每目录 200 份窗口把 82 条真会话
  整体挤出窗口，`tools` 组就渲染成空的；
- **header 帧放宽**：83 份会话把 header 行和首批事件压进了同一个 zstd 帧，旧的「第一帧必须恰好一行」
  判据把它们从每次 `list()` 里丢掉（其中包括 `tools` 的 50 条主会话）；现在按第一个换行截断。
  修复后 `session/list` 返回 **910** 条，`tools` 293 条；
- 跨重启 header 索引（`<DSH_HOME>\cache\session-header-index.json`，键 = 路径 + size + mtime）+
  1.5s 并发 `list()` 合并，减少重复 sweep；本机 910 条首轮落盘 442KB。

侧栏「分批渲染」overlay 仍然**停用**：它在这个 0.2.2-rc.3 客户端上会把整个「工作区」段渲染没
（需要 `Ctrl+Shift+R` 才恢复），在查清之前不启用。

## 0.6.4 — 桌面宿主的残留与死管道

2026-11-23 23:45–23:56 连做 11 次重启调试，留下了两样东西：5 个**孤儿宿主**（父进程已退出、
`taskkill /T` 顺树杀不到，共占 ~1.8GB、各自占两个端口、各自跑一份 profile 的后台任务），
以及一个把 `console.error` 写到死管道上的主进程 —— 屏幕上就是两个弹窗。

### 引擎（scripts/dsh-restart.ps1）

- **孤儿宿主回收**（`Get-OrphanDesktopHosts` / `Stop-OrphanDesktopHosts`）：判据是**进程身份**
  （命令行含本机 `dsh-desktop-host` 入口）加上「父 pid 已不在存活进程表里」，而不是 pid 树 ——
  树关系在父进程死掉那一刻就断了，这正是孤儿收不到的原因。`Stop-DesktopApp` 在 `taskkill /T`
  之后自动做一轮清扫；`-CleanupOrphans` 可单独只清扫（不动当前实例），`-DryRun` 只报告不杀。
  清扫失败只记 warn，不把一次成功的重启变成失败。
- **stdout/stderr 有归属**（`Start-DesktopApp`）：0.6.1 起桌面版刻意不重定向，结果是 Electron
  继承启动者那一代控制台的管道；启动者一退出读端就没了，主进程 `console.error` 直接抛
  `write EPIPE`（就是那个「A JavaScript error occurred in the main process」弹窗，日志里
  `ECONNRESET` 刷屏）。现在 stdout/stderr 写 `host.desktop.*.log`，stdin 保持不重定向。
  当年「重定向后 10s 自己退出」的真凶是句柄继承，已由 `Hide-StdHandleInheritance` 解决。
- `cleanupOrphans` 进入 `CALL_KEYS`，工具侧可请求。

### 测试

`npm test` 全绿（selftest 94 / integration 16 / parity **259/259**）。

### 本机实测

| 项 | 之前 | 0.6.4 |
|---|---|---|
| 残留桌面宿主 | 5 个孤儿，~1.8GB，端口 55465/56390/56569/56696/57688… | 0，一次 `-CleanupOrphans` 回收 |
| 当前实例 | 正常（端口 3082 / 4173，健康检查 ok） | 不受影响，`-CleanupOrphans` 不碰它 |
| 主进程 stderr | 继承死管道 → `write EPIPE` 弹窗 | 写入 `host.desktop.err.log` |

## 0.6.3 — 等待有进度、预算说法只有一个来源

台账（0.6.2）解决了「用另一个窗口看它是不是还活着」，但**命令行本身**仍然是一段静默：
深验证 70–150s、就绪 60–140s 期间一行字都不出，屏幕上和卡死长得一样。这一版把等待过程
直接写到终端上，并把预算的说明收回成单一来源。

### 引擎（scripts/dsh-restart.ps1）

- **新增进度行 `Write-ProgressLine`**：三个最长等待循环（`Test-DesktopVerify`、
  `Wait-DesktopHostReady`、`Wait-HostReady`）每 `-ProgressSec`（默认 5s）打一行
  `.. 阶段 · 已等 Ns · 剩余 Ns · 第几轮 / 最后 HTTP`。「已等」在增长 = 程序在跑；
  「剩余」是本次动作的剩余预算；第三段说明它在等什么。写 stderr —— `-Json` 下 stdout
  仍然只有一个 JSON 对象。`-ProgressSec` 可调，节流与台账的 2s 心跳分开计算，互不影响。
- **阶段合计**：`Add-Step` 在阶段成功走完时补一行 `.. 阶段 · 完成 · 用时 Ns`；
  失败/警告不补，因为失败行本身就是结论。
- **预算说明收回一处**（`Format-BudgetParts`）：旧版 `budget` 行里的组成是按条件硬写的，
  实测出现了「就绪 90s」与预算按 240s 算的两套说法。现在说明与数字由同一个函数生成，
  `-Preflight`、`-Stop`、桌面版跳过深验证各自算自己的组成。
- 人读模式在 `budget` 行后追加一句「等待中每 Ns 打一行进度」，避免把进度行误读成新问题。

### 测试

`npm test` 全绿（selftest 94 / integration 16 / parity **258/258**）。

### 本机实测

| 项 | 0.6.2 | 0.6.3 |
|---|---|---|
| `-VerifyOnly` 期间终端可见内容 | 开始行 + 70s 后结果 | 每 5s 一行进度，阶段结束补合计 |
| 进度可取到的信息 | 无（需另开窗口看台账） | 已等 / 剩余预算 / 第几轮 / 最后 HTTP |
| 预算说明 | 硬写拼接，与数字可能不一致 | 同一函数生成 |
| `-VerifyOnly -VerifyReadySec 90` | 通过 | 通过，隔离实例端口 `63633` → HTTP 401，53.9s |

## 0.6.2 — 「点了没反应」：活动台账、冷启动判据、一次动作一个预算

这一版修的是一类**看不见**的故障：引擎在做正确的事，但它在等，而外面没有任何证据说明它在等。
2026-11-23 实测一次命令行重启静默 14 分钟（进程活着、CPU 停在 2.7s、stderr 一个字都没有），
观察者无法区分「还在跑」「卡死」「根本没启动」。另外冷启动时宿主形态会被误判成 web，
于是桌面版 exe 从来没被拉起。

### 引擎（scripts/dsh-restart.ps1）

- **新增活动台账 `activity.json`**（`Write-Activity` / `Get-ActivityPath`）：拿到重启锁就写，
  每推进一个阶段重写一次；等循环里按 2 秒节流刷新心跳。进程一死就没人再写，所以
  「文件很旧」= 没人在跑，不是卡死。只读动作（`-Status` / `-CheckShadowed` /
  `-RepairSharedScope` / `-Record`）不写 —— 它们不能假装有人在干活。
- **两处最长静默补上心跳**：`Test-DesktopVerify` 与 `Test-DeepVerify` 的等待循环、
  `Wait-DesktopHostReady` 与 `Wait-HostReady` 的就绪循环，每轮都写「第几轮 / 已等 Ns /
  剩余预算 / 最后 HTTP」。
- **`-Status` 报「当前动作」**：人读输出新增两行 —— `当前动作`（进行中 / 进程还在但没推进 /
  没人在跑）与 `宿主判据`（`hostKind` 是怎么判出来的）。`-Status -Json` 的 `status` 里
  新增 `activity` 与 `hostKindSource`。
- **一次动作一个预算**（`Set-ActionBudget` / `Get-BudgetLeftSec`）：拿锁之后按本次要跑的阶段
  算总预算，就绪等待、桌面就绪等待、桌面深验证三层全部引用同一个截止时刻。旧版每层各自计
  一个 90s / 150s，一个失败的重启可以合法地静默耗掉七分钟以上；而且每一层都会**重新**开始等。
- **冷启动宿主形态判据**（`Resolve-HostKind`）：顺序改为「运行中的宿主 → `machine.json` 的
  `hostKind` → 启动档案 → web」，并记录来源。旧版只看「有没有进程」和「启动档案里有没有 exe
  字面量」—— 开机后 DSH 还没起来时两条都不成立，这台明确是桌面版的机器被判成 web，
  接着去跑 `cmd /c dsh web --no-open ...`：既没有 exe 被拉起，也没有一行提示。
  `machine.json` 存在时它的 `hostKind` 是这台机器的属性，一份旧启动档案不能推翻它。
  `Resolve-DesktopProfileName` 同样补上 `machine.json` 这级来源。
- **探测器不再把读超时翻倍**（`Invoke-HttpProbe`）：实测一个「accept 后永不响应」的端口
  让一次探测花 10.19s（读超时 5s × 重发 2 次）。现在连不上立刻返回（1.51s），
  连上了但不回只等一个读超时（5.25s），且不再用一个「重连」字样掩盖失败。
- **每一步都落台账**：`Add-Step` 是阶段的唯一出口，台账写在那里，漏掉的调用点也被覆盖。
- 顺带修掉 `Wait-HostReady` 超时文案里的 `$MaxSecs`（不存在的变量，StrictMode 下会抛）。

### 文档与测试

- README.zh.md：§10 状态文件表新增 `activity.json`，`machine.json` 一行补 `hostKind` 与
  「比启动档案更权威」；§13 故障排查新增「点了重启一动不动」与「冷启动形态判错」两段，
  并说明一次动作的预算怎么算。
- `docs/parity-matrix.md`：§15 新增 MP-08 / MP-09 / MP-10 三行（台账、冷启动判据、单预算）。
- `test/parity.mjs`：对应三条探针。**parity 258/258**；`npm test` 全绿（selftest 94 / integration 16）。

### 本机实测

| 项 | 0.6.1 | 0.6.2 |
|---|---|---|
| `-VerifyOnly` 期间的对外可见进度 | 只有「开始」和 70s 后的结果 | 台账 2s 一跳（实测 43 轮 / 59s），`-Status` 同屏显示当前步骤 |
| 冷启动（无宿主 / 无档案 / `machine.json=desktop`） | 判成 `web`，exe 不被拉起 | 判成 `desktop`，来源 `machine.json` |
| accept-但不回的端口探测 | 10.19s | 5.25s |
| 死端口探测 | 3.0s（连接 1.5s + 重发 1.5s） | 1.51s |
| 桌面版重启全程 | 60.0s（无中间进度） | 60.0s，逐阶段 + 台账可观察 |


## 0.6.0 — 安装通道改名 + `install_plugin` 工具

这一版把「装插件不把宿主弄坏」那条链路真正接给模型用，并把它叫成它实际干的事。

### 脚本

- `scripts/dsh-repair.ps1` → **`scripts/dsh-plugin-install.ps1`**。它主要干的是安装/升级/卸载，
  修复（重建共享投影、查遮蔽）只是其中两个单项开关；按「修复」去猜名字的人永远找不到它。
- `scripts/probe-notice.ps1` → **`scripts/probe-plugin-install.ps1`**（它的目标脚本改了名）。
- 新增 **`-OnDemand`**（Install 参数组）：调用方（agent 工具）自己负责停机与拉起，脚本因此跳过会话空窗闸门、
  不再对已停的宿主调 `-Stop`（那会以非零码退出）、也不写续跑通知。健康探测照做且只读，
  宿主没起来就报 `unhealthy`，不当成功。
- 状态文件名前缀改为 `dsh-plugin-install-*`。

### 工具

- 新增 **`install_plugin`**（`lib/install-tools.js`）：`status` / `plan` / `install` / `repair_scope` / `check_shadowed`。
  `install` 的顺序是 工具 `-Status` → 工具 `-Stop` → 脚本 `-OnDemand -Confirm` → 工具 `-Start`，
  `detail.steps` 逐阶段回报，安装在 files 已落盘后即使拉起失败也不掩盖安装结果。
- `plugin_manager`（DSH 自带）保持原样不动：它和 pnpm 之间没有钩子，改写安装目录里的文件会被下次更新覆盖。
  这一步只是给 agent 一条明确的替代路径，观察一轮后再考虑重定向。
- 配置新增 `tools.install`（默认 true）与 `installTimeoutMs`（默认 900000）。

### 文档与测试

- parity 254/254、selftest 93、integration 16（+1 skipped）。
- README 中英、`docs/parity-matrix.md`、`cordis.patch.yml` 同步改名与新增项。

## 0.5.0 — 宿主发现放到 WMI 服务端、探针换成原始 TCP

这一版继续只改「读机器状态的代价」与几个实测踩到的正确性问题。行为语义（401/200 才算就绪、
退出码、终态词、信封必选字段）不变。

### 引擎（scripts/dsh-restart.ps1）

- **宿主发现改为服务端筛选**：`Get-DesktopHostProcesses` 不再按进程名 `Name='DeepSeek Harness.exe'`
  写死，也不再拉全表在 PowerShell 里筛 500 个命令行；改为一条 `CommandLine LIKE '%dsh-desktop-host%'`
  交给 WMI 筛，完整路径仍由正则严格判定。改名的壳同样认得出，一次查询 ~120-270ms。
  `Find-DesktopHostRows` 带进程内缓存，`Resolve-HostKind` / `Resolve-DesktopProfileName` / 实例发现
  不再各查一遍宿主。
- **探针换成原始 TCP**（`Get-HttpStatusCodeDetail`）：直接 `ConnectAsync(...).Wait(预算)` + 写请求 +
  读状态行。HttpClient/HttpWebRequest 两个栈在 3082 上每次要 1.6-2s，而这只是「问几号状态码」。
  三条实测坑写进注释：死端口上同步构造函数会卡 ~14s；`try` 里 return + `finally` 里 Close 会让
  一次成功调用固定多出 2s；读超时必须显式设 `NetworkStream.ReadTimeout`。
- **`Test-WebAuthUrl` 带路径与端口**：token 在 `?token=` 上，只请求 `/` 会让一个有效 token 被判成
  失效（实测把 `launchUrl` 打成 unknown）；持久地址的端口不在当前实例实际监听的端口里时直接判过期，
  不再去探一个死端口。
- **`Read-FileTailText`**：取 boot token 只读日志尾部 64KB（几十 MB 的日志全文 `Select-String` 要 1-2s）。
- **端口挑面**：命中 200 即停，其余端口标 `stage=unprobed`；`Get-AuxPortHint` / `Save-AuxPortHint`
  把实测确认的附件端口（如 CDP 的 4173，也回 200）记进 `state\aux-ports.json`（按 Electron 主进程 pid
  归属，pid 变了就不认），下次标 `stage=skipped` 不探。401 面永不记为附件面。
- **`instances-2` 补探**：第一次采样早退留下的 `unprobed` 端口，用一次 `-ProbeAll` 补探，
  选面结论仍以第一次为准 —— 只为了让建议表学到东西。
- **计时**：`Add-Phase` 同标签累加（不再被后续探针覆盖），基准换成 `Stopwatch`（`Get-Date` 每次 ~1.1ms），
  并把 `ArrayList`/WMI/类型解析的冷启动（~100ms + ~270ms）放到计时之前预热；`phases` 新增
  `start` / `cim` / `history` / `auth-file` / `auth-log` / `instances-2`。
- **`Read-HostServing`**：验证循环里每 800ms 问一次就绪，改用原始 TCP 探针（`Test-HttpServing` 保留原样）。
- **修复（5.1）**：`-Status` 里 `schtasks /Query` 的 stderr 在 `$ErrorActionPreference='Stop'` 下会直接
  中断整个命令 —— 查不到计划任务的机器上 `-Status` 会整行 abort。现在显式收掉 stderr 行。

### 实测（本机，561 个进程，桌面宿主 4 个监听端口）

| 指标 | 0.4.0 | 0.5.0 |
|---|---|---|
| `-Status -Json` 引擎耗时（中位，8 次） | 1.7s（好）/ 3.5s（常见） | 2.7s（中位）/ 13s（宿主自己偶发 10s 慢） |
| `-Status` 人读（中位） | 5.6s | 3.5s |
| 主面探测 | 26-50ms | 3ms（原始 TCP） |
| 宿主发现 | ~1000ms（三处各查一次） | ~400-900ms（一次查询，缓存复用） |

> 13s 那一轮不是脚本的开销：同一轮里 3082 端口自己的读请求就占了 10.05s（宿主偶发慢回），
> 探针按预算等它，与引擎改动无关。

### 测试

`npm test`：88 通过 / 0 失败；parity **254/254**；integration 16 通过（`--with-engine` 17 通过）；
`check-encoding` 在 pwsh 7.6 与 5.1 下 errors=0。


## 0.4.0 — 一次调用只扫一遍机器状态

这一版全部落在「引擎怎么读机器」上：端口表、进程表、宿主 HTTP 面。行为语义
（401/200 才算就绪、退出码、终态词、信封 14 个字段）一个都没动，改的是**读它们的代价**。

### 引擎（scripts/dsh-restart.ps1）

- **新增** `Get-NetstatListenerRows`：全脚本唯一调 `netstat` 的地方，解析成 `{port,pid,host}` 行。
  `Test-PortListening` / `Get-PortOwner` / `Get-ListeningPorts` 全部改读它，进程内缓存 3 秒，
  等待循环里显式 `-Refresh`。以前一次 `-Status` 要扫两三遍整张端口表。
- **新增** `Get-ProcessIndex`：一次 CIM 全表建 `pid → 进程` 字典（同样 3 秒缓存）。
  桌面实例发现不再对每个候选单独 `Get-CimInstance -Filter`。
- **新增** `Invoke-HttpProbe` + `Resolve-HostPort`：按 **200 > 401 > 303 > 其他** 排序逐端口探测，
  命中即返回。连接预算（1.5s）与请求预算（5s）分开 —— 用 HttpClient 一个超时砍两头时，
  3082 端口实测要 1.6-2s，会把一个活着的 200 探成 0（假阴性）。探针显式 `Proxy = $null`，
  不走系统代理。只在「端口通了但给状态码」时 700ms 后重问一次：宿主启动早期会先在
  随机端口上回 404、隔一秒才变 401/200。
- **修复** 端口挑选的稳定性：旧逻辑「第一个回应就算」，桌面宿主同时监听 200 的主面、
  4173 的浏览器调试面、401 的面板面、404 的兜底面 —— 挑到哪个取决于 netstat 顺序。
  现在固定优先级，且 `instances[].probe` 里留下每个端口的实测状态与耗时。
- **修复** 兜底面胜出：401 曾经排在 303 之后，主面读慢一次就会让那个稳定回 404 的兜底端口
  被报成「就绪」。401 现在是第二序位。
- **新增** 分阶段耗时：`-Json` / `-ResultFile` 时信封多一个 `phases` 键
  （prepare / pre-check / host-kind / probe:端口号 / instances / http-probe / auth-url / total），
  人读模式零开销。14 个必选字段与层级不变。
- **新增** `status.pnpmResolved` / `status.cliCmd`：把「实际存在的那个 pnpm.mjs」与
  「安装自带的 dsh.cmd」直接报出来。官方布局在 `resources\runtime` 下，解包后桥把 pnpm 放到
  `resources\app\runtime` 下，外部工具（`scripts\dsh-repair.ps1`）以前自己拼单一路径会拼错。

### 工具

- `scripts/dsh-repair.ps1` 优先用引擎给的 `pnpmResolved`，自己拼路径只作最后兜底。

### 测试与文档

- `test/parity.mjs` 新增 §7 的 D-12…D-15 四条断言（唯一 netstat 扫描点、进程表索引、
  端口优先级与代理绕过、分阶段耗时开关），`docs/parity-matrix.md` 同步。**254/254 行全绿**。
- 本机实测：`-Status -Json` 12.0s → 8.7s（同机、同 561 个进程），单次 `dsh-restart-win -Status`
  7.6s → 5.5s；端口探测从「4 个端口各等超时」变成 300ms 量级。


## 0.3.0 — 机器事实：不再猜安装位置

这一版把「这台机器上 dsh 装在哪、用哪个 node/pnpm」从**推测**改成**探测 + 落盘**，并修掉四个
本机实测暴露的问题。所有改动都不改变 web 宿主的行为与既有退出码 / 终态词。

### 引擎（scripts/dsh-restart.ps1）

- **新增** `Get-DesktopInstallPaths`：桌面版可执行文件从系统登记处反查 —— 卸载登记
  （HKCU/HKLM `Uninstall\*` 的 `DisplayIcon` / `InstallLocation`）、`App Paths`、开始菜单与桌面
  快捷方式的 `TargetPath`。装在非默认目录、App 又正好停着时，这是唯一的确定来源；全部落空
  仍然 fail-closed，不扫盘。
- **新增** `machine.json`（`<StateDir>\machine.json`）作为**第一候选**：`Get-MachineConfig` 读它，
  文件缺失或损坏时返回 `$null` 继续探测，绝不抛。
- **新增** 参数 `-DesktopApp <path>`：显式给出即短路整条探测链；配合 `-Record` 时自动构造启动命令，
  省掉手写引号。
- **新增** `Get-SystemTool`：`netstat` / `taskkill` / `schtasks` / `robocopy` / `cmd` 一律解析到
  `%SystemRoot%\System32`，不再依赖调用方 PATH（git-bash、精简 PATH 的计划任务下行为一致）。
- **修复** `Test-DesktopVerify`：未知 profile 名在桌面版下不再是错误 —— 先按用户层覆盖目录推导，
  与主流程一致（以前会把「profile 名传错」直接报成「真实 profile 不存在」）。
- **修复** `-Status` 的 `HostKind` 降级：宿主停着时 auto 探测曾退化成 `web`，让「重启 → 停止 →
  拉起」的中段看到幻影 `dsh web / 3080`。
- **新增** `status` 字段：`desktopApp` / `desktopAppSource` / `runtimeDir` / `appRoot` / `pnpm` /
  `nodeExe` —— 外部工具（安装器、修复脚本）不必自己推导安装根。

### 工具

- **新增** `scripts/dsh-repair.ps1`：插件安装 / 修复通道（会话空窗闸门 → 快照 → 停机 → `pnpm add` →
  落盘检查 → 查遮蔽 → 拉起 → 健康校验，任一步失败回滚）。它没有自己的路径知识，全部取自
  `dsh-restart-win -Status -Json`，动作全部委托引擎；`-Report <path>` 输出机器可读结果。
- **新增** `scripts/dsh-config.ps1`：一次探测把机器事实写进 `machine.json`（`-Show` 预览 /
  `-Reset` 删除 / `-DesktopApp` 手工指定）。
- **新增** `scripts/probe-notice.ps1`：只读回归 —— AST 抽出续跑通知写入函数，在临时目录里跑三次，
  验证键序、ISO-8601（`Z` 结尾）、`attempts=0`、UTF-8 无 BOM、无 `.tmp` 残留、调用点仍在停机之前。

### 测试与文档

- `test/parity.mjs`：新增 §14「机器事实 / 反硬编码」7 条断言（MP-01…MP-07）；补齐矩阵里
  `X-07` / `X-08` / `X-09` 三条一直缺失的终态词探针；`schtasks` / `taskkill` / `netstat` 的探针
  跟随绝对路径解析更新。**250/250 行全绿**。
- `docs/parity-matrix.md`：新增 §15（MP 组），记录本次四类去硬编码改动与其可执行断言。
- `README.zh.md`：新增 §5.5（`dsh-repair.ps1`）、§5.6（`dsh-config.ps1`）、§8 的安装事实字段表、
  §10 的 `machine.json` 与 `dsh-repair-*` 文件。
