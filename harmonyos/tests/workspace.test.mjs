import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { registerHooks, stripTypeScriptTypes } from 'node:module';
import test from 'node:test';
import { setImmediate } from 'node:timers/promises';

const stubs = new Map([
  ['@kit.AbilityKit', 'export const abilityAccessCtrl = {}, common = {}, Permissions = undefined;'],
  ['@kit.ArkTS', 'export const util = {};'],
  ['@kit.BasicServicesKit', 'export const deviceInfo = { sdkApiVersion: 20 };'],
  ['../network/HostIdentity', 'export const randomBytes = undefined;'],
  ['../network/LanTransport', 'export const JoinError = Error, LanTransport = undefined;'],
  ['../network/LinkTransport', 'export const joinLink = undefined;'],
  ['../network/RelayTransport', 'export const openRelayJoin = undefined;'],
  ['../network/TlsHost', 'export const canHostTls = () => true;'],
  ['../nearby/NearbyBluetooth', `export const bluetoothTransportAvailable = () => true, nearbyBluetoothAvailable = () => true;
    export const NearbyDiscovery = undefined, NearbyDevice = undefined, connectBluetooth = undefined, discover = undefined;`],
  ['../storage/PhotoStorage', `export class HarmonyPhotoLibrary { async list() { return []; } }
    export const LibraryPhoto = undefined, selectPhotos = undefined;`],
  ['./ChannelSettings', 'export class SettingsStore {} export const ChannelSettings = undefined;'],
  ['./ChannelHost', `export const ChannelError = Error, ChannelHost = undefined, HostedDetails = undefined,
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
    const source = readFileSync(new URL(url), 'utf8').replace('@Observed\n', '');
    return { source: stripTypeScriptTypes(source), format: 'module', shortCircuit: true };
  },
});
const { BackupWorkspace, RecipientView } = await import('../entry/src/main/ets/backup/BackupWorkspace.ets');
const { BatchProgress, SendResult } = await import('../entry/src/main/ets/protocol/Session.ts');
hooks.deregister();

function fixture() {
  let state;
  const workspace = new BackupWorkspace({ filesDir: '', cacheDir: '' }, value => { state = value; });
  const add = (id, route, send = assert.fail) => {
    const connection = { close() {} };
    const disconnected = Promise.withResolvers();
    const view = new RecipientView(id, route, id);
    workspace.view.devices.push(view);
    workspace.recipients.set(id, { view, session: { send }, disconnected: disconnected.promise, release: disconnected.resolve });
    workspace.recipientConnections.set(id, connection);
    return { connection, view };
  };
  return { workspace, add, state: () => state };
}

test('one pending confirmation coexists with active transfers and completed responses stay on their device', async () => {
  const { workspace, add, state } = fixture();
  const first = add(1, '蓝牙');
  const second = add(2, '局域网');
  const third = add(3, '蓝牙');
  const fourth = add(4, 'Tailscale');
  const firstOffer = workspace.reviewIncoming(1, first.connection, 3);
  assert.equal(state().incomingDevice, 1);
  assert.equal(await workspace.reviewIncoming(2, second.connection, 1), 'busy');
  workspace.decideIncoming(true);
  assert.equal(await firstOffer, 'accept');
  assert.equal(state().incomingCount, undefined);
  assert.equal(await workspace.reviewIncoming(3, third.connection, 1), 'busy');

  const secondOffer = workspace.reviewIncoming(2, second.connection, 2);
  assert.equal(state().incomingDevice, 2);
  workspace.decideIncoming(true);
  assert.equal(await secondOffer, 'accept');
  assert.equal(workspace.activeBatches(), 2);
  assert.equal(await workspace.reviewIncoming(4, fourth.connection, 1), 'busy');

  const complete = new BatchProgress(3);
  complete.skipped = 3;
  workspace.receiveProgress(1, first.connection, complete, true);
  const laterOffer = workspace.reviewIncoming(3, third.connection, 1);
  assert.equal(state().incomingDevice, 3);
  workspace.decideIncoming(false);
  assert.equal(await laterOffer, 'decline');
  assert.equal(first.view.receiveStatus, '接收完成');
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
  workspace.selection = ['original-1', 'original-2'];
  workspace.sendSelected();
  await setImmediate();
  assert.ok(failed.view.canRetry);

  workspace.selection = ['new-selection'];
  const offer = workspace.reviewIncoming(1, receiver.connection, 1);
  workspace.decideIncoming(true);
  assert.equal(await offer, 'accept');
  workspace.sendSelected(2);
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
    return new SendResult('completed', new BatchProgress(1));
  });
  retry.view.canRetry = true;
  workspace.retrySelections.set(3, ['original']);

  for (const device of [bluetooth, lan]) {
    const offer = workspace.reviewIncoming(device.view.id, device.connection, 1);
    workspace.decideIncoming(true);
    assert.equal(await offer, 'accept');
  }
  workspace.sendSelected(3);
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
