import assert from 'node:assert/strict';
import { mkdtemp, readdir, rm, stat, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { registerHooks } from 'node:module';

const hooks = registerHooks({
  resolve(specifier, context, next) {
    return next(['../protocol/Session', './Wire'].includes(specifier) ? specifier + '.ts' : specifier, context);
  },
});
const { BatchSnapshots, PhotoSelection } = await import('../entry/src/main/ets/backup/BatchSnapshots.ts');
hooks.deregister();

test('a batch prepares once, opens separate readers, and releases the last retained snapshot', async () => {
  let preparations = 0;
  let readers = 0;
  let disposals = 0;
  const bytes = new Uint8Array([1, 2, 3]);
  const snapshots = new BatchSnapshots([1, 2, 3], async () => {
    preparations++;
    return {
      descriptor: { byteCount: bytes.length, digest: 'sample', displayName: 'sample.png' },
      open: async () => {
        readers++;
        let finished = false;
        return {
          read: async () => {
            if (finished) return null;
            finished = true;
            return bytes.slice();
          },
          close: async () => {}
        };
      },
      dispose: async () => { disposals++; }
    };
  }, () => true);
  const [first, second] = await Promise.all([snapshots.borrow(0, 1), snapshots.borrow(0, 2)]);
  const [firstReader, secondReader] = await Promise.all([first.open(), second.open()]);
  assert.deepEqual(await firstReader.read(4), bytes);
  assert.deepEqual(await secondReader.read(4), bytes);
  await firstReader.close();
  await first.dispose();
  await snapshots.withdraw(3);
  assert.equal(disposals, 0);
  await secondReader.close();
  await second.dispose();
  assert.equal(preparations, 1);
  assert.equal(readers, 2);
  assert.equal(disposals, 1);
});

test('shared preparation follows connected recipients borrowing the same photo', async () => {
  const connected = new Set([1, 2]);
  const preparing = Promise.withResolvers();
  const resume = Promise.withResolvers();
  let disposed = 0;
  const snapshots = new BatchSnapshots([1, 2], async (index, cancelled) => {
    preparing.resolve(cancelled);
    await resume.promise;
    return {
      descriptor: { byteCount: 1, digest: 'sample', displayName: 'sample.png' },
      open: async () => { throw new Error('unused'); },
      dispose: async () => { disposed++; },
    };
  }, recipient => connected.has(recipient));
  const pending = snapshots.borrow(0, 1);
  try {
    const cancelled = await preparing.promise;
    assert.equal(cancelled(), false);
    connected.delete(1);
    assert.equal(cancelled(), true);
    const other = snapshots.borrow(0, 2);
    assert.equal(cancelled(), false);
    resume.resolve();
    await (await other).dispose();
  } finally {
    resume.resolve();
    await (await pending).dispose();
    await snapshots.withdraw(1);
    await snapshots.withdraw(2);
  }
  assert.equal(disposed, 1);
});

test('slow and queued recipients retain only photos with a live lease', async () => {
  const directory = await mkdtemp(join(tmpdir(), 'memolight-snapshots-'));
  const bytes = Buffer.alloc(1024 * 1024, 1);
  let copies = 0;
  const prepared = [];
  const snapshots = new BatchSnapshots([1, 2, 3], async (index) => {
    prepared.push(index);
    const path = join(directory, `${index}-${++copies}`);
    await writeFile(path, bytes);
    return {
      descriptor: { byteCount: bytes.length, digest: 'sample', displayName: 'sample.png' },
      open: async () => { throw new Error('unused'); },
      dispose: async () => { await rm(path); }
    };
  }, () => true);
  const footprint = async () => {
    const files = await readdir(directory);
    return (await Promise.all(files.map(async file => (await stat(join(directory, file))).size)))
      .reduce((total, size) => total + size, 0);
  };
  try {
    const slow = await snapshots.borrow(0, 2);
    let peak = 0;
    for (let index = 0; index < 24; index++) {
      const fast = await snapshots.borrow(index, 1);
      peak = Math.max(peak, await footprint());
      await fast.dispose();
    }
    assert.equal(peak, 2 * bytes.length);
    assert.equal(await footprint(), bytes.length);
    await slow.dispose();
    assert.equal(await footprint(), 0);

    const queued = await snapshots.borrow(0, 3);
    assert.equal(prepared.filter(index => index === 0).length, 2);
    await queued.dispose();
    assert.equal(await footprint(), 0);
  } finally {
    await rm(directory, { recursive: true, force: true });
  }
});

test('disposal and withdrawal during an in-flight reader open leave bytes until that reader closes', async () => {
  const opening = Promise.withResolvers();
  let disposed = 0;
  const snapshots = new BatchSnapshots([1], async () => ({
    descriptor: { byteCount: 1, digest: 'sample', displayName: 'sample.png' },
    open: () => opening.promise,
    dispose: async () => { disposed++; }
  }), () => true);
  const photo = await snapshots.borrow(0, 1);
  const reader = photo.open();
  await snapshots.withdraw(1);
  await photo.dispose();
  assert.equal(disposed, 0);
  opening.resolve({ read: async () => new Uint8Array([1]), close: async () => {} });
  const opened = await reader;
  assert.deepEqual(await opened.read(1), new Uint8Array([1]));
  await opened.close();
  await opened.close();
  assert.equal(disposed, 1);
});

test('a queued recipient cannot send a different original after the first snapshot was released', async () => {
  let digest = 'original';
  let disposed = 0;
  const snapshots = new BatchSnapshots([1, 2], async () => ({
    descriptor: { byteCount: 1, digest, displayName: 'sample.png' },
    open: async () => { throw new Error('unused'); },
    dispose: async () => { disposed++; }
  }), () => true);
  await (await snapshots.borrow(0, 1)).dispose();
  digest = 'different';
  await assert.rejects(() => snapshots.borrow(0, 2), { code: 'sourceChanged' });
  assert.equal(disposed, 2);
});

test('concurrent preparations in separate retries bind the first completed digest and length', async () => {
  const selection = new PhotoSelection(['uri']);
  selection.submitted = true;
  const barrier = Promise.withResolvers();
  let released = 0;
  const prepare = (digest, byteCount, wait) => new BatchSnapshots([1], async () => {
    if (wait) await barrier.promise;
    return {
      descriptor: { digest, byteCount, displayName: 'sample.png' },
      dispose: async () => { released++; },
    };
  }, () => true, selection);
  const delayed = prepare('a', 1, true).borrow(0, 1);
  assert.ok(selection.needsReview);
  await (await prepare('b', 1, false).borrow(0, 1)).dispose();
  assert.equal(selection.needsReview, false);
  barrier.resolve();
  await assert.rejects(delayed, { code: 'sourceChanged' });
  await assert.rejects(prepare('b', 2, false).borrow(0, 1), { code: 'sourceChanged' });
  assert.equal(released, 3);
});
