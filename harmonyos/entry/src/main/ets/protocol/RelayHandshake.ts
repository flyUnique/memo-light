import { ProtocolError, before, isUUID } from './Wire';
import type { ByteChannel } from './Wire';

const REGISTERED = 82;  // R
const MATCHED = 77;     // M
const REJECTED = 88;    // X
const DEADLINE_MS = 15_000;
const HEX_KEY = /^[a-f0-9]{64}$/i;
const BASE64_KEY = /^[A-Za-z0-9+/]{42}[AEIMQUYcgkosw048]=$/;
const BASE64 = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
const DNS_LABEL = /^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/;
const NUMERIC_NAME = /^(?:0x[0-9a-f]+|[0-9]+)(?:\.(?:0x[0-9a-f]+|[0-9]+))*$/;

export function relayTicket(encoded: string): Uint8Array {
  if (!BASE64_KEY.test(encoded)) throw new ProtocolError('invalidInvitation');
  const result = new Uint8Array(32);
  let bits = 0;
  let value = 0;
  let offset = 0;
  for (let index = 0; index < 43; index++) {
    value = (value << 6) | BASE64.indexOf(encoded[index]);
    bits += 6;
    if (bits >= 8) {
      bits -= 8;
      result[offset++] = value >> bits;
    }
  }
  return result;
}

/** Validates untrusted host input without resolving or broadening literal IP syntax. */
export function relayHostname(raw: string): string {
  let host = raw.trim().toLowerCase();
  if (host.startsWith('[') && host.endsWith(']')) {
    host = host.substring(1, host.length - 1);
    if (!host.includes(':')) throw new ProtocolError('invalidInvitation');
  }
  if (relayAddressBytes(host)) return host;
  if (host.endsWith('.')) host = host.substring(0, host.length - 1);
  if (host.length === 0 || host.length > 253 || NUMERIC_NAME.test(host) ||
    !host.split('.').every((label: string) => DNS_LABEL.test(label))) throw new ProtocolError('invalidInvitation');
  return host;
}

export async function joinRelay(secureChannel: ByteChannel, room: string, ticket: Uint8Array,
  expiresAt: number): Promise<ByteChannel> {
  return await handshake(secureChannel, room, ticket, '', expiresAt, false);
}

/** Registers a room, then waits for M lazily on the first read or write. Only TLS ciphertext may follow M. */
export async function registerRelayRoom(secureChannel: ByteChannel, room: string, ticketDigest: Uint8Array, key: string,
  expiresAt: number): Promise<ByteChannel> {
  return await handshake(secureChannel, room, ticketDigest, key, expiresAt, true);
}

async function handshake(secureChannel: ByteChannel, room: string, secret: Uint8Array, key: string, expiresAt: number,
  hosting: boolean): Promise<RelayLink> {
  const link = new RelayLink(secureChannel, expiresAt, !hosting);
  try {
    if (!isUUID(room) || secret.byteLength !== 32 || (hosting && !HEX_KEY.test(key))) {
      throw new ProtocolError('invalidInvitation');
    }
    const now = remaining(expiresAt);
    let hex = '';
    for (const byte of secret) hex += byte.toString(16).padStart(2, '0');
    const line = 'MLR1 ' + (hosting ? 'HOST ' : 'JOIN ') + room.toLowerCase() + ' ' + hex + (hosting ? ' ' + key : '') + '\n';
    const request = new Uint8Array(line.length);
    // All fields have already passed fixed-length ASCII validation.
    for (let index = 0; index < line.length; index++) request[index] = line.charCodeAt(index);
    await before(async () => {
      await secureChannel.write(request.buffer);
      await link.readStatus(hosting ? REGISTERED : MATCHED, !hosting);
    }, Math.min(now, DEADLINE_MS), () => link.close());
    return link;
  } catch (error) {
    link.close();
    throw error;
  }
}

function remaining(expiresAt: number): number {
  const milliseconds = Math.ceil(expiresAt * 1000 - Date.now());
  if (!Number.isFinite(milliseconds) || milliseconds <= 0) throw new ProtocolError('expiredInvitation');
  return milliseconds;
}

class RelayLink implements ByteChannel {
  private readonly channel: ByteChannel;
  private readonly expiresAt: number;
  private pastMatch: boolean;
  private held: ArrayBuffer | null = null;
  private matching: Promise<void> | null = null;

  constructor(channel: ByteChannel, expiresAt: number, pastMatch: boolean) {
    this.channel = channel;
    this.expiresAt = expiresAt;
    this.pastMatch = pastMatch;
  }

  async readStatus(expected: number, invalidTicket = false): Promise<void> {
    const chunk = this.held ?? await this.channel.read();
    if (!chunk || chunk.byteLength < 1) throw new ProtocolError('network');
    const status = new Uint8Array(chunk)[0];
    if (status === REJECTED && invalidTicket) throw new ProtocolError('invalidInvitation');
    if (status !== expected) throw new ProtocolError('network');
    this.held = chunk.byteLength === 1 ? null : chunk.slice(1);
  }

  async read(): Promise<ArrayBuffer | null> {
    await this.waitForMatch();
    if (!this.held) return await this.channel.read();
    const pending = this.held;
    this.held = null;
    return pending;
  }

  async write(bytes: ArrayBuffer): Promise<void> {
    await this.waitForMatch();
    await this.channel.write(bytes);
  }

  close(): void {
    this.held = null;
    this.channel.close();
  }

  private async waitForMatch(): Promise<void> {
    if (this.pastMatch) return;
    if (!this.matching) {
      this.matching = this.match();
    }
    await this.matching;
  }

  private async match(): Promise<void> {
    try {
      await before(() => this.readStatus(MATCHED), remaining(this.expiresAt), () => this.close());
      this.pastMatch = true;
    } catch (error) {
      this.close();
      throw error;
    }
  }
}

