/** A connected stream. Chunks may split or combine frames. Closing must release blocked I/O. */
export interface ByteChannel {
  read(): Promise<ArrayBuffer | null>;
  write(bytes: ArrayBuffer): Promise<void>;
  close(): void;
}

export type ProtocolFailure = 'invalidInvitation' | 'expiredInvitation' | 'clockMismatch' | 'identity' | 'version' | 'busy' |
  'network' | 'protocol' | 'closed';

export class ProtocolError extends Error {
  readonly code: ProtocolFailure;

  constructor(code: ProtocolFailure) {
    super(code);
    this.code = code;
  }
}

export const SESSION_VERSION = 3;
export const BYTE_LIMIT = 64 * 1024;
export const IO_TIMEOUT_MS = 30_000;
const CONTROL_LIMIT = 16 * 1024;
const CONTROL = 1;
const BYTES = 2;
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

export function isUUID(value: string): boolean {
  return UUID.test(value);
}

export async function before<T>(operation: () => Promise<T>, timeout: number, close: () => void): Promise<T> {
  let timer = 0;
  const expiry = new Promise<T>((_, reject) => {
    timer = setTimeout(() => {
      reject(new ProtocolError('network'));
      close();
    }, timeout);
  });
  try {
    return await Promise.race([operation(), expiry]);
  } finally {
    clearTimeout(timer);
  }
}

export function encodeUTF8(text: string): Uint8Array {
  const escaped = encodeURIComponent(text);
  const bytes = new Uint8Array(escaped.length);
  let used = 0;
  for (let index = 0; index < escaped.length; index++) {
    if (escaped[index] === '%') {
      bytes[used++] = Number.parseInt(escaped.substring(index + 1, index + 3), 16);
      index += 2;
    } else bytes[used++] = escaped.charCodeAt(index);
  }
  return bytes.subarray(0, used);
}

function decodeUTF8(bytes: Uint8Array): string {
  const hex = '0123456789abcdef';
  let escaped = '';
  for (const byte of bytes) escaped += '%' + hex[byte >> 4] + hex[byte & 15];
  return decodeURIComponent(escaped);
}

export type Fields = Record<string, Object>;

function asFields(value: Object | null): Fields {
  if (value === null || typeof value !== 'object' || Array.isArray(value)) throw new ProtocolError('protocol');
  return value as Fields;
}

export class Control {
  readonly name: string;
  readonly fields: Fields;

  constructor(name: string, fields: Fields = {}) {
    this.name = name;
    this.fields = fields;
  }

  encoded(): string {
    return JSON.stringify({ [this.name]: this.fields });
  }

  static decode(bytes: Uint8Array): Control {
    try {
      const object = asFields(JSON.parse(decodeUTF8(bytes)));
      const keys = Object.keys(object);
      if (keys.length !== 1) throw new ProtocolError('protocol');
      return new Control(keys[0], asFields(object[keys[0]]));
    } catch (_) {
      throw new ProtocolError('protocol');
    }
  }

  string(key: string): string {
    const value = this.fields[key];
    if (typeof value !== 'string') throw new ProtocolError('protocol');
    return value;
  }

  integer(key: string): number {
    const value = this.fields[key];
    if (typeof value !== 'number' || !Number.isSafeInteger(value)) throw new ProtocolError('protocol');
    return value;
  }

  boolean(key: string): boolean {
    const value = this.fields[key];
    if (typeof value !== 'boolean') throw new ProtocolError('protocol');
    return value;
  }

  object(key: string): Fields {
    return asFields(this.fields[key]);
  }

  id(): string {
    const id = this.string('id');
    if (!isUUID(id)) throw new ProtocolError('protocol');
    return id.toLowerCase();
  }
}

export class Frame {
  readonly control: Control | null;
  readonly bytes: Uint8Array | null;

  constructor(control: Control | null, bytes: Uint8Array | null) {
    this.control = control;
    this.bytes = bytes;
  }
}

/** Exactly one consumer reads frames. Writes are complete and ordered, even during offer collisions. */
export class Wire {
  private readonly channel: ByteChannel;
  private chunk = new Uint8Array(0);
  private offset = 0;
  private writing: Promise<void> = Promise.resolve();
  private closed = false;

  constructor(channel: ByteChannel) {
    this.channel = channel;
  }

  async control(firstByteTimeout = 0): Promise<Control> {
    const message = (await this.read(firstByteTimeout)).control;
    if (!message) throw new ProtocolError('protocol');
    return message;
  }

  async read(firstByteTimeout = 0): Promise<Frame> {
    const first = firstByteTimeout ? await this.take(1, firstByteTimeout) : await this.readExactly(1);
    const kind = first[0];
    const limit = kind === CONTROL ? CONTROL_LIMIT : kind === BYTES ? BYTE_LIMIT : 0;
    if (!limit) throw new ProtocolError('protocol');
    const header = await this.take(4, IO_TIMEOUT_MS);
    const length = new DataView(header.buffer).getUint32(0);
    if (length === 0 || length > limit) throw new ProtocolError('protocol');
    const payload = await this.take(length, IO_TIMEOUT_MS);
    return kind === CONTROL ? new Frame(Control.decode(payload), null) : new Frame(null, payload);
  }

  async send(control: Control): Promise<void> {
    await this.write(CONTROL, encodeUTF8(control.encoded()), CONTROL_LIMIT);
  }

  async sendBytes(bytes: Uint8Array): Promise<void> {
    await this.write(BYTES, bytes, BYTE_LIMIT);
  }

  close(): void {
    if (this.closed) return;
    this.closed = true;
    this.chunk = new Uint8Array(0);
    try { this.channel.close(); } catch (_) { /* The pending operation reports transport failure. */ }
  }

  private take(length: number, timeout: number): Promise<Uint8Array> {
    return before(() => this.readExactly(length), timeout, () => this.close());
  }

  private async readExactly(length: number): Promise<Uint8Array> {
    const result = new Uint8Array(length);
    let filled = 0;
    while (filled < length) {
      if (this.closed) throw new ProtocolError('closed');
      if (this.offset === this.chunk.length) {
        const next = await this.channel.read();
        if (this.closed || !next) throw new ProtocolError('closed');
        this.chunk = new Uint8Array(next);
        this.offset = 0;
      }
      const count = Math.min(this.chunk.length - this.offset, length - filled);
      result.set(this.chunk.subarray(this.offset, this.offset + count), filled);
      this.offset += count;
      filled += count;
    }
    return result;
  }

  private write(kind: number, payload: Uint8Array, limit: number): Promise<void> {
    if (!payload.byteLength || payload.byteLength > limit) throw new ProtocolError('protocol');
    const frame = new ArrayBuffer(payload.byteLength + 5);
    const header = new DataView(frame);
    header.setUint8(0, kind);
    header.setUint32(1, payload.byteLength);
    new Uint8Array(frame, 5).set(payload);
    this.writing = this.writing.then(() => {
      if (this.closed) throw new ProtocolError('closed');
      return before(() => this.channel.write(frame), IO_TIMEOUT_MS, () => this.close());
    });
    return this.writing;
  }
}
