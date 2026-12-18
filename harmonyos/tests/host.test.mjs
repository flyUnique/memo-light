import assert from 'node:assert/strict';
import { createHash, createPrivateKey, createPublicKey, generateKeyPairSync, sign, verify, X509Certificate } from 'node:crypto';
import { once } from 'node:events';
import { constants, readFileSync } from 'node:fs';
import { lstat, mkdir, mkdtemp, open, readFile, rename, rm, rmdir, unlink, writeFile } from 'node:fs/promises';
import { createRequire, registerHooks, stripTypeScriptTypes } from 'node:module';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { connect as connectTls, createServer as tlsServer } from 'node:tls';

const fixtureKey = Symbol.for('memolight.test.host');
const fixtureModule = `const fixture = () => globalThis[Symbol.for('memolight.test.host')];`;
const addon = process.env.MEMOLIGHT_TLS_ADDON;
const nativeModules = new Map([
  ['libmemolight_tls.so', `${fixtureModule}
    export default { createServer: (...args) => fixture().tls.createServer(...args),
      createPinnedClient: (...args) => fixture().tls.createPinnedClient(...args) };`],
  ['../network/RelayTransport', 'export const registerRelay = undefined;'],
  ['../nearby/NearbyBluetooth', `export const NearbyError = undefined, NearbyPublication = undefined,
    startBluetoothOffer = undefined, startLanOffer = undefined;`],
  ['@kit.AbilityKit', 'export const common = {};'],
  ['@kit.BasicServicesKit', `${fixtureModule}
    export const deviceInfo = { get sdkApiVersion() { return fixture().version; } };`],
  ['@kit.ArkTS', `export const util = {
    generateRandomUUID: () => crypto.randomUUID(),
    Base64Helper: class {
      encodeToStringSync(bytes) { return Buffer.from(bytes).toString('base64'); }
      decodeSync(text) { return Uint8Array.from(Buffer.from(text, 'base64')); }
    },
    TextEncoder: class { encodeInto(text) { return new TextEncoder().encode(text); } },
    TextDecoder: { create: encoding => ({ decodeToString: bytes => new TextDecoder(encoding).decode(bytes) }) },
  };`],
  ['@kit.CoreFileKit', `${fixtureModule}
    export const fileIo = new Proxy({}, { get: (_target, key) => fixture().files[key] });`],
  ['@kit.CryptoArchitectureKit', `${fixtureModule}
    export const cryptoFramework = new Proxy({}, { get: (_target, key) => fixture().crypto[key] });`],
  ['@kit.DeviceCertificateKit', `${fixtureModule}
    export const cert = new Proxy({}, { get: (_target, key) => fixture().certificates[key] });`],
  ['@kit.NetworkKit', `${fixtureModule}
    export const connection = {};
    export const socket = { constructTCPSocketServerInstance: () => fixture().server() };
    export const mdns = { addLocalService: (...args) => fixture().add(...args),
      removeLocalService: (...args) => fixture().remove(...args) };`],
]);

registerHooks({
  resolve(specifier, context, next) {
    const source = nativeModules.get(specifier);
    if (source) return { url: `data:text/javascript,${encodeURIComponent(source)}`, shortCircuit: true };
    if (context.parentURL?.includes('/ets/') && specifier.startsWith('.') && !/\.(ets|ts)$/.test(specifier)) {
      return next(specifier + (specifier.startsWith('../network/') ? '.ets' : '.ts'), context);
    }
    return next(specifier, context);
  },
  load(url, context, next) {
    if (!url.endsWith('.ets')) return next(url, context);
    return { source: stripTypeScriptTypes(readFileSync(new URL(url), 'utf8')), format: 'module', shortCircuit: true };
  },
});

const { canHostTls, startTcpListener, publishLanInvitation } = await import('../entry/src/main/ets/network/TlsHost.ets');

function mockHost(version = 20, boundAddress = undefined) {
  const callbacks = new Map();
  const observed = { close: 0, starts: [], added: [], removed: [] };
  let listening = false;
  const fake = {
    async listen(options) {
      observed.starts.push(options);
      await Promise.resolve();
      listening = true;
    },
    async getLocalAddress() {
      assert.equal(callbacks.has('connect'), true);
      return { address: boundAddress ?? observed.starts.at(-1).address, port: 32514 };
    },
    on(name, callback) {
      assert.equal(listening, true, 'Network Kit registers only on a native listening server');
      callbacks.set(name, callback);
    },
    off: (name) => callbacks.delete(name),
    close: async () => { observed.close++; },
  };
  globalThis[fixtureKey] = {
    version,
    server: () => fake,
    add: async (_context, service) => { observed.added.push(service); return service; },
    remove: async (_context, service) => { observed.removed.push(service); return service; },
  };
  return { observed, callbacks };
}

