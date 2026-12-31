# dsh-restart-win

**A Windows-only, verify-before-you-stop restart engine for a DSH host.** It boots a throw-away instance in a temporary home on a free port, proves that this configuration can come up, and only then touches the instance that is serving you. The stop and the launch run from a detached supervisor or a scheduled task, so the host dying cannot take the executor with it.

`@brainzombie/dsh-restart-win` · Windows 10/11 · Node ≥ 20 · DSH 0.2.x / 0.3.0-rc.2–rc.4 / 0.4.0-rc.1 · MIT

English | [中文](README.zh.md)

---

## 1. What this is

A DSH host plugin that turns "restart safely" into five verifiable steps:

1. **Discover** — the authority for "which process is the host" is the port listener from `netstat -ano -p TCP`, not WMI/CIM and not command-line matching.
2. **Prove** — boot a real instance in an isolated home on a free port. Only `401`/`200` counts as ready (`404` means the port is bound but routes are not registered yet).
3. **Gate** — if the preflight fails, nothing moves: the old instance is untouched, the call returns a non-zero exit code with a reason.
4. **Stop and launch** — write the resume notice → stop the old instance → wait until the port is actually bindable → rebuild the environment block → launch → verify port ownership and the parent chain.
5. **Close out** — every outcome writes an audit record; if the abort happened after the stop, try one rescue launch.

It is an engine, not a button. The four host tools and the CLI all drive the same PowerShell script, `scripts/dsh-restart.ps1`, and keep the old engine's parameters, exit codes, terminal words and state files.

---

## 2. How it differs from the restart plugins already out there

Most restart options are "a button that restarts immediately" or "a watchdog outside the process that retries". These are the 13 projects that GitHub's `dsh-plugin` topic returned by stars in 2026-11:

| Project | Shape | Relation to this plugin |
|---|---|---|
| `anweat/dsh-restart` (npm `dsh-restart`) | Configurable restart + post-restart prompt resume + watchdog | Overlapping (resume, watchdog); different package name |
| npm `dsh-restart-guard` | Out-of-process watchdog, restarts and reports to IM/webhook | Complementary: it watches from outside, this plugin initiates from inside |
| `edusrez/dsh-smart-restart` | Restart detection + agent wake-up + systemd unit + canary | Complementary: this plugin owns the Windows-side verification and stop, it owns returning to the session |
| `893413974-bit/dsh-setting-restart` | Settings-page one-click restart | Different shape (UI button) |
| `xiaolu511/dsh-hot-restart` | In-window button, restarts and reopens | Different shape (UI button) |
| `luoshuizhiwei/dsh-desktop-restart` | Desktop restart button + downtime readout | Different shape (UI button) |
| `1123762794/dsh-web-restart` | Sidebar one-click web restart | Different shape (UI button) |
| `PPsz-qqq/dsh-restart-button` | Session-header restart button + waits for tasks | Different shape (UI button) |
| `xichen-62/dsh-power-menu` | Desktop power menu (shut down / restart) | Different shape (UI menu) |
| `keyiadiannao/dsh-power-button` | Sidebar power button + its own restart engine | Different shape (UI button) |
| `regrevia/dsh-unlag` | Desktop refresh button | Different capability |
| `hulibuld/dsh-refresh-restart` | Refresh/restart button | Different shape (UI button) |
| `fakechris/dsh-harness-ops` | A/B snapshot upgrades + supervised launch + doctor | Adjacent (self-healing), via snapshot upgrades |

The differences concentrate in five places:

| | Button-style | Watchdog-style | This plugin |
|---|---|---|---|
| Proves the new configuration boots before stopping | No | No | **Yes** — isolated home, free port, one real boot |
| Process discovery | Remembered pid or name | Remembered pid | **Port listener**, with parent-chain verification |
| Stops without verification | Yes | Yes | **Refuses** (`-Fast` without `-ForceUnverified` → exit code 10) |
| Executor leaves the host process tree | No | Yes | **Yes** — detached supervisor or scheduled task |
| Scriptable read-only surface | Usually none | Partial | **Yes** — single-JSON `-Status -Json`, stable exit codes |

