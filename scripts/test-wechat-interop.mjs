// Node substitutes the wx API boundary only. Real WASM TLS, v3 session, file I/O and desktop host.
import assert from 'node:assert/strict';
import { writeFileSync } from 'node:fs';
import { randomBytes, createHash } from 'node:crypto';
import { mkdtemp, readFile, readdir, mkdir, stat, unlink, rename, appendFile, open, rm } from 'node:fs/promises';
import { networkInterfaces, tmpdir } from 'node:os';
import { join } from 'node:path';
import { connect } from 'node:net';
import { setTimeout as delay } from 'node:timers/promises';
import { spawn } from 'node:child_process';
import connection from '../wechat/miniprogram/connection.js';
import invitations from '../wechat/miniprogram/invitation.js';
import library from '../wechat/miniprogram/library.js';
import runtime from '../wechat/miniprogram/workers/runtime.js';

const wasm = await readFile(new URL('../wechat/miniprogram/tls.wasm', import.meta.url));
const array = bytes => Uint8Array.from(bytes).buffer;
const fileAPI = {
    mkdir: o => mkdir(o.dirPath),
    readdir: async o => ({ files: await readdir(o.dirPath) }),
    unlink: o => unlink(o.filePath),
    open: async o => ({ fd: await open(o.filePath, o.flag) }),
    close: o => o.fd.close(),
    readFile: async o => {
        const file = await open(o.filePath, 'r');
        try {
            const bytes = new Uint8Array(o.length);
            const result = await file.read(bytes, 0, bytes.length, o.position);
            return { data: bytes.buffer.slice(0, result.bytesRead) };
        } finally { await file.close(); }
    },
    appendFile: o => appendFile(o.filePath, new Uint8Array(o.data)),
    stat: async o => ({ stats: await stat(o.path) }),
    rename: o => rename(o.oldPath, o.newPath)
};
const fs = Object.fromEntries(Object.entries(fileAPI).map(([name, fn]) => [
    name, options => fn(options).then(options.success, error =>
        options.fail(error.code === 'ENOENT' ? { errCode: 1300002 } : error))
]));

function api(gate = {}) {
    return {
        createWorker() {
            let toMain, toWorker, closed;
            const queue = (callback, data) => {
                const copy = structuredClone(data);
                setImmediate(() => { if (!closed) callback(copy); });
            };
            runtime.run({
                onMessage: fn => { toWorker = fn; },
                postMessage: data => queue(toMain, data)
            }, (_, imports) => WebAssembly.instantiate(wasm, imports));
            return {
                onMessage: fn => { toMain = fn; },
                postMessage: data => queue(toWorker, data),
                terminate: () => { closed = true; }
            };
        },
        getRandomValues: ({ length, success }) => success({ randomValues: array(randomBytes(length)) }),
        base64ToArrayBuffer: key => array(Buffer.from(key, 'base64')),
        createTCPSocket() {
            let socket, connected, data, failed, closed;
            return {
                onMessage(fn) { data = fn; }, onConnect(fn) { connected = fn; },
                onError(fn) { failed = fn; }, onClose(fn) { closed = fn; },
                connect({ address, port }) {
                    socket = connect(port, address, connected);
                    socket.on('data', bytes => {
                        if (gate.pending) {
                            socket.write(gate.pending);
                            gate.pending = null;
                        }
                        data({ message: array(bytes) });
                    });
                    socket.on('error', failed);
                    socket.on('close', closed);
                },
                write(bytes) {
                    if (!gate.signal) return socket.write(new Uint8Array(bytes));
                    // Cross the two actual offers on the wire, independently of scheduler timing.
                    gate.pending = new Uint8Array(bytes);
                    writeFileSync(gate.signal, 'ready');
                    gate.signal = null;
                },
                close: () => socket?.destroy()
            };
        }
    };
}

