'use strict';

// The outer envelope only replaces Bonjour discovery. The inner v1 invitation is unchanged.
const uuid = /^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/i;
const key = /^[A-Za-z0-9+/]{42}[AEIMQUYcgkosw048]=$/;

function privateIPv4(address) {
    const parts = address.split('.');
    if (parts.length !== 4 || !parts.every(p => /^(0|[1-9]\d{0,2})$/.test(p) && Number(p) < 256)) return false;
    const [a, b] = parts.map(Number);
    return a === 10 || (a === 172 && b >= 16 && b <= 31) || (a === 192 && b === 168);
}

function decode(raw) {
    const invalid = '请在电脑上选择「局域网」并生成配对码，切换到「微信小程序」后再扫码。';
    if (typeof raw !== 'string' || raw.length > 256) throw new Error(invalid);
    const fields = raw.trim().split(':');
    const [prefix, version, address, port, scheme, inner, id, token, fingerprint, seconds] = fields;
    if (fields.length !== 10 || prefix !== 'memolight-wx' || version !== '1' ||
        !privateIPv4(address) || !/^\d{5}$/.test(port) || +port < 32768 || +port > 65535 ||
        scheme !== 'memolight-backup' || inner !== '1' || !uuid.test(id) ||
        !key.test(token) || !key.test(fingerprint) || !/^\d{10}$/.test(seconds)) throw new Error(invalid);
    const expires = +seconds * 1000;
    return { address, port: +port, id: id.toLowerCase(), token, fingerprint, expires, device: id.slice(0, 6).toUpperCase() };
}

const expired = '配对码已失效或两端时间不一致，请核对时间后重新生成。';
function invitation(raw, now = Date.now()) {
    const ticket = decode(raw);
    if (ticket.expires <= now || ticket.expires > now + 180000) throw new Error(expired);
    return ticket;
}

// Only the pinned desktop can confirm a suspect timestamp. Never extend the host's credential lifetime.
function forJoin(raw, now = Date.now()) {
    const ticket = decode(raw);
    if (Math.abs(ticket.expires - now) >= 86400000) throw new Error(expired);
    return ticket;
}

module.exports = { invitation, forJoin };
