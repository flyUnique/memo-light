import type { BusinessError } from '@kit.BasicServicesKit';
import { access, ble, constant, socket } from '@kit.ConnectivityKit';
import type { ByteChannel } from '../protocol/Wire';
import { encodeUTF8 } from '../protocol/Wire';
import { BufferedByteChannel } from '../network/BufferedByteChannel';
import { advertisementHint, encodeHint, inspectPublicOffer, MAX_OFFER_BYTES,
  NEARBY_CHARACTERISTIC, NEARBY_SERVICE } from './NearbyData';

const SCAN_MS = 15_000;
const OFFER_ATTEMPT_MS = 6_000;
const SOCKET_OPEN_MS = 15_000;
const MAX_DEVICES = 32;
const CO_C_MAX_PAYLOAD = 65_535;
// Older LE sockets do not expose the negotiated MTU. The LE minimum is safe for either peer.
const CO_C_MIN_MTU = 23;
const NO_FAILURE = (_error: NearbyError): void => {};

/** Only errors with an app-owned explanation may be shown by the workspace. */
export class NearbyError extends Error {}

export interface NearbyDevice {
  id: string;
  hint?: string;
}

export interface NearbyPublication {
  /** Stops advertising and accepting. The native listener follows any delivered channel until it closes. */
  close(): void;
}

interface LeSocketOptions {
  uuid: string;
  secure: boolean;
  type: socket.SppType;
  psm?: number;
}

type SocketCallback = (error: BusinessError, handle: number) => void;

export function nearbyBluetoothAvailable(): boolean {
  return typeof ble.startBLEScan === 'function' && typeof ble.createGattClientDevice === 'function';
}

export function bluetoothTransportAvailable(): boolean {
  return socket.SppType?.SPP_L2CAP_BLE === 2 && typeof socket.getL2capPsm === 'function' &&
    typeof socket.sppReadAsync === 'function' && typeof socket.sppWriteAsync === 'function';
}

function errorFor(error: BusinessError, fallback: string | NearbyError): NearbyError {
  if (error instanceof NearbyError) return error;
  switch (error?.code) {
    case 201: return new NearbyError('请在系统设置中允许光影拾记使用蓝牙。');
    case 2900004:
    case 801: return new NearbyError('此设备不支持此蓝牙操作，请使用其他配对方式。');
    case 2900003: return new NearbyError('请打开蓝牙后重试。');
    default: return fallback instanceof NearbyError ? fallback : new NearbyError(fallback);
  }
}

function requireRadio(): void {
  let state: access.BluetoothState;
  try { state = access.getState(); } catch (error) {
    throw errorFor(error as BusinessError, '无法使用蓝牙，请检查系统设置。');
  }
  if (state !== access.BluetoothState.STATE_ON) throw new NearbyError('请打开蓝牙后重试。');
}

/** Only service discovery and ATT transport failures may open a second GATT client. */
class GattReadFailure extends NearbyError {}

class OfferRead {
  private readonly client: ble.GattClientDevice;
  private readonly device: NearbyDevice;
  private readonly fallback: boolean;
  private finished = false;
  private released = false;
  private claimed = false;
  private psm = 0;
  private started = false;
  private reading = false;
  private deadline?: number;
  private mtuDeadline?: number;
  private resolve?: (data: ArrayBuffer) => void;
  private reject?: (error: NearbyError) => void;

  constructor(device: NearbyDevice, fallback: boolean) {
    this.fallback = fallback;
    this.device = device;
    this.client = ble.createGattClientDevice(device.id);
  }

  async run(): Promise<ArrayBuffer> {
    return await new Promise<ArrayBuffer>((resolve: (data: ArrayBuffer) => void, reject: (error: NearbyError) => void) => {
      this.resolve = resolve;
      this.reject = reject;
      this.deadline = setTimeout(() => this.finish(undefined, new GattReadFailure('附近配对读取超时，请靠近后重试。')), OFFER_ATTEMPT_MS);
      try {
        this.client.on('BLEConnectionStateChange', this.onState);
        this.client.on('BLEMtuChange', this.onMtu);
        this.client.connect();
      } catch (error) {
        this.finish(undefined, errorFor(error as BusinessError, '无法读取附近配对邀请，请重试。'));
      }
    });
  }

