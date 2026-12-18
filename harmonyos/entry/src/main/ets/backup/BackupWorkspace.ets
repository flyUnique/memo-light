import { abilityAccessCtrl, common, Permissions } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { deviceInfo, systemDateTime } from '@kit.BasicServicesKit';
import { randomBytes } from '../network/HostIdentity';
import { JoinError, LanTransport } from '../network/LanTransport';
import { joinLink } from '../network/LinkTransport';
import { openRelayJoin } from '../network/RelayTransport';
import { canHostTls } from '../network/TlsHost';
import { NearbyDiscovery, NearbyDevice, bluetoothTransportAvailable, NearbyError, discover,
  nearbyBluetoothAvailable } from '../nearby/NearbyBluetooth';
import { Invitation, localJoinDeadline } from '../protocol/Invitation';
import { NearbyOffer } from '../protocol/NearbyOffer';
import { PairingConnection, joinInvitation, joinNearby } from '../protocol/Pairing';
import type { VerifiedPeer } from '../protocol/Pairing';
import { BackupSession, BatchProgress, OFFER_DECISION_MS } from '../protocol/Session';
import type { ReceiveDecision } from '../protocol/Session';
import { ProtocolError } from '../protocol/Wire';
import type { ByteChannel } from '../protocol/Wire';
import { HarmonyPhotoLibrary, LibraryPhoto, selectPhotos } from '../storage/PhotoStorage';
import { BatchSnapshots, PhotoSelection } from './BatchSnapshots';
import { ChannelSettings, SettingsStore } from './ChannelSettings';
import { ChannelError, ChannelHost, HostedDetails, HostRoute, routeName, sha256 } from './ChannelHost';

const deviceLimit = 8;
type SendAction = 'review' | 'submitted' | 'ignored';

function batchOutcome(progress: BatchProgress, receiving: boolean): string {
  if (progress.pending > 0) return receiving ? '接收已中断' : '备份中断';
  if (progress.skipped === progress.total) return `${progress.total} 张均已备份`;
  if (progress.failed === progress.total) return '本批照片备份失败';
  if (progress.failed > 0) return '部分照片备份失败';
  return receiving ? '接收完成' : '备份完成';
}

@Observed
export class RecipientView {
  readonly id: number;
  readonly route: string;
  readonly connectionKey: number;
  readonly label: string;
  readonly displayId: string;
  selection: PhotoSelection = new PhotoSelection([]);
  batchId: number = 0;
  replayable: boolean = false;
  previousReceipt: boolean = false;
  selected: boolean = true;
  connected: boolean = true;
  status: string = '已连接';
  progress?: BatchProgress;
  canRetry: boolean = false;
  outgoing: boolean = false;
  reviewing: boolean = false;
  receiving: boolean = false;
  receiveStatus: string = '';
  receiveProgress?: BatchProgress;

  get batch(): string[] { return this.selection.uris; }
  get busy(): boolean { return this.outgoing || this.receiving || this.reviewing; }
  get canResubmit(): boolean {
    return this.connected && !this.busy && this.batch.length > 0 && (this.canRetry || (this.replayable && this.selected));
  }

  constructor(id: number, route: string, connectionKey: number, displayId: string = '') {
    this.displayId = displayId;
    this.label = '设备 ' + id + (displayId.length > 0 ? ' · ' + displayId : '') + ' · ' + route;
    this.id = id;
    this.route = route;
    this.connectionKey = connectionKey;
  }
}

// ArkUI observes live workspace fields and per-connection rows. Actions carry the
// submission, batch or request ID captured when their button was rendered.
@Observed
export class WorkspaceView {
  devices: RecipientView[] = [];
  pairing: boolean = true;
  connecting: boolean = false;
  connectionStatus: string = '';
  retryUntil: number = 0;
  confirming: boolean = false;
  invitation?: HostedDetails;
  verification: string = '';
  canHostLan: boolean = false;
  canBluetooth: boolean = false;
  canDiscover: boolean = false;
  nearby: NearbyDevice[] = [];
  finding: boolean = false;
  replacing?: number;
  submissionId: number = 0;
  draft: PhotoSelection = new PhotoSelection([]);
  confirmationLabel: string = '';
  incomingLabel: string = '';
  incomingDeadline: number = 0;
  requestId: number = 0;
  reviewOpened: boolean = false;
  expiredRequest: string = '';
  libraryLoading: boolean = true;
  libraryRevision: number = 0;
  feedbackId: string = '';
  exporting: boolean = false;
  incomingDevice?: number;
  incomingCount?: number;
  notice: string = '';
  library: LibraryPhoto[] = [];
  libraryNotice: string = '';
  libraryFeedback: string = '';

