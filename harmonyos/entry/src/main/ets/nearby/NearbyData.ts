export const NEARBY_SERVICE = '7ab491df-a2d9-46ed-8ba5-0b6929c57064';
export const NEARBY_CHARACTERISTIC = '7ab491df-a2d9-46ed-8ba5-0b6929c57065';
export const NFC_MARKER = 'memolight-nearby:1';
export const MAX_OFFER_BYTES = 256;

const serviceOnAir = [0x64, 0x70, 0xc5, 0x29, 0x69, 0x0b, 0xa5, 0x8b, 0xed, 0x46, 0xd9, 0xa2, 0xdf, 0x91, 0xb4, 0x7a];
const hintPattern = /^ML[0-9A-F]{6}[LB]$/;
const offerPattern = /^memolight-nearby:1:([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})\|[A-Za-z0-9+/]{42}[AEIMQUYcgkosw048]=\|([1-9][0-9]{0,11})\|(0|[1-9][0-9]{0,2})$/;

export interface PublicOfferHint {
  hint: string;
  psm: number;
  expiresAt: number;
}

function printableAscii(bytes: Uint8Array): string {
  let text = '';
  for (let i = 0; i < bytes.length; i++) {
    if (bytes[i] < 0x21 || bytes[i] > 0x7e) return '';
    text += String.fromCharCode(bytes[i]);
  }
  return text;
}

/** Inspects only the four public GATT fields. Pairing independently authenticates the offer. */
export function inspectPublicOffer(payload: ArrayBuffer): PublicOfferHint | undefined {
  if (payload.byteLength === 0 || payload.byteLength > MAX_OFFER_BYTES) return undefined;
  const fields = offerPattern.exec(printableAscii(new Uint8Array(payload)));
  if (!fields) return undefined;
  const psm = Number(fields[3]);
  const expiresAt = Number(fields[2]);
  if (psm > 255 || expiresAt > 253402300799) return undefined;
  return { hint: 'ML' + fields[1].slice(0, 6).toUpperCase() + (psm > 0 ? 'B' : 'L'), psm, expiresAt };
}

export function encodeHint(hint: string): ArrayBuffer {
  const output = new ArrayBuffer(hint.length);
  const bytes = new Uint8Array(output);
  for (let i = 0; i < hint.length; i++) bytes[i] = hint.charCodeAt(i);
  return output;
}

/** Parses AD structures. The device name is a fallback for hosts advertising a short local name. */
export function advertisementHint(data: ArrayBuffer, localName: string): string | undefined {
  const bytes = new Uint8Array(data);
  let name = hintPattern.test(localName) ? localName : undefined;
  for (let start = 0; start < bytes.length;) {
    const length = bytes[start];
    if (length === 0) break;
    const end = start + length + 1;
    if (end > bytes.length) break;
    const type = bytes[start + 1];
    const value = bytes.subarray(start + 2, end);
    if ((type === 0x08 || type === 0x09) && value.length === 9) {
      const hint = printableAscii(value);
      if (hintPattern.test(hint)) name = hint;
    }
    if (type === 0x21 && value.length === 25 && serviceOnAir.every((byte: number, index: number) => byte === value[index])) {
      const hint = printableAscii(value.subarray(16));
      if (hintPattern.test(hint)) return hint;
    }
    start = end;
  }
  return name;
}

export interface NfcRecord {
  tnf: number;
  rtdType: number[];
  id: number[];
  payload: number[];
}

export type NfcContents = 'empty' | 'marked' | 'other';

function isMarker(record: NfcRecord): boolean {
  const payload = record.payload;
  if (record.tnf !== 1 || record.rtdType.length !== 1 || record.rtdType[0] !== 0x54 || payload.length === 0
    || (payload[0] & 0xc0) !== 0) return false;
  const languageLength = payload[0] & 0x3f;
  if (languageLength === 0 || payload.length !== 1 + languageLength + NFC_MARKER.length) return false;
  let language = '';
  for (let i = 1; i <= languageLength; i++) language += String.fromCharCode(payload[i]);
  if (!/^[A-Za-z][A-Za-z0-9-]*$/.test(language)) return false;
  for (let i = 0; i < NFC_MARKER.length; i++) {
    if (payload[i + 1 + languageLength] !== NFC_MARKER.charCodeAt(i)) return false;
  }
  return true;
}

/** Writing is permitted only for an empty NDEF message or explicitly empty records. */
export function ndefContents(records: NfcRecord[]): NfcContents {
  if (records.some(isMarker)) return 'marked';
  return records.every((record: NfcRecord) =>
    record.tnf === 0 && record.rtdType.length === 0 && record.id.length === 0 && record.payload.length === 0)
    ? 'empty' : 'other';
}
