/**
 * Two HTTP faces for `test/probe-hostport.ps1`, on ports chosen by the caller.
 *
 *   node face-server.mjs <portA> <portB> <modeB> <delayMs> <delayCount> [modeA]
 *
 * Face A models a JSON-only plugin API (e.g. dsh-agent-api on 17900) or the
 * host's router fallback: default 404 + `application/json`, answered in
 * microseconds; optional `json401` / `json200`.
 *
 * Face B models the host's own panel face: default 401 / 404 with `text/plain`,
 * or `html401` / `html200` / `html303` / `html404` with `text/html`.
 * The first `delayCount` requests are held for `delayMs` before answering,
 * which is how a busy host looks to a probe: the socket connects, then nothing
 * comes back.
 *
 * Prints one line — `READY <portA> <portB>` — and stays up until killed.
 */
import { createServer } from 'node:http';

const [portA, portB, modeB = '401', delayMs = '0', delayCount = '0', modeA = 'json404'] = process.argv.slice(2);
const delay = Number(delayMs) || 0;
let remainingSlow = Number(delayCount) || 0;

function faceA(req, res) {
    if (modeA === 'json200') {
        res.writeHead(200, { 'content-type': 'application/json', connection: 'close' });
        res.end('{"ok":true}');
        return;
    }
    if (modeA === 'json401') {
        res.writeHead(401, { 'content-type': 'application/json', connection: 'close' });
        res.end('{"error":"unauthorized"}');
        return;
    }
    res.writeHead(404, { 'content-type': 'application/json', connection: 'close' });
    res.end('{"error":"not registered yet"}');
}

function faceB(req, res) {
    const answer = () => {
        const isHtml = modeB.startsWith('html');
        const status = isHtml ? Number(modeB.slice(4)) || 401 : Number(modeB) || 401;
        res.writeHead(status, { 'content-type': isHtml ? 'text/html; charset=utf-8' : 'text/plain', connection: 'close' });
        res.end(isHtml ? '<!doctype html><title>DSH</title>' : (status === 401 ? 'dsh web authentication required' : 'not found'));
    };
    if (remainingSlow > 0) {
        remainingSlow -= 1;
        setTimeout(answer, delay);
    } else {
        answer();
    }
}

const a = createServer(faceA);
const b = createServer(faceB);

a.listen(Number(portA), '127.0.0.1', () => {
    b.listen(Number(portB), '127.0.0.1', () => {
        process.stdout.write(`READY ${portA} ${portB}\n`);
    });
});

for (const signal of ['SIGTERM', 'SIGINT']) {
    process.on(signal, () => {
        a.close();
        b.close();
        process.exit(0);
    });
}