It does not provide "return to the previous conversation after the restart": the host does that by consuming `<DshHome>\.smart-restart\pending-notice.json` (which is what [`dsh-pending-notice-waker`](https://github.com/BrainZombie/dsh-pending-notice-waker) does — see §10.1). This plugin only guarantees the notice is written **before** the stop.

---

## 3. Requirements

| Item | Requirement | Notes |
|---|---|---|
| OS | Windows 10 / 11 | The engine targets Windows only; elsewhere there is no PowerShell and the tools fail with an explicit error |
| PowerShell | `pwsh` 7.4+ | A verified restart needs `Start-Process -Environment`. With only 5.1, `-Status` / `-DryRun` / `-Stop` / `-Start` / `-Fast` work, and any action that needs deep verification aborts before the stop with exit code 2 `engine-requires-pwsh` |
| Node.js | ≥ 20 | The plugin itself runs on Node ≥ 20, and the detached launcher `lib/delayed-spawn.mjs` uses the host's `node`. DSH Desktop 0.3.0-rc.2 bundles Node 24.22.3 (runtime requirement `^24.22.3 \|\| >=26.13.1`) and has no `resources/runtime/bin/node.exe` (only `node\node.cmd`) |
| DSH | 0.2.x, 0.3.0-rc.2–rc.4, and 0.4.0-rc.1 (`>=0.2.1-rc.1 <0.5.0-0`) | See `dsh.compatibility` in `package.json`; 0.3.0 final and later 0.3.x releases are not claimed. 0.4.0-rc.1 support covers workspace v3 storage and HTML-over-JSON host-port selection |
| Rights | Able to terminate the host process | Usually no elevation for a host started by the same user; the scheduled task registers as `HighestAvailable` |

---

## 4. Install

### 4.1 Check the patch against your profile first (no install needed)

```powershell
dsh --profile web --dump-config --patch .\cordis.patch.yml
```

This only composes the layer stack: it overlays the patch on the target profile's configuration and prints the result. It **changes no configuration and needs no restart**. Exit code 0 plus a `dsh-restart-win` row in the output means this patch resolves for this profile.

It does not activate the plugin. Activation is 4.2 / 4.3 below, followed by the host restart you perform in 4.4.

### 4.2 Add it to a profile

```powershell
# from the GitHub repository (the current distribution channel)
dsh plugin --profile web add github:BrainZombie/dsh-restart-win

# pin a commit (reproducible install)
dsh plugin --profile web add github:BrainZombie/dsh-restart-win#<sha>

# or point at a local checkout
dsh plugin --profile web add <repo>
```

> This version is **not published to npm**: `dsh plugin --profile web add @brainzombie/dsh-restart-win` only works once the package is on npm. Until then, use one of the GitHub forms above.

`dsh plugin add` forwards its arguments to pnpm inside that profile directory and records the dependency in the profile's `package.json`. The plugin inserts its own `dsh-restart-win` row through its `cordis.patch.yml`.

**It also has to be activated: append the package to `dsh.profile.bundles`.** `dsh plugin add` only puts the package into `node_modules` and `dependencies`. At startup the host composes the tree from the profile's layer stack, which has exactly three sources: the explicit `dsh.profile.bundles` list, the profile's own `cordis.patch.yml`, and the launcher's `--patch`. Without this step the host prints `skipping profile bundle "@brainzombie/dsh-restart-win"`, or simply never loads the plugin's tools.

Open `%USERPROFILE%\.dsh\profiles\<profile>\package.json` and append the package name to the **end** of `dsh.profile.bundles` (append; order does not affect this plugin):

```jsonc
// %USERPROFILE%\.dsh\profiles\<profile>\package.json
"dsh": {
  "profile": {
    "bundles": [
      /* ...keep every existing entry... */,
      "@brainzombie/dsh-restart-win"
    ]
  }
}
```

Never replace or empty the existing list: `@deepseek-ai/dsh-base`, `@deepseek-ai/dsh-web-app` and every plugin you already have live there. If the profile has no `dsh.profile` section yet, copy the baseline first and then add this plugin (for the `web` profile the baseline is `["@deepseek-ai/dsh-base", "@deepseek-ai/dsh-web-app"]`).

### 4.3 One-shot install with install.ps1 (recommended)

```powershell
cd <repo>
pwsh -NoProfile -File .\install.ps1 -Profile web
```

Four idempotent steps:

1. validate the checkout (`package.json` `name` and `bin`, plus `scripts\dsh-restart.ps1`, must exist);
2. run `dsh plugin --profile <p> add <repo>` (skipped when the dependency is already declared; `-Force` re-runs it);
3. **activate**: append the package name to the profile's `dsh.profile.bundles`. Before writing it confirms this package really declares `dsh.bundle.patch` (a non-bundle name in that list breaks the whole profile), backs up the original `package.json`, then re-reads and asserts "the name appears exactly once / the other bundles keep their order / the top-level keys and the dependency count are unchanged". Skipped when the name is already there;
4. write an ASCII CLI shim to `%LOCALAPPDATA%\dsh-restart\bin\dsh-restart-win.cmd` and add that directory to the **user** PATH (`-SkipPathUpdate` writes the shim only).

Step 3 is why you do not have to edit `dsh.profile.bundles` by hand; anyone who installed with a manual `dsh plugin add` still has to do it, as described at the end of 4.2.

Useful switches: `-SkipPluginAdd` (you already ran `pnpm link`: skips `dsh plugin add`; activation and the shim still run), `-ShimDir <path>`, `-WhatIf` (print the plan, write nothing). Any failed step exits with code 1 and a message; nothing degrades silently.

`install.ps1` does **not** restart the host for you.

The related `scripts\dsh-plugin-install.ps1` repair path gets a budget of at least 10 minutes for a full shared-projection rebuild, `-CheckShadowed` is safe under `Set-StrictMode` (missing JSON fields no longer throw), and custom `-DshHome` / `-Profile` / `-StateDir` / `-Report` values are passed through to the engine and report file.

### 4.4 Restart the host (you do this)

The new tools are registered when the host starts. Perform that restart yourself: trigger one from a session, or close the host and start it again.

### 4.5 Self-check

Both checks must hold — miss one and the tools will not appear:

```powershell
# 1) the package is in the layer tree (if not, go back to the end of 4.2)
(Get-Content "$env:USERPROFILE\.dsh\profiles\web\package.json" -Raw |
  ConvertFrom-Json).dsh.profile.bundles

# 2) the composed layer stack contains the row
dsh --profile web --dump-config | Select-String 'dsh-restart-win'
```

Then check the engine and the tools:

```powershell
dsh-restart-win -Status -Json            # one JSON object, exit code 0
dsh-restart-win -Preflight               # deep verification (slow; boots a throw-away instance)
```

After the host restarts, the four `win_restart*` tools should be visible in a session.

---

### 4.6 DSH Desktop (Electron) hosts

The engine also drives the DSH Desktop shell (`DeepSeek Harness.exe`), whose shape differs from `dsh web` in four ways a restarter must respect:

| | `dsh web` | DSH Desktop |
|---|---|---|
| Host process | `node.exe ... dsh\lib\bin.js web` | an Electron **Node-mode child** (`--expose-internals ...\app.asar\dsh\node_modules\@deepseek-ai\dsh-desktop-host\lib\index.js`), process name `DeepSeek Harness.exe` |
| Port | fixed (`--port 3080`) | `--port 0`: **random on every launch** |
| Stop | kill the port listener | kill the Electron **main** process tree; killing the child alone leaves the shell on a host-crash dialog |
| Isolated verification | `dsh web` in a temporary home | the same Electron host entry in a temporary home (the app holds a single-instance lock, so a second `DeepSeek Harness.exe` only focuses the window) |

`hostKind` (config key, per-call argument, or `-HostKind`) selects `auto` (default), `web`, or `desktop`. On a desktop profile, point the row at that profile in the user layer:

```yaml
# %USERPROFILE%\.dsh\profiles\desktop\cordis.patch.yml
- id: dsh-restart-win
  config:
    profile: desktop      # the plugin's own default is `web`
```

With `desktop`, the engine discovers the host by command line **and** parent chain (four identity checks), reverse-looks the real port from `netstat`, writes the resume notice, stops the Electron main tree with `taskkill /T /F`, relaunches the recorded executable, and waits for a **new** host child whose listening port answers `401`/`200`. `-Status` reports `hostKind`, `mainPid`, `resolvedPort`, `configuredPort`, `portSource` and `instanceShape`; `-Port` becomes a hint (`status.portSource = "netstat"`). Record the app once so a cold start knows what to launch:

```powershell
dsh-restart-win -Record -RecordCommand '"C:\<app>\DeepSeek Harness.exe"' -RecordWorkingDirectory "$env:USERPROFILE"
```

`-Preflight` on a desktop profile boots the Electron host entry directly (Node mode + isolated home), so it validates the same plugin stack without touching the running app.

In DSH Desktop 0.3.0-rc.2 the authenticated host (`dsh-desktop-host`) requires a parent IPC `desktop-auth` handshake before it starts; a bare Node-mode launch exits 0 with no host. The handshake version comes from `desktop-runtime.json` (`release.hostProtocolVersion`, 5 in 0.3.0-rc.2). Deep verification on protocol ≥ 5 runs through the Node IPC helper `lib/desktop-verify.mjs`, which performs that handshake; the old direct launch path is retained for 0.2. The authentication secret travels only over the IPC channel and never appears in argv, environment variables, logs or result files.

Two checks sit in front of a desktop restart that replaces a running instance, both before the old instance is touched: `gui-smoke`
starts the real Electron **main** process against a temporary `--user-data-dir` (the isolated host entry
proves the child works, not that the shell's own startup checks pass) and requires it to spawn its host;
then `watchdog` writes a crash record with that main process's `shell pid` into the same temporary
userData and requires `Wait-DesktopHostReady` to fail with `reason=main-crashed` and the original
`Error:` line within seconds. The second step is an injected record, not a real crash — but the reader
is the production function, the process is real and the userData is isolated. Under `-Preflight` a
watchdog that does not react aborts the run before the stop; on an ordinary restart it only warns.

When no Desktop host is detected (cold start) but a leftover Electron **main** process of the same
Desktop executable is still alive without a `dsh-desktop-host` child, it can still hold the userData
single-instance/cache lock. The engine finds it by exact executable path, ignores Chromium `--type=`
children and isolated `--user-data-dir=` probes, re-checks its creation time, and stops its tree
before launch (step `stale-gui`). Without this, launch can fail with `Unable to move the cache:
拒绝访问 (0x5)` followed by `ready-failed:exited` (rc=8). `-DryRun` only reports it.
This cleanup is desktop-only; an npm-installed `web` profile has no Electron shell and keeps the
existing port-based discovery, stop and launch path unchanged.


### 4.7 The sidebar panel

The package ships a client half (`client.js`, declared through `dsh.client` in the manifest), so a desktop or web host grows a **DSH 重启 / DSH restart** tab in the right sidebar:

- **Status**: host shape, resolved vs configured port, Electron main pid, host pid, HTTP probe, profile, version, and the authenticated launch URL with a copy button. Refreshes every 8 s.
- **Actions**: refresh, dry run, deep preflight, safe restart, stop only, start only. `restart` and `stop` ask for a second click.
- **Output**: a detached run is followed by `runId`; the panel renders the engine's `steps` line by line, then the summary, exit code and result file. The `runId` is kept in `localStorage`, so the panel resumes polling after the host restarts.
- **History**: the last five `restart-history.jsonl` records.

The panel talks to `/dsh-restart-win/api/*` on the same origin (the host's session auth applies; mutating calls must prove their `Origin`). The routes delegate to the same four tool implementations the agent calls — no second code path. A host without a web server cannot load the plugin (`inject: ['tools', 'webServer']`), which is the same trade-off other panel plugins make.

The client half is part of the package, so it appears after one host restart; no build step is involved.


### 4.8 Remote stop (fallback for proxied hostnames)

When the GUI is reached through a reverse-proxy hostname (for example `https://<host>.ts.net` served by tailscale), the composer's native stop square does nothing on some sessions: `ui-conversation`'s `scopedConversation()` throws synchronously when it cannot resolve a session scope, and `stop()` swallows it — so there is no request and no error. The host-side cancel path is fine, so this plugin adds a floating entry that talks to it directly.

**When it appears**: the page hostname is **not loopback** (`localhost`, `127.0.0.1`, `[::1]` never show it) and matches `trustedHosts` from `GET /dsh-restart-win/api/meta` (`.suffix`, `*.suffix` or an exact hostname); if `meta` is unavailable it falls back to "hostname ends with `.ts.net`".

**What the panel shows**:

- A 34px `⏹` button on the right edge; opening it lists running sessions (refreshed every 5 s).
- The list comes from `GET /dsh-restart-win/api/sessions`: the host scans the last 400 events of every live session and marks it `running` only when the newest turn event is `turn/start` with no matching `turn/end`. "Opened in this browser" (`/archived-sessions/active-session`) is **not** treated as running.
- Titles are merged lazily from `/archived-sessions/sidebar-state` `titles` (an order of magnitude faster than `/archived-sessions/sessions`); without a title the row shows `session…last4` with the full id in `title`.
- Stop posts to `/api/session/cancel` with
  `{"type":"client-request","rpcId":"…","method":"session/cancel","payload":{"args":{"request":{"sessionId":"…"}}}}`
  and distinguishes "stopped", "no running turn in that session" and "stop failed" via `result.ok` / `result.value.accepted`.
- An empty list prints an explicit empty state.

**API contract (the client uses only these four; no invented runtime fields)**:

| Endpoint | Method | Purpose | Shape |
| --- | --- | --- | --- |
| `/archived-sessions/active-session` | GET | "which sessions this page has opened" — **not** "running"; first paint only | `{"activeSessionIds":["…"]}` |
| `/archived-sessions/sidebar-state` | GET | title map, used to replace short ids; an order of magnitude faster than `/archived-sessions/sessions` | `{"titles":{"<sessionId>":"<title>"}}` |
| `/dsh-restart-win/api/sessions` | GET | real runtime state: the newest `turn/start`/`turn/end` among the last 400 events per live session | `{"ok":true,"items":[{"sessionId","cwd","createdAt","parentSession","running","turn","runningSince","lastTurnEvent","lastEventAt"}]}` |
| `/api/session/cancel` | POST | cancel the session's current turn | see below |

Cancel envelope (a wrong field name is rejected by the gateway as `gateway/bad-request` / `gateway/arguments-invalid`):

```json
{"type":"client-request","rpcId":"…","method":"session/cancel","payload":{"args":{"request":{"sessionId":"…"}}}}
```

Success: `{"type":"server-response","rpcId":"…","result":{"ok":true,"value":{"accepted":true}}}`. `accepted:false` means "that session has no running turn", not a failure.

**How to verify** (host modules load at startup, so restart the host first):

```powershell
curl.exe -s --noproxy '*' http://127.0.0.1:<port>/dsh-restart-win/api/sessions
# create a long-running probe session (session_bridge_create -> Start-Sleep 600),
# click Stop in the panel, then confirm with session_bridge_status that openTurn is
# no / the session is idle. Reload the page and restart the host once each: the ⏹
# must still be there and must exist exactly once (the widget removes a stale node
# with the same id before mounting).
```

**Limits**: only the last 400 events per session are scanned; a very long silent turn whose `turn/start` fell out of that window is reported as idle. The panel is a fallback, not a replacement for the native control.


### 4.8 Three install layouts: `app.asar`, `app.asar + dsh-runtime`, and unpacked `resources\app`

Some patching tools (bridges that rewrite the desktop bundle) replace `resources\app.asar` with an unpacked `resources\app\dsh` directory. The engine detects both: it looks for the asar file first, then for `resources\app\dsh`, and uses whichever exists for discovery, deep verification and the shared-scope repair. `-Status` reports the instance either way; a missing `app.asar` alone is no longer treated as "desktop runtime missing".

The community desktop-host heap patch keeps `app.asar` but rewrites `/lib/main.js` to launch the bundled official `node.exe` against an extracted `resources\dsh-runtime` tree. The engine reads `/lib/main.js` from the asar and, when it points at `dsh-runtime` and the entry exists, treats `resources\dsh-runtime` as the runtime directory; `-Status`, `-Stop`, restart and instance identity checks still discover the official-Node host.

`-RepairSharedScope` (also run automatically before a desktop launch) rebuilds `<DSH_HOME>\profiles\node_modules` against the `sha256` manifest in `dsh/desktop-runtime.json` from either the asar or the unpacked layout. It compares file content, not just size, writes changed files atomically, and moves stale or extra files into a quarantine backup directory instead of deleting them. Missing sources, unreadable manifest entries or any write error fail closed; with `-DryRun` it reports the plan and makes no writes.

## 5. Host tools

### Safe plugin installation

Start with `install_plugin` action `plan` or run a preview against the intended profile.

```powershell
pwsh -NoProfile -File .\scripts\dsh-plugin-install.ps1 -Profile web -Spec '@scope/example@1.2.3' -WhatIfPlan -Report .\plan.json
```

Review `lock.issues` and `lock.repairs`. The preview reads the profile without changing it. To install, use action `install` or replace `-WhatIfPlan` with `-Confirm -Detach` and give the run a fresh report path. Use `-Bundle` only when adding an entry to the profile's bundles. A successful handoff means the job launched. Check the **final report** after restart for `installed`, `lock.seal`, `rollbackOk` and `healthy`. An external caller that already stopped the host can use `-OnDemand` and must handle the subsequent start and health check itself.

Version 0.6.18 checks single-importer pnpm v9 locks, direct package names, sources, versions, peer suffixes, installed locations and the hidden lock. The script copies its recovery tools outside the profile, checks that the host has stopped and repeats the inspection. It can reconstruct a missing mirror, correct a stale mirror specifier when the resolved graph matches, and restore an unambiguous missing hoist entry. Conflicting graphs and unexplained version differences block the install. A newer self-updated `dsh-remote` qualifies only after both public releases, package contents, the unchanged dependency graph and a frozen scratch lock have been verified. That path needs npm's tar reader, registry access and matching pnpm. It preserves the selected update mode and never disables pnpm release-age checks.

The snapshot contains the original ledgers, a verified rollback baseline, and the final state before startup. Keep it private. When a writer cannot be stopped or later edits conflict, inspect the report and files before resuming. A timeout or successful rollback always leaves the requested installation unsuccessful. Check the actual plugin after restart. This guard runs only through this install channel.

Every argument is whitelist-validated before it reaches an argv array (a shell string is never built); an invalid value returns an error instead of falling back to a default. Each tool can be switched off through `tools`.

### 5.1 `win_restart`

Start a restart (or start / stop / dry-run / record / scheduled-task management). **Restart-class actions run detached**: the tool returns `{ started, runId, resultFile }` immediately and the engine touches the host only after `restartDelayMs` (default 1500 ms), so this call's result is already on disk.

| Parameter | Type | Default | Meaning |
|---|---|---|---|
| `action` | string enum | `restart` | `restart` safe full restart; `start` launch only; `stop` stop only; `status` read-only snapshot; `dry_run` rehearse; `record` save the launch command; `task_register` / `task_unregister` manage the scheduled task; `preflight` / `verify_only` long isolated verification |
| `fast` | boolean | false | Skip deep verification. With a running instance the engine still refuses to stop unless `forceUnverified` is also set |
| `skipGuiProbe` | boolean | false | Skip the pre-stop main-process smoke test (gui-smoke). Only for a known false positive; it does not fix a caller environment that launches the app in Node mode |
| `forceUnverified` | boolean | false | Explicitly accept stopping an instance that was not deep-verified (only meaningful with `fast`) |
| `viaTask` | boolean | false | Let the scheduled task perform the restart, leaving the host process tree |
| `dryRun` | boolean | false | Rehearse; valid only with `action=restart`, equivalent to the engine's `-DryRun` |
| `tryCtrlC` | boolean | false | Try one graceful Ctrl+C before terminating |
| `waitIdleSec` | integer | 0 | Seconds to wait for the session to go idle (0 = do not wait) |
| `idleMaxSec` | integer | 300 | Hard cap on the idle wait |
| `delayMs` | integer | config `restartDelayMs` | Detached actions: delay before the engine touches the host |
| `profile` / `port` / `bindHost` | string / integer / string | config values | Per-call override of profile, port, probe address |
| `hostKind` | string enum | config value | `auto` / `web` / `desktop`; desktop discovers the random port and stops the Electron main tree |
| `dshHome` / `stateDir` | string | config values | Per-call override of the DSH home and the engine state directory |
| `taskName` | string | config value | Scheduled-task name |
| `pwshPath` | string | auto | PowerShell executable (default `pwsh`, then `powershell.exe`) |
| `readySec` / `verifyReadySec` / `graceSec` / `portFreeSec` | integer | 90 / 150 / 3 / 30 | Wait budgets |
| `session` | string | current session | Session id the resume notice is addressed to |
| `reason` | string | engine default | Reason text stored in the resume notice |
| `recordCommand` | string | — | Required for `action=record`: the exact command that started the host |
| `recordWorkingDirectory` | string | — | `action=record`: the working directory the host was started in |
| `verifyTempRoot` | string | `%TEMP%` | Temp root for the isolated verification instance |

Output: `ok`, `action`, `started`, `state` ∈ `ok`/`failed`/`running`, `runId`, `resultFile`, `exitCode`, `summary`, `error`, `delayMs`, `detail`. `state=running` means scheduled; read the verdict with `win_restart_result`.

### 5.2 `win_restart_status`

Read-only snapshot, runs in the foreground, changes nothing. Parameters: `profile`, `port`, `bindHost`, `dshHome`, `stateDir`, `pwshPath`.

Output: `ok`, `state`, `result`, `version`, `exitCode`, `durationMs`, `hostUrl`, `targetPid`, `warnings[]`, `status` (the engine `status` object passed through unchanged: `instances` / `http` / `serving` / `bootRecord` / `lastRestart` / `marker` / `launchUrl` …), `stateDir`, `logPath`, `error`, `stderrTail`.

### 5.3 `win_restart_preflight`

Long isolated verification: symlink-privilege probe plus a real throw-away boot in a temporary home. **Nothing production is touched.** Runs detached and returns `{ started, runId, resultFile }` immediately.

| Parameter | Type | Default | Meaning |
|---|---|---|---|
| `mode` | string enum | `preflight` | `preflight` or `verify_only`; the engine handles both in one branch, so they are equivalent (see §8) |
| `delayMs` | integer | config `restartDelayMs` | Delay before the isolated run starts |
| `verifyTempRoot` | string | `%TEMP%` | Temp root for the isolated instance |
| `profile` / `port` / `bindHost` / `dshHome` / `stateDir` / `pwshPath` | — | config values | As in `win_restart` |
| `readySec` / `verifyReadySec` / `graceSec` / `portFreeSec` | integer | 90 / 150 / 3 / 30 | Wait budgets |

Output: `ok`, `started`, `state` ∈ `running`/`failed`, `mode`, `runId`, `resultFile`, `delayMs`, `error`, `detail` (includes `verifyTimeoutMs`). Read the verdict with `win_restart_result`.

### 5.4 `win_restart_result`

Read back a detached run by `runId` (or an explicit `resultFile` inside `stateDir`). Four states: `ok` / `failed` / `running` / `unknown`.

| Parameter | Type | Default | Meaning |
|---|---|---|---|
| `runId` | string | — | Id returned by `win_restart` / `win_restart_preflight`, e.g. `20260101-120000-a1b2c3` |
| `resultFile` | string | — | Explicit result file; must live inside `stateDir` |
| `stateDir` | string | config value | Set when that run used a non-default state directory |
| `waitMs` | integer | 0 | Wait up to this many milliseconds (max 120000); 0 = read once |

Output: `ok`, `state`, `runId`, `resultFile`, `action`, `startedAt`, `finishedAt`, `exitCode`, `summary`, `ageMs`, `error`, `envelope` (the engine envelope as written).

---

## 6. The command line: `dsh-restart-win`

`bin/dsh-restart-win.mjs` is the CLI twin of the engine: no config layer, no extra validation, exactly the engine's switches and exit codes. Stdio is inherited, so a long run prints live.

```powershell
dsh-restart-win -Status -Json
dsh-restart-win -Preflight -ResultFile "$env:TEMP\preflight.json"
dsh-restart-win -DryRun
```

The `%LOCALAPPDATA%\dsh-restart\bin\dsh-restart-win.cmd` shim that `install.ps1` writes just forwards to this entry point through `node`.

### 6.1 Every engine switch

| Switch | Value | Effect |
|---|---|---|
| `-Status` | — | Read-only status |
| `-DryRun` | — | Rehearse without side effects |
| `-Start` | — | Launch only (cold start); writes no resume notice and never stops an already-running instance |
| `-Stop` | — | Stop only (mutually exclusive with `-Start`) |
| `-Json` | — | Emit a single JSON object on stdout |
| `-Fast` | — | Skip deep verification |
| `-SkipGuiProbe` | — | Skip the pre-stop main-process smoke test (gui-smoke); it skips the check, not the real launch environment |
| `-ForceUnverified` | — | With `-Fast`, explicitly accept an unverified stop; the human override when the verification a full restart requires cannot run |
| `-ForceStorage` | — | Continue even when the storage preflight fails (only after you have decided the `workspace` domain is already broken and you are repairing it by hand) |
| `-VerifyOnly` | — | Deep verification only |
| `-Preflight` | — | Equivalent to `-VerifyOnly` |
| `-Record` | — | Write the launch record |
| `-RegisterTask` / `-UnregisterTask` | — | Register / delete the scheduled task |
| `-TryCtrlC` | — | Try one graceful Ctrl+C before terminating |
| `-ViaTask` | — | Let the scheduled task do it (returns immediately) |
| `-ViaTaskInner` | — | Marker used by the scheduled task; no branch consumes it, kept for compatibility |
| `-ResultFile` | path | Write the final result JSON there (every terminal outcome) |
| `-NoWait` | — | Do not linger at the end: skip the 20 s boot-token wait and scan once |
| `-Profile` | string | DSH profile (default `web`) |
| `-HostKind` | `auto` / `web` / `desktop` | Host shape; `auto` detects DSH Desktop and otherwise stays on `dsh web` |
| `-RepairSharedScope` | — | Rebuild `<DSH_HOME>\profiles\node_modules` (the base-package projection the desktop host resolves `@deepseek-ai/*` from) from the installed `app.asar` or unpacked `dsh` tree, then exit. Every file is verified against the `dsh/desktop-runtime.json` sha256 manifest and compared by content (not size); changed files are written atomically, stale/extra files are quarantined to a backup instead of deleted, and missing manifest/source or write errors fail closed. With `-DryRun` it makes no writes |
| `-CheckShadowed` | — | Move any `@deepseek-ai/*` inside the profile whose version differs from the app's own copy into `.stale-packages` (that shadowing makes the `settings` service never register: the app shows *Web RPC failed* and six plugins stay pending) |
| `-Port` | int | Host port (default `3080`; also names the mutex) |
| `-BindHost` | string | Probe address (default `127.0.0.1`). It does **not** change the host's listen address — see §8 |
| `-DshHome` | path | DSH home (default `%DSH_HOME%`, else `%USERPROFILE%\.dsh`) |
| `-StateDir` | path | State directory (default `%DSH_RESTART_HOME%`, else `%LOCALAPPDATA%\dsh-restart`) |
| `-ReadySec` / `-VerifyReadySec` / `-GraceSec` / `-PortFreeSec` | int | 90 / 150 / 3 / 30 seconds |
| `-WaitIdleSec` / `-IdleMaxSec` | int | Idle wait and its cap (0 / 300) |
| `-Session` | string | Target session for the resume notice; `auto` picks the newest one |
| `-Reason` | string | Reason text in the resume notice |
| `-RecordCommand` / `-RecordWorkingDirectory` | string | Launch command and working directory for `-Record` |
| `-TaskName` | string | Scheduled-task name (default `DSH Restart`) |
| `-VerifyTempRoot` | path | Temp root for the isolated verification instance (default `%TEMP%`) |
| `-DoNotTouchDshHome` | — | Compatibility switch: no branch consumes it, so it behaves as a no-op |

`-Start` is launch-only: when an instance is already running it leaves that instance untouched. A full restart fails closed whenever its required verification cannot run; the only bypass is the explicit `-Fast -ForceUnverified` pair. Before stopping, the engine re-checks the target process identity (fresh pid, start time and parent chain) so a pid reused during verification is not killed.

---

## 7. Configuration

Configuration lives under the plugin row's `config` in `cordis.patch.yml` (or in the host's plugin settings UI). The defaults are exactly the behaviour the engine already had on Windows.

| Key | Type | Default | Meaning |
|---|---|---|---|
| `profile` | string | `web` | DSH profile being restarted |
| `hostKind` | string | `auto` | Host shape: `auto` detects DSH Desktop, `web` / `desktop` pin it |
| `port` | integer | `3080` | Host port; also the mutex name and the discovery key |
| `bindHost` | string | `127.0.0.1` | Address used for probes and status display. **Changing it does not change the host's listen address** (see §8) |
| `dshHome` | string | `''` | Empty = `%DSH_HOME%`, then `%USERPROFILE%\.dsh` |
| `stateDir` | string | `''` | Empty = `%DSH_RESTART_HOME%`, then `%LOCALAPPDATA%\dsh-restart`. Keep the default to reuse existing logs, boot records and resume notices |
| `taskName` | string | `DSH Restart` | Scheduled-task name (used by `-ViaTask` / `-RegisterTask` / `-UnregisterTask`) |
| `pwshPath` | string | `''` | Empty = auto: `pwsh` first, then `powershell.exe` |
| `readySec` | integer | `90` | Wait budget for the restarted host to become ready |
| `verifyReadySec` | integer | `150` | Readiness budget for the isolated verification instance |
| `graceSec` | integer | `3` | Graceful stop grace period |
| `portFreeSec` | integer | `30` | Wait budget for the port to be released |
| `restartDelayMs` | integer | `1500` | The tool returns first, then waits this long before touching the host |
| `toolTimeoutMs` | integer | `30000` | Foreground short-task timeout |
| `verifyTimeoutMs` | integer | `600000` | Budget for a detached verification run (also bounds how long `win_restart_result` waits) |
| `trustedHosts` | string[] | `[]` | Extra `Host` authorities the dashboard API accepts besides loopback: exact hostnames or `*.suffix` wildcards. Needed when the GUI is reached through a reverse proxy such as `tailscale serve` (`Host: <host>.tailnet.ts.net`); loopback-only stays the default |
| `injectHostEnv` | boolean | `true` | Whether to inject `DSH_UC_PROFILE_NODE_MODULES` / `NPM_CONFIG_LEGACY_PEER_DEPS` into the child process that becomes the host (see 7.1); `false` starts the engine with `DSH_RESTART_INJECT_HOST_ENV=0` so it skips them |
| `tools.restart` | boolean | `true` | Register `win_restart` |
| `tools.status` | boolean | `true` | Register `win_restart_status` |
| `tools.preflight` | boolean | `true` | Register `win_restart_preflight` |
| `tools.result` | boolean | `true` | Register `win_restart_result` |

An invalid value fails plugin load with the field name (`dsh-restart-win config: <field>: ...`); nothing silently falls back to a default.

### 7.1 The two environment variables injected when launching the host

Before launching the host, the engine writes two variables into the environment of **the process it is about to start**:

| Variable | Value | Why it exists |
|---|---|---|
| `DSH_UC_PROFILE_NODE_MODULES` | `<DshHome>\profiles\node_modules` | Plugins live under the profile's `node_modules`; without an explicit pointer the update checker can install a package into `node_modules` **without** updating `package.json` and `pnpm-lock.yaml`, so the next install drops it |
| `NPM_CONFIG_LEGACY_PEER_DEPS` | `true` | The rc host's peer ranges rarely agree; without this flag `npm` fetching packages in a temporary directory fails with ERESOLVE |

Three things to know:

1. **Process scope only.** The values are set in the engine's own process environment and reach the new host through `Start-Process`. Nothing is written at user or machine level, so nothing survives the host and the npm in your own terminal is unaffected.
2. **You can turn it off.** With `injectHostEnv: false` (default `true`) the plugin starts the engine with `DSH_RESTART_INJECT_HOST_ENV=0`; the engine skips both injections and records a `skip` step. Use it on a machine that does not need these workarounds — the default reproduces the old behaviour.
3. **Check that nothing leaked into the system** (both must print nothing):

```powershell
[Environment]::GetEnvironmentVariable('NPM_CONFIG_LEGACY_PEER_DEPS', 'User')
[Environment]::GetEnvironmentVariable('DSH_UC_PROFILE_NODE_MODULES', 'User')
```

---

## 8. Three interface facts you must know

1. **`-Preflight` and `-VerifyOnly` are equivalent.** The old help text implied `-Preflight` did an extra symlink preflight; both actually run the same branch and both probe the symlink privilege. The documentation states the equivalence and does not invent a difference.
2. **`-BindHost` is not part of the launch command.** Which address the host binds is decided by the launch record (`boot-record.json`) or the default launch plan; `-BindHost` only affects the probe URL and the status display. To change the listen address, change the launch record, not this setting.
3. **`-DoNotTouchDshHome` is a dead parameter.** It is declared, accepted, and no branch consumes it, so it behaves as a no-op. It stays for command-line compatibility.

With `-Json` / `-ResultFile` the envelope also carries a `phases` key with the milliseconds spent in
each stage (`pre-check`, `host-kind`, `instances`, `instances-2`, `cim`, `history`, `probe:<port>`,
`http-probe`, `auth-file`, `auth-log`, `auth-url`, `total`). Repeated labels (several probes of the same
port) are summed, not overwritten, so the parts add up to `total`. It is only produced on the machine
interface, costs nothing in human mode, and the fourteen required envelope fields and their levels are
unchanged.

Each `instances[].probe` entry also carries a `stage` and a `content-type` (JSON field `ct`), which separates the three ways a port can end up
"not picked": `http` (actually probed, `status` is what it answered), `skipped` (known not to be the
host's face — learned from an earlier measurement, `known: "aux"`), `unprobed` (not probed this round
because the first 200 stopped the sweep; `instances-2` fills it in), and `budget-exhausted` (the probe
budget ran out). Learned auxiliary ports live in `%LOCALAPPDATA%\dsh-restart\aux-ports.json`, keyed by
the Electron main pid — a new app start invalidates the old conclusions. A `401` face is never recorded
as auxiliary: it may be the host's own face during early startup.

### 8.1 When a desktop host listens on several ports, which one is picked

The DSH Desktop host starts with `--port 0`, so it may end up listening on several faces at once. One
measured example: `3082` → `200` (the default face, this is `-Status`'s `http`), `4173` → `200`
(`dsh-browser`'s debugging protocol — also a 200, but not the host's HTTP face), `48691` → `401`
(the token-gated panel face), `48696` → `404` (a fallback route with nothing behind it yet).

The engine probes them in the order **401 > 200 > 303 > anything else**, stops at the first hit, and
records every attempt in `instances[].probe` (status, milliseconds, stage). `401` ranks second because
"port bound, auth layer asking for a token" also means the service is alive; a debugging face that also
answers 200 can only be avoided by rank, never by guessing the port number. Right after a restart the
host answers `404` on its random port for about a second before flipping to `401`/`200`, so a candidate
that answered with a status code is asked once more 700 ms later — a port that refuses connections is
never waited on twice.

Two corrections from 2026-11-27, both measured on this machine:

- A `404` whose `content-type` is `application/json` is the host's **router fallback** (it answers in
  milliseconds), never the host's face. It now ranks below every other fallback and is learned into
  `aux-ports.json` regardless of whether a ready face was found — previously the real face could time
  out once and the JSON face won, so `-Status` reported `48xxx+14/404` instead of the live `401` face.
- When nothing is ready and at least one port connected but never answered, those ports are probed a
  second time before a 404 fallback is reported. A busy host looks exactly like that: the socket
  connects, the read times out. The second pass only runs on the already-bad path (measured: 5.7 s
  instead of a wrong answer; the healthy path is unchanged at 0.8 s).

---

## 9. Exit codes and terminal words

Exit codes and `result` words are an existing scriptable interface and have not changed. With `-Json` they appear as `exitCode` / `result` in the envelope, and the process exit code matches.

| Exit code | `result` word | Meaning |
|---|---|---|
| 0 | `restarted-ok` | Restart succeeded |
| 0 | `status` | Read-only status returned |
| 0 | `verify-only-ok` | Preflight / deep verification passed |
| 0 | `dry-run` | Rehearsal completed (no side effects) |
| 0 | `stopped` | Stop completed, or there was no target instance |
| 0 | `task-registered` | Scheduled task registered / updated |
| 0 | `task-unregistered` | Scheduled task deleted |
| 0 | `via-task-dispatched` | Handed to the scheduled task, returned immediately |
| 0 | `recorded` | Launch record written |
| 0 | `rescued-after-abort:<reason>` | Abort happened after the stop; rescue launch succeeded |
| 1 | `aborted:<first exception line>` | Uncaught exception (the terminal outcome is still recorded) |
| 1 | `task-register-failed` | Scheduled-task registration failed |
| 1 | `task-unregistered` | `schtasks /Delete` failed (task missing or access denied); the envelope also carries ok=false |
| 2 | `locked` | Another restart is already running (no queueing, no retry) |
| 2 | `engine-requires-pwsh` | This action needs pwsh 7.4+; aborted before the stop |
| 2 | `invalid-args` | Illegal argument combination (e.g. `-Stop` with `-Start`) |
| 3 | `config-invalid` | `--dump-config` combination check failed; the old instance was untouched |
| 4 | `verify-only-failed` | Preflight / deep verification failed; logs are kept |
| 4 | `verify-failed` | Pre-restart deep verification failed; the old instance was untouched |
| 5 | `gate-blocked` | Configuration-operation gate hit (transaction / lock files) |
| 6 | `stop-failed` | Stop failed (including permission boundaries) |
| 7 | `port-busy` | Port was not released; launch abandoned |
| 8 | `ready-failed:<reason>` | Not ready after launch; this launch chain was collected. Reason ∈ `port-owner-mismatch` / `exited` / `timeout` / `main-crashed` |
| 9 | `via-task-failed` | Task not registered, or triggering it failed |
| 10 | `verify-required` | An instance exists and the restart is unverified: refused |
| 11 | `launch-prereq-failed` | Launch preflight failed; aborted before the stop |
| 12 | `stop-refused` | The port owner is not node / dsh / bun; stop refused |

The four `ready-failed:` reasons and the `rescued-after-abort:` / `aborted:` prefixes are literal contracts: logs and troubleshooting scripts depend on them.

---

## 10. State directory and files

Default state directory: `%LOCALAPPDATA%\dsh-restart` (override with `stateDir`; keep the default to reuse the existing files).

| File | Written by | Purpose |
|---|---|---|
| `boot-record.json` | engine (`-Record`) | Launch record: `recordedAt` / `command` / `cwd` / `profile` / `port` / `host` / `dshHome` / `note`; the restart replays this command |
| `restart-history.jsonl` | engine | One JSON audit record per execution (16 fields: `ts` / `version` / `result` / `rc` / `profile` / `port` / `target_pid` / `new_pid` / `url` / `session` / `reason` / `host` / `user` / `steps` / `warnings` / `audit`). **Never rotated** |
| `dsh-restart.log` | engine | One human-readable terminal line per execution |
| `web-auth-url.txt` | engine | Launch-URL cache: `url` / `token` / `pid` / `port` / `profile` / `savedAt` / `source`. Contains a real token — treat it as a credential |
| `host.<hostKind>.out.log` / `.err.log` | engine | stdout / stderr of the launched host (banner appended, then redirected). Separate files per host kind: the desktop app keeps its own log handle for its whole lifetime, so sharing one name makes the other kind's launch fail |
| `dsh-restart.task.xml` | engine (`-RegisterTask`) | Scheduled-task definition, UTF-16LE with BOM (`schtasks` requires it) |
| `fallback\` | engine | Second location when the log / history write fails |
| `runs\<runId>.pending.json` | plugin | Detached-run registration (action, delay, engine script, pwsh source, host pid, launcher pid) |
| `runs\<runId>.request.json` | plugin | Launcher request (delay, runId, execPath, full argv) |
| `runs\<runId>.launch.json` | plugin | Launcher receipt (enginePid, delay, success, engine exit code) |
| `runs\<runId>.result.json` | engine | The `-ResultFile` envelope; `win_restart_result` reads it |

Two other locations:

| Path | Purpose |
|---|---|
| `<DshHome>\.smart-restart\pending-notice.json` | Resume notice `{sessionId, reason, when}`, UTF-8 without BOM, written **before** the stop and deleted by the host once consumed |
| `<DshHome>\.smart-restart\marker.json` | pid / lastBootAt / dshVersion written by the host; the engine only reads it |
| `<VerifyTempRoot>\dsh-verify.<8hex>` | Temporary home of the isolated verification instance; logs are kept on failure |

### 10.1 Pairing with `dsh-pending-notice-waker`

`pending-notice.json` is a hand-off file, and something has to consume it. The consumer is
[`dsh-pending-notice-waker`](https://github.com/BrainZombie/dsh-pending-notice-waker) — a
bundle that runs once, `delaySec` after the host starts, and does nothing else.

| | Engine (this repo) | Waker |
|---|---|---|
| Job | stop the host, start it again | wake the interrupted session once |
| Moment | **before** the stop | **after** the boot |
| Writes | `pending-notice.json` (UTF-8 no BOM, `.tmp` then rename) | `inbox/` / `archive/` / `throttle.json` / `waker.log` under `.smart-restart` |
| If missing | restart still works, the conversation stays dead until you reopen it | it waits for a notice nobody writes and stays silent |

Neither package depends on the other at the package level and neither ships the other, so
installing this engine does **not** install the waker. Install both if you want the restart to
end with the conversation back where it was:

```powershell
# engine (this repo)
pwsh -File .\install.ps1
# waker
pwsh -File <dsh-restart-win>\scripts\dsh-plugin-install.ps1 -Spec link:<path-to>\dsh-pending-notice-waker -Confirm -Bundle
# or, once published: -Spec dsh-pending-notice-waker
```

What the waker does with the notice, in order: rename it into `inbox/` (so an in-flight notice
is never overwritten) → skip if empty `sessionId` (`no-session-id`), older than `maxAgeHours`
(`stale`), or the same session already woke twice within 60 minutes (`throttled`) →
`agents.resume` on a dead session, `agents.get` on a live one → `agent.followup(...)` with the
wake prompt → archive `done`. A resume failure retries up to 3 times (`attempts` written back
into the `inbox/` copy) and then archives `failed-attempts`; a `not found` archives `dropped`
without retrying. Nothing bubbles into the host.

Two details that matter in practice:

- **The preset has to be mounted on wake.** `agents.resume({ resumeSessionId })` restores the
  conversation but not the agent preset, so the official tool groups never compose and the
  woken session runs with third-party plugin tools only. Measured on a real host: 39 tools
  missing and `pwsh` answering `unknown tool "pwsh"`. Waker `>= 0.2.0` reads the persisted
  header and mounts the preset through the same `setup` hook `dsh-api-session-controller`,
  `dsh-acp` and `dsh-subagent` use. Pin `>= 0.2.0` if you rely on this.
- **The symptom is intermittent by design.** `agents.get(sessionId)` short-circuits the resume
  path, so a session the GUI already opened comes back intact and only a session this waker
  revives from dead can lose its composition. If a woken session seems to have "half the
  tools", that is where to look.

Waker config (`enabled` / `delaySec` / `maxAgeHours` / `prompt`) is documented in its own
README; the defaults are `true` / `6` / `24` and a built-in wake prompt that names the
interruption reason and appends `安装结果：<resultPath>` when the notice carries one.

---

## 11. Prerequisites and permissions

| Prerequisite | Why | How |
|---|---|---|
| **Symlink creation privilege** | The host's cold start and the isolated verification both create junctions/symlinks; without them the preflight fails **while the old instance is still running** (exit code 4), so no half-started instance is left behind | Turn on Windows Developer Mode, or run once as administrator |
| **pwsh 7.4+** | `Start-Process -Environment` is what injects the isolated environment | Install PowerShell 7; with only 5.1, verified actions abort with exit code 2 |
| **Permission to terminate the host process** | The stop uses `taskkill`; insufficient rights report `stop-failed` with the root cause | Run as the same user that started the host; a host started under another user or a service context needs matching rights |
| **Scheduled task (only for `-ViaTask` / `-RegisterTask`)** | Lets the executor leave the host process tree | `dsh-restart-win -RegisterTask`; the task registers as `HighestAvailable` |
| **`%DSH_HOME%`** (optional) | Distinguish state when several DSH homes exist | Set the variable, or configure `dshHome` |

---

## 12. Safety boundaries

This plugin **kills and restarts the DSH host you are using**. You own the consequences of that sentence, so here are the boundaries:

1. **You perform the restart.** The plugin supplies the tool; an agent may call it with your authorization, but the moment the host disappears the session is cut. Do not treat it as a silent background operation — watch the first one.
2. **It must be allowed to kill processes.** The stop goes through `taskkill`; there is no "soft landing" guarantee, and `-TryCtrlC` is only one attempt before termination, off by default.
3. **It verifies before it stops, but does not verify your business state.** Deep verification proves that this profile combination can come up and answer `401`/`200`; it does not prove your data, sessions or plugin state are intact.
4. **It does not elevate itself.** No UAC prompt, no system-wide configuration, no user-level environment variable changes (it writes the user PATH only when you run `install.ps1`). The scheduled task runs with the rights it already has.
5. **It is not networked.** Every decision comes from local ports, processes, files and HTTP probes.
6. **`web-auth-url.txt` holds a real token.** Do not paste it into issues, logs or screenshots.
7. **`restart-history.jsonl` is never cleaned up.** It grows for as long as you use it; archive it yourself when it matters.

---

## 13. Troubleshooting

**Access denied during a Windows restart.** The detached engine uses WMI to retain the caller's rights. The Explorer fallback can run with fewer rights. Since 0.6.17, `elev-gate` checks elevation and requests `PROCESS_TERMINATE` for the web host or Desktop main process, immediately closing the handle. A non-elevated engine facing an elevated host, or a confirmed access denial, stops the operation before deep verification. An inconclusive probe logs a warning. The check covers the root process only. Check the failed PID if a child later refuses to exit.

If the handoff is unconfirmed, check the original run's result before trying again. Use `-ViaTask` explicitly only when the registered task targets the intended instance and you want a full restart. It uses its registered parameters, and dispatch alone does not confirm a successful restart.

Look at three places first: the tool's `error` (or the CLI's stderr), the last line of `<stateDir>\dsh-restart.log`, and the last record in `<stateDir>\restart-history.jsonl`.

**The app shows *应用无法启动/Web RPC failed* although the host is listening.** A third-party install can hoist an older `@deepseek-ai/dsh-settings` (or another base package) into the profile's `node_modules`, shadowing the app's copy; the `settings` service then never registers and the welcome window's RPC fails. Run `dsh-restart-win -CheckShadowed` (the engine also does it before every launch and moves the offenders to `.stale-packages`).

**The app no longer starts at all, and its host crash log lists base packages as `ERR_MODULE_NOT_FOUND`.** The desktop host resolves `@deepseek-ai/*` from `<DSH_HOME>\profiles\node_modules` — a projection of the installed `app.asar` (or unpacked `resources\app\dsh`) — and a profile `pnpm install` can prune it or leave old/new files mixed. Run `dsh-restart-win -RepairSharedScope`: it rebuilds the projection against the `dsh/desktop-runtime.json` sha256 manifest, compares file content (not size), writes atomically, quarantines stale/extra files to a backup rather than deleting them, and fails closed on missing sources or manifest errors; `-DryRun` makes no writes. The engine also repairs it automatically before it launches the app. A fresh empty profile fails the same way, so this is not a corrupted profile.

**DSH Desktop 0.3.0-rc.2: the launch immediately exits 0 with no logs.** The 0.3 desktop host (`dsh-desktop-host`) requires the parent IPC `desktop-auth` handshake; a bare Node-mode launch exits cleanly without starting a host. Deep verification handles this through `lib/desktop-verify.mjs`; do not substitute a manual launch of the host entry.

**Cold start/restart fails with `Unable to move the cache: 拒绝访问 (0x5)`, then `ready-failed:exited` (rc=8).** A leftover DSH Desktop Electron main process has no window/renderer/host child, but still holds the userData cache and single-instance lock; 0.6.13 only recognized instances with a `dsh-desktop-host` child, skipped the stop, and collided on the lock. Since 0.6.14 the engine detects a leftover main process of the same Desktop executable before launch (step `stale-gui`), verifies its identity, and stops its tree; `-DryRun` only reports it, and an insufficient-rights failure exits fail-closed with rc=6.

| Symptom / exit code | Cause | Action |
|---|---|---|
| 2 `locked` | A restart is already running (mutex `Local\dsh-restart-p<port>`) | Wait for it; make sure no engine process is stuck |
| 2 `engine-requires-pwsh` | The current PowerShell lacks a capability this action needs | Install pwsh 7.4+, or point `pwshPath` at it |
| 2 `invalid-args` | `-Stop` with `-Start`, or `-ResultFile` is not writable | Fix the argument combination; check the result-file directory |
| 3 `config-invalid` | The `--dump-config` combination check failed | Fix the profile per the logged reason; permission errors are not config errors and do not land here |
| 3 `storage-invalid` | `<DSH_HOME>\storages\workspace.json` fails the schema preflight (a numeric `createdAt`/`updatedAt` epoch is the classic case) | Run `node scripts\workspace-store-doctor.mjs --check`; with the host stopped, `--fix --apply`. A broken record makes the whole `workspace` domain FAILED on the next boot |
| 4 `verify-failed` / `verify-only-failed` | The isolated instance would not start | Read the logs in the kept `dsh-verify.*` directory; usual causes are a missing `node_modules` or missing symlink privilege |
| 5 `gate-blocked` | An unfinished configuration transaction or lock file | Clear `*.transaction` / `RECOVERY_REQUIRED*` first; the log prints the stale-lock recovery command |
| 6 `stop-failed` | Insufficient rights, or the process survived | Check `elev-gate` and the affected PID. Retry from a shell allowed to stop that instance. |
| 7 `port-busy` | The old instance is gone but the port is still held | Find the owner (`netstat -ano -p TCP`) and clear it deliberately |
| 8 `ready-failed:timeout` | The new host was not ready within budget | Raise `readySec`; read `host.<hostKind>.err.log` (on a web host: `host.web.err.log`) |
| 8 `ready-failed:exited` | The new host started and immediately exited | Read the tail of `host.<hostKind>.err.log` / `.out.log`; usually the launch command or the profile |
| 8 `ready-failed:port-owner-mismatch` | The listener on the port is not the process this run launched | Check for a wrapper script; the engine walks the parent chain |
| 8 `ready-failed:main-crashed` | The main process wrote a `crash-*-main.log` and stayed alive (error window) | Read the `Error:` text in the steps, the `gui-smoke-*.log`, and the stderr tail in the steps; fix the startup environment/settings instead of hiding it with `-SkipGuiProbe` |
| 9 `via-task-failed` | Task not registered, or triggering failed | `-RegisterTask` first, then `-ViaTask` |
| 10 `verify-required` | `-Fast` met a running instance | Drop `-Fast` and verify, or pass `-ForceUnverified` explicitly |
| 11 `launch-prereq-failed` | The first word of the launch command does not resolve, or the cwd `package.json` defines it as a local script | Write a runnable command with `-Record`, then restart |
| 12 `stop-refused` | The port owner is not node / dsh / bun | Identify that process; the guard exists to avoid killing the wrong thing |
| 0 `rescued-after-abort:` | Abort happened after the stop; a rescue launch already ran | The host is back — still check the abort reason in the log |
| tool returns `state=unknown` | The `runId` does not exist, or the result file is not written yet | Call `win_restart_result` with `waitMs`, or confirm `stateDir` matches |

Deep verification is slow (default budget 150 s × up to two attempts, plus assembling the isolated home). `win_restart_preflight` returning `running` is normal: poll with `win_restart_result`.

---

## 14. What is verified and what is not

**Exercised by this repository's automation, with output you can reproduce**: the parameter table (35 parameters; `-ResultFile` / `-NoWait` added), the exit-code literal set, the single-object `-Json` envelope, real `-Status` / `-DryRun` / `-Preflight` runs, `-ResultFile` on success and on an unwritable path, the `-Stop -Start` conflict path, human mode emitting no JSON line, `scripts/check-encoding.ps1` with `errors=0` under both pwsh 7 and Windows PowerShell 5.1, `install.ps1` idempotency and `-WhatIf`, `npm test`, the four tools loading without a host, `win_restart_status` against the real engine, the CLI matching the engine's exit code, a detached run returning in under 5 s and settling to `ok` after the delay, and engine stdout never entering host stdio.

**"Can it run on another machine" has one concrete data point**: on a fresh clone (the repository pins line endings with `.gitattributes` and `eol=lf`), `npm test` exited 0 — selftest 77 passed, parity asserted all 243 rows, integration 16 passed with 1 skipped — and the engine was still UTF-8 BOM + LF in that clone (`scripts\check-encoding.ps1` passed). So "clone it on another machine and it runs" is a measurement, not a promise. The install-side activation step was exercised against a fixture profile too: it backs the original manifest up, appends at the end, keeps the other bundles' relative order, skips on a second run, and **refuses** to write `dsh.profile.bundles` when the package is not actually present in the profile (that "listed but not installed" state is what the host otherwise skips silently).

**Not executed by this repository's automation** (they stop the host, need administrator rights, or need a live instance; the logic was ported line by line and the decision paths were not changed):

| Not verified | Why it was not run | How to check it once yourself |
|---|---|---|
| A full restart (the default action) | It kills the current host and interrupts running sessions | When an interruption is acceptable: `dsh-restart-win -DryRun` to confirm the plan, then one real restart |
| `-Stop` against a live instance | Same | Pick an idle window; `-DryRun` first |
| `-RegisterTask` / `-UnregisterTask` | Writes a system scheduled task, may need administrator rights | `dsh-restart-win -RegisterTask`, then check `schtasks /Query /TN "DSH Restart"` |
| `-ViaTask` dispatch | Depends on the previous row | After registering, run `-ViaTask` and read the task's last result |
| `-TryCtrlC` | Needs an interactive host console; off by default | Only enable it when you know the consequences |
| `-ForceUnverified` | Its semantics *are* accepting the risk | Not recommended as routine use |

So treat "not verified" as "not tried", not as "broken" — but do not make your first real restart happen during a critical window.

---

## 15. Development and tests

```powershell
npm ci --ignore-scripts
npm test                                  # unit, contract and lock tests
pwsh -NoProfile -File test/probe-install-lock.ps1   # isolated installer, simulated host and pnpm
npm run probe                             # slow probes: port face / stale shell / crash + userData / budget / clean GUI env / workspace v3 preflight
node test/parity.mjs                      # asserts every docs/parity-matrix.md row has an implementation and evidence
pwsh -NoProfile -File scripts\check-encoding.ps1
powershell.exe -NoProfile -File scripts\check-encoding.ps1
```

Encoding rules (both engines must parse the same file):

- `.ps1` must be **UTF-8 with BOM + LF**. Without the BOM, Windows PowerShell 5.1 parses a script containing Chinese as the local code page and reports dozens of syntax errors.
- `scripts/dsh-restart.task.xml` must be **UTF-16LE with BOM** (`schtasks` requires it).
- The `.cmd` shim must be **pure ASCII + CRLF** (`cmd.exe` reads it with the OEM code page).

Repository layout:

```
lib/index.js              plugin entry: normalize config → resolve tools → register / dispose
lib/config.js             config and call-argument normalization, whitelist validation (pure, fail-closed)
lib/paths.js              pwsh / engine script / dshHome / stateDir / runs directory resolution
lib/runner.js             argv builder, foreground runs, detached runs, run-record I/O
lib/tools.js              the four tool definitions (parameters, output schema, render, execute)
lib/delayed-spawn.mjs     detached launcher: wait restartDelayMs, then run the engine to completion
bin/dsh-restart-win.mjs   CLI: forwards arguments to the engine
scripts/dsh-restart.ps1   the engine (single source of executable truth)
scripts/dsh-restart.task.xml  scheduled-task template (placeholder form)
scripts/check-encoding.ps1    encoding / newline / dual-engine parser check
install.ps1               add to profile + write the PATH shim
test/selftest.mjs         unit and contract tests
test/probe-hostport.ps1   real-socket check of -Status' port selection (extracts the engine's own
                          Get-HostFaceScore / Resolve-HostPort / Invoke-HttpProbe and drives them against two live faces)
test/probe-desktop-watchdog.ps1 crash-record attribution / userData discovery probe (fake APPDATA)
test/probe-budget.ps1     budget text vs formula consistency (five modes)
test/probe-clean-env.ps1  GUI launch environment: ELECTRON_RUN_AS_NODE must be deleted, not blanked
test/probe-stale-shell.ps1 stale Electron shell filtering (fake process table, no real process killed)
test/probe-workspace-v3.ps1 Test-StoragePreflight against v2/v3 workspace fixtures (valid, dangling env, shared env, bad resources)
docs/parity-matrix.md     capability matrix (source position, target, verification per row)
docs/migration.md         switching from the old engine and rolling back
```

CI (`.github/workflows/ci.yml`): Ubuntu runs the Node tests and `node --check`; Windows runs the dual-engine `check-encoding`, `Parser::ParseFile` over every `.ps1`, `npm test` and `test/parity.mjs`.

---

## 16. Uninstall and rollback

```powershell
# 1. remove the plugin from the profile (tools disappear on the next host start)
#    installed from GitHub, the dependency name is still the package name
dsh plugin --profile web remove @brainzombie/dsh-restart-win

# 2. also delete "@brainzombie/dsh-restart-win" from dsh.profile.bundles
#    step 1 alone leaves the host printing skipping profile bundle on every start

# 3. delete the PATH shim (optional)
Remove-Item "$env:LOCALAPPDATA\dsh-restart\bin\dsh-restart-win.cmd"

# 4. delete the scheduled task (only if you registered it)
dsh-restart-win -UnregisterTask
```

The state directory is **not** deleted by default: the logs, launch record and history under `%LOCALAPPDATA%\dsh-restart` are assets — deleting them throws away resume and troubleshooting evidence. Remove the whole directory only when you are sure.

Rolling back to the old engine: [docs/migration.md](https://github.com/BrainZombie/dsh-restart-win/blob/main/docs/migration.md) has the full sequence (freeze the old directory as an archive → let the plugin take over → switch back when needed) and a line-by-line table from old commands to the new tools and CLI.

---

## 17. License

MIT, copyright BrainZombie. See [LICENSE](LICENSE).
