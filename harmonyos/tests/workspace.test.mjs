import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { registerHooks, stripTypeScriptTypes } from 'node:module';
import test from 'node:test';
import { setImmediate } from 'node:timers/promises';

const stubs = new Map([
  ['@kit.AbilityKit', 'export const abilityAccessCtrl = {}, common = {}, Permissions = undefined;'],
  ['@kit.ArkTS', 'export const util = {};'],
  ['@kit.BasicServicesKit', 'export const deviceInfo = { sdkApiVersion: 20 }, systemDateTime = { getUptime: Date.now, TimeType: { STARTUP: 0 } };'],
  ['../network/HostIdentity', 'export const randomBytes = undefined;'],
  ['../network/LanTransport', 'export class JoinError extends Error {} export const LanTransport = undefined;'],
  ['../network/LinkTransport', 'export const joinLink = undefined;'],
  ['../network/RelayTransport', 'export const openRelayJoin = undefined;'],
  ['../network/TlsHost', 'export const canHostTls = () => true;'],
  ['../nearby/NearbyBluetooth', `export const bluetoothTransportAvailable = () => true, nearbyBluetoothAvailable = () => true;
    export const NearbyDiscovery = undefined, NearbyDevice = undefined, NearbyError = class extends Error {}, discover = undefined;`],
  ['../storage/PhotoStorage', `export class HarmonyPhotoLibrary { async list() { return []; } }
    export const LibraryPhoto = undefined, selectPhotos = async context => context.selection.slice();`],
  ['./ChannelSettings', 'export class SettingsStore {} export const ChannelSettings = undefined;'],
  ['./ChannelHost', `export class ChannelError extends Error {} export const ChannelHost = undefined, HostedDetails = undefined,
    HostRoute = undefined, routeName = undefined, sha256 = undefined;`],
]);
const hooks = registerHooks({
  resolve(specifier, context, next) {
    const stub = stubs.get(specifier);
    if (stub !== undefined) return { url: `data:text/javascript,${encodeURIComponent(stub)}`, shortCircuit: true };
    if (specifier.startsWith('.') && !/\.(mjs|ts|ets)$/.test(specifier)) return next(specifier + '.ts', context);
    return next(specifier, context);
  },
  load(url, context, next) {
    if (!url.endsWith('/BackupWorkspace.ets')) return next(url, context);
    const source = readFileSync(new URL(url), 'utf8').replaceAll('@Observed\n', '');
    return { source: stripTypeScriptTypes(source), format: 'module', shortCircuit: true };
  },
});
const { BackupWorkspace, RecipientView } = await import('../entry/src/main/ets/backup/BackupWorkspace.ets');
const { NearbyError } = await import('../nearby/NearbyBluetooth');
const { PhotoSelection } = await import('../entry/src/main/ets/backup/BatchSnapshots.ts');
const { BatchProgress, SendResult } = await import('../entry/src/main/ets/protocol/Session.ts');
hooks.deregister();

function fixture() {
  let state;
  const context = { filesDir: '', cacheDir: '', selection: [] };
  const workspace = new BackupWorkspace(context, value => { state = value; });
  const choose = async (...uris) => {
    context.selection = uris;
    await workspace.pick();
  };
  const add = (id, route, send = assert.fail) => {
    const connection = { close() {} };
    const disconnected = Promise.withResolvers();
    const view = new RecipientView(id, route, id);
    workspace.view.devices.push(view);
    workspace.recipients.set(id, { view, session: { send }, disconnected: disconnected.promise, release: disconnected.resolve });
    workspace.recipientConnections.set(id, connection);
    return { connection, view };
  };
  return { workspace, add, choose, state: () => state };
}

test('the workspace shows specific Bluetooth guidance and never exposes a native error as a permission problem', () => {
  const { workspace } = fixture();
  const message = '请打开蓝牙后重试。';
  assert.equal(workspace.pairingMessage(new NearbyError(message), '蓝牙'), message);
  const notice = workspace.pairingMessage(new Error('internal service exception'), '蓝牙');
  assert.match(notice, /重新查找/);
  assert.doesNotMatch(notice, /权限|internal/);
});

