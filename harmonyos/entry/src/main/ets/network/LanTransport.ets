import { common } from '@kit.AbilityKit';
import { deviceInfo } from '@kit.BasicServicesKit';
import { util } from '@kit.ArkTS';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { cert } from '@kit.DeviceCertificateKit';
import { mdns, socket } from '@kit.NetworkKit';
import type { VerifiedPeer } from '../protocol/Pairing';
import { BufferedByteChannel } from './BufferedByteChannel';
import { hasLanEndpoint, localDestination } from './LanEndpoint';

const SERVICE_TYPE = '_memolight._tcp';
const SERVICE_NAME = /^Memolight-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
const CERTIFICATE_PIN = /^[A-Za-z0-9+/]{42}[AEIMQUYcgkosw048]=$/;
const JOIN_TIMEOUT_MS = 15_000;
const LEGACY_TLS_TIMEOUT_SECONDS = 10;
const REDISCOVERY_MS = 5_000;
const LAN_UNREACHABLE = '局域网无法连接对方。请换用允许设备互访的 Wi-Fi，或让对方选择「蓝牙」后查找附近设备。';
const LOOKUP_FAILED = '未找到发出邀请的设备。请让对方保持在配对页，检查 Wi-Fi 是否允许设备互访后重试。';

interface ConnectionDeadline {
  timeout?: number;
}

function matches(service: mdns.LocalServiceInfo, name: string): boolean {
  const type = service.serviceType.toLowerCase().replace(/(?:\.local)?\.?$/, '');
  return service.serviceName.toLowerCase() === name.toLowerCase() && type === SERVICE_TYPE;
}

export class JoinError extends Error {
  readonly retryable: boolean;
  constructor(message: string, retryable: boolean = false) {
    super(message);
    this.retryable = retryable;
  }
}

class JoinAttempt {
  readonly failure: Promise<never>;
  private reject?: (error: JoinError) => void;
  private readonly deadline: number;
  private readonly timer: number;
  private stopped = false;
  private channel?: BufferedByteChannel;

  constructor(milliseconds: number, timeoutMessage: string) {
    this.deadline = Date.now() + milliseconds;
    this.failure = new Promise<never>((_, reject) => { this.reject = reject; });
    this.timer = setTimeout(() => {
      this.cancel(timeoutMessage, true);
    }, milliseconds);
  }

  check(): void {
    if (this.stopped || Date.now() >= this.deadline) throw new JoinError('配对连接已结束，请重试。');
  }

  hold(channel: BufferedByteChannel): void {
    this.channel = channel;
  }

  handOff(): void {
    this.channel = undefined;
  }

  cancel(message: string, retryable: boolean = false): void {
    this.stopped = true;
    this.reject?.(new JoinError(message, retryable));
    this.finish();
  }

  finish(): void {
    clearTimeout(this.timer);
    this.reject = undefined;
    this.channel?.close();
    this.channel = undefined;
  }
}

export class LanTransport {
  private readonly context: common.Context;
  private pending?: JoinAttempt;

  constructor(context: common.Context) {
    this.context = context;
  }

  /** Finds the exact invitation service and hands off the socket only after checking its leaf pin. */
  async join(serviceName: string, expectedFingerprint: string, expiresAt: number,
    fromCode: boolean = true): Promise<VerifiedPeer> {
    if (!SERVICE_NAME.test(serviceName)) throw new JoinError('配对码无效，请重新获取配对码。');
    return await this.joinUsing(expectedFingerprint, expiresAt, false, async (attempt: JoinAttempt) => {
      const uuid = serviceName.slice('Memolight-'.length);
      let retryDirect = false;
      if (fromCode && hasLanEndpoint(uuid)) {
        const local = await localDestination(uuid);
        attempt.check();
        if (local) {
          try {
            return await this.connect(local, expectedFingerprint, attempt, 3500);
          } catch (error) {
            // A stale address can be rediscovered. A failed identity check is terminal.
            if (error instanceof JoinError) throw error;
            attempt.check();
            retryDirect = true;
          }
        }
      }
      let address: socket.NetAddress;
      try {
        address = await this.discover(serviceName, attempt, retryDirect);
      } catch (error) {
        if (!retryDirect) throw error as Error;
        attempt.check();
        // A direct connection can fail during Wi-Fi association. DNS-SD may be
        // blocked too. Recheck the active interface before one last pinned dial.
        const current = await localDestination(uuid);
        if (!current) throw new JoinError(LAN_UNREACHABLE, true);
        address = current;
      }
      return await this.connect(address, expectedFingerprint, attempt);
    });
  }

