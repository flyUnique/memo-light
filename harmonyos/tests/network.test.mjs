import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { registerHooks, stripTypeScriptTypes } from 'node:module';
import test from 'node:test';
import { BufferedByteChannel } from '../entry/src/main/ets/network/BufferedByteChannel.ts';

const fixtureKey = Symbol.for('memolight.test.network');
const nativeModules = new Map([
  ['@kit.AbilityKit', 'export const common = {};'],
  ['@kit.ArkTS', `export const util = { Base64Helper: class { encodeToStringSync(data) {
    return Buffer.from(data).toString('base64');
  } } };`],
  ['@kit.DeviceCertificateKit', 'export const cert = { EncodingFormat: { FORMAT_DER: 0 } };'],
  ['@kit.CryptoArchitectureKit', `import { createHash } from 'node:crypto';
    export const cryptoFramework = { createMd(algorithm) {
      const hash = createHash(algorithm);
      return { async update(blob) { hash.update(blob.data); }, async digest() { return { data: hash.digest() }; } };
    } };`],
  ['@kit.NetworkKit', `const fixture = () => globalThis[Symbol.for('memolight.test.network')];
    export const mdns = {
      createDiscoveryService: (...args) => fixture().discover(...args),
      resolveLocalService: (...args) => fixture().resolve(...args),
    };
    export const socket = {
      Protocol: { TLSv13: 'TLSv1.3' },
      constructTLSSocketInstance: () => fixture().construct(),
    };`],
]);

registerHooks({
  resolve(specifier, context, next) {
    const source = nativeModules.get(specifier);
    if (source) return { url: `data:text/javascript,${encodeURIComponent(source)}`, shortCircuit: true };
    if (specifier === './BufferedByteChannel') return next(`${specifier}.ts`, context);
    return next(specifier, context);
  },
  load(url, context, next) {
    if (!url.endsWith('/LanTransport.ets')) return next(url, context);
    const source = stripTypeScriptTypes(readFileSync(new URL(url), 'utf8'));
    return { source, format: 'module', shortCircuit: true };
  },
});

const { LanTransport } = await import('../entry/src/main/ets/network/LanTransport.ets');
const expectedName = 'Memolight-00000000-0000-4000-8000-000000000001';
const otherName = 'Memolight-00000000-0000-4000-8000-000000000002';
const serviceType = '_memolight._tcp';
const leaf = Uint8Array.of(0x30, 0x02, 0xa1, 0x7e);
const correctPin = createHash('sha256').update(leaf).digest('base64');

function mockNetwork() {
  const discoveryListeners = new Map();
  const tlsListeners = new Map();
  const observed = { resolutions: [], writes: [], starts: 0, stops: 0, closes: 0, sockets: 0, binds: [], connects: [] };
  const facade = {
    discover(_context, service) {
      assert.equal(service, serviceType);
      return {
        on: (type, listener) => discoveryListeners.set(type, listener),
        off: (type) => discoveryListeners.delete(type),
        startSearchingMDNS: () => observed.starts++,
        stopSearchingMDNS: () => observed.stops++,
      };
    },
    async resolve(_context, service) {
      observed.resolutions.push(service);
      return { ...service, port: 6321, host: { address: '192.168.20.4' } };
    },
    construct() {
      observed.sockets++;
      return {
        bind: async (address) => observed.binds.push(address),
        setExtraOptions: async () => {},
        on: (type, listener) => tlsListeners.set(type, listener),
        off: (type) => tlsListeners.delete(type),
        connect: async (options) => observed.connects.push(options),
        getRemoteCertificate: async () => {
          assert.deepEqual(observed.writes, []);
          return { encodingFormat: 0, data: leaf };
        },
        send: async (bytes) => observed.writes.push(bytes),
        close: async () => observed.closes++,
      };
    },
  };
  globalThis[fixtureKey] = facade;
  const found = (serviceName, type = serviceType) => {
    discoveryListeners.get('serviceFound')?.({ serviceName, serviceType: type });
  };
  return { observed, facade, found, tlsListeners };
}

function expiresSoon() { return Math.floor(Date.now() / 1000) + 30; }

test('the channel delivers chunks in order, including those received before EOF', async () => {
  const output = [];
  let releases = 0;
  const channel = new BufferedByteChannel(async (bytes) => output.push(bytes), () => releases++);
  const first = Uint8Array.of(0, 128, 255).buffer;
  const second = Uint8Array.of(3).buffer;
  const waiting = channel.read();
  channel.push(first);
  channel.push(second);
  await channel.write(first);
  channel.end();
  assert.deepEqual(await waiting, first);
  assert.deepEqual(await channel.read(), second);
  assert.equal(await channel.read(), null);
  assert.deepEqual(output, [first]);
  channel.close();
  channel.close();
  assert.equal(releases, 1);
});

test('overflow fails closed and a local close releases a waiting reader', async () => {
  let releases = 0;
  const open = () => new BufferedByteChannel(async () => {}, () => releases++);
  const overflowed = open();
  overflowed.push(new ArrayBuffer(256 * 1024));
  overflowed.push(new ArrayBuffer(1));
  assert.equal(await overflowed.read(), null);
  await assert.rejects(overflowed.write(new ArrayBuffer(1)));
  const closed = open();
  const reading = closed.read();
  closed.close();
  assert.equal(await reading, null);
  assert.equal(releases, 2);
});