  close(): void {
    this.finish(undefined, new NearbyError('已取消附近配对。'));
    this.release();
  }

  get held(): boolean {
    return !this.released && this.psm > 0;
  }

  claim(device: NearbyDevice, psm: number): boolean {
    if (this.claimed || !this.held || this.device.id !== device.id || this.psm !== psm) return false;
    this.claimed = true;
    return true;
  }

  private release(): void {
    if (this.released) return;
    this.released = true;
    try { this.client.disconnect(); } catch (_) { /* Already disconnected. */ }
    try { this.client.close(); } catch (_) { /* Already closed. */ }
  }

  private readonly onState = (state: ble.BLEConnectionChangeState): void => {
    if (this.finished || state.deviceId !== this.device.id) return;
    if (state.state === constant.ProfileConnectionState.STATE_DISCONNECTED) {
      this.finish(undefined, new NearbyError('附近设备已断开，请重新查找。'));
    } else if (state.state === constant.ProfileConnectionState.STATE_CONNECTED && !this.started) {
      this.started = true;
      // A second attempt leaves the negotiated MTU alone and uses ATT long reads.
      if (this.fallback) {
        this.read();
        return;
      }
      // Allow a larger ATT response when the peer supports it. Older peers can use long reads.
      this.mtuDeadline = setTimeout(() => this.read(), 500);
      try { this.client.setBLEMtuSize(185); } catch (_) { this.read(); }
    }
  };

  private readonly onMtu = (_mtu: number): void => {
    if (this.started) this.read();
  };

  private read(): void {
    if (this.reading || this.finished) return;
    this.reading = true;
    if (this.mtuDeadline !== undefined) clearTimeout(this.mtuDeadline);
    this.load().catch(() => this.finish(undefined, new NearbyError('无法读取附近配对邀请，请重试。')));
  }

  private async load(): Promise<void> {
    try {
      const services = await this.client.getServices();
      if (this.finished) return;
      const service = services.find((item: ble.GattService) => item.serviceUuid.toLowerCase() === NEARBY_SERVICE);
      const characteristic = service?.characteristics.find((item: ble.BLECharacteristic) =>
        item.characteristicUuid.toLowerCase() === NEARBY_CHARACTERISTIC);
      if (characteristic === undefined) throw new GattReadFailure('未找到配对服务，请让对方重新开启附近配对。');
      const value = (await this.client.readCharacteristicValue(characteristic)).characteristicValue;
      if (this.finished) return;
      const parsed = inspectPublicOffer(value);
      if (parsed === undefined) throw new GattReadFailure('未读到完整的附近邀请，请靠近后重试。');
      if (this.device.hint !== undefined && this.device.hint !== parsed.hint) {
        throw new NearbyError('附近设备的邀请已更换，请重新查找并核对设备标识。');
      }
      // Expiry is decided by the invitation owner. A GATT read has no authenticated clock.
      this.psm = parsed.psm;
      this.finish(value);
    } catch (error) {
      if (this.finished) return;
      this.finish(undefined, errorFor(error as BusinessError,
        new GattReadFailure('读取附近邀请失败，请靠近对方设备后重试。')));
    }
  }

  private finish(data?: ArrayBuffer, error?: NearbyError): void {
    if (this.finished) return;
    this.finished = true;
    if (this.deadline !== undefined) clearTimeout(this.deadline);
    if (this.mtuDeadline !== undefined) clearTimeout(this.mtuDeadline);
    try { this.client.off('BLEConnectionStateChange', this.onState); } catch (_) { /* Already detached. */ }
    try { this.client.off('BLEMtuChange', this.onMtu); } catch (_) { /* Already detached. */ }
    // An explicit disconnect here can tear down the LE link just before
    // sppConnect reuses it. LAN offers and failed reads need no such lease.
    if (data === undefined || this.psm === 0) this.release();
    if (data === undefined) this.reject?.(error ?? new NearbyError('无法读取附近配对邀请。'));
    else this.resolve?.(data);
  }
}

export class NearbyDiscovery {
  private readonly found = new Map<string, string>();
  private readonly onDevice: (device: NearbyDevice) => void;
  private readonly onFailure: (error: NearbyError) => void;
  private scanning = false;
  private closed = false;
  private timer?: number;
  private reader?: OfferRead;

