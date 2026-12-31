// Exact forward self-updates only. The primary lock and installed bytes must
// be independently attributable to public, immutable npm archives.
import { createHash } from 'node:crypto';
import { spawnSync } from 'node:child_process';
import { createRequire } from 'node:module';
import { dirname, join, resolve, sep } from 'node:path';
import { mkdirSync, readFileSync, readdirSync, writeFileSync, realpathSync } from 'node:fs';
import { gunzipSync } from 'node:zlib';
import { isDeepStrictEqual as same } from 'node:util';
import semver from 'semver';
import { parse } from 'yaml';

const stable = /^\d+\.\d+\.\d+$/;
export function checkPromotion(name, from, to, lock, modules) {
    const key = name + '@' + from;
    return stable.test(from) && stable.test(to) && semver.gt(to, from) &&
        [lock.packages, lock.snapshots, modules.hoistedLocations].every(t =>
            same(Object.keys(t).filter(k => k.startsWith(name + '@')), [key])) &&
        modules.hoistedLocations[key]?.length === 1 &&
        Object.keys(lock.packages[key].resolution).join() === 'integrity' &&
        !Object.values(lock.snapshots).some(s => s.dependencies?.[name] || s.optionalDependencies?.[name]);
}

function guard(ok, code) {
    if (!ok) throw Object.assign(new Error(code), { issue: { code } });
}

async function download(path, limit) {
    const response = await fetch('https://registry.npmjs.org/' + path, {
        redirect: 'error', signal: AbortSignal.timeout(20000),
    });
    guard(response.ok, 'registry-unavailable');
    const chunks = [];
    let size = 0;
    for await (const chunk of response.body) {
        guard((size += chunk.length) <= limit, 'oversize-archive');
        chunks.push(chunk);
    }
    return Buffer.concat(chunks);
}

// Use the npm installation accompanying the trusted Node executable. A stripped
// runtime without npm can still check ledgers but cannot authenticate a promotion.
function archive(bytes, integrity, name, version) {
    guard('sha512-' + createHash('sha512').update(bytes).digest('base64') === integrity, 'registry-integrity');
    const npm = createRequire(join(dirname(process.execPath), 'node_modules/npm/package.json'));
    const files = new Map();
    const parser = npm('tar').list({ sync: true, strict: true, onReadEntry(entry) {
        if (entry.type === 'Directory') return;
        const key = entry.path.slice('package/'.length);
        guard(entry.type === 'File' && entry.path.startsWith('package/') && !/[\\:]/.test(key) &&
            key.split('/').every(p => p && p !== '.' && p !== '..') && !files.has(key), 'unsafe-archive');
        const chunks = [];
        entry.on('data', chunk => chunks.push(chunk));
        entry.on('end', () => files.set(key, Buffer.concat(chunks)));
    } });
    parser.end(gunzipSync(bytes, { maxOutputLength: 64 * 1024 * 1024 }));
    const pkg = JSON.parse(files.get('package.json'));
    guard(pkg.name === name && pkg.version === version, 'wrong-release');
    return { files, pkg };
}

function verifyTree(dir, before, after) {
    const seen = new Set();
    function visit(prefix) {
        for (const entry of readdirSync(join(dir, prefix), { withFileTypes: true })) {
            const key = prefix + entry.name;
            if (entry.isDirectory()) visit(key + '/');
            else {
                guard(entry.isFile(), 'linked-install');
                const bytes = readFileSync(join(dir, key));
                if (key === 'update-mode' && bytes.length < 16 && /^(auto|manual|off)$/.test(bytes.toString().trim())) continue;
                const oldDocs = /^(README(\.en|\.zh)?\.md|LICENSE)$/.test(key) && before.files.get(key)?.equals(bytes);
                guard(after.files.has(key) && (after.files.get(key).equals(bytes) || oldDocs), 'unverified-installed-bytes');
                seen.add(key);
            }
        }
    }
    visit('');
    guard(seen.size === after.files.size, 'incomplete-install');
}

function verifyGraph(root, lock, key, pkg) {
    const record = lock.packages[key];
    guard(same(record, { resolution: record.resolution, engines: pkg.engines,
        peerDependencies: pkg.peerDependencies, peerDependenciesMeta: pkg.peerDependenciesMeta,
        bundledDependencies: pkg.bundleDependencies }), 'package-metadata-diff');
    const snapshot = lock.snapshots[key];
    const names = Object.keys(pkg.dependencies).filter(name => !pkg.bundleDependencies.includes(name));
    guard(!pkg.optionalDependencies && !pkg.bin && same(Object.keys(snapshot), ['dependencies']) &&
        same(Object.keys(snapshot.dependencies).sort(), names.sort()), 'dependency-graph-diff');
    const require = createRequire(join(root, 'node_modules', pkg.name, 'package.json'));
    for (const name of names) {
        const v = snapshot.dependencies[name];
        // Use resolution paths only. No dependency code is evaluated.
        const file = require.resolve(name + '/package.json');
        const dependency = JSON.parse(readFileSync(file));
        guard(dependency.name === name && dependency.version === v && semver.satisfies(v, pkg.dependencies[name]) &&
            lock.packages[name + '@' + v] && lock.snapshots[name + '@' + v], 'installed-graph-diff');
    }
}

