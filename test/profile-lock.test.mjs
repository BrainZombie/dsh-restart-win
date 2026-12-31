import test from 'node:test';
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { tmpdir } from 'node:os';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { parse, stringify } from 'yaml';
import { run } from '../scripts/profile-lock.mjs';

const main = 'pnpm-lock.yaml';
const mirror = 'node_modules/.pnpm/lock.yaml';
const index = 'node_modules/.modules.yaml';
const manifest = 'package.json';
const integrity = 'sha512-' + createHash('sha512').update('fixture').digest('base64');
const guard = fileURLToPath(new URL('../scripts/profile-lock.mjs', import.meta.url));

function fixture(t, spec = 'widget@1.1.0') {
    const temp = realpathSync.native(mkdtempSync(join(tmpdir(), 'install guard-')));
    t.after(() => rmSync(temp, { recursive: true, force: true }));
    const root = join(temp, 'web'), snap = join(temp, 'snapshot');
    mkdirSync(snap);
    const file = k => join(root, k);
    const put = (k, data) => {
        mkdirSync(dirname(file(k)), { recursive: true });
        writeFileSync(file(k), typeof data === 'string' ? data : JSON.stringify(data));
    };
    const get = k => parse(readFileSync(file(k), 'utf8'));
    const change = (k, update) => { const data = get(k); update(data); put(k, data); };
    const seed = (version, other = '3.0.0', neighbor = 'neighbor') => {
        const deps = { widget: version, [neighbor]: other };
        const importer = { dependencies: {} };
        const lock = { lockfileVersion: '9.0', importers: { '.': importer }, packages: {}, snapshots: {} };
        const locations = {};
        for (const [name, v] of Object.entries(deps)) {
            const key = name + '@' + v;
            importer.dependencies[name] = { version: v, specifier: v };
            lock.packages[key] = { resolution: { integrity } };
            lock.snapshots[key] = {};
            locations[key] = ['node_modules/' + name];
            put('node_modules/' + name + '/package.json', { name, version: v });
        }
        put(manifest, { name: 'test', dependencies: deps });
        put(main, stringify(lock));
        put(mirror, stringify(lock));
        put(index, { nodeLinker: 'hoisted', hoistedLocations: locations });
    };
    seed('1.0.0');
    return { root, snap, file, put, get, change, seed,
        go: (phase, option) => run(phase, root, snap, spec, null, option) };
}

test('inspect is read-only, prepare snapshots missing mirror and reconstructs it', async t => {
    const f = fixture(t);
    rmSync(f.file(mirror));
    assert.deepEqual((await f.go('inspect')).repairs, ['hidden-lock']);
    assert(!existsSync(f.file(mirror)));
    await f.go('prepare');
    assert.deepEqual(f.get(mirror), f.get(main));
    assert(!existsSync(join(f.snap, 'before', mirror)));
    assert(existsSync(join(f.snap, 'baseline', mirror)));
});

