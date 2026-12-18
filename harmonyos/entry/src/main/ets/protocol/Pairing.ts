import { Invitation, equalKey, checkLocalCandidate } from './Invitation';
import { BackupSession, BODY_WINDOW_BYTES, COMMIT_WINDOW } from './Session';
import type { BackupLibrary, ReceiveProgress, OfferHandler } from './Session';
import { Control, ProtocolError, SESSION_VERSION, Wire, before } from './Wire';
import type { ByteChannel } from './Wire';
import type { NearbyDigest, NearbyOffer } from './NearbyOffer';

/** Produced by an established TLS 1.3 connection. The fingerprint is the actual leaf DER SHA-256 in Base64. */
export interface VerifiedPeer {
  channel: ByteChannel;
  fingerprint: string;
}

const JOIN_TIMEOUT_MS = 15_000;
const CANDIDATE_TIMEOUT_MS = 5_000;
const APPROVAL_TIMEOUT_MS = 120_000;

/** Sends the one-time token only after the encrypted peer's leaf fingerprint matches. */
export async function joinInvitation(invitation: Invitation, peer: VerifiedPeer): Promise<PairingConnection> {
  return await joinPeer(peer, invitation,
    new Control('hello', { version: SESSION_VERSION, token: invitation.token }));
}

export async function joinNearby(offer: NearbyOffer, peer: VerifiedPeer, nonce: string,
  digest: NearbyDigest): Promise<PairingConnection> {
  try {
    return await joinPeer(peer, offer, offer.hello(nonce),
      await offer.verification(nonce, digest));
  } catch (error) {
    peer.channel.close();
    throw error;
  }
}

async function joinPeer(peer: VerifiedPeer, invitation: Invitation | NearbyOffer, hello: Control,
  verificationCode?: string): Promise<PairingConnection> {
  const invitationId = invitation.id;
  const expiresAt = invitation.expiresAt;
  const wire = new Wire(peer.channel);
  try {
    if (!equalKey(invitation.fingerprint, peer.fingerprint)) throw new ProtocolError('identity');
    const reply = await before(async () => {
      // On skewed clocks ask the pinned host about this exact invitation before
      // disclosing a token or nonce. An older peer cannot authorize this fallback.
      if (expiresAt * 1000 <= Date.now()) {
        if (invitation instanceof Invitation && invitation.channel !== 'lan') throw new ProtocolError('expiredInvitation');
        checkLocalCandidate(expiresAt);
        await wire.send(new Control('checkInvitation', { id: invitationId, expiresAt, version: SESSION_VERSION }));
        const status = await wire.control();
        if (status.name === 'expiredInvitation') throw new ProtocolError('expiredInvitation');
        if (status.name !== 'invitationCurrent' || status.string('id') !== invitationId ||
          status.integer('expiresAt') !== expiresAt) throw new ProtocolError('clockMismatch');
      }
      await wire.send(hello);
      return await wire.control();
    }, JOIN_TIMEOUT_MS, () => wire.close());
    switch (reply.name) {
      case 'accepted':
        if (reply.integer('version') !== SESSION_VERSION) throw new ProtocolError('version');
        return new PairingConnection(wire, invitationId, verificationCode);
      case 'incompatibleVersion': throw new ProtocolError('version');
      case 'expiredInvitation': throw new ProtocolError('expiredInvitation');
      case 'rejectedInvitation': throw new ProtocolError('invalidInvitation');
      default: throw new ProtocolError('protocol');
    }
  } catch (error) {
    wire.close();
    if (error instanceof ProtocolError) throw error;
    throw new ProtocolError('network');
  }
}

/** Authenticates only candidates from this invitation's TLS 1.3 server. The platform owns the listener. */
export class HostInvitation {
  private readonly invitation: Invitation;
  private readonly pending = new Set<Wire>();
  private consumed = false;
  private cancelled = false;
  private nearby?: NearbyOffer;
  private digest?: NearbyDigest;
  private nearbyOnly = false;

  constructor(invitation: Invitation) {
    this.invitation = invitation;
  }

  allowNearby(offer: NearbyOffer, digest: NearbyDigest, nearbyOnly: boolean): void {
    if (offer.id !== this.invitation.id || !equalKey(offer.fingerprint, this.invitation.fingerprint) ||
      offer.expiresAt !== this.invitation.expiresAt) throw new ProtocolError('invalidInvitation');
    this.nearby = offer;
    this.digest = digest;
    this.nearbyOnly = nearbyOnly;
  }

