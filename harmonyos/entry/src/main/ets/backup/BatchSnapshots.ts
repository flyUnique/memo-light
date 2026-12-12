import type { PhotoDescriptor, PhotoReader, PreparedPhoto } from '../protocol/Session';
import { PhotoError } from '../protocol/Session';

interface OriginalIdentity {
  digest: string;
  byteCount: number;
}

/** A picker result, shared by the draft, submitted rows and retries. Holds no file leases. */
export class PhotoSelection {
  readonly uris: string[];
  private readonly originals = new Map<number, OriginalIdentity>();
  submitted: boolean = false;

  constructor(uris: string[]) {
    this.uris = uris.slice();
  }

  get needsReview(): boolean {
    return this.submitted && this.originals.size < this.uris.length;
  }

  matches(index: number, photo: PhotoDescriptor): boolean {
    // Check and record in the same synchronous turn, including simultaneous retries.
    const first = this.originals.get(index);
    if (first !== undefined) return first.digest === photo.digest && first.byteCount === photo.byteCount;
    this.originals.set(index, { digest: photo.digest, byteCount: photo.byteCount });
    return true;
  }
}

class SnapshotEntry {
  readonly borrowers = new Set<number>();
  readonly photo: Promise<PreparedPhoto>;
  readers = 0;

  constructor(prepare: (borrowers: Set<number>) => Promise<PreparedPhoto>) {
    this.photo = Promise.resolve().then(() => prepare(this.borrowers));
  }
}

/** Shares a snapshot while a recipient prepares or reads that selection index. */
export class BatchSnapshots {
  private readonly recipients: Set<number>;
  private readonly entries = new Map<number, SnapshotEntry>();
  private readonly selection: PhotoSelection;
  private readonly prepare: (index: number, cancelled: () => boolean) => Promise<PreparedPhoto>;
  private readonly isConnected: (recipient: number) => boolean;

  constructor(recipients: number[], prepare: (index: number, cancelled: () => boolean) => Promise<PreparedPhoto>,
    isConnected: (recipient: number) => boolean, selection: PhotoSelection = new PhotoSelection([])) {
    this.recipients = new Set(recipients);
    this.prepare = prepare;
    this.isConnected = isConnected;
    this.selection = selection;
  }

  async borrow(index: number, recipient: number): Promise<PreparedPhoto> {
    if (!this.recipients.has(recipient)) {
      throw new Error('Recipient closed');
    }
    const entry = this.entries.get(index) ?? new SnapshotEntry((borrowers: Set<number>) =>
      this.prepareSnapshot(index, () => this.hasNoConnectedBorrower(borrowers)));
    this.entries.set(index, entry);
    if (entry.borrowers.has(recipient)) throw new Error('Recipient already holds this photo');
    entry.borrowers.add(recipient);
    try {
      const photo = await entry.photo;
      if (!entry.borrowers.has(recipient)) throw new Error('Recipient closed');
      let held = true;
      return {
        descriptor: photo.descriptor,
        open: async () => {
          if (!held) throw new Error('Snapshot lease closed');
          return await this.open(index, entry, photo, recipient);
        },
        dispose: async () => {
          if (!held) return;
          held = false;
          await this.release(index, entry, recipient);
        }
      };
    } catch (error) {
      await this.release(index, entry, recipient);
      throw error as Error;
    }
  }

  async withdraw(recipient: number): Promise<void> {
    if (!this.recipients.delete(recipient)) {
      return;
    }
    const releases: Promise<void>[] = [];
    this.entries.forEach((entry: SnapshotEntry, index: number) => {
      releases.push(this.release(index, entry, recipient));
    });
    await Promise.all(releases);
  }

  private hasNoConnectedBorrower(borrowers: Set<number>): boolean {
    for (const recipient of borrowers) {
      if (this.isConnected(recipient)) return false;
    }
    return true;
  }

  private async prepareSnapshot(index: number, cancelled: () => boolean): Promise<PreparedPhoto> {
    const photo = await this.prepare(index, cancelled);
    const abandoned = cancelled();
    if (abandoned || !this.selection.matches(index, photo.descriptor)) {
      await photo.dispose();
      throw new PhotoError(abandoned ? 'sourceUnavailable' : 'sourceChanged');
    }
    return photo;
  }

  private async open(index: number, entry: SnapshotEntry, photo: PreparedPhoto, recipient: number): Promise<PhotoReader> {
    if (!entry.borrowers.has(recipient)) throw new Error('Snapshot lease closed');
    entry.readers++;
    try {
      const reader = await photo.open();
      let open = true;
      return {
        read: (maxBytes: number) => reader.read(maxBytes),
        close: async () => {
          if (!open) return;
          open = false;
          try { await reader.close(); } finally { await this.releaseReader(index, entry); }
        }
      };
    } catch (error) {
      await this.releaseReader(index, entry);
      throw error as Error;
    }
  }

  private async releaseReader(index: number, entry: SnapshotEntry): Promise<void> {
    entry.readers--;
    await this.discardIfUnused(index, entry);
  }

  private async release(index: number, entry: SnapshotEntry, recipient: number): Promise<void> {
    if (entry.borrowers.delete(recipient)) await this.discardIfUnused(index, entry);
  }

  private async discardIfUnused(index: number, entry: SnapshotEntry): Promise<void> {
    if (entry.borrowers.size !== 0 || entry.readers !== 0) return;
    this.entries.delete(index);
    const photo = await entry.photo.catch(() => undefined);
    if (photo !== undefined) {
      await photo.dispose();
    }
  }
}
