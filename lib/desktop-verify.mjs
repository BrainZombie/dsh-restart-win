#!/usr/bin/env node
/**
 * Isolated DSH Desktop host verification helper for host protocol >= 5.
 *
 * The parent (dsh-restart.ps1) prepares the isolated DSH_HOME / profile and
 * launches this helper with Node. This helper:
 *   1. spawns the Electron executable with ELECTRON_RUN_AS_NODE=1 and the host
 *      entry argv (`--expose-internals <entry> <runtimeDir> <profileDir>
 *      <primaryRuntime> <pnpm> <nodeBin>`), with an extra IPC channel;
 *   2. waits for `{type:'starting'}`, generates a fresh 32-byte base64url
 *      secret, sends `{type:'desktop-auth', secret}` exactly once;
 *   3. waits for `{type:'ready', url}`, handles `{type:'fatal'}` / exit /
 *      timeout, and probes the reported URL expecting HTTP 401 or 200;
 *   4. writes `{ok,url,port,http,reason,detail}` to the caller-provided result
 *      path, shuts the host down gracefully, and falls back to
 *      `taskkill /PID <pid> /T /F` so no verified instance is left behind.
 *
 * The secret only travels over the IPC channel: it is never placed in argv,
 * environment variables, logs, or the result JSON.
 */
import { spawn, spawnSync } from 'node:child_process';
import { randomBytes } from 'node:crypto';
import { closeSync, existsSync, mkdirSync, openSync, renameSync, rmSync, writeFileSync, writeSync } from 'node:fs';
import { request as httpRequest } from 'node:http';
import { request as httpsRequest } from 'node:https';
import { dirname, join } from 'node:path';

function parseArgs(argv) {
    const opts = {
        exe: '',
        entry: '',
        runtimeDir: '',
        profileDir: '',
        primaryRuntime: '',
        pnpm: '',
        nodeBin: '',
        timeoutSec: 150,
        result: '',
        out: '',
        err: '',
    };
    const aliases = {
        '--exe': 'exe',
        '--electron-exe': 'exe',
        '--entry': 'entry',
        '--runtime-dir': 'runtimeDir',
        '--profile-dir': 'profileDir',
        '--primary-runtime': 'primaryRuntime',
        '--pnpm': 'pnpm',
        '--node-bin': 'nodeBin',
        '--timeout-sec': 'timeoutSec',
        '--timeout': 'timeoutSec',
        '--result': 'result',
        '--result-file': 'result',
        '--out': 'out',
        '--out-file': 'out',
        '--err': 'err',
        '--err-file': 'err',
    };
    for (let index = 0; index < argv.length; index += 1) {
        let flag = argv[index];
        let value;
        if (flag.startsWith('--') && flag.includes('=')) {
            const at = flag.indexOf('=');
            value = flag.slice(at + 1);
            flag = flag.slice(0, at);
        } else {
            value = argv[index + 1];
            index += 1;
        }
        const key = aliases[flag];
        if (!key) throw new Error(`unknown option: ${flag}`);
        if (typeof value !== 'string') throw new Error(`missing value for ${flag}`);
        if (key === 'timeoutSec') {
            const parsed = Number(value);
            if (!Number.isFinite(parsed) || parsed <= 0) throw new Error('timeout-sec must be a positive number');
            opts.timeoutSec = Math.min(3600, Math.max(1, Math.floor(parsed)));
        } else {
            opts[key] = value;
        }
    }
    for (const required of ['exe', 'entry', 'runtimeDir', 'profileDir', 'result']) {
        if (typeof opts[required] !== 'string' || opts[required].trim() === '') {
            throw new Error(`missing required option: --${required.replace(/[A-Z]/g, (c) => '-' + c.toLowerCase())}`);
        }
    }
    return opts;
}

function redact(value, secret) {
    let text = String(value ?? '');
    if (secret) text = text.split(secret).join('[redacted]');
    return text;
}