test('joins only the exact service and exposes the binary channel only after pinning', async () => {
  const { observed, found, tlsListeners } = mockNetwork();
  const transport = new LanTransport({});
  const joining = transport.join(expectedName, correctPin, expiresSoon());
  found(otherName);
  found(expectedName, '_unrelated._tcp');
  found(expectedName);
  const peer = await joining;
  assert.equal(peer.fingerprint, correctPin);
  assert.deepEqual(observed.resolutions.map((item) => item.serviceName), [expectedName]);
  assert.equal(observed.stops, 1);
  assert.deepEqual(observed.connects, [{
    address: { address: '192.168.20.4', family: 1, port: 6321 },
    secureOptions: { protocols: ['TLSv1.3'] },
    skipRemoteValidation: true,
  }]);
  const bytes = Uint8Array.of(0, 1, 255).buffer;
  await peer.channel.write(bytes);
  tlsListeners.get('message')({ message: bytes });
  assert.deepEqual(await peer.channel.read(), bytes);
  assert.deepEqual(observed.writes, [bytes]);
  transport.close();
  assert.equal(observed.closes, 0);
  peer.channel.close();
  assert.equal(observed.closes, 1);
});

test('wrong fingerprint closes the TLS socket before any application write', async () => {
  const { observed, found } = mockNetwork();
  const transport = new LanTransport({});
  const wrongPin = createHash('sha256').update('another signing key').digest('base64');
  const joining = transport.join(expectedName, wrongPin, expiresSoon());
  found(expectedName);
  await assert.rejects(joining, /无法确认对方设备身份/);
  assert.equal(observed.closes, 1);
  assert.deepEqual(observed.writes, []);
});

test('cancelling discovery stops it and rejects the old attempt', async () => {
  const { observed, found } = mockNetwork();
  const transport = new LanTransport({});
  const cancelled = transport.join(expectedName, correctPin, expiresSoon());
  transport.close();
  await assert.rejects(cancelled, /已取消连接设备/);
  found(expectedName);
  assert.equal(observed.starts, 1);
  assert.equal(observed.stops, 1);
  assert.equal(observed.sockets, 0);
});

test('a native handshake that finishes after cancellation is closed without exposing a channel', async () => {
  const { observed, facade, found } = mockNetwork();
  const prepareSocket = facade.construct;
  const began = Promise.withResolvers();
  const finished = Promise.withResolvers();
  const released = Promise.withResolvers();
  facade.construct = () => {
    const tls = prepareSocket();
    const close = tls.close;
    tls.connect = async (options) => {
      observed.connects.push(options);
      began.resolve();
      await finished.promise;
    };
    tls.close = async () => {
      await close();
      released.resolve();
    };
    return tls;
  };
  const transport = new LanTransport({});
  const joining = transport.join(expectedName, correctPin, expiresSoon());
  found(expectedName);
  await began.promise;
  transport.close();
  await assert.rejects(joining, /已取消连接设备/);
  finished.resolve();
  await released.promise;
  assert.equal(observed.closes, 1);
  assert.deepEqual(observed.writes, []);
});

test('an expired invitation never starts native discovery', async () => {
  const { observed } = mockNetwork();
  const transport = new LanTransport({});
  await assert.rejects(transport.join(expectedName, correctPin, Math.floor(Date.now() / 1000)), /配对码已失效/);
  assert.equal(observed.starts, 0);
  assert.equal(observed.sockets, 0);
});

test('a numeric Tailscale destination uses pinned TLS without mDNS for either address family', async () => {
  const { observed } = mockNetwork();
  const transport = new LanTransport({});
  const hosts = ['100.64.0.25', 'fd7a:115c:a1e0::25'];
  for (const host of hosts) {
    const peer = await transport.joinAddress(host, 30426, correctPin, expiresSoon());
    assert.equal(peer.fingerprint, correctPin);
    peer.channel.close();
  }
  assert.deepEqual(observed.binds, [
    { address: '0.0.0.0', family: 1, port: 0 },
    { address: '::', family: 2, port: 0 },
  ]);
  assert.deepEqual(observed.connects.map((route) => route.address), [
    { address: hosts[0], family: 1, port: 30426 },
    { address: hosts[1], family: 2, port: 30426 },
  ]);
  assert.equal(observed.starts, 0);
  assert.deepEqual(observed.resolutions, []);
});

test('a Tailscale destination with the wrong leaf pin closes without application writes', async () => {
  const { observed } = mockNetwork();
  const transport = new LanTransport({});
  const wrongPin = createHash('sha256').update('not the invitation leaf').digest('base64');
  await assert.rejects(transport.joinAddress('100.64.0.25', 30426, wrongPin, expiresSoon()), /无法确认对方设备身份/);
  assert.equal(observed.closes, 1);
  assert.deepEqual(observed.writes, []);
  assert.equal(observed.starts, 0);
});
