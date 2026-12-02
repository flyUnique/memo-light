import assert from 'node:assert/strict';
import { execFileSync, spawn } from 'node:child_process';
import { createHash, X509Certificate } from 'node:crypto';
import { once } from 'node:events';
import { readFileSync } from 'node:fs';
import { mkdtemp, readFile, rm } from 'node:fs/promises';
import { createRequire, registerHooks, stripTypeScriptTypes } from 'node:module';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { Duplex } from 'node:stream';
import test from 'node:test';
import { connect, createSecureContext, TLSSocket } from 'node:tls';
import { fileURLToPath } from 'node:url';

const network = {
  connection: { async getAddressesByName() { return [{ address: '127.0.0.1', family: 1 }]; } },
  socket: { Protocol: { TLSv12: 'TLSv1.2', TLSv13: 'TLSv1.3' } },
};
globalThis.memolightRelayNetwork = network;
const addon = process.env.MEMOLIGHT_TLS_ADDON;
if (addon !== undefined) globalThis.memolightNativeTls = createRequire(import.meta.url)(addon);
const modules = new Map([
  ['@kit.NetworkKit', 'export const { connection, socket } = globalThis.memolightRelayNetwork;'],
  ['@kit.DeviceCertificateKit', 'export const cert = { EncodingFormat: { FORMAT_DER: 1 } };'],
  ['libmemolight_tls.so', 'export default globalThis.memolightNativeTls;'],
  ['@kit.CryptoArchitectureKit', `import { createHash } from 'node:crypto';
    export const cryptoFramework = { createMd() {
      const hash = createHash('sha256');
      return { async update({data}) { hash.update(data); }, async digest() { return {data: hash.digest()}; } };
    } };`],
]);

registerHooks({
  resolve(specifier, context, nextResolve) {
    const mock = modules.get(specifier);
    if (mock) return { url: 'data:text/javascript,' + encodeURIComponent(mock), shortCircuit: true };
    if (context.parentURL?.includes('/ets/') && specifier.startsWith('.') && !/\.(ets|ts)$/.test(specifier)) {
      return nextResolve(specifier + '.ts', context);
    }
    return nextResolve(specifier, context);
  },
  load(url, context, nextLoad) {
    if (url.endsWith('.ets')) {
      return { format: 'module', source: stripTypeScriptTypes(readFileSync(new URL(url), 'utf8'), { mode: 'transform' }), shortCircuit: true };
    }
    return nextLoad(url, context);
  },
});

const { joinRelay, registerRelayRoom, relayTicket, matchesRelayIdentity } =
  await import('../entry/src/main/ets/protocol/RelayHandshake.ts');
const { openRelayJoin, registerRelay } = await import('../entry/src/main/ets/network/RelayTransport.ets');
const { Invitation } = await import('../entry/src/main/ets/protocol/Invitation.ts');
const room = '00112233-4455-6677-8899-AABBCCDDEEFF';
const ticket = Buffer.alloc(32, 0xa5);
const digest = createHash('sha256').update(ticket).digest();
const key = '16'.repeat(32);
const expiresAt = Date.now() / 1000 + 120;

function channel(chunks) {
  return {
    closed: false, writes: [],
    async read() { return chunks.length ? Uint8Array.from(chunks.shift()).buffer : null; },
    async write(data) { this.writes.push(Buffer.from(data).toString('ascii')); },
    close() { this.closed = true; },
  };
}

test('relay registration writes ticket digest and preserves bytes coalesced with R and M', async () => {
  const stream = channel([[82, 77, 0x16, 3, 1], [4]]);
  const link = await registerRelayRoom(stream, room, digest, key, expiresAt);
  assert.deepEqual(stream.writes, ['MLR1 HOST ' + room.toLowerCase() + ' ' + digest.toString('hex') + ' ' + key + '\n']);
  assert.deepEqual(Buffer.from(await link.read()), Buffer.from([0x16, 3, 1]));
  assert.deepEqual(Buffer.from(await link.read()), Buffer.from([4]));
  link.close();
  assert.equal(stream.closed, true);
});

function exactBuffer(bytes) {
  return bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength);
}

function nodeTlsSocket(ca, metrics) {
  const handlers = new Map();
  let stream;
  return {
    async bind() {},
    async setExtraOptions() {},
    on(kind, callback) { handlers.set(kind, callback); },
    off(kind) { handlers.delete(kind); },
    async connect({ address, secureOptions, skipRemoteValidation }) {
      assert.equal(skipRemoteValidation, false);
      assert.equal(secureOptions.ca, undefined);
      stream = connect({ host: address.address, port: address.port, ca, rejectUnauthorized: true, minVersion: 'TLSv1.2',
        checkServerIdentity: () => undefined }); // Emulates a TLS adapter which delegates hostname verification to ArkTS.
      stream.on('data', bytes => handlers.get('message')?.({ message: exactBuffer(bytes) }));
      stream.on('error', () => handlers.get('error')?.());
      stream.on('close', () => handlers.get('close')?.());
      await once(stream, 'secureConnect');
    },
    async getRemoteCertificate() { return { data: stream.getPeerCertificate().raw, encodingFormat: 1 }; },
    async send(bytes) {
      metrics.writes++;
      await new Promise((resolve, reject) => stream.write(new Uint8Array(bytes), error => error ? reject(error) : resolve()));
    },
    async close() { stream?.destroy(); },
  };
}