  /** Connects to the numeric Tailscale destination already validated by the invitation parser. */
  async joinAddress(host: string, port: number, expectedFingerprint: string, expiresAt: number): Promise<VerifiedPeer> {
    const address: socket.NetAddress = { address: host, family: host.includes(':') ? 2 : 1, port };
    return await this.joinUsing(expectedFingerprint, expiresAt, true, (attempt: JoinAttempt) => {
      return this.connect(address, expectedFingerprint, attempt);
    });
  }

  private async joinUsing(expectedFingerprint: string, expiresAt: number, tailscale: boolean,
    run: (attempt: JoinAttempt) => Promise<VerifiedPeer>): Promise<VerifiedPeer> {
    if (this.pending) throw new JoinError('已有设备正在连接。');
    if (!CERTIFICATE_PIN.test(expectedFingerprint)) {
      throw new JoinError('配对码无效，请重新获取配对码。');
    }
    const remaining = expiresAt * 1000 - Date.now();
    if (!Number.isFinite(remaining) || remaining <= 0) throw new JoinError('配对码已失效，请重新获取配对码。');
    const attempt = new JoinAttempt(Math.min(remaining, JOIN_TIMEOUT_MS), tailscale
      ? '连接设备超时，请检查两台设备能否通过 Tailscale 互访。'
      : '连接超时。请让对方保持在配对页，确认 Wi-Fi 允许设备互访后重试。');
    this.pending = attempt;
    try {
      const peer = await Promise.race([run(attempt), attempt.failure]);
      attempt.check();
      attempt.handOff();
      return peer;
    } catch (error) {
      if (error instanceof JoinError) throw error;
      throw new JoinError(tailscale ? '无法通过 Tailscale 连接设备，请检查两端网络和访问权限。'
        : LAN_UNREACHABLE, true);
    } finally {
      attempt.finish();
      if (this.pending === attempt) this.pending = undefined;
    }
  }

  /** Cancels the current lookup or handshake. Returned channels have their own owner. */
  close(): void {
    this.pending?.cancel('已取消连接设备。');
    this.pending = undefined;
  }

  private async discover(serviceName: string, attempt: JoinAttempt, retryDirect: boolean): Promise<socket.NetAddress> {
    // Browsing can miss a service that was already advertised. Resolve the exact
    // name in the code independently, with at most one native lookup in flight.
    const target: mdns.LocalServiceInfo = { serviceName, serviceType: SERVICE_TYPE };
    let discovery: mdns.DiscoveryService | undefined;
    let timer: number | undefined;
    let fallback: number | undefined;
    let active = true;
    let resolving = false;
    let waitingForAnnouncement = true;
    let requests = 0;
    try {
      const found = new Promise<socket.NetAddress>((resolve, reject) => {
        if (retryDirect) fallback = setTimeout(() => reject(new JoinError(LOOKUP_FAILED, true)), REDISCOVERY_MS);
        const lookup = (): void => {
          if (!active || resolving) return;
          resolving = true;
          if (timer !== undefined) clearTimeout(timer);
          requests++;
          const speculative = waitingForAnnouncement;
          this.resolve(serviceName, target).then(resolve, () => {
            if (!active) return;
            resolving = false;
            if (requests < 2) {
              timer = setTimeout(lookup, 500);
            } else if (!waitingForAnnouncement) {
              // A match may arrive while the last speculative lookup is in flight.
              if (speculative) lookup();
              else reject(new JoinError(LOOKUP_FAILED, true));
            }
          });
        };
        const finishBrowsing = (): void => {
          if (!waitingForAnnouncement) return;
          waitingForAnnouncement = false;
          lookup();
        };
        try {
          const browser = mdns.createDiscoveryService(this.context, SERVICE_TYPE);
          discovery = browser;
          browser.on('discoveryStart', (event: mdns.DiscoveryEventInfo) => {
            if (event.errorCode !== undefined) finishBrowsing();
          });
          browser.on('serviceFound', (service: mdns.LocalServiceInfo) => {
            if (matches(service, serviceName)) finishBrowsing();
          });
          timer = setTimeout(lookup, 350);
          browser.startSearchingMDNS();
        } catch (_) {
          finishBrowsing();
        }
      });
      return await Promise.race([found, attempt.failure]);
    } finally {
      active = false;
      if (fallback !== undefined) clearTimeout(fallback);
      if (timer !== undefined) clearTimeout(timer);
      try { discovery?.off('discoveryStart'); } catch (_) { /* Not registered. */ }
      try { discovery?.off('serviceFound'); } catch (_) { /* Not registered. */ }
      try { discovery?.stopSearchingMDNS(); } catch (_) { /* Already stopped. */ }
    }
  }

