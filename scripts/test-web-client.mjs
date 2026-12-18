// Runs the exact embedded browser worker against a deterministic v3 peer. Node 22+, no dependencies.
import assert from 'node:assert/strict';
import { createHash, randomBytes, randomUUID } from 'node:crypto';
import { readFile } from 'node:fs/promises';
import test from 'node:test';
import { setImmediate as tick, setTimeout as delay } from 'node:timers/promises';
import { crc32 } from 'node:zlib';

const read = relative => readFile(new URL(relative, import.meta.url));
const benchmark = process.argv[2] === '--benchmark';
const pngBenchmark = process.argv[2] === '--benchmark-png';
const comparisonPage = pngBenchmark ? process.argv[4] : benchmark && process.argv[3];
const page = comparisonPage ? await readFile(comparisonPage, 'utf8')
    : (await read('../Sources/BackupLAN/Web/index.html')).toString();
const fixture = JSON.parse(await read('../Tests/Fixtures/Protocol/v3.json'));
const jpeg = await read('../Prototype/assets/lake.jpg');
const png = await read('../Prototype/assets/pairing.png');
const digest = bytes => createHash('sha256').update(bytes).digest('hex');
const descriptor = bytes => ({displayName: 'lake.jpg', byteCount: bytes.length, digest: digest(bytes)});
const script = page.split('<script>')[1].split('</script>')[0];
const { invitation, displayName, transferWorker } = new Function(
    script.replace('startPage();', 'return { invitation, displayName, transferWorker };')
)();

function frame(message) {
    const bytes = Buffer.isBuffer(message);
    const payload = bytes ? message : Buffer.from(JSON.stringify(message));
    const header = Buffer.alloc(5);
    header[0] = bytes ? 2 : 1;
    header.writeUInt32BE(payload.length, 1);
    return Buffer.concat([header, payload]);
}

function session(clock, bodyWindow) {
    const events = [], writes = [];
    let socket, stopped = false;
    class Socket {
        static OPEN = 1;
        constructor(url) {
            assert.equal(url, 'wss://192.168.1.2:8080/session');
            this.readyState = Socket.OPEN;
            this.bufferedAmount = 0;
            socket = this;
        }
        send(packet) {
            const data = Buffer.from(packet);
            assert.equal(data.readUInt32BE(1), data.length - 5);
            if (data[0] === 2) {
                assert.ok(data.length <= 65536 + 5);
                writes.push(data.subarray(5));
            } else {
                assert.equal(data[0], 1);
                writes.push(JSON.parse(data.subarray(5)));
            }
        }
        close() { this.readyState = 3; }
    }
    const self = { postMessage: value => events.push(value), close: () => { stopped = true; } };
    const action = (type, fields) => self.onmessage({ data: {
        type, ...(type === 'decide' ? {requestId: events.at(-1).requestId} : {}), ...fields
    } });
    const peer = (...messages) => {
        assert.ok(!stopped);
        const bytes = Buffer.concat(messages.map(frame));
        socket.onmessage({ data: bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.length) });
    };
    const take = name => {
        const value = writes.shift();
        assert.ok(value && Object.hasOwn(value, name), 'Expected ' + name);
        return value[name];
    };
    const next = async name => {
        for (let i = 0; i < 100 && !writes.length; ++i) await tick();
        return take(name);
    };
    new Function('self', 'WebSocket', 'setTimeout', 'clearTimeout', '(' + transferWorker.toString() + ')()')(
        self, Socket, clock?.setTimeout ?? ((...args) => setTimeout(...args).unref()), clock?.clearTimeout ?? clearTimeout
    );
    action('connect', {host: '192.168.1.2:8080', token: fixture.messages[0].hello.token});
    socket.onopen();
    assert.deepEqual(writes.shift(), fixture.messages[0]);
    peer(fixture.messages[1], {ready: {requiresBatch: true, commitWindow: 4, bodyWindow}});
    assert.equal(events.at(-1).type, 'confirm');
    assert.equal(writes.length, 0);
    action('confirm');
    assert.deepEqual(writes.shift(), comparisonPage ? fixture.messages[2] : {ready: {requiresBatch: true, bodyWindow: 196608}});
    assert.equal(events.at(-1).type, 'paired');
    function begin(files, retry = false) {
        action('offer', {files, retry});
        peer({batchDecision: {id: take('offerBatch').id, accepted: true}});
    }
    function accept(total) {
        const id = randomUUID();
        peer({offerBatch: {id, total}});
        action('decide', {accepted: true});
        assert.deepEqual(take('batchDecision'), {id, accepted: true});
    }
    async function finish() {
        const {id} = await next('finishBatch');
        peer({batchFinished: {id}});
        assert.equal(events.at(-1).type, 'complete');
        return events.at(-1).summary;
    }
    return { action, peer, events, writes, take, next, begin, accept, finish, socket };
}

