import type { ByteChannel } from '../protocol/Wire';
import { BYTE_LIMIT, ProtocolError, before } from '../protocol/Wire';

export interface TlsEngine {
  handshake(): boolean;
  feed(ciphertext: ArrayBuffer): void;
  read(): ArrayBuffer | null;
  write(plaintext: ArrayBuffer): number;
  takeOutput(): ArrayBuffer | null;
  isClosed(): boolean;
  close(): void;
}

const TLS_RECORD_BYTES = 16 * 1024;
const MAX_READ_BYTES = 256 * 1024;

/* TLS stays inside this Bluetooth connection. No application bytes enter the engine before the handshake. */
export class LinkTlsChannel implements ByteChannel {
  private readonly link: ByteChannel;
  private readonly engine: TlsEngine;
  private actions: Promise<void> = Promise.resolve();
  private incoming?: Promise<void>;
  private ciphertext?: ArrayBuffer;
  private ciphertextOffset = 0;
  private closed = false;

  constructor(link: ByteChannel, engine: TlsEngine) {
    this.link = link;
    this.engine = engine;
  }

  async handshake(timeout: number): Promise<void> {
    try {
      await before(async () => {
        while (true) {
          if (await this.step(() => this.engine.handshake(), value => value)) return;
          await this.receive();
        }
      }, timeout, () => this.close());
    } catch (error) {
      this.close();
      throw error;
    }
  }

  async read(): Promise<ArrayBuffer | null> {
    try {
      while (!this.closed) {
        const bytes = await this.step(() => this.engine.read(), value => value !== null);
        if (bytes !== null) return bytes;
        if (this.closed || this.engine.isClosed()) break;
        await this.receive();
      }
    } catch (error) {
      if (!this.closed) {
        this.close();
        throw error;
      }
    }
    this.close();
    return null;
  }

  async write(bytes: ArrayBuffer): Promise<void> {
    try {
      for (let offset = 0; offset < bytes.byteLength;) {
        const chunk = bytes.slice(offset, Math.min(offset + TLS_RECORD_BYTES, bytes.byteLength));
        let written = await this.step(() => this.engine.write(chunk), value => value > 0);
        while (written === 0) {
          await this.receive();
          written = await this.step(() => this.engine.write(chunk), value => value > 0);
        }
        offset += written;
      }
    } catch (error) {
      this.close();
      throw error;
    }
  }

  close(): void {
    if (this.closed) return;
    this.closed = true;
    this.ciphertext = undefined;
    try {
      this.engine.close();
    } finally {
      this.link.close();
    }
  }

  private async step<T>(action: () => T, complete: (value: T) => boolean): Promise<T> {
    return await this.enqueue(async () => {
      let value: T;
      let sent: boolean;
      do {
        this.requireOpen();
        value = action();
        sent = await this.flush();
      } while (!complete(value) && sent && !this.closed);
      return value;
    });
  }

  private async flush(): Promise<boolean> {
    let sent = false;
    while (!this.closed) {
      const ciphertext = this.engine.takeOutput();
      if (ciphertext === null) return sent;
      await this.link.write(ciphertext);
      sent = true;
    }
    this.requireOpen();
    return sent;
  }

  private async receive(): Promise<void> {
    this.requireOpen();
    if (this.incoming === undefined) this.incoming = this.feed();
    await this.incoming;
  }

  private async feed(): Promise<void> {
    try {
      if (this.ciphertext === undefined) {
        const bytes = await this.link.read();
        this.requireOpen();
        if (bytes === null || bytes.byteLength === 0 || bytes.byteLength > MAX_READ_BYTES) {
          throw new ProtocolError('closed');
        }
        this.ciphertext = bytes;
        this.ciphertextOffset = 0;
      }
      const buffered = this.ciphertext;
      const end = Math.min(this.ciphertextOffset + BYTE_LIMIT, buffered.byteLength);
      const bytes = end === buffered.byteLength && this.ciphertextOffset === 0 ? buffered :
        buffered.slice(this.ciphertextOffset, end);
      this.ciphertextOffset = end;
      if (end === buffered.byteLength) this.ciphertext = undefined;
      await this.enqueue(async () => {
        this.requireOpen();
        this.engine.feed(bytes);
      });
    } finally {
      this.incoming = undefined;
    }
  }

  private enqueue<T>(action: () => Promise<T>): Promise<T> {
    const running = this.actions.then(action);
    this.actions = running.then(() => {}, () => {});
    return running;
  }

  private requireOpen(): void {
    if (this.closed) throw new ProtocolError('closed');
  }
}