  get connected(): number { return this.devices.filter((device: RecipientView) => device.connected).length; }
  get full(): boolean { return this.connected >= deviceLimit; }

  private get pairingAvailable(): boolean {
    return !this.connecting && !this.confirming && this.invitation === undefined &&
      this.incomingCount === undefined && !this.full;
  }

  get canAdd(): boolean { return !this.pairing && this.pairingAvailable; }
  get canPair(): boolean { return this.pairing && this.pairingAvailable; }

  canRemove(id: number): boolean {
    return !this.connecting && !this.confirming && this.replacing !== id &&
      this.devices.some((device: RecipientView) => device.id === id && !device.connected);
  }

  get canEditSelection(): boolean { return !this.pairing && !this.connecting && !this.confirming; }

  get canPick(): boolean {
    return this.canEditSelection && this.devices.some((device: RecipientView) => device.connected && !device.busy);
  }

  get targets(): RecipientView[] {
    return this.devices.filter((device: RecipientView) => device.connected && device.selected);
  }

  get targetSummary(): string {
    const targets = this.targets;
    if (targets.length === 0) return '请先勾选接收设备。';
    const labels = targets.map((device: RecipientView): string => {
      if (!device.displayId) return '设备 ' + device.id;
      const ambiguous = this.devices.some((other: RecipientView) =>
        other.connected && other.id !== device.id && other.displayId === device.displayId);
      return ambiguous ? '设备 ' + device.id + '（' + device.displayId + '）' : device.displayId;
    });
    return '发给 ' + targets.length + ' 台设备 · ' + labels.join('、');
  }

  get busyHint(): string {
    const busy = this.targets.find((device: RecipientView) => device.busy);
    if (busy !== undefined) return busy.label + ' 正在处理其他批次。请等待或取消勾选这台设备。';
    return this.pairing ? '请先完成或取消配对。' : '';
  }

  get canSend(): boolean {
    return this.canEditSelection && this.draft.uris.length > 0 && this.targets.length > 0 && this.busyHint.length === 0;
  }

}

class Recipient {
  readonly view: RecipientView;
  readonly session: BackupSession;
  readonly disconnected: Promise<void>;
  private releaseSlot?: () => void;

  constructor(view: RecipientView, session: BackupSession) {
    this.view = view;
    this.session = session;
    this.disconnected = new Promise<void>((resolve: () => void) => { this.releaseSlot = resolve; });
  }

  release(): void {
    this.releaseSlot?.();
    this.releaseSlot = undefined;
  }
}

interface OutgoingJob {
  target: Recipient;
  count: number;
  snapshots: BatchSnapshots;
}

export class BackupWorkspace {
  private readonly context: common.UIAbilityContext;
  private readonly changed: (state: WorkspaceView) => void;
  private readonly library: HarmonyPhotoLibrary;
  readonly settings: SettingsStore;
  private readonly view = new WorkspaceView();
  private readonly recipients = new Map<number, Recipient>();
  private nextDevice: number = 1;
  private generation: number = 0;
  private transport?: LanTransport;
  private candidate?: ByteChannel;
  private external?: ByteChannel;
  private relayCancel?: () => void;
  private hosting?: ChannelHost;
  private hostedRoute?: HostRoute;
  private discovery?: NearbyDiscovery;
  private scanTimer?: number;
  private pending?: PairingConnection;
  private pendingRoute: string = '局域网';
  private consent?: (decision: ReceiveDecision) => void;
  private readonly outgoingQueue: OutgoingJob[] = [];
  private readonly outgoingActive = new Map<number, Recipient>();
  private readonly receiving = new Map<number, Recipient>();
  private disposed: boolean = false;
  private libraryScan: number = 0;
  private picking: boolean = false;

  constructor(context: common.UIAbilityContext, changed: (state: WorkspaceView) => void) {
    this.context = context;
    this.changed = changed;
    this.library = new HarmonyPhotoLibrary(context.filesDir, context.cacheDir, context.tempDir);
    this.settings = new SettingsStore(context);
    this.view.canHostLan = canHostTls();
    this.view.canBluetooth = deviceInfo.sdkApiVersion >= 20 && bluetoothTransportAvailable();
    this.view.canDiscover = nearbyBluetoothAvailable();
  }

  load(): void { this.publish(); }

  private publish(): void {
    if (this.disposed) {
      return;
    }
    // A row can change the global target and busy summaries. Notify the parent as well.
    this.view.devices = this.view.devices.slice();
    this.changed(this.view);
  }

  showNotice(message: string): void {
    this.view.notice = message;
    this.publish();
  }