function nativeCandidate(port, address = '127.0.0.1') {
  const events = new Map();
  const observed = { close: 0, writes: [] };
  return {
    observed,
    arrival: (bytes) => events.get('message')({ message: bytes }),
    socket: {
      getRemoteAddress: async () => ({ address, port }),
      on: (name, callback) => events.set(name, callback),
      off: (name) => events.delete(name),
      send: async (bytes) => { observed.writes.push(bytes); },
      close: async () => { observed.close++; },
    },
  };
}

function mockIdentity() {
  const descriptors = new Map();
  const publicKey = (key, kind = 'crypto') => ({ key, kind, getEncoded: () => ({ data: key.export({ format: 'der', type: 'spki' }) }) });
  const privateKey = key => ({
    key,
    getEncoded: () => ({ data: key.export({ format: 'der', type: 'sec1' }) }),
    getEncodedDer: format => {
      assert.equal(format, 'PKCS8');
      return { data: key.export({ format: 'der', type: 'pkcs8' }) };
    },
  });
  const files = {
    OpenMode: {
      READ_ONLY: constants.O_RDONLY, WRITE_ONLY: constants.O_WRONLY, READ_WRITE: constants.O_RDWR,
      NOFOLLOW: constants.O_NOFOLLOW, NONBLOCK: constants.O_NONBLOCK, CREATE: constants.O_CREAT, DIR: constants.O_DIRECTORY,
    },
    async open(path, flags) {
      const handle = await open(path, flags, 0o600);
      descriptors.set(handle.fd, handle);
      return { fd: handle.fd, lock: async () => {} };
    },
    async close(file) {
      const handle = descriptors.get(file.fd);
      descriptors.delete(file.fd);
      await handle.close();
    },
    lstat: async path => {
      try { return await lstat(path); }
      catch (error) {
        if (error.code === 'ENOENT') throw { code: 13900002 };
        throw error;
      }
    },
    stat: async fd => descriptors.get(fd).stat(),
    read: async (fd, bytes, options) =>
      (await descriptors.get(fd).read(Buffer.from(bytes), 0, bytes.byteLength, options.offset)).bytesRead,
    write: async (fd, bytes) => (await descriptors.get(fd).write(Buffer.from(bytes))).bytesWritten,
    fsync: async fd => descriptors.get(fd).sync(),
    mkdtemp: async prefix => mkdtemp(prefix.replace(/XXXXXX$/, '')),
    rename, rmdir, unlink,
  };
  let generated = 0;
  const crypto = {
    createRandom: () => ({ generateRandom: async length => ({ data: new Uint8Array(length).fill(51) }) }),
    createAsyKeyGenerator: name => {
      assert.equal(name, 'ECC256');
      return {
        async generateKeyPair() {
          generated++;
          const pair = generateKeyPairSync('ec', { namedCurve: 'prime256v1' });
          return { pubKey: publicKey(pair.publicKey), priKey: privateKey(pair.privateKey) };
        },
        async convertKey(pub, pri) {
          return {
            pubKey: publicKey(createPublicKey({ key: pub.data, format: 'der', type: 'spki' })),
            priKey: privateKey(createPrivateKey({ key: pri.data, format: 'der', type: 'sec1' })),
          };
        },
      };
    },
    createSign(name) {
      assert.equal(name, 'ECC256|SHA256');
      let privateMaterial;
      return { init: async material => { privateMaterial = material.key; },
        sign: async input => ({ data: sign('sha256', input.data, privateMaterial) }) };
    },
    createVerify(name) {
      assert.equal(name, 'ECC256|SHA256');
      let publicMaterial;
      return { init: async material => { assert.equal(material.kind, 'crypto'); publicMaterial = material.key; },
        verify: async (input, signature) => verify('sha256', input.data, publicMaterial, signature.data) };
    },
    createMd(algorithm) {
      const hash = createHash(algorithm);
      return { update: async input => { hash.update(input.data); }, digest: async () => ({ data: hash.digest() }) };
    },
  };
  const certificates = {
    EncodingFormat: { FORMAT_DER: 0 },
    async createX509Cert(input) {
      const leaf = new X509Certificate(input.data);
      return {
        getPublicKey: () => publicKey(leaf.publicKey, 'certificate'),
        checkValidityWithDate: date => {
          assert.match(date, /^\d{12}Z$/);
          assert.ok(leaf.validFromDate < new Date() && leaf.validToDate > new Date());
        },
        verify: async material => { assert.equal(material.kind, 'certificate'); assert.ok(leaf.verify(material.key)); },
        getEncoded: async () => ({ data: leaf.raw }),
      };
    },
  };
  globalThis[fixtureKey] = { files, crypto, certificates };
  return { generationCount: () => generated };
}