  private async resolve(serviceName: string, service: mdns.LocalServiceInfo): Promise<socket.NetAddress> {
    const resolved = await mdns.resolveLocalService(this.context, service);
    const host = resolved.host;
    const port = resolved.port ?? host?.port;
    if (!matches(resolved, serviceName) || !host?.address ||
      port === undefined || !Number.isInteger(port) || port < 1 || port > 65535) {
      throw new JoinError('未找到此配对码对应的局域网地址。');
    }
    const family = host.address.includes(':') ? 2 : 1;
    return { address: host.address, family, port };
  }

  private async connect(address: socket.NetAddress, expectedFingerprint: string, attempt: JoinAttempt,
    timeoutMs: number = 10_000): Promise<VerifiedPeer> {
    attempt.check();
    const tls: socket.TLSSocket = socket.constructTLSSocketInstance();
    let handshaking = true;
    let released = false;
    let handedOff = false;
    const release = () => {
      if (handshaking || released) return;
      released = true;
      try {
        tls.off('message');
        tls.off('close');
        tls.off('error');
      } catch (_) {
        // A failed bind may leave no listeners to remove.
      } finally {
        try { tls.close().catch(() => {}); } catch (_) { /* Socket already closed. */ }
      }
    };
    const channel = new BufferedByteChannel((bytes: ArrayBuffer) => tls.send(bytes), release);
    attempt.hold(channel);
    try {
      const family: number = address.family ?? 1;
      await tls.bind({ address: family === 2 ? '::' : '0.0.0.0', family, port: 0 });
      attempt.check();
      // API 22 added a connect-only deadline in milliseconds. Avoid applying
      // the API 12 timeval (seconds) to modern sockets or to subsequent reads.
      const timedConnect = deviceInfo.sdkApiVersion >= 22;
      if (!timedConnect) await tls.setExtraOptions({ socketTimeout: LEGACY_TLS_TIMEOUT_SECONDS });
      attempt.check();
      tls.on('message', (message: socket.SocketMessageInfo) => channel.push(message.message));
      tls.on('close', () => channel.end());
      tls.on('error', () => channel.close());
      const secureOptions: socket.TLSSecureOptions = { protocols: [socket.Protocol.TLSv13] };
      const options: socket.TLSConnectOptions = {
        address,
        secureOptions,
        // These sockets use the invitation leaf pin as their only trust anchor.
        skipRemoteValidation: true,
      };
      if (timedConnect) (options as Object as ConnectionDeadline).timeout = timeoutMs;
      await tls.connect(options);
      attempt.check();
      const leaf: socket.X509CertRawData = await tls.getRemoteCertificate();
      if (!leaf || leaf.data.byteLength === 0 || leaf.encodingFormat !== cert.EncodingFormat.FORMAT_DER) {
        throw new JoinError('无法核对对方设备证书，请重新配对。');
      }
      const digest = cryptoFramework.createMd('SHA256');
      await digest.update({ data: leaf.data });
      const fingerprint = new util.Base64Helper().encodeToStringSync((await digest.digest()).data);
      attempt.check();
      if (fingerprint !== expectedFingerprint) throw new JoinError('无法确认对方设备身份，请重新获取配对码。');
      if (!timedConnect) await tls.setExtraOptions({ socketTimeout: 0 });
      attempt.check();
      if (!channel.isOpen) throw new JoinError('连接已结束，请重新配对。');
      const peer: VerifiedPeer = { channel, fingerprint };
      handedOff = true;
      return peer;
    } finally {
      handshaking = false;
      if (!handedOff) {
        channel.close();
        release();
      }
    }
  }

}
