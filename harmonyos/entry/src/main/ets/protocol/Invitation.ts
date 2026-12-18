import { ProtocolError, isUUID } from './Wire';

const LAN = 'memolight-backup:1:';
const ROUTED = 'memolight-backup:2:';
const MAX_EXPIRY = 253_402_300_799;
const KEY = /^[a-zA-Z0-9+/]{42}[AEIMQUYcgkosw048]=$/;
export type InvitationChannel = 'lan' | 'tailscale' | 'relay';

export function equalKey(expected: string, actual: string): boolean {
  if (!KEY.test(expected) || !KEY.test(actual)) return false;
  let difference = 0;
  for (let index = 0; index < expected.length; index++) difference |= expected.charCodeAt(index) ^ actual.charCodeAt(index);
  return difference === 0;
}

// Only a local, pinned peer may resolve a clock discrepancy. This bounds how old
// a candidate we will even try, not the lifetime of its credential.
const MAX_CLOCK_DIFFERENCE = 24 * 60 * 60;

export function checkLocalCandidate(expiresAt: number, now = Date.now() / 1000): void {
  if (expiresAt <= now - MAX_CLOCK_DIFFERENCE) throw new ProtocolError('expiredInvitation');
}

/** Connection budget on the joining device. Never serialize this in an invitation. */
export function localJoinDeadline(expiresAt: number, now = Date.now() / 1000): number {
  checkLocalCandidate(expiresAt, now);
  return Math.max(expiresAt, now + 15);
}

export class Invitation {
  readonly id: string;
  readonly token: string;
  readonly fingerprint: string;
  readonly expiresAt: number;
  readonly channel: InvitationChannel;
  readonly host: string;
  readonly port: number;
  readonly ticket: string;

  private constructor(id: string, token: string, fingerprint: string, expiresAt: number, channel: InvitationChannel,
    host = '', port = 0, ticket = '') {
    this.id = id.toLowerCase();
    this.token = token;
    this.fingerprint = fingerprint;
    this.expiresAt = expiresAt;
    this.channel = channel;
    this.host = host;
    this.port = port;
    this.ticket = ticket;
  }

  get serviceName(): string {
    return 'Memolight-' + this.id;
  }

  static local(id: string, token: string, fingerprint: string, expiresAt: number): Invitation {
    return Invitation.parse(LAN + [id, token, fingerprint, String(expiresAt)].join(':'));
  }

  static routed(id: string, token: string, fingerprint: string, expiresAt: number, channel: InvitationChannel,
    host: string, port: number, ticket = ''): Invitation {
    if (channel === 'lan') invalid();
    const fields = [id, token, fingerprint, String(expiresAt), channel, host, String(port)];
    if (channel === 'relay') fields.push(ticket);
    return Invitation.parse(ROUTED + fields.join('|'));
  }

  static forJoin(raw: string, now = Date.now() / 1000): Invitation {
    const candidate = Invitation.decode(raw);
    if (candidate.channel === 'lan') checkLocalCandidate(candidate.expiresAt, now);
    else candidate.checkExpiry(now);
    return candidate;
  }

  static parse(raw: string, nowSeconds = Date.now() / 1000): Invitation {
    const invitation = Invitation.decode(raw);
    invitation.checkExpiry(nowSeconds);
    return invitation;
  }

  private static decode(raw: string): Invitation {
    const code = raw.trim();
    const local = code.startsWith(LAN) && code.length <= 256;
    const routed = code.startsWith(ROUTED) && code.length <= 512;
    if (raw.length > 1024 || (!local && !routed)) invalid();
    const fields = local ? code.substring(LAN.length).split(':') : code.substring(ROUTED.length).split('|');
    if (local ? fields.length !== 4 : fields.length !== 7 && fields.length !== 8) invalid();
    const id = fields[0];
    const token = fields[1];
    const fingerprint = fields[2];
    const expiry = positiveInteger(fields[3], MAX_EXPIRY);
    if (!isUUID(id) || !KEY.test(token) || !KEY.test(fingerprint)) invalid();
    let channel: InvitationChannel = 'lan';
    let host = '';
    let port = 0;
    let ticket = '';
    if (routed) {
      port = positiveInteger(fields[6], 65535);
      host = hostLiteral(fields[5]);
      if (fields[4] === 'tailscale' && fields.length === 7 && isTailnet(host)) channel = 'tailscale';
      else if (fields[4] === 'relay' && fields.length === 8 && KEY.test(fields[7])) {
        channel = 'relay';
        ticket = fields[7];
        host = relayAddress(host);
      } else invalid();
    }
    return new Invitation(id, token, fingerprint, expiry, channel, host, port, ticket);
  }