function writeResult(resultPath, result, secret, logError) {
    const payload = JSON.stringify({
        ok: Boolean(result.ok),
        url: redact(result.url ?? '', secret),
        port: Number.isInteger(result.port) ? result.port : 0,
        http: Number.isInteger(result.http) ? result.http : 0,
        reason: redact(result.reason ?? '', secret),
        detail: redact(result.detail ?? '', secret).slice(0, 8000),
    });
    const dir = dirname(resultPath);
    if (dir) mkdirSync(dir, { recursive: true });
    const temp = `${resultPath}.tmp-${process.pid}-${randomBytes(4).toString('hex')}`;
    try {
        writeFileSync(temp, payload, 'utf8');
        renameSync(temp, resultPath);
    } catch (error) {
        try { rmSync(temp, { force: true }); } catch { }
        try { logError(`result write failed: ${error instanceof Error ? error.message : String(error)}`); } catch { }
        throw error;
    }
}

function sleep(ms) {
    return new Promise((resolve) => setTimeout(resolve, ms));
}

function probeHttp(url, timeoutMs) {
    return new Promise((resolve) => {
        let parsed;
        try {
            parsed = new URL(url);
        } catch (error) {
            resolve({ status: 0, error: `invalid url: ${error instanceof Error ? error.message : String(error)}` });
            return;
        }
        if (parsed.protocol !== 'http:' && parsed.protocol !== 'https:') {
            resolve({ status: 0, error: 'unsupported protocol' });
            return;
        }
        const requester = parsed.protocol === 'https:' ? httpsRequest : httpRequest;
        let done = false;
        const finish = (value) => {
            if (done) return;
            done = true;
            resolve(value);
        };
        let req;
        try {
            req = requester(parsed, {
                method: 'GET',
                headers: { Connection: 'close' },
                timeout: Math.max(200, timeoutMs),
            }, (res) => {
                res.resume();
                res.on('end', () => finish({ status: res.statusCode || 0, error: '' }));
                res.on('error', (error) => finish({ status: res.statusCode || 0, error: error.message }));
            });
        } catch (error) {
            finish({ status: 0, error: error instanceof Error ? error.message : String(error) });
            return;
        }
        req.on('timeout', () => {
            try { req.destroy(); } catch { }
            finish({ status: 0, error: 'probe timeout' });
        });
        req.on('error', (error) => finish({ status: 0, error: error.message }));
        req.end();
    });
}

function waitForExit(child, state, timeoutMs) {
    if (!child) return Promise.resolve(true);
    if (state.exitInfo !== null || child.exitCode !== null || child.signalCode !== null) return Promise.resolve(true);
    return new Promise((resolve) => {
        let settled = false;
        const finish = (value) => {
            if (settled) return;
            settled = true;
            clearTimeout(timer);
            child.removeListener('exit', onExit);
            resolve(value);
        };
        const onExit = () => finish(true);
        const timer = setTimeout(() => finish(false), Math.max(1, timeoutMs));
        child.once('exit', onExit);
    });
}

function killProcessTree(child) {
    const pid = child?.pid;
    if (!pid) return;
    if (process.platform === 'win32') {
        const systemRoot = process.env.SystemRoot || 'C:\\Windows';
        const full = join(systemRoot, 'System32', 'taskkill.exe');
        const command = existsSync(full) ? full : 'taskkill';
        try {
            spawnSync(command, ['/PID', String(pid), '/T', '/F'], {
                stdio: 'ignore',
                windowsHide: true,
                timeout: 10000,
            });
        } catch { }
        if (child.exitCode === null && child.signalCode === null) {
            try { child.kill(); } catch { }
        }
    } else {
        try { process.kill(pid, 'SIGKILL'); } catch { }
        try { child.kill('SIGKILL'); } catch { }
    }
}

