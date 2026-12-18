import { AsyncLocalStorage } from 'node:async_hooks';
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { createHash, X509Certificate } from 'node:crypto';
import { once } from 'node:events';
import { mkdtemp, readFile, rm } from 'node:fs/promises';
import { createRequire, registerHooks } from 'node:module';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { setTimeout as delay } from 'node:timers/promises';
import { connect, createServer } from 'node:tls';

registerHooks({
  resolve(specifier, context, nextResolve) {
    if (context.parentURL?.includes('/ets/') && specifier.startsWith('.') && !specifier.endsWith('.ts')) {
      return nextResolve(specifier + '.ts', context);
    }
    return nextResolve(specifier, context);
  },
});

const { Invitation, localJoinDeadline } = await import('../entry/src/main/ets/protocol/Invitation.ts');
const { BYTE_LIMIT, Control, ProtocolError, Wire } = await import('../entry/src/main/ets/protocol/Wire.ts');
const { HostInvitation, PairingConnection, joinInvitation, joinNearby } = await import('../entry/src/main/ets/protocol/Pairing.ts');
const { NearbyOffer } = await import('../entry/src/main/ets/protocol/NearbyOffer.ts');
const { BackupSession, PhotoError, OFFER_DECISION_MS } = await import('../entry/src/main/ets/protocol/Session.ts');
const { LinkTlsChannel } = await import('../entry/src/main/ets/network/LinkTlsChannel.ts');
const { BufferedByteChannel } = await import('../entry/src/main/ets/network/BufferedByteChannel.ts');
const fixture = JSON.parse(await readFile(new URL('../../Tests/Fixtures/Protocol/v3.json', import.meta.url), 'utf8'));
const nearbyFixture = JSON.parse(await readFile(new URL('../../Tests/Fixtures/Protocol/nearby-v1.json', import.meta.url), 'utf8'));
const invitation = Invitation.parse(fixture.invitation);
const PHOTO = Uint8Array.from({ length: 130_011 }, (_, index) => (index * 13) % 251);
const DIGEST = createHash('sha256').update(PHOTO).digest('hex');

function duplex() {
  const buffers = [[], []];
  const waiting = [null, null];
  let closed = false;
  function wake(side, value) {
    if (waiting[side] === null) {
      if (value !== null) buffers[side].push(value);
    } else {
      const resolve = waiting[side];
      waiting[side] = null;
      resolve(value);
    }
  }
  function endpoint(side) {
    return {
      async read() {
        if (buffers[side].length) return buffers[side].shift();
        if (closed) return null;
        return new Promise(resolve => { assert.equal(waiting[side], null); waiting[side] = resolve; });
      },
      async write(bytes) {
        if (closed) throw new Error('socket closed');
        // Feed the receiver both fragmented headers and coalesced bytes.
        const split = Math.min(2, bytes.byteLength);
        wake(1 - side, bytes.slice(0, split));
        if (split < bytes.byteLength) wake(1 - side, bytes.slice(split));
      },
      close() {
        closed = true;
        wake(0, null);
        wake(1, null);
      },
    };
  }
  return [endpoint(0), endpoint(1)];
}

function library(firstWriteDelay = 0) {
  const originals = new Map();
  let rejectStorage = false;
  let aborted = 0;
  return {
    originals,
    get aborted() { return aborted; },
    failNextWrite() { rejectStorage = true; },
    async contains(photo) { return originals.has(photo.digest); },
    async begin(photo) {
      const chunks = [];
      return {
        async write(chunk) {
          if (rejectStorage) { rejectStorage = false; throw new PhotoError('storage'); }
          if (firstWriteDelay && !chunks.length) await delay(firstWriteDelay);
          chunks.push(Buffer.from(chunk));
        },
        async commit() {
          const body = Buffer.concat(chunks);
          assert.equal(body.length, photo.byteCount);
          assert.equal(createHash('sha256').update(body).digest('hex'), photo.digest);
          if (originals.has(photo.digest)) return false;
          originals.set(photo.digest, body);
          return true;
        },
        async abort() { aborted++; },
      };
    },
  };
}

function prepare(bytes = PHOTO, displayName = '照片.jpg', breakAfterFirstChunk = false) {
  const digest = createHash('sha256').update(bytes).digest('hex');
  return async () => ({
    descriptor: { digest, byteCount: bytes.length, displayName },
    async open() {
      let read = 0;
      return {
        async read(maxBytes) {
          assert.ok(maxBytes > 0 && maxBytes <= 64 * 1024);
          if (breakAfterFirstChunk && read > 0) throw new PhotoError('sourceUnavailable');
          if (read === bytes.length) return null;
          const next = bytes.subarray(read, read + maxBytes);
          read += next.byteLength;
          return next;
        },
        async close() {},
      };
    },
    async dispose() {},
  });
}

async function pair(channels = duplex(), remoteInvitation = invitation, leaf = remoteInvitation.fingerprint) {
  const publisher = new HostInvitation(remoteInvitation);
  const [client, host] = await Promise.all([
    joinInvitation(remoteInvitation, { channel: channels[0], fingerprint: leaf }),
    publisher.accept(channels[1]),
  ]);
  assert.equal(client.displayId, remoteInvitation.id.slice(0, 6).toUpperCase());
  assert.equal(host.displayId, client.displayId);
  await Promise.all([client.approve(), host.approve()]);
  return [client, host];
}

// Use the same push queue as the device instead of letting the Node iterator apply backpressure.
function pushChannel(socket) {
  const channel = new BufferedByteChannel(bytes => new Promise((resolve, reject) => {
    socket.write(new Uint8Array(bytes), error => error ? reject(error) : resolve());
  }), () => socket.destroy());
  socket.on('data', chunk => channel.push(chunk.buffer.slice(chunk.byteOffset, chunk.byteOffset + chunk.byteLength)));
  socket.on('error', () => channel.end());
  socket.on('close', () => channel.end());
  return channel;
}

function socketChannel(socket) {
  const input = socket[Symbol.asyncIterator]();
  return {
    async read() {
      const chunk = await input.next();
      return chunk.done ? null : chunk.value.buffer.slice(chunk.value.byteOffset, chunk.value.byteOffset + chunk.value.byteLength);
    },
    write(bytes) {
      return new Promise((resolve, reject) => socket.write(new Uint8Array(bytes), error => error ? reject(error) : resolve()));
    },
    close() { socket.destroy(); },
  };
}