test('a range left in both importers can be narrowed to the exact, already installed pin', async t => {
    const f = fixture(t);
    for (const key of [main, mirror]) {
        const lock = f.get(key);
        lock.importers['.'].dependencies.widget.specifier = '^1.0.0';
        f.put(key, '# keep this comment\n' + stringify(lock));
    }
    assert((await f.go('prepare')).repairs.includes('exact-specifier:widget'));
    for (const key of [main, mirror]) {
        assert.equal(f.get(key).importers['.'].dependencies.widget.specifier, '1.0.0');
        assert.match(readFileSync(f.file(key), 'utf8'), /^# keep this comment/);
    }
});

test('a divergent graph is never overwritten even if all direct versions match', async t => {
    const f = fixture(t);
    f.change(mirror, m => { m.snapshots['widget@1.0.0'].dependencies = { unexpected: '0.0.1' }; });
    const bytes = readFileSync(f.file(mirror));
    await assert.rejects(f.go('prepare'), /lock-graph-conflict/);
    assert.deepEqual(readFileSync(f.file(mirror)), bytes);
});

test('repair only a stale specifier in the mirror and an unowned hoist slot', async t => {
    const f = fixture(t);
    f.change(mirror, m => { m.importers['.'].dependencies.widget.specifier = '^1.0.0'; });
    f.change(index, m => { delete m.hoistedLocations['widget@1.0.0']; });
    assert.deepEqual((await f.go('prepare')).repairs, ['hidden-lock', 'hoisted-location:widget']);
    assert.deepEqual((await f.go('inspect')).repairs, []);
});

test('an ambiguous hoist slot, altered manifest or missing peer snapshot blocks install', async t => {
    const f = fixture(t);
    f.change(index, m => { m.hoistedLocations['widget@0.9.0'] = ['node_modules/widget']; });
    await assert.rejects(f.go('inspect'), /hoisted-location/);
    f.seed('1.0.0');
    f.change(manifest, m => { m.dependencies.neighbor = '2.0.0'; });
    await assert.rejects(f.go('prepare'), /manifest-specifier/);
    f.seed('1.0.0');
    for (const key of [main, mirror]) {
        f.change(key, m => { m.importers['.'].dependencies.widget.version += '(foo@1.0.0)'; });
    }
    await assert.rejects(f.go('inspect'), /missing-package-or-snapshot/);
});

test('version-only success, unrequested side upgrades and new settings fail', async t => {
    const f = fixture(t);
    await f.go('prepare');
    await assert.rejects(f.go('verify'), /wrong-target-version/);
    f.seed('1.1.0', '3.1.0');
    await assert.rejects(f.go('verify'), /unrelated-dependency-changed/);
    f.seed('1.1.0');
    f.change(manifest, m => { m.dsh = { extra: true }; });
    await assert.rejects(f.go('verify'), /project-setting-changed/);
});

test('a tag that cannot prove an update cannot reuse the old install', async t => {
    const f = fixture(t, 'widget@latest');
    await f.go('prepare');
    await assert.rejects(f.go('verify'), /unproven-registry-target/);
});

test('installed version drift and in-progress native updates are protected', async t => {
    const f = fixture(t);
    f.change('node_modules/neighbor/package.json', m => { m.version = '3.1.0'; });
    await assert.rejects(f.go('inspect'), /installed-version-diff/);
    f.put('node_modules/dsh-remote/.dsh-remote-recovery', 'pending');
    await assert.rejects(f.go('prepare'), /update-or-recovery-pending/);
});

test('user update mode survives a re-link and a different override is preserved', async t => {
    const f = fixture(t);
    const path = 'node_modules/dsh-remote/update-mode';
    f.seed('1.0.0', '3.0.0', 'dsh-remote');
    f.put(path, 'off');
    await f.go('prepare');
    f.seed('1.1.0', '3.0.0', 'dsh-remote');
    rmSync(f.file(path));
    await f.go('verify');
    assert.equal(readFileSync(f.file(path), 'utf8'), 'off');
    f.put(path, 'manual');
    await assert.rejects(f.go('seal'), /update-mode-conflict/);
    assert.equal(readFileSync(f.file(path), 'utf8'), 'manual');
});

test('only the requested bundle can be appended on final verification', async t => {
    const f = fixture(t);
    await f.go('prepare');
    f.seed('1.1.0');
    f.change(manifest, m => { m.dsh = { profile: { bundles: ['widget', 'other'] } }; });
    await assert.rejects(f.go('seal', 'bundle'), /project-setting-changed/);
    f.change(manifest, m => { m.dsh.profile.bundles.pop(); });
    assert.equal((await f.go('seal', 'bundle')).version, '1.1.0');
});

test('never roll back later workspace or package edits after a restart', async t => {
    const f = fixture(t);
    await f.go('prepare');
    f.seed('1.1.0');
    await f.go('seal');
    f.put('pnpm-workspace.yaml', 'nodeLinker: isolated');
    await assert.rejects(f.go('rollback', 'after-start'), /workspace-changed/);
    rmSync(f.file('pnpm-workspace.yaml'));
    f.change(manifest, m => { m.user = true; });
    await assert.rejects(f.go('rollback', 'after-start'), /concurrent-edit/);
    assert(f.get(manifest).user);
});

test('restoration requires the installed tree to match the original graph', async t => {
    const f = fixture(t);
    await f.go('prepare');
    f.seed('1.1.0');
    assert.equal((await f.go('verify')).package, 'widget');
    await f.go('seal');
    await f.go('rollback', 'after-start');
    assert.equal(f.get(manifest).dependencies.widget, '1.0.0');
    await assert.rejects(f.go('restored'), /lock-graph-conflict/);
    f.seed('1.0.0');
    assert((await f.go('restored')).ok);
});

test('damaged snapshots cannot be silently restored', async t => {
    const f = fixture(t);
    await f.go('prepare');
    writeFileSync(join(f.snap, 'baseline', main), 'altered');
    await assert.rejects(f.go('rollback'), /snapshot-damaged/);
});

test('the self-upgrade copy runs independently, including paths with spaces', async t => {
    const f = fixture(t);
    await f.go('stage');
    const out = spawnSync(process.execPath, [join(f.snap, '.runtime/profile-lock.mjs'), 'inspect', f.root,
        f.snap, 'widget@1.1.0'], { windowsHide: true, encoding: 'utf8', cwd: f.snap });
    assert.equal(out.status, 0, out.stderr);
    assert.equal(JSON.parse(out.stdout).checked, 2);
});

test('invalid YAML does not put private content into a report', t => {
    const f = fixture(t);
    f.put(main, 'broken: [private-value');
    const out = spawnSync(process.execPath, [guard, 'inspect', f.root, f.snap, 'widget@1.1.0'],
        { windowsHide: true, encoding: 'utf8' });
    assert.equal(out.status, 1);
    assert.doesNotMatch(out.stdout + out.stderr, /private-value/);
    assert.equal(JSON.parse(out.stdout).ok, false);
});
