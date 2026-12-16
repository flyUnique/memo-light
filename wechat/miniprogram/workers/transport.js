'use strict';

// TCP and TLS can split even a five-byte frame header, or coalesce several v3 frames.
class Frames {
    constructor() {
        this.header = new Uint8Array(5);
        this.offset = 0;
    }

    async feed(bytes, deliver) {
        let position = 0;
        while (position < bytes.length) {
            const target = this.payload || this.header;
            const count = Math.min(target.length - this.offset, bytes.length - position);
            target.set(bytes.subarray(position, position + count), this.offset);
            position += count;
            this.offset += count;
            if (this.offset !== target.length) continue;
            this.offset = 0;
            if (!this.payload) {
                const length = new DataView(this.header.buffer).getUint32(1);
                const limit = this.header[0] === 1 ? 16384 : this.header[0] === 2 ? 65536 : 0;
                if (!length || length > limit) throw new Error('Frame');
                this.payload = new Uint8Array(length);
            } else {
                this.payload = null;
                await deliver(this.header[0], target);
            }
        }
    }
}

// Only small JSON controls go through the codec. Neither TextEncoder nor Node Buffer is required.
const codec = {
    encode(text) {
        const binary = encodeURIComponent(text).replace(/%([0-9A-F]{2})/g, (_, pair) => String.fromCharCode(parseInt(pair, 16)));
        const bytes = new Uint8Array(binary.length);
        for (let i = 0; i < bytes.length; i++) bytes[i] = binary.charCodeAt(i);
        return bytes;
    },
    decode(bytes) {
        let encoded = '';
        for (const byte of bytes) {
            encoded += byte < 128 && byte !== 37 ? String.fromCharCode(byte) : '%' + byte.toString(16).padStart(2, '0');
        }
        return decodeURIComponent(encoded);
    }
};

async function createTLS(instantiate, seed, fingerprint, write) {
    if (seed.byteLength !== 48 || fingerprint.byteLength !== 32) throw new Error('Credentials');
    const frames = new Frames();
    let tls, input, position;
    const { instance } = await instantiate('tls.wasm', {
        transport: {
            read(ptr, length) {
                const count = Math.min(length, input.length - position);
                new Uint8Array(tls.memory.buffer, ptr, count).set(input.subarray(position, position + count));
                position += count;
                return count;
            },
            write(ptr, length) {
                write(tls.memory.buffer.slice(ptr, ptr + length));
                return length;
            }
        }
    });
    tls = instance.exports;
    tls._initialize();
    const address = tls.io();
    const io = () => new Uint8Array(tls.memory.buffer, address, 16384);
    io().set(new Uint8Array(seed));
    new Uint8Array(seed).fill(0);
    io().set(new Uint8Array(fingerprint), 48);
    if (tls.start() !== 0) throw new Error('TLS initialization');
    return {
        async pump(data, connected, deliver) {
            input = new Uint8Array(data);
            position = 0;
            for (;;) {
                const status = tls.pump();
                if (status < 0) throw new Error('TLS');
                if (status === 0) {
                    if (position !== input.length) throw new Error('Unread ciphertext');
                    input = null;
                    return;
                }
                if (status === 1) connected();
                else await frames.feed(io().slice(0, status - 1), deliver);
            }
        },
        send(bytes) {
            for (let i = 0; i < bytes.length;) {
                const chunk = bytes.subarray(i, i + 16384);
                io().set(chunk);
                // Mbed TLS may accept less than 16 KiB to reserve TLS 1.3 record padding.
                const sent = tls.send(chunk.length);
                if (sent <= 0 || sent > chunk.length) throw new Error('TLS write');
                i += sent;
            }
        },
        randomID() {
            if (tls.random() !== 0) throw new Error('Random');
            return io().slice(0, 16);
        }
    };
}

module.exports = { createTLS, Frames, codec };
