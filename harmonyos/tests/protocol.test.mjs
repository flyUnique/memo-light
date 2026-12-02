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

const { Invitation } = await import('../entry/src/main/ets/protocol/Invitation.ts');
const { BYTE_LIMIT, Control, ProtocolError, Wire } = await import('../entry/src/main/ets/protocol/Wire.ts');
const { HostInvitation, joinInvitation, joinNearby } = await import('../entry/src/main/ets/protocol/Pairing.ts');
const { NearbyOffer } = await import('../entry/src/main/ets/protocol/NearbyOffer.ts');
const { BackupSession, PhotoError } = await import('../entry/src/main/ets/protocol/Session.ts');
const { LinkTlsChannel } = await import('../entry/src/main/ets/network/LinkTlsChannel.ts');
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

function library() {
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
  await Promise.all([client.approve(), host.approve()]);
  return [client, host];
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

test('real TLS 1.3 loopback pins the leaf and carries a two-way batch', { timeout: 15_000 }, async () => {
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
    const code = Invitation.local(invitation.id, invitation.token, expected, Math.floor(Date.now() / 1000) + 120);
    const [client, host] = await pair([socketChannel(localSocket), socketChannel(remoteSocket)], code, fingerprint);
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
test('native link TLS carries two photo batches over a fragmented stream and rejects the wrong pin', {
  skip: nativeAddon === undefined, timeout: 15_000
}, async () => {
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
    const [client, host] = await pair([clientLink, hostLink], code, expected);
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

const interopHost = process.env.MEMOLIGHT_HARMONY_INTEROP_HOST ?? 'swift';
test(interopHost + ' host exchanges, refuses, and deduplicates Harmony protocol batches', {
  skip: !process.env.MEMOLIGHT_ANDROID_INTEROP_DIR, timeout: 45_000,
}, async () => {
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
  const code = Invitation.parse(encoded);
  assert.equal(code.channel, 'lan');
  const socket = connect({ host: '127.0.0.1', port: Number(port), minVersion: 'TLSv1.3', maxVersion: 'TLSv1.3', rejectUnauthorized: false });
  try {
    await once(socket, 'secureConnect');
    const fingerprint = createHash('sha256').update(socket.getPeerCertificate().raw).digest('base64');
    const pairing = await joinInvitation(code, { channel: socketChannel(socket), fingerprint });
    await pairing.approve();
    let markReceived;
    let markReplay;
    let markDisconnected;
    const received = new Promise(resolve => { markReceived = resolve; });
    const replay = new Promise(resolve => { markReplay = resolve; });
    const disconnected = new Promise(resolve => { markDisconnected = resolve; });
    const completions = [markReceived, markReplay];
    const repository = library();
    const session = pairing.start(repository, async (count) => count === 1, (progress, done) => {
      if (done) completions.shift()?.(progress);
    }, markDisconnected);
    try {
      assert.equal((await session.send(2, prepare(sample))).kind, 'declined');
      assert.equal((await session.send(1, prepare(sample))).progress.stored, 1);
      const incoming = await Promise.race([received, disconnected]);
      assert.equal(incoming?.stored, 1);
      assert.deepEqual(repository.originals.get(sampleDigest), sample);
      assert.equal((await session.send(1, prepare(sample, 'renamed.jpg'))).progress.skipped, 1);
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
