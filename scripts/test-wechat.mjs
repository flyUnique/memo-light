// Run scripts/package-wechat.sh first. The Mini Program worker and desktop web page share one v3 session.
import assert from 'node:assert/strict';
import test from 'node:test';
import { createHash, randomUUID } from 'node:crypto';
import { readFile } from 'node:fs/promises';
import invitations from '../wechat/miniprogram/invitation.js';
import transport from '../wechat/miniprogram/workers/transport.js';
import transfer from '../wechat/miniprogram/workers/transfer.js';
import library from '../wechat/miniprogram/library.js';

const { codec, Frames } = transport;
const uuid = randomUUID();
const key = Buffer.alloc(32, 1).toString('base64');
const expiry = 1999999999;
const code = `memolight-wx:1:192.168.0.3:49999:memolight-backup:1:${uuid}:${key}:${key}:${expiry}`;
const now = expiry * 1000 - 90000;

test('alternative QR accepts a private address and a live native invitation only', () => {
    const parse = value => invitations.invitation(value, now);
    const ticket = parse(code);
    assert.equal(ticket.device, uuid.slice(0, 6).toUpperCase());
    assert.equal(ticket.port, 49999);
    for (const ip of ['10.23.45.67', '172.16.1.1', '172.31.255.10']) {
        assert.equal(parse(code.replace('192.168.0.3', ip)).address, ip);
    }
    for (const ip of ['8.8.8.8', 'localhost', '127.0.0.1', '100.64.0.3', '::1', '192.168.9.256',
        '192.168.1.010', '172.32.0.1', '169.254.1.4', '10.1.2.3/24', 'example.com']) {
        assert.throws(() => parse(code.replace('192.168.0.3', ip)));
    }
    for (const value of [code.slice(code.indexOf('memolight-backup:')), code + ':extra',
        code.replace('49999', '443'), code.replace('49999', '65536'), code.replace(uuid, 'bad'),
        code.replace(key, key.slice(1)), code.replace('backup:1', 'backup:2')]) assert.throws(() => parse(value));
    assert.throws(() => invitations.invitation(code, expiry * 1000));
    assert.throws(() => invitations.invitation(code, now - 100000));
});

test('v3 deframer handles arbitrary TLS boundaries, strict UTF-8, and both frame limits', async () => {
    const stream = new Frames();
    const frames = [], take = (kind, body) => frames.push([kind, ...body]);
    const packet = Uint8Array.of(1, 0, 0, 0, 1, 42, 2, 0, 0, 0, 2, 9, 8);
    for (const byte of packet) await stream.feed(Uint8Array.of(byte), take);
    await stream.feed(packet, take);
    assert.deepEqual(frames, [[1, 42], [2, 9, 8], [1, 42], [2, 9, 8]]);
    for (const bad of [[3, 0, 0, 0, 1], [1, 0, 0, 0, 0], [1, 0, 0, 64, 1], [2, 0, 1, 0, 1]]) {
        await assert.rejects(new Frames().feed(Uint8Array.from(bad), take));
    }
    const text = '相册 100% + 光影 🌄 / test';
    assert.equal(codec.decode(codec.encode(text)), text);
    assert.throws(() => codec.decode(Uint8Array.of(0xc0, 0x80)));
});

const image = await readFile(new URL('../Prototype/assets/lake.jpg', import.meta.url));
const photo = { digest: createHash('sha256').update(image).digest('hex'), byteCount: image.length, displayName: '../original.jpg' };

async function receiver({ inspect = async () => null, publish = async () => {} } = {}) {
    const writes = [], events = [];
    const context = { postMessage: e => events.push(e), close() {} };
    const socket = {
        readyState: 1, bufferedAmount: 0, close() {},
        send(bytes) { writes.push(JSON.parse(codec.decode(bytes.subarray(5)))); }
    };
    transfer({ context, socket, codec, maxBytes: 32 * 1024 * 1024, inspect, publish,
        storageMessage: '存储失败', startTimer: () => 1, cancelTimer() {} });
    const action = data => context.onmessage({ data });
    const peer = (name, data) => socket.onFrame(1, codec.encode(JSON.stringify({ [name]: data })));
    action({ type: 'connect', token: key });
    await peer('accepted', { version: 3 });
    await peer('ready', { requiresBatch: true });
    assert.equal(writes.length, 1);
    action({ type: 'confirm' });
    assert.deepEqual(writes[1], { ready: { requiresBatch: true, bodyWindow: 196608 } });
    await peer('offerBatch', { id: uuid, total: 1 });
    assert.equal(events.at(-1).type, 'review');
    assert.equal(writes.length, 2);
    action({ type: 'decide', requestId: events.at(-1).requestId, accepted: true });
    assert.equal(writes.at(-1).batchDecision.accepted, true);
    async function submit(descriptor) {
        await peer('commit', { id: uuid, photo: descriptor });
        for (let i = 0; i < image.length; i += 65536) await socket.onFrame(2, image.subarray(i, i + 65536));
        await peer('endBody', { id: uuid });
    }
    return { peer, submit, writes, events };
}