test('API 12 never binds an invitation listener', async () => {
  const { observed } = mockHost(12);
  assert.equal(canHostTls(), false);
  await assert.rejects(startTcpListener('0.0.0.0', () => {}), /当前系统/);
  assert.deepEqual(observed.starts, []);
});

test('a newer system without the public close method cannot offer invitations', async () => {
  const { observed } = mockHost();
  delete globalThis[fixtureKey].server().close;
  assert.equal(canHostTls(), false);
  await assert.rejects(startTcpListener('0.0.0.0', () => {}), /当前系统/);
  assert.deepEqual(observed.starts, []);
});

test('network listener buffers early data and keeps handed-off sockets open', async () => {
  const { observed, callbacks } = mockHost();
  const accepted = Promise.withResolvers();
  const listener = await startTcpListener('0.0.0.0', channel => accepted.resolve(channel));
  assert.equal(listener.port, 32514);
  assert.deepEqual(observed.starts[0], { address: '0.0.0.0', port: 0, family: 1 });
  const valid = nativeCandidate(31456);
  const connect = callbacks.get('connect');
  connect(valid.socket);
  const first = Uint8Array.of(128, 255).buffer;
  valid.arrival(first);
  const channel = await accepted.promise;
  assert.deepEqual(await channel.read(), first);
  listener.close();
  listener.close();
  assert.equal(observed.close, 1);
  assert.equal(valid.observed.close, 0);
  const late = nativeCandidate(31457);
  connect(late.socket);
  assert.equal(late.observed.close, 1);
  await channel.write(first);
  assert.deepEqual(valid.observed.writes, [{ data: first }]);
  channel.close();
  assert.equal(valid.observed.close, 1);
});

test('keeps Tailnet binds exact and rejects wildcard fallback and malformed literals', async () => {
  const { observed } = mockHost(20, 'fd7a:115c:a1e0::25');
  const expanded = 'FD7A:115C:A1E0:0:0:0:0:25';
  const listener = await startTcpListener(expanded, () => {});
  assert.deepEqual(observed.starts[0], { address: expanded, family: 2, port: 0 });
  listener.close();

  const wrong = mockHost(20, '::');
  await assert.rejects(startTcpListener(expanded, () => {}), /无法创建本机配对监听/);
  assert.equal(wrong.observed.close, 1);
  const blocked = mockHost();
  await assert.rejects(startTcpListener('fd7a::::25', () => {}), /数值地址/);
  assert.deepEqual(blocked.observed.starts, []);
});

test('mDNS keeps the exact service name and withdraws it once', async () => {
  const { observed } = mockHost();
  const name = 'Memolight-00000000-0000-4000-8000-000000000001';
  const lease = await publishLanInvitation({}, name, 32514);
  lease.close();
  lease.close();
  assert.deepEqual(observed.added, [{ serviceType: '_memolight._tcp', serviceName: name, port: 32514 }]);
  assert.deepEqual(observed.removed, observed.added);
});

test('generates a private P-256 identity, usable by a real TLS context and stable across reload', async (t) => {
  const { generationCount } = mockIdentity();
  const { loadHostIdentity } = await import('../entry/src/main/ets/network/HostIdentity.ets');
  const filesDir = await mkdtemp(join(tmpdir(), 'memolight-host-test-'));
  t.after(() => rm(filesDir, { force: true, recursive: true }));
  const context = { filesDir };
  const first = await loadHostIdentity(context);
  const leaf = new X509Certificate(first.certificatePem);
  const key = createPrivateKey(first.privateKeyPem);
  assert.equal(leaf.subject, 'CN=Memolight');
  assert.equal(leaf.issuer, leaf.subject);
  assert.equal(leaf.ca, false);
  assert.equal(leaf.publicKey.asymmetricKeyDetails.namedCurve, 'prime256v1');
  assert.equal(leaf.verify(createPublicKey(key)), true);
  assert.equal(first.fingerprint, createHash('sha256').update(leaf.raw).digest('base64'));
  const server = tlsServer({ cert: first.certificatePem, key: first.privateKeyPem, minVersion: 'TLSv1.3' });
  t.after(() => new Promise((resolve) => server.close(resolve)));
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  const client = connectTls({ host: '127.0.0.1', port: server.address().port, rejectUnauthorized: false, minVersion: 'TLSv1.3' });
  try {
    await once(client, 'secureConnect');
    assert.equal(client.getProtocol(), 'TLSv1.3');
    assert.equal(createHash('sha256').update(client.getPeerCertificate().raw).digest('base64'), first.fingerprint);
  } finally {
    client.destroy();
  }
  assert.deepEqual(await loadHostIdentity(context), first);
  assert.equal(generationCount(), 1);
  const storage = join(filesDir, '.memolight-identity');
  assert.equal((await lstat(storage)).mode & 0o077, 0);

  const file = join(storage, 'identity');
  const parts = (await readFile(file, 'utf8')).split('\n');
  const unrelated = generateKeyPairSync('ec', { namedCurve: 'prime256v1' });
  parts[2] = unrelated.privateKey.export({ format: 'der', type: 'sec1' }).toString('base64');
  const mismatched = parts.join('\n');
  await writeFile(file, mismatched);
  await assert.rejects(loadHostIdentity(context), /无法读取或创建本机配对身份/);
  assert.equal(await readFile(file, 'utf8'), mismatched);
  assert.equal(generationCount(), 1);
});

