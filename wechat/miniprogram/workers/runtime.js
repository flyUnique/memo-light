'use strict';

const session = require('./transfer');
const { createTLS, codec } = require('./transport');
const BLOCK = 256 * 1024;
const MAX_PHOTO = 32 * 1024 * 1024;

// One connection per worker. File operations and wx sockets are available only on the main thread.
function run(port, instantiate) {
    let tls, pairedTLS = false, stopped = false, timer, sequence = 0;
    let pendingBytes = 0, resume, reader = Promise.resolve();
    const requests = new Map();
    const post = message => { if (!stopped) port.postMessage(message); };
    const context = { postMessage: post, close() { stopped = true; } };
    const event = data => context.onmessage({ data });

    function rpc(action, fields = {}) {
        const id = ++sequence;
        return new Promise((resolve, reject) => {
            requests.set(id, { resolve, reject });
            post({ type: 'file', id, action, ...fields });
        });
    }

    async function checkFile(path, photo, SHA256, identify) {
        const hash = new SHA256();
        const contents = identify ? new Uint8Array(photo.byteCount) : null;
        for (let offset = 0; offset < photo.byteCount; offset += BLOCK) {
            const length = Math.min(BLOCK, photo.byteCount - offset);
            const part = new Uint8Array(await rpc('read', { path, offset, length }));
            if (part.length !== length) return false;
            hash.update(part);
            if (contents) contents.set(part, offset);
        }
        return hash.hex() === photo.digest && (!contents || !!identify(contents));
    }

    const socket = {
        readyState: 1,
        get bufferedAmount() { return pendingBytes; },
        send(bytes) { tls.send(bytes); },
        close() { this.readyState = 3; }
    };

    session({
        context, socket, codec, maxBytes: MAX_PHOTO,
        storageMessage: '每张最多接收 32 MiB，请检查小程序剩余空间或改用客户端。',
        randomID: () => tls.randomID(),
        startTimer(callback, ms) {
            timer = { callback, id: ++sequence };
            post({ type: 'timer', id: timer.id, ms });
            return timer.id;
        },
        cancelTimer(id) {
            if (timer && timer.id === id) {
                timer = null;
                post({ type: 'timer', ms: 0 });
            }
        },
        drain() {
            if (pendingBytes > 512 * 1024) return new Promise(resolve => { resume = resolve; });
        },
        async inspect(photo, SHA256, identify) {
            try {
                const file = await rpc('find', { digest: photo.digest });
                if (!file) return null;
                const valid = file.size === photo.byteCount && await checkFile(file.path, photo, SHA256, identify);
                return valid ? 'present' : 'corruptBackup';
            } catch { return 'storage'; }
        },
        async publish(photo, format, bytes, SHA256) {
            const path = await rpc('stage', { digest: photo.digest, format });
            try {
                for (let offset = 0; offset < bytes.length; offset += BLOCK) {
                    await rpc('append', { data: bytes.buffer.slice(offset, offset + BLOCK) });
                }
                if (!await checkFile(path, photo, SHA256)) throw new Error('Write');
                await rpc('publish', { size: photo.byteCount });
            } catch (error) {
                await rpc('discard');
                throw error;
            }
        }
    });

    function fail() {
        if (stopped) return;
        if (pairedTLS) socket.onerror();
        else post({ type: 'closed', reason: '无法核对电脑身份，请从电脑重新生成配对码。' });
        stopped = true;
    }

    async function receive(message) {
        if (stopped) return;
        if (message.type === 'start') {
            tls = await createTLS(instantiate, message.seed, message.fingerprint, data => {
                pendingBytes += data.byteLength;
                post({ type: 'write', data });
            });
        }
        await tls.pump(message.data || new ArrayBuffer(0), () => {
            const remaining = expires - Date.now();
            if (!Number.isFinite(remaining) || Math.abs(remaining) >= 86400000) {
                post({type: 'closed', reason: '配对码已失效，请核对时间后重新生成。'});
                stopped = true;
                return;
            }
            const verification = remaining <= 0 || remaining > 180000 ? {id, expiresAt: expires / 1000} : null;
            pairedTLS = true;
            event({ type: 'connect', token: credential, verification });
            credential = null;
        }, (kind, data) => socket.onFrame(kind, data));
        if (message.data) post({ type: 'consumed', length: message.data.byteLength });
    }

    let credential, expires, id;
    port.onMessage(message => {
        if (stopped) return;
        try {
            switch (message.type) {
                case 'start':
                case 'read':
                    if (message.type === 'start') {
                        credential = message.token;
                        id = message.id;
                        expires = message.expires;
                    }
                    reader = reader.then(() => receive(message)).catch(fail);
                    break;
                case 'written':
                    pendingBytes -= message.length;
                    if (resume && pendingBytes <= BLOCK) { resume(); resume = null; }
                    break;
                case 'timer':
                    if (timer && timer.id === message.id) timer.callback();
                    break;
                case 'fileResult': {
                    const task = requests.get(message.id);
                    requests.delete(message.id);
                    if (message.error) task.reject(new Error('File'));
                    else task.resolve(message.value);
                    break;
                }
                case 'offer':
                    event({ ...message, files: message.files.map(({ path, name, size }) => ({
                        name, size,
                        slice(offset, end) {
                            return { arrayBuffer: () => rpc('read', { path, offset, size, length: end - offset }) };
                        }
                    })) });
                    break;
                case 'confirm':
                case 'decide':
                case 'close':
                    event(message);
                    break;
            }
        } catch { fail(); }
    });
}

module.exports = { run };