// Measure one PNG per process so peak RSS stays independent of the upload benchmark.
if (pngBenchmark) {
    assert.ok(process.argv[3], 'Expected --benchmark-png sample.png [previous.html]');
    const bytes = await readFile(process.argv[3]);
    const photo = {...descriptor(bytes), displayName: 'sample.png'};
    const {accept, action, events, peer, take} = session();
    accept(1);
    peer({probe: {id: randomUUID(), photo}});
    assert.equal(take('presence').result, 'missing');
    const id = randomUUID();
    const start = performance.now();
    peer({commit: {id, photo}});
    for (let i = 0; i < bytes.length; i += 65536) peer(bytes.subarray(i, i + 65536));
    const received = performance.now();
    peer({endBody: {id}});
    const verified = performance.now();
    const event = events.at(-1);
    assert.equal(event.type, 'download');
    assert.equal(event.blob.type, 'image/png');
    assert.equal(event.blob.size, bytes.length);
    action('published', {id});
    assert.equal(take('committed').result, 'stored');
    peer({finishBatch: {id: randomUUID(), failed: 0}});
    take('batchFinished');
    const ms = performance.now() - start;
    assert.equal(events.at(-1).summary.stored, 1);
    const peakMiB = process.resourceUsage().maxRSS / 1024;
    assert.ok(Buffer.from(await event.blob.arrayBuffer()).equals(bytes));
    console.log(JSON.stringify({ms, receiveMs: received - start, verifyBlobMs: verified - received, peakMiB}));
    process.exit(0);
}

// Run once per process, alternating --benchmark [previous.html] with --benchmark.
// This isolates the worker with an in-memory peer, excluding network, DOM and disk.
if (benchmark) {
    const {action, events, socket, writes, peer} = session();
    const send = socket.send.bind(socket);
    const segment = Buffer.alloc(65536);
    segment.set([0xff, 0xe8, 0xff, 0xfe]); // APP8 length includes its own length field.
    const large = Buffer.concat([jpeg.subarray(0, 2), ...Array(256).fill(segment), jpeg.subarray(2)]);
    const small = await read('../Prototype/assets/hills.jpg');
    async function measure(source, count, retry = false) {
        const file = new File([source], 'photo.jpg');
        const expected = digest(source);
        let reads = 0, bytes = 0;
        file.slice = (start, end) => { reads++; return Blob.prototype.slice.call(file, start, end); };
        file.arrayBuffer = () => { reads++; return Blob.prototype.arrayBuffer.call(file); };
        events.length = 0;
        const start = performance.now();
        await new Promise((resolve, reject) => {
            const deadline = setTimeout(() => reject(new Error('Incomplete benchmark')), 10000);
            socket.send = packet => {
                send(packet);
                const message = writes.shift();
                if (Buffer.isBuffer(message)) {
                    const offset = bytes % source.length;
                    assert.ok(message.equals(source.subarray(offset, offset + message.length)));
                    bytes += message.length;
                    return;
                }
                queueMicrotask(() => {
                    const [[kind, {id, photo, failed}]] = Object.entries(message);
                    switch (kind) {
                        case 'offerBatch': return peer({batchDecision: {id, accepted: true}});
                        case 'probe':
                            assert.equal(photo.digest, expected);
                            return peer({presence: {id, result: retry ? 'alreadyPresent' : 'missing'}});
                        case 'commit': return assert.equal(photo.digest, expected);
                        case 'endBody': return peer({committed: {id, result: 'stored'}});
                        case 'finishBatch':
                            assert.equal(failed, 0);
                            peer({batchFinished: {id}});
                            clearTimeout(deadline);
                            return resolve();
                        default: assert.fail('Unexpected frame ' + kind);
                    }
                });
            };
            action('offer', {files: Array(count).fill(file), retry});
        });
        const ms = +(performance.now() - start).toFixed(2);
        assert.equal(bytes, retry ? 0 : count * source.length);
        assert.equal(events.at(-1).type, 'complete');
        return {ms, reads, progress: events.filter(e => e.type === 'progress').length};
    }
    await measure(small, 20);
    await measure(large.subarray(0, 4 * 1024 * 1024), 1);
    const report = {large: await measure(large, 1), retry: await measure(large, 1, true)};
    if (!process.env.MEMOLIGHT_WEB_LARGE_ONLY) report.group = await measure(small, 200);
    report.peakMiB = +(process.resourceUsage().maxRSS / 1024).toFixed(1);
    console.log(JSON.stringify(report));
    process.exit(0);
}

test('only canonical fragment credentials are accepted and output names cannot select paths or executable types', () => {
    const token = randomBytes(32), pin = randomBytes(32).toString('hex');
    const link = '#' + fixture.messages[3].offerBatch.id + '.' + token.toString('base64url') + '.' + pin;
    assert.equal(invitation(link).token, token.toString('base64'));
    assert.equal(invitation(link).peer, '设备 001122');
    for (const bad of ['', link.slice(1), link + '.', link.slice(0, -1), link.replace('.', '/')]) {
        assert.equal(invitation(bad), null);
    }
    assert.equal(displayName('../../folder\\image.exe', 'jpeg'), 'image.jpg');
    assert.equal(displayName('name\u202e.png', 'png'), 'name_.png');
});

