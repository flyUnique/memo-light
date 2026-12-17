import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { mkdtemp, rm } from 'node:fs/promises';
import { registerHooks, stripTypeScriptTypes } from 'node:module';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { DatabaseSync } from 'node:sqlite';
import test from 'node:test';

const arkData = 'export const relationalStore = globalThis.memolightSettingsStore;';
registerHooks({
  resolve(specifier, context, nextResolve) {
    if (specifier === '@kit.ArkData') return { url: 'data:text/javascript,' + encodeURIComponent(arkData), shortCircuit: true };
    if (specifier === '@kit.AbilityKit') return { url: 'data:text/javascript,export const common = {};', shortCircuit: true };
    if (context.parentURL?.includes('/ets/') && specifier.startsWith('.') && !specifier.endsWith('.ts')) {
      return nextResolve(specifier + '.ts', context);
    }
    return nextResolve(specifier, context);
  },
  load(url, context, nextLoad) {
    if (url.endsWith('.ets')) {
      return { format: 'module', source: stripTypeScriptTypes(readFileSync(new URL(url), 'utf8')), shortCircuit: true };
    }
    return nextLoad(url, context);
  },
});

test('channel settings survive reopening and bind relay credentials to one saved endpoint', async () => {
  const directory = await mkdtemp(join(tmpdir(), 'memolight-settings-'));
  const databases = [];
  globalThis.memolightSettingsStore = {
    SecurityLevel: { S1: 1 },
    async getRdbStore(context, config) {
      assert.deepEqual(config, { name: 'connection-v1.db', securityLevel: 1, encrypt: true });
      const database = new DatabaseSync(join(context.filesDir, config.name));
      databases.push(database);
      return {
        async executeSql(sql, values = []) { database.prepare(sql).run(...values); },
        async querySql(sql) {
          const rows = database.prepare(sql).all().map(row => Object.values(row));
          let index = -1;
          return {
            goToNextRow() { return ++index < rows.length; },
            getString(column) { return rows[index][column]; },
            getLong(column) { return rows[index][column]; },
            close() {},
          };
        },
      };
    },
  };
  try {
    const { SettingsStore } = await import('../entry/src/main/ets/backup/ChannelSettings.ets');
    const context = { filesDir: directory };
    const first = new SettingsStore(context);
    const credential = 'aa'.repeat(32);
    await first.saveTailnet('100.64.0.8');
    assert.deepEqual(await first.saveRelay('Relay.Example.com.', '443', credential),
      { host: 'relay.example.com', port: 443 });
    databases.pop().close();

    const reopened = new SettingsStore(context);
    const summary = await reopened.load();
    assert.equal(summary.tailnet, '100.64.0.8');
    assert.equal(summary.hasRelayKey, true);
    assert.equal(summary.accessKey, '');
    assert.equal((await reopened.load(true)).accessKey, credential);
    await reopened.saveRelay('relay.example.com', '443', '');
    await assert.rejects(reopened.saveRelay('relay.example.com', '8443', ''), /Invalid relay settings/);
    await assert.rejects(reopened.saveRelay('other.example.com', '443', ''), /Invalid relay settings/);
    assert.equal((await reopened.load()).relayHost, 'relay.example.com');
    const updated = 'bb'.repeat(32);
    await reopened.saveRelay('other.example.com', '8443', updated);
    await reopened.saveTailnet('100.64.0.9');
    const saved = await reopened.load(true);
    assert.equal(saved.tailnet, '100.64.0.9');
    assert.equal(saved.relayHost, 'other.example.com');
    assert.equal(saved.relayPort, 8443);
    assert.equal(saved.accessKey, updated);
  } finally {
    databases.forEach(database => database.close());
    await rm(directory, { force: true, recursive: true });
  }
});

test('draft errors are field-specific and only the saved relay endpoint can reuse a key', async () => {
  const { tailnetIssue, relayHostIssue, portIssue, keyIssue } = await import('../entry/src/main/ets/backup/ChannelSettings.ets');
  assert.equal(tailnetIssue('100.64.0.8'), '');
  assert.match(tailnetIssue('192.168.0.2'), /Tailscale/);
  assert.match(relayHostIssue('https://relay.example.org/'), /地址|域名/);
  assert.equal(relayHostIssue('relay.example.org'), '');
  for (const value of ['1', '65535']) assert.equal(portIssue(value), '');
  for (const value of ['0', '', '70000', '-1', '1.1']) assert.match(portIssue(value), /65535/);
  assert.equal(keyIssue('', true), '');
  assert.match(keyIssue('', false), /密钥/);
  assert.match(keyIssue('g'.repeat(64), true), /64/);
  assert.equal(keyIssue('e'.repeat(64), false), '');
});
