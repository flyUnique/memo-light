import type { ByteChannel } from '../protocol/Wire';

const MAX_QUEUED_BYTES = 256 * 1024;
const MAX_QUEUED_CHUNKS = 256;

export class BufferedByteChannel implements ByteChannel {
  private readonly chunks: ArrayBuffer[] = [];
  private queuedBytes = 0;
  private ended = false;
  private closed = false;
  private waiting?: (bytes: ArrayBuffer | null) => void;
  private readonly send: (bytes: ArrayBuffer) => Promise<void>;
  private readonly release: () => void;

  constructor(send: (bytes: ArrayBuffer) => Promise<void>, release: () => void) {
    this.send = send;
    this.release = release;
  }

  get isOpen(): boolean { return !this.ended; }

  push(bytes: ArrayBuffer): void {
    if (this.ended || bytes.byteLength === 0) return;
    if (bytes.byteLength > MAX_QUEUED_BYTES) {
      this.close();
      return;
    }
    if (this.waiting) {
      const waiting = this.waiting;
      this.waiting = undefined;
      waiting(bytes);
    } else if (this.queuedBytes + bytes.byteLength > MAX_QUEUED_BYTES || this.chunks.length >= MAX_QUEUED_CHUNKS) {
      this.close();
    } else {
      this.chunks.push(bytes);
      this.queuedBytes += bytes.byteLength;
    }
  }

  async read(): Promise<ArrayBuffer | null> {
    const bytes = this.chunks.shift();
    if (bytes) {
      this.queuedBytes -= bytes.byteLength;
      return bytes;
    }
    if (this.ended) return null;
    if (this.waiting) throw new Error('连接已有读取任务。');
    return new Promise<ArrayBuffer | null>((resolve) => { this.waiting = resolve; });
  }

  async write(bytes: ArrayBuffer): Promise<void> {
    if (this.ended) throw new Error('连接已结束。');
    await this.send(bytes);
  }

  end(): void {
    this.ended = true;
    const waiting = this.waiting;
    this.waiting = undefined;
    waiting?.(null);
  }

  close(): void {
    if (this.closed) return;
    this.closed = true;
    this.chunks.length = 0;
    this.queuedBytes = 0;
    this.end();
    this.release();
  }
}