test('nearby pairing uses the shared offer and requires matching confirmation on both devices', async () => {
  const digest = async bytes => new Uint8Array(createHash('sha256').update(bytes).digest());
  const offer = NearbyOffer.parse(nearbyFixture.offer);
  assert.equal(offer.encoded(), nearbyFixture.offer);
  assert.equal(offer.displayId, nearbyFixture.displayId);
  assert.equal(offer.advertisementName, nearbyFixture.advertisementName);
  assert.deepEqual(JSON.parse(offer.hello(nearbyFixture.nonce).encoded()), nearbyFixture.hello);
  assert.equal(await offer.verification(nearbyFixture.nonce, digest), nearbyFixture.code);
  assert.throws(() => NearbyOffer.parse(offer.encoded(), offer.expiresAt), { code: 'expiredInvitation' });
  assert.throws(() => NearbyOffer.parse(offer.encoded() + '|unexpected'), { code: 'invalidInvitation' });

  const hosted = Invitation.local(offer.id, invitation.token, offer.fingerprint, offer.expiresAt);
  const publisher = new HostInvitation(hosted);
  publisher.allowNearby(offer, digest, true);
  const rejected = duplex();
  await Promise.all([
    assert.rejects(joinInvitation(hosted, { channel: rejected[0], fingerprint: offer.fingerprint }),
      { code: 'invalidInvitation' }),
    assert.rejects(publisher.accept(rejected[1]), { code: 'invalidInvitation' }),
  ]);
  const [clientIO, hostIO] = duplex();
  const [client, host] = await Promise.all([
    joinNearby(offer, { channel: clientIO, fingerprint: offer.fingerprint }, nearbyFixture.nonce, digest),
    publisher.accept(hostIO),
  ]);
  assert.equal(client.verificationCode, nearbyFixture.code);
  assert.equal(host.verificationCode, nearbyFixture.code);
  assert.throws(() => host.start(library(), () => {}), { code: 'closed' });
  await Promise.all([host.approve(), client.approve()]);
  client.close();
  host.close();
});

test('shared invitations and v3 JSON match exact frames with 64-bit photo lengths', async () => {
  assert.equal(invitation.serviceName, fixture.service);
  assert.equal(Invitation.parse(invitation.encoded()).token, invitation.token);
  const routed = fixture.invitation.replace('memolight-backup:1:', '').replaceAll(':', '|');
  const tailnet = Invitation.parse('memolight-backup:2:' + routed + '|tailscale|fd7a:115c:a1e0::9|9443');
  assert.equal(tailnet.channel, 'tailscale');
  assert.equal(tailnet.port, 9443);
  const relay = Invitation.parse('memolight-backup:2:' + routed + '|relay|Relay.Example.org.|443|' + invitation.token);
  assert.equal(relay.host, 'relay.example.org');
  assert.equal(Invitation.parse(relay.encoded()).ticket, invitation.token);
  assert.throws(() => Invitation.parse(relay.encoded().replace('relay.example.org', '0x7f000001')), { code: 'invalidInvitation' });
  assert.throws(() => Invitation.parse(tailnet.encoded().replace('fd7a:115c:a1e0::9', '100.63.0.1')), { code: 'invalidInvitation' });
  assert.throws(() => Invitation.parse(invitation.encoded(), invitation.expiresAt), { code: 'expiredInvitation' });
  const [input, output] = duplex();
  const writer = new Wire(input);
  const reader = new Wire(output);
  for (const fixtureMessage of fixture.messages) {
    const [name, fields] = Object.entries(fixtureMessage)[0];
    await writer.send(new Control(name, fields));
    const decoded = await reader.control();
    assert.deepEqual(JSON.parse(decoded.encoded()), fixtureMessage);
  }
  let frame;
  const capture = new Wire({ async read() { return null; }, async write(bytes) { frame = Buffer.from(bytes); }, close() {} });
  await capture.send(new Control('accepted', { version: 3 }));
  const raw = Buffer.from('{"accepted":{"version":3}}');
  assert.deepEqual(frame, Buffer.concat([Buffer.from([1, 0, 0, 0, raw.length]), raw]));
  await capture.sendBytes(new Uint8Array(BYTE_LIMIT));
  assert.equal(frame.length, BYTE_LIMIT + 5);
  await assert.rejects(capture.sendBytes(new Uint8Array(BYTE_LIMIT + 1)), ProtocolError);
  const [malformed, decoder] = duplex();
  await malformed.write(Uint8Array.of(2, 0, 1, 0, 1).buffer);
  await assert.rejects(new Wire(decoder).read(), { code: 'protocol' });
});

test('mismatched certificates emit zero handshake bytes and a used host cannot be replayed', async () => {
  let writes = 0;
  let closed = false;
  await assert.rejects(joinInvitation(invitation, {
    fingerprint: invitation.token,
    channel: { async read() { return null; }, async write() { writes++; }, close() { closed = true; } },
  }), { code: 'identity' });
  assert.equal(writes, 0);
  assert.equal(closed, true);
  const [input, output] = duplex();
  const publisher = new HostInvitation(invitation);
  const [joined, accepted] = await Promise.all([joinInvitation(invitation, { channel: input, fingerprint: invitation.fingerprint }), publisher.accept(output)]);
  try {
    assert.throws(() => joined.start(library(), async () => 'accept'), { code: 'closed' });
    const [replay] = duplex();
    await assert.rejects(publisher.accept(replay));
  } finally {
    joined.close();
    accepted.close();
    publisher.cancel();
  }
});

test('closing during a receive decision releases the wire and clears the unanswered offer', async () => {
  const [client, host] = await pair();
  let arrived;
  const offered = new Promise(resolve => { arrived = resolve; });
  const send = client.start(library(), async () => 'accept');
  const receive = host.start(library(), async () => {
    arrived();
    return new Promise(() => {});
  });
  const outgoing = send.send(1, prepare());
  outgoing.catch(() => {});
  await offered;
  await receive.closeAndWait();
  await assert.rejects(outgoing, { code: 'closed' });
  await send.closeAndWait();
});