async function main() {
    let opts;
    try {
        opts = parseArgs(process.argv.slice(2));
    } catch (error) {
        process.stderr.write(`[desktop-verify] ${error instanceof Error ? error.message : String(error)}\n`);
        return 2;
    }

    let outFd = null;
    let errFd = null;
    try {
        if (opts.out) {
            mkdirSync(dirname(opts.out), { recursive: true });
            outFd = openSync(opts.out, 'w');
        }
    } catch { outFd = null; }
    try {
        if (opts.err) {
            mkdirSync(dirname(opts.err), { recursive: true });
            errFd = openSync(opts.err, 'w');
        }
    } catch { errFd = null; }

    let secret = '';
    function logError(message) {
        const line = `[desktop-verify] ${redact(message, secret)}\n`;
        if (errFd !== null) { try { writeSync(errFd, line); } catch { } }
        try { process.stderr.write(line); } catch { }
    }
    function forward(chunk, fd, stream) {
        const buffer = Buffer.isBuffer(chunk) ? chunk : Buffer.from(String(chunk));
        if (fd !== null) {
            try { writeSync(fd, buffer); } catch { }
        } else {
            try { stream.write(buffer); } catch { }
        }
    }

    const state = {
        child: null,
        exitInfo: null,
    };
    let outcome = { ok: false, url: '', port: 0, http: 0, reason: 'internal-error', detail: '' };

    try {
        const childArgs = [
            '--expose-internals',
            opts.entry,
            opts.runtimeDir,
            opts.profileDir,
            opts.primaryRuntime,
            opts.pnpm,
            opts.nodeBin,
        ];
        const childEnv = { ...process.env, ELECTRON_RUN_AS_NODE: '1' };

        outcome = await new Promise((resolve) => {
            let finished = false;
            let startingSeen = false;
            let authSent = false;
            let readyUrl = '';
            let lastHttp = 0;
            let lastStage = 'spawn';
            let timeoutTimer = null;

            const finish = (result) => {
                if (finished) return;
                finished = true;
                if (timeoutTimer) {
                    clearTimeout(timeoutTimer);
                    timeoutTimer = null;
                }
                resolve({
                    ok: Boolean(result.ok),
                    url: result.url || '',
                    port: Number.isInteger(result.port) ? result.port : 0,
                    http: Number.isInteger(result.http) ? result.http : 0,
                    reason: String(result.reason || ''),
                    detail: redact(result.detail || '', secret),
                });
            };

            let child;
            try {
                child = spawn(opts.exe, childArgs, {
                    cwd: opts.profileDir,
                    env: childEnv,
                    stdio: ['ignore', 'pipe', 'pipe', 'ipc'],
                    windowsHide: true,
                });
            } catch (error) {
                finish({
                    ok: false,
                    reason: 'spawn-failed',
                    detail: error instanceof Error ? error.message : String(error),
                });
                return;
            }
            state.child = child;

            if (child.stdout) child.stdout.on('data', (chunk) => forward(chunk, outFd, process.stdout));
            if (child.stderr) child.stderr.on('data', (chunk) => forward(chunk, errFd, process.stderr));

            const deadlineMs = Date.now() + opts.timeoutSec * 1000;
            timeoutTimer = setTimeout(() => {
                finish({
                    ok: false,
                    reason: 'timeout',
                    detail: `timed out after ${opts.timeoutSec}s (${lastStage})`,
                });
            }, opts.timeoutSec * 1000);

            child.once('error', (error) => {
                if (!child.pid) state.exitInfo = { code: null, signal: null, error: true };
                finish({
                    ok: false,
                    reason: 'spawn-failed',
                    detail: error instanceof Error ? error.message : String(error),
                });
            });
            child.once('exit', (code, signal) => {
                state.exitInfo = { code, signal };
                if (!finished && !readyUrl) {
                    finish({
                        ok: false,
                        reason: 'exited',
                        detail: `exit=${code === null ? 'null' : String(code)} signal=${signal === null ? 'null' : String(signal)} (${lastStage})`,
                    });
                }
            });
            child.once('disconnect', () => {
                if (!finished && !readyUrl) {
                    finish({
                        ok: false,
                        reason: 'ipc-disconnected',
                        detail: `IPC channel disconnected before ready (${lastStage})`,
                    });
                }
            });

            const handleReady = async (url) => {
                let parsed;
                try {
                    parsed = new URL(url);
                } catch (error) {
                    finish({
                        ok: false,
                        reason: 'invalid-url',
                        detail: error instanceof Error ? error.message : String(error),
                    });
                    return;
                }
                const port = parsed.port
                    ? Number(parsed.port)
                    : (parsed.protocol === 'https:' ? 443 : 80);
                const probeDeadline = Math.min(Date.now() + 5000, deadlineMs);
                let lastError = '';
                while (!finished) {
                    const remaining = probeDeadline - Date.now();
                    if (remaining <= 0 && lastHttp > 0) break;
                    if (remaining <= 0 && lastHttp === 0) {
                        // Allow one attempt even when the overall budget was nearly spent.
                    }
                    const probe = await probeHttp(url, Math.max(200, Math.min(4000, remaining > 0 ? remaining : 1000)));
                    lastHttp = probe.status || 0;
                    lastError = probe.error || '';
                    if (probe.status === 401 || probe.status === 200) {
                        finish({
                            ok: true,
                            url,
                            port,
                            http: probe.status,
                            reason: 'ready',
                            detail: '',
                        });
                        return;
                    }
                    if (Date.now() >= probeDeadline) break;
                    await sleep(250);
                }
                if (!finished) {
                    finish({
                        ok: false,
                        url,
                        port,
                        http: lastHttp,
                        reason: lastHttp > 0 ? 'http-status' : 'http-probe-failed',
                        detail: lastError || `unexpected HTTP status ${lastHttp}`,
                    });
                }
            };

            child.on('message', (message) => {
                if (finished) return;
                if (!message || typeof message !== 'object' || typeof message.type !== 'string') return;
                if (message.type === 'starting') {
                    if (startingSeen || authSent) return;
                    startingSeen = true;
                    secret = randomBytes(32).toString('base64url');
                    lastStage = 'sending-desktop-auth';
                    authSent = true;
                    try {
                        child.send({ type: 'desktop-auth', secret }, (error) => {
                            if (error) {
                                finish({
                                    ok: false,
                                    reason: 'ipc-send-failed',
                                    detail: error.message,
                                });
                            }
                        });
                    } catch (error) {
                        finish({
                            ok: false,
                            reason: 'ipc-send-failed',
                            detail: error instanceof Error ? error.message : String(error),
                        });
                        return;
                    }
                    lastStage = 'waiting-ready';
                    return;
                }
                if (message.type === 'fatal') {
                    const messageText = typeof message.message === 'string' ? message.message : '';
                    const diagnostic = typeof message.diagnostic === 'string' ? message.diagnostic : '';
                    const detail = [messageText, diagnostic].filter(Boolean).join(' | ');
                    finish({
                        ok: false,
                        reason: 'fatal',
                        detail: detail || 'host reported fatal startup failure',
                    });
                    return;
                }
                if (message.type === 'ready') {
                    if (typeof message.url !== 'string' || !message.url) {
                        finish({ ok: false, reason: 'invalid-ready', detail: 'ready message did not contain a URL' });
                        return;
                    }
                    if (!startingSeen || !authSent) {
                        finish({ ok: false, reason: 'protocol-error', detail: 'ready arrived before desktop-auth was sent' });
                        return;
                    }
                    if (readyUrl) return;
                    readyUrl = message.url;
                    lastStage = 'probing-http';
                    void handleReady(message.url);
                }
            });
        });
    } catch (error) {
        outcome = {
            ok: false,
            url: '',
            port: 0,
            http: 0,
            reason: 'internal-error',
            detail: error instanceof Error ? error.message : String(error),
        };
    }

    // Shutdown: ask gracefully over IPC, then guarantee the process tree is gone.
    const child = state.child;
    if (child) {
        const exitedEarly = () => state.exitInfo !== null || child.exitCode !== null || child.signalCode !== null;
        if (!exitedEarly()) {
            try {
                if (child.connected) child.send({ type: 'shutdown' }, () => { });
            } catch { }
            const graceMs = outcome.ok ? 4000 : 1500;
            const exited = await waitForExit(child, state, graceMs);
            if (!exited) {
                try { if (child.connected) child.disconnect(); } catch { }
                killProcessTree(child);
                const killed = await waitForExit(child, state, 5000);
                if (!killed) {
                    killProcessTree(child);
                    await waitForExit(child, state, 2000);
                }
            }
        }
        try { if (child.connected) child.disconnect(); } catch { }
    }

    try {
        writeResult(opts.result, outcome, secret, logError);
    } catch {
        return closeLogs(1);
    }
    function closeLogs(code) {
        if (outFd !== null) { try { closeSync(outFd); } catch { } }
        if (errFd !== null) { try { closeSync(errFd); } catch { } }
        return code;
    }
    return closeLogs(outcome.ok ? 0 : 1);
}

main().then((code) => {
    process.exit(typeof code === 'number' ? code : 1);
}).catch((error) => {
    try { process.stderr.write(`[desktop-verify] fatal: ${error instanceof Error ? error.message : String(error)}\n`); } catch { }
    process.exit(1);
});