  beginPairing(replacing?: number): void {
    if (replacing !== undefined && !this.view.devices.some((device: RecipientView) =>
      device.id === replacing && !device.connected)) return;
    if (!this.disposed && this.view.canAdd) {
      this.view.expiredRequest = '';
      this.view.replacing = replacing;
      this.view.pairing = true;
      this.showNotice('');
    }
  }

  async join(code: string): Promise<void> {
    if (this.disposed || !this.view.canPair) {
      return;
    }
    this.view.retryUntil = 0;
    let invitation: Invitation;
    try {
      invitation = Invitation.forJoin(code);
    } catch (error) {
      this.showNotice(this.pairingMessage(error as Error));
      return;
    }
    this.stopNearby();
    const attempt = ++this.generation;
    const transport = new LanTransport(this.context);
    this.transport = transport;
    this.view.connecting = true;
    this.view.connectionStatus = '正在通过' + routeName(invitation.channel) + '连接设备…';
    this.showNotice('');
    try {
      let verified: VerifiedPeer;
      if (invitation.channel === 'relay') {
        const link = await openRelayJoin(invitation, (close: () => void) => {
          if (this.generation === attempt) this.relayCancel = close;
          else close();
        });
        if (this.generation === attempt) this.relayCancel = undefined;
        verified = await this.joinExternal(link, invitation.fingerprint, invitation.expiresAt, attempt);
      } else if (invitation.channel === 'tailscale') {
        verified = await transport.joinAddress(invitation.host, invitation.port, invitation.fingerprint, invitation.expiresAt);
      } else {
        verified = await transport.join(invitation.serviceName, invitation.fingerprint, localJoinDeadline(invitation.expiresAt));
      }
      if (this.generation !== attempt) {
        verified.channel.close();
        return;
      }
      this.candidate = verified.channel;
      const connection = await joinInvitation(invitation, verified);
      if (this.generation !== attempt) {
        connection.close();
        return;
      }
      this.confirm(connection, invitation.channel);
    } catch (error) {
      if (this.generation === attempt) {
        this.candidate?.close();
        this.candidate = undefined;
        this.closeExternal();
        const now = Date.now();
        const remaining = invitation.expiresAt * 1000 - now;
        const retry = error instanceof JoinError && error.retryable;
        this.view.retryUntil = retry && remaining > 0 ? now + Math.min(remaining, 120_000) : 0;
        this.view.notice = retry && remaining <= 0 && invitation.channel === 'lan'
          ? '未能核实邀请，请核对两台设备的系统时间和网络，再让对方生成新码。'
          : this.pairingMessage(error as Error, routeName(invitation.channel));
      }
    } finally {
      transport.close();
      if (this.generation === attempt) {
        this.transport = undefined;
        this.view.connecting = false;
        this.publish();
      }
    }
  }

  private confirm(connection: PairingConnection, route: HostRoute): void {
    this.pending = connection;
    this.pendingRoute = routeName(route);
    this.view.confirmationLabel = '设备 ' + connection.displayId + ' · ' + this.pendingRoute;
    this.candidate = undefined;
    this.view.invitation = undefined;
    this.view.confirming = true;
    this.view.verification = connection.verificationCode ?? '';
    this.publish();
  }

  private async joinExternal(link: ByteChannel, fingerprint: string, expires: number,
    attempt: number): Promise<VerifiedPeer> {
    if (this.generation !== attempt) {
      link.close();
      throw new ProtocolError('closed');
    }
    this.external = link;
    const verified = await joinLink(link, fingerprint, expires);
    if (this.generation !== attempt) {
      verified.channel.close();
      throw new ProtocolError('closed');
    }
    this.external = undefined;
    return verified;
  }

  async host(route: HostRoute, nearby: boolean = false): Promise<void> {
    if (this.disposed || !this.view.canPair) return;
    if (((route === 'lan' || route === 'tailscale') && !this.view.canHostLan) ||
      (route === 'bluetooth' && !this.view.canBluetooth)) {
      this.showNotice('此操作需要 HarmonyOS 6.0 或更新版本及相应系统能力。');
      return;
    }
    this.stopNearby();
    const attempt = ++this.generation;
    this.view.connecting = true;
    this.view.retryUntil = 0;
    this.view.connectionStatus = '正在创建' + routeName(route) + '邀请…';
    this.showNotice('');
    const host = new ChannelHost(this.context, (connection: PairingConnection) => {
      if (this.generation !== attempt) {
        connection.close();
        return;
      }
      this.hosting = undefined;
      this.hostedRoute = undefined;
      this.view.connecting = false;
      this.confirm(connection, route);
    }, (message: string) => {
      if (this.generation === attempt) {
        this.cancelPairing(true);
        this.showNotice(message);
      }
    });
    this.hosting = host;
    this.hostedRoute = route;
    try {
      if (route === 'bluetooth' || nearby) await this.requireBluetooth();
      const settings = route === 'tailscale' || route === 'relay' ? await this.settings.load(route === 'relay') :
        new ChannelSettings();
      if (this.generation !== attempt) return;
      const details = await host.start(route, settings, nearby);
      if (this.generation === attempt && this.hosting === host) {
        this.view.invitation = details;
      }
    } catch (error) {
      if (this.generation === attempt && this.hosting === host) {
        this.hosting = undefined;
        this.hostedRoute = undefined;
        host.close();
        this.view.notice = (error instanceof ChannelError || error instanceof NearbyError) ? error.message : '无法创建邀请，请检查当前渠道后重试。';
      }
    } finally {
      if (this.generation === attempt) {
        this.view.connecting = false;
        this.publish();
      }
    }
  }