test('real TLS 1.3 loopback pins the leaf and carries a two-way batch', { timeout: 15_000 }, async t => {
  const onClock = independentClocks(t);
  const directory = await mkdtemp(join(tmpdir(), 'memolight-harmony-tls-'));
  const certPath = join(directory, 'cert.pem');
  const keyPath = join(directory, 'key.pem');
  let server;
  let localSocket;
  let remoteSocket;
  try {
    execFileSync('openssl', ['req', '-new', '-x509', '-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:P-256',
      '-nodes', '-days', '1', '-subj', '/CN=Memolight fixture', '-keyout', keyPath, '-out', certPath], { stdio: 'ignore' });
    const tls = { minVersion: 'TLSv1.3', maxVersion: 'TLSv1.3' };
    const cert = await readFile(certPath);
    server = createServer({ ...tls, key: await readFile(keyPath), cert });
    server.listen(0, '127.0.0.1');
    await once(server, 'listening');
    const incoming = once(server, 'secureConnection');
    localSocket = connect({ ...tls, host: '127.0.0.1', port: server.address().port, rejectUnauthorized: false });
    await once(localSocket, 'secureConnect');
    [remoteSocket] = await incoming;
    assert.equal(localSocket.getProtocol(), 'TLSv1.3');
    const fingerprint = createHash('sha256').update(localSocket.getPeerCertificate().raw).digest('base64');
    const expected = createHash('sha256').update(new X509Certificate(cert).raw).digest('base64');
    assert.equal(fingerprint, expected);
    const local = Invitation.local('123abc00-0000-8d01-8000-c0a81404cb20', invitation.token, expected,
      Math.floor(Date.now() / 1000) + 120);
    const code = Invitation.parse(local.encoded());
    assert.equal(code.id, local.id);
    assert.equal(code.token, invitation.token);
    // The joining phone is five minutes ahead. Verify the probe and both
    // approvals over real TLS, followed by bidirectional application traffic.
    const gate = new HostInvitation(local);
    const [client, host] = await Promise.all([
      onClock(300, () => joinInvitation(Invitation.forJoin(local.encoded()),
        { channel: socketChannel(localSocket), fingerprint })),
      gate.accept(socketChannel(remoteSocket)),
    ]);
    assert.equal(client.displayId, host.displayId);
    await Promise.all([client.approve(), host.approve()]);
    const clientLibrary = library();
    const hostLibrary = library();
    const sender = client.start(clientLibrary, async () => true);
    const receiver = host.start(hostLibrary, async () => true);
    try {
      const photos = [PHOTO, PHOTO.subarray(1)];
      const prepareBatch = index => prepare(photos[index], `${index}.jpg`)();
      assert.equal((await sender.send(photos.length, prepareBatch)).progress.stored, photos.length);
      assert.equal((await receiver.send(photos.length, prepareBatch)).progress.stored, photos.length);
      assert.equal((await sender.send(photos.length, prepareBatch)).progress.skipped, photos.length);
      for (const photo of photos) {
        const digest = createHash('sha256').update(photo).digest('hex');
        assert.deepEqual(hostLibrary.originals.get(digest), Buffer.from(photo));
        assert.deepEqual(clientLibrary.originals.get(digest), Buffer.from(photo));
      }
    } finally {
      await Promise.all([sender.closeAndWait(), receiver.closeAndWait()]);
    }
  } finally {
    localSocket?.destroy();
    remoteSocket?.destroy();
    if (server) await new Promise(resolve => server.close(resolve));
    await rm(directory, { force: true, recursive: true });
  }
});

const nativeAddon = process.env.MEMOLIGHT_TLS_ADDON;
for (const route of ['code', 'nearby']) {
  test(`native link TLS (${route}) supports bidirectional transfer, replay detection and rejects the wrong pin`, {
    skip: nativeAddon === undefined, timeout: 15_000
  }, async t => {
    const addon = createRequire(import.meta.url)(nativeAddon);
    const directory = await mkdtemp(join(tmpdir(), 'memolight-harmony-link-tls-'));
    const certPath = join(directory, 'cert.pem');
    const keyPath = join(directory, 'key.pem');
    let clientLink;
    let hostLink;
    try {
      execFileSync('openssl', ['req', '-new', '-x509', '-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:P-256',
        '-nodes', '-days', '1', '-subj', '/CN=Memolight link', '-keyout', keyPath, '-out', certPath], { stdio: 'ignore' });
      const cert = await readFile(certPath, 'utf8');
      const key = await readFile(keyPath, 'utf8');
      const expected = createHash('sha256').update(new X509Certificate(cert).raw).digest('base64');
      const failed = duplex();
      clientLink = new LinkTlsChannel(failed[0], addon.createPinnedClient(invitation.token));
      hostLink = new LinkTlsChannel(failed[1], addon.createServer(cert, key));
      const [wrongPin, peer] = await Promise.allSettled([clientLink.handshake(4_000), hostLink.handshake(4_000)]);
      assert.equal(wrongPin.status, 'rejected');
      assert.equal(peer.status, 'rejected');

      const [clientIO, hostIO] = duplex();
      clientLink = new LinkTlsChannel(clientIO, addon.createPinnedClient(expected));
      hostLink = new LinkTlsChannel(hostIO, addon.createServer(cert, key));
      await Promise.all([clientLink.handshake(4_000), hostLink.handshake(4_000)]);
      const code = Invitation.local(invitation.id, invitation.token, expected, Math.floor(Date.now() / 1000) + 120);
      const [client, host] = route === 'code'
        ? await pair([clientLink, hostLink], code, expected)
        : await pairNearbyWithSkew(t, code, clientLink, hostLink);
      const local = library();
      const remote = library();
      const clientSession = client.start(local, async () => true);
      const hostSession = host.start(remote, async () => true);
      assert.equal((await clientSession.send(1, prepare())).progress.stored, 1);
      assert.equal((await hostSession.send(1, prepare())).progress.stored, 1);
      assert.equal((await clientSession.send(1, prepare(PHOTO, '重命名.jpg'))).progress.skipped, 1);
      assert.deepEqual(local.originals.get(DIGEST), Buffer.from(PHOTO));
      assert.deepEqual(remote.originals.get(DIGEST), Buffer.from(PHOTO));
      await Promise.all([clientSession.closeAndWait(), hostSession.closeAndWait()]);
    } finally {
      clientLink?.close();
      hostLink?.close();
      await rm(directory, { force: true, recursive: true });
    }
  });
}

async function pairNearbyWithSkew(t, code, clientLink, hostLink) {
  const onClock = independentClocks(t);
  const gate = new HostInvitation(code);
  const advertised = NearbyOffer.create(code.id, code.fingerprint, code.expiresAt, 129);
  gate.allowNearby(advertised, hashNonce, true);
  const [client, host] = await Promise.all([
    onClock(3600, () => joinNearby(NearbyOffer.forJoin(advertised.encoded()),
      { channel: clientLink, fingerprint: code.fingerprint }, nearbyFixture.nonce, hashNonce)),
    gate.accept(hostLink),
  ]);
  assert.equal(client.verificationCode, host.verificationCode);
  await Promise.all([client.approve(), host.approve()]);
  return [client, host];
}