test('decline and simultaneous offers are retryable; each SHA-256 matches Node across padding and chunk boundaries', async () => {
    const { action, peer, take, next, events, writes } = session();
    const lengths = [1, 55, 56, 63, 64, 65, 65535, 65536, 65537];
    const files = lengths.map(n => new File([jpeg.subarray(0, n)], 'sample.jpg'));
    action('offer', {files});
    const collision = {id: randomUUID(), total: 1};
    const offered = take('offerBatch');
    peer({offerBatch: collision});
    assert.equal(take('batchBusy').id, collision.id);
    peer({batchBusy: {id: offered.id}});
    assert.ok(events.at(-1).warning);
    assert.equal(events.at(-1).summary, null);
    action('offer', {files});
    peer({batchDecision: {id: take('offerBatch').id, accepted: false}});
    assert.equal(events.at(-1).summary, null);
    assert.equal(events.at(-1).requiresReview, true);
    assert.equal(writes.length, 0);
    action('offer', {files});
    peer({batchDecision: {id: take('offerBatch').id, accepted: true}});
    for (const length of lengths) {
        const {id, photo} = await next('probe');
        assert.equal(photo.digest, digest(jpeg.subarray(0, length)));
        peer({presence: {id, result: 'alreadyPresent'}});
    }
    const finish = await next('finishBatch');
    assert.equal(finish.failed, 0);
    peer({batchFinished: {id: finish.id}}, {offerBatch: collision});
    assert.equal(events.at(-1).type, 'review');
    action('decide', {accepted: false});
    assert.deepEqual(take('batchDecision'), {id: collision.id, accepted: false});
    assert.equal(events.at(-1).summary, null);
});

test('multichunk upload waits for the host receipt and never silently skips local failures', async () => {
    const { action, peer, take, next, writes } = session();
    action('offer', {files: [new File([jpeg], 'lake.jpg'), new File([], 'empty.jpg')]});
    peer({batchDecision: {id: take('offerBatch').id, accepted: true}});
    const probe = await next('probe');
    assert.deepEqual(probe.photo, descriptor(jpeg));
    peer({presence: {id: probe.id, result: 'missing'}});
    const {id} = await next('commit');
    for (let i = 0; i < 100 && !writes.at(-1)?.endBody; ++i) await tick();
    const bytes = [];
    while (Buffer.isBuffer(writes[0])) bytes.push(writes.shift());
    assert.deepEqual(Buffer.concat(bytes), jpeg);
    assert.equal(take('endBody').id, id);
    assert.equal(writes.length, 0);
    peer({committed: {id, result: 'stored'}});
    assert.equal((await next('finishBatch')).failed, 1);
});

test('a delayed consent cannot authorize the next offer, even with a reused wire ID', () => {
    const { action, peer, events, take, writes } = session();
    const offerBatch = {id: randomUUID(), total: 1};
    peer({offerBatch});
    const first = events.at(-1);
    action('decide', {accepted: false});
    assert.equal(take('batchDecision').accepted, false);
    peer({offerBatch});
    assert.notEqual(first.requestId, events.at(-1).requestId);
    action('decide', {accepted: true, requestId: first.requestId});
    action('decide', {accepted: true, requestId: undefined});
    assert.equal(writes.length, 0);
    action('decide', {accepted: true});
    assert.equal(take('batchDecision').accepted, true);
});

test('native grouped frames, binary download, save acknowledgment, duplicate detection and clearing', async () => {
    const { action, peer, events, take, writes } = session();
    const id = randomUUID();
    peer({offerBatch: {id, total: 3}});
    assert.equal(writes.length, 0);
    action('decide', {accepted: true});
    assert.deepEqual(take('batchDecision'), {id, accepted: true});
    peer(...[jpeg, png].map(bytes => ({probe: {id: randomUUID(), photo: descriptor(bytes)}})));
    assert.equal(take('presence').result, 'missing');
    assert.equal(take('presence').result, 'missing');
    for (const bytes of [jpeg, png]) {
        const id = randomUUID();
        const chunks = [bytes.subarray(0, 1)];
        for (let start = 1; start < bytes.length; start += 65536) chunks.push(bytes.subarray(start, start + 65536));
        peer({commit: {id, photo: descriptor(bytes)}}, ...chunks, {endBody: {id}});
        assert.equal(writes.length, 0);
        const file = events.at(-1);
        assert.equal(file.type, 'download');
        assert.deepEqual(Buffer.from(await file.blob.arrayBuffer()), bytes);
        action('published', {id});
        assert.deepEqual(take('committed'), {id, result: 'stored'});
    }
    const duplicate = {id: randomUUID(), photo: {...descriptor(jpeg), displayName: 'renamed.jpg'}};
    peer({probe: duplicate}, {finishBatch: {id, failed: 0}});
    assert.equal(take('presence').result, 'alreadyPresent');
    assert.equal(take('batchFinished').id, id);
    assert.deepEqual(events.at(-1).summary, {
        total: 3, stored: 2, skipped: 1, failed: 0, outgoing: false, interrupted: false,
        reasons: [], failedIndices: [], unreadIndices: [],
    });
    const progress = events.filter(e => e.type === 'progress');
    assert.equal(progress[0].done, 0);
    assert.equal(progress.at(-1).done, 3);
    assert.equal(progress.at(-1).value, 1);
    assert.ok(progress.every(e => e.outgoing === false && e.current <= 3 && e.total === 3));
    action('clear');
    peer({offerBatch: {id, total: 1}});
    action('decide', {accepted: true});
    take('batchDecision');
    peer({probe: duplicate});
    assert.equal(take('presence').result, 'missing');
});

