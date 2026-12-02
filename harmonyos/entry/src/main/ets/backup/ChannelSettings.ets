import { common } from '@kit.AbilityKit';
import { relationalStore } from '@kit.ArkData';
import { relayAddress, tailnetSetting } from '../protocol/Invitation';

export class ChannelSettings {
  tailnet: string = '';
  relayHost: string = '';
  relayPort: number = 443;
  hasRelayKey: boolean = false;
  accessKey: string = '';
}

export interface RelayEndpoint {
  host: string;
  port: number;
}

export class SettingsStore {
  private readonly context: common.UIAbilityContext;
  private opening?: Promise<relationalStore.RdbStore>;

  constructor(context: common.UIAbilityContext) {
    this.context = context;
  }

  private async open(): Promise<relationalStore.RdbStore> {
    if (this.opening === undefined) {
      this.opening = this.create();
    }
    try {
      return await this.opening;
    } catch (error) {
      this.opening = undefined;
      throw error as Error;
    }
  }

  private async create(): Promise<relationalStore.RdbStore> {
    const config: relationalStore.StoreConfig = {
      name: 'connection-v1.db',
      securityLevel: relationalStore.SecurityLevel.S1,
      encrypt: true
    };
    const store = await relationalStore.getRdbStore(this.context, config);
    await store.executeSql('CREATE TABLE IF NOT EXISTS routes(channel TEXT PRIMARY KEY, address TEXT NOT NULL, port INTEGER NOT NULL, access_key TEXT NOT NULL)');
    return store;
  }

  async load(includeRelayKey: boolean = false): Promise<ChannelSettings> {
    const store = await this.open();
    const keyColumn = includeRelayKey ? 'access_key' : "CASE WHEN length(access_key) > 0 THEN 'configured' ELSE '' END";
    const rows = await store.querySql('SELECT channel, address, port, ' + keyColumn + ' FROM routes');
    try {
      const value = new ChannelSettings();
      while (rows.goToNextRow()) {
        const channel = rows.getString(0);
        if (channel === 'tailscale') {
          value.tailnet = rows.getString(1);
        } else if (channel === 'relay') {
          value.relayHost = rows.getString(1);
          value.relayPort = rows.getLong(2);
          const savedKey = rows.getString(3);
          value.hasRelayKey = savedKey.length > 0;
          if (includeRelayKey) value.accessKey = savedKey;
        }
      }
      return value;
    } finally {
      rows.close();
    }
  }

  async saveTailnet(raw: string): Promise<string> {
    const host = tailnetSetting(raw);
    const store = await this.open();
    await store.executeSql('INSERT OR REPLACE INTO routes(channel, address, port, access_key) VALUES (?, ?, ?, ?)',
      ['tailscale', host, 0, '']);
    return host;
  }

  async saveRelay(raw: string, portText: string, rawKey: string): Promise<RelayEndpoint> {
    const host = relayAddress(raw);
    const port = Number(portText);
    const key = rawKey.trim();
    if (!/^\d+$/.test(portText) || !Number.isInteger(port) || port < 1 || port > 65535) {
      throw new Error('Invalid relay settings');
    }
    const endpoint: RelayEndpoint = { host: host, port: port };
    if (key.length === 0) {
      const saved = await this.load();
      if (host === saved.relayHost && port === saved.relayPort && saved.hasRelayKey) return endpoint;
    }
    if (!/^[0-9a-fA-F]{64}$/.test(key)) {
      throw new Error('Invalid relay settings');
    }
    const store = await this.open();
    await store.executeSql('INSERT OR REPLACE INTO routes(channel, address, port, access_key) VALUES (?, ?, ?, ?)',
      ['relay', host, port, key]);
    return endpoint;
  }
}
