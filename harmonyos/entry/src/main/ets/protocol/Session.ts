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
  'invalidDescriptor' | 'sourceUnavailable' | 'sourceChanged' | 'sourceStorage' | 'rejected' | 'storage';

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

/** Progress snapshots share only an immutable prefix. Materialize indices at result display. */
class FailedIndex {
  readonly index: number;
  readonly previous?: FailedIndex;

  constructor(index: number, previous?: FailedIndex) {
    this.index = index;
    this.previous = previous;
  }
}

export class BatchProgress {
  readonly total: number;
  stored = 0;
  skipped = 0;
  failed = 0;
  private reasons: PhotoFailure[] = [];
  private lastFailure?: FailedIndex;
  stage: PhotoStage = 'idle';
  bytes = 0;
  byteCount = 0;

  constructor(total: number) {
    this.total = total;
  }

  get pending(): number {
    return this.total - this.stored - this.skipped - this.failed;
  }

  get failures(): PhotoFailure[] { return this.reasons.slice(); }

  get hasFailedIndices(): boolean { return this.lastFailure !== undefined; }

  get failedIndices(): number[] {
    const indices: number[] = [];
    for (let step = this.lastFailure; step !== undefined; step = step.previous) indices.push(step.index);
    return indices.reverse();
  }

  copy(stage: PhotoStage = 'idle', bytes = 0, byteCount = 0): BatchProgress {
    const copy = new BatchProgress(this.total);
    copy.stored = this.stored;
    copy.skipped = this.skipped;
    copy.failed = this.failed;
    copy.lastFailure = this.lastFailure;
    copy.reasons = this.reasons;
    copy.stage = stage;
    copy.bytes = bytes;
    copy.byteCount = byteCount;
    return copy;
  }

  markFailure(code: PhotoFailure, index?: number): void {
    if (index !== undefined) this.lastFailure = new FailedIndex(index, this.lastFailure);
    this.failed++;
    this.addFailure(code);
  }