test('oversize, corrupt, invalid format, incomplete and aborted originals are never published', () => {
    const { action, peer, take, events } = session();
    const id = randomUUID();
    peer({offerBatch: {id, total: 5}});
    action('decide', {accepted: true});
    take('batchDecision');
    peer({probe: {id, photo: fixture.messages[4].commit.photo}});
    assert.equal(take('itemError').failure.code, 'storage');
    for (const [bytes, photo, error] of [
        [png, {...descriptor(png), digest: digest(jpeg)}, 'integrity'],
        [png.subarray(0, -1), descriptor(png.subarray(0, -1)), 'unsupportedFormat'],
        [png.subarray(0, -1), descriptor(png), 'integrity'],
    ]) {
        peer({commit: {id, photo}}, bytes, {endBody: {id}});
        assert.equal(take('itemError').failure.code, error);
    }
    peer({commit: {id, photo: descriptor(png)}}, {abortBody: {id}});
    assert.equal(take('itemError').failure.code, 'sourceUnavailable');
    peer({finishBatch: {id, failed: 5}});
    assert.equal(take('batchFinished').id, id);
    assert.ok(!events.some(e => e.type === 'download'));
    assert.equal(events.at(-1).summary.failed, 5);
    assert.equal(events.at(-1).summary.reasons.length, 4);
    assert.deepEqual(events.at(-1).summary.failedIndices, []);
});

test('cache budget spans batches and accepts only verified duplicates once full', () => {
    const { action, peer, take, events, accept } = session();
    const id = randomUUID();
    accept(1);
    const photo = descriptor(png);
    peer({commit: {id, photo}}, png, {endBody: {id}});
    action('published', {id});
    take('committed');
    peer({finishBatch: {id, failed: 0}});
    take('batchFinished');
    accept(3);
    const large = {...descriptor(jpeg), byteCount: 128 * 1024 * 1024 - png.length};
    peer({probe: {id, photo: large}});
    assert.equal(take('presence').result, 'missing');
    peer({probe: {id, photo: {...large, byteCount: large.byteCount + 1}}});
    assert.equal(take('itemError').failure.code, 'storage');
    const corrupt = Buffer.from(png);
    corrupt[10] ^= 1;
    peer({commit: {id, photo}}, corrupt, {endBody: {id}});
    assert.equal(take('itemError').failure.code, 'integrity');
    peer({commit: {id, photo}}, png, {endBody: {id}});
    assert.equal(take('committed').result, 'alreadyPresent');
    assert.equal(events.filter(e => e.type === 'download').length, 1);
    peer({finishBatch: {id, failed: 2}});
    take('batchFinished');
});

test('a short source read during upload issues an abort and still completes the batch', async () => {
    const { action, peer, take, next } = session();
    let first = true;
    const source = {name: 'source.png', size: png.length, slice() {
        const file = new Blob(first ? [png] : []);
        first = false;
        return file;
    }};
    action('offer', {files: [source]});
    peer({batchDecision: {id: take('offerBatch').id, accepted: true}});
    peer({presence: {id: (await next('probe')).id, result: 'missing'}});
    const {id} = await next('commit');
    assert.equal((await next('abortBody')).id, id);
    peer({itemError: {id, failure: {code: 'sourceUnavailable'}}});
    const finish = await next('finishBatch');
    assert.equal(finish.failed, 1);
    peer({batchFinished: {id: finish.id}});
});

test('a transfer before acceptance and a mismatched receipt both close the connection', () => {
    const first = session();
    first.peer({offerBatch: {id: randomUUID(), total: 1}});
    first.peer({probe: {id: randomUUID(), photo: descriptor(jpeg)}});
    assert.equal(first.events.at(-1).type, 'closed');
    const second = session();
    second.action('offer', {files: [new File([jpeg], 'x.jpg')]});
    second.peer({batchDecision: {id: randomUUID(), accepted: true}});
    assert.equal(second.events.at(-1).type, 'closed');
});

test('mixed local and remote failures preserve source positions and merge identical reasons', async () => {
    const { begin, finish, next, peer, events } = session();
    const file = new File([png], 'x.png');
    begin([new File([], 'empty.jpg'), file, file, file]);
    for (let i = 0; i < 2; i++) {
        peer({itemError: {id: (await next('probe')).id, failure: {code: 'storage'}}});
    }
    peer({presence: {id: (await next('probe')).id, result: 'alreadyPresent'}});
    const summary = await finish();
    assert.deepEqual(summary.failedIndices, [1, 2, 3]);
    assert.deepEqual(summary.unreadIndices, [1]);
    assert.equal(events.at(-1).requiresReview, true);
    assert.equal(summary.reasons.length, 2);
    assert.equal(summary.skipped, 1);
    assert.equal(summary.failed, 3);
    const progress = events.filter(e => e.type === 'progress');
    assert.equal(progress[0].done, 0);
    assert.equal(progress.at(-1).done, 4);
    assert.equal(progress.at(-1).value, 1);
    assert.ok(progress.every(e => e.outgoing === true && e.current <= 4 && e.total === 4));
});

test('retry checks the original length and digest before probing a replacement; new selections may differ', async () => {
    const { begin, finish, next, peer } = session();
    const original = new File([png], 'x.png');
    const changed = new File([Buffer.alloc(png.length)], 'x.png');
    begin([original]);
    peer({presence: {id: (await next('probe')).id, result: 'alreadyPresent'}});
    await finish();
    for (const other of [changed, new File([jpeg], 'x.png')]) {
        begin([other], true);
        const summary = await finish();
        assert.equal(summary.failed, 1);
        assert.deepEqual(summary.failedIndices, [1]);
        assert.deepEqual(summary.unreadIndices, []);
        assert.match(summary.reasons[0], /原件已变化/);
    }
    begin([changed]);
    peer({presence: {id: (await next('probe')).id, result: 'alreadyPresent'}});
    assert.equal((await finish()).skipped, 1);
});