  constructor(onDevice: (device: NearbyDevice) => void, onFailure: (error: NearbyError) => void) {
    this.onDevice = onDevice;
    this.onFailure = onFailure;
  }

  start(): void {
    if (this.closed || this.scanning || this.reader !== undefined) return;
    requireRadio();
    this.found.clear();
    this.scanning = true;
    try {
      ble.on('BLEDeviceFind', this.onScan);
      access.on('stateChange', this.onState);
      const filter: ble.ScanFilter = { serviceUuid: NEARBY_SERVICE };
      // A short foreground scan should not use the default low-power duty cycle.
      ble.startBLEScan([filter], { interval: 0, dutyMode: ble.ScanDuty.SCAN_MODE_LOW_LATENCY });
      this.timer = setTimeout(() => {
        this.stop();
        if (this.found.size === 0) this.onFailure(new NearbyError('暂未发现附近设备，请确认另一端已开启附近配对。'));
      }, SCAN_MS);
    } catch (error) {
      this.stop();
      throw errorFor(error as BusinessError, '无法查找附近设备，请检查蓝牙。');
    }
  }

  stop(): void {
    if (!this.scanning) return;
    this.scanning = false;
    if (this.timer !== undefined) clearTimeout(this.timer);
    try { ble.off('BLEDeviceFind', this.onScan); } catch (_) { /* Scan already ended. */ }
    try { access.off('stateChange', this.onState); } catch (_) { /* Scan already ended. */ }
    try { ble.stopBLEScan(); } catch (_) { /* Scan already ended. */ }
  }

  close(): void {
    this.closed = true;
    this.stop();
    this.reader?.close();
    this.reader = undefined;
    this.found.clear();
  }

  async readOffer(device: NearbyDevice): Promise<ArrayBuffer> {
    if (this.closed || this.reader !== undefined || !this.found.has(device.id)) {
      throw new NearbyError('请重新查找附近设备。');
    }
    this.stop();
    try {
      return await this.attemptRead(device, false);
    } catch (error) {
      if (this.closed || !(error instanceof GattReadFailure)) throw error as Error;
      requireRadio();
      return await this.attemptRead(device, true);
    }
  }

  private async attemptRead(device: NearbyDevice, fallback: boolean): Promise<ArrayBuffer> {
    let reader: OfferRead;
    try {
      reader = new OfferRead(device, fallback);
    } catch (error) {
      throw errorFor(error as BusinessError, '无法读取附近配对邀请，请重试。');
    }
    this.reader = reader;
    try { return await reader.run(); } finally {
      if (this.reader === reader && !reader.held) this.reader = undefined;
    }
  }

  async connectBluetooth(device: NearbyDevice, psm: number,
    cancelled: () => boolean = () => false): Promise<ByteChannel> {
    const reader = this.reader;
    if (!reader || !reader.claim(device, psm)) throw new NearbyError('请重新查找并选择蓝牙设备。');
    try {
      return await connectBluetooth(device, psm, () => this.closed || cancelled(), () => reader.close());
    } catch (error) {
      reader.close();
      throw error as Error;
    } finally {
      if (this.reader === reader) this.reader = undefined;
    }
  }

  private readonly onScan = (results: ble.ScanResult[]): void => {
    if (!this.scanning) return;
    for (const result of results) {
      if (!result.connectable || result.deviceId.length === 0) continue;
      const hint = advertisementHint(result.data, result.deviceName);
      const previous = this.found.get(result.deviceId);
      if (previous !== undefined && (hint === undefined || hint === previous)) continue;
      if (previous === undefined && this.found.size >= MAX_DEVICES) continue;
      this.found.set(result.deviceId, hint ?? '');
      const device: NearbyDevice = { id: result.deviceId, hint };
      this.onDevice(device);
    }
  };

  private readonly onState = (state: access.BluetoothState): void => {
    if (this.scanning && state !== access.BluetoothState.STATE_ON) {
      this.stop();
      this.onFailure(new NearbyError('蓝牙已关闭，请打开后重试。'));
    }
  };
}

