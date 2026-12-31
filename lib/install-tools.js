/**
 * The install_plugin tool: put a plugin into the current profile through the
 * safe channel (`scripts/dsh-plugin-install.ps1`) instead of letting pnpm
 * rebuild the tree under a running host.
 *
 * Why a separate tool and not a patch to DSH's own `plugin_manager`:
 * `plugin_manager` lives inside the installation (`dsh-plugin-manager/tools`)
 * and calls `runProfilePnpm` directly — there is no hook between the tool and
 * pnpm. Rewriting a file inside the app works until the next update replaces
 * it. This tool is the opt-in path: the host is stopped first, the profile is
 * snapshotted, and a failed install rolls back instead of leaving a half
 * relinked tree.
 *
 * A plan inspects the profile without rewriting it. Installation hands off
 * to a detached script, which survives the host shutdown and owns the lock
 * checks, snapshot, install, rollback and restart. The final report is the
 * authority on whether the requested version was installed.
 *
 * Like `lib/tools.js`, this module imports nothing from the host: `defineTool`
 * arrives as a parameter.
 */
import { execFile, spawnSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
// The restart tool already knows how to read the calling session out of `exec`;
// installs need the same value, because the continuation notice that wakes the
// session is written before the stop and skipped without it.
import { sessionIdFromExec } from './tools.js';
import {
    ensureDirectory,
    isFile,
    resolveDshHome,
    resolvePwsh,
    resolveStateDir,
    runsDir,
} from './paths.js';
import {
    extractJsonObject,
    newRunId,
    runFilePaths,
} from './runner.js';

/** Actions the tool exposes. */
export const INSTALL_ACTIONS = Object.freeze(['status', 'plan', 'install', 'repair_scope', 'check_shadowed']);

/** The profile `dsh` boots by default when the call does not name one. */
const DEFAULT_PROFILE = 'web';
/** A profile is a directory name under `<DSH_HOME>/profiles`. */
const PROFILE_RE = /^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$/;

const NULLABLE_STRING = Object.freeze({ oneOf: [{ type: 'string' }, { type: 'null' }] });
const NULLABLE_INTEGER = Object.freeze({ oneOf: [{ type: 'integer' }, { type: 'null' }] });

function messageOf(error) {
    return error instanceof Error ? error.message : String(error);
}

function tail(text, limit = 1200) {
    const value = typeof text === 'string' ? text.trim() : '';
    if (value === '') return '';
    return value.length <= limit ? value : `…${value.slice(-limit)}`;
}

/** Parse JSON even if a producer on Windows PowerShell wrote a UTF-8 BOM. */
function parseJsonText(text) {
    const source = String(text ?? '');
    return JSON.parse(source.charCodeAt(0) === 0xfeff ? source.slice(1) : source);
}

/**
 * Kill a child and every descendant it spawned. Node's own timeout signal only
 * terminates the direct child on Windows, leaving pwsh/robocopy descendants
 * alive to keep writing the profile after a timeout. `taskkill /T /F` walks the
 * tree from the root process before falling back to a direct kill.
 */
function terminateProcessTree(child, env) {
    if (!child || typeof child.pid !== 'number' || child.pid <= 0) return;
    if (process.platform === 'win32') {
        const systemRoot = env?.SystemRoot || env?.SYSTEMROOT
            || process.env.SystemRoot || process.env.SYSTEMROOT || 'C:\\Windows';
        const taskkill = join(systemRoot, 'System32', 'taskkill.exe');
        try {
            const result = spawnSync(taskkill, ['/PID', String(child.pid), '/T', '/F'], {
                windowsHide: true,
                stdio: 'ignore',
            });
            if (result.error) {
                spawnSync('taskkill', ['/PID', String(child.pid), '/T', '/F'], {
                    windowsHide: true,
                    stdio: 'ignore',
                });
            }
        } catch {
            // Fall through to child.kill below.
        }
    }
    try {
        child.kill('SIGKILL');
    } catch {
        // The process may already be gone.
    }
}

/** Same result shape as `runForeground`, but timeout/abort kills the whole tree. */
function runForegroundTree(options) {
    const {
        execPath,
        args,
        timeoutMs = 0,
        signal,
        env = process.env,
        cwd,
    } = options;
    const startedAt = Date.now();
    const base = (fields) => ({
        ok: false,
        exitCode: null,
        signal: null,
        timedOut: false,
        aborted: false,
        stdout: '',
        stderr: '',
        durationMs: Date.now() - startedAt,
        error: null,
        ...fields,
    });
    if (signal?.aborted) {
        return Promise.resolve(base({ aborted: true, error: 'aborted before start' }));
    }
    return new Promise((resolvePromise) => {
        const execOptions = {
            encoding: 'utf8',
            windowsHide: true,
            maxBuffer: 16 * 1024 * 1024,
            env,
        };
        if (cwd) execOptions.cwd = cwd;
        let timedOut = false;
        let aborted = false;
        let settled = false;
        let timer = null;
        let child = null;
        const onAbort = () => {
            aborted = true;
            terminateProcessTree(child, env);
        };
        const settle = (fields) => {
            if (settled) return;
            settled = true;
            clearTimeout(timer);
            if (signal) signal.removeEventListener('abort', onAbort);
            resolvePromise({
                ...base(fields),
                timedOut,
                aborted,
                durationMs: Date.now() - startedAt,
            });
        };
        try {
            child = execFile(execPath, args, execOptions, (error, stdout, stderr) => {
                const exitCode = typeof error?.code === 'number' ? error.code : (!error ? 0 : null);
                const reason = timedOut
                    ? `timed out after ${timeoutMs} ms`
                    : aborted
                        ? 'aborted by the caller'
                        : error
                            ? String(error.message ?? error)
                            : null;
                settle({
                    ok: exitCode === 0 && !error && !timedOut && !aborted,
                    exitCode,
                    signal: typeof error?.signal === 'string' ? error.signal : null,
                    stdout: String(stdout ?? ''),
                    stderr: String(stderr ?? ''),
                    error: reason,
                });
            });
        } catch (error) {
            settle({ error: messageOf(error) });
            return;
        }
        if (signal) signal.addEventListener('abort', onAbort, { once: true });
        if (timeoutMs > 0) {
            timer = setTimeout(() => {
                timedOut = true;
                terminateProcessTree(child, env);
            }, timeoutMs);
        }
    });
}

/**
 * @param {{
 *   defineTool: Function,
 *   config: Readonly<Record<string, unknown>>,
 *   paths: { dshHome: string, stateDir: string, engineScript: string, installScript: string },
 *   env?: Record<string, string | undefined>,
 *   platform?: string,
 * }} options
 * @returns {object[]} zero or one tool definition
 */
export function createInstallToolDefinitions(options) {
    const {
        defineTool,
        config,
        paths,
        env = process.env,
        platform = process.platform,
    } = options;
    if (typeof defineTool !== 'function') {
        throw new TypeError('createInstallToolDefinitions: defineTool must be a function');
    }
    if (!paths || typeof paths.installScript !== 'string' || paths.installScript === '') {
        throw new TypeError('createInstallToolDefinitions: paths.installScript is required');
    }
    if (config.tools?.install === false) return [];

    const scriptTimeoutMs = Number.isInteger(config.installTimeoutMs) ? Number(config.installTimeoutMs) : 900000;
    const stepTimeoutMs = Number.isInteger(config.toolTimeoutMs) ? Number(config.toolTimeoutMs) : 30000;
    // A full shared-scope rebuild re-extracts hundreds of MB and has been measured
    // above two minutes; the short read-only probe budget must never apply to it.
    const repairTimeoutMs = typeof config.repairTimeoutMs === 'number'
        && Number.isInteger(config.repairTimeoutMs) && config.repairTimeoutMs > 0
        ? config.repairTimeoutMs
        : Math.max(scriptTimeoutMs, 600000);

    /** Resolve the profile/home/state/pwsh the scripts should use. */
    function contextFor(args) {
        // Never let an unset profile stringify into the literal "undefined": the
        // engine would then look for `<DSH_HOME>/profiles/undefined` and the call
        // would fail on a path that does not exist. Fall back to the documented
        // default, then reject anything that is not a usable profile name.
        const rawProfile = typeof args.profile === 'string' && args.profile !== ''
            ? args.profile
            : (typeof config.profile === 'string' && config.profile !== '' ? config.profile : DEFAULT_PROFILE);
        const profile = String(rawProfile).trim();
        if (!PROFILE_RE.test(profile)) {
            throw new Error(`install_plugin: invalid profile ${JSON.stringify(profile)} (expected a profile directory name)`);
        }
        const dshHome = resolveDshHome({
            dshHome: typeof args.dshHome === 'string' && args.dshHome !== '' ? args.dshHome : config.dshHome,
        }, env);
        const stateDir = resolveStateDir({
            stateDir: typeof args.stateDir === 'string' && args.stateDir !== '' ? args.stateDir : config.stateDir,
        }, env);
        const pwsh = resolvePwsh({
            pwshPath: typeof args.pwshPath === 'string' && args.pwshPath !== '' ? args.pwshPath : config.pwshPath,
        }, { env, platform });
        return { profile, dshHome, stateDir, pwsh };
    }

    /** `[pwsh, -NoProfile, -NonInteractive, -File, <script>, ...extra]`. */
    function psArgs(ctx, scriptPath, extra) {
        return ['-NoProfile', '-NonInteractive', '-File', scriptPath, ...extra];
    }

    /** Resolved profile/home/state switches shared by both scripts. */
    function profileSwitches(ctx) {
        return ['-Profile', ctx.profile, '-DshHome', ctx.dshHome, '-StateDir', ctx.stateDir];
    }

    /** One engine action in the foreground, normalized like `lib/tools.js` does it. */
    async function engineAction(action, ctx, exec) {
        const run = await runForegroundTree({
            execPath: ctx.pwsh.path,
            args: psArgs(ctx, paths.engineScript, [action, ...profileSwitches(ctx), '-Json']),
            timeoutMs: stepTimeoutMs,
            signal: exec?.signal,
            env,
        });
        const envelope = extractJsonObject(run.stdout);
        return {
            ok: run.ok,
            exitCode: run.exitCode,
            envelope,
            state: envelope && typeof envelope.result === 'string' ? envelope.result : null,
            error: run.ok ? null : (run.timedOut ? `timed out after ${stepTimeoutMs} ms` : (tail(run.stderr) || run.error)),
        };
    }

    /**
     * One install-script run, with its JSON report read back.
     *
     * @param {'census'|'plan'|'install'|'repair_scope'|'check_shadowed'} mode
     * @param {ReturnType<typeof contextFor>} ctx
     * @param {{ spec?: string, bundle?: boolean, healthSec?: number, reason?: string, sessionId?: string }} options
     * @param {unknown} exec
     * @param {number} timeoutMs
     */
    async function scriptRun(mode, ctx, options, exec, timeoutMs) {
        ensureDirectory(runsDir(ctx.stateDir));
        const runId = newRunId();
        const files = runFilePaths(ctx.stateDir, runId);
        ensureDirectory(files.dir);
        const reportFile = join(files.dir, `${mode}.report.json`);
        const extra = [];
        if (mode === 'census') extra.push('-CensusOnly');
        else if (mode === 'plan') {
            extra.push('-Spec', options.spec, '-WhatIfPlan');
            if (options.bundle === true) extra.push('-Bundle');
        } else if (mode === 'repair_scope') extra.push('-RepairScope', '-Confirm');
        else if (mode === 'check_shadowed') extra.push('-CheckShadowed', '-Confirm');
        else {
            // -OnDemand: the host is already stopped by this tool and is started again here.
            extra.push('-Spec', options.spec, '-OnDemand', '-Confirm');
            if (options.bundle === true) extra.push('-Bundle');
            if (Number.isInteger(options.healthSec)) extra.push('-HealthSec', String(options.healthSec));
            if (typeof options.reason === 'string' && options.reason !== '') extra.push('-Reason', options.reason);
            if (typeof options.sessionId === 'string' && options.sessionId !== '') extra.push('-SessionId', options.sessionId);
        }
        const args = psArgs(ctx, paths.installScript, [
            ...extra,
            ...profileSwitches(ctx),
            '-Report', reportFile,
        ]);
        const run = await runForegroundTree({
            execPath: ctx.pwsh.path,
            args,
            timeoutMs,
            signal: exec?.signal,
            env,
            cwd: files.dir,
        });
        let report = null;
        try {
            report = parseJsonText(readFileSync(reportFile, 'utf8'));
        } catch {
            report = null;
        }
        return { run, report, reportFile, runId, resultFile: files.resultFile, args };
    }

    /** Every failure answer in one shape (the declared output schema). */
    function failure(action, error, extra) {
        return {
            ok: false,
            action,
            state: 'failed',
            runId: null,
            reportFile: null,
            exitCode: null,
            summary: null,
            error,
            detail: null,
            ...extra,
        };
    }

    const definition = defineTool({
        name: 'install_plugin',
        description: 'Install a DSH plugin through the safe channel instead of `plugin_manager`. '
            + '`plugin_manager` runs pnpm against a live profile: it prunes `<DSH_HOME>\\profiles\\node_modules` (the shared '
            + '@deepseek-ai projection the desktop host resolves from), relinks the tree under the running process, and can '
            + 'leave base packages shadowed so the app no longer boots. This tool does it in the order that survives: '
            + 'inspect both locks and installed versions → stop the host → snapshot and repair proven drift → pnpm add '
            + '→ verify target and other direct dependencies → restart. Use action=plan to review lock issues first. '
            + 'Installation is detached. Read reportFile after the restart to confirm installation and any rollback. '
            + 'Prefer this over plugin_manager whenever asked to install, upgrade, or repair a plugin.',
        parameters: {
            action: {
                type: 'string',
                required: true,
                enum: [...INSTALL_ACTIONS],
                description: 'status = read-only machine facts and active sessions; plan = the exact steps for a spec, touching nothing; '
                    + 'install = stop → install → start; repair_scope = re-extract the shared @deepseek-ai projection from the '
                    + 'installation; check_shadowed = move profile-local packages that shadow the app into .stale-packages.',
            },
            spec: {
                type: 'string',
                description: 'For action=install/plan: npm name, name@version, github:, a tarball URL, an absolute local directory, or a link:/file: path.',
            },
            bundle: { type: 'boolean', description: 'Also add the package to dsh.profile.bundles (default false: install only).' },
            healthSec: { type: 'integer', description: 'Seconds the script waits for the host to answer HTTP 401/200 after the install (default 30).' },
            reason: { type: 'string', description: 'Human-readable note recorded in the run log and the continuation notice.' },
            profile: { type: 'string', description: 'Profile to install into (default: the configured profile).' },
            dshHome: { type: 'string', description: 'DSH home (default: configured, then $DSH_HOME, then %USERPROFILE%\\.dsh).' },
            stateDir: { type: 'string', description: 'State directory (default: configured, then %LOCALAPPDATA%\\dsh-restart).' },
            pwshPath: { type: 'string', description: 'PowerShell executable (default: pwsh, then powershell.exe).' },
        },
        output: {
            schema: {
                type: 'object',
                additionalProperties: false,
                properties: {
                    ok: { type: 'boolean', required: true },
                    action: { type: 'string', required: true },
                    state: { type: 'string', enum: ['ok', 'failed'], required: true },
                    runId: NULLABLE_STRING,
                    reportFile: NULLABLE_STRING,
                    exitCode: NULLABLE_INTEGER,
                    summary: NULLABLE_STRING,
                    error: NULLABLE_STRING,
                    detail: { type: 'json', description: 'Phase-by-phase outcome; for install: stop / install / start.' },
                },
            },
            render: (_args, value) => {
                const lines = [{
                    type: 'text',
                    text: `${value.action}: ${value.ok ? 'ok' : 'FAILED'}${value.summary ? ` (${value.summary})` : ''}${value.error ? ` — ${value.error}` : ''}`,
                }];
                const steps = value.detail && Array.isArray(value.detail.steps) ? value.detail.steps : [];
                for (const step of steps) {
                    lines.push({
                        type: 'text',
                        text: `  ${step.step}: ${step.ok ? 'ok' : 'FAILED'}${step.detail ? ` — ${step.detail}` : ''}`,
                    });
                }
                if (value.state === 'ok' && value.action === 'install') {
                    lines.push({ type: 'text', text: 'Installation was handed off. Check reportFile after restart for installed, lock, rollbackOk and healthy.' });
                }
                const lock = value.detail?.plan?.lock ?? value.detail?.lock;
                if (lock) {
                    const issues = (lock.issues ?? []).map(i => [i.code, i.package].filter(Boolean).join(' '));
                    lines.push({ type: 'text', text: [
                        'pnpm checked ' + lock.checked, ...issues, ...(lock.repairs ?? []),
                    ].join(' · ') });
                }
                return lines;
            },
        },
        timeoutMs: Math.max(scriptTimeoutMs, repairTimeoutMs) + stepTimeoutMs * 2,
        async execute(args, exec) {
            const action = typeof args.action === 'string' ? args.action : '';
            if (!INSTALL_ACTIONS.includes(action)) return failure(action, `unknown action "${action}"`);
            if (!isFile(paths.installScript)) return failure(action, `install script is missing: ${paths.installScript}`);

            let ctx;
            try {
                ctx = contextFor(args);
            } catch (error) {
                return failure(action, messageOf(error));
            }

            // ---- read-only
            if (action === 'status' || action === 'repair_scope' || action === 'check_shadowed') {
                try {
                    const mode = action === 'status' ? 'census' : action;
                    const timeoutMs = action === 'repair_scope' || action === 'check_shadowed'
                        ? repairTimeoutMs
                        : Math.min(scriptTimeoutMs, 120000);
                    const result = await scriptRun(mode, ctx, {}, exec, timeoutMs);
                    const reportOk = result.report !== null && typeof result.report === 'object';
                    const ok = result.run.ok && reportOk;
                    let error = null;
                    if (!ok) {
                        if (result.run.timedOut) {
                            error = `${action} timed out after ${timeoutMs} ms; the script process tree was terminated`;
                        } else if (result.run.ok) {
                            error = `the script exited 0 but did not write its report: ${result.reportFile}`;
                        } else {
                            error = tail(result.run.stderr)
                                || (result.report && typeof result.report.error === 'string' ? result.report.error : '')
                                || result.run.error
                                || `the script exited with code ${result.run.exitCode}`;
                        }
                    }
                    return {
                        ok,
                        action,
                        state: ok ? 'ok' : 'failed',
                        runId: result.runId,
                        reportFile: result.reportFile,
                        exitCode: result.run.exitCode,
                        summary: ok ? action : null,
                        error,
                        detail: {
                            report: result.report,
                            argv: result.args,
                            stdout: tail(result.run.stdout, 3000),
                            durationMs: result.run.durationMs,
                        },
                    };
                } catch (error) {
                    return failure(action, messageOf(error));
                }
            }

            // ---- spec validation (plan and install)
            const spec = typeof args.spec === 'string' ? args.spec.trim() : '';
            if (spec === '') return failure(action, 'spec is required for action=plan/install');
            // A leading dash would be parsed as a PowerShell switch rather than a spec.
            if (spec.startsWith('-')) return failure(action, 'spec must not start with "-"');

            if (action === 'plan') {
                try {
                    const result = await scriptRun('plan', ctx, { spec, bundle: args.bundle }, exec, stepTimeoutMs);
                    const reportOk = result.report?.ok === true && result.report?.lock?.ok === true;
                    const ok = result.run.ok && reportOk;
                    let error = null;
                    if (!ok) {
                        if (result.report?.lock?.ok === false) {
                            error = 'pnpm preflight failed: ' + result.report.lock.issues.map(i => i.code).join(', ');
                        } else if (result.run.timedOut) {
                            error = `plan timed out after ${stepTimeoutMs} ms; the script process tree was terminated`;
                        } else if (result.run.ok) {
                            error = `the script exited 0 but did not write its report: ${result.reportFile}`;
                        } else {
                            error = tail(result.run.stderr) || result.run.error
                                || `the script exited with code ${result.run.exitCode}`;
                        }
                    }
                    return {
                        ok,
                        action,
                        state: ok ? 'ok' : 'failed',
                        runId: result.runId,
                        reportFile: result.reportFile,
                        exitCode: result.run.exitCode,
                        summary: ok ? 'plan' : null,
                        error,
                        detail: { spec, plan: result.report, argv: result.args, stdout: tail(result.run.stdout, 3000) },
                    };
                } catch (error) {
                    return failure(action, messageOf(error));
                }
            }

            // ---- install: hand stop → pnpm → start to a DETACHED run of the script.
            //
            // Running the sequence in this process cannot work: the host *is* this
            // process, so `-Stop` kills the tool before the script or `-Start` ever
            // run (a real attempt left no run directory, no report and no engine
            // stop in the log). The script's -Detach path re-launches itself through
            // WMI (parent: WmiPrvSE), so it survives the stop, installs, restarts the
            // host and writes the report. This tool only starts it and returns.
            const steps = [];
            const push = (step, ok, detail, exitCode = null) => {
                steps.push({ step, ok, detail: detail ?? null, exitCode });
            };

            let launch;
            try {
                ensureDirectory(runsDir(ctx.stateDir));
                const runId = newRunId();
                const files = runFilePaths(ctx.stateDir, runId);
                ensureDirectory(files.dir);
                const reportFile = join(files.dir, 'install.report.json');
                const outLog = join(files.dir, 'install.out.log');
                const extra = ['-Spec', spec, '-Confirm', '-Detach', '-Report', reportFile];
                if (args.bundle === true) extra.push('-Bundle');
                if (Number.isInteger(args.healthSec)) extra.push('-HealthSec', String(args.healthSec));
                if (typeof args.reason === 'string' && args.reason !== '') extra.push('-Reason', args.reason);
                const sessionId = typeof args.sessionId === 'string' && args.sessionId !== ''
                    ? args.sessionId
                    : sessionIdFromExec(exec);
                if (sessionId !== '') extra.push('-SessionId', sessionId);
                const argv = psArgs(ctx, paths.installScript, [...extra, ...profileSwitches(ctx)]);
                const run = await runForegroundTree({
                    execPath: ctx.pwsh.path,
                    args: argv,
                    timeoutMs: stepTimeoutMs,
                    signal: exec?.signal,
                    env,
                    cwd: files.dir,
                });
                launch = { run, runId, reportFile, outLog, argv };
            } catch (error) {
                return failure(action, `could not start the detached install: ${messageOf(error)}`, { detail: { spec, steps } });
            }

            const launched = launch.run.ok && /已脱离启动|detached install started/i.test(launch.run.stdout);
            push('detach', launched,
                launched
                    ? `script started detached; report → ${launch.reportFile}`
                    : (tail(launch.run.stderr) || tail(launch.run.stdout) || 'the script did not report a detached launch'),
                launch.run.exitCode);
            if (!launched) {
                let lock = null;
                try { lock = parseJsonText(readFileSync(launch.reportFile, 'utf8')).lock?.inspect; } catch {}
                return failure(action, lock?.ok === false ? 'pnpm preflight blocked installation' :
                    'detached launch unconfirmed; check the report and host before retrying', {
                    runId: launch.runId,
                    reportFile: launch.reportFile,
                    exitCode: launch.run.exitCode,
                    summary: 'detach-failed',
                    detail: { spec, steps, lock, argv: launch.argv, stdout: tail(launch.run.stdout, 3000) },
                });
            }

            return {
                ok: true,
                action,
                state: 'ok',
                runId: launch.runId,
                reportFile: launch.reportFile,
                exitCode: launch.run.exitCode,
                summary: 'detached-install-started',
                error: null,
                detail: {
                    spec,
                    steps,
                    argv: launch.argv,
                    outLog: launch.outLog,
                    note: 'The host stops once, installs and restarts. This session is interrupted; '
                        + 'read reportFile after the restart (the pinned notice wakes the session).',
                    stdout: tail(launch.run.stdout, 3000),
                },
            };
        },
    });

    return [definition];
}