test('no committed receipt until the file store publishes valid original bytes', async () => {
    let release;
    const staged = new Promise(resolve => { release = resolve; });
    let checked = false;
    const { submit, writes } = await receiver({ publish: async (descriptor, format, bytes) => {
        assert.equal(format, 'jpeg');
        assert.ok(image.equals(bytes));
        checked = true;
        await staged;
    } });
    const result = submit(photo);
    await new Promise(resolve => setImmediate(resolve));
    assert.ok(checked);
    assert.equal(writes.length, 3);
    release();
    await result;
    assert.equal(writes.at(-1).committed.result, 'stored');
});

test('corruption, oversize, and failed publication cannot be counted as saved', async () => {
    const failed = await receiver({ publish: async () => { throw new Error('disk'); } });
    await failed.submit(photo);
    assert.equal(failed.writes.at(-1).itemError.failure.code, 'storage');
    const invalid = await receiver();
    await invalid.submit({ ...photo, digest: '0'.repeat(64) });
    assert.equal(invalid.writes.at(-1).itemError.failure.code, 'integrity');
    const oversized = await receiver();
    await oversized.peer('probe', { id: uuid, photo: { ...photo, byteCount: 32 * 1024 * 1024 + 1 } });
    assert.equal(oversized.writes.at(-1).itemError.failure.code, 'storage');
    const corrupt = await receiver({ inspect: async () => 'corruptBackup' });
    await corrupt.peer('probe', { id: uuid, photo });
    assert.equal(corrupt.writes.at(-1).itemError.failure.code, 'corruptBackup');
    const existing = await receiver({ inspect: async () => 'present' });
    await existing.peer('probe', { id: uuid, photo: { ...photo, displayName: 'renamed' } });
    assert.equal(existing.writes.at(-1).presence.result, 'alreadyPresent');
});

test('library never overwrites another copy, nor cleans a new session’s staging file', async () => {
    let existing = false, deleted = false, renamed = false;
    const store = new library.Library({
        stat({ path, success, fail }) {
            if (path.endsWith('.part') || (existing && path.endsWith('.jpeg'))) success({ stats: { size: 12 } });
            else fail({ errCode: 1300002 });
        },
        open({ flag, success }) { assert.equal(flag, 'wx'); success({ fd: 'test' }); },
        close({ success }) { success(); },
        rename() { renamed = true; },
        unlink({ success }) { deleted = true; success(); }
    }, '/private');
    const path = await store.perform(2, { action: 'stage', digest: photo.digest, format: 'jpeg' });
    assert.ok(path.startsWith('/private/memolight-v1/.incoming-'));
    await store.perform(1, { action: 'discard' });
    assert.equal(deleted, false);
    existing = true;
    await assert.rejects(store.perform(2, { action: 'publish', size: 12 }));
    assert.equal(renamed, false);
    await store.perform(2, { action: 'discard' });
    assert.ok(deleted);
});

let definition;
globalThis.Page = value => { definition = value; };
await import('../wechat/miniprogram/pages/backup/index.js');
delete globalThis.Page;
function newPage() {
    return { ...definition, data: { ...definition.data, ready: true }, setData(data) { Object.assign(this.data, data); } };
}

test('page requires explicit review and binds consent to the original request and deadline', t => {
    const page = newPage();
    const sent = [];
    page.link = { send: data => sent.push(data), close: () => sent.push('closed') };
    t.after(() => page.onUnload());
    page.setData({ phase: 'idle', files: [{ name: 'lake.jpg' }] });
    const until = Date.now() + 90000;
    const event = answer => ({ currentTarget: { dataset: { answer, request: page.data.requestKey } } });
    page.handle({ type: 'review', requestId: 1, total: 3, until });
    const decline = event('no');
    page.disconnect();
    page.endConnection(decline);
    page.manageConnection(decline);
    assert.equal(page.data.managing, true);
    page.decide(decline);
    assert.equal(sent.length, 0);
    page.review(decline);
    assert.equal(page.data.until, until);
    page.decide(decline);
    assert.deepEqual(sent, [{ type: 'decide', requestId: 1, accepted: false }]);
    page.handle({ type: 'complete', outgoing: false, message: '已拒绝本批' });
    assert.equal(page.data.files.length, 1);
    assert.equal(page.data.phase, 'idle');
    page.handle({ type: 'review', requestId: 2, total: 3, until });
    assert.equal(page.data.managing, false);
    page.manageConnection(decline);
    assert.equal(page.data.managing, false);
    page.manageConnection(event());
    page.endConnection(decline);
    page.review(decline);
    assert.equal(page.data.expanded, false);
    page.review(event());
    page.decide(decline);
    assert.equal(sent.length, 1);
    page.decide(event('yes'));
    assert.deepEqual(sent.at(-1), { type: 'decide', requestId: 2, accepted: true });
    page.setData({ phase: 'review', until: Date.now() - 1 });
    page.onShow();
    assert.equal(sent.at(-1), 'closed');
});

