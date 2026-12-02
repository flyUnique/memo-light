import assert from 'node:assert/strict';
import test from 'node:test';
import { BatchSnapshots } from '../entry/src/main/ets/backup/BatchSnapshots.ts';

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

test('shared preparation follows connected recipients still interested in the batch', async () => {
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
    assert.equal(cancelled(), false);
    await snapshots.withdraw(2);
    assert.equal(cancelled(), true);
  } finally {
    resume.resolve();
    await (await pending).dispose();
    await snapshots.withdraw(1);
    await snapshots.withdraw(2);
  }
  assert.equal(disposed, 1);
});
