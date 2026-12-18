import { Control, ProtocolError, SESSION_VERSION, encodeUTF8, isUUID } from './Wire';
import { equalKey, checkLocalCandidate } from './Invitation';

const PREFIX = 'memolight-nearby:1:';
const ALPHABET = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
const MAX_EXPIRY = 253402300799;

export type NearbyDigest = (bytes: Uint8Array) => Promise<Uint8Array>;

function invalid(): never {
  throw new ProtocolError('invalidInvitation');
}

function keyBytes(key: string): Uint8Array {
  if (!equalKey(key, key)) invalid();
  const bytes = new Uint8Array(32);
  for (let index = 0; index < bytes.length; index++) {
    const bit = index * 8;
    const start = Math.floor(bit / 6);
    const shift = 4 - bit % 6;
    bytes[index] = ((ALPHABET.indexOf(key.charAt(start)) << 6) |
      ALPHABET.indexOf(key.charAt(start + 1))) >>> shift & 255;
  }
  return bytes;
}

export class NearbyOffer {
  readonly id: string;
  readonly fingerprint: string;
  readonly expiresAt: number;
  readonly psm: number;

  private constructor(id: string, fingerprint: string, expiresAt: number, psm: number) {
    this.id = id;
    this.fingerprint = fingerprint;
    this.expiresAt = expiresAt;
    this.psm = psm;
  }

  static create(id: string, fingerprint: string, expiresAt: number, psm: number): NearbyOffer {
    return NearbyOffer.parse(PREFIX + [id, fingerprint, String(expiresAt), String(psm)].join('|'));
  }

  static forJoin(payload: string, now = Date.now() / 1000): NearbyOffer {
    const candidate = NearbyOffer.decode(payload);
    checkLocalCandidate(candidate.expiresAt, now);
    return candidate;
  }

  static parse(payload: string, now = Date.now() / 1000): NearbyOffer {
    const offer = NearbyOffer.decode(payload);
    offer.checkExpiry(now);
    return offer;
  }

  private static decode(payload: string): NearbyOffer {
    if (payload.length > 128 || !payload.startsWith(PREFIX) || !/^[!-~]+$/.test(payload)) invalid();
    const fields = payload.substring(PREFIX.length).split('|');
    if (fields.length !== 4 || !isUUID(fields[0]) || fields[0] !== fields[0].toLowerCase() ||
      !equalKey(fields[1], fields[1])) invalid();
    const expires = Number(fields[2]);
    const psm = Number(fields[3]);
    if (!Number.isSafeInteger(expires) || expires < 1 || expires > MAX_EXPIRY || String(expires) !== fields[2] ||
      !Number.isInteger(psm) || psm < 0 || psm > 255 || String(psm) !== fields[3]) invalid();
    return new NearbyOffer(fields[0], fields[1], expires, psm);
  }

  checkExpiry(now = Date.now() / 1000): void {
    if (this.expiresAt <= now) throw new ProtocolError('expiredInvitation');
  }

  get displayId(): string { return this.id.substring(0, 6).toUpperCase(); }
  get serviceName(): string { return 'Memolight-' + this.id; }
  get advertisementName(): string { return 'ML' + this.displayId + (this.psm === 0 ? 'L' : 'B'); }

  encoded(): string { return PREFIX + [this.id, this.fingerprint, String(this.expiresAt), String(this.psm)].join('|'); }

  hello(nonce: string): Control {
    keyBytes(nonce);
    return new Control('nearbyHello', { version: SESSION_VERSION, nonce });
  }

  async verification(nonce: string, digest: NearbyDigest): Promise<string> {
    const prefix = encodeUTF8('Memolight nearby verification v1\n' + this.id);
    const body = new Uint8Array(prefix.byteLength + 64);
    body.set(prefix);
    body.set(keyBytes(this.fingerprint), prefix.byteLength);
    body.set(keyBytes(nonce), prefix.byteLength + 32);
    const bytes = await digest(body);
    if (bytes.byteLength !== 32) invalid();
    const groups: string[] = [];
    for (let index = 0; index < 8; index += 2) {
      groups.push(bytes[index].toString(16).padStart(2, '0') + bytes[index + 1].toString(16).padStart(2, '0'));
    }
    return groups.join('-').toUpperCase();
  }
}