  async findNearby(): Promise<void> {
    if (this.disposed || !this.view.canPair || !this.view.canDiscover) return;
    this.stopNearby();
    const attempt = ++this.generation;
    this.view.retryUntil = 0;
    this.view.finding = true;
    this.showNotice('');
    try {
      await this.requireBluetooth();
      if (this.generation !== attempt) return;
      this.discovery = discover((device: NearbyDevice) => {
        if (this.generation !== attempt) return;
        const index = this.view.nearby.findIndex((value: NearbyDevice) => value.id === device.id);
        if (index === -1) {
          if (this.view.nearby.length < 40) this.view.nearby.push(device);
        } else if (device.hint !== undefined && this.view.nearby[index].hint !== device.hint) {
          this.view.nearby[index] = device;
        }
        this.view.nearby = this.view.nearby.slice();
        this.publish();
      }, (error: NearbyError) => {
        if (this.generation !== attempt) return;
        this.stopNearby();
        this.showNotice(error.message);
      });
      this.scanTimer = setTimeout(() => {
        if (this.generation !== attempt) return;
        this.discovery?.stop();
        this.view.finding = false;
        if (this.view.nearby.length === 0) this.view.notice = '未发现附近设备。请让对方开启附近配对。';
        this.publish();
      }, 15000);
    } catch (error) {
      if (this.generation === attempt) {
        this.view.finding = false;
        this.showNotice((error instanceof ChannelError || error instanceof NearbyError) ? error.message : '无法查找附近设备，请确认已开启蓝牙。');
      }
    }
  }

  async joinNearbyDevice(device: NearbyDevice): Promise<void> {
    const discovery = this.discovery;
    if (this.disposed || !this.view.canPair || discovery === undefined) return;
    const attempt = ++this.generation;
    discovery.stop();
    this.view.connectionStatus = '正在连接附近设备…';
    this.view.finding = false;
    this.view.connecting = true;
    this.showNotice('');
    const transport = new LanTransport(this.context);
    this.transport = transport;
    let channel = '附近设备';
    try {
      const payload = await discovery.readOffer(device);
      if (this.generation !== attempt) return;
      const offer = NearbyOffer.forJoin(util.TextDecoder.create('utf-8').decodeToString(new Uint8Array(payload)));
      channel = offer.psm === 0 ? '局域网' : '蓝牙';
      if (device.hint !== undefined && device.hint !== offer.advertisementName) {
        throw new ProtocolError('identity');
      }
      let verified: VerifiedPeer;
      const deadline = localJoinDeadline(offer.expiresAt);
      if (offer.psm === 0) {
        verified = await transport.join(offer.serviceName, offer.fingerprint, deadline, false);
      } else {
        if (!this.view.canBluetooth) throw new ChannelError('蓝牙传输需要 HarmonyOS 6.0 或更新版本。');
        const link = await discovery.connectBluetooth(device, offer.psm, () => this.generation !== attempt);
        verified = await this.joinExternal(link, offer.fingerprint, deadline, attempt);
      }
      if (this.generation !== attempt) {
        verified.channel.close();
        return;
      }
      this.candidate = verified.channel;
      const nonce = new util.Base64Helper().encodeToStringSync(await randomBytes(32));
      const connection = await joinNearby(offer, verified, nonce, sha256);
      if (this.generation !== attempt) {
        connection.close();
        return;
      }
      this.confirm(connection, offer.psm === 0 ? 'lan' : 'bluetooth');
    } catch (error) {
      if (this.generation === attempt) {
        this.candidate?.close();
        this.candidate = undefined;
        this.closeExternal();
        this.view.notice = this.pairingMessage(error as Error, channel);
      }
    } finally {
      transport.close();
      if (this.generation === attempt) {
        this.stopNearby();
        this.transport = undefined;
        this.view.connecting = false;
        this.publish();
      }
    }
  }

