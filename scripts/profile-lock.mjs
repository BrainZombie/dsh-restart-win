// The install script copies this helper and its two readers outside the managed
// tree before pnpm can prune it. Never import code from the plugin being checked.
import { createHash, randomUUID } from 'node:crypto';
import {
    existsSync, lstatSync, mkdirSync, readFileSync, readdirSync, realpathSync,
    renameSync, rmSync, writeFileSync,
} from 'node:fs';
import { createRequire } from 'node:module';
import { basename, dirname, isAbsolute, join, relative, resolve, sep } from 'node:path';
import { fileURLToPath } from 'node:url';
import { isDeepStrictEqual as same } from 'node:util';
import semver from 'semver';
import { parse, parseDocument, stringify } from 'yaml';
import { checkPromotion, promote } from './profile-repair.mjs';

const self = fileURLToPath(import.meta.url);
const project = 'package.json';
const wanted = 'pnpm-lock.yaml';
const workspace = 'pnpm-workspace.yaml';
const current = 'node_modules/.pnpm/lock.yaml';
const layout = 'node_modules/.modules.yaml';
const modeFile = 'node_modules/dsh-remote/update-mode';
const metadata = [project, wanted, workspace, current, layout, modeFile];
const groups = ['dependencies', 'devDependencies', 'optionalDependencies'];
const validName = /^(?:@[a-z0-9_~-][a-z0-9_.~-]*\/)?[a-z0-9_~-][a-z0-9_.~-]*$/i;
const plain = s => typeof s === 'string' && semver.valid(s) === s;
const slash = s => s.replaceAll('\\', '/');
const sha = b => createHash('sha256').update(b).digest('hex');
const canonical = p => realpathSync.native(p);
const equalPath = (a, b) => relative(a, b) === '';
const under = (base, p) => {
    const r = relative(base, p);
    return r !== '..' && !r.startsWith('..' + sep) && !isAbsolute(r);
};
const read = path => lstatSync(path, { throwIfNoEntry: false }) ? readFileSync(path) : null;
const decode = b => b.toString('utf8').replace(/^\uFEFF/, '');
const obj = b => JSON.parse(decode(b));
const yaml = b => parse(decode(b), { maxAliasCount: 20, uniqueKeys: true });
const encode = doc => Buffer.from(stringify(doc, { lineWidth: 0 }));
const eqBytes = (a, b) => a === null ? b === null : b !== null && a.equals(b);
function check(ok, code, name) {
    if (!ok) throw Object.assign(new Error(code), { issue: { code, ...(name && { package: name }) } });
}

// Reject junctions in ledger paths, including an absent leaf with a linked parent.
function safe(root, key) {
    let path = root;
    for (const part of key.split('/')) {
        check(part && part !== '.' && part !== '..' && !/[\\:]/.test(part), 'unsafe-path');
        path = join(path, part);
        const st = lstatSync(path, { throwIfNoEntry: false });
        check(!st || !st.isSymbolicLink(), 'linked-metadata');
    }
    return path;
}

function snapshot(root) {
    return Object.fromEntries(metadata.map(k => [k, read(safe(root, k))]));
}

function unchanged(root, before) {
    for (const [key, value] of Object.entries(before)) {
        check(eqBytes(read(safe(root, key)), value), 'concurrent-edit');
    }
}

function replace(root, key, old, bytes) {
    const file = safe(root, key);
    mkdirSync(dirname(file), { recursive: true });
    const tmp = file + '.tmp-' + randomUUID();
    try {
        if (bytes !== null) writeFileSync(tmp, bytes, { flag: 'wx', flush: true });
        check(eqBytes(read(safe(root, key)), old), 'concurrent-edit');
        if (bytes === null) rmSync(file);
        else renameSync(tmp, file);
    } finally { rmSync(tmp, { force: true }); }
}

