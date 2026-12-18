import assert from 'node:assert/strict';
import test from 'node:test';
import { advertisementHint, inspectPublicOffer, ndefContents } from '../entry/src/main/ets/nearby/NearbyData.ts';

const uuid = '123abc00-0000-4000-8000-000000000001';
const offer = `memolight-nearby:1:${uuid}|AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=|4102444800|129`;
const bytes = (text) => new TextEncoder().encode(text).buffer;

test('accepts an exact public BLE offer with a bounded LE PSM and no hidden credential field', () => {
  assert.equal(inspectPublicOffer(bytes(offer))?.hint, 'ML123ABCB');
  assert.equal(inspectPublicOffer(bytes(offer.replace('|129', '|0')))?.hint, 'ML123ABCL');
  assert.equal(inspectPublicOffer(bytes(offer.replace('|129', '|256'))), undefined);
  assert.equal(inspectPublicOffer(bytes(offer + '|extra-token')), undefined);
});

test('extracts Apple local-name and Android service-data hints only for the expected service', () => {
  const android = Buffer.concat([
    Buffer.of(26, 0x21), Buffer.from('6470c529690ba58bed46d9a2df91b47a', 'hex'), Buffer.from('ML123ABCL'),
  ]);
  assert.equal(advertisementHint(Uint8Array.from(android).buffer, ''), 'ML123ABCL');
  android[2] ^= 1;
  assert.equal(advertisementHint(Uint8Array.from(android).buffer, ''), undefined);
  const apple = Buffer.concat([Buffer.of(10, 0x09), Buffer.from('ML123ABCB')]);
  assert.equal(advertisementHint(Uint8Array.from(apple).buffer, ''), 'ML123ABCB');
  assert.equal(advertisementHint(bytes(''), 'Device name'), undefined);
});

test('detects the fixed NDEF text marker and classifies data-bearing tags as occupied', () => {
  const empty = { tnf: 0, rtdType: [], id: [], payload: [] };
  const marker = { tnf: 1, rtdType: [0x54], id: [], payload: [2, 101, 110, ...Buffer.from('memolight-nearby:1')] };
  assert.equal(ndefContents([]), 'empty');
  assert.equal(ndefContents([empty]), 'empty');
  assert.equal(ndefContents([marker]), 'marked');
  assert.equal(ndefContents([{ ...empty, payload: [3] }]), 'other');
  assert.equal(ndefContents([{ ...marker, payload: [0x82, ...marker.payload.slice(1)] }]), 'other');
});

const { registerHooks, stripTypeScriptTypes } = await import('node:module');
const { readFileSync } = await import('node:fs');
const fixtureKey = Symbol.for('memolight.test.nearby');
const platform = { access: {}, ble: { ScanDuty: {SCAN_MODE_LOW_LATENCY: 2} }, constant: {}, socket: {}, nfcController: {}, tag: {} };
globalThis[fixtureKey] = platform;
const nativeSource = `export const { access, ble, constant, socket, nfcController, tag } =
  globalThis[Symbol.for('memolight.test.nearby')];`;
registerHooks({
  resolve(specifier, context, next) {
    if (specifier === '@kit.ConnectivityKit') {
      return { url: `data:text/javascript,${encodeURIComponent(nativeSource)}`, shortCircuit: true };
    }
    if (['./NearbyData', '../network/BufferedByteChannel', '../protocol/Wire', './Wire', './Invitation'].includes(specifier)) {
      return next(specifier + '.ts', context);
    }
    return next(specifier, context);
  },
  load(url, context, next) {
    if (!url.endsWith('/NearbyBluetooth.ets') && !url.endsWith('/NfcTags.ets')) return next(url, context);
    return { source: stripTypeScriptTypes(readFileSync(new URL(url), 'utf8')), format: 'module', shortCircuit: true };
  },
});
const bluetooth = await import('../entry/src/main/ets/nearby/NearbyBluetooth.ets');
const { NfcTags, NfcCancelled } = await import('../entry/src/main/ets/nearby/NfcTags.ets');
const { NearbyOffer } = await import('../entry/src/main/ets/protocol/NearbyOffer.ts');