  private async requireBluetooth(): Promise<void> {
    const permissions: Permissions[] = ['ohos.permission.ACCESS_BLUETOOTH'];
    const result = await abilityAccessCtrl.createAtManager().requestPermissionsFromUser(this.context, permissions);
    if (result.authResults.length === 0 || result.authResults[0] !== 0) {
      throw new ChannelError('请允许使用蓝牙，或通过配对码连接。');
    }
  }

  private stopNearby(): void {
    if (this.scanTimer !== undefined) clearTimeout(this.scanTimer);
    this.scanTimer = undefined;
    this.discovery?.close();
    this.discovery = undefined;
    this.view.finding = false;
    this.view.nearby = [];
  }

  private closeExternal(): void {
    this.relayCancel?.();
    this.external?.close();
    this.relayCancel = undefined;
    this.external = undefined;
  }

  backgrounded(): void {
    if (this.discovery !== undefined || this.view.finding ||
      (this.hosting !== undefined && (this.hostedRoute === 'lan' || this.hostedRoute === 'bluetooth'))) {
      this.cancelPairing(true);
    }
  }

  async approve(): Promise<boolean> {
    const pending = this.pending;
    if (pending === undefined || this.view.connecting) {
      return false;
    }
    this.view.connecting = true;
    this.showNotice('');
    try {
      await pending.approve();
      if (this.pending !== pending) {
        return false;
      }
      const id = this.view.replacing ?? this.nextDevice++;
      const device = new RecipientView(id, this.pendingRoute, this.generation, pending.displayId);
      const old = this.view.devices.find((value: RecipientView) => value.id === id);
      if (old !== undefined) {
        device.progress = old.progress;
        device.selection = old.selection;
        device.previousReceipt = old.previousReceipt;
        device.replayable = old.replayable;
        device.canRetry = old.canRetry;
        device.receiveStatus = old.receiveStatus;
        device.receiveProgress = old.receiveProgress;
        if (old.canRetry) {
          device.status = '已重新配对';
        }
      }
      const session = pending.start(this.library, (count: number) => this.reviewIncoming(id, pending, count),
        (progress: BatchProgress, finished: boolean) => this.receiveProgress(id, pending, progress, finished),
        () => this.ended(id, pending));
      this.recipientConnections.set(id, pending);
      this.recipients.set(id, new Recipient(device, session));
      this.view.submissionId++;
      device.batchId = this.view.submissionId;
      const row = this.view.devices.findIndex((value: RecipientView) => value.id === id);
      if (row >= 0) {
        this.view.devices[row] = device;
      } else {
        this.view.devices.push(device);
      }
      this.pending = undefined;
      this.view.pairing = false;
      this.view.confirming = false;
      this.view.verification = '';
      this.view.connecting = false;
      this.view.replacing = undefined;
      this.publish();
      return true;
    } catch (error) {
      if (this.pending === pending) {
        this.cancelPairing(true);
        this.showNotice(this.pairingMessage(error as Error, this.pendingRoute));
      }
      return false;
    }
  }

  private readonly recipientConnections = new Map<number, PairingConnection>();

  cancelPairing(keepEntry: boolean = false): void {
    this.generation++;
    this.hosting?.close();
    this.hosting = undefined;
    this.hostedRoute = undefined;
    this.stopNearby();
    this.transport?.close();
    this.candidate?.close();
    this.pending?.close();
    this.closeExternal();
    this.transport = undefined;
    this.candidate = undefined;
    this.pending = undefined;
    this.view.connecting = false;
    this.view.confirming = false;
    this.view.verification = '';
    this.view.invitation = undefined;
    this.view.retryUntil = 0;
    this.view.connectionStatus = '';
    this.view.pairing = keepEntry || this.view.devices.length === 0;
    if (!keepEntry) this.view.replacing = undefined;
    this.showNotice('');
  }

  private pairingMessage(error: Error, channel: string = ''): string {
    if (error instanceof ChannelError || error instanceof JoinError || error instanceof NearbyError) return error.message;
    if (error instanceof ProtocolError) {
      switch (error.code) {
        case 'invalidInvitation': return '无法识别配对码，请重新获取配对码。';
        case 'clockMismatch': return '无法核实邀请，请将两台设备的时间设为自动，再重新配对。';
        case 'expiredInvitation': return channel === '蓝牙' || channel === '附近设备'
          ? '附近邀请已过期，请让对方重新开启附近配对。' : '配对码已过期，请让对方生成新码。';
        case 'identity': return '设备身份与配对码不匹配，请核对对方设备。';
        case 'version': return '设备版本不兼容，请更新光影拾记。';
      }
    }
    if (channel === '公网中继') return '无法连接公网中继，请核对服务器和网络后重新配对。';
    if (channel === 'Tailscale') return '无法连接设备，请检查两端的 Tailscale 网络和访问权限。';
    if (channel === '蓝牙' || channel === '附近设备') return '蓝牙连接已中断。请让对方保持在「等待附近设备」页面，重新查找。';
    if (channel === '局域网') return '无法连接设备，请检查两端的局域网连接和本地网络权限。';
    return '无法连接设备，请核对渠道和配对码后重试。';
  }

