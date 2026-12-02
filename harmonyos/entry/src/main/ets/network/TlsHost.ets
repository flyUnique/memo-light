import { common } from '@kit.AbilityKit';
import { deviceInfo } from '@kit.BasicServicesKit';
import { mdns, socket } from '@kit.NetworkKit';
import { BufferedByteChannel } from './BufferedByteChannel';
import type { HostIdentity } from './HostIdentity';
import type { ByteChannel } from '../protocol/Wire';

const SERVICE_TYPE = '_memolight._tcp';
const SERVICE_NAME = /^Memolight-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
const HOST_API = 20;
const UNSUPPORTED = '当前系统无法创建配对邀请。可以加入其他设备的邀请。';

// Network Kit exposes this member on API 20 and later. The rest of the app can build against API 12.
interface ClosableTlsServer extends socket.TLSSocketServer {
  close?: () => Promise<void>;
}

export class TlsListener {
  readonly port: number;
  readonly close: () => void;

  constructor(port: number, close: () => void) {
    this.port = port;
    this.close = close;
  }
}

export class LanAdvertisement {
  readonly close: () => void;

  constructor(close: () => void) {
    this.close = close;
  }
}

export function canHostTls(): boolean {
  if (deviceInfo.sdkApiVersion < HOST_API) return false;
  try {
    const server: socket.TLSSocketServer = socket.constructTLSSocketServerInstance();
    return typeof (server as ClosableTlsServer).close === 'function';
  } catch (_) {
    return false;
  }
}

function validPort(port: number): boolean {
  return Number.isInteger(port) && port >= 1 && port <= 65535;
}

function normalizedAddress(address: string): string | undefined {
  if (!address.includes(':')) {
    const words = address.split('.');
    if (words.length !== 4 || words.some((word: string): boolean =>
      !/^(0|[1-9][0-9]{0,2})$/.test(word) || Number(word) > 255)) return undefined;
    return address;
  }
  let value = address.toLowerCase();
  if (value.includes('.')) {
    const colon = value.lastIndexOf(':');
    const v4 = normalizedAddress(value.substring(colon + 1));
    if (!v4) return undefined;
    const words = v4.split('.').map((word: string): number => Number(word));
    value = value.substring(0, colon + 1) + ((words[0] << 8) | words[1]).toString(16) + ':' +
      ((words[2] << 8) | words[3]).toString(16);
  }
  const sides = value.split('::');
  if (sides.length > 2) return undefined;
  const left = sides[0] ? sides[0].split(':') : [];
  const right = sides.length === 2 && sides[1] ? sides[1].split(':') : [];
  const missing = 8 - left.length - right.length;
  if (sides.length === 1 ? missing !== 0 : missing < 1) return undefined;
  const words = left.concat(new Array<string>(missing).fill('0'), right);
  if (words.some((word: string): boolean => !/^[0-9a-f]{1,4}$/.test(word))) return undefined;
  return words.map((word: string): string => Number.parseInt(word, 16).toString(16)).join(':');
}

function numericAddress(address: string, port: number): socket.NetAddress {
  if (!normalizedAddress(address)) throw new Error('请为此渠道选择本机数值地址。');
  return { address, family: address.includes(':') ? 2 : 1, port };
}

function closeClient(client: socket.TLSSocketConnection): void {
  try {
    client.off('message');
    client.off('close');
    client.off('error');
  } catch (_) {
    // A rejected connection may not have registered any callback.
  } finally {
    try { client.close().catch(() => {}); } catch (_) { /* Connection has already ended. */ }
  }
}

/** Starts an ephemeral TLS 1.3 listener. Passed candidates belong to the caller. */
export async function startTlsHost(identity: HostIdentity, bindAddress: string,
  onCandidate: (channel: ByteChannel) => void): Promise<TlsListener> {
  if (deviceInfo.sdkApiVersion < HOST_API) throw new Error(UNSUPPORTED);
  const address = numericAddress(bindAddress, 0);
  const server: socket.TLSSocketServer = socket.constructTLSSocketServerInstance();
  const closable = server as ClosableTlsServer;
  if (typeof closable.close !== 'function') throw new Error(UNSUPPORTED);
  let listening = false;
  let closed = false;
  const stop = async (): Promise<void> => {
    try {
      await closable.close?.();
    } catch (_) {
      // The listener may already have closed after a startup error.
    } finally {
      try { server.off('connect'); } catch (_) { /* No callback remains. */ }
    }
  };
  const close = (): void => {
    if (closed) return;
    closed = true;
    stop();
  };

  const onConnect = (client: socket.TLSSocketConnection): void => {
    if (!listening || closed) {
      closeClient(client);
      return;
    }
    const channel = new BufferedByteChannel((bytes: ArrayBuffer) => client.send(bytes), () => closeClient(client));
    try {
      client.on('message', (message: socket.SocketMessageInfo) => channel.push(message.message));
      client.on('close', () => channel.end());
      client.on('error', () => channel.close());
      onCandidate(channel);
    } catch (_) {
      channel.close();
    }
  };

  try {
    const secureOptions: socket.TLSSecureOptions = {
      protocols: [socket.Protocol.TLSv13], cert: identity.certificatePem, key: identity.privateKeyPem
    };
    const options: socket.TLSConnectOptions = { address: address, secureOptions: secureOptions };
    await server.listen(options);
    // The platform creates the native server state during listen.
    server.on('connect', onConnect);
    const local: socket.NetAddress = await server.getLocalAddress();
    const port: number | undefined = local.port;
    if (port === undefined || !validPort(port) || normalizedAddress(local.address) !== normalizedAddress(bindAddress)) {
      throw new Error('Listener address changed');
    }
    listening = true;
    return new TlsListener(port, close);
  } catch (_) {
    close();
    throw new Error('无法创建本机配对监听。请检查所选网络地址后重试。');
  }
}

export async function publishLanInvitation(context: common.Context, serviceName: string, port: number,
  hostAddress?: string): Promise<LanAdvertisement> {
  if (!SERVICE_NAME.test(serviceName) || !validPort(port)) throw new Error('无法发布局域网配对邀请。');
  const requested: mdns.LocalServiceInfo = { serviceType: SERVICE_TYPE, serviceName, port };
  if (hostAddress && hostAddress !== '0.0.0.0' && hostAddress !== '::') requested.host = numericAddress(hostAddress, port);
  try {
    const registered = await mdns.addLocalService(context, requested);
    let withdrawn = false;
    const close = (): void => {
      if (withdrawn) return;
      withdrawn = true;
      try { mdns.removeLocalService(context, registered).catch(() => {}); } catch (_) { /* Already withdrawn. */ }
    };
    if (registered.serviceName !== serviceName || registered.serviceType !== SERVICE_TYPE) {
      close();
      throw new Error('Service name changed');
    }
    return new LanAdvertisement(close);
  } catch (_) {
    throw new Error('无法发布局域网配对邀请，请检查本机网络后重试。');
  }
}
