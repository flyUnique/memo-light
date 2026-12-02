import { BYTE_LIMIT, Control, IO_TIMEOUT_MS, ProtocolError, Wire, before, encodeUTF8 } from './Wire';
import type { Fields } from './Wire';

export interface PhotoDescriptor {
  digest: string;
  byteCount: number;
  displayName: string;
}

export interface PhotoReader {
  /** Returns at most maxBytes, at the current sequential offset. */
  read(maxBytes: number): Promise<Uint8Array | null>;
  close(): Promise<void>;
}

export interface PreparedPhoto {
  descriptor: PhotoDescriptor;
  open(): Promise<PhotoReader>;
  dispose(): Promise<void>;
}

export interface IncomingPhoto {
  write(bytes: Uint8Array): Promise<void>;
  /** Verifies bytes and atomically publishes the original. True means stored, false means already present. */
  commit(): Promise<boolean>;
  abort(): Promise<void>;
}

export interface BackupLibrary {
  /** Checks the selected backup library's verified originals. */
  contains(photo: PhotoDescriptor): Promise<boolean>;
  begin(photo: PhotoDescriptor): Promise<IncomingPhoto>;
}

export type PhotoFailure = 'integrity' | 'unsupportedFormat' | 'corruptBackup' | 'incompatibleLibrary' |
  'invalidDescriptor' | 'sourceUnavailable' | 'rejected' | 'storage';

export class PhotoError extends Error {
  readonly code: PhotoFailure;

  constructor(code: PhotoFailure) {
    super(code);
    this.code = code;
  }
}

export function isValidDescriptor(photo: PhotoDescriptor): boolean {
  if (!/^[0-9a-f]{64}$/.test(photo.digest) || !Number.isSafeInteger(photo.byteCount) || photo.byteCount <= 0 ||
    photo.displayName.length === 0 || photo.displayName.length > 1024) return false;
  try { return encodeUTF8(photo.displayName).byteLength <= 1024; } catch (_) { return false; }
}

export type PhotoStage = 'preparing' | 'checking' | 'transferring' | 'finalizing' | 'idle';

export class BatchProgress {
  readonly total: number;
  stored = 0;
  skipped = 0;
  failed = 0;
  failures: PhotoFailure[] = [];
  stage: PhotoStage = 'idle';
  bytes = 0;
  byteCount = 0;

  constructor(total: number) {
    this.total = total;
  }

  get pending(): number {
    return this.total - this.stored - this.skipped - this.failed;
  }

  copy(stage: PhotoStage = 'idle', bytes = 0, byteCount = 0): BatchProgress {
    const copy = new BatchProgress(this.total);
    copy.stored = this.stored;
    copy.skipped = this.skipped;
    copy.failed = this.failed;
    copy.failures = this.failures.slice();
    copy.stage = stage;
    copy.bytes = bytes;
    copy.byteCount = byteCount;
    return copy;
  }

  markFailure(code: PhotoFailure): void {
    this.failed++;
    this.addFailure(code);
  }

  addFailure(code: PhotoFailure): void {
    if (!this.failures.includes(code)) this.failures.push(code);
  }
}

export type SendKind = 'completed' | 'declined' | 'busy';

export class SendResult {
  readonly kind: SendKind;
  readonly progress: BatchProgress | null;

  constructor(kind: SendKind, progress: BatchProgress | null = null) {
    this.kind = kind;
    this.progress = progress;
  }
}

export type ReceiveDecision = 'accept' | 'decline' | 'busy';
export type OfferHandler = (count: number) => Promise<ReceiveDecision | boolean>;
export type ReceiveProgress = (progress: BatchProgress, finished: boolean) => void;
export type SendProgress = (progress: BatchProgress) => void;
export type PreparePhoto = (index: number, cancelled: () => boolean) => Promise<PreparedPhoto>;

type Phase = 'idle' | 'offering' | 'sending' | 'reviewing' | 'receiving' | 'closed';
type RequestName = 'offerBatch' | 'probe' | 'commit' | 'finishBatch';
const OFFER_WAIT_MS = 100_000;
const OFFER_DECISION_MS = 90_000;
const MAX_BATCH_COUNT = 2_147_483_647;

class Pending {
  readonly name: RequestName;
  readonly id: string;
  readonly allowed: string[];
  readonly promise: Promise<Control>;
  resolve: (message: Control) => void = () => {};
  reject: (reason: ProtocolError) => void = () => {};

  constructor(name: RequestName, id: string, allowed: string[]) {
    this.name = name;
    this.id = id;
    this.allowed = allowed;
    this.promise = new Promise<Control>((resolve, reject) => {
      this.resolve = resolve;
      this.reject = reject;
    });
    // The peer can disconnect while a commit body is still being written.
    this.promise.catch(() => {});
  }
}