  checkExpiry(nowSeconds = Date.now() / 1000): void {
    if (this.expiresAt <= nowSeconds) throw new ProtocolError('expiredInvitation');
  }

  encoded(): string {
    const fields = [this.id, this.token, this.fingerprint, String(this.expiresAt)];
    if (this.channel === 'lan') return LAN + fields.join(':');
    fields.push(this.channel, this.host, String(this.port));
    if (this.channel === 'relay') fields.push(this.ticket);
    return ROUTED + fields.join('|');
  }
}

export function tailnetAddress(raw: string): string {
  const address = hostLiteral(raw);
  if (!isTailnet(address)) invalid();
  return address;
}

export function tailnetSetting(raw: string): string {
  const address = hostLiteral(raw);
  if (isTailnet(address)) return address;
  const name = dnsName(address);
  if (!name.endsWith('.ts.net') || name.length <= 7) invalid();
  return name;
}

export function relayAddress(raw: string): string {
  const address = hostLiteral(raw);
  return ipv4(address) || ipv6(address) ? address : dnsName(address);
}

function invalid(): never {
  throw new ProtocolError('invalidInvitation');
}

function positiveInteger(text: string, max: number): number {
  const number = Number(text);
  if (!/^\d+$/.test(text) || !Number.isSafeInteger(number) || number < 1 || number > max) invalid();
  return number;
}

function hostLiteral(raw: string): string {
  const host = raw.trim().toLowerCase();
  if (!/^[!-~]+$/.test(host)) invalid();
  if (host.startsWith('[') && host.endsWith(']')) {
    const address = host.substring(1, host.length - 1);
    if (!address.includes(':')) invalid();
    return address;
  }
  return host;
}

function ipv4(host: string): number[] | null {
  const words = host.split('.');
  if (words.length !== 4 || words.some(word => !/^(0|[1-9][0-9]{0,2})$/.test(word) || Number(word) > 255)) return null;
  return words.map(Number);
}

function ipv6(literal: string): number[] | null {
  if (!literal.includes(':') || !/^[a-f0-9:.]+$/.test(literal)) return null;
  let host = literal;
  if (host.includes('.')) {
    const end = host.lastIndexOf(':');
    const v4 = ipv4(host.substring(end + 1));
    if (!v4) return null;
    host = host.substring(0, end + 1) + ((v4[0] << 8) | v4[1]).toString(16) + ':' + ((v4[2] << 8) | v4[3]).toString(16);
  }
  const halves = host.split('::');
  if (halves.length > 2) return null;
  const left = halves[0] ? halves[0].split(':') : [];
  const right = halves.length === 2 && halves[1] ? halves[1].split(':') : [];
  const missing = 8 - left.length - right.length;
  if (halves.length === 1 ? missing !== 0 : missing < 1) return null;
  const words = left.concat(new Array<string>(missing).fill('0'), right);
  if (words.some(word => !/^[a-f0-9]{1,4}$/.test(word))) return null;
  return words.map(word => Number.parseInt(word, 16));
}

function isTailnet(host: string): boolean {
  const v4 = ipv4(host);
  if (v4) return v4[0] === 100 && v4[1] >= 64 && v4[1] <= 127;
  const v6 = ipv6(host);
  return v6 !== null && v6[0] === 0xfd7a && v6[1] === 0x115c && v6[2] === 0xa1e0;
}

function dnsName(host: string): string {
  const name = host.endsWith('.') ? host.substring(0, host.length - 1) : host;
  const label = /^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/;
  if (!name || name.length > 253 || /^(?:0x[0-9a-f]+|[0-9]+)(?:\.(?:0x[0-9a-f]+|[0-9]+))*$/.test(name) ||
    !name.split('.').every(part => label.test(part))) invalid();
  return name;
}