const interopHost = process.env.MEMOLIGHT_HARMONY_INTEROP_HOST ?? 'swift';
test(interopHost + ' host exchanges, refuses, and deduplicates Harmony protocol batches', {
  skip: !process.env.MEMOLIGHT_ANDROID_INTEROP_DIR, timeout: 45_000,
}, async t => {
  const stress = process.env.MEMOLIGHT_HARMONY_STRESS === '1';
  const root = process.env.MEMOLIGHT_ANDROID_INTEROP_DIR;
  const sample = await readFile(process.env.MEMOLIGHT_ANDROID_INTEROP_PHOTO);
  const sampleDigest = createHash('sha256').update(sample).digest('hex');
  const deadline = Date.now() + 20_000;
  let publication;
  while (!publication && Date.now() < deadline) {
    try { publication = await readFile(join(root, 'invitation'), 'utf8'); }
    catch (error) {
      if (error.code !== 'ENOENT') throw error;
      await delay(50);
    }
  }
  assert.ok(publication, 'Host offer did not become available');
  const [encoded, port] = publication.trim().split('\n');
  const onClock = independentClocks(t);
  const skew = stress ? 300 : 0;
  const code = onClock(skew, () => Invitation.forJoin(encoded));
  const extension = sample[0] === 0x89 ? 'png' : 'jpg';
  if (stress) assert.ok(sample.length > 256 * 1024, 'Stress test needs a photo larger than the receive queue');
  assert.equal(code.channel, 'lan');
  const socket = connect({ host: '127.0.0.1', port: Number(port), minVersion: 'TLSv1.3', maxVersion: 'TLSv1.3', rejectUnauthorized: false });
  try {
    await once(socket, 'secureConnect');
    const fingerprint = createHash('sha256').update(socket.getPeerCertificate().raw).digest('base64');
    const channel = stress ? pushChannel(socket) : socketChannel(socket);
    const pairing = await onClock(skew, () => joinInvitation(code, { channel, fingerprint }));
    await pairing.approve();
    if (stress) assert.equal(pairing.bodyReceipts, true);
    let markReceived;
    let markReplay;
    let markDisconnected;
    const received = new Promise(resolve => { markReceived = resolve; });
    const replay = new Promise(resolve => { markReplay = resolve; });
    const disconnected = new Promise(resolve => { markDisconnected = resolve; });
    const completions = [markReceived, markReplay];
    const repository = library(stress ? 50 : 0);
    const session = pairing.start(repository, async (count) => count === 1, (progress, done) => {
      if (done) completions.shift()?.(progress);
    }, markDisconnected);
    try {
      assert.equal((await session.send(2, prepare(sample, 'photo.' + extension))).kind, 'declined');
      assert.equal((await session.send(1, prepare(sample, 'photo.' + extension))).progress.stored, 1);
      const incoming = await Promise.race([received, disconnected]);
      assert.equal(incoming?.stored, 1);
      assert.deepEqual(repository.originals.get(sampleDigest), sample);
      assert.equal((await session.send(1, prepare(sample, 'renamed.' + extension))).progress.skipped, 1);
      if (interopHost === 'android') {
        const remoteReplay = await Promise.race([replay, disconnected]);
        assert.equal(remoteReplay?.skipped, 1);
        assert.equal(repository.originals.size, 1);
      }
    } finally {
      await session.closeAndWait();
    }
  } finally {
    socket.destroy();
  }
});

test('same connection alternates roles, isolates refusal and simultaneous offers, and deduplicates', async () => {
  const [client, host] = await pair();
  const clientLibrary = library();
  const hostLibrary = library();
  let hostDecision = 'decline';
  const completed = [];
  const send = client.start(clientLibrary, async () => 'accept', (progress, done) => { if (done) completed.push(progress); });
  const receive = host.start(hostLibrary, async () => hostDecision);
  try {
    let opened = 0;
    assert.equal((await send.send(1, async () => { opened++; return await prepare()(); })).kind, 'declined');
    assert.equal(opened, 0);
    hostDecision = 'accept';
    const collision = await Promise.all([send.send(1, prepare()), receive.send(1, prepare())]);
    assert.deepEqual(collision.map(result => result.kind), ['busy', 'busy']);
    assert.equal((await send.send(1, prepare())).progress.stored, 1);
    assert.deepEqual(hostLibrary.originals.get(DIGEST), Buffer.from(PHOTO));
    assert.equal((await receive.send(1, prepare())).progress.stored, 1);
    assert.deepEqual(clientLibrary.originals.get(DIGEST), Buffer.from(PHOTO));
    assert.equal((await send.send(1, prepare(PHOTO, 'renamed.jpg'))).progress.skipped, 1);
    assert.equal(hostLibrary.originals.size, 1);
    assert.equal(completed[0].stored, 1);
  } finally {
    send.close();
    receive.close();
  }
});

test('source abort and receiver write failure leave the framed connection aligned and retain no partial photo', async () => {
  const [client, host] = await pair();
  const repository = library();
  const send = client.start(library(), async () => 'accept');
  const receive = host.start(repository, async () => 'accept');
  try {
    assert.equal((await send.send(1, prepare(PHOTO, '照片.jpg', true))).progress.failed, 1);
    assert.equal(repository.originals.size, 0);
    assert.equal(repository.aborted, 1);
    repository.failNextWrite();
    assert.equal((await send.send(1, prepare())).progress.failed, 1);
    assert.equal(repository.originals.size, 0);
    assert.equal(repository.aborted, 2);
    assert.equal((await send.send(1, prepare())).progress.stored, 1);
    assert.equal(repository.originals.size, 1);
  } finally {
    send.close();
    receive.close();
  }
});