  async accept(secureChannel: ByteChannel): Promise<PairingConnection> {
    const wire = new Wire(secureChannel);
    try {
      if (this.cancelled || this.consumed) throw new ProtocolError('closed');
      const remainingMs = Math.ceil(this.invitation.expiresAt * 1000 - Date.now());
      if (remainingMs <= 0) throw new ProtocolError('expiredInvitation');
      if (this.pending.size >= 8) throw new ProtocolError('busy');
      this.pending.add(wire);
      const hello = await before(async () => {
        const first = await wire.control();
        if (first.name !== 'checkInvitation') return first;
        if (this.cancelled || this.consumed) throw new ProtocolError('closed');
        const id = this.invitation.id;
        const expiresAt = this.invitation.expiresAt;
        if (this.invitation.channel !== 'lan' || first.integer('version') !== SESSION_VERSION ||
          first.string('id') !== id || first.integer('expiresAt') !== expiresAt || expiresAt * 1000 <= Date.now()) {
          await wire.send(new Control('expiredInvitation'));
          throw new ProtocolError('expiredInvitation');
        }
        await wire.send(new Control('invitationCurrent', { id, expiresAt }));
        return await wire.control();
      }, Math.min(CANDIDATE_TIMEOUT_MS, remainingMs), () => wire.close());
      if (this.cancelled || this.consumed) throw new ProtocolError('closed');
      let verificationCode: string | undefined;
      const nearby = this.nearby;
      const digest = this.digest;
      if (hello.name === 'nearbyHello' && nearby !== undefined && digest !== undefined) {
        verificationCode = await nearby.verification(hello.string('nonce'), digest);
      } else if (hello.name !== 'hello' || this.nearbyOnly || !equalKey(this.invitation.token, hello.string('token'))) {
        await wire.send(new Control('rejectedInvitation'));
        throw new ProtocolError('invalidInvitation');
      }
      if (hello.integer('version') !== SESSION_VERSION) {
        await wire.send(new Control('incompatibleVersion'));
        throw new ProtocolError('version');
      }
      if (this.cancelled || this.consumed) throw new ProtocolError('closed');
      if (this.invitation.expiresAt * 1000 <= Date.now()) {
        await wire.send(new Control('expiredInvitation'));
        throw new ProtocolError('expiredInvitation');
      }
      this.consumed = true;
      this.pending.forEach(candidate => { if (candidate !== wire) candidate.close(); });
      await wire.send(new Control('accepted', { version: SESSION_VERSION }));
      if (this.cancelled) throw new ProtocolError('closed');
      return new PairingConnection(wire, this.invitation.id, verificationCode);
    } catch (error) {
      wire.close();
      if (error instanceof ProtocolError) throw error;
      throw new ProtocolError('network');
    } finally {
      this.pending.delete(wire);
    }
  }

  /** Revokes unused candidates. An accepted connection has its own lifetime. */
  cancel(): void {
    this.cancelled = true;
    this.pending.forEach(candidate => candidate.close());
    this.pending.clear();
  }
}

export class PairingConnection {
  private readonly wire: Wire;
  readonly displayId: string;
  readonly verificationCode?: string;
  private state = 'pending';
  private commitWindow: number = 1;
  private bodyReceipts = false;
  private session: BackupSession | null = null;

  constructor(wire: Wire, invitationId: string, verificationCode?: string) {
    this.displayId = invitationId.substring(0, 6).toUpperCase();
    this.wire = wire;
    this.verificationCode = verificationCode;
  }

  /** Call after the local user confirms pairing. This waits for the other device's confirmation. */
  async approve(): Promise<void> {
    if (this.state !== 'pending') throw new ProtocolError('closed');
    this.state = 'approving';
    try {
      const ready = await before(async () => {
        await this.wire.send(new Control('ready', {
          requiresBatch: true, commitWindow: COMMIT_WINDOW, bodyWindow: BODY_WINDOW_BYTES
        }));
        return await this.wire.control();
      }, APPROVAL_TIMEOUT_MS, () => this.close());
      if (this.state !== 'approving') throw new ProtocolError('closed');
      if (ready.name !== 'ready' || !ready.boolean('requiresBatch')) throw new ProtocolError('version');
      if (ready.fields['commitWindow'] === COMMIT_WINDOW) this.commitWindow = COMMIT_WINDOW;
      this.bodyReceipts = ready.fields['bodyWindow'] === BODY_WINDOW_BYTES;
      this.state = 'approved';
    } catch (error) {
      this.close();
      if (error instanceof ProtocolError) throw error;
      throw new ProtocolError('network');
    }
  }

  /** Transfers frame-reading ownership to one bidirectional session. Both devices must have approved. */
  start(library: BackupLibrary, onOffer: OfferHandler,
    onReceive: ReceiveProgress = () => {}, onClosed: () => void = () => {}): BackupSession {
    if (this.state !== 'approved') throw new ProtocolError('closed');
    this.state = 'started';
    this.session = new BackupSession(this.wire, library, onOffer, onReceive, onClosed, this.commitWindow, this.bodyReceipts);
    return this.session;
  }

  close(): void {
    this.state = 'closed';
    if (this.session) this.session.close();
    else this.wire.close();
  }
}