function publish(root, before, changes) {
    unchanged(root, before);
    const written = [];
    try {
        for (const [key, next] of Object.entries(changes)) {
            if (eqBytes(before[key], next)) continue;
            replace(root, key, before[key], next);
            written.push(key);
        }
        unchanged(root, { ...before, ...changes });
    } catch (error) {
        for (const key of written.reverse()) replace(root, key, changes[key], before[key]);
        throw error;
    }
}

function writeNew(dir, key, data) {
    const file = join(dir, key);
    mkdirSync(dirname(file), { recursive: true });
    writeFileSync(file, data, { flag: 'wx', flush: true, mode: 0o600 });
}

function save(root, dir, bytes, extra = {}) {
    mkdirSync(dir);
    const hashes = {};
    for (const [key, data] of Object.entries(bytes)) {
        hashes[key] = data === null ? null : sha(data);
        if (data !== null) writeNew(dir, key, data);
    }
    writeNew(dir, 'index.json', JSON.stringify({ root, hashes, ...extra }));
}

function restoreData(root, dir) {
    const index = obj(read(safe(dir, 'index.json')));
    check(equalPath(index.root, root), 'snapshot-profile');
    const bytes = snapshot(dir);
    for (const key of metadata) {
        check(index.hashes[key] === (bytes[key] === null ? null : sha(bytes[key])), 'snapshot-damaged');
    }
    return { bytes, index };
}

function stage(dir) {
    mkdirSync(dir);
    for (const key of ['profile-lock.mjs', 'profile-repair.mjs']) {
        writeNew(dir, key, read(join(dirname(self), key)));
    }
    const req = createRequire(import.meta.url);
    for (const name of ['semver', 'yaml']) {
        const root = dirname(req.resolve(name + '/package.json'));
        function copy(path) {
            for (const item of readdirSync(join(root, path), { withFileTypes: true })) {
                const rel = join(path, item.name);
                if (item.isDirectory()) {
                    if (item.name !== 'node_modules') copy(rel);
                } else {
                    check(item.isFile(), 'reader-link');
                    writeNew(dir, join('node_modules', name, rel), read(join(root, rel)));
                }
            }
        }
        copy('');
    }
}

function checkMarkers(root) {
    const dir = join(root, 'node_modules/dsh-remote');
    if (existsSync(dir)) {
        check(!readdirSync(dir).some(f => /^\.dsh-remote-(updated$|recovery$|update-)/.test(f)),
            'update-or-recovery-pending', 'dsh-remote');
    }
    if (process.env.LOCALAPPDATA && basename(root) === 'web') {
        const journal = join(process.env.LOCALAPPDATA, 'dsh-local-fixes/remote-web/pending.json');
        if (existsSync(journal)) {
            const pending = obj(read(journal));
            check(typeof pending.web === 'string' && !equalPath(pending.web, root), 'metadata-transaction-pending');
        }
    }
}

function samePlace(root, a, b) {
    return equalPath(canonical(resolve(root, a)), canonical(resolve(root, b)));
}

function validateResolution(root, name, spec, ref, record) {
    const r = record.resolution;
    check(r && typeof r === 'object', 'missing-resolution', name);
    if (ref.startsWith('file:') && r.type === 'directory') {
        const source = ref.slice(5);
        check(spec.startsWith('file:') && samePlace(root, source, spec.slice(5)) &&
            samePlace(root, source, r.directory), 'directory-source', name);
        const local = obj(read(join(resolve(root, source), project)));
        check(local.name === name, 'directory-name', name);
        return local.version;
    }
    const sri = /^sha(512|384|256|1)-([a-zA-Z0-9+/]+={0,2})$/.exec(r.integrity);
    check(sri && Buffer.from(sri[2], 'base64').length === (sri[1] === '1' ? 20 : Number(sri[1]) / 8),
        'missing-integrity', name);
    if (ref.startsWith('file:')) {
        const source = ref.slice(5);
        check(spec.startsWith('file:') && samePlace(root, source, spec.slice(5)) &&
            r.tarball?.startsWith('file:') && samePlace(root, source, r.tarball.slice(5)), 'archive-source', name);
        const [algorithm, expected] = r.integrity.split('-');
        check(createHash(algorithm).update(read(resolve(root, source))).digest('base64') === expected,
            'archive-integrity', name);
        return record.version;
    }
    if (spec.startsWith('github:')) {
        const [repo, rev] = spec.slice(7).split('#');
        const url = new URL(ref);
        const [owner, projectName, path, commit] = url.pathname.slice(1).split('/');
        check(url.origin === 'https://codeload.github.com' && r.tarball === ref && path === 'tar.gz' &&
            (owner + '/' + projectName).toLowerCase() === repo.toLowerCase() && /^[a-f0-9]{40}$/i.test(commit) &&
            (!/^[a-f0-9]{7,40}$/i.test(rev) || commit.toLowerCase().startsWith(rev.toLowerCase())),
            'github-source', name);
        return record.version;
    }
    if (/^https?:\/\//.test(spec)) {
        check(spec === ref && r.tarball === spec, 'tarball-source', name);
        return record.version;
    }
    check(plain(ref) && semver.satisfies(ref, spec) && !r.directory && !r.gitHosted, 'registry-specifier', name);
    return ref;
}