/** Compares the configured identity to typed DNS/IP SAN extensions on the outer TLS leaf. */
export function matchesRelayIdentity(der: Uint8Array, rawHost: string): boolean {
  try {
    const host = relayHostname(rawHost);
    const address = relayAddressBytes(host);
    const certificate = new DER(der);
    const wrapper = new DER(certificate.take(0x30));
    if (!certificate.done()) return false;
    const body = new DER(wrapper.take(0x30));
    wrapper.take(0x30); // Signature algorithm.
    wrapper.take(0x03); // Signature bits.
    if (!wrapper.done()) return false;
    if (body.tag() === 0xa0) body.take(0xa0); // Version.
    body.take(0x02); // Serial.
    for (let index = 0; index < 5; index++) body.take(0x30);
    if (body.tag() === 0x81) body.take(0x81); // Issuer unique identifier.
    if (body.tag() === 0x82) body.take(0x82); // Subject unique identifier.
    const explicit = new DER(body.take(0xa3));
    const extensions = new DER(explicit.take(0x30));
    if (!explicit.done() || !body.done()) return false;
    let found = false;
    let matched = false;
    while (!extensions.done()) {
      const extension = new DER(extensions.take(0x30));
      const oid = extension.take(0x06);
      if (extension.tag() === 0x01) extension.take(0x01);
      const value = extension.take(0x04);
      if (!extension.done()) return false;
      if (oid.length !== 3 || oid[0] !== 0x55 || oid[1] !== 0x1d || oid[2] !== 0x11) continue;
      if (found) return false;
      found = true;
      const encodedNames = new DER(value);
      const names = new DER(encodedNames.take(0x30));
      if (!encodedNames.done()) return false;
      while (!names.done()) {
        const tag = names.tag();
        const name = names.take(tag);
        if (address) {
          if (tag === 0x87 && sameAddress(address, name)) matched = true;
        } else if (tag === 0x82 && dnsMatch(host, name)) matched = true;
      }
    }
    return matched;
  } catch (_) {
    return false;
  }
}

function dnsMatch(host: string, encoded: Uint8Array): boolean {
  if (encoded.length < 1 || encoded.length > 253) return false;
  let name = '';
  for (const byte of encoded) {
    if (byte < 33 || byte > 126) return false;
    name += String.fromCharCode(byte);
  }
  const labels = name.toLowerCase().split('.');
  if (labels[0] === '*') {
    if (labels.length < 3 || !labels.slice(1).every(label => DNS_LABEL.test(label))) return false;
    const split = host.indexOf('.');
    return split > 0 && host.substring(split + 1) === labels.slice(1).join('.');
  }
  return labels.every(label => DNS_LABEL.test(label)) && labels.join('.') === host;
}

class DER {
  private readonly bytes: Uint8Array;
  private offset = 0;

  constructor(bytes: Uint8Array) {
    this.bytes = bytes;
  }

  tag(): number {
    return this.done() ? -1 : this.bytes[this.offset];
  }

  done(): boolean {
    return this.offset === this.bytes.length;
  }

  take(expected: number): Uint8Array {
    if (this.offset + 2 > this.bytes.length || this.bytes[this.offset++] !== expected || (expected & 31) === 31) {
      throw new ProtocolError('identity');
    }
    let size = this.bytes[this.offset++];
    if (size > 127) {
      const count = size & 127;
      if (count === 0 || count > 4 || this.offset + count > this.bytes.length || this.bytes[this.offset] === 0) {
        throw new ProtocolError('identity');
      }
      size = 0;
      for (let index = 0; index < count; index++) size = size * 256 + this.bytes[this.offset++];
      if (size < 128) throw new ProtocolError('identity');
    }
    const end = this.offset + size;
    if (end > this.bytes.length) throw new ProtocolError('identity');
    const value = this.bytes.subarray(this.offset, end);
    this.offset = end;
    return value;
  }
}

function sameAddress(first: Uint8Array, second: Uint8Array): boolean {
  return first.length === second.length && first.every((byte, index) => byte === second[index]);
}

function ipv4(host: string): Uint8Array | null {
  const parts = host.split('.');
  if (parts.length !== 4 || parts.some(part => !/^(0|[1-9][0-9]{0,2})$/.test(part) || Number(part) > 255)) return null;
  return Uint8Array.from(parts, part => Number(part));
}

export function relayAddressBytes(host: string): Uint8Array | null {
  if (!host.includes(':')) return ipv4(host);
  if (!/^[a-f0-9:.]+$/.test(host)) return null;
  let literal = host;
  if (literal.includes('.')) {
    const end = literal.lastIndexOf(':');
    const address = ipv4(literal.substring(end + 1));
    if (!address) return null;
    literal = literal.substring(0, end + 1) + ((address[0] << 8) | address[1]).toString(16) + ':' +
      ((address[2] << 8) | address[3]).toString(16);
  }
  const sides = literal.split('::');
  if (sides.length > 2) return null;
  const left = sides[0] ? sides[0].split(':') : [];
  const right = sides.length === 2 && sides[1] ? sides[1].split(':') : [];
  const missing = 8 - left.length - right.length;
  if (sides.length === 1 ? missing !== 0 : missing < 1) return null;
  const parts = left.concat(new Array<string>(missing).fill('0'), right);
  const result = new Uint8Array(16);
  for (let index = 0; index < parts.length; index++) {
    if (!/^[a-f0-9]{1,4}$/.test(parts[index])) return null;
    const word = Number.parseInt(parts[index], 16);
    result[2 * index] = word >> 8;
    result[2 * index + 1] = word & 0xff;
  }
  return result;
}