  setRecipientSelected(id: number, selected: boolean): void {
    const recipient = this.recipients.get(id);
    if (recipient !== undefined && recipient.view.selected !== selected && !this.disposed && this.view.canEditSelection) {
      recipient.view.selected = selected;
      this.view.submissionId++;
      this.publish();
    }
  }

  async pick(): Promise<void> {
    if (this.picking || this.disposed || !this.view.canPick) {
      return;
    }
    this.picking = true;
    const attempt = this.generation;
    try {
      const selection = await selectPhotos(this.context, deviceInfo.deviceType === '2in1');
      if (selection.length === 0 || this.generation !== attempt || this.disposed ||
        this.view.pairing || this.recipients.size === 0) {
        return;
      }
      this.view.draft = new PhotoSelection(selection);
      this.view.submissionId++;
      this.showNotice('');
    } catch (_) {
      this.showNotice('无法打开照片选择器，请重试。');
    } finally {
      this.picking = false;
    }
  }

  sendSelected(retry: number | undefined, displayedId: number, reviewed: boolean = false): SendAction {
    if (this.disposed) return 'ignored';
    // Recheck the action even after the user has approved the selection dialog.
    const original = retry === undefined ? undefined : this.recipients.get(retry);
    const currentId = retry === undefined ? this.view.submissionId : original?.view.batchId;
    if (displayedId !== currentId) {
      this.showNotice('未发送。选片或设备已变化，请重新核对。');
      return 'ignored';
    }
    const targets: Recipient[] = [];
    if (original !== undefined) {
      if (!original.view.canResubmit) return 'ignored';
      targets.push(original);
    } else {
      if (!this.view.canSend) {
        if (this.view.busyHint.length > 0) this.showNotice(this.view.busyHint);
        return 'ignored';
      }
      for (const row of this.view.targets) {
        const target = this.recipients.get(row.id);
        if (target === undefined || target.view !== row) return 'ignored';
        targets.push(target);
      }
    }
    const selection = original?.view.selection ?? this.view.draft;
    if (!reviewed && selection.needsReview) return 'review';
    this.enqueue(targets, selection);
    return 'submitted';
  }

  private activeBatches(): number {
    return this.outgoingActive.size + this.receiving.size + (this.consent === undefined ? 0 : 1);
  }

  private bluetoothBusy(): boolean {
    if (this.view.incomingDevice !== undefined && this.recipients.get(this.view.incomingDevice)?.view.route === '蓝牙') {
      return true;
    }
    for (const target of this.outgoingActive.values()) if (target.view.route === '蓝牙') return true;
    for (const target of this.receiving.values()) if (target.view.route === '蓝牙') return true;
    return false;
  }

  private canStart(target: Recipient): boolean {
    return this.activeBatches() < 2 && (target.view.route !== '蓝牙' || !this.bluetoothBusy());
  }

  private enqueue(targets: Recipient[], selection: PhotoSelection): void {
    selection.submitted = true;
    this.view.submissionId++;
    const snapshots = new BatchSnapshots(targets.map((recipient: Recipient) => recipient.view.id),
      (index: number, cancelled: () => boolean) => this.library.prepare(selection.uris[index], () => this.disposed || cancelled()),
      (id: number) => targets.some((target: Recipient) => target.view.id === id && target.view.connected), selection);
    for (const target of targets) {
      target.view.status = '等待发送';
      target.view.progress = undefined;
      target.view.canRetry = false;
      target.view.replayable = false;
      target.view.selection = selection;
      target.view.batchId = this.view.submissionId;
      target.view.outgoing = true;
      this.outgoingQueue.push({ target: target, count: selection.uris.length, snapshots: snapshots });
    }
    this.view.notice = '';
    this.scheduleOutgoing();
  }

  private scheduleOutgoing(): void {
    while (!this.disposed && this.activeBatches() < 2) {
      const index = this.outgoingQueue.findIndex((job: OutgoingJob) => this.canStart(job.target));
      if (index === -1) break;
      const job = this.outgoingQueue.splice(index, 1)[0];
      this.outgoingActive.set(job.target.view.id, job.target);
      this.runOutgoing(job).catch(() => {});
    }
    this.publish();
  }