test('v3 sends four probes before the first reply and prepares one more group during upload', { timeout: 4_000 }, async () => {
  const [local, remote] = duplex();
  const send = new BackupSession(new Wire(local), library(), async () => false, () => {}, () => {});
  const peer = new Wire(remote);
  const prepared = [];
  const disposed = [];
  const progress = [];
  const upcoming = Promise.withResolvers();
  const opened = Promise.withResolvers();
  const allowBody = Promise.withResolvers();
  const outgoing = send.send(9, async index => {
    prepared.push(index);
    if (index === 7) upcoming.resolve();
    const photo = await prepare(Uint8Array.of(index), `${index}.jpg`)();
    return { ...photo, dispose: async () => { disposed.push(index); }, open: async () => {
      opened.resolve();
      await allowBody.promise;
      return photo.open();
    } };
  }, update => progress.push(update));
  outgoing.catch(() => {});
  try {
    const offer = await peer.control(500);
    assert.equal(offer.name, 'offerBatch');
    await peer.send(new Control('batchDecision', { id: offer.id(), accepted: true }));
    const probes = [];
    for (let index = 0; index < 4; index++) {
      const probe = await peer.control(500);
      assert.equal(probe.name, 'probe');
      assert.equal(probe.object('photo').displayName, `${index}.jpg`);
      probes.push(probe);
    }
    for (const [index, probe] of probes.entries()) {
      await peer.send(new Control('presence', { id: probe.id(), result: index === 0 ? 'missing' : 'alreadyPresent' }));
    }
    const commit = await peer.control(500);
    assert.equal(commit.name, 'commit');
    await Promise.all([upcoming.promise, opened.promise]);
    assert.deepEqual(prepared, [0, 1, 2, 3, 4, 5, 6, 7]);
    assert.equal(progress.at(-1).skipped, 3);
    assert.ok(!progress.some(update => update.stage === 'transferring'));
    allowBody.resolve();
    assert.deepEqual((await peer.read(500)).bytes, Uint8Array.of(0));
    assert.equal((await peer.control(500)).id(), commit.id());
    await peer.send(new Control('committed', { id: commit.id(), result: 'stored' }));
    for (let index = 4; index < 9; index++) {
      const probe = await peer.control(500);
      assert.equal(probe.name, 'probe');
      assert.equal(probe.object('photo').displayName, `${index}.jpg`);
      await peer.send(new Control('presence', { id: probe.id(), result: 'alreadyPresent' }));
    }
    const finish = await peer.control(500);
    assert.equal(finish.name, 'finishBatch');
    await peer.send(new Control('batchFinished', { id: finish.id() }));
    const result = (await outgoing).progress;
    assert.deepEqual([result.stored, result.skipped, result.failed], [1, 8, 0]);
    assert.deepEqual(disposed.sort((a, b) => a - b), prepared);
  } finally {
    allowBody.resolve();
    await send.closeAndWait();
    await outgoing.catch(() => {});
  }
});

test('a wrong probe ID stops the batch and releases the current and late snapshots', { timeout: 4_000 }, async () => {
  const [local, remote] = duplex();
  const send = new BackupSession(new Wire(local), library(), async () => false, () => {}, () => {});
  const peer = new Wire(remote);
  const disposed = [];
  const progress = [];
  const upcoming = Promise.withResolvers();
  const continuePreparing = Promise.withResolvers();
  const outgoing = send.send(6, async (index, cancelled) => {
    if (index === 4) {
      upcoming.resolve(cancelled);
      await continuePreparing.promise;
    }
    const photo = await prepare(Uint8Array.of(index), `${index}.jpg`)();
    return { ...photo, dispose: async () => { disposed.push(index); } };
  }, update => progress.push(update));
  outgoing.catch(() => {});
  try {
    const offer = await peer.control(500);
    await peer.send(new Control('batchDecision', { id: offer.id(), accepted: true }));
    const first = await peer.control(500);
    const second = await peer.control(500);
    const third = await peer.control(500);
    await peer.control(500);
    assert.notEqual(second.id(), third.id());
    const cancelled = await upcoming.promise;
    await peer.send(new Control('presence', { id: first.id(), result: 'alreadyPresent' }));
    await peer.send(new Control('presence', { id: third.id(), result: 'alreadyPresent' }));
    await assert.rejects(peer.control(500), { code: 'closed' });
    assert.equal(cancelled(), true);
    continuePreparing.resolve();
    await assert.rejects(outgoing, { code: 'closed' });
    assert.deepEqual(disposed.sort((a, b) => a - b), [0, 1, 2, 3, 4]);
    assert.equal(progress.at(-1).skipped, 1);
  } finally {
    continuePreparing.resolve();
    await send.closeAndWait();
    await outgoing.catch(() => {});
  }
});

test('probe receipts reach progress before disconnect even while an earlier snapshot disposal waits', { timeout: 4_000 }, async () => {
  const [local, remote] = duplex();
  const closed = Promise.withResolvers();
  const send = new BackupSession(new Wire(local), library(), async () => false, () => {}, closed.resolve);
  const peer = new Wire(remote);
  const disposal = Promise.withResolvers();
  const progress = [];
  const outgoing = send.send(4, async index => {
    const photo = await prepare(Uint8Array.of(index), `${index}.jpg`)();
    return { ...photo, dispose: async () => { if (index === 0) await disposal.promise; } };
  }, update => progress.push(update));
  outgoing.catch(() => {});
  try {
    const offer = await peer.control(500);
    await peer.send(new Control('batchDecision', { id: offer.id(), accepted: true }));
    const first = await peer.control(500);
    const second = await peer.control(500);
    const third = await peer.control(500);
    await peer.control(500);
    await peer.send(new Control('presence', { id: first.id(), result: 'alreadyPresent' }));
    await peer.send(new Control('itemError', { id: second.id(), failure: { code: 'storage' } }));
    await peer.send(new Control('presence', { id: third.id(), result: 'alreadyPresent' }));
    peer.close();
    await closed.promise;
    const last = progress.at(-1);
    assert.deepEqual([last.stored, last.skipped, last.failed], [0, 2, 1]);
    assert.deepEqual(last.failures, ['storage']);
    assert.deepEqual(last.failedIndices, [1]);
  } finally {
    disposal.resolve();
    await send.closeAndWait();
    await assert.rejects(outgoing, { code: 'closed' });
  }
});

test('the byte target ends a group even when the next photo is still preparing', { timeout: 4_000 }, async () => {
  const [local, remote] = duplex();
  const send = new BackupSession(new Wire(local), library(), async () => false, () => {}, () => {});
  const peer = new Wire(remote);
  const releasePreparation = Promise.withResolvers();
  const outgoing = send.send(2, async index => {
    if (index === 1) await releasePreparation.promise;
    const photo = await prepare(Uint8Array.of(index), `${index}.jpg`)();
    if (index === 0) photo.descriptor.byteCount = 9 * 1024 * 1024;
    return photo;
  });
  outgoing.catch(() => {});
  try {
    const offer = await peer.control(500);
    await peer.send(new Control('batchDecision', { id: offer.id(), accepted: true }));
    for (let index = 0; index < 2; index++) {
      const probe = await peer.control(500);
      assert.equal(probe.name, 'probe');
      assert.equal(probe.object('photo').displayName, `${index}.jpg`);
      await peer.send(new Control('presence', { id: probe.id(), result: 'alreadyPresent' }));
      releasePreparation.resolve();
    }
    const finish = await peer.control(500);
    await peer.send(new Control('batchFinished', { id: finish.id() }));
    assert.equal((await outgoing).progress.skipped, 2);
  } finally {
    releasePreparation.resolve();
    await send.closeAndWait();
    await outgoing.catch(() => {});
  }
});