test('only pre-connect failures allow an unexpired retry and late callbacks cannot replace a new connection', t => {
    const page = newPage();
    page.library = { perform: async () => {} };
    let scan, socket;
    globalThis.wx = {
        scanCode: options => { scan = options; },
        createWorker: () => ({ onMessage() {}, postMessage() {}, terminate() {} }),
        getRandomValues: ({ success }) => success({ randomValues: new ArrayBuffer(48) }),
        base64ToArrayBuffer: () => new ArrayBuffer(32),
        createTCPSocket: () => socket = {
            onError(cb) { this.fail = cb; }, onConnect(cb) { this.open = cb; },
            onClose() {}, onMessage() {}, close() {}, connect() {}
        }
    };
    t.after(() => { page.onUnload(); delete globalThis.wx; });
    const live = code.replace(String(expiry), String(Math.floor(Date.now() / 1000) + 90));
    page.scan();
    scan.fail({ errMsg: 'cancel' });
    assert.equal(page.data.scanning, false);
    page.scan();
    scan.success({ result: live });
    assert.equal(page.data.scanning, false);
    assert.equal(page.data.phase, 'connecting');
    const old = socket;
    old.fail();
    assert.equal(page.data.canReconnect, true);
    assert.ok(!JSON.stringify(page.data).includes(key));
    page.reconnect();
    old.open();
    old.fail();
    assert.equal(page.data.phase, 'connecting');
    socket.open();
    socket.fail();
    assert.equal(page.data.canReconnect, false);
    assert.equal(page.ticket, null);
    page.join(live);
    socket.fail();
    page.ticket.expires = Date.now() - 1;
    page.reconnect();
    assert.match(page.data.note, /已失效/);
    assert.equal(page.data.canReconnect, false);
    page.join(live);
    page.disconnect();
    assert.match(page.data.note, /已取消配对/);
    assert.equal(page.ticket, null);
    page.scan();
    page.onUnload();
    scan.success({ result: live });
    assert.equal(page.data.phase, 'offline');
});

test('only a pinned host can confirm a clock-skewed app invitation before hello', () => {
    const expires = expiry * 1000;
    const id = uuid.toLowerCase();
    for (const delta of [300000, -300000]) {
        const ticket = invitations.forJoin(code, now + delta);
        assert.equal(ticket.id, id);
        assert.equal(ticket.expires, expires);
        assert.throws(() => invitations.forJoin(code, expires + 86400000));
        assert.throws(() => invitations.forJoin(code, expires - 86400000));
        for (const [name, fields] of [['invitationCurrent', {id, expiresAt: expiry}],
            ['invitationCurrent', {id: randomUUID(), expiresAt: expiry}],
            ['invitationCurrent', {id, expiresAt: expiry + 1}], ['expiredInvitation', {}], ['accepted', {version: 3}]]) {
            const writes = [], events = [];
            const context = { postMessage: e => events.push(e), close() {} };
            const socket = { readyState: 1, bufferedAmount: 0, close() {},
                send(bytes) { writes.push(JSON.parse(codec.decode(bytes.subarray(5)))); } };
            transfer({context, socket, codec, startTimer() {}, cancelTimer() {}});
            context.onmessage({data: {type: 'connect', token: ticket.token, verification: {id, expiresAt: expiry}}});
            assert.deepEqual(writes.splice(0), [{checkInvitation: {id, expiresAt: expiry, version: 3}}]);
            socket.onFrame(1, codec.encode(JSON.stringify({[name]: fields})));
            if (fields.id === id && fields.expiresAt === expiry) {
                assert.deepEqual(writes, [{hello: {version: 3, token: key}}]);
                assert.equal(events.length, 0);
            } else {
                assert.equal(writes.length, 0);
                assert.equal(events.at(-1).type, 'closed');
            }
        }
    }
});
