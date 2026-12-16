'use strict';

const { invitation } = require('../../invitation');
const { Library } = require('../../library');
const { Connection } = require('../../connection');

function bytes(value) {
    return value < 1048576 ? Math.ceil(value / 1024) + ' KiB' : (value / 1048576).toFixed(1) + ' MiB';
}

const initial = {
    phase: 'offline', manual: false, note: '', device: '', expanded: false, progress: null,
    sending: '', receiving: '', files: [], picking: false, retry: '', until: 0
};

Page({
    data: { ...initial, photos: [], count: 0, saving: '', libraryError: '', ready: false },

    async onLoad() {
        this.library = new Library(wx.getFileSystemManager(), wx.env.USER_DATA_PATH);
        try {
            this.showLibrary(await this.library.open());
        } catch {
            this.setData({ libraryError: '无法打开备份库，请检查小程序存储空间后重试。' });
        } finally {
            this.setData({ ready: true });
        }
    },

    onUnload() {
        this.unloaded = true;
        clearTimeout(this.refreshTimer);
        clearInterval(this.clock);
        this.link?.close();
    },

    onShow() {
        if (this.data.phase === 'review') this.tick();
    },

    scan() {
        if (this.data.phase !== 'offline') return;
        wx.scanCode({
            onlyFromCamera: true, scanType: ['qrCode'],
            success: ({ result }) => this.join(result),
            fail: error => {
                if (!/cancel/i.test(error.errMsg)) {
                    this.setData({ note: '无法扫码，请检查微信相机权限，或粘贴电脑上的小程序配对码。' });
                }
            }
        });
    },

    toggleManual() {
        this.setData({ manual: !this.data.manual, note: '' });
    },

    submit(event) { this.join(event.detail.value.code); },

    join(raw) {
        if (this.data.phase !== 'offline' || !this.data.ready) return;
        let ticket;
        try { ticket = invitation(raw); }
        catch (error) { this.setData({ note: error.message }); return; }
        this.setData({ ...initial, phase: 'connecting', device: ticket.device });
        const link = this.link = new Connection(wx, this.library, message => {
            if (this.link === link && !this.unloaded) this.handle(message);
        });
        link.connect(ticket);
    },

    confirm() {
        if (this.data.phase !== 'confirm') return;
        this.setData({ phase: 'waiting' });
        this.link.send({ type: 'confirm' });
    },

    disconnect() {
        const link = this.link;
        const close = () => link?.close('已断开连接。已完成的备份仍然保留。');
        if (!['offering', 'transfer'].includes(this.data.phase)) return close();
        wx.showModal({
            title: '中止并断开？', content: '本批未完成的照片需要重新发送，已备份的照片会保留。',
            confirmText: '断开连接', success: result => { if (result.confirm) close(); }
        });
    },

    handle(message) {
        switch (message.type) {
            case 'confirm': this.setData({ phase: 'confirm' }); break;
            case 'paired': this.setData({ phase: 'idle' }); break;
            case 'offered': this.setData({ phase: 'offering', sending: '', retry: '' }); break;
            case 'review':
                this.setData({ phase: 'review', total: message.total, until: message.until, expanded: false });
                this.clock = setInterval(() => this.tick(), 1000);
                this.tick();
                break;
            case 'progress':
                this.setData({
                    phase: 'transfer',
                    progress: {
                        label: (message.outgoing ? '发送' : '接收') + ' · ' + message.label,
                        percent: Math.round(message.value * 100),
                        detail: (message.size ? bytes(message.bytes) + ' / ' + bytes(message.size) + ' · ' : '') +
                            '已处理 ' + message.done + ' / ' + message.total + ' 张'
                    }
                });
                break;
            case 'complete': {
                const result = { phase: 'idle', progress: null };
                if (message.outgoing) {
                    this.needsReview = message.requiresReview;
                    result.sending = message.message;
                    if (message.summary?.failedIndices.length) {
                        result.sending += ' 原选片序号 ' + message.summary.failedIndices.join('、') + '。';
                    }
                    result.retry = message.warning ? '重试这一批' : '重发同一批';
                } else result.receiving = message.message;
                this.setData(result);
                break;
            }
            case 'refresh':
                clearTimeout(this.refreshTimer);
                this.refreshTimer = setTimeout(() => this.refresh(), 300);
                break;
            case 'closed': {
                clearInterval(this.clock);
                const progress = this.data.progress;
                const unfinished = progress ? ' 本批已中断。' + progress.detail + '。' : '';
                this.link = null;
                this.setData({ ...initial, note: message.reason + unfinished,
                    sending: this.data.sending, receiving: this.data.receiving });
                clearTimeout(this.refreshTimer);
                this.refreshTimer = setTimeout(() => this.refresh(), 300);
                break;
            }
        }
    },

    tick() {
        const seconds = Math.ceil((this.data.until - Date.now()) / 1000);
        if (seconds <= 0) this.link?.close('接收请求已超时，请重新配对。');
        else this.setData({ seconds });
    },

    review() { this.setData({ expanded: true }); },

    decide(event) {
        if (this.data.phase !== 'review' || !this.data.expanded) return;
        if (Date.now() >= this.data.until) return this.tick();
        clearInterval(this.clock);
        this.setData({ phase: 'transfer', expanded: false });
        this.link.send({ type: 'decide', accepted: event.currentTarget.dataset.answer === 'yes' });
    },

    choose() {
        if (this.data.phase !== 'idle' || this.data.picking) return;
        const link = this.link;
        this.setData({ picking: true, note: '' });
        wx.chooseMedia({
            count: 20, mediaType: ['image'], sourceType: ['album'], sizeType: ['original'],
            success: ({ tempFiles }) => {
                if (link !== this.link || !tempFiles.length) return;
                const files = tempFiles.map(({ tempFilePath: path, size }, i) => ({
                    path, size, name: '照片 ' + (i + 1) + (path.match(/\.(?:jpe?g|png|heic)$/i)?.[0] || '')
                }));
                this.setData({ files, retry: '', selectionSize: bytes(files.reduce((sum, f) => sum + f.size, 0)) });
            },
            fail: error => {
                if (link === this.link && !/cancel/i.test(error.errMsg)) {
                    this.setData({ note: '无法读取照片，请检查相册权限后重新选择。' });
                }
            },
            complete: () => { if (this.link === link) this.setData({ picking: false }); }
        });
    },

    sendPhotos() {
        if (this.data.phase !== 'idle' || this.data.picking || !this.data.files.length) return;
        const link = this.link;
        const retry = !!this.data.retry;
        const send = () => {
            if (this.link !== link || this.data.phase !== 'idle') return;
            this.setData({ phase: 'offering', note: '' });
            link.send({ type: 'offer', files: this.data.files, retry });
        };
        if (!retry || !this.needsReview) return send();
        wx.showModal({ title: '核对上次选片', content: '上次未能读取全部照片，请确认仍要发送已选的 ' +
            this.data.files.length + ' 张照片。', confirmText: '确认发送', success: r => { if (r.confirm) send(); } });
    },

    showLibrary(entries) {
        if (this.unloaded) return;
        this.entries = entries;
        this.setData({ photos: entries.slice(0, Math.max(this.data.photos.length, 12)),
            count: entries.length, libraryError: '' });
    },

    async refresh() {
        clearTimeout(this.refreshTimer);
        const revision = this.revision = (this.revision || 0) + 1;
        try {
            const files = await this.library.list();
            if (this.revision === revision) this.showLibrary(files);
        } catch {
            if (!this.unloaded) this.setData({ libraryError: '无法加载备份库，请检查存储空间。' });
        }
    },

    more() { this.setData({ photos: this.entries.slice(0, this.data.photos.length + 12) }); },

    preview(event) {
        const current = event.currentTarget.dataset.path;
        wx.previewImage({ current, urls: [current] });
    },

    save(event) {
        if (this.data.saving) return;
        const filePath = event.currentTarget.dataset.path;
        this.setData({ saving: filePath });
        wx.saveImageToPhotosAlbum({
            filePath,
            success: () => wx.showToast({ title: '已保存到相册' }),
            fail: () => wx.showModal({
                title: '照片仍在备份库', content: '请检查相册写入权限和手机空间。部分设备无法保存 HEIC 照片。',
                confirmText: '检查权限', success: r => { if (r.confirm) wx.openSetting({}); }
            }),
            complete: () => this.setData({ saving: '' })
        });
    }
});