test('a repeated digest uses a fresh probe after the earlier upload and per-photo failures preserve the batch', async () => {
  const [client, host] = await pair();
  const repository = library();
  const open = repository.begin;
  let uploads = 0;
  repository.begin = async photo => { uploads++; return open(photo); };
  repository.contains = async photo => {
    if (photo.displayName === 'unreadable.jpg') throw new PhotoError('corruptBackup');
    return repository.originals.has(photo.digest);
  };
  const completed = [];
  const send = client.start(library(), async () => 'accept');
  const receive = host.start(repository, async () => 'accept', (progress, done) => { if (done) completed.push(progress); });
  try {
    const result = await send.send(4, index => {
      if (index === 0) return prepare(PHOTO, 'original.jpg')();
      if (index === 1) return prepare(PHOTO, 'renamed.jpg')();
      if (index === 2) return prepare(PHOTO.subarray(1), 'unreadable.jpg')();
      return Promise.reject(new PhotoError('sourceUnavailable'));
    });
    assert.deepEqual(result.progress.failedIndices.slice().sort(), [2, 3]);
    for (const progress of [result.progress, completed[0]]) {
      assert.deepEqual([progress.stored, progress.skipped, progress.failed, progress.pending], [1, 1, 2, 0]);
      assert.deepEqual(progress.failures.slice().sort(), ['corruptBackup', 'sourceUnavailable']);
    }
    assert.equal(uploads, 1);
    assert.deepEqual(repository.originals.get(DIGEST), Buffer.from(PHOTO));
    const recovered = await send.send(2, index => prepare(PHOTO.subarray(2), `retry-${index}.jpg`, index === 0)());
    assert.deepEqual([recovered.progress.stored, recovered.progress.skipped, recovered.progress.failed], [1, 0, 1]);
    assert.equal(uploads, 3);
    assert.equal((await receive.send(1, prepare())).progress.stored, 1);
  } finally {
    await Promise.all([send.closeAndWait(), receive.closeAndWait()]);
  }
});

test('only the receiver identifies the local review deadline and no originals open before approval', async context => {
  const [client, host] = await pair();
  const pending = Promise.withResolvers();
  const offered = Promise.withResolvers();
  const send = client.start(library(), async () => 'accept');
  const receive = host.start(library(), async () => {
    offered.resolve();
    return pending.promise;
  });
  context.mock.timers.enable({ apis: ['setTimeout'] });
  try {
    let reads = 0;
    const ended = assert.rejects(send.send(1, async () => { reads++; return await prepare()(); }));
    await offered.promise;
    assert.equal(OFFER_DECISION_MS, 90000);
    context.mock.timers.tick(OFFER_DECISION_MS - 1);
    assert.equal(receive.reviewExpired, false);
    context.mock.timers.tick(1);
    await ended;
    pending.resolve('accept');
    assert.equal(receive.reviewExpired, true);
    assert.equal(send.reviewExpired, false);
    assert.equal(reads, 0);
  } finally {
    context.mock.timers.reset();
    await Promise.all([send.closeAndWait(), receive.closeAndWait()]);
  }
});

test('source changes and staging failures stay local, skip the probe and leave other photos transferable over v3', async () => {
  const [first, second] = await pair();
  const storage = library();
  const probes = [];
  storage.contains = async photo => { probes.push(photo.digest); return false; };
  const sender = first.start(library(), async () => true);
  let received;
  const receiver = second.start(storage, async () => true, (progress, done) => {
    if (done) received = progress;
  });
  try {
    const result = await sender.send(3, async index => {
      if (index === 0) throw new PhotoError('sourceChanged');
      if (index === 1) throw new PhotoError('sourceStorage');
      return prepare()();
    });
    assert.deepEqual(probes, [DIGEST]);
    assert.deepEqual(result.progress.failedIndices, [0, 1]);
    assert.deepEqual(result.progress.failures, ['sourceChanged', 'sourceStorage']);
    assert.deepEqual(received.failures, ['sourceUnavailable']);
    assert.deepEqual([received.stored, received.failed], [1, 2]);
    assert.deepEqual(storage.originals.get(DIGEST), Buffer.from(PHOTO));
  } finally {
    await sender.closeAndWait();
    await receiver.closeAndWait();
  }
});

const SMALL = 56 * 1024;

test('four small bodies fit the production queue while the receiver is still saving the first', { timeout: 4000 }, async () => {
  const left = new BufferedByteChannel(async bytes => right.push(bytes), () => right.end());
  const right = new BufferedByteChannel(async bytes => left.push(bytes), () => left.end());
  const [client, host] = await pair([left, right]);
  const repository = library();
  const blocked = Promise.withResolvers();
  const transmitted = Promise.withResolvers();
  const begin = repository.begin;
  let attempted = 0;
  repository.begin = async photo => {
    attempted++;
    await blocked.promise;
    return await begin(photo);
  };
  const send = client.start(library(), async () => true);
  const receive = host.start(repository, async () => true);
  let finished = 0;
  const outgoing = send.send(4, index => prepare(Buffer.alloc(SMALL, index), '\u0001'.repeat(1024))(), progress => {
    if (progress.stage === 'finalizing' && ++finished === 4) transmitted.resolve();
  });
  outgoing.catch(() => {});
  try {
    const receivedAll = await Promise.race([transmitted.promise.then(() => true), delay(500, false)]);
    assert.ok(receivedAll, 'the sender must not wait for receipt #1 before writing #4');
    assert.equal(attempted, 1);
    assert.ok(right.isOpen);
    assert.equal(repository.originals.size, 0);
    blocked.resolve();
    assert.equal((await outgoing).progress.stored, 4);
    assert.equal(repository.originals.size, 4);
    assert.equal((await receive.send(1, prepare())).progress.stored, 1);
  } finally {
    blocked.resolve();
    await send.closeAndWait();
    await receive.closeAndWait();
  }
});

