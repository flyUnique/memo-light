import { abilityAccessCtrl, common, Permissions } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { deviceInfo } from '@kit.BasicServicesKit';
import { randomBytes } from '../network/HostIdentity';
import { JoinError, LanTransport } from '../network/LanTransport';
import { joinLink } from '../network/LinkTransport';
import { openRelayJoin } from '../network/RelayTransport';
import { canHostTls } from '../network/TlsHost';
import { NearbyDiscovery, NearbyDevice, bluetoothTransportAvailable, connectBluetooth, discover,
  nearbyBluetoothAvailable } from '../nearby/NearbyBluetooth';
import { Invitation } from '../protocol/Invitation';
import { NearbyOffer } from '../protocol/NearbyOffer';
import { PairingConnection, joinInvitation, joinNearby } from '../protocol/Pairing';
import type { VerifiedPeer } from '../protocol/Pairing';
import { BackupSession, BatchProgress } from '../protocol/Session';
import type { ReceiveDecision } from '../protocol/Session';
import { ProtocolError } from '../protocol/Wire';
import type { ByteChannel } from '../protocol/Wire';
import { HarmonyPhotoLibrary, LibraryPhoto, selectPhotos } from '../storage/PhotoStorage';
import { BatchSnapshots } from './BatchSnapshots';
import { ChannelSettings, SettingsStore } from './ChannelSettings';
import { ChannelError, ChannelHost, HostedDetails, HostRoute, routeName, sha256 } from './ChannelHost';

const deviceLimit = 8;

@Observed
export class RecipientView {
  readonly id: number;
  readonly route: string;
  readonly connectionKey: number;
  selected: boolean = true;
  connected: boolean = true;
  status: string = '已连接';
  progress?: BatchProgress;
  canRetry: boolean = false;
  outgoing: boolean = false;
  receiving: boolean = false;
  receiveStatus: string = '';
  receiveProgress?: BatchProgress;

  constructor(id: number, route: string, connectionKey: number) {
    this.id = id;
    this.route = route;
    this.connectionKey = connectionKey;
  }
}

export class WorkspaceView {
  devices: RecipientView[] = [];
  pairing: boolean = true;
  connecting: boolean = false;
  confirming: boolean = false;
  invitation?: HostedDetails;
  verification: string = '';
  canHostLan: boolean = false;
  canBluetooth: boolean = false;
  canDiscover: boolean = false;
  nearby: NearbyDevice[] = [];
  finding: boolean = false;
  replacing?: number;
  sending: boolean = false;
  selectedPhotos: number = 0;
  incomingDevice?: number;
  incomingCount?: number;
  receiving: boolean = false;
  notice: string = '';
  library: LibraryPhoto[] = [];
  libraryNotice: string = '';
  libraryFeedback: string = '';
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
  private selection: string[] = [];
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
  private readonly retrySelections = new Map<number, string[]>();
  private disposed: boolean = false;
  private libraryScan: number = 0;
  private picking: boolean = false;

  constructor(context: common.UIAbilityContext, changed: (state: WorkspaceView) => void) {
    this.context = context;
    this.changed = changed;
    this.library = new HarmonyPhotoLibrary(context.filesDir, context.cacheDir);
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
    const state = new WorkspaceView();
    state.devices = this.view.devices.slice();
    state.pairing = this.view.pairing;
    state.connecting = this.view.connecting;
    state.confirming = this.view.confirming;
    state.invitation = this.view.invitation;
    state.verification = this.view.verification;
    state.canHostLan = this.view.canHostLan;
    state.canBluetooth = this.view.canBluetooth;
    state.canDiscover = this.view.canDiscover;
    state.nearby = this.view.nearby.slice();
    state.finding = this.view.finding;
    state.replacing = this.view.replacing;
    state.sending = this.outgoingQueue.length > 0 || this.outgoingActive.size > 0;
    state.selectedPhotos = this.view.selectedPhotos;
    state.incomingDevice = this.view.incomingDevice;
    state.incomingCount = this.view.incomingCount;
    state.receiving = this.receiving.size > 0;
    state.notice = this.view.notice;
    state.library = this.view.library;
    state.libraryNotice = this.view.libraryNotice;
    state.libraryFeedback = this.view.libraryFeedback;
    this.changed(state);
  }

  showNotice(message: string): void {
    this.view.notice = message;
    this.publish();
  }

  beginPairing(replacing?: number): void {
    if (this.canEdit() && this.hosting === undefined && this.recipients.size < deviceLimit) {
      this.view.replacing = replacing;
      this.view.pairing = true;
      this.showNotice('');
    }
  }