test('the add and reconnect controls and execution use the cross-platform action matrix', () => {
  const table = readFileSync(new URL('../../Tests/Fixtures/device-actions.csv', import.meta.url), 'utf8');
  for (const row of table.trim().split(/\r?\n/).slice(1)) {
    const [connected, pairing, review, transferring, canAdd] = row.split(',');
    for (const reconnect of [false, true]) {
      const { workspace, add, state } = fixture();
      const { view } = workspace;
      view.pairing = pairing === 'true';
      for (let id = 1; id <= Number(connected); id++) add(id, '局域网');
      if (transferring === 'true') {
        workspace.recipients.get(1).view.outgoing = true;
        workspace.outgoingActive.set(1, workspace.recipients.get(1));
      }
      if (review === 'true') view.incomingCount = 1;
      if (reconnect) {
        const offline = new RecipientView(99, '局域网', 99);
        offline.connected = false;
        view.devices.push(offline);
      }
      workspace.load();
      const permitted = canAdd === 'true';
      assert.equal(state().canAdd, permitted, row);
      workspace.beginPairing(reconnect ? 99 : undefined);
      assert.equal(state().pairing, permitted || pairing === 'true', row);
      assert.equal(state().replacing, permitted && reconnect ? 99 : undefined, row);
    }
  }
});

test('a new peer can pair while sending and receiving without joining either batch', async () => {
  const { workspace, add, choose, state } = fixture();
  workspace.view.pairing = false;
  const send = Promise.withResolvers();
  const sender = add(1, '局域网', () => send.promise);
  const receiver = add(2, '蓝牙');
  workspace.setRecipientSelected(2, false);
  await choose('original');
  workspace.sendSelected(undefined, state().submissionId);
  const offer = workspace.reviewIncoming(2, receiver.connection, 1);
  assert.equal(state().canAdd, false);
  workspace.openIncoming(state().requestId);
  workspace.decideIncoming(true, state().requestId);
  assert.equal(await offer, 'accept');
  workspace.beginPairing();
  assert.equal(state().pairing, true);
  assert.equal(state().canPair, true);
  workspace.nextDevice = 3;
  workspace.pending = { approve: async () => {}, start: () => ({ send: assert.fail }) };
  assert.equal(await workspace.approve(), true);
  assert.ok(sender.view.outgoing && receiver.view.receiving);
  assert.equal(workspace.activeBatches(), 2);
  assert.deepEqual(state().devices.map(row => row.batch.length), [1, 0, 0]);
  assert.ok(state().devices[2].selected);
  send.resolve(new SendResult('declined'));
  await setImmediate();
  assert.ok(receiver.view.receiving);
});

test('unread selections require explicit review on retry and draft reuse, bound to the displayed action', async () => {
  const { workspace, add, choose, state } = fixture();
  workspace.view.pairing = false;
  let attempts = 0;
  const target = add(1, '局域网', async () => { attempts++; return new SendResult('declined'); });
  await choose('first');
  workspace.sendSelected(undefined, state().submissionId);
  await setImmediate();
  assert.equal(attempts, 1);
  const previous = target.view.batchId;
  assert.equal(workspace.sendSelected(1, previous), 'review');
  assert.equal(workspace.sendSelected(undefined, state().submissionId), 'review');
  assert.equal(attempts, 1);
  workspace.sendSelected(1, previous, true);
  await setImmediate();
  workspace.sendSelected(1, previous, true);
  assert.equal(attempts, 2);
  const oldDraft = state().submissionId;
  await choose('first');
  workspace.sendSelected(undefined, oldDraft, true);
  assert.equal(attempts, 2);
  workspace.sendSelected(undefined, state().submissionId);
  assert.equal(attempts, 3);
});

