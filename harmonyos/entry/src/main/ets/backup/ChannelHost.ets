import { common } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { connection } from '@kit.NetworkKit';
import type { HostIdentity } from '../network/HostIdentity';
import { loadHostIdentity, randomBytes } from '../network/HostIdentity';
import { acceptLink } from '../network/LinkTransport';
import { registerRelay } from '../network/RelayTransport';
import { lanServiceId } from '../network/LanEndpoint';
import { publishLanInvitation, startTcpListener } from '../network/TlsHost';
import { NearbyError, NearbyPublication, startBluetoothOffer, startLanOffer } from '../nearby/NearbyBluetooth';
import { Invitation, tailnetAddress } from '../protocol/Invitation';
import { NearbyOffer } from '../protocol/NearbyOffer';
import { HostInvitation, PairingConnection } from '../protocol/Pairing';
import type { ByteChannel } from '../protocol/Wire';
import type { ChannelSettings } from './ChannelSettings';

export type HostRoute = 'lan' | 'tailscale' | 'relay' | 'bluetooth';

export class HostedDetails {
  code: string = '';
  label: string = '';
  device: string = '';
  expiresAt: number = 0;
}

export class ChannelError extends Error {}

export async function sha256(bytes: Uint8Array): Promise<Uint8Array> {
  const digest = cryptoFramework.createMd('SHA256');
  await digest.update({ data: bytes });
  return (await digest.digest()).data;
}

export function routeName(route: HostRoute): string {
  switch (route) {
    case 'tailscale': return 'Tailscale';
    case 'relay': return '公网中继';
    case 'bluetooth': return '蓝牙';
    default: return '局域网';
  }
}

/** A temporary invitation owns listeners and advertisements. Each accepted TLS session lives independently. */
export class ChannelHost {
  private readonly context: common.UIAbilityContext;
  private readonly onMatch: (connection: PairingConnection) => void;
  private readonly onFailure: (message: string) => void;
  private readonly advertising: (() => void)[] = [];
  private readonly links = new Set<ByteChannel>();
  private gate?: HostInvitation;
  private registration?: () => void;
  private timer?: number;
  private stopped: boolean = false;

  constructor(context: common.UIAbilityContext, onMatch: (connection: PairingConnection) => void,
    onFailure: (message: string) => void) {
    this.context = context;
    this.onMatch = onMatch;
    this.onFailure = onFailure;
  }

  async start(route: HostRoute, settings: ChannelSettings, nearby: boolean): Promise<HostedDetails> {
    try {
      return await this.prepare(route, settings, nearby);
    } catch (error) {
      this.close();
      throw error as Error;
    }
  }