function relayDuplex(link) {
  return new Duplex({
    read() { link.read().then(bytes => this.push(bytes === null ? null : Buffer.from(bytes)), error => this.destroy(error)); },
    write(bytes, _encoding, done) { link.write(exactBuffer(bytes)).then(() => done(), done); },
    destroy(error, done) { link.close(); done(error); },
  });
}

test('the ArkTS relay adapter trusts a test CA and hostname before using the real Python relay', { timeout: 20_000 }, async () => {
  const folder = await mkdtemp(join(tmpdir(), 'memolight-real-relay-'));
  const certificate = join(folder, 'cert.pem');
  const privateKey = join(folder, 'private.pem');
  let server;
  let exit;
  let host;
  let client;
  let deviceHost;
  let deviceClient;
  let nativeHost;
  let nativeJoin;
  try {
    execFileSync('openssl', ['req', '-new', '-x509', '-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:P-256', '-nodes', '-days', '1',
      '-subj', '/CN=relay.example', '-keyout', privateKey, '-out', certificate, '-addext', 'subjectAltName=DNS:relay.example'], { stdio: 'ignore' });
    server = spawn('python3', ['-B', fileURLToPath(new URL('../../Relay/server.py', import.meta.url)), '--cert', certificate,
      '--key', privateKey, '--port', '0'], { env: { ...process.env, MEMOLIGHT_RELAY_ACCESS_KEY: key }, stdio: ['ignore', 'pipe', 'pipe'] });
    exit = once(server, 'exit');
    const port = await new Promise((resolve, reject) => {
      let text = '';
      server.stdout.setEncoding('utf8');
      server.stdout.on('data', chunk => {
        text += chunk;
        const match = /TCP .*?([0-9]+)\s*\n/.exec(text);
        if (match) resolve(Number(match[1]));
      });
      server.on('error', reject);
      server.on('exit', () => reject(new Error('Relay exited before listening.')));
    });
    const trusted = await readFile(certificate);
    const metrics = { writes: 0 };
    const operatorTicket = ticket.toString('base64');
    const request = (hostname, nonce = ticket) => Invitation.parse('memolight-backup:2:' +
      [room, operatorTicket, Buffer.alloc(32, 0x73).toString('base64'), Math.floor(expiresAt), 'relay', hostname, port, nonce.toString('base64')].join('|'));
    network.socket.constructTLSSocketInstance = () => nodeTlsSocket(undefined, metrics);
    await assert.rejects(openRelayJoin(request('relay.example')), { code: 'network' });
    network.socket.constructTLSSocketInstance = () => nodeTlsSocket(trusted, metrics);
    await assert.rejects(registerRelay('wrong.example', port, key, room, operatorTicket, expiresAt), { code: 'identity' });
    assert.equal(metrics.writes, 0);
    host = await registerRelay('relay.example', port, key, room, operatorTicket, expiresAt);
    await assert.rejects(openRelayJoin(request('relay.example', Buffer.alloc(32))), { code: 'invalidInvitation' });
    client = await openRelayJoin(request('relay.example'));
    await client.write(Uint8Array.of(0x16, 3, 1).buffer);
    assert.deepEqual(new Uint8Array(await host.read()), Uint8Array.of(0x16, 3, 1));
    await host.write(Uint8Array.of(0x17, 3, 3).buffer);
    assert.deepEqual(new Uint8Array(await client.read()), Uint8Array.of(0x17, 3, 3));
    const identity = join(folder, 'device.pem');
    const deviceKey = join(folder, 'device-key.pem');
    execFileSync('openssl', ['req', '-new', '-x509', '-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:P-256', '-nodes', '-days', '1',
      '-subj', '/CN=Memolight device fixture', '-keyout', deviceKey, '-out', identity], { stdio: 'ignore' });
    const deviceCert = await readFile(identity);
    if (addon !== undefined) {
      const { acceptLink, joinLink } = await import('../entry/src/main/ets/network/LinkTransport.ets');
      const fingerprint = createHash('sha256').update(new X509Certificate(deviceCert).raw).digest('base64');
      assert.notEqual(fingerprint, createHash('sha256').update(new X509Certificate(trusted).raw).digest('base64'));
      [nativeHost, nativeJoin] = await Promise.all([
        acceptLink(host, { certificatePem: deviceCert.toString(), privateKeyPem: await readFile(deviceKey, 'utf8'),
          fingerprint }, expiresAt, true),
        joinLink(client, fingerprint, expiresAt),
      ]);
      await nativeJoin.channel.write(exactBuffer(Buffer.from('inner request')));
      assert.equal(Buffer.from(await nativeHost.read()).toString(), 'inner request');
      await nativeHost.write(exactBuffer(Buffer.from('inner response')));
      assert.equal(Buffer.from(await nativeJoin.channel.read()).toString(), 'inner response');
      return;
    }
    const secureContext = createSecureContext({ cert: deviceCert, key: await readFile(deviceKey), minVersion: 'TLSv1.3' });
    deviceHost = new TLSSocket(relayDuplex(host), { isServer: true, secureContext });
    const ready = once(deviceHost, 'secure');
    deviceClient = connect({ socket: relayDuplex(client), rejectUnauthorized: false, minVersion: 'TLSv1.3' });
    await Promise.all([ready, once(deviceClient, 'secureConnect')]);
    assert.equal(deviceClient.getProtocol(), 'TLSv1.3');
    const inner = new X509Certificate(deviceClient.getPeerCertificate().raw).fingerprint256;
    assert.equal(inner, new X509Certificate(deviceCert).fingerprint256);
    assert.notEqual(inner, new X509Certificate(trusted).fingerprint256);
    const requestAtHost = once(deviceHost, 'data');
    deviceClient.write('inner request');
    assert.equal((await requestAtHost)[0].toString(), 'inner request');
    const responseAtClient = once(deviceClient, 'data');
    deviceHost.write('inner response');
    assert.equal((await responseAtClient)[0].toString(), 'inner response');
  } finally {
    deviceClient?.destroy();
    deviceHost?.destroy();
    nativeJoin?.channel.close();
    nativeHost?.close();
    client?.close();
    host?.close();
    if (server?.exitCode === null) server.kill();
    if (exit) await exit;
    await rm(folder, { force: true, recursive: true });
  }
});