function assess(root, bytes, allowRepairs, onDisk = bytes) {
    checkMarkers(root);
    const pkg = obj(bytes[project]);
    const dependencies = Object.assign({}, ...groups.map(group => pkg[group]));
    const names = Object.keys(dependencies);
    check(groups.reduce((n, group) => n + Object.keys(pkg[group] ?? {}).length, 0) === names.length,
        'ambiguous-dependency-group');
    if (bytes[modeFile]) {
        check(Object.hasOwn(dependencies, 'dsh-remote') && bytes[modeFile].length <= 16 &&
            ['auto','manual','off'].includes(decode(bytes[modeFile]).trim()), 'unknown-update-mode');
    }
    const repairs = [], changes = {}, installs = {}, promotions = [];
    if (!bytes[wanted]) {
        check(!names.length && !bytes[current] && !bytes[layout] &&
            !['optionalDependencies','devDependencies'].some(k => Object.keys(pkg[k] ?? {}).length),
            'missing-primary-lock');
        return { repairs, changes, installs, promotions, fresh: true };
    }
    const lock = yaml(bytes[wanted]);
    check(lock.lockfileVersion === '9.0' && same(Object.keys(lock.importers ?? {}), ['.']), 'unsupported-lock');
    const importer = lock.importers['.'];
    for (const group of groups) {
        check(same(Object.keys(pkg[group] ?? {}).sort(), Object.keys(importer[group] ?? {}).sort()),
            'direct-dependency-set');
    }
    const entries = Object.assign({}, ...groups.map(group => importer[group]));
    check(same(names.sort(), Object.keys(entries).sort()), 'direct-dependency-set');
    check(bytes[layout], 'missing-modules');
    const modules = yaml(bytes[layout]);
    for (const group of groups) {
        check(!Object.keys(pkg[group] ?? {}).length || modules.included?.[group] !== false, 'partially-installed-group');
    }
    const hoist = modules.nodeLinker === 'hoisted';
    check(hoist || modules.nodeLinker === 'isolated', 'unsupported-linker');
    check(!hoist || modules.hoistedLocations, 'missing-hoist-index');
    const locations = modules.hoistedLocations;
    // A previous installer can have saved "^x.y.z" in the importer after
    // the operator pinned package.json to the already resolved x.y.z. Do
    // not re-resolve, change sources, or widen a requested range.
    const specEdits = [];
    for (const [name, entry] of Object.entries(importer.dependencies ?? {})) {
        const spec = pkg.dependencies[name];
        if (spec === entry.specifier) continue;
        check(allowRepairs && plain(spec) && entry.version.split('(', 1)[0] === spec &&
            semver.satisfies(spec, entry.specifier), 'manifest-specifier', name);
        specEdits.push([name, spec]);
    }
    if (specEdits.length) {
        const text = decode(bytes[wanted]);
        const doc = parseDocument(text);
        const edits = specEdits.map(([name, spec]) => {
            const node = doc.getIn(['importers', '.', 'dependencies', name, 'specifier'], true);
            check(node?.range && typeof node.value === 'string', 'specifier-layout', name);
            entries[name].specifier = spec;
            repairs.push('exact-specifier:' + name);
            return [node.range[0], node.range[1], spec];
        });
        let next = text;
        for (const [start, end, spec] of edits.sort((a, b) => b[0] - a[0])) {
            next = next.slice(0, start) + spec + next.slice(end);
        }
        check(same(yaml(Buffer.from(next)), lock), 'specifier-write');
        changes[wanted] = changes[current] = Buffer.from(next);
    }
    const mirror = bytes[current] && yaml(bytes[current]);
    if (!same(mirror, lock)) {
        if (mirror) {
            // One mirror's importer may lag while all resolved versions and the graph agree.
            for (const name of names) {
                const entry = mirror.importers?.['.']?.dependencies?.[name];
                if (entry && entry.version === entries[name].version) entry.specifier = entries[name].specifier;
            }
            check(same(mirror, lock), 'lock-graph-conflict');
        }
        check(allowRepairs, 'hidden-lock-diff');
        changes[current] = changes[wanted] ?? bytes[wanted];
        repairs.push('hidden-lock');
    }
    for (const name of names) {
        check(validName.test(name) && !Object.hasOwn(Object.prototype, name), 'invalid-name');
        const spec = dependencies[name];
        const { specifier, version } = entries[name];
        check(typeof spec === 'string' && typeof version === 'string' && specifier === spec,
            'manifest-specifier', name);
        const path = join(root, 'node_modules', name);
        check(existsSync(join(path, project)), 'missing-install', name);
        const folder = canonical(path);
        const disk = obj(read(join(folder, project)));
        check(disk.name === name && plain(disk.version), 'installed-identity', name);
        installs[name] = { spec, version, installed: disk.version };
        if (spec.startsWith('link:')) {
            check(version.startsWith('link:') && samePlace(root, spec.slice(5), version.slice(5)) &&
                samePlace(root, folder, version.slice(5)), 'link-target', name);
            continue;
        }
        check(under(join(root, 'node_modules'), folder) && (!hoist || equalPath(folder, path)),
            'unexpected-package-link', name);
        const ref = version.split('(', 1)[0];
        const key = name + '@' + version;
        const record = lock.packages?.[name + '@' + ref];
        check(record && lock.snapshots?.[key], 'missing-package-or-snapshot', name);
        const expected = validateResolution(root, name, spec, ref, record);
        check(plain(expected), 'invalid-resolved-version', name);
        installs[name].digest = sha(Buffer.from(JSON.stringify(record.resolution)));
        if (hoist) {
            const location = 'node_modules/' + name;
            const owners = Object.keys(locations).filter(k => locations[k].some(p => slash(p) === location));
            if (!owners.length && allowRepairs && expected === disk.version && !Object.hasOwn(locations, key)) {
                // Missing index entry only. Never steal another package's installation slot.
                check(!Object.keys(locations).some(k => k.startsWith(name + '@')), 'ambiguous-hoist', name);
                locations[key] = [location.split('/').join(sep)];
                repairs.push('hoisted-location:' + name);
                changes[layout] = decode(bytes[layout]).trimStart().startsWith('{')
                    ? Buffer.from(JSON.stringify(modules, null, 2) + '\n') : encode(modules);
            } else check(same(owners, [key]), 'hoisted-location', name);
        }
        if (disk.version !== expected) {
            check(allowRepairs && hoist && version === spec && spec === expected &&
                name === 'dsh-remote' && pkg.dependencies?.[name] === spec &&
                checkPromotion(name, spec, disk.version, lock, modules), 'installed-version-diff', name);
            promotions.push({ name, from: expected, to: disk.version });
            repairs.push('verify-registry:' + name);
        }
    }
    checkMarkers(root);
    unchanged(root, onDisk);
    return { repairs, changes, installs, promotions, fresh: false, lock, modules, pkg };
}