test('same-length replacements are stopped before probe across replay, reconnect and draft reuse', async () => {
  const { workspace, add, choose, state } = fixture();
  workspace.view.pairing = false;
  const probed = [];
  let digest = 'a';
  let disposed = 0;
  workspace.library.prepare = async uri => ({
    descriptor: { digest: uri === 'stable' ? 's' : digest, byteCount: 7, displayName: uri },
    dispose: async () => { disposed++; },
  });
  const send = async (count, prepare) => {
    const result = new BatchProgress(count);
    for (let index = 0; index < count; index++) {
      try {
        const photo = await prepare(index);
        probed.push(photo.descriptor.digest);
        await photo.dispose();
        result.skipped++;
      } catch (error) {
        result.markFailure(error.code, index);
      }
    }
    return new SendResult('completed', result);
  };
  const target = add(1, '局域网', send);
  await choose('same', 'stable');
  workspace.sendSelected(undefined, state().submissionId);
  await setImmediate();
  workspace.sendSelected(1, target.view.batchId);
  await setImmediate();
  assert.deepEqual(probed, ['a', 's', 'a', 's']);
  digest = 'b';
  workspace.sendSelected(1, target.view.batchId);
  await setImmediate();
  assert.deepEqual(target.view.progress.failures, ['sourceChanged']);
  assert.deepEqual(target.view.progress.failedIndices, [0]);
  assert.equal(target.view.status, '部分照片备份失败');
  workspace.sendSelected(undefined, state().submissionId);
  await setImmediate();
  workspace.disconnect(1);
  workspace.beginPairing(1);
  workspace.pending = { approve: async () => {}, start: () => ({ send }) };
  await workspace.approve();
  await choose('same', 'stable');
  workspace.sendSelected(1, state().devices[0].batchId);
  await setImmediate();
  assert.deepEqual(probed, ['a', 's', 'a', 's', 's', 's', 's']);
  workspace.sendSelected(undefined, state().submissionId);
  await setImmediate();
  assert.deepEqual(probed.slice(-2), ['b', 's']);
  assert.equal(disposed, 12);
});

test('published failure details preserve the prefix and do not copy all earlier indices at every stage', () => {
  const progress = new BatchProgress(500);
  const snapshots = [];
  for (let i = 0; i < 500; i++) {
    progress.markFailure(i < 250 ? 'sourceUnavailable' : 'storage', i);
    snapshots.push(progress.copy('preparing'));
  }
  assert.deepEqual(snapshots[0].failedIndices, [0]);
  assert.deepEqual(snapshots[249].failures, ['sourceUnavailable']);
  assert.deepEqual(snapshots[499].failedIndices, Array.from({ length: 500 }, (_, i) => i));
  const external = snapshots[499].failedIndices;
  external.push(-1);
  assert.equal(snapshots[499].failedIndices.length, 500);
  snapshots[0].markFailure('integrity', 501);
  assert.deepEqual(snapshots[0].failedIndices, [0, 501]);
  assert.deepEqual(snapshots[1].failedIndices, [0, 1]);
});

test('one pending confirmation coexists with active transfers and completed responses stay on their device', async () => {
  const { workspace, add, state } = fixture();
  const first = add(1, '蓝牙');
  const second = add(2, '局域网');
  const third = add(3, '蓝牙');
  const fourth = add(4, 'Tailscale');
  const firstOffer = workspace.reviewIncoming(1, first.connection, 3);
  assert.equal(state().incomingDevice, 1);
  assert.equal(await workspace.reviewIncoming(2, second.connection, 1), 'busy');
  workspace.openIncoming(workspace.view.requestId);
  workspace.decideIncoming(true, workspace.view.requestId);
  assert.equal(await firstOffer, 'accept');
  assert.equal(state().incomingCount, undefined);
  assert.equal(await workspace.reviewIncoming(3, third.connection, 1), 'busy');

  const secondOffer = workspace.reviewIncoming(2, second.connection, 2);
  assert.equal(state().incomingDevice, 2);
  workspace.openIncoming(workspace.view.requestId);
  workspace.decideIncoming(true, workspace.view.requestId);
  assert.equal(await secondOffer, 'accept');
  assert.equal(workspace.activeBatches(), 2);
  assert.equal(await workspace.reviewIncoming(4, fourth.connection, 1), 'busy');

  const complete = new BatchProgress(3);
  complete.skipped = 3;
  workspace.receiveProgress(1, first.connection, complete, true);
  const laterOffer = workspace.reviewIncoming(3, third.connection, 1);
  assert.equal(state().incomingDevice, 3);
  workspace.openIncoming(workspace.view.requestId);
  workspace.decideIncoming(false, workspace.view.requestId);
  assert.equal(await laterOffer, 'decline');
  assert.equal(first.view.receiveStatus, '3 张均已备份');
  assert.equal(first.view.receiveProgress.skipped, 3);
  assert.ok(second.view.receiving);
  assert.equal(third.view.receiveStatus, '已拒绝本批');
  const partial = new BatchProgress(2);
  partial.stored = 1;
  workspace.receiveProgress(2, second.connection, partial, false);
  workspace.disconnect(2);
  assert.equal(second.view.receiveStatus, '接收已中断');
  assert.equal(second.view.receiveProgress.stored, 1);
  assert.equal(first.view.receiveProgress.skipped, 3);
  assert.equal(workspace.activeBatches(), 0);
});