test('publishes production LAN and CoC offers exactly and preserves an accepted CoC connection', async () => {
  const sent = [], closed = [], stopped = [];
  const reads = [];
  let onAccept;
  let advertising;
  let characteristic;
  let onGattRead;
  let response;
  Object.assign(platform.access, { BluetoothState: { STATE_ON: 2 }, getState: () => 2, on() {}, off() {} });
  Object.assign(platform.ble, {
    on() {}, off() {},
    createGattServer: () => ({
      on(name, callback) { assert.equal(name, 'characteristicRead'); onGattRead = callback; },
      off() {}, close() {},
      addService(service) { [characteristic] = service.characteristics; },
      sendResponse(value) { response = value; },
    }),
    async startAdvertising(params) { advertising = params; return 12; },
    async stopAdvertising(id) { stopped.push(id); },
  });
  platform.socket.SppType = { SPP_RFCOMM: 0 };
  assert.equal(bluetooth.bluetoothTransportAvailable(), false);
  await assert.rejects(() => bluetooth.connectBluetooth({ id: 'peer' }, 129), /不支持蓝牙数据传输/);
  Object.assign(platform.socket, {
    SppType: { SPP_L2CAP_BLE: 2 },
    getL2capPsm: () => 129,
    sppListen(_name, options, callback) {
      assert.deepEqual(options, { uuid: '', secure: false, type: 2 });
      callback(undefined, 7);
    },
    sppAccept(id, callback) { assert.equal(id, 7); onAccept = callback; },
    sppCloseServerSocket(id) { closed.push(['listener', id]); },
    sppCloseClientSocket(id) { closed.push(['client', id]); },
    sppReadAsync: () => new Promise(resolve => reads.push(resolve)),
    async sppWriteAsync(id, data) { assert.equal(id, 8); sent.push(Buffer.from(data)); },
  });
  assert.equal(bluetooth.bluetoothTransportAvailable(), true);
  const local = NearbyOffer.create(uuid, 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=', 4102444800, 0);
  const lanPublication = await bluetooth.startLanOffer(local.encoded(), assert.fail);
  assert.equal(Buffer.from(advertising.advertisingResponse.serviceData[0].serviceValue).toString(), 'ML123ABCL');
  onGattRead({
    deviceId: 'peer', transId: 4, offset: 0, serviceUuid: characteristic.serviceUuid,
    characteristicUuid: characteristic.characteristicUuid,
  });
  assert.equal(response.status, 0);
  assert.equal(Buffer.from(response.value).toString(), local.encoded());
  lanPublication.close();

  let channel;
  const publication = await bluetooth.startBluetoothOffer((psm) => {
    assert.equal(psm, 129);
    return NearbyOffer.create(uuid, local.fingerprint, 4102444800, psm).encoded();
  }, (incoming) => { channel = incoming; }, assert.fail);
  assert.equal(Buffer.from(advertising.advertisingResponse.serviceData[0].serviceValue).toString(), 'ML123ABCB');
  assert.equal(characteristic.properties.read, true);
  onGattRead({
    deviceId: 'peer', transId: 5, offset: 3, serviceUuid: characteristic.serviceUuid,
    characteristicUuid: characteristic.characteristicUuid,
  });
  assert.equal(response.status, 0);
  assert.equal(Buffer.from(response.value).toString(), offer.slice(3));
  onAccept(undefined, 8);
  assert.ok(channel);
  publication.close();
  assert.deepEqual(stopped, [12, 12]);
  assert.deepEqual(closed, []);

  const message = new Uint8Array(48).fill(0x7e).buffer;
  await channel.write(message);
  assert.deepEqual(sent.map(block => block.length), [23, 23, 2]);
  assert.deepEqual(Buffer.concat(sent), Buffer.from(message));
  reads.shift()(bytes('first record'));
  await Promise.resolve();
  reads.shift()(new ArrayBuffer(0));
  await Promise.resolve();
  assert.equal(Buffer.from(await channel.read()).toString(), 'first record');
  assert.equal(await channel.read(), null);
  channel.close();
  assert.deepEqual(closed, [['client', 8], ['listener', 7]]);
});

test('NFC writes only an empty NDEF tag and cancellation ignores a pending read result', async () => {
  const element = { bundleName: 'com.memolight', abilityName: 'EntryAbility', moduleName: 'entry' };
  const sessions = [];
  let readTag;
  let onTag;
  let registrations = 0;
  const written = [];
  Object.assign(platform.nfcController, { isNfcAvailable: () => true, isNfcOpen: () => true });
  Object.assign(platform.tag, {
    NDEF: 6,
    registerForegroundDispatch(app, technologies, callback) {
      assert.deepEqual(app, element);
      assert.deepEqual(technologies, [6]);
      registrations++;
      onTag = callback;
    },
    unregisterForegroundDispatch() { registrations--; },
    getNdef() {
      const session = {
        resets: 0, connect() {}, reset() { this.resets++; }, isNdefWritable: () => true,
        readNdef: () => readTag(),
        async writeNdef(message) { written.push(message); },
      };
      sessions.push(session);
      return session;
    },
    ndef: {
      makeTextRecord: (text, locale) => ({ text, locale }),
      createNdefMessage: records => records,
    },
  });
  const service = new NfcTags();
  readTag = async () => ({ getNdefRecords: () => [{ tnf: 2, id: [], rtdType: [1], payload: [3] }] });
  const occupied = service.writeTag(element);
  onTag(undefined, {});
  await assert.rejects(occupied, /已有内容/);
  assert.deepEqual(written, []);
  assert.equal(registrations, 0);

  readTag = async () => ({ getNdefRecords: () => [] });
  const empty = service.writeTag(element);
  onTag(undefined, {});
  await empty;
  assert.deepEqual(written, [[{ text: 'memolight-nearby:1', locale: 'en' }]]);
  assert.equal(registrations, 0);

  let completeRead;
  readTag = () => new Promise(resolve => { completeRead = resolve; });
  const cancelled = service.writeTag(element);
  onTag(undefined, {});
  service.cancel();
  await assert.rejects(cancelled, NfcCancelled);
  completeRead({ getNdefRecords: () => [] });
  await Promise.resolve();
  assert.equal(written.length, 1);
  assert.equal(registrations, 0);
  assert.deepEqual(sessions.map(session => session.resets), [1, 1, 1]);
});

function discoverOffer() {
  const callbacks = new Map();
  const devices = [];
  let scan;
  let result = bytes(offer);
  let stopped = 0;
  let disconnected = 0;
  let closed = 0;
  const clients = [];
  Object.assign(platform.access, { BluetoothState: { STATE_ON: 2 }, getState: () => 2, on() {}, off() {} });
  Object.assign(platform.socket, {
    SppType: { SPP_L2CAP_BLE: 2 }, getL2capPsm: () => 129,
    sppReadAsync: () => new Promise(() => {}), async sppWriteAsync() {},
    sppCloseClientSocket(id) { clients.push(id); },
  });
  platform.constant.ProfileConnectionState = { STATE_CONNECTED: 2, STATE_DISCONNECTED: 0 };
  Object.assign(platform.ble, {
    on(type, callback) { assert.equal(type, 'BLEDeviceFind'); scan = callback; },
    off() {},
    startBLEScan(filters, options) {
      assert.equal(options.dutyMode, 2);
      assert.equal(filters[0].serviceUuid, '7ab491df-a2d9-46ed-8ba5-0b6929c57064');
    },
    stopBLEScan() { stopped++; },
    createGattClientDevice(id) {
      return {
        on(type, callback) { callbacks.set(type, callback); },
        off(type) { callbacks.delete(type); },
        connect() { queueMicrotask(() => callbacks.get('BLEConnectionStateChange')({ deviceId: id, state: 2 })); },
        setBLEMtuSize() { queueMicrotask(() => callbacks.get('BLEMtuChange')(185)); },
        async getServices() {
          return [{
            serviceUuid: '7ab491df-a2d9-46ed-8ba5-0b6929c57064',
            characteristics: [{ characteristicUuid: '7ab491df-a2d9-46ed-8ba5-0b6929c57065' }],
          }];
        },
        async readCharacteristicValue() {
          if (result instanceof Error) throw result;
          return { characteristicValue: result };
        },
        disconnect() { disconnected++; },
        close() { closed++; },
      };
    },
  });
  const session = bluetooth.discover(device => devices.push(device), assert.fail);
  scan([{ connectable: true, deviceId: 'target', deviceName: 'ML123ABCB', data: new ArrayBuffer(0) }]);
  assert.deepEqual(devices, [{ id: 'target', hint: 'ML123ABCB' }]);
  return { session, device: devices[0], clients, setResult: value => { result = value; },
    counts: () => [stopped, disconnected, closed] };
}

test('nearby discovery holds GATT until the verified LE channel closes', async () => {
  const { session, device, counts, clients } = discoverOffer();
  assert.equal(Buffer.from(await session.readOffer(device)).toString(), offer);
  assert.deepEqual(counts(), [1, 0, 0]);
  await assert.rejects(session.connectBluetooth(device, 130), /重新查找/);
  platform.socket.sppConnect = (device, options, callback) => {
    assert.equal(device, 'target');
    assert.deepEqual(counts(), [1, 0, 0]);
    assert.equal(options.psm, 129);
    callback(undefined, 18);
  };
  const channel = await session.connectBluetooth(device, 129);
  session.close();
  assert.deepEqual(counts(), [1, 0, 0]);
  channel.close();
  channel.close();
  assert.deepEqual(counts(), [1, 1, 1]);
  assert.deepEqual(clients, [18]);
});

test('a cancelled LE open closes late sockets without handing off GATT twice', async () => {
  const { session, device, counts, clients } = discoverOffer();
  await session.readOffer(device);
  const pending = [];
  platform.socket.sppConnect = (_, options, callback) => { pending.push(callback); };
  const opening = session.connectBluetooth(device, 129);
  const second = session.connectBluetooth(device, 129);
  session.close();
  pending.forEach(callback => callback(undefined, 24));
  await Promise.all([assert.rejects(second, /重新查找/), assert.rejects(opening, /已取消/)]);
  assert.deepEqual(counts(), [1, 1, 1]);
  assert.deepEqual(clients, [24]);
});

test('GATT read errors release the device and distinguish missing permission from stale offers', async () => {
  const { session, device, counts, setResult } = discoverOffer();
  setResult(bytes(offer.replace('123abc00', '123abd00')));
  await assert.rejects(session.readOffer(device), /邀请已更换/);
  assert.deepEqual(counts(), [1, 1, 1]);
  setResult(Object.assign(new Error('native details'), { code: 201 }));
  await assert.rejects(session.readOffer(device), /请在系统设置中允许/);
  session.close();
  assert.deepEqual(counts(), [1, 2, 2]);
});

test('a GATT read must leave clock reconciliation to the pinned host when the phone runs fast', async () => {
  const { session, device, setResult, counts } = discoverOffer();
  const fresh = offer.replace('4102444800', String(Math.floor(Date.now() / 1000) - 180));
  setResult(bytes(fresh));
  try {
    assert.equal(Buffer.from(await session.readOffer(device)).toString(), fresh);
  } finally {
    session.close();
    assert.deepEqual(counts(), [1, 1, 1]);
  }
});

test('a transient GATT service cache miss is retried on a fresh client and released once', async () => {
  const { session, device, counts } = discoverOffer();
  const create = platform.ble.createGattClientDevice;
  let clients = 0;
  platform.ble.createGattClientDevice = id => {
    const client = create(id);
    if (++clients === 1) client.getServices = async () => [];
    return client;
  };
  try {
    assert.equal(Buffer.from(await session.readOffer(device)).toString(), offer);
    assert.deepEqual(counts(), [1, 1, 1]);
  } finally { session.close(); }
  assert.deepEqual(counts(), [1, 2, 2]);
});

test('a timed out GATT operation releases the first link and late reads cannot replace the second', async t => {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  const { session, device, counts } = discoverOffer();
  const create = platform.ble.createGattClientDevice;
  const late = Promise.withResolvers();
  let clients = 0;
  let mtuRequests = 0;
  platform.ble.createGattClientDevice = id => {
    const client = create(id);
    if (++clients === 1) client.readCharacteristicValue = () => late.promise;
    const mtu = client.setBLEMtuSize;
    client.setBLEMtuSize = () => { mtuRequests++; mtu(); };
    return client;
  };
  const pending = session.readOffer(device);
  await new Promise(resolve => setImmediate(resolve));
  t.mock.timers.tick(6000);
  assert.equal(Buffer.from(await pending).toString(), offer);
  late.resolve({characteristicValue: bytes(offer.replace('|129', '|0'))});
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(mtuRequests, 1);
  assert.deepEqual(counts(), [1, 1, 1]);
  session.close();
  assert.deepEqual(counts(), [1, 2, 2]);
});

test('cancel during GATT read suppresses recovery and the channel cannot be claimed', async () => {
  const { session, device, counts } = discoverOffer();
  const create = platform.ble.createGattClientDevice;
  const late = Promise.withResolvers();
  platform.ble.createGattClientDevice = id => ({...create(id), readCharacteristicValue: () => late.promise});
  const pending = session.readOffer(device);
  await new Promise(resolve => setImmediate(resolve));
  session.close();
  late.resolve({characteristicValue: bytes(offer)});
  await assert.rejects(pending, /已取消/);
  await assert.rejects(session.connectBluetooth(device, 129), /重新查找/);
  assert.deepEqual(counts(), [1, 1, 1]);
});