function matchesSource(root, spec, saved) {
    if (spec === saved) return true;
    const local = /^(?:link:|file:)/;
    if (local.test(saved) && (local.test(spec) || isAbsolute(spec) || spec.startsWith('.'))) {
        if (local.test(spec) && spec.split(':')[0] !== saved.split(':')[0]) return false;
        return samePlace(root, spec.replace(local, ''), saved.replace(local, ''));
    }
    return false;
}

function target(root, spec, installs, before) {
    const registry = /^((?:@[^/]+\/)?[^@/\\:]+)(?:@(.+))?$/.exec(spec);
    const names = Object.keys(installs);
    let name;
    if (registry && validName.test(registry[1])) {
        name = registry[1];
        const wantedVersion = registry[2];
        const installed = installs[name];
        check(installed, 'target-missing', name);
        check(plain(installed.version.split('(', 1)[0]) && !!semver.validRange(installed.spec),
            'wrong-target-source', name);
        if (wantedVersion && semver.validRange(wantedVersion)) {
            check(semver.satisfies(installed.installed, wantedVersion) &&
                (!plain(wantedVersion) || installed.spec === wantedVersion), 'wrong-target-version', name);
        } else {
            check(semver.validRange(installed.spec) && !same(before[name], installed),
                'unproven-registry-target', name);
        }
    } else {
        const matches = names.filter(n => matchesSource(root, spec, installs[n].spec));
        check(matches.length === 1, 'unproven-source');
        name = matches[0];
        const source = installs[name].spec;
        if (source.startsWith('github:') && !/#[0-9a-f]{40}$/i.test(source)) {
            check(!same(before[name], installs[name]), 'unproven-github-ref', name);
        }
    }
    for (const other of new Set([...names, ...Object.keys(before)])) {
        if (other !== name) check(same(before[other], installs[other]), 'unrelated-dependency-changed', other);
    }
    return { package: name, version: installs[name].installed };
}