async function commitPeer(commitWindow, sizes, bodyWindow) {
  const [local, remote] = duplex();
  const pairing = new PairingConnection(new Wire(local), invitation.id);
  const peer = new Wire(remote);
  const approval = pairing.approve();
  const ready = await peer.control(500);
  await peer.send(new Control('ready', { requiresBatch: true, commitWindow, bodyWindow }));
  await approval;
  const opened = [];
  const disposed = [];
  const progress = [];
  const sender = pairing.start(library(), async () => false);
  const outgoing = sender.send(sizes.length, async index => {
    const photo = await prepare(Buffer.alloc(sizes[index], index))();
    return { ...photo, open: async () => {
      opened.push(index);
      return photo.open();
    }, dispose: async () => { disposed.push(index); } };
  }, update => progress.push(update));
  outgoing.catch(() => {});
  const offer = await peer.control(500);
  await peer.send(new Control('batchDecision', { id: offer.id(), accepted: true }));
  for (let i = 0; i < sizes.length; i++) {
    const probe = await peer.control(500);
    assert.equal(probe.name, 'probe');
    await peer.send(new Control('presence', { id: probe.id(), result: 'missing' }));
  }
  const read = async index => {
    const request = await peer.control(500);
    assert.equal(request.name, 'commit');
    const frame = await peer.read(500);
    assert.equal(frame.bytes.length, sizes[index]);
    assert.equal(frame.bytes[0], index);
    const tail = await peer.control(500);
    assert.equal(tail.name, 'endBody');
    assert.equal(tail.id(), request.id());
    return request.id();
  };
  const finish = async expected => {
    const end = await peer.control(500);
    assert.equal(end.name, 'finishBatch');
    assert.equal(end.integer('failed'), expected);
    await peer.send(new Control('batchFinished', { id: end.id() }));
    return (await outgoing).progress;
  };
  return {
    peer, ready, read, finish, progress, outgoing, opened, disposed,
    commit: (id, result = 'stored') => peer.send(new Control('committed', { id, result })),
    fail: id => peer.send(new Control('itemError', { id, failure: { code: 'storage' } })),
    close: async () => { peer.close(); await sender.closeAndWait(); },
  };
}

test('v3 negotiates four ordered commits and accounts for each synchronous receipt exactly once', { timeout: 4000 }, async () => {
  const session = await commitPeer(4, [1, SMALL, 1, 2]);
  try {
    assert.equal(session.ready.integer('commitWindow'), 4);
    const ids = [];
    for (let i = 0; i < 4; i++) ids.push(await session.read(i));
    assert.equal(session.progress.at(-1).stored, 0);
    await session.commit(ids[0]);
    await session.fail(ids[1]);
    await session.commit(ids[2], 'alreadyPresent');
    await session.commit(ids[3]);
    const result = await session.finish(1);
    assert.deepEqual([result.stored, result.skipped, result.failed, result.pending], [2, 1, 1, 0]);
    assert.deepEqual(result.failedIndices, [1]);
    assert.deepEqual(session.disposed, [0, 1, 2, 3]);
  } finally { await session.close(); }
});

test('unadvertised, malformed and unknown windows and larger photos each preserve strict serial commits', { timeout: 4000 }, async () => {
  for (const window of [undefined, '4', 3, 8, 4]) {
    const session = await commitPeer(window, [1, window === 4 ? SMALL + 1 : 1, 2]);
    try {
      for (let i = 0; i < 3; i++) {
        const id = await session.read(i);
        await delay(0);
        assert.equal(session.opened.length, i + 1);
        await session.commit(id);
      }
      assert.equal((await session.finish(0)).stored, 3);
    } finally { await session.close(); }
  }
});

test('a mismatched pipelined receipt stops the session while the confirmed prefix is preserved', { timeout: 4000 }, async () => {
  const session = await commitPeer(4, [1, 1, 1, 1]);
  try {
    const ids = [];
    for (let i = 0; i < 4; i++) ids.push(await session.read(i));
    await session.commit(ids[0]);
    await session.commit(ids[2]);
    await assert.rejects(session.outgoing, { code: 'closed' });
    const last = session.progress.at(-1);
    assert.deepEqual([last.stored, last.pending], [1, 3]);
    assert.deepEqual(session.disposed, [0, 1, 2, 3]);
  } finally { await session.close(); }
});

const hashNonce = async bytes => new Uint8Array(createHash('sha256').update(bytes).digest());

function independentClocks(t) {
  const offset = new AsyncLocalStorage();
  const readTime = Date.now;
  t.mock.method(Date, 'now', () => readTime() + (offset.getStore() ?? 0));
  return (seconds, operation) => offset.run(seconds * 1000, operation);
}

for (const source of ['paste', 'scan', 'nearby LAN', 'Bluetooth']) {
  test(`two devices: ${source} with a fast joining clock requires live host confirmation`, async t => {
    const onClock = independentClocks(t);
    const host = Invitation.local(invitation.id, invitation.token, invitation.fingerprint, Math.floor(Date.now() / 1000) + 120);
    const gate = new HostInvitation(host);
    const [client, server] = duplex();
    const peer = { channel: client, fingerprint: host.fingerprint };
    const publicOffer = NearbyOffer.create(host.id, host.fingerprint, host.expiresAt, source === 'Bluetooth' ? 129 : 0);
    if (source === 'Bluetooth' || source === 'nearby LAN') gate.allowNearby(publicOffer, hashNonce, true);
    const connecting = onClock(300, async () => {
      if (source === 'paste' || source === 'scan') {
        const scanned = source === 'scan' ? host.encoded() : '  ' + host.encoded() + '\n';
        const parsed = Invitation.forJoin(scanned);
        assert.equal(parsed.expiresAt, host.expiresAt);
        assert.ok(localJoinDeadline(parsed.expiresAt) > Date.now() / 1000);
        return joinInvitation(parsed, peer);
      }
      const parsed = NearbyOffer.forJoin(publicOffer.encoded());
      assert.ok(localJoinDeadline(parsed.expiresAt) > Date.now() / 1000);
      return joinNearby(parsed, peer, nearbyFixture.nonce, hashNonce);
    });
    try {
      const [joined, accepted] = await Promise.all([connecting, gate.accept(server)]);
      assert.equal(joined.displayId, accepted.displayId);
      assert.equal(joined.verificationCode, accepted.verificationCode);
      await Promise.all([joined.approve(), accepted.approve()]);
      await assert.rejects(gate.accept(duplex()[0]), { code: 'closed' });
      joined.close();
      accepted.close();
    } finally {
      gate.cancel();
      client.close();
    }
  });
}

