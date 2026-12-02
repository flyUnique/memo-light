import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { cert } from '@kit.DeviceCertificateKit';
import { connection, socket } from '@kit.NetworkKit';
import { Invitation } from '../protocol/Invitation';
import { joinRelay, matchesRelayIdentity, registerRelayRoom, relayAddressBytes, relayHostname, relayTicket } from '../protocol/RelayHandshake';
import { ProtocolError, before, isUUID } from '../protocol/Wire';
import type { ByteChannel } from '../protocol/Wire';
import { BufferedByteChannel } from './BufferedByteChannel';

type OwnRelay = (close: () => void) => void;
type Negotiate = (secureChannel: ByteChannel) => Promise<ByteChannel>;
const RELAY_DEADLINE_MS = 15_000;
const HANDSHAKE_SOCKET_TIMEOUT_SECONDS = 8;

class RelayAttempt {
  readonly stopped: Promise<never>;
  private reject?: (error: ProtocolError) => void;
  private channel?: BufferedByteChannel;
  private closed = false;

  constructor() {
    this.stopped = new Promise<never>((_, reject) => { this.reject = reject; });
    this.stopped.catch(() => {});
  }

  hold(channel: BufferedByteChannel): void {
    this.channel = channel;
    if (this.closed) channel.close();
  }

  close(): void {
    this.closed = true;
    this.reject?.(new ProtocolError('closed'));
    this.reject = undefined;
    this.channel?.close();
    this.channel = undefined;
  }

  check(): void {
    if (this.closed) throw new ProtocolError('closed');
  }
}

/** Joins over system-trusted outer TLS and returns a stream of end-to-end device ciphertext. */
export async function openRelayJoin(invitation: Invitation, own?: OwnRelay): Promise<ByteChannel> {
  if (invitation.channel !== 'relay') throw new ProtocolError('invalidInvitation');
  const ticket = relayTicket(invitation.ticket);
  return await openRelay(invitation.host, invitation.port, invitation.expiresAt,
    channel => joinRelay(channel, invitation.id, ticket, invitation.expiresAt), own);
}

/** Registers a relay room without exposing the device pairing token to the relay. */
export async function registerRelay(host: string, port: number, key: string, sessionID: string,
  ticketBase64: string, expiresAt: number, own?: OwnRelay): Promise<ByteChannel> {
  if (!/^[a-f0-9]{64}$/i.test(key) || !isUUID(sessionID)) throw new ProtocolError('invalidInvitation');
  const ticket = relayTicket(ticketBase64);
  const hash = cryptoFramework.createMd('SHA256');
  await hash.update({ data: ticket });
  const digest = (await hash.digest()).data;
  return await openRelay(host, port, expiresAt, channel => registerRelayRoom(channel, sessionID, digest, key, expiresAt), own);
}

async function openRelay(input: string, port: number, expiresAt: number, negotiate: Negotiate, own?: OwnRelay): Promise<ByteChannel> {
  const host = relayHostname(input);
  if (!Number.isInteger(port) || port < 1 || port > 65535) throw new ProtocolError('invalidInvitation');
  const remaining = Math.ceil(expiresAt * 1000 - Date.now());
  if (!Number.isFinite(remaining) || remaining <= 0) throw new ProtocolError('expiredInvitation');
  const attempt = new RelayAttempt();
  try {
    own?.(() => attempt.close());
    const operation = async (): Promise<ByteChannel> => {
      attempt.check();
      const endpoints = await relayEndpoints(host, port);
      for (const endpoint of endpoints) {
        attempt.check();
        let channel: BufferedByteChannel;
        try {
          channel = await connectOuter(endpoint, host, attempt);
        } catch (error) {
          if (error instanceof ProtocolError && error.code !== 'network') throw error;
          continue;
        }
        attempt.check();
        return await negotiate(channel);
      }
      throw new ProtocolError('network');
    };
    return await before(() => Promise.race([operation(), attempt.stopped]), Math.min(remaining, RELAY_DEADLINE_MS), () => attempt.close());
  } catch (error) {
    attempt.close();
    if (error instanceof ProtocolError) throw error;
    throw new ProtocolError('network');
  }
}

async function relayEndpoints(host: string, port: number): Promise<socket.NetAddress[]> {
  const literal = relayAddressBytes(host);
  if (literal) {
    const endpoint: socket.NetAddress = { address: host, family: literal.length === 16 ? 2 : 1, port };
    return [endpoint];
  }
  const addresses = await connection.getAddressesByName(host);
  const endpoints: socket.NetAddress[] = [];
  for (const address of addresses) {
    const bytes = relayAddressBytes(address.address.toLowerCase());
    if (!bytes) continue;
    endpoints.push({ address: address.address, family: bytes.length === 16 ? 2 : 1, port });
    if (endpoints.length === 4) break;
  }
  return endpoints;
}

async function connectOuter(address: socket.NetAddress, host: string, attempt: RelayAttempt): Promise<BufferedByteChannel> {
  const tls: socket.TLSSocket = socket.constructTLSSocketInstance();
  let connecting = true;
  let released = false;
  let handedOff = false;
  const release = (): void => {
    if (connecting || released) return;
    released = true;
    try {
      tls.off('message');
      tls.off('close');
      tls.off('error');
    } catch (_) {
      // Binding may fail before an event listener exists.
    } finally {
      try { tls.close().catch(() => {}); } catch (_) { /* The native socket is already closed. */ }
    }
  };
  const channel = new BufferedByteChannel(bytes => tls.send(bytes), release);
  attempt.hold(channel);
  try {
    const family: number = address.family ?? 1;
    await tls.bind({ address: family === 2 ? '::' : '0.0.0.0', family, port: 0 });
    attempt.check();
    await tls.setExtraOptions({ socketTimeout: HANDSHAKE_SOCKET_TIMEOUT_SECONDS });
    attempt.check();
    tls.on('message', (message: socket.SocketMessageInfo) => channel.push(message.message));
    tls.on('close', () => channel.end());
    tls.on('error', () => channel.close());
    const secureOptions: socket.TLSSecureOptions = { protocols: [socket.Protocol.TLSv12, socket.Protocol.TLSv13] };
    // Omitting ca selects system trust. Verify the original host ourselves because the socket is connected by IP.
    await tls.connect({ address, secureOptions, skipRemoteValidation: false });
    attempt.check();
    const leaf: socket.X509CertRawData = await tls.getRemoteCertificate();
    if (!leaf || leaf.encodingFormat !== cert.EncodingFormat.FORMAT_DER || !matchesRelayIdentity(leaf.data, host)) {
      throw new ProtocolError('identity');
    }
    await tls.setExtraOptions({ socketTimeout: 0 });
    attempt.check();
    if (!channel.isOpen) throw new ProtocolError('network');
    handedOff = true;
    return channel;
  } finally {
    connecting = false;
    if (!handedOff) {
      channel.close();
      release();
    }
  }
}