function transactionDir(root, path, create) {
    check(path && isAbsolute(path) && !under(root, resolve(path)), 'unsafe-snapshot-path');
    if (create) mkdirSync(path, { recursive: true });
    const dir = canonical(path);
    check(!under(root, dir) && !under(dir, root), 'unsafe-snapshot-path');
    return dir;
}

function restoreMode(root, bytes, saved) {
    if (eqBytes(bytes[modeFile], saved[modeFile])) return;
    check(bytes[modeFile] === null && saved[modeFile] !== null, 'update-mode-conflict');
    const pkg = obj(read(safe(root, 'node_modules/dsh-remote/package.json')));
    check(pkg.name === 'dsh-remote', 'missing-remote');
    replace(root, modeFile, null, saved[modeFile]);
    bytes[modeFile] = saved[modeFile];
}

function settings(before, after, bundleName) {
    const a = structuredClone(before), b = structuredClone(after);
    delete a.dependencies;
    delete b.dependencies;
    if (!a.packageManager && /^pnpm@\d+\.\d+\.\d+/.test(b.packageManager)) delete b.packageManager;
    if (bundleName) {
        a.dsh ??= {};
        a.dsh.profile ??= {};
        const list = a.dsh.profile.bundles ??= [];
        if (!list.includes(bundleName)) list.push(bundleName);
    }
    check(same(a, b), 'project-setting-changed');
}

