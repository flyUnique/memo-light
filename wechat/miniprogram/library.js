'use strict';

const ENTRY = /^([a-f0-9]{64})\.(jpeg|png|heic)$/;
const PART = /^\.incoming-[a-f0-9]{64}\.part$/;

// A single private writer owns staging and publication across reconnects. Never use a peer's file name.
class Library {
    constructor(fs, root) {
        this.fs = fs;
        this.root = root + '/memolight-v1';
        this.queue = Promise.resolve();
    }

    call(method, options) {
        return new Promise((success, fail) => this.fs[method]({ ...options, success, fail }));
    }

    async names() {
        return (await this.call('readdir', { dirPath: this.root })).files;
    }

    async open() {
        try { await this.call('mkdir', { dirPath: this.root }); }
        catch { await this.names(); }
        // Only this app's interrupted writes can match the private staging pattern.
        for (const name of await this.names()) {
            if (PART.test(name)) await this.call('unlink', { filePath: this.root + '/' + name });
        }
        return this.list();
    }

    async list() {
        return (await this.names()).filter(name => ENTRY.test(name)).map(name => ({
            name, path: this.root + '/' + name, label: name.slice(0, 8).toUpperCase()
        }));
    }

    async find(digest) {
        // Each digest has at most three possible names. Never enumerate the library for every probe.
        for (const format of ['jpeg', 'heic', 'png']) {
            const path = this.root + '/' + digest + '.' + format;
            try {
                const { stats } = await this.call('stat', { path });
                return { path, size: stats.size };
            } catch (error) {
                // Only an explicit "no such file" permits creating a new copy.
                if (error.errCode !== 1300002 && error.errno !== 1300002 &&
                    !/no such file or directory/i.test(error.errMsg || '')) throw error;
            }
        }
        return null;
    }

    perform(owner, request) {
        const step = this.queue.then(() => this.execute(owner, request));
        this.queue = step.catch(() => {});
        return step;
    }

    async execute(owner, { action, path, offset, length, digest, format, data, size }) {
        if (action === 'read') {
            if (!Number.isSafeInteger(offset) || offset < 0 || !Number.isInteger(length) || length <= 0 ||
                length > 262144) throw new Error('Range');
            if (offset === 0 && size !== undefined) {
                const { stats } = await this.call('stat', { path });
                if (stats.size !== size) throw new Error('Changed source');
            }
            return (await this.call('readFile', { filePath: path, position: offset, length })).data;
        }
        if (action === 'find' || action === 'stage') {
            if (!/^[a-f0-9]{64}$/.test(digest)) throw new Error('Digest');
            const file = await this.find(digest);
            if (action === 'find') return file;
            if (file || this.stage || !['jpeg', 'heic', 'png'].includes(format)) throw new Error('Conflict');
            const temp = this.root + '/.incoming-' + digest + '.part';
            const { fd } = await this.call('open', { filePath: temp, flag: 'wx' });
            try { await this.call('close', { fd }); }
            catch (error) {
                await this.call('unlink', { filePath: temp });
                throw error;
            }
            this.stage = { owner, temp, digest, target: this.root + '/' + digest + '.' + format };
            return temp;
        }
        const current = this.stage;
        if (action === 'discard') {
            if (current && current.owner === owner) {
                this.stage = null;
                await this.call('unlink', { filePath: current.temp });
            }
            return;
        }
        if (!current || current.owner !== owner) throw new Error('Stale write');
        if (action === 'append') {
            if (!data.byteLength || data.byteLength > 262144) throw new Error('Length');
            await this.call('appendFile', { filePath: current.temp, data });
        } else if (action === 'publish') {
            const { stats } = await this.call('stat', { path: current.temp });
            if (stats.size !== size || await this.find(current.digest)) {
                throw new Error('Conflict');
            }
            await this.call('rename', { oldPath: current.temp, newPath: current.target });
            this.stage = null;
        } else throw new Error('Operation');
    }
}

module.exports = { Library };