test('retry uses the failed device’s own selection while another device receives', async () => {
  const { workspace, add } = fixture();
  const receiver = add(1, '局域网');
  const counts = [];
  const done = Promise.withResolvers();
  const failed = add(2, 'Tailscale', async (count) => {
    counts.push(count);
    if (counts.length === 1) return new SendResult('declined');
    return await done.promise;
  });
  receiver.view.selected = false;
  workspace.view.pairing = false;
  workspace.view.draft = new PhotoSelection(['original-1', 'original-2']);
  workspace.sendSelected(undefined, workspace.view.submissionId);
  await setImmediate();
  assert.ok(failed.view.canRetry);

  workspace.view.draft = new PhotoSelection(['new-selection']);
  const offer = workspace.reviewIncoming(1, receiver.connection, 1);
  workspace.openIncoming(workspace.view.requestId);
  workspace.decideIncoming(true, workspace.view.requestId);
  assert.equal(await offer, 'accept');
  assert.equal(workspace.sendSelected(2, failed.view.batchId), 'review');
  workspace.sendSelected(2, failed.view.batchId, true);
  assert.deepEqual(counts, [2, 2]);
  assert.equal(workspace.activeBatches(), 2);
  const result = new BatchProgress(2);
  result.skipped = 2;
  done.resolve(new SendResult('completed', result));
  await setImmediate();
  assert.equal(workspace.activeBatches(), 1);
  assert.ok(receiver.view.receiving);
  assert.equal(failed.view.progress.skipped, 2);
  assert.equal(failed.view.canRetry, false);
});

test('retry queues an idle Bluetooth device while both slots are occupied', async () => {
  const { workspace, add } = fixture();
  const bluetooth = add(1, '蓝牙');
  const lan = add(2, '局域网');
  let sends = 0;
  const retry = add(3, '蓝牙', async () => {
    sends++;
    const progress = new BatchProgress(1);
    progress.stored = 1;
    return new SendResult('completed', progress);
  });
  retry.view.canRetry = true;
  retry.view.selection = new PhotoSelection(['original']);

  for (const device of [bluetooth, lan]) {
    const offer = workspace.reviewIncoming(device.view.id, device.connection, 1);
    workspace.openIncoming(workspace.view.requestId);
    workspace.decideIncoming(true, workspace.view.requestId);
    assert.equal(await offer, 'accept');
  }
  workspace.sendSelected(3, retry.view.batchId);
  assert.equal(retry.view.status, '等待发送');
  assert.equal(sends, 0);

  workspace.receiveProgress(2, lan.connection, new BatchProgress(1), true);
  assert.equal(sends, 0);
  assert.equal(retry.view.status, '等待发送');
  workspace.receiveProgress(1, bluetooth.connection, new BatchProgress(1), true);
  await setImmediate();
  assert.equal(sends, 1);
  assert.equal(retry.view.status, '备份完成');
});