async function exercise(mode, root) {
    const store = new library.Library(fs, root);
    await store.open();
    const file = process.env.MEMOLIGHT_WECHAT_PHOTO || join(process.cwd(), 'Prototype/assets/lake.jpg');
    const bytes = await readFile(file);
    const hash = createHash('sha256').update(bytes).digest('hex');
    if (mode === '--self-test') {
        const owner = {};
        const stage = { action: 'stage', digest: hash, format: 'jpeg' };
        const payload = array(bytes.subarray(0, 100));
        await store.perform(owner, stage);
        await store.perform(owner, { action: 'append', data: payload });
        await assert.rejects(store.perform(owner, { action: 'publish', size: bytes.length }));
        assert.equal((await store.list()).length, 0);
        await store.perform(owner, { action: 'discard' });
        assert.deepEqual(await readdir(store.root), []);
        await store.perform(owner, stage);
        await store.perform(owner, { action: 'discard' });
        await assert.rejects(store.perform(owner, { ...stage, digest: '../other' }));
        await WebAssembly.compile(wasm);
        const worker = api().createWorker();
        worker.terminate();
        assert.equal((await store.list()).length, 0);
        console.log('WeChat driver ready');
        return;
    }
    assert.ok(['swift', 'desktop', 'windows'].includes(mode));
    const swift = mode === 'swift';
    const command = swift ? ['swift', 'test', '--skip-build', '--filter', 'kotlinClientCanRejectSendReceiveAndReplay']
        : ['android/gradlew', '-p', 'android', '-P' + mode + 'Only', ':' + mode + ':test', '--tests',
            'com.memolight.desktop.pairing.DesktopSwiftInteropTest', '--rerun'];
    const host = spawn(command[0], command.slice(1), { stdio: ['ignore', 'inherit', 'inherit'], env: {
        ...process.env, MEMOLIGHT_ANDROID_INTEROP_DIR: root, MEMOLIGHT_ANDROID_INTEROP_PHOTO: file,
        MEMOLIGHT_ANDROID_INTEROP_CHANNEL: 'wechat', MEMOLIGHT_WINDOWS_INTEROP_MODE: 'wechat'
    } });
    const exited = new Promise(resolve => host.once('exit', resolve));
    let link;
    try {
        let code;
        for (let i = 0; i < 900 && host.exitCode === null; i++) {
            try {
                code = (await readFile(join(root, 'invitation'), 'utf8')).split('\n')[0];
                break;
            } catch (e) { if (e.code !== 'ENOENT') throw e; }
            await delay(100);
        }
        assert.ok(code, 'Desktop did not publish an invitation');
        // Only this test process sees the shifted clock. The desktop host runs independently.
        const skew = Number(process.env.MEMOLIGHT_WECHAT_SKEW_MS ?? 0);
        const now = Date.now;
        if (skew) Date.now = () => now() + skew;
        const ticket = invitations.forJoin(code);
        assert.ok(Object.values(networkInterfaces()).flat().some(item => item.address === ticket.address));
        const start = Date.now();
        if (swift) {
            const bad = await new Promise(resolve => {
                const wrong = new connection.Connection(api(), store, msg => {
                    if (msg.type === 'closed' || msg.type === 'confirm') resolve(msg.type);
                });
                wrong.connect({ ...ticket, fingerprint: randomBytes(32).toString('base64') });
            });
            assert.equal(bad, 'closed');
        }
        const results = [];
        let reviews = 0, approved = false, declined = false, busy = false;
        const gate = {};
        const files = [{ path: file, size: bytes.length, name: '光影 · 01.jpg' }];
        const send = (items, retry = false) => link.send({ type: 'offer', files: items, retry });
        const outcome = new Promise((resolve, reject) => {
            link = new connection.Connection(api(gate), store, message => {
                try {
                    if (process.env.TRACE_PHASES) console.log(message.type, message.label || '', message.total || '');
                    switch (message.type) {
                        case 'confirm': approved = true; link.send({ type: 'confirm' }); break;
                        case 'paired':
                            assert.ok(approved);
                            if (swift) gate.signal = join(root, 'offering');
                            send([...files, ...files]);
                            break;
                        case 'review':
                            reviews++;
                            link.send({ type: 'decide', requestId: message.requestId, accepted: message.total === 1 });
                            break;
                        case 'complete':
                            if (!message.summary) {
                                if (message.outgoing && swift && !busy) {
                                    assert.match(message.message, /正忙/);
                                    busy = true;
                                    send([...files, ...files], true);
                                } else if (message.outgoing) {
                                    assert.match(message.message, /拒绝/);
                                    declined = true;
                                    send(files);
                                }
                                return;
                            }
                            results.push([message.outgoing, message.summary.stored, message.summary.skipped]);
                            if (results.length === 2) send(files, true);
                            if (results.length === 4) resolve();
                            break;
                        case 'closed': reject(new Error(message.reason));
                    }
                } catch (error) { reject(error); }
            });
            link.connect(ticket);
        });
        const timer = setTimeout(() => link.close('Interop timeout'), 75000);
        try { await outcome; } finally { clearTimeout(timer); }
        assert.deepEqual(results, [[true, 1, 0], [false, 1, 0], [true, 0, 1], [false, 0, 1]]);
        assert.equal(reviews, swift ? 3 : 2);
        assert.ok(declined);
        assert.equal(busy, swift);
        const records = await store.list();
        assert.equal(records.length, 1);
        assert.equal(records[0].name, hash + (bytes[0] === 0x89 ? '.png' : '.jpeg'));
        assert.ok((await readFile(records[0].path)).equals(bytes));
        assert.equal(await exited, 0);
        console.log(mode, bytes.length, 'bytes, declined, bidirectional, replay verified in', Date.now() - start, 'ms');
    } finally {
        link?.close();
        if (host.exitCode === null) host.kill();
        await exited;
    }
}

const dir = await mkdtemp(join(tmpdir(), 'memolight-wechat-'));
try { await exercise(process.argv[2], dir); }
finally { await rm(dir, { recursive: true, force: true }); }