  addFailure(code: PhotoFailure): void {
    if (!this.reasons.includes(code)) this.reasons = this.reasons.concat([code]);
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
export const OFFER_DECISION_MS = 90_000;
const MAX_BATCH_COUNT = 2_147_483_647;
const PROBE_WINDOW = 4;
// Four bodies leave 32 KiB for escaped names, framing and TLS in the 256 KiB socket queue.
export const COMMIT_WINDOW = 4;
// A large body travels alone. Leave one block of the 256 KiB queue for framing and TLS.
export const BODY_WINDOW_BYTES = 3 * BYTE_LIMIT;
const SMALL_PHOTO_LIMIT = 56 * 1024;
const GROUP_BYTE_TARGET = 8 * 1024 * 1024;

class Pending {
  readonly name: RequestName;
  readonly id: string;
  readonly allowed: string[];
  readonly written: Promise<void>;
  readonly promise: Promise<Control>;
  readonly onReply: ((message: Control) => void) | null;
  resolve: (message: Control) => void = () => {};
  reject: (reason: ProtocolError) => void = () => {};

  constructor(name: RequestName, id: string, allowed: string[], written: Promise<void>,
    onReply: ((message: Control) => void) | null) {
    this.name = name;
    this.id = id;
    this.allowed = allowed;
    this.written = written;
    this.onReply = onReply;
    this.promise = new Promise<Control>((resolve, reject) => {
      this.resolve = resolve;
      this.reject = reject;
    });
    // A queued probe or a commit body can still be in flight when the peer disconnects.
    this.written.catch(() => {});
    this.promise.catch(() => {});
  }
}

class PreparedItem {
  photo: PreparedPhoto | null;
  readonly index: number;
  readonly failure: PhotoFailure | null;
  probe: Pending | null = null;
  missing = true;

  constructor(index: number, photo: PreparedPhoto | null, failure: PhotoFailure | null = null) {
    this.index = index;
    this.photo = photo;
    this.failure = failure;
  }

  async dispose(): Promise<void> {
    const photo = this.photo;
    this.photo = null;
    try { await photo?.dispose(); } catch (_) { /* Cleanup cannot undo a receiver receipt. */ }
  }
}

/** An approved connection can offer or receive one batch at a time. The caller controls consent and library I/O. */
export class BackupSession {
  private readonly wire: Wire;
  private readonly library: BackupLibrary;
  private expired = false;
  get reviewExpired(): boolean { return this.expired; }
  private readonly onOffer: OfferHandler;
  private readonly onReceive: ReceiveProgress;
  private readonly onClosed: () => void;
  private readonly worker: Promise<void>;
  private readonly stopping: Promise<void>;
  private finishStopping: () => void = () => {};
  private phase: Phase = 'idle';
  private readonly pending: Pending[] = [];
  private readonly commitWindow: number;
  private readonly bodyReceipts: boolean;
  private incoming: BatchProgress | null = null;
  private requestSequence = 0;
  private notifyClosed = true;

  constructor(wire: Wire, library: BackupLibrary, onOffer: OfferHandler, onReceive: ReceiveProgress,
    onClosed: () => void, commitWindow: number = 1, bodyReceipts: boolean = false) {
    this.commitWindow = commitWindow === COMMIT_WINDOW ? COMMIT_WINDOW : 1;
    this.bodyReceipts = bodyReceipts;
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
    let current: PreparedItem[] = [];
    let upcoming: Promise<PreparedItem[]> | null = null;
    try {
      const decision = await this.request('offerBatch', { total: count }, ['batchDecision', 'batchBusy'], OFFER_WAIT_MS);
      if (decision.name === 'batchBusy') return new SendResult('busy');
      if (!decision.boolean('accepted')) return new SendResult('declined');
      const progress = new BatchProgress(count);
      update(progress.copy());
      upcoming = this.prepareGroup(0, count, prepare);
      let index = 0;
      while (upcoming) {
        update(progress.copy('preparing'));
        current = await upcoming;
        upcoming = null;
        this.ensureOpen();
        index += current.length;
        if (index < count) upcoming = this.prepareGroup(index, count, prepare);
        await this.sendGroup(current, progress, update);
        current = [];
      }
      await this.request('finishBatch', { failed: progress.failed }, ['batchFinished']);
      return new SendResult('completed', progress.copy());
    } catch (error) {
      this.stop();
      if (error instanceof ProtocolError) throw error;
      throw new ProtocolError('network');
    } finally {
      for (const item of current) await item.dispose();
      if (upcoming) {
        for (const item of await upcoming) await item.dispose();
      }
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

  private async prepareGroup(start: number, count: number, prepare: PreparePhoto): Promise<PreparedItem[]> {
    const items: PreparedItem[] = [];
    const cancelled = (): boolean => this.phase === 'closed';
    let bytes = 0;
    for (let index = start; index < count && items.length < PROBE_WINDOW && bytes < GROUP_BYTE_TARGET && !cancelled(); index++) {
      let photo: PreparedPhoto;
      try {
        photo = await prepare(index, cancelled);
      } catch (error) {
        items.push(new PreparedItem(index, null, error instanceof PhotoError ? error.code : 'sourceUnavailable'));
        continue;
      }
      const isValid = isValidDescriptor(photo.descriptor);
      const item = new PreparedItem(index, photo, isValid ? null : 'invalidDescriptor');
      items.push(item);
      if (isValid) bytes += photo.descriptor.byteCount;
      else await item.dispose();
    }
    return items;
  }

  private async sendGroup(items: PreparedItem[], progress: BatchProgress, update: SendProgress): Promise<void> {
    const digests = new Set<string>();
    for (const item of items) {
      const photo = item.photo;
      // A repeated digest is queried after its preceding photo has finished.
      if (!photo || digests.has(photo.descriptor.digest)) continue;
      digests.add(photo.descriptor.digest);
      item.probe = this.beginProbe(item, photo, progress, update);
    }
    const stage = digests.size > 0 ? 'checking' : 'preparing';
    if (digests.size > 0) update(progress.copy(stage));
    // Drain the ordered probe replies before sending any commit frame or body.
    for (const item of items) {
      if (item.failure) {
        progress.markFailure(item.failure, item.index);
        update(progress.copy(stage));
      } else if (item.probe) await this.reply(item.probe);
    }
    if (items.every(item => !item.photo || !item.missing)) update(progress.copy());
    const commits: Pending[] = [];
    for (const item of items) {
      const photo = item.photo;
      if (!photo) continue;
      if (!item.missing) {
        await item.dispose();
        continue;
      }
      const small = photo.descriptor.byteCount <= SMALL_PHOTO_LIMIT;
      // Repeated digests must be probed again after their earlier commit has settled.
      if (!item.probe || !small) await this.drainCommits(commits);
      if (!item.probe) {
        update(progress.copy('checking'));
        await this.reply(this.beginProbe(item, photo, progress, update));
      }
      if (item.missing) {
        commits.push(await this.beginCommit(photo, item.index, progress, update));
      }
      await item.dispose();
      if (!small || commits.length >= this.commitWindow) await this.drainCommits(commits);
    }
    await this.drainCommits(commits);
  }

  private async drainCommits(commits: Pending[]): Promise<void> {
    for (const commit of commits) await this.reply(commit);
    commits.length = 0;
  }

  private beginProbe(item: PreparedItem, photo: PreparedPhoto, progress: BatchProgress, update: SendProgress): Pending {
    return this.beginRequest('probe', { photo: descriptorFields(photo.descriptor) }, ['presence', 'itemError'], reply => {
      item.missing = this.needsUpload(reply, progress, item.index);
      // Publish confirmed items before a later reply or the connection can fail.
      if (!item.missing) update(progress.copy('checking'));
    });
  }

  private needsUpload(probe: Control, progress: BatchProgress, index: number): boolean {
    if (probe.name === 'itemError') {
      progress.markFailure(readFailure(probe), index);
      return false;
    }
    const result = probe.string('result');
    if (result === 'missing') return true;
    if (result !== 'alreadyPresent') throw new ProtocolError('protocol');
    progress.skipped++;
    return false;
  }

  private async beginCommit(photo: PreparedPhoto, index: number, progress: BatchProgress,
    update: SendProgress): Promise<Pending> {
    let completed = false;
    let ended = false;
    const request = this.beginRequest('commit', { photo: descriptorFields(photo.descriptor) },
      ['committed', 'itemError'], (reply: Control) => {
        // Record each matched receipt immediately, even if a later body or acknowledgement fails.
        if (!ended || (!completed && reply.name !== 'itemError')) throw new ProtocolError('protocol');
        if (reply.name === 'itemError') {
          progress.markFailure(completed ? readFailure(reply) : 'sourceUnavailable', index);
        } else {
          const result = reply.string('result');
          if (result === 'stored') progress.stored++;
          else if (result === 'alreadyPresent') progress.skipped++;
          else throw new ProtocolError('protocol');
        }
        update(progress.copy());
      });
    await request.written;
    completed = await this.sendBody(request, photo, progress, update);
    if (completed) update(progress.copy('finalizing', photo.descriptor.byteCount, photo.descriptor.byteCount));
    ended = true;
    await this.wire.send(new Control(completed ? 'endBody' : 'abortBody', { id: request.id }));
    return request;
  }

  private async sendBody(commit: Pending, photo: PreparedPhoto, progress: BatchProgress,
    update: SendProgress): Promise<boolean> {
    let reader: PhotoReader;
    try { reader = await photo.open(); } catch (_) { return false; }
    const total = photo.descriptor.byteCount;
    const meter = new TransferMeter(progress, total, update);
    let sent = 0;
    try {
      meter.report(0);
      while (sent < total) {
        this.ensureOpen();
        const remaining = this.bodyReceipts ? BODY_WINDOW_BYTES - sent % BODY_WINDOW_BYTES : BYTE_LIMIT;
        const expected = Math.min(BYTE_LIMIT, total - sent, remaining);
        let bytes: Uint8Array | null;
        try { bytes = await reader.read(expected); } catch (_) { return false; }
        if (!bytes || bytes.byteLength === 0 || bytes.byteLength > expected) return false;
        const written = this.wire.sendBytes(bytes);
        sent += bytes.byteLength;
        if (this.bodyReceipts && sent < total && sent % BODY_WINDOW_BYTES === 0) {
          // Register before yielding. The final commit stays pending behind this intermediate receipt.
          const receipt = new Pending('commit', commit.id, ['bodyReceived'], written, (message: Control) => {
            if (message.integer('offset') !== sent) throw new ProtocolError('protocol');
          });
          this.pending.unshift(receipt);
          await this.reply(receipt);
        } else {
          await written;
        }
        meter.report(sent);
      }
      return true;
    } finally {
      try { await reader.close(); } catch (_) { /* The snapshot owner retains cleanup responsibility. */ }
    }
  }

  private async request(name: RequestName, fields: Fields, allowed: string[], timeout = IO_TIMEOUT_MS): Promise<Control> {
    return await this.reply(this.beginRequest(name, fields, allowed), timeout);
  }

  private beginRequest(name: RequestName, fields: Fields, allowed: string[], onReply: ((message: Control) => void) | null = null): Pending {
    this.ensureOpen();
    const limit = name === 'probe' ? PROBE_WINDOW : name === 'commit' ? this.commitWindow : 1;
    if (this.pending.length > 0 && (this.pending[0].name !== name || this.pending.length >= limit)) {
      throw new ProtocolError('protocol');
    }
    // Sequence numbers are unique per connection and encoded as UUIDs for v3.
    const id = '00000000-0000-4000-8000-' + (++this.requestSequence).toString(16).padStart(12, '0');
    fields.id = id;
    const request = new Pending(name, id, allowed, this.wire.send(new Control(name, fields)), onReply);
    this.pending.push(request);
    return request;
  }

  private async reply(request: Pending, timeout = IO_TIMEOUT_MS): Promise<Control> {
    await request.written;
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
    ]), OFFER_DECISION_MS, () => {
      this.expired = true;
      this.stop();
    });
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
    const request = this.pending[0];
    if (!request || !request.allowed.includes(message.name) || request.id !== message.id()) throw new ProtocolError('protocol');
    if (request.name === 'offerBatch') {
      this.phase = message.name === 'batchDecision' && message.boolean('accepted') ? 'sending' : 'idle';
    }
    if (request.name === 'finishBatch') this.phase = 'idle';
    request.onReply?.(message);
    this.pending.shift();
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
          if (this.bodyReceipts && frame.bytes.byteLength > BODY_WINDOW_BYTES - count % BODY_WINDOW_BYTES) {
            throw new ProtocolError('protocol');
          }
          count += frame.bytes.byteLength;
          if (writer && !failure) {
            try { await writer.write(frame.bytes); }
            catch (error) { failure = error instanceof PhotoError ? error.code : 'storage'; }
          }
          meter.report(count);
          if (this.bodyReceipts && count < photo.byteCount && count % BODY_WINDOW_BYTES === 0) {
            await this.wire.send(new Control('bodyReceived', { id, offset: count }));
          }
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
    for (const request of this.pending) request.reject(new ProtocolError('closed'));
    this.pending.length = 0;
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
  // Changed-source detail belongs to this sender only. Keep v3 wire codes unchanged.
  const failure = code === 'sourceChanged' || code === 'sourceStorage' ? 'sourceUnavailable' : code;
  return new Control('itemError', { id, failure: { code: failure } });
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