  async join(code: string): Promise<void> {
    if (!this.canEdit() || this.hosting !== undefined || this.recipients.size >= deviceLimit) {
      return;
    }
    let invitation: Invitation;
    try {
      invitation = Invitation.parse(code);
    } catch (error) {
      this.showNotice(this.pairingMessage(error as Error));
      return;
    }
    this.stopNearby();
    const attempt = ++this.generation;
    const transport = new LanTransport(this.context);
    this.transport = transport;
    this.view.connecting = true;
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
        verified = await transport.join(invitation.serviceName, invitation.fingerprint, invitation.expiresAt);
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
        this.view.notice = invitation.channel === 'relay' && !(error instanceof ProtocolError) && !(error instanceof JoinError)
          ? '无法连接公网中继，请核对服务地址与邀请有效期。' : this.pairingMessage(error as Error);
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
    if (!this.canEdit() || this.hosting !== undefined || this.recipients.size >= deviceLimit) return;
    if (((route === 'lan' || route === 'tailscale') && !this.view.canHostLan) ||
      (route === 'bluetooth' && !this.view.canBluetooth)) {
      this.showNotice('此操作需要 HarmonyOS 6.0 或更新版本及相应系统能力。');
      return;
    }
    this.stopNearby();
    const attempt = ++this.generation;
    this.view.connecting = true;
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
        this.view.notice = error instanceof ChannelError ? error.message : '无法创建邀请，请检查当前渠道后重试。';
      }
    } finally {
      if (this.generation === attempt) {
        this.view.connecting = false;
        this.publish();
      }
    }
  }

  async findNearby(): Promise<void> {
    if (!this.canEdit() || this.hosting !== undefined || !this.view.canDiscover) return;
    this.stopNearby();
    const attempt = ++this.generation;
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
        this.publish();
      }, (_error: Error) => {
        if (this.generation === attempt) this.showNotice('附近发现已停止，请确认蓝牙已开启后重试。');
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
        this.showNotice(error instanceof ChannelError ? error.message : '无法查找附近设备，请确认已开启蓝牙。');
      }
    }
  }

  async joinNearbyDevice(device: NearbyDevice): Promise<void> {
    const discovery = this.discovery;
    if (!this.canEdit() || this.hosting !== undefined || discovery === undefined || this.recipients.size >= deviceLimit) return;
    const attempt = ++this.generation;
    discovery.stop();
    this.view.finding = false;
    this.view.connecting = true;
    this.showNotice('');
    const transport = new LanTransport(this.context);
    this.transport = transport;
    try {
      const payload = await discovery.readOffer(device);
      if (this.generation !== attempt) return;
      const offer = NearbyOffer.parse(util.TextDecoder.create('utf-8').decodeToString(new Uint8Array(payload)));
      if (device.hint !== undefined && device.hint !== offer.advertisementName) {
        throw new ProtocolError('identity');
      }
      let verified: VerifiedPeer;
      if (offer.psm === 0) {
        verified = await transport.join(offer.serviceName, offer.fingerprint, offer.expiresAt);
      } else {
        if (!this.view.canBluetooth) throw new ChannelError('蓝牙传输需要 HarmonyOS 6.0 或更新版本。');
        const link = await connectBluetooth(device, offer.psm, () => this.generation !== attempt);
        verified = await this.joinExternal(link, offer.fingerprint, offer.expiresAt, attempt);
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
        this.view.notice = this.pairingMessage(error as Error);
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
      const device = new RecipientView(id, this.pendingRoute, this.generation);
      const old = this.view.devices.find((value: RecipientView) => value.id === id);
      if (old !== undefined) {
        device.progress = old.progress;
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
        this.showNotice(this.pairingMessage(error as Error));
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
    this.view.pairing = keepEntry || this.recipients.size === 0;
    if (!keepEntry) this.view.replacing = undefined;
    this.showNotice('');
  }

  private pairingMessage(error: Error): string {
    if (error instanceof ChannelError || error instanceof JoinError) return error.message;
    if (error instanceof ProtocolError) {
      switch (error.code) {
        case 'invalidInvitation': return '无法识别配对码，请重新获取配对码。';
        case 'expiredInvitation': return '配对码已过期，请让对方生成新码。';
        case 'identity': return '设备身份与配对码不匹配，请核对对方设备。';
        case 'version': return '设备版本不兼容，请更新光影拾记。';
      }
    }
    return '无法连接设备，请让两端连接同一个局域网后重试。';
  }

  setRecipientSelected(id: number, selected: boolean): void {
    const recipient = this.recipients.get(id);
    if (recipient !== undefined && recipient.view.selected !== selected && this.canEdit() && !this.view.pairing) {
      recipient.view.selected = selected;
      this.publish();
    }
  }

  async pick(): Promise<void> {
    if (this.picking || !this.canEdit() || this.view.pairing || this.recipients.size === 0) {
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
      this.selection = selection;
      this.view.selectedPhotos = selection.length;
      this.showNotice('');
    } catch (_) {
      this.showNotice('无法打开照片选择器，请重试。');
    } finally {
      this.picking = false;
    }
  }

  private canEdit(): boolean {
    return !this.disposed && this.outgoingActive.size === 0 && this.outgoingQueue.length === 0 &&
      !this.view.connecting && !this.view.confirming && this.view.incomingCount === undefined && this.receiving.size === 0;
  }

  sendSelected(retry?: number): void {
    if (retry !== undefined) {
      const recipient = this.recipients.get(retry);
      const selection = this.retrySelections.get(retry);
      if (!this.disposed && recipient !== undefined && selection !== undefined && recipient.view.canRetry &&
        !recipient.view.outgoing && this.view.incomingDevice !== retry && !this.receiving.has(retry)) {
        this.enqueue([recipient], selection);
      }
      return;
    }
    if (!this.canEdit() || this.view.pairing || this.selection.length === 0) {
      return;
    }
    const targets = Array.from(this.recipients.values()).filter((recipient: Recipient) => recipient.view.selected);
    if (targets.length > 0) {
      this.enqueue(targets, this.selection);
    }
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

  private enqueue(targets: Recipient[], selection: string[]): void {
    const snapshots = new BatchSnapshots(targets.map((recipient: Recipient) => recipient.view.id),
      (index: number, cancelled: () => boolean) => this.library.prepare(selection[index], () => this.disposed || cancelled()),
      (id: number) => targets.some((target: Recipient) => target.view.id === id && target.view.connected));
    for (const target of targets) {
      target.view.status = '等待发送';
      target.view.progress = undefined;
      target.view.canRetry = false;
      target.view.outgoing = true;
      this.retrySelections.set(target.view.id, selection);
      this.outgoingQueue.push({ target: target, count: selection.length, snapshots: snapshots });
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
      if (target.view.connected && !target.view.canRetry) this.retrySelections.delete(id);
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
      target.view.canRetry = result.kind !== 'completed' || (result.progress?.failed ?? 0) > 0;
      if (result.kind === 'declined') {
        target.view.status = '对方已拒绝本批';
      } else if (result.kind === 'busy') {
        target.view.status = '对方正在处理另一批照片';
      } else {
        target.view.status = target.view.canRetry ? '部分照片备份失败' : '备份完成';
      }
    } catch (_) {
      if (target.view.connected) {
        target.view.status = '备份中断';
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
    this.view.incomingDevice = id;
    this.view.incomingCount = count;
    return new Promise<ReceiveDecision>((resolve: (decision: ReceiveDecision) => void) => {
      this.consent = resolve;
      this.publish();
    });
  }

  decideIncoming(accept: boolean): void {
    const decision = this.consent;
    const id = this.view.incomingDevice;
    const count = this.view.incomingCount;
    if (decision === undefined || id === undefined || count === undefined) return;
    const sender = this.recipients.get(id);
    this.consent = undefined;
    this.view.incomingDevice = undefined;
    this.view.incomingCount = undefined;
    if (accept && sender !== undefined) {
      this.receiving.set(id, sender);
      sender.view.receiving = true;
      sender.view.receiveStatus = '正在接收照片';
      sender.view.receiveProgress = new BatchProgress(count);
      decision('accept');
    } else {
      if (sender !== undefined) {
        this.view.notice = `已拒绝设备 ${id} 的接收请求。`;
        if (sender.view.receiveProgress === undefined) sender.view.receiveStatus = '已拒绝本批';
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
      sender.view.receiveStatus = progress.failed > 0 ? '部分照片接收失败' : '接收完成';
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
    recipient.view.selected = false;
    recipient.view.canRetry = recipient.view.canRetry || recipient.view.outgoing;
    recipient.view.status = previousStatus === '备份完成' ? '备份完成 · 已断开连接' : '已断开连接';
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
      this.decideIncoming(false);
    }
    if (this.receiving.delete(id)) {
      recipient.view.receiving = false;
      recipient.view.receiveStatus = '接收已中断';
      recipient.view.receiveProgress = recipient.view.receiveProgress?.copy();
      this.refreshLibrary();
    }
    if (this.recipients.size === 0) {
      this.view.pairing = true;
    }
    this.scheduleOutgoing();
  }

  disconnect(id: number): void {
    const connection = this.recipientConnections.get(id);
    if (connection !== undefined) {
      this.ended(id, connection);
      connection.close();
    }
  }

  remove(id: number): void {
    if (this.canEdit() && this.view.replacing !== id && !this.recipients.has(id)) {
      this.view.devices = this.view.devices.filter((device: RecipientView) => device.id !== id);
      this.retrySelections.delete(id);
      this.publish();
    }
  }

  async refreshLibrary(): Promise<void> {
    const scan = ++this.libraryScan;
    try {
      const result = await this.library.list();
      if (this.libraryScan === scan) {
        this.view.library = result;
        this.view.libraryNotice = '';
      }
    } catch (_) {
      if (this.libraryScan === scan) {
        this.view.libraryNotice = '无法读取备份库。请检查设备存储后重试。';
      }
    }
    this.publish();
  }

  async exportPhoto(photo: LibraryPhoto): Promise<void> {
    this.view.libraryFeedback = '';
    this.publish();
    try {
      if (await this.library.exportPhoto(photo, this.context)) {
        this.view.libraryFeedback = '照片已导出。';
      }
    } catch (_) {
      this.view.libraryFeedback = '无法导出照片，请检查目标位置后重试。';
    }
    this.publish();
  }

  close(): void {
    this.disposed = true;
    this.cancelPairing();
    for (const id of Array.from(this.recipientConnections.keys())) {
      this.disconnect(id);
    }
  }
}