  private async runOutgoing(job: OutgoingJob): Promise<void> {
    const target = job.target;
    const id = target.view.id;
    try {
      // The reader still owns its snapshot if disconnect has released the network slot.
      const transfer = this.sendTo(target, job.count, job.snapshots)
        .finally(() => job.snapshots.withdraw(id).catch(() => {}));
      await Promise.race([transfer, target.disconnected]);
    } finally {
      this.outgoingActive.delete(id);
      target.view.outgoing = false;
      this.scheduleOutgoing();
    }
  }

  private async sendTo(target: Recipient, count: number, snapshots: BatchSnapshots): Promise<void> {
    target.view.status = '等待接收端确认';
    this.publish();
    try {
      const result = await target.session.send(count, (index: number) => snapshots.borrow(index, target.view.id),
        (progress: BatchProgress) => {
          if (target.view.connected) {
            target.view.status = '正在发送照片';
            target.view.progress = progress;
            this.publish();
          }
        });
      if (!target.view.connected) {
        return;
      }
      if (result.progress !== null) {
        target.view.progress = result.progress;
      }
      target.view.canRetry = result.kind !== 'completed' || result.progress === null ||
        result.progress.failed > 0 || result.progress.pending > 0;
      if (result.kind === 'declined') {
        target.view.status = '对方已拒绝本批';
      } else if (result.kind === 'busy') {
        target.view.status = '对方正在处理另一批照片';
      } else {
        target.view.replayable = !target.view.canRetry;
        target.view.status = batchOutcome(result.progress ?? new BatchProgress(count), false);
      }
    } catch (_) {
      if (target.view.connected) {
        target.view.progress = target.view.progress?.copy() ?? new BatchProgress(count);
        target.view.status = target.view.progress.pending === 0 ? '未收到本批最终确认' : '备份中断';
        target.view.canRetry = true;
      }
    } finally {
      this.publish();
    }
  }

  private async reviewIncoming(id: number, connection: PairingConnection, count: number): Promise<ReceiveDecision> {
    if (this.recipientConnections.get(id) !== connection || this.disposed) {
      return 'decline';
    }
    const sender = this.recipients.get(id);
    if (sender === undefined) return 'decline';
    if (this.consent !== undefined || sender.view.outgoing || this.receiving.has(id) || !this.canStart(sender)) {
      return 'busy';
    }
    this.view.expiredRequest = '';
    sender.view.reviewing = true;
    this.view.reviewOpened = false;
    this.view.requestId++;
    this.view.incomingDeadline = systemDateTime.getUptime(systemDateTime.TimeType.STARTUP) + OFFER_DECISION_MS;
    this.view.incomingLabel = sender.view.label;
    this.view.incomingDevice = id;
    this.view.incomingCount = count;
    return new Promise<ReceiveDecision>((resolve: (decision: ReceiveDecision) => void) => {
      this.consent = resolve;
      this.publish();
    });
  }

  openIncoming(requestId: number): boolean {
    if (this.consent === undefined || requestId !== this.view.requestId ||
      systemDateTime.getUptime(systemDateTime.TimeType.STARTUP) >= this.view.incomingDeadline) return false;
    this.view.reviewOpened = true;
    this.publish();
    return true;
  }

  decideIncoming(accept: boolean, requestId: number): void {
    if (!this.view.reviewOpened) return;
    this.finishIncoming(accept, requestId);
  }

  private finishIncoming(accept: boolean, requestId: number): void {
    if (this.view.requestId !== requestId) return;
    const decision = this.consent;
    const id = this.view.incomingDevice;
    const count = this.view.incomingCount;
    if (decision === undefined || id === undefined || count === undefined) return;
    const sender = this.recipients.get(id);
    if (sender !== undefined && systemDateTime.getUptime(systemDateTime.TimeType.STARTUP) >= this.view.incomingDeadline) return;
    if (sender !== undefined) sender.view.reviewing = false;
    this.consent = undefined;
    this.view.reviewOpened = false;
    this.view.incomingDeadline = 0;
    this.view.incomingLabel = '';
    this.view.incomingDevice = undefined;
    this.view.incomingCount = undefined;
    if (accept && sender !== undefined) {
      this.receiving.set(id, sender);
      sender.view.previousReceipt = false;
      sender.view.receiving = true;
      sender.view.receiveStatus = '正在接收照片';
      sender.view.receiveProgress = new BatchProgress(count);
      decision('accept');
    } else {
      if (sender !== undefined) {
        this.view.notice = '';
        sender.view.previousReceipt = sender.view.receiveProgress !== undefined;
        sender.view.receiveStatus = '已拒绝本批';
      }
      decision('decline');
    }
    this.scheduleOutgoing();
  }