export function discover(onDevice: (device: NearbyDevice) => void,
  onFailure: (error: NearbyError) => void = NO_FAILURE): NearbyDiscovery {
  const operation = new NearbyDiscovery(onDevice, onFailure);
  operation.start();
  return operation;
}

function closeClient(handle: number): void {
  try { socket.sppCloseClientSocket(handle); } catch (_) { /* Already closed. */ }
}

function closeServer(handle: number): void {
  try { socket.sppCloseServerSocket(handle); } catch (_) { /* Already closed. */ }
}

async function openSocket(start: (callback: SocketCallback) => void, close: (handle: number) => void,
  cancelled: () => boolean): Promise<number> {
  return await new Promise<number>((resolve: (handle: number) => void, reject: (error: NearbyError) => void) => {
    let waiting = true;
    const timeout = setTimeout(() => {
      waiting = false;
      reject(new NearbyError('蓝牙连接超时，请让设备靠近后重试。'));
    }, SOCKET_OPEN_MS);
    try {
      start((error: BusinessError, handle: number) => {
        if (!waiting || cancelled()) {
          if (!error && Number.isInteger(handle) && handle >= 0) close(handle);
          if (waiting) {
            waiting = false;
            clearTimeout(timeout);
            reject(new NearbyError('已取消蓝牙配对。'));
          }
          return;
        }
        waiting = false;
        clearTimeout(timeout);
        if (error) reject(errorFor(error, '无法建立蓝牙连接，请重试。'));
        else if (!Number.isInteger(handle) || handle < 0) reject(new NearbyError('无法建立蓝牙连接，请重试。'));
        else resolve(handle);
      });
    } catch (error) {
      waiting = false;
      clearTimeout(timeout);
      reject(errorFor(error as BusinessError, '无法建立蓝牙连接，请重试。'));
    }
  });
}

function socketChannel(client: number, onClose: () => void): ByteChannel {
  if (typeof socket.sppWriteAsync !== 'function' || typeof socket.sppReadAsync !== 'function') {
    closeClient(client);
    throw new NearbyError('此设备不支持蓝牙数据传输。');
  }
  let limit = CO_C_MIN_MTU;
  try {
    const negotiated = socket.getMaxTransmitDataSize?.(client);
    if (negotiated !== undefined && Number.isInteger(negotiated) && negotiated > 0) {
      limit = Math.min(negotiated, CO_C_MAX_PAYLOAD, 16 * 1024);
    }
  } catch (_) { /* API 20 has no negotiated MTU query. */ }
  let released = false;
  const release = (): void => {
    if (released) return;
    released = true;
    closeClient(client);
    onClose();
  };
  const channel: BufferedByteChannel = new BufferedByteChannel(async (bytes: ArrayBuffer): Promise<void> => {
    try {
      for (let start = 0; start < bytes.byteLength; start += limit) {
        if (!channel.isOpen) throw new NearbyError('蓝牙连接已结束。');
        await socket.sppWriteAsync(client, bytes.slice(start, start + limit));
      }
    } catch (_) {
      channel.close();
      throw new NearbyError('蓝牙连接已结束。');
    }
  }, release);
  const receive = async (): Promise<void> => {
    try {
      // Continuously drain the native receive queue, including during confirmation.
      while (channel.isOpen) {
        const bytes: ArrayBuffer = await socket.sppReadAsync(client);
        if (bytes.byteLength === 0) break;
        if (bytes.byteLength > CO_C_MAX_PAYLOAD) {
          channel.close();
          return;
        }
        channel.push(bytes);
      }
    } catch (_) {
      // The OS rejects a pending read when the socket disconnects.
    } finally {
      channel.end();
      release();
    }
  };
  receive().catch(() => {});
  return channel;
}

export async function connectBluetooth(device: NearbyDevice, psm: number,
  cancelled: () => boolean = () => false, onClose: () => void = () => {}): Promise<ByteChannel> {
  if (!bluetoothTransportAvailable()) throw new NearbyError('此系统版本不支持蓝牙数据传输，请使用局域网配对。');
  const type = socket.SppType.SPP_L2CAP_BLE;
  if (type === undefined || !Number.isInteger(psm) || psm < 1 || psm > 255 || cancelled()) {
    throw new NearbyError('蓝牙配对邀请无效或已取消。');
  }
  requireRadio();
  const options: LeSocketOptions = { uuid: '', secure: false, type: type as socket.SppType, psm };
  const client = await openSocket((callback: SocketCallback): void => {
    socket.sppConnect(device.id, options, callback);
  }, closeClient, cancelled);
  if (cancelled()) {
    closeClient(client);
    throw new NearbyError('已取消蓝牙配对。');
  }
  return socketChannel(client, onClose);
}