test('a final acknowledgment and immediate return offer preserve result order and independent counts', async () => {
    const { begin, action, peer, take, next, finish: finishSending, events } = session();
    const files = [new File([jpeg], 'photo.jpg')];
    begin(files);
    peer({presence: {id: (await next('probe')).id, result: 'alreadyPresent'}});
    const finish = await next('finishBatch');
    const id = randomUUID();
    peer({batchFinished: {id: finish.id}}, {offerBatch: {id, total: 2}});
    const [sent, review] = events.slice(-2);
    assert.equal(sent.type, 'complete');
    assert.equal(sent.summary.skipped, 1);
    assert.equal(review.type, 'review');
    assert.equal(review.total, 2);
    action('decide', {accepted: true});
    assert.deepEqual(take('batchDecision'), {id, accepted: true});
    peer({finishBatch: {id, failed: 2}});
    assert.equal(take('batchFinished').id, id);
    assert.equal(events.at(-1).summary.failed, 2);
    assert.equal(events.at(-1).summary.skipped, 0);
    assert.deepEqual(events.at(-1).summary.failedIndices, []);
    begin(files, true);
    const probe = await next('probe');
    assert.equal(probe.photo.digest, digest(jpeg));
    peer({presence: {id: probe.id, result: 'alreadyPresent'}});
    assert.equal((await finishSending()).skipped, 1);
});

test('a small original is read once, and a large original uses bounded reads and exact v3 byte frames', async () => {
    for (const bytes of [jpeg, Buffer.concat([jpeg, jpeg, jpeg, jpeg])]) {
        const { begin, finish, next, peer, events, writes } = session();
        const file = new File([bytes], 'test.jpg');
        const reads = [];
        file.slice = (start, end) => {
            reads.push(end - start);
            return Blob.prototype.slice.call(file, start, end);
        };
        file.arrayBuffer = () => {
            reads.push(bytes.length);
            return Blob.prototype.arrayBuffer.call(file);
        };
        begin([file]);
        const probe = await next('probe');
        assert.equal(probe.photo.digest, digest(bytes));
        peer({presence: {id: probe.id, result: 'missing'}});
        const {id} = await next('commit');
        for (let i = 0; i < 100 && !writes.at(-1)?.endBody; ++i) await tick();
        const parts = writes.splice(0, writes.length - 1);
        assert.equal(parts.length, Math.ceil(bytes.length / 65536));
        assert.deepEqual(Buffer.concat(parts), bytes);
        assert.equal((await next('endBody')).id, id);
        peer({committed: {id, result: 'stored'}});
        assert.equal((await finish()).stored, 1);
        const cap = 256 * 1024;
        assert.equal(reads.length, bytes.length <= cap ? 1 : 2 * Math.ceil(bytes.length / cap));
        assert.ok(reads.every(n => n > 0 && n <= cap));
        const progress = events.filter(e => e.type === 'progress');
        assert.equal(progress[0].value, 0);
        assert.equal(progress.at(-1).value, 1);
        assert.equal(progress.at(-1).done, 1);
        for (const label of ['正在校验原件', '正在发送']) {
            const stage = progress.filter(e => e.label === label);
            assert.equal(stage.at(-1).bytes, bytes.length);
            assert.ok(stage.every(e => e.size === bytes.length && e.bytes <= e.size));
        }
        if (bytes.length > cap) {
            const sending = progress.filter(e => e.label === '正在发送');
            assert.equal(sending[0].value, .25 + .75 * (65536 / bytes.length));
            assert.equal(sending.at(-1).value, 1);
            assert.equal(sending.at(-1).done, 0);
        }
    }
});

test('backpressure pauses body writes and a user abort prevents further reads or receipts', async () => {
    const { begin, next, peer, action, socket, events, writes } = session();
    begin([new File([jpeg], 'queued.jpg')]);
    const {id} = await next('probe');
    socket.bufferedAmount = 513 * 1024;
    peer({presence: {id, result: 'missing'}});
    await next('commit');
    assert.equal(writes.length, 0);
    action('close');
    const event = events.at(-1);
    socket.bufferedAmount = 0;
    await delay(20);
    assert.equal(writes.length, 0);
    assert.equal(events.at(-1), event);
    assert.ok(event.summary.interrupted);
    assert.equal(event.summary.stored + event.summary.skipped + event.summary.failed, 0);
});

test('disconnect during an outgoing transfer counts only terminal items', async () => {
    const { begin, next, peer, socket, events } = session();
    const file = new File([png], 'x.png');
    begin([file, file, file]);
    peer({presence: {id: (await next('probe')).id, result: 'alreadyPresent'}});
    await next('probe');
    socket.onclose();
    assert.deepEqual(events.at(-1).summary, {
        total: 3, stored: 0, skipped: 1, failed: 0, outgoing: true, interrupted: true,
        reasons: [], failedIndices: [], unreadIndices: [3],
    });
});

test('disconnect during reception preserves published downloads but excludes the partial body', () => {
    const { action, peer, socket, events } = session();
    const id = randomUUID();
    peer({offerBatch: {id, total: 2}});
    action('decide', {accepted: true});
    peer({commit: {id, photo: descriptor(png)}}, png, {endBody: {id}});
    action('published', {id});
    const big = Buffer.concat([jpeg, jpeg]);
    peer({commit: {id, photo: descriptor(big)}}, big.subarray(0, 65536));
    assert.equal(events.at(-1).bytes, 65536);
    assert.equal(events.at(-1).size, big.length);
    socket.onclose();
    assert.deepEqual(events.at(-1).summary, {
        total: 2, stored: 1, skipped: 0, failed: 0, outgoing: false, interrupted: true,
        reasons: [], failedIndices: [], unreadIndices: [],
    });
});