test('an old code, a renewed invitation on the same device and a nonlocal route never receive a stale token', async t => {
  const onClock = independentClocks(t);
  const until = Math.floor(Date.now() / 1000) + 120;
  const old = Invitation.local(invitation.id, invitation.token, invitation.fingerprint, until);
  const current = Invitation.local('00aaaa00-1234-4234-8234-0123456789ab', invitation.token, invitation.fingerprint, until);
  const gate = new HostInvitation(current);
  const [client, server] = duplex();
  const sent = [];
  const write = client.write;
  client.write = async data => { sent.push(Buffer.from(data)); await write(data); };
  const routed = Invitation.routed(old.id, old.token, old.fingerprint, until, 'tailscale', '100.64.1.1', 9443);
  onClock(500, () => assert.throws(() => Invitation.forJoin(routed.encoded()), { code: 'expiredInvitation' }));
  assert.throws(() => Invitation.forJoin(old.encoded(), until + 86400), { code: 'expiredInvitation' });
  const stale = onClock(500, () => joinInvitation(Invitation.forJoin(old.encoded()),
    { channel: client, fingerprint: old.fingerprint }));
  await Promise.all([
    assert.rejects(stale, { code: 'expiredInvitation' }),
    assert.rejects(gate.accept(server), { code: 'expiredInvitation' }),
  ]);
  assert.ok(!Buffer.concat(sent).includes(old.token));
  const [a, b] = duplex();
  const [joined, accepted] = await Promise.all([
    joinInvitation(current, { channel: a, fingerprint: current.fingerprint }), gate.accept(b),
  ]);
  joined.close();
  accepted.close();
});

test('the host still rejects a truly expired code even if the joining device runs slow', async t => {
  const onClock = independentClocks(t);
  const host = Invitation.local(invitation.id, invitation.token, invitation.fingerprint, Math.floor(Date.now() / 1000) + 120);
  const gate = new HostInvitation(host);
  const [a, b] = duplex();
  await Promise.all([
    assert.rejects(onClock(121, () => gate.accept(b)), { code: 'expiredInvitation' }),
    assert.rejects(joinInvitation(host, { channel: a, fingerprint: host.fingerprint })),
  ]);
});

test('a clock probe requires the pin, an exact expiry and a positive answer before sending a credential', async t => {
  const onClock = independentClocks(t);
  const expiry = Math.floor(Date.now() / 1000) + 120;
  const code = Invitation.local(invitation.id, invitation.token, invitation.fingerprint, expiry);
  const start = (channel, fingerprint) => onClock(600, () => joinInvitation(Invitation.forJoin(code.encoded()),
    { channel, fingerprint }));
  const [a, b] = duplex();
  await assert.rejects(start(a, invitation.token), { code: 'identity' });
  assert.equal(await b.read(), null);
  for (const reply of [new Control('rejectedInvitation'), new Control('accepted', { version: 3 }),
    new Control('invitationCurrent', { id: code.id, expiresAt: expiry + 1 })]) {
    const [client, server] = duplex();
    const wire = new Wire(server);
    const result = assert.rejects(start(client, code.fingerprint), { code: 'clockMismatch' });
    const probe = await wire.control();
    assert.deepEqual(probe.fields, { id: code.id, expiresAt: expiry, version: 3 });
    await wire.send(reply);
    await result;
    assert.equal(await server.read(), null);
  }
});

const WINDOW_BYTES = 192 * 1024;

test('a blocked writer cannot overflow the socket during a large transfer in either direction', { timeout: 5000 }, async () => {
  const left = new BufferedByteChannel(async bytes => right.push(bytes), () => right.end());
  const right = new BufferedByteChannel(async bytes => left.push(bytes), () => left.end());
  const [client, host] = await pair([left, right]);
  const storage = library();
  const started = Promise.withResolvers();
  const blocked = Promise.withResolvers();
  const begin = storage.begin;
  storage.begin = async photo => {
    started.resolve();
    await blocked.promise;
    return begin(photo);
  };
  const send = client.start(library(), async () => true);
  const receive = host.start(storage, async () => true);
  const photo = Buffer.alloc(WINDOW_BYTES * 5 + 17, 85);
  const outgoing = send.send(1, prepare(photo));
  outgoing.catch(() => {});
  try {
    await started.promise;
    await new Promise(resolve => setImmediate(resolve));
    assert.ok(right.isOpen, 'the sender must stop below the 256 KiB limit');
    assert.equal(storage.originals.size, 0);
    blocked.resolve();
    assert.equal((await outgoing).progress.stored, 1);
    assert.deepEqual([...storage.originals.values()][0], photo);
    assert.equal((await receive.send(1, prepare(photo))).progress.stored, 1);
    assert.equal((await send.send(1, prepare(photo))).progress.skipped, 1);
  } finally {
    blocked.resolve();
    await send.closeAndWait();
    await receive.closeAndWait();
  }
});

test('body receipts require exact negotiation and never substitute for final commit', { timeout: 4500 }, async () => {
  for (const window of [undefined, String(WINDOW_BYTES), WINDOW_BYTES + 1, WINDOW_BYTES]) {
    const s = await commitPeer(4, [WINDOW_BYTES + 1], window);
    try {
      assert.equal(s.ready.integer('bodyWindow'), WINDOW_BYTES);
      const commit = await s.peer.control(500);
      for (let i = 0; i < 3; i++) assert.equal((await s.peer.read(500)).bytes.length, BYTE_LIMIT);
      if (window === WINDOW_BYTES) {
        await s.peer.send(new Control('bodyReceived', { id: commit.id(), offset: WINDOW_BYTES - 1 }));
        await assert.rejects(s.outgoing, { code: 'closed' });
        assert.equal(s.progress.at(-1).stored, 0);
      } else {
        assert.equal((await s.peer.read(500)).bytes.length, 1);
        assert.equal((await s.peer.control(500)).name, 'endBody');
        await s.commit(commit.id());
        assert.equal((await s.finish(0)).stored, 1);
      }
    } finally { await s.close(); }
  }
});

test('short reads respect body windows and a failed write still permits a same-session retry', { timeout: 4000 }, async () => {
  const [client, host] = await pair();
  const repository = library();
  const send = client.start(library(), async () => true);
  const receive = host.start(repository, async () => true);
  const photo = Buffer.alloc(WINDOW_BYTES * 2, 42);
  const source = async () => {
    const prepared = await prepare(photo)();
    const reader = await prepared.open();
    return { ...prepared, open: async () => ({
      read: limit => reader.read(Math.min(limit, 32_003)),
      close: () => reader.close(),
    }) };
  };
  try {
    repository.failNextWrite();
    const failed = await send.send(1, source);
    assert.deepEqual(failed.progress.failures, ['storage']);
    assert.equal(failed.progress.stored, 0);
    assert.equal(repository.aborted, 1);
    assert.equal(repository.originals.size, 0);
    assert.equal((await send.send(1, source)).progress.stored, 1);
    assert.deepEqual([...repository.originals.values()][0], photo);
  } finally {
    await Promise.all([send.closeAndWait(), receive.closeAndWait()]);
  }
});