test('ordinary send keeps the full target list until the busy device is explicitly unchecked', async () => {
  const { workspace, add, state } = fixture();
  workspace.view.pairing = false;
  const receiver = add(1, '局域网');
  let sent = 0;
  const sender = add(2, '蓝牙', async () => { sent++; return new SendResult('declined'); });
  workspace.view.draft = new PhotoSelection(['lake']);
  const offer = workspace.reviewIncoming(1, receiver.connection, 1);
  assert.ok(state().incomingDeadline > Date.now() + 89000);
  workspace.sendSelected(undefined, workspace.view.submissionId);
  assert.match(state().notice, /取消勾选/);
  assert.equal(sent, 0);
  workspace.openIncoming(workspace.view.requestId);
  workspace.decideIncoming(true, workspace.view.requestId);
  assert.equal(await offer, 'accept');
  workspace.setRecipientSelected(1, false);
  workspace.sendSelected(undefined, workspace.view.submissionId);
  assert.equal(sent, 1);
  await setImmediate();
  assert.ok(sender.view.canRetry);
  assert.ok(receiver.view.receiving);
});

test('successful replay uses the previous selection and respects the device checkbox', async () => {
  const { workspace, add } = fixture();
  workspace.view.pairing = false;
  const batches = [];
  workspace.library.prepare = async uri => ({ descriptor: { digest: uri, byteCount: 1 }, dispose: async () => {} });
  const sender = add(1, '局域网', async (count, prepare) => {
    await (await prepare(0)).dispose();
    batches.push([...sender.view.batch]);
    const result = new BatchProgress(count);
    result.skipped = count;
    return new SendResult('completed', result);
  });
  workspace.view.draft = new PhotoSelection(['lake']);
  workspace.sendSelected(undefined, workspace.view.submissionId);
  await setImmediate();
  workspace.view.draft = new PhotoSelection(['coast']);
  workspace.setRecipientSelected(1, false);
  workspace.sendSelected(1, sender.view.batchId);
  assert.equal(batches.length, 1);
  workspace.setRecipientSelected(1, true);
  workspace.sendSelected(1, sender.view.batchId);
  await setImmediate();
  const oldResult = sender.view.batchId;
  workspace.sendSelected(undefined, workspace.view.submissionId);
  await setImmediate();
  // A delayed click from the lake result must never submit the coast batch.
  workspace.sendSelected(1, oldResult);
  await setImmediate();
  assert.deepEqual(batches, [['lake'], ['lake'], ['coast']]);
});

test('decline keeps the previous receipt separate and review timeout only disconnects its origin', async () => {
  const { workspace, add, state } = fixture();
  const first = add(1, '公网中继');
  const other = add(2, '局域网');
  const offer = workspace.reviewIncoming(1, first.connection, 2);
  workspace.openIncoming(workspace.view.requestId);
  workspace.decideIncoming(true, workspace.view.requestId);
  await offer;
  const result = new BatchProgress(2);
  result.failed = 2;
  workspace.receiveProgress(1, first.connection, result, true);
  assert.equal(first.view.receiveStatus, '本批照片备份失败');
  const decline = workspace.reviewIncoming(1, first.connection, 1);
  workspace.openIncoming(workspace.view.requestId);
  workspace.decideIncoming(false, workspace.view.requestId);
  assert.equal(await decline, 'decline');
  assert.equal(first.view.receiveStatus, '已拒绝本批');
  assert.ok(first.view.previousReceipt);
  assert.equal(first.view.receiveProgress.failed, 2);
  const timeout = workspace.reviewIncoming(1, first.connection, 1);
  workspace.recipients.get(1).session.reviewExpired = true;
  workspace.ended(1, first.connection);
  assert.equal(await timeout, 'decline');
  assert.match(state().expiredRequest, /超时.*重新配对/);
  assert.equal(state().incomingDeadline, 0);
  assert.ok(other.view.connected);
});