test('failed download publication does not claim storage or prevent the next item', () => {
    const { action, peer, take, events } = session();
    const id = randomUUID();
    const photo = descriptor(png);
    peer({offerBatch: {id, total: 2}});
    action('decide', {accepted: true});
    take('batchDecision');
    peer({commit: {id, photo}}, png, {endBody: {id}});
    action('publishFailed', {id});
    assert.equal(take('itemError').failure.code, 'storage');
    const next = randomUUID();
    peer({probe: {id: next, photo}});
    assert.equal(take('presence').result, 'missing');
    peer({commit: {id: next, photo}}, png, {endBody: {id: next}});
    action('published', {id: next});
    assert.equal(take('committed').result, 'stored');
    peer({finishBatch: {id, failed: 1}});
    take('batchFinished');
    assert.equal(events.at(-1).summary.failed, 1);
    assert.equal(events.at(-1).summary.stored, 1);
});

test('500 distinct PNGs fill the cache, renamed duplicates still resolve and clearing restores capacity', () => {
    const { action, peer, take, events, accept } = session();
    accept(500);
    let last;
    for (let i = 0; i < 500; i++) {
        // Vary the length to exercise all eight CRC tails against Node's independent checksum.
        const text = Buffer.from('id\0' + String(i).padStart(3 + i % 8, '0'));
        const chunk = Buffer.alloc(12 + text.length);
        chunk.writeUInt32BE(text.length);
        chunk.write('tEXt', 4);
        text.copy(chunk, 8);
        chunk.writeUInt32BE(crc32(chunk.subarray(4, -4)), chunk.length - 4);
        const bytes = Buffer.concat([png.subarray(0, -12), chunk, png.subarray(-12)]);
        last = descriptor(bytes);
        const id = randomUUID();
        peer({commit: {id, photo: last}}, bytes, {endBody: {id}});
        assert.equal(events.at(-1).format, 'png');
        action('published', {id});
        assert.deepEqual(take('committed'), {id, result: 'stored'});
    }
    peer({finishBatch: {id: randomUUID(), failed: 0}});
    take('batchFinished');
    assert.equal(events.at(-1).summary.stored, 500);
    accept(2);
    peer({probe: {id: randomUUID(), photo: {...last, displayName: 'renamed.png'}}},
         {probe: {id: randomUUID(), photo: descriptor(png)}},
         {finishBatch: {id: randomUUID(), failed: 1}});
    assert.equal(take('presence').result, 'alreadyPresent');
    assert.equal(take('itemError').failure.code, 'storage');
    take('batchFinished');
    assert.equal(events.at(-1).summary.skipped, 1);
    action('clear');
    accept(1);
    peer({probe: {id: randomUUID(), photo: last}});
    assert.equal(take('presence').result, 'missing');
});

test('HEIC identification follows container contents, rejects truncated boxes and movie tracks', async () => {
    const { accept, peer, events, action, take } = session();
    const heic = await read('../desktop/src/test/resources/storage/lake-heic-test.heic');
    const movie = Buffer.concat([heic, Buffer.from('000000086d6f6f76', 'hex')]);
    accept(3);
    for (const bytes of [heic.subarray(0, -1), movie]) {
        const id = randomUUID();
        peer({commit: {id, photo: descriptor(bytes)}}, bytes, {endBody: {id}});
        assert.equal(take('itemError').failure.code, 'unsupportedFormat');
    }
    const id = randomUUID();
    peer({commit: {id, photo: descriptor(heic)}}, heic, {endBody: {id}});
    assert.equal(events.at(-1).blob.type, 'image/heic');
    assert.deepEqual(Buffer.from(await events.at(-1).blob.arrayBuffer()), heic);
    action('published', {id});
    assert.equal(take('committed').result, 'stored');
    peer({finishBatch: {id: randomUUID(), failed: 2}});
    take('batchFinished');
    assert.equal(events.at(-1).summary.stored, 1);
    assert.equal(events.at(-1).summary.reasons.length, 1);
});

test('long selection preserves one-based failures through refusal, retry and recovery', async () => {
    const { begin, next, finish, action, peer, take, events } = session();
    const file = new File([png], 'photo.png');
    const empty = new File([], 'missing.png');
    const unread = [1, 20, 21, 128, 257];
    const files = Array(257).fill(file);
    for (const item of unread) files[item - 1] = empty;
    begin(files);
    for (let i = 1; i <= files.length; ++i) {
        if (unread.includes(i)) continue;
        const {id} = await next('probe');
        if (i === 256) peer({itemError: {id, failure: {code: 'storage'}}});
        else peer({presence: {id, result: 'alreadyPresent'}});
    }
    const first = await finish();
    assert.deepEqual(first.failedIndices, [1, 20, 21, 128, 256, 257]);
    assert.deepEqual(first.unreadIndices, unread);
    assert.equal(first.skipped, 251);
    action('offer', {files, retry: true});
    peer({batchDecision: {id: take('offerBatch').id, accepted: false}});
    assert.equal(events.at(-1).requiresReview, true);
    assert.equal(events.at(-1).summary, null);
    files.fill(file);
    files[255] = new File([Buffer.alloc(png.length)], 'photo.png');
    begin(files, true);
    for (let i = 0; i < 256; ++i) {
        const {id, photo} = await next('probe');
        assert.equal(photo.digest, digest(png));
        peer({presence: {id, result: 'alreadyPresent'}});
    }
    const retry = await finish();
    assert.deepEqual(retry.failedIndices, [256]);
    assert.equal(retry.skipped, 256);
    assert.equal(events.at(-1).requiresReview, false);
    assert.deepEqual(first.unreadIndices, unread);
});