/** An approved connection can offer or receive one batch at a time. The caller controls consent and library I/O. */
export class BackupSession {
  private readonly wire: Wire;
  private readonly library: BackupLibrary;
  private readonly onOffer: OfferHandler;
  private readonly onReceive: ReceiveProgress;
  private readonly onClosed: () => void;
  private readonly worker: Promise<void>;
  private readonly stopping: Promise<void>;
  private finishStopping: () => void = () => {};
  private phase: Phase = 'idle';
  private pending: Pending | null = null;
  private incoming: BatchProgress | null = null;
  private requestSequence = 0;
  private notifyClosed = true;

  constructor(wire: Wire, library: BackupLibrary, onOffer: OfferHandler, onReceive: ReceiveProgress, onClosed: () => void) {
    this.wire = wire;
    this.library = library;
    this.onOffer = onOffer;
    this.onReceive = onReceive;
    this.onClosed = onClosed;
    this.stopping = new Promise(resolve => { this.finishStopping = resolve; });
    this.worker = this.readLoop();
  }

  async send(count: number, prepare: PreparePhoto, update: SendProgress = () => {}): Promise<SendResult> {
    if (!validCount(count)) throw new ProtocolError('protocol');
    this.ensureOpen();
    if (this.phase !== 'idle') return new SendResult('busy');
    this.phase = 'offering';
    try {
      const decision = await this.request('offerBatch', { total: count }, ['batchDecision', 'batchBusy'], null, OFFER_WAIT_MS);
      if (decision.name === 'batchBusy') return new SendResult('busy');
      if (!decision.boolean('accepted')) return new SendResult('declined');
      const progress = new BatchProgress(count);
      update(progress.copy());
      for (let index = 0; index < count; index++) {
        this.ensureOpen();
        await this.sendPhoto(index, prepare, progress, update);
        update(progress.copy());
      }
      await this.request('finishBatch', { failed: progress.failed }, ['batchFinished']);
      return new SendResult('completed', progress.copy());
    } catch (error) {
      this.stop();
      if (error instanceof ProtocolError) throw error;
      throw new ProtocolError('network');
    }
  }

  close(): void {
    this.notifyClosed = false;
    this.stop();
  }

  async closeAndWait(): Promise<void> {
    this.close();
    await this.worker;
  }

  private async sendPhoto(index: number, prepare: PreparePhoto, progress: BatchProgress, update: SendProgress): Promise<void> {
    let photo: PreparedPhoto;
    update(progress.copy('preparing'));
    try {
      photo = await prepare(index, () => this.phase === 'closed');
    } catch (error) {
      progress.markFailure(error instanceof PhotoError ? error.code : 'sourceUnavailable');
      return;
    }
    try {
      this.ensureOpen();
      if (!isValidDescriptor(photo.descriptor)) throw new PhotoError('invalidDescriptor');
      update(progress.copy('checking'));
      const probe = await this.request('probe', { photo: descriptorFields(photo.descriptor) }, ['presence', 'itemError']);
      if (probe.name === 'itemError') throw new PhotoError(readFailure(probe));
      const result = probe.string('result');
      if (result === 'alreadyPresent') progress.skipped++;
      else if (result === 'missing') {
        if (await this.upload(photo, progress, update)) progress.stored++;
        else progress.skipped++;
      } else throw new ProtocolError('protocol');
    } catch (error) {
      if (error instanceof PhotoError) progress.markFailure(error.code);
      else throw error;
    } finally {
      try { await photo.dispose(); } catch (_) { /* A local cleanup failure cannot undo a receiver receipt. */ }
    }
  }

  private async upload(photo: PreparedPhoto, progress: BatchProgress, update: SendProgress): Promise<boolean> {
    let completed = false;
    const reply = await this.request('commit', { photo: descriptorFields(photo.descriptor) }, ['committed', 'itemError'], async id => {
      completed = await this.sendBody(photo, progress, update);
      await this.wire.send(new Control(completed ? 'endBody' : 'abortBody', { id }));
      if (completed) update(progress.copy('finalizing', photo.descriptor.byteCount, photo.descriptor.byteCount));
    });
    if (!completed) throw new PhotoError('sourceUnavailable');
    if (reply.name === 'itemError') throw new PhotoError(readFailure(reply));
    const result = reply.string('result');
    if (result !== 'stored' && result !== 'alreadyPresent') throw new ProtocolError('protocol');
    return result === 'stored';
  }

