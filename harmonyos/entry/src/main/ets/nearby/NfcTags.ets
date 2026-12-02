import type { bundleManager } from '@kit.AbilityKit';
import type { BusinessError } from '@kit.BasicServicesKit';
import { nfcController, tag } from '@kit.ConnectivityKit';
import { NFC_MARKER, ndefContents } from './NearbyData';

const TAG_WAIT_MS = 20_000;

export class NfcCancelled extends Error {}

class TagOperation {
  readonly element: bundleManager.ElementName;
  readonly writing: boolean;
  readonly resolve: () => void;
  readonly reject: (error: Error) => void;
  session?: tag.NdefTag;
  timer?: number;
  processing = false;
  registered = false;

  constructor(element: bundleManager.ElementName, writing: boolean, resolve: () => void,
    reject: (error: Error) => void) {
    this.element = element;
    this.writing = writing;
    this.resolve = resolve;
    this.reject = reject;
  }
}

/** Owns the foreground NFC dispatch only for a user-initiated read or write. */
export class NfcTags {
  private active?: TagOperation;

  available(): boolean {
    try { return nfcController.isNfcAvailable(); } catch (_) { return false; }
  }

  async readTag(element: bundleManager.ElementName): Promise<void> {
    await this.start(element, false);
  }

  async writeTag(element: bundleManager.ElementName): Promise<void> {
    await this.start(element, true);
  }

  cancel(): void {
    const operation = this.active;
    if (operation !== undefined) this.finish(operation, new NfcCancelled('已取消 NFC 操作。') as Error);
  }

  private async start(element: bundleManager.ElementName, writing: boolean): Promise<void> {
    if (!this.available()) throw new Error('此设备不支持读取 NFC 标签。');
    if (!nfcController.isNfcOpen()) throw new Error('请打开 NFC 后重试。');
    if (this.active) throw new Error('NFC 正在使用，请稍后重试。');
    return await new Promise<void>((resolve: () => void, reject: (error: Error) => void) => {
      const operation = new TagOperation(element, writing, resolve, reject);
      this.active = operation;
      operation.timer = setTimeout(() => this.finish(operation, new Error('NFC 操作超时，请将手机靠近标签后重试。')), TAG_WAIT_MS);
      try {
        operation.registered = true;
        tag.registerForegroundDispatch(element, [tag.NDEF], (error: BusinessError, info: tag.TagInfo) => {
          if (this.active !== operation || operation.processing) return;
          if (error || !info) {
            this.finish(operation, new Error('无法读取 NFC 标签，请确认标签支持 NDEF。'));
            return;
          }
          operation.processing = true;
          this.process(operation, info).catch(() => {
            this.finish(operation, new Error('NFC 操作未完成，请将手机靠近标签后重试。'));
          });
        });
      } catch (_) {
        this.finish(operation, new Error('无法开启 NFC 读取，请回到光影拾记并检查 NFC 权限。'));
      }
    });
  }

  private async process(operation: TagOperation, info: tag.TagInfo): Promise<void> {
    const session = tag.getNdef(info);
    operation.session = session;
    session.connect();
    const message = await session.readNdef();
    if (this.active !== operation) return;
    const contents = ndefContents(message.getNdefRecords());
    if (contents === 'marked') {
      this.finish(operation);
      return;
    }
    if (!operation.writing) {
      this.finish(operation, new Error('未识别到光影拾记标签，请换一个标签或查找附近设备。'));
      return;
    }
    if (contents !== 'empty') {
      this.finish(operation, new Error('此标签已有内容，请使用空白 NFC 标签。'));
      return;
    }
    if (!session.isNdefWritable()) {
      this.finish(operation, new Error('此标签无法写入，请使用可写的空白 NDEF 标签。'));
      return;
    }
    const marker = tag.ndef.createNdefMessage([tag.ndef.makeTextRecord(NFC_MARKER, 'en')]);
    if (this.active !== operation) return;
    await session.writeNdef(marker);
    this.finish(operation);
  }

  private finish(operation: TagOperation, error?: Error): void {
    if (this.active !== operation) return;
    this.active = undefined;
    if (operation.timer !== undefined) clearTimeout(operation.timer);
    if (operation.registered) {
      try { tag.unregisterForegroundDispatch(operation.element); } catch (_) { /* Dispatch already ended. */ }
    }
    try { operation.session?.reset(); } catch (_) { /* Tag already removed. */ }
    if (error !== undefined) operation.reject(error);
    else operation.resolve();
  }
}
