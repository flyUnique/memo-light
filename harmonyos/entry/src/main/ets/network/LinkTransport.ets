import tls from 'libmemolight_tls.so';
import type { TlsServer } from 'libmemolight_tls.so';
import type { VerifiedPeer } from '../protocol/Pairing';
import { ProtocolError } from '../protocol/Wire';
import type { ByteChannel } from '../protocol/Wire';
import { LinkTlsChannel } from './LinkTlsChannel';
import type { TlsEngine } from './LinkTlsChannel';
import type { HostIdentity } from './HostIdentity';

const TLS_LIMIT_MS = 15_000;

export async function acceptLink(link: ByteChannel, identity: HostIdentity, expires: number,
  waitingForPeer: boolean): Promise<ByteChannel> {
  return await secure(link, expires, waitingForPeer ? 120_000 : TLS_LIMIT_MS,
    (): TlsServer => tls.createServer(identity.certificatePem, identity.privateKeyPem));
}

export async function joinLink(link: ByteChannel, fingerprint: string, expires: number): Promise<VerifiedPeer> {
  const channel = await secure(link, expires, TLS_LIMIT_MS, (): TlsServer => tls.createPinnedClient(fingerprint));
  const peer: VerifiedPeer = { channel: channel, fingerprint: fingerprint };
  return peer;
}

async function secure(link: ByteChannel, expires: number, deadline: number, make: () => TlsServer): Promise<ByteChannel> {
  const timeout = Math.min(deadline, expires * 1000 - Date.now());
  try {
    if (timeout <= 0) throw new ProtocolError('expiredInvitation');
    const native = make();
    const engine: TlsEngine = {
      handshake: (): boolean => native.handshake(),
      feed: (bytes: ArrayBuffer): void => native.feed(bytes),
      read: (): ArrayBuffer | null => native.read(),
      write: (bytes: ArrayBuffer): number => native.write(bytes),
      takeOutput: (): ArrayBuffer | null => native.takeOutput(),
      isClosed: (): boolean => native.isClosed(),
      close: (): void => native.close(),
    };
    const channel = new LinkTlsChannel(link, engine);
    await channel.handshake(timeout);
    return channel;
  } catch (error) {
    link.close();
    if (error instanceof ProtocolError) throw error;
    throw new ProtocolError('identity');
  }
}