test('late, overlapping and out-of-order frames do not complete an unverified item', () => {
    const id = randomUUID();
    const commit = {commit: {id, photo: descriptor(png)}};
    for (const sequence of [
        [png],
        [commit, png, {endBody: {id: randomUUID()}}],
        [commit, png, {finishBatch: {id, failed: 0}}],
        [commit, png, {endBody: {id}}, {finishBatch: {id, failed: 0}}],
        [commit, png, Buffer.of(0)],
        [commit, commit],
        [{finishBatch: {id, failed: 0}}],
    ]) {
        const { accept, peer, events, writes } = session();
        accept(1);
        peer(...sequence);
        assert.equal(events.at(-1).type, 'closed');
        assert.equal(events.at(-1).summary.stored, 0);
        assert.equal(writes.length, 0);
    }
});

test('closing on expired decisions, body or receipt waits preserves only completed items', async () => {
    const timers = new Map();
    const clock = {
        setTimeout(fn, ms) { timers.set(fn, ms); return fn; },
        clearTimeout(fn) { timers.delete(fn); },
    };
    function expire(client, ms) {
        assert.deepEqual([...timers.values()], [ms]);
        timers.keys().next().value();
        assert.equal(timers.size, 0);
        assert.equal(client.events.at(-1).type, 'closed');
        assert.equal(client.writes.length, 0);
        return client.events.at(-1).summary;
    }
    const id = randomUUID();
    const files = [new File([png], 'x.png')];
    const incoming = session(clock);
    incoming.peer({offerBatch: {id, total: 1}});
    assert.equal(expire(incoming, 90000), null);
    incoming.action('decide', {accepted: true});
    assert.equal(incoming.writes.length, 0);
    const waiting = session(clock);
    waiting.action('offer', {files});
    waiting.take('offerBatch');
    assert.equal(expire(waiting, 100000), null);
    const partial = session(clock);
    partial.accept(1);
    partial.peer({commit: {id, photo: descriptor(png)}}, png.subarray(0, 1));
    assert.equal(expire(partial, 30000).stored, 0);
    const sending = session(clock);
    sending.begin([...files, ...files]);
    sending.peer({presence: {id: (await sending.next('probe')).id, result: 'alreadyPresent'}});
    await sending.next('probe');
    const summary = expire(sending, 30000);
    assert.equal(summary.interrupted, true);
    assert.equal(summary.skipped, 1);
    assert.equal(summary.failed, 0);
});

test('malformed errors and mismatched probe or commit results cannot count as receipts', async () => {
    const failure = {code: 'storage'};
    for (const [kind, fields] of [
        ['itemError', {result: 'stored'}],
        ['itemError', {failure: {code: ''}}],
        ['itemError', {failure, result: 'alreadyPresent'}],
        ['presence', {result: 'stored'}],
        ['presence', {result: 'alreadyPresent', failure}],
        ['committed', {result: 'missing'}],
        ['committed', {result: 'stored', failure}],
    ]) {
        const { begin, next, peer, events, writes } = session();
        begin([new File([png], 'x.png')]);
        let {id} = await next('probe');
        if (kind === 'committed') {
            peer({presence: {id, result: 'missing'}});
            id = (await next('commit')).id;
            assert.deepEqual(writes.shift(), png);
            assert.equal((await next('endBody')).id, id);
        }
        peer({[kind]: {id, ...fields}});
        await tick();
        const {type, summary} = events.at(-1);
        assert.equal(type, 'closed');
        assert.equal(summary.stored + summary.failed + summary.skipped, 0);
        assert.equal(writes.length, 0);
    }
});

test('a PNG with a matching SHA-256 but a broken IDAT checksum is not downloadable', () => {
    const { accept, peer, take, events } = session();
    const bytes = Buffer.from(png);
    const offset = bytes.indexOf('IDAT');
    assert.ok(offset > 0);
    bytes[offset + 5] ^= 1;
    const id = randomUUID();
    accept(1);
    peer({commit: {id, photo: descriptor(bytes)}}, bytes, {endBody: {id}});
    assert.ok(!events.some(e => e.type === 'download'));
    assert.equal(take('itemError').failure.code, 'unsupportedFormat');
});

test('mixed incoming batch distinguishes local failures, duplicate content and missing source files', () => {
    const { accept, peer, take, events, action } = session();
    accept(4);
    const id = randomUUID();
    const photo = descriptor(png);
    peer({commit: {id, photo}}, png, {endBody: {id}});
    action('published', {id});
    assert.equal(take('committed').result, 'stored');
    const duplicate = {id: randomUUID(), photo: {...photo, displayName: 'another.png'}};
    const invalid = {id: randomUUID(), photo: {...photo, byteCount: photo.byteCount + 1}};
    // The fourth source was inaccessible on the sender, so no probe reached us for it.
    peer({probe: duplicate}, {probe: invalid}, {finishBatch: {id: randomUUID(), failed: 2}});
    assert.equal(take('presence').result, 'alreadyPresent');
    assert.equal(take('itemError').failure.code, 'integrity');
    take('batchFinished');
    const {summary} = events.at(-1);
    assert.equal(summary.stored, 1);
    assert.equal(summary.skipped, 1);
    assert.equal(summary.failed, 2);
    assert.equal(summary.reasons.length, 2);
    assert.deepEqual(summary.failedIndices, []);
    assert.equal(events.filter(e => e.type === 'progress').at(-1).done, 4);
});