  private async prepare(route: HostRoute, settings: ChannelSettings, nearby: boolean): Promise<HostedDetails> {
    const identity = await loadHostIdentity(this.context);
    this.check();
    const expires = Math.floor(Date.now() / 1000) + 120;
    let uuid = util.generateRandomUUID(false).toLowerCase();
    const token = new util.Base64Helper().encodeToStringSync(await randomBytes(32));
    let port = 0;
    const address = route === 'tailscale' ? await this.resolveTailnet(settings.tailnet) : '0.0.0.0';
    this.check();
    if (route === 'lan' || route === 'tailscale') {
      const listener = await startTcpListener(address, (channel: ByteChannel) => {
        this.attach(channel, identity, expires, false).catch(() => channel.close());
      });
      this.keep(() => listener.close());
      port = listener.port;
    }
    // Nearby offers are public over BLE and must not expose the LAN address.
    if (route === 'lan' && !nearby) {
      uuid = await lanServiceId(uuid, port);
      this.check();
    }
    const details = new HostedDetails();
    details.expiresAt = expires;
    details.device = '设备 ' + uuid.substring(0, 6).toUpperCase() + ' · ' + routeName(route);
    const local = Invitation.local(uuid, token, identity.fingerprint, expires);
    let invite = local;
    if (route === 'tailscale') {
      invite = Invitation.routed(uuid, token, identity.fingerprint, expires, route, address, port);
    } else if (route === 'relay') {
      if (settings.relayHost.length === 0 || settings.accessKey.length === 0) {
        throw new ChannelError('尚未配置公网中继参数。');
      }
      const ticket = new util.Base64Helper().encodeToStringSync(await randomBytes(32));
      invite = Invitation.routed(uuid, token, identity.fingerprint, expires, route, settings.relayHost,
        settings.relayPort, ticket);
    }
    this.gate = new HostInvitation(invite);
    details.code = route === 'bluetooth' ? '' : invite.encoded();
    this.timer = setTimeout(() => this.fail('邀请已过期，请重新创建邀请。'), Math.max(0, expires * 1000 - Date.now()));

    if (route === 'lan') {
      const published = await publishLanInvitation(this.context, invite.serviceName, port);
      this.keep(() => published.close());
      if (nearby) {
        const offer = NearbyOffer.create(uuid, identity.fingerprint, expires, 0);
        this.gate.allowNearby(offer, sha256, false);
        details.label = '设备 ' + offer.displayId + ' · 局域网';
        const publication = await startLanOffer(offer.encoded(),
          (error: NearbyError) => this.fail(error.message));
        this.keepPublication(publication);
      }
    } else if (route === 'relay') {
      const external = await registerRelay(invite.host, invite.port, settings.accessKey, invite.id, invite.ticket,
        invite.expiresAt, (close: () => void) => {
          if (this.stopped) {
            close();
          } else {
            this.registration = close;
          }
        });
      this.registration = undefined;
      this.attach(external, identity, expires, true).then((matched: boolean) => {
        if (!matched) this.fail('中继连接已结束，请重新创建邀请。');
      }).catch(() => this.fail('无法完成中继配对，请重新创建邀请。'));
    } else if (route === 'bluetooth') {
      const publication = await startBluetoothOffer((psm: number) => {
        const offer = NearbyOffer.create(uuid, identity.fingerprint, expires, psm);
        this.gate?.allowNearby(offer, sha256, true);
        details.label = '设备 ' + offer.displayId + ' · 蓝牙';
        return offer.encoded();
      }, (channel: ByteChannel) => {
        this.attach(channel, identity, expires, false).catch(() => {});
      }, (error: NearbyError) => this.fail(error.message), () => this.stopped);
      this.keepPublication(publication);
    }
    this.check();
    return details;
  }

  private async resolveTailnet(setting: string): Promise<string> {
    if (setting.length === 0) {
      throw new ChannelError('尚未配置 Tailscale 地址。');
    }
    if (!setting.endsWith('.ts.net')) {
      return tailnetAddress(setting);
    }
    const addresses = await connection.getAddressesByName(setting);
    for (const address of addresses) {
      try {
        return tailnetAddress(address.address);
      } catch (_) {
        continue;
      }
    }
    throw new ChannelError('无法解析此设备的 Tailscale 地址。');
  }

  private keepPublication(publication: NearbyPublication): void {
    this.keep(() => publication.close());
  }

  private async attach(channel: ByteChannel, identity: HostIdentity, expires: number,
    waitingForPeer: boolean): Promise<boolean> {
    if (this.stopped || this.links.size >= 4) {
      channel.close();
      return false;
    }
    this.links.add(channel);
    try {
      const secured = await acceptLink(channel, identity, expires, waitingForPeer);
      return await this.consider(secured, channel);
    } catch (_) {
      channel.close();
      return false;
    } finally {
      this.links.delete(channel);
    }
  }

  private async consider(channel: ByteChannel, owner: ByteChannel): Promise<boolean> {
    const gate = this.gate;
    if (this.stopped || gate === undefined) {
      channel.close();
      return false;
    }
    try {
      const pairing = await gate.accept(channel);
      if (this.stopped) {
        pairing.close();
        return false;
      }
      this.finish(owner);
      this.onMatch(pairing);
      return true;
    } catch (_) {
      channel.close();
      return false;
    }
  }

  private check(): void {
    if (this.stopped) throw new ChannelError('邀请已结束。');
  }

  private keep(stop: () => void): void {
    if (this.stopped) {
      stop();
      this.check();
    }
    this.advertising.push(stop);
  }

  private finish(kept?: ByteChannel): void {
    if (this.stopped) return;
    this.stopped = true;
    if (this.timer !== undefined) clearTimeout(this.timer);
    this.gate?.cancel();
    this.gate = undefined;
    this.registration?.();
    this.registration = undefined;
    this.advertising.forEach(stop => stop());
    this.advertising.length = 0;
    this.links.forEach(owner => {
      if (owner !== kept) owner.close();
    });
    this.links.clear();
  }

  private fail(message: string): void {
    if (this.stopped) return;
    this.close();
    this.onFailure(message);
  }

  close(): void {
    this.finish();
  }
}