function frozen(root, dir, pnpm, manifest, lock, workspace, pm) {
    const cli = realpathSync.native(pnpm);
    const info = JSON.parse(readFileSync(join(dirname(cli), '../package.json')));
    guard(info.name === 'pnpm' && pm === 'pnpm@' + info.version, 'pnpm-version');
    const scratch = join(dir, 'frozen');
    const cwd = join(scratch, 'profiles', 'target');
    function save(key, bytes) {
        const path = resolve(cwd, key);
        guard(path.startsWith(scratch + sep), 'unsafe-file-source');
        mkdirSync(dirname(path), { recursive: true });
        writeFileSync(path, bytes, { flag: 'wx' });
    }
    save('package.json', manifest);
    save('pnpm-lock.yaml', lock);
    if (workspace) save('pnpm-workspace.yaml', workspace);
    for (const source of Object.values(JSON.parse(manifest).dependencies)) {
        if (!source.startsWith('file:')) continue;
        const rel = source.slice(5) + (source.endsWith('.tgz') ? '' : '/package.json');
        save(rel, readFileSync(resolve(root, rel)));
    }
    const env = { CI: '1', XDG_CACHE_HOME: join(scratch, 'cache'), npm_config_userconfig: join(scratch, 'empty.npmrc') };
    for (const key of ['SystemRoot','PATH','TEMP','TMP','USERPROFILE','LOCALAPPDATA','APPDATA']) env[key] = process.env[key];
    const result = spawnSync(process.execPath, [cli, 'install', '--offline', '--lockfile-only', '--frozen-lockfile',
        '--ignore-scripts', '--ignore-pnpmfile', '--store-dir', join(scratch, 'store')],
    { cwd, env, windowsHide: true, timeout: 30000, stdio: 'pipe', maxBuffer: 1024 * 1024 });
    const output = String(result.stdout) + String(result.stderr);
    guard(!output.includes('ERR_PNPM_MINIMUM_RELEASE_AGE_VIOLATION'), 'pnpm-minimum-release-age');
    // pnpm rewrites quotes, whitespace and key order even in lockfile-only mode.
    // Its rewritten scratch file must represent precisely the proposed graph.
    guard(result.status === 0 && same(parse(readFileSync(join(cwd, 'pnpm-lock.yaml'), 'utf8')), parse(lock.toString())) &&
        readFileSync(join(cwd, 'package.json')).equals(manifest), 'frozen-validation');
}

export async function promote(root, state, bytes, pnpm, dir) {
    const { pkg, modules, promotions, lock } = state;
    // Only the known public self-updater is eligible. Never query npm for a
    // private plugin name or silently advance an arbitrary explicit pin.
    guard(promotions.length === 1 && promotions[0].name === 'dsh-remote', 'unknown-updater');
    const { name, from, to } = promotions[0];
    const oldKey = name + '@' + from, nextKey = name + '@' + to;
    const info = JSON.parse(await download(name + '/' + to, 1024 * 1024));
    const tgz = v => name + '/-/' + name + '-' + v + '.tgz';
    guard(info.name === name && info.version === to &&
        info.dist.tarball === 'https://registry.npmjs.org/' + tgz(to), 'unexpected-registry');
    const resolution = lock.packages[oldKey].resolution;
    const oldIntegrity = resolution.integrity;
    const [old, next] = await Promise.all([from, to].map(async (v, i) =>
        archive(await download(tgz(v), 16 * 1024 * 1024), i ? info.dist.integrity : resolution.integrity, name, v)));
    for (const key of ['dependencies','optionalDependencies','bundleDependencies','bundledDependencies','peerDependencies',
        'peerDependenciesMeta','engines','scripts','bin','type','main','exports','os','cpu','libc','dsh']) {
        guard(same(old.pkg[key], next.pkg[key]), 'changed-package-graph');
    }
    verifyGraph(root, lock, oldKey, old.pkg);
    verifyTree(join(root, 'node_modules', name), old, next);
    resolution.integrity = info.dist.integrity;
    pkg.dependencies[name] = to;
    lock.importers['.'].dependencies[name] = { specifier: to, version: to };
    for (const obj of [modules.hoistedLocations, lock.packages, lock.snapshots]) {
        obj[nextKey] = obj[oldKey];
        delete obj[oldKey];
    }
    // Keep unrelated bytes (including formatting, order and comments) intact.
    const one = (text, a, b) => {
        guard(text.split(a).length === 2 && !text.includes(b), 'unknown-lock-format');
        return text.replace(a, () => b);
    };
    const item = v => '      dsh-remote:\n        specifier: ' + v + '\n        version: ' + v + '\n';
    const json = Buffer.from(one(bytes['package.json'].toString(), '"dsh-remote": "' + from + '"', '"dsh-remote": "' + to + '"'));
    let text = one(bytes['pnpm-lock.yaml'].toString(), item(from), item(to));
    text = one(text, '  ' + oldKey + ':\n    resolution: {integrity: ' + oldIntegrity + '}', '  ' + nextKey + ':\n    resolution: {integrity: ' + info.dist.integrity + '}');
    text = one(text, '  ' + oldKey + ':\n    dependencies:', '  ' + nextKey + ':\n    dependencies:');
    const primary = Buffer.from(text);
    const layout = 'node_modules/.modules.yaml';
    const original = (state.changes[layout] || bytes[layout]).toString();
    const index = Buffer.from(one(original, '"' + oldKey + '": [', '"' + nextKey + '": ['));
    guard(same(JSON.parse(json), pkg) && same(parse(text), lock) && same(JSON.parse(index), modules), 'unrelated-lock-change');
    frozen(root, dir, pnpm, json, primary, bytes['pnpm-workspace.yaml'], modules.packageManager);
    return { [layout]: index, 'pnpm-lock.yaml': primary, 'node_modules/.pnpm/lock.yaml': primary, 'package.json': json };
}