test('a partial or incompatible identity is preserved and never silently rotated', async (t) => {
  const { generationCount } = mockIdentity();
  const { loadHostIdentity } = await import('../entry/src/main/ets/network/HostIdentity.ets');
  const filesDir = await mkdtemp(join(tmpdir(), 'memolight-host-test-'));
  t.after(() => rm(filesDir, { force: true, recursive: true }));
  const storage = join(filesDir, '.memolight-identity');
  await mkdir(storage, { mode: 0o700 });
  const context = { filesDir };
  await assert.rejects(loadHostIdentity(context), /无法读取或创建本机配对身份/);
  const file = join(storage, 'identity');
  await writeFile(file, 'memolight-identity:9\nunfinished\n', { mode: 0o600 });
  await assert.rejects(loadHostIdentity(context), /无法读取或创建本机配对身份/);
  assert.equal(await readFile(file, 'utf8'), 'memolight-identity:9\nunfinished\n');
  assert.equal(generationCount(), 0);
});

async function listeningHost(t) {
  mockIdentity();
  const identity = globalThis[fixtureKey];
  const { callbacks, observed } = mockHost();
  Object.assign(globalThis[fixtureKey], identity, { tls: createRequire(import.meta.url)(addon) });
  const { ChannelHost } = await import('../entry/src/main/ets/backup/ChannelHost.ets');
  const { Invitation } = await import('../entry/src/main/ets/protocol/Invitation.ts');
  const filesDir = await mkdtemp(join(tmpdir(), 'memolight-host-test-'));
  t.after(() => rm(filesDir, { force: true, recursive: true }));
  const matched = Promise.withResolvers();
  const host = new ChannelHost({ filesDir }, matched.resolve, matched.reject);
  t.after(() => host.close());
  const invitation = Invitation.forJoin((await host.start('lan', {}, false)).code);
  const connect = callbacks.get('connect');
  return { connect, host, invitation, matched, observed };
}

test('stalled LAN handshakes release their sockets at timeout and on invitation cancellation',
  { skip: !addon }, async t => {
    t.mock.timers.enable({ apis: ['setTimeout'] });
    const { connect, host, observed } = await listeningHost(t);
    const slow = nativeCandidate(1);
    connect(slow.socket);
    await new Promise(resolve => setImmediate(resolve));
    assert.equal(slow.observed.close, 0);
    t.mock.timers.tick(15_000);
    await new Promise(resolve => setImmediate(resolve));
    assert.equal(slow.observed.close, 1);
    assert.equal(observed.close, 0);
    const pending = nativeCandidate(2);
    connect(pending.socket);
    host.close();
    assert.equal(pending.observed.close, 1);
    assert.equal(observed.close, 1);
    assert.deepEqual(observed.removed, observed.added);
  });

test('LAN host authenticates TCP with native TLS, releases competing handshakes and retains the winner',
  { skip: !addon, timeout: 5000 }, async t => {
    const { connect, invitation, matched, observed } = await listeningHost(t);
    const { BufferedByteChannel } = await import('../entry/src/main/ets/network/BufferedByteChannel.ts');
    const { joinLink } = await import('../entry/src/main/ets/network/LinkTransport.ets');
    const { joinInvitation } = await import('../entry/src/main/ets/protocol/Pairing.ts');
    const pending = [1, 2, 3].map(port => nativeCandidate(port));
    for (const attempt of pending) connect(attempt.socket);
    const winner = nativeCandidate(4);
    const client = new BufferedByteChannel(async bytes => winner.arrival(bytes), () => {});
    winner.socket.send = async ({ data }) => client.push(data);
    connect(winner.socket);
    const overflow = nativeCandidate(5);
    connect(overflow.socket);
    assert.equal(overflow.observed.close, 1);
    const verified = await joinLink(client, invitation.fingerprint, invitation.expiresAt);
    t.after(() => verified.channel.close());
    const peer = await joinInvitation(invitation, verified);
    const accepted = await matched.promise;
    t.after(() => accepted.close());
    assert.equal(observed.close, 1);
    assert.deepEqual(observed.removed, observed.added);
    for (const attempt of pending) assert.equal(attempt.observed.close, 1);
    assert.equal(winner.observed.close, 0);
    await Promise.all([peer.approve(), accepted.approve()]);
    peer.close();
    accepted.close();
    assert.equal(winner.observed.close, 1);
  });