class Publication implements NearbyPublication {
  private readonly onFailure: (error: NearbyError) => void;
  private gatt?: ble.GattServer;
  private advertising?: number;
  private server?: number;
  private clientOpen = false;
  private closed = false;
  private payload?: ArrayBuffer;
  private timer?: number;

  constructor(onFailure: (error: NearbyError) => void) {
    this.onFailure = onFailure;
  }

  async start(offer: string, psm: number): Promise<void> {
    const payload = encodeUTF8(offer).slice().buffer as ArrayBuffer;
    const parsed = inspectPublicOffer(payload);
    if (parsed === undefined || parsed.psm !== psm || parsed.expiresAt * 1000 <= Date.now()) {
      throw new NearbyError('本次附近配对邀请无效，请重新创建。');
    }
    this.payload = payload;
    try {
      access.on('stateChange', this.onState);
      ble.on('advertisingStateChange', this.onAdvertising);
      const gatt = ble.createGattServer();
      this.gatt = gatt;
      const characteristic: ble.BLECharacteristic = {
        serviceUuid: NEARBY_SERVICE, characteristicUuid: NEARBY_CHARACTERISTIC,
        characteristicValue: new ArrayBuffer(0), descriptors: [], properties: { read: true }
      };
      const service: ble.GattService = {
        serviceUuid: NEARBY_SERVICE, isPrimary: true, characteristics: [characteristic], includeServices: []
      };
      gatt.on('characteristicRead', this.onRead);
      gatt.addService(service);
      const primary: ble.AdvertiseData = { serviceUuids: [NEARBY_SERVICE], manufactureData: [], serviceData: [] };
      const response: ble.AdvertiseData = {
        serviceUuids: [], manufactureData: [], serviceData: [{ serviceUuid: NEARBY_SERVICE, serviceValue: encodeHint(parsed.hint) }]
      };
      const advertising = await ble.startAdvertising({
        advertisingSettings: { interval: 160, connectable: true },
        advertisingData: primary, advertisingResponse: response
      });
      if (this.closed) {
        ble.stopAdvertising(advertising).catch(() => {});
        throw new NearbyError('附近配对已取消。');
      }
      this.advertising = advertising;
      this.timer = setTimeout(() => this.fail(new NearbyError('附近配对已过期，请重新开启附近配对。')),
        Math.min(120_000, Math.max(1, parsed.expiresAt * 1000 - Date.now())));
    } catch (error) {
      this.close();
      throw errorFor(error as BusinessError, '无法发布附近配对邀请，请重试。');
    }
  }

  holdServer(server: number): void {
    this.server = server;
  }

  accept(onClient: (channel: ByteChannel) => void): void {
    const server = this.server;
    if (this.closed || server === undefined) return;
    try {
      socket.sppAccept(server, (error: BusinessError, client: number) => {
        if (this.closed) {
          if (!error) closeClient(client);
          return;
        }
        if (error || !Number.isInteger(client) || client < 0) {
          this.fail(error ? errorFor(error, '无法接受蓝牙连接，请重新配对。')
            : new NearbyError('无法接受蓝牙连接，请重新配对。'));
          return;
        }
        this.clientOpen = true;
        let channel: ByteChannel | undefined;
        try {
          channel = socketChannel(client, () => {
            this.clientOpen = false;
            if (this.closed) this.closeListener();
            else this.accept(onClient);
          });
          onClient(channel);
        } catch (_) {
          if (channel === undefined) this.clientOpen = false;
          this.fail(new NearbyError('无法建立蓝牙数据连接，请重新配对。'));
          channel?.close();
        }
      });
    } catch (error) {
      this.fail(errorFor(error as BusinessError, '无法接受蓝牙连接，请重新配对。'));
    }
  }