test('a delayed confirmation from the previous offer cannot authorize another device', async () => {
  const { workspace, add, state } = fixture();
  const first = add(1, '公网中继');
  const next = add(2, '局域网');
  const oldOffer = workspace.reviewIncoming(1, first.connection, 1);
  const oldId = state().requestId;
  workspace.ended(1, first.connection);
  assert.equal(await oldOffer, 'decline');
  const current = workspace.reviewIncoming(2, next.connection, 1);
  assert.equal(workspace.openIncoming(oldId), false);
  workspace.decideIncoming(true, oldId);
  workspace.decideIncoming(false, oldId);
  assert.equal(state().incomingDevice, 2);
  assert.equal(next.view.receiving, false);
  workspace.openIncoming(state().requestId);
  workspace.decideIncoming(false, state().requestId);
  assert.equal(await current, 'decline');
});

test('the next selection can target an idle peer without changing an active batch', async () => {
  const { workspace, add } = fixture();
  workspace.view.pairing = false;
  const active = Promise.withResolvers();
  const first = add(1, '蓝牙', () => active.promise);
  const next = add(2, '局域网', async () => new SendResult('declined'));
  next.view.selected = false;
  workspace.view.draft = new PhotoSelection(['lake']);
  workspace.sendSelected(undefined, workspace.view.submissionId);
  workspace.view.draft = new PhotoSelection(['coast']);
  workspace.setRecipientSelected(2, true);
  workspace.sendSelected(undefined, workspace.view.submissionId);
  assert.equal(next.view.outgoing, false);
  workspace.setRecipientSelected(1, false);
  workspace.sendSelected(undefined, workspace.view.submissionId);
  assert.deepEqual(first.view.batch, ['lake']);
  assert.deepEqual(next.view.batch, ['coast']);
  assert.equal(workspace.activeBatches(), 2);
  active.resolve(new SendResult('declined'));
  await setImmediate();
  assert.equal(workspace.activeBatches(), 0);
});

test('losing a checked peer before the click is handled never sends an unnoticed subset', async () => {
  const { workspace, add, state } = fixture();
  workspace.view.pairing = false;
  const first = add(1, '局域网');
  let requests = 0;
  add(2, '公网中继', async () => { requests++; return new SendResult('declined'); });
  workspace.view.draft = new PhotoSelection(['lake']);
  workspace.load();
  const displayed = state().submissionId;
  workspace.ended(1, first.connection);
  workspace.sendSelected(undefined, displayed);
  assert.equal(requests, 0);
  assert.match(state().notice, /未发送/);
  workspace.sendSelected(undefined, state().submissionId);
  await setImmediate();
  assert.equal(requests, 1);
});

test('only a viewed, unexpired request may be accepted or declined, even between batches on the same peer', async () => {
  const { workspace, add, state } = fixture();
  const device = add(1, '局域网');
  const first = workspace.reviewIncoming(1, device.connection, 4);
  const id = state().requestId;
  const deadline = state().incomingDeadline;
  assert.equal(state().reviewOpened, false);
  workspace.decideIncoming(true, id);
  workspace.decideIncoming(false, id);
  assert.equal(state().incomingCount, 4);
  assert.equal(workspace.openIncoming(id), true);
  assert.equal(state().incomingDeadline, deadline);
  workspace.decideIncoming(false, id);
  assert.equal(await first, 'decline');
  assert.equal(device.view.connected, true);
  const next = workspace.reviewIncoming(1, device.connection, 2);
  const nextId = state().requestId;
  assert.equal(workspace.openIncoming(id), false);
  assert.equal(state().reviewOpened, false);
  state().incomingDeadline = Date.now() - 1;
  assert.equal(workspace.openIncoming(nextId), false);
  workspace.ended(1, device.connection);
  assert.equal(await next, 'decline');
});

test('compact send targets distinguish matching IDs even when only one of the two is selected', () => {
  const { workspace } = fixture();
  const view = workspace.view;
  view.devices = [new RecipientView(1, '局域网', 1, 'AB1234'), new RecipientView(2, '蓝牙', 2, 'AB1234'),
    new RecipientView(3, '局域网', 3, 'B6E2F8')];
  view.devices[1].selected = false;
  assert.equal(view.targetSummary, '发给 2 台设备 · 设备 1（AB1234）、B6E2F8');
  view.devices[1].connected = false;
  assert.equal(view.targetSummary, '发给 2 台设备 · AB1234、B6E2F8');
});