  private async sendBody(photo: PreparedPhoto, progress: BatchProgress, update: SendProgress): Promise<boolean> {
    let reader: PhotoReader;
    try { reader = await photo.open(); } catch (_) { return false; }
    const total = photo.descriptor.byteCount;
    const meter = new TransferMeter(progress, total, update);
    let sent = 0;
    try {
      meter.report(0);
      while (sent < total) {
        this.ensureOpen();
        const expected = Math.min(BYTE_LIMIT, total - sent);
        let bytes: Uint8Array | null;
        try { bytes = await reader.read(expected); } catch (_) { return false; }
        if (!bytes || bytes.byteLength === 0 || bytes.byteLength > expected) return false;
        await this.wire.sendBytes(bytes);
        sent += bytes.byteLength;
        meter.report(sent);
      }
      return true;
    } finally {
      try { await reader.close(); } catch (_) { /* The snapshot owner retains cleanup responsibility. */ }
    }
  }

  private async request(name: RequestName, fields: Fields, allowed: string[], body: ((id: string) => Promise<void>) | null = null,
    timeout = IO_TIMEOUT_MS): Promise<Control> {
    this.ensureOpen();
    if (this.pending) throw new ProtocolError('protocol');
    // Sequence numbers are unique per connection and encoded as UUIDs for v3.
    const id = '00000000-0000-4000-8000-' + (++this.requestSequence).toString(16).padStart(12, '0');
    const request = new Pending(name, id, allowed);
    this.pending = request;
    fields.id = id;
    await this.wire.send(new Control(name, fields));
    if (body) await body(id);
    return await before(() => request.promise, timeout, () => this.stop());
  }

  private async readLoop(): Promise<void> {
    try {
      while (this.phase !== 'closed') {
        const timeout = this.phase === 'receiving' ? IO_TIMEOUT_MS : 0;
        const message = await this.wire.control(timeout);
        this.ensureOpen();
        await this.handle(message);
      }
    } catch (_) {
      // A malformed or interrupted session is closed before notifying its owner.
    } finally {
      this.stop();
      if (this.notifyClosed) this.onClosed();
    }
  }

  private async handle(message: Control): Promise<void> {
    switch (message.name) {
      case 'offerBatch': await this.handleOffer(message); break;
      case 'probe':
      case 'commit': await this.receivePhoto(message); break;
      case 'finishBatch': await this.finishReceiving(message); break;
      default: this.handleReply(message);
    }
  }

  private async handleOffer(message: Control): Promise<void> {
    const id = message.id();
    const count = message.integer('total');
    if (!validCount(count)) throw new ProtocolError('protocol');
    if (this.phase === 'offering') {
      await this.wire.send(new Control('batchBusy', { id }));
      return;
    }
    if (this.phase !== 'idle') throw new ProtocolError('protocol');
    this.phase = 'reviewing';
    this.decideOffer(id, count).catch(() => this.stop());
  }

  private async decideOffer(id: string, count: number): Promise<void> {
    const decision = await before(() => Promise.race([
      this.onOffer(count), this.stopping.then(() => false),
    ]), OFFER_DECISION_MS, () => this.stop());
    if (this.phase !== 'reviewing') return;
    const accepted = decision === true || decision === 'accept';
    this.phase = accepted ? 'receiving' : 'idle';
    if (accepted) {
      this.incoming = new BatchProgress(count);
      this.onReceive(this.incoming.copy(), false);
    }
    await this.wire.send(decision === 'busy' ? new Control('batchBusy', { id }) :
      new Control('batchDecision', { id, accepted }));
  }

  private handleReply(message: Control): void {
    const request = this.pending;
    if (!request || !request.allowed.includes(message.name) || request.id !== message.id()) throw new ProtocolError('protocol');
    if (request.name === 'offerBatch') {
      this.phase = message.name === 'batchDecision' && message.boolean('accepted') ? 'sending' : 'idle';
    }
    if (request.name === 'finishBatch') this.phase = 'idle';
    this.pending = null;
    request.resolve(message);
  }

  private async receivePhoto(message: Control): Promise<void> {
    const progress = this.incoming;
    if (this.phase !== 'receiving' || !progress || progress.pending <= 0) throw new ProtocolError('protocol');
    const id = message.id();
    const photo = readDescriptor(message);
    let reply: Control;
    if (message.name === 'commit') {
      if (photo.byteCount <= 0) throw new ProtocolError('protocol');
      reply = await this.receiveBody(id, photo, progress);
    } else {
      try {
        if (!isValidDescriptor(photo)) throw new PhotoError('invalidDescriptor');
        this.onReceive(progress.copy('checking'), false);
        const present = await this.library.contains(photo);
        reply = new Control('presence', { id, result: present ? 'alreadyPresent' : 'missing' });
      } catch (error) {
        reply = itemError(id, error instanceof PhotoError ? error.code : 'storage');
      }
    }
    this.ensureOpen();
    if (reply.name === 'itemError') progress.markFailure(readFailure(reply));
    else if (reply.string('result') === 'alreadyPresent') progress.skipped++;
    else if (reply.string('result') === 'stored') progress.stored++;
    await this.wire.send(reply);
    this.onReceive(progress.copy(), false);
  }