test('truncated headers, invalid UTF-8 and oversized control or data frames close the worker', () => {
    const offer = frame({offerBatch: {id: randomUUID(), total: 1}});
    const invalidUTF8 = frame({offerBatch: {id: randomUUID(), total: 1, extra: 'field'}});
    invalidUTF8[invalidUTF8.indexOf('field')] = 0xff;
    const oversized = Buffer.concat([offer, Buffer.alloc(16385 - (offer.length - 5), 32)]);
    oversized.writeUInt32BE(16385, 1);
    for (const bytes of [Buffer.alloc(0), offer.subarray(0, 4), offer.subarray(0, -1),
                         invalidUTF8, oversized, frame(Buffer.alloc(65537))]) {
        const { socket, events, writes, accept, peer } = session();
        if (bytes[0] === 2) {
            accept(1);
            peer({commit: {id: randomUUID(), photo: descriptor(jpeg)}});
        }
        socket.onmessage({data: Uint8Array.from(bytes).buffer});
        assert.equal(events.at(-1).type, 'closed');
        assert.equal(writes.length, 0);
    }
});

test('negotiated uploads stop at each 192 KiB and only the final receipt counts', async () => {
    const span = 196608;
    const payload = randomBytes(2 * span + 29);
    for (const mode of ['ok', 'wrongOffset', 'wrongId', 'earlyCommit', 'legacy']) {
        const {begin, next, writes, peer, events, finish} = session(null, mode === 'legacy' ? String(span) : span);
        begin([new File([payload], 'sample.jpg')]);
        peer({presence: {id: (await next('probe')).id, result: 'missing'}});
        const {id} = await next('commit');
        for (let offset = span; mode !== 'legacy' && offset < payload.length; offset += span) {
            await tick();
            assert.deepEqual(Buffer.concat(writes.splice(0)), payload.subarray(offset - span, offset));
            if (mode === 'earlyCommit') peer({committed: {id, result: 'stored'}});
            else peer({bodyReceived: {id: mode === 'wrongId' ? randomUUID() : id, offset: mode === 'wrongOffset' ? offset + 1 : offset}});
            if (mode !== 'ok') break;
        }
        if (!['ok', 'legacy'].includes(mode)) {
            assert.equal(events.at(-1).type, 'closed');
            assert.equal(events.at(-1).summary.stored, 0);
            continue;
        }
        for (let i = 0; i < 100 && !writes.at(-1)?.endBody; ++i) await tick();
        assert.deepEqual(writes.pop(), {endBody: {id}});
        assert.deepEqual(Buffer.concat(writes.splice(0)), mode === 'ok' ? payload.subarray(2 * span) : payload);
        peer({committed: {id, result: 'stored'}});
        assert.equal((await finish()).stored, 1);
    }
});

test('download credits count consumed bytes only, reject boundary crossing and drain a failed body', () => {
    for (const mode of ['drain', 'exact', 'overflow']) {
        const {peer, accept, events, take, writes} = session(null, 196608);
        const id = randomUUID();
        accept(1);
        peer({commit: {id, photo: {...descriptor(png), byteCount: mode === 'exact' ? 196608 : 196620,
                                     displayName: mode === 'drain' ? '' : 'file.png'}}});
        peer(Buffer.alloc(65536), Buffer.alloc(65536), Buffer.alloc(65535));
        assert.equal(writes.length, 0);
        peer(Buffer.alloc(mode === 'overflow' ? 2 : 1));
        if (mode === 'overflow') {
            assert.equal(events.at(-1).type, 'closed');
            continue;
        }
        if (mode === 'drain') {
            assert.deepEqual(take('bodyReceived'), {id, offset: 196608});
            peer(Buffer.alloc(12));
        }
        assert.equal(writes.length, 0);
        peer({endBody: {id}});
        assert.equal(take('itemError').id, id);
    }
});

test('PNG validation precedes upload probes across read boundaries, even with misleading names', async () => {
    const chunk = Buffer.alloc(262144 - png.length + 14);
    chunk.writeUInt32BE(chunk.length - 12);
    chunk.write('tEXt', 4);
    chunk.writeUInt32BE(crc32(chunk.subarray(4, -4)), chunk.length - 4);
    const large = Buffer.concat([png.subarray(0, -12), chunk, png.subarray(-12)]);
    const badDepth = Buffer.from(png);
    badDepth[24] = 0;
    badDepth.writeUInt32BE(crc32(badDepth.subarray(12, 29)), 29);
    const corrupt = Buffer.from(large);
    corrupt[corrupt.length - 13] ^= 1;
    const {begin, next, peer, finish} = session();
    begin([large, corrupt, Buffer.concat([png, png.subarray(-12)]), large.subarray(0, -1), badDepth, png]
        .map(b => new File([b], 'source.jpg')));
    for (const original of [large, png]) {
        const {id, photo} = await next('probe');
        assert.equal(photo.digest, digest(original));
        peer({presence: {id, result: 'alreadyPresent'}});
    }
    assert.deepEqual((await finish()).failedIndices, [2, 3, 4, 5]);
});
