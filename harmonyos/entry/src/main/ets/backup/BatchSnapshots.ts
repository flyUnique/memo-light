import type { PreparedPhoto } from '../protocol/Session';

class SnapshotEntry {
  readonly pending: Set<number>;
  readonly photo: Promise<PreparedPhoto>;

  constructor(photo: Promise<PreparedPhoto>, recipients: Set<number>) {
    this.photo = photo;
    this.pending = new Set(recipients);
  }
}

/** Owns one snapshot per selection index and gives each recipient a fresh reader. */
export class BatchSnapshots {
  private readonly recipients: Set<number>;
  private readonly entries = new Map<number, SnapshotEntry>();
  private readonly prepare: (index: number, cancelled: () => boolean) => Promise<PreparedPhoto>;
  private readonly isConnected: (recipient: number) => boolean;

  constructor(recipients: number[], prepare: (index: number, cancelled: () => boolean) => Promise<PreparedPhoto>,
    isConnected: (recipient: number) => boolean) {
    this.recipients = new Set(recipients);
    this.prepare = prepare;
    this.isConnected = isConnected;
  }

  async borrow(index: number, recipient: number): Promise<PreparedPhoto> {
    if (!this.recipients.has(recipient)) {
      throw new Error('Recipient closed');
    }
    let entry = this.entries.get(index);
    if (entry === undefined) {
      entry = new SnapshotEntry(this.prepare(index, () => this.hasNoConnectedRecipient()), this.recipients);
      this.entries.set(index, entry);
    }
    const photo = await entry.photo;
    return {
      descriptor: photo.descriptor,
      open: () => photo.open(),
      dispose: () => this.release(index, recipient)
    };
  }

  async withdraw(recipient: number): Promise<void> {
    if (!this.recipients.delete(recipient)) {
      return;
    }
    for (const index of Array.from(this.entries.keys())) {
      await this.release(index, recipient);
    }
  }

  private hasNoConnectedRecipient(): boolean {
    for (const recipient of this.recipients) {
      if (this.isConnected(recipient)) return false;
    }
    return true;
  }

  private async release(index: number, recipient: number): Promise<void> {
    const entry = this.entries.get(index);
    if (entry === undefined || !entry.pending.delete(recipient) || entry.pending.size !== 0) {
      return;
    }
    this.entries.delete(index);
    const photo = await entry.photo.catch(() => undefined);
    if (photo !== undefined) {
      await photo.dispose();
    }
  }
}