  private async receiveBody(id: string, photo: PhotoDescriptor, progress: BatchProgress): Promise<Control> {
    let writer: IncomingPhoto | null = null;
    let failure: PhotoFailure | null = null;
    let committed = false;
    if (isValidDescriptor(photo)) {
      try { writer = await this.library.begin(photo); }
      catch (error) { failure = error instanceof PhotoError ? error.code : 'storage'; }
    } else failure = 'invalidDescriptor';
    const meter = new TransferMeter(progress, photo.byteCount, (update) => this.onReceive(update, false));
    let count = 0;
    try {
      meter.report(0);
      while (true) {
        const frame = await this.wire.read(IO_TIMEOUT_MS);
        if (frame.bytes) {
          if (frame.bytes.byteLength > photo.byteCount - count) throw new ProtocolError('protocol');
          count += frame.bytes.byteLength;
          if (writer && !failure) {
            try { await writer.write(frame.bytes); }
            catch (error) { failure = error instanceof PhotoError ? error.code : 'storage'; }
          }
          meter.report(count);
          continue;
        }
        const control = frame.control;
        if (!control || control.id() !== id) throw new ProtocolError('protocol');
        if (control.name === 'abortBody') return itemError(id, 'sourceUnavailable');
        if (control.name !== 'endBody' || count !== photo.byteCount) throw new ProtocolError('protocol');
        break;
      }
      if (failure || !writer) return itemError(id, failure ?? 'storage');
      this.ensureOpen();
      this.onReceive(progress.copy('finalizing', count, photo.byteCount), false);
      try {
        const stored = await writer.commit();
        committed = true;
        return new Control('committed', { id, result: stored ? 'stored' : 'alreadyPresent' });
      } catch (error) {
        return itemError(id, error instanceof PhotoError ? error.code : 'storage');
      }
    } finally {
      if (writer && !committed) {
        try { await writer.abort(); } catch (_) { /* The library owns cleanup of its partial file. */ }
      }
    }
  }

  private async finishReceiving(message: Control): Promise<void> {
    const progress = this.incoming;
    if (this.phase !== 'receiving' || !progress) throw new ProtocolError('protocol');
    const id = message.id();
    const failed = message.integer('failed');
    if (failed < progress.failed || failed !== progress.total - progress.stored - progress.skipped) throw new ProtocolError('protocol');
    if (failed > progress.failed) progress.addFailure('sourceUnavailable');
    progress.failed = failed;
    this.incoming = null;
    this.phase = 'idle';
    // Queue the acknowledgement before an application callback can offer the next batch.
    await this.wire.send(new Control('batchFinished', { id }));
    this.onReceive(progress.copy(), true);
  }

  private ensureOpen(): void {
    if (this.phase === 'closed') throw new ProtocolError('closed');
  }

  private stop(): void {
    if (this.phase === 'closed') return;
    this.phase = 'closed';
    this.wire.close();
    this.finishStopping();
    this.pending?.reject(new ProtocolError('closed'));
    this.pending = null;
    this.incoming = null;
  }
}

class TransferMeter {
  private readonly progress: BatchProgress;
  private readonly total: number;
  private readonly update: SendProgress;
  private last = 0;

  constructor(progress: BatchProgress, total: number, update: SendProgress) {
    this.progress = progress;
    this.total = total;
    this.update = update;
  }

  report(bytes: number): void {
    const now = Date.now();
    if (bytes !== 0 && bytes !== this.total && now - this.last < 150) return;
    this.last = now;
    this.update(this.progress.copy('transferring', bytes, this.total));
  }
}

function validCount(count: number): boolean {
  return Number.isInteger(count) && count > 0 && count <= MAX_BATCH_COUNT;
}

function descriptorFields(photo: PhotoDescriptor): Fields {
  return { digest: photo.digest, byteCount: photo.byteCount, displayName: photo.displayName };
}

function readDescriptor(message: Control): PhotoDescriptor {
  const payload = new Control('photo', message.object('photo'));
  return { digest: payload.string('digest'), byteCount: payload.integer('byteCount'), displayName: payload.string('displayName') };
}

function itemError(id: string, code: PhotoFailure): Control {
  return new Control('itemError', { id, failure: { code } });
}

function readFailure(reply: Control): PhotoFailure {
  const code = new Control('failure', reply.object('failure')).string('code');
  switch (code) {
    case 'integrity':
    case 'unsupportedFormat':
    case 'corruptBackup':
    case 'incompatibleLibrary':
    case 'invalidDescriptor':
    case 'sourceUnavailable':
    case 'storage': return code;
    default: return 'rejected';
  }
}