test('joining sends the one-time ticket and rejects an unmatched room or expiry', async () => {
  const stream = channel([[77, 0x16, 3, 1]]);
  const link = await joinRelay(stream, room, relayTicket(ticket.toString('base64')), expiresAt);
  assert.deepEqual(stream.writes, ['MLR1 JOIN ' + room.toLowerCase() + ' ' + ticket.toString('hex') + '\n']);
  assert.deepEqual(Buffer.from(await link.read()), Buffer.from([0x16, 3, 1]));
  const denied = channel([[88]]);
  await assert.rejects(joinRelay(denied, room, ticket, expiresAt), { code: 'invalidInvitation' });
  assert.equal(denied.closed, true);
  const expired = channel([]);
  await assert.rejects(joinRelay(expired, room, ticket, 1), { code: 'expiredInvitation' });
  assert.deepEqual(expired.writes, []);
  assert.equal(expired.closed, true);
});

test('cancelling relay negotiation releases a late native bind without starting TLS or writing tickets', async () => {
  let start;
  let finish;
  let stop;
  let closeAttempt;
  const started = new Promise(resolve => { start = resolve; });
  const binding = new Promise(resolve => { finish = resolve; });
  const closed = new Promise(resolve => { stop = resolve; });
  let connectionCalls = 0;
  let writes = 0;
  network.socket.constructTLSSocketInstance = () => ({
    bind() { start(); return binding; },
    off() {},
    async connect() { connectionCalls++; },
    async send() { writes++; },
    async close() { stop(); },
  });
  const encoded = ticket.toString('base64');
  const invitation = Invitation.parse('memolight-backup:2:' + [room, encoded, encoded, Math.floor(expiresAt),
    'relay', 'relay.example', 443, encoded].join('|'));
  const pending = openRelayJoin(invitation, (close) => { closeAttempt = close; });
  await started;
  closeAttempt();
  await assert.rejects(pending, { code: 'closed' });
  finish();
  await closed;
  assert.equal(connectionCalls, 0);
  assert.equal(writes, 0);
});

test('relay leaf identity matches only typed SAN entries, with strict single-label wildcards', async () => {
  const folder = await mkdtemp(join(tmpdir(), 'memolight-relay-san-'));
  try {
    const cert = join(folder, 'cert.pem');
    execFileSync('openssl', ['req', '-new', '-x509', '-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:P-256', '-nodes',
      '-days', '1', '-subj', '/CN=legacy.relay.example', '-keyout', join(folder, 'key.pem'), '-out', cert,
      '-addext', 'subjectAltName=DNS:Relay.Example, DNS:*.relay.example, DNS:192.0.2.101, IP:192.0.2.100, IP:2001:db8::5, URI:https://other.example/'], { stdio: 'ignore' });
    const der = new X509Certificate(await readFile(cert)).raw;
    assert.equal(matchesRelayIdentity(der, 'relay.example'), true);
    assert.equal(matchesRelayIdentity(der, 'a.relay.example'), true);
    assert.equal(matchesRelayIdentity(der, 'a.b.relay.example'), false);
    assert.equal(matchesRelayIdentity(der, 'other.example'), false);
    assert.equal(matchesRelayIdentity(der, '192.0.2.100'), true);
    assert.equal(matchesRelayIdentity(der, '192.0.2.101'), false);
    assert.equal(matchesRelayIdentity(der, '2001:0db8::5'), true);
    assert.equal(matchesRelayIdentity(der, '2001:db8::6'), false);
    assert.equal(matchesRelayIdentity(der.subarray(0, der.length - 1), 'relay.example'), false);
  } finally {
    await rm(folder, { force: true, recursive: true });
  }
});