export async function run(phase, profile, snapshotDir, spec, pnpm, option) {
    const root = canonical(profile);
    check(isAbsolute(profile) && typeof spec === 'string' && spec.length > 0 && !/^[-\s]|[\r\n\0]/.test(spec), 'invalid-arguments');
    const report = { ok: true, phase, issues: [], repairs: [], checked: 0 };
    const dir = phase === 'inspect' ? null : transactionDir(root, snapshotDir, phase === 'stage');
    if (phase === 'stage') {
        stage(join(dir, '.runtime'));
        return report;
    }
    const baseline = dir && safe(dir, 'baseline');
    const bytes = snapshot(root);
    if (phase === 'prepare' || phase === 'inspect') {
        const state = assess(root, bytes, true);
        Object.assign(report, { repairs: state.repairs, checked: Object.keys(state.installs).length, fresh: state.fresh });
        if (phase === 'inspect') return report;
        save(root, join(dir, 'before'), bytes);
        const changes = state.changes;
        if (state.promotions.length) {
            check(!changes[wanted], 'multiple-primary-repairs');
            const patch = await promote(root, state, bytes, pnpm, dir);
            Object.assign(changes, patch);
        }
        // Prepare the rollback baseline before publishing any repair. Never roll
        // back a newly authenticated self-update to its stale dependency pin.
        const candidate = { ...bytes, ...changes };
        const checked = assess(root, candidate, false, bytes);
        save(root, baseline, candidate, { specHash: sha(spec), installs: checked.installs, fresh: state.fresh });
        publish(root, bytes, changes);
        try {
            const after = assess(root, snapshot(root), false);
            check(same(after.installs, checked.installs), 'concurrent-install');
        } catch (error) {
            publish(root, candidate, bytes);
            throw error;
        }
        return report;
    }
    const saved = restoreData(root, baseline);
    check(saved.index.specHash === sha(spec), 'snapshot-request');
    if (phase === 'rollback') {
        checkMarkers(root);
        check(eqBytes(bytes[workspace], saved.bytes[workspace]), 'workspace-changed');
        if (option === 'after-start') {
            const sealed = restoreData(root, safe(dir, 'sealed'));
            unchanged(root, sealed.bytes);
            check(same(assess(root, bytes, false).installs, sealed.index.installs), 'post-start-drift');
        } else {
            // A failed add can leave a partial tree. Refuse to overwrite changes
            // to unrelated settings or a self-updater's new version.
            const previous = obj(saved.bytes[project]), now = obj(bytes[project]);
            settings(previous, now);
            const remote = saved.index.installs['dsh-remote'];
            if (remote && !/^dsh-remote(?:@|$)/.test(spec)) {
                const disk = read(safe(root, 'node_modules/dsh-remote/package.json'));
                check(!disk || obj(disk).version === remote.installed, 'self-update-during-install');
            }
        }
        publish(root, bytes, Object.fromEntries([project, workspace, wanted].map(k => [k, saved.bytes[k]])));
        return { ...report, fresh: saved.index.fresh };
    }
    check(['verify','seal','restored'].includes(phase), 'unknown-phase');
    checkMarkers(root);
    restoreMode(root, bytes, saved.bytes);
    const state = assess(root, bytes, false);
    report.checked = Object.keys(state.installs).length;
    if (phase === 'restored') {
        check(same(state.installs, saved.index.installs) && same(obj(bytes[project]), obj(saved.bytes[project])) &&
            eqBytes(bytes[workspace], saved.bytes[workspace]) && same(yaml(bytes[wanted]), yaml(saved.bytes[wanted])),
        'restore-mismatch');
    } else {
        const confirmed = target(root, spec, state.installs, saved.index.installs);
        const before = obj(saved.bytes[project]);
        const after = obj(bytes[project]);
        settings(before, after, phase === 'seal' && option === 'bundle' ? confirmed.package : null);
        check(eqBytes(bytes[workspace], saved.bytes[workspace]), 'workspace-changed');
        Object.assign(report, confirmed);
        if (phase === 'seal') save(root, join(dir, 'sealed'), bytes, { installs: state.installs });
    }
    return report;
}

if (process.argv[1] && equalPath(canonical(process.argv[1]), canonical(self))) {
    const [, , phase, profile, dir, spec, pnpm, option] = process.argv;
    try {
        console.log(JSON.stringify(await run(phase, profile, dir, spec, pnpm, option)));
    } catch (error) {
        // Do not let registry URLs, filesystem names, YAML excerpts or credentials into the report.
        const issue = error.issue ?? { code: error.code === 'ENOENT' ? 'missing-file' : 'guard-incomplete' };
        console.log(JSON.stringify({ ok: false, phase, issues: [issue], repairs: [], checked: 0 }));
        process.exitCode = 1;
    }
}