  close(): void {
    if (this.closed) return;
    this.closed = true;
    this.payload = undefined;
    if (this.timer !== undefined) clearTimeout(this.timer);
    try { access.off('stateChange', this.onState); } catch (_) { /* Already detached. */ }
    try { ble.off('advertisingStateChange', this.onAdvertising); } catch (_) { /* Already detached. */ }
    if (this.advertising !== undefined) {
      try { ble.stopAdvertising(this.advertising).catch(() => {}); } catch (_) { /* Already stopped. */ }
      this.advertising = undefined;
    }
    try { this.gatt?.off('characteristicRead', this.onRead); } catch (_) { /* Already detached. */ }
    try { this.gatt?.close(); } catch (_) { /* Already closed. */ }
    this.gatt = undefined;
    // Closing the system listener also disconnects its accepted socket.
    if (!this.clientOpen) this.closeListener();
  }

  private closeListener(): void {
    const server = this.server;
    this.server = undefined;
    if (server !== undefined) closeServer(server);
  }

  private fail(error: NearbyError): void {
    if (this.closed) return;
    this.close();
    this.onFailure(error);
  }

  private readonly onState = (state: access.BluetoothState): void => {
    if (state !== access.BluetoothState.STATE_ON) this.fail(new NearbyError('蓝牙已关闭，请打开后重新配对。'));
  };

  private readonly onAdvertising = (state: ble.AdvertisingStateChangeInfo): void => {
    if (this.advertising === state.advertisingId &&
      (state.state === ble.AdvertisingState.DISABLED || state.state === ble.AdvertisingState.STOPPED)) {
      this.fail(new NearbyError('附近配对发布已停止，请重新开启附近配对。'));
    }
  };

  private readonly onRead = (request: ble.CharacteristicReadRequest): void => {
    const payload = this.payload;
    const valid = payload !== undefined && Math.floor(request.offset) === request.offset && request.offset >= 0 &&
      request.offset <= payload.byteLength && request.serviceUuid.toLowerCase() === NEARBY_SERVICE &&
      request.characteristicUuid.toLowerCase() === NEARBY_CHARACTERISTIC;
    const response: ble.ServerResponse = {
      deviceId: request.deviceId, transId: request.transId, offset: request.offset, status: valid ? 0 : 7,
      value: valid && payload !== undefined ? payload.slice(request.offset, MAX_OFFER_BYTES) : new ArrayBuffer(0)
    };
    try { this.gatt?.sendResponse(response); } catch (_) { /* Client left before the response. */ }
  };
}

export async function startLanOffer(offer: string, onFailure: (error: NearbyError) => void = NO_FAILURE):
  Promise<NearbyPublication> {
  requireRadio();
  const publication = new Publication(onFailure);
  await publication.start(offer, 0);
  return publication;
}

export async function startBluetoothOffer(makeOffer: (psm: number) => string,
  onClient: (channel: ByteChannel) => void, onFailure: (error: NearbyError) => void,
  cancelled: () => boolean = () => false): Promise<NearbyPublication> {
  if (!bluetoothTransportAvailable()) throw new NearbyError('此系统版本不支持蓝牙数据传输，请使用局域网配对。');
  requireRadio();
  const type = socket.SppType.SPP_L2CAP_BLE;
  if (type === undefined || socket.getL2capPsm === undefined) throw new NearbyError('此设备不支持蓝牙数据传输。');
  const options: LeSocketOptions = { uuid: '', secure: false, type: type as socket.SppType };
  const server = await openSocket((callback: SocketCallback): void => {
    socket.sppListen('Memolight', options, callback);
  }, closeServer, cancelled);
  const publication = new Publication(onFailure);
  publication.holdServer(server);
  try {
    if (cancelled()) throw new NearbyError('已取消蓝牙配对。');
    const psm: number = socket.getL2capPsm(server);
    if (!Number.isInteger(psm) || psm < 1 || psm > 255) throw new NearbyError('无法分配蓝牙端口，请重试。');
    await publication.start(makeOffer(psm), psm);
    if (cancelled()) throw new NearbyError('已取消蓝牙配对。');
    publication.accept(onClient);
    return publication;
  } catch (error) {
    publication.close();
    throw errorFor(error as BusinessError, '无法开启蓝牙配对，请重试。');
  }
}
