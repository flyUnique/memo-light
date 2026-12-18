'use strict';

const networkError = '连接已断开。请检查两端是否在同一 Wi-Fi、微信能否访问本地网络，然后重新配对。';

class Connection {
    constructor(api, library, update) {
        this.api = api;
        this.library = library;
        this.update = update;
        this.pending = 0;
        this.closed = false;
    }

    connect({ address, port, id, fingerprint, token, expires }) {
        const api = this.api;
        this.timeout = setTimeout(() => this.close(networkError), 15000);
        try {
            this.worker = api.createWorker('workers/index.js');
            this.worker.onMessage(message => this.receive(message));
            if (this.worker.onProcessKilled) this.worker.onProcessKilled(() => this.close());
            api.getRandomValues({
                length: 48,
                fail: () => this.close('无法建立安全连接，请更新微信后重试。'),
                success: ({ randomValues }) => {
                    if (this.closed) return;
                    try {
                        const socket = this.socket = api.createTCPSocket();
                        socket.onError(() => this.close(networkError));
                        socket.onClose(() => {
                            this.ended = true;
                            if (!this.pending) this.close();
                        });
                        socket.onConnect(() => {
                            if (this.closed) return;
                            this.connected = true;
                            try {
                                this.send({ type: 'start', seed: randomValues,
                                    fingerprint: api.base64ToArrayBuffer(fingerprint), id, token, expires });
                            } catch { this.close('配对码无效，请重新扫码。'); }
                            token = null;
                            randomValues = null;
                        });
                        socket.onMessage(({ message }) => {
                            this.pending += message.byteLength;
                            if (this.pending > 36 * 1024 * 1024) return this.close('接收速度跟不上电脑，请重新配对并分批发送。');
                            this.send({ type: 'read', data: message });
                        });
                        socket.connect({ address, port, timeout: 6 });
                    } catch { this.close(networkError); }
                }
            });
        } catch { this.close('当前微信版本无法建立安全连接，请更新微信后重试。'); }
    }

    send(message) {
        if (this.closed) return;
        try { this.worker.postMessage(message); }
        catch { this.close(); }
    }

    receive(message) {
        if (this.closed) return;
        switch (message.type) {
            case 'timer':
                clearTimeout(this.timeout);
                if (message.ms) {
                    this.timeout = setTimeout(() => this.send({ type: 'timer', id: message.id }), message.ms);
                }
                break;
            case 'file':
                this.library.perform(this, message).then(value => {
                    this.send({ type: 'fileResult', id: message.id, value: value === undefined ? null : value });
                    if (message.action === 'publish') this.update({ type: 'refresh' });
                }, () => this.send({ type: 'fileResult', id: message.id, error: true }));
                break;
            case 'consumed':
                this.pending -= message.length;
                if (this.ended && !this.pending) this.close();
                break;
            case 'write':
                try {
                    this.socket.write(message.data);
                    this.send({ type: 'written', length: message.data.byteLength });
                } catch { this.close(networkError); }
                break;
            case 'closed':
                this.close(message.reason, message.summary);
                break;
            default:
                this.update(message);
        }
    }

    close(reason = networkError, summary) {
        if (this.closed) return;
        this.closed = true;
        clearTimeout(this.timeout);
        this.library.perform(this, { action: 'discard' }).catch(() => {});
        try { this.worker?.terminate(); } catch {}
        try { this.socket?.close(); } catch {}
        // Only a failure before TCP connected guarantees we never submitted the invitation.
        this.update({ type: 'closed', reason, summary, retryable: !this.connected && reason === networkError });
    }
}

module.exports = { Connection };