  private receiveProgress(id: number, connection: PairingConnection, progress: BatchProgress, finished: boolean): void {
    const sender = this.receiving.get(id);
    if (sender === undefined || this.recipientConnections.get(id) !== connection) {
      return;
    }
    sender.view.receiveProgress = progress;
    if (finished) {
      sender.view.receiveStatus = batchOutcome(progress, true);
      sender.view.receiving = false;
      this.receiving.delete(id);
      if (progress.stored > 0) this.refreshLibrary();
      this.scheduleOutgoing();
    } else {
      this.publish();
    }
  }

  private ended(id: number, connection: PairingConnection): void {
    if (this.recipientConnections.get(id) !== connection) {
      return;
    }
    const recipient = this.recipients.get(id);
    if (recipient === undefined) {
      return;
    }
    const previousStatus = recipient.view.status;
    recipient.view.connected = false;
    this.view.submissionId++;
    recipient.view.reviewing = false;
    recipient.view.selected = false;
    recipient.view.canRetry = recipient.view.canRetry || recipient.view.outgoing;
    recipient.view.status = recipient.view.replayable ? previousStatus + ' · 已断开连接' : '已断开连接';
    if (recipient.view.outgoing) {
      recipient.view.progress = recipient.view.progress?.copy() ?? new BatchProgress(recipient.view.batch.length);
      if (recipient.view.progress.pending === 0) recipient.view.status = '未收到本批最终确认 · 已断开连接';
    }
    if (recipient.session.reviewExpired && this.view.incomingDevice === id) {
      recipient.view.status = '接收请求已超时 · 已断开连接';
      this.view.expiredRequest = recipient.view.label + ' 的接收请求已超时，请重新配对后让对方重试。';
    }
    const queued = this.outgoingQueue.findIndex((job: OutgoingJob) => job.target === recipient);
    if (queued !== -1) {
      const job = this.outgoingQueue.splice(queued, 1)[0];
      recipient.view.outgoing = false;
      job.snapshots.withdraw(id).catch(() => {});
    }
    recipient.release();
    this.recipientConnections.delete(id);
    this.recipients.delete(id);
    if (this.view.incomingDevice === id) {
      this.finishIncoming(false, this.view.requestId);
    }
    if (this.receiving.delete(id)) {
      recipient.view.receiving = false;
      recipient.view.receiveStatus = '接收已中断';
      recipient.view.receiveProgress = recipient.view.receiveProgress?.copy();
      this.refreshLibrary();
    }
    this.scheduleOutgoing();
  }

  dismissExpiredRequest(): void {
    this.view.expiredRequest = '';
    this.publish();
  }

  disconnect(id: number): void {
    const connection = this.recipientConnections.get(id);
    if (connection !== undefined) {
      this.ended(id, connection);
      connection.close();
    }
  }

  remove(id: number): void {
    if (!this.disposed && this.view.canRemove(id) && !this.recipients.has(id)) {
      this.view.devices = this.view.devices.filter((device: RecipientView) => device.id !== id);
      if (this.view.devices.length === 0) this.view.pairing = true;
      this.publish();
    }
  }

  async refreshLibrary(refresh: boolean = false): Promise<void> {
    if (this.disposed) return;
    const scan = ++this.libraryScan;
    this.view.libraryLoading = true;
    this.publish();
    try {
      const result = await this.library.list(refresh);
      if (this.libraryScan === scan) {
        this.view.library = result;
        if (refresh) this.view.libraryRevision++;
        this.view.libraryNotice = this.library.unreadableCount > 0 ?
          `已显示 ${result.length} 张，另有 ${this.library.unreadableCount} 条记录无法读取。请检查存储后重新读取。` : '';
      }
    } catch (_) {
      if (this.libraryScan === scan) {
        this.view.libraryNotice = '无法读取备份库。请检查设备存储后重试。';
      }
    }
    if (this.libraryScan !== scan) return;
    this.view.libraryLoading = false;
    this.publish();
  }

  async exportPhoto(photo: LibraryPhoto): Promise<void> {
    if (this.view.exporting) return;
    this.view.exporting = true;
    this.view.feedbackId = photo.id;
    this.view.libraryFeedback = '正在导出照片…';
    this.publish();
    try {
      if (await this.library.exportPhoto(photo, this.context)) {
        this.view.libraryFeedback = '照片已导出。';
      } else this.view.libraryFeedback = '已取消导出。';
    } catch (_) {
      this.view.libraryFeedback = '无法导出照片，请检查目标位置后重试。';
    }
    this.view.exporting = false;
    this.publish();
  }

  close(): void {
    this.disposed = true;
    this.libraryScan++;
    this.library.close();
    this.view.draft = new PhotoSelection([]);
    this.cancelPairing();
    for (const id of Array.from(this.recipientConnections.keys())) {
      this.disconnect(id);
    }
  }
}
