import { bundleManager, common } from '@kit.AbilityKit';
import { LengthMetrics } from '@kit.ArkUI';
import { webview } from '@kit.ArkWeb';
import pasteboard from '@ohos.pasteboard';
import { BackupWorkspace, RecipientView, WorkspaceView } from '../backup/BackupWorkspace';
import { HostRoute, routeName } from '../backup/ChannelHost';
import { NearbyDevice } from '../nearby/NearbyBluetooth';
import { NfcCancelled, NfcTags } from '../nearby/NfcTags';
import { LibraryThumbnail, RecipientCard, WorkbenchAction } from './BackupComponents';
import { canScanInvitations, scanInvitation } from './CameraScanner';
import { LibraryPhoto } from '../storage/PhotoStorage';
import { SIDE_NAVIGATION_WIDTH, usesWideLayout } from './WindowLayout';

@Entry
@Component
struct Index {
  @State private state: WorkspaceView = new WorkspaceView();
  @State private tab: number = 0;
  @State private wide: boolean = false;
  @State private code: string = '';
  @State private libraryLimit: number = 40;
  @State private preview: LibraryPhoto | undefined = undefined;
  @State private previewVisible: boolean = false;
  @State private routeIndex: number = 0;
  @State private scanning: boolean = false;
  @State private inviteSeconds: number = 0;
  @State private nfcAvailable: boolean = false;
  @State private nfcBusy: boolean = false;
  @State private tailnetDraft: string = '';
  @State private relayHost: string = '';
  @State private relayPort: string = '443';
  @State private relayKey: string = '';
  @State private tailnetStatus: string = '';
  @State private relayStatus: string = '';
  @State private savingTailnet: boolean = false;
  @State private savingRelay: boolean = false;
  @State private loadingSettings: boolean = true;
  @State private tailnetConfigured: boolean = false;
  @State private relayConfigured: boolean = false;
  @State private savedTailnet: string = '';
  @State private savedRelayHost: string = '';
  @State private savedRelayPort: string = '443';
  @StorageLink('memolightForeground') @Watch('foregroundChanged') private foreground: boolean = true;
  private pickerEpoch: number = 0;
  private inviteTimer?: number;
  private context?: common.UIAbilityContext;
  private readonly nfc = new NfcTags();
  private workspace?: BackupWorkspace;
  private readonly workbenchScroll = new Scroller();
  private readonly guide = new webview.WebviewController();

  aboutToAppear(): void {
    const context = getContext(this) as common.UIAbilityContext;
    this.context = context;
    this.workspace = new BackupWorkspace(context, (state: WorkspaceView) => {
      const incoming = state.incomingCount !== undefined && this.state.incomingCount === undefined;
      this.state = state;
      this.updateInviteClock();
      if (incoming && this.tab === 0 && !this.previewVisible) this.workbenchScroll.scrollEdge(Edge.Top);
    });
    this.workspace.load();
    this.nfcAvailable = this.nfc.available();
    this.readSettings();
  }

  aboutToDisappear(): void {
    this.workspace?.close();
    this.nfc.cancel();
    if (this.inviteTimer !== undefined) clearTimeout(this.inviteTimer);
    this.inviteTimer = undefined;
    this.pickerEpoch++;
    this.code = '';
  }

  private updateInviteClock(): void {
    if (this.state.invitation === undefined) {
      if (this.inviteTimer !== undefined) clearTimeout(this.inviteTimer);
      this.inviteTimer = undefined;
      return;
    }
    this.tickInviteClock();
    if (this.inviteTimer === undefined) {
      this.inviteTimer = setTimeout(() => {
        this.inviteTimer = undefined;
        this.updateInviteClock();
      }, 1000);
    }
  }

  private tickInviteClock(): void {
    const invitation = this.state.invitation;
    if (invitation !== undefined) this.inviteSeconds = Math.max(0, Math.ceil(invitation.expiresAt - Date.now() / 1000));
  }

  private showIncoming(): void {
    this.previewVisible = false;
    this.tab = 0;
    this.workbenchScroll.scrollEdge(Edge.Top);
  }

  private async confirmPairing(): Promise<void> {
    if (await this.workspace?.approve()) this.code = '';
  }

  private foregroundChanged(): void {
    if (!this.foreground) {
      this.nfc.cancel();
      this.workspace?.backgrounded();
    } else {
      this.nfcAvailable = this.nfc.available();
    }
  }

  private route(): HostRoute {
    switch (this.routeIndex) {
      case 1: return 'tailscale';
      case 2: return 'relay';
      case 3: return 'bluetooth';
      default: return 'lan';
    }
  }

  private abandonPairing(): void {
    this.pickerEpoch++;
    this.nfc.cancel();
    this.code = '';
    this.workspace?.cancelPairing();
  }

  private async copyInvite(): Promise<void> {
    const code = this.state.invitation?.code;
    if (code === undefined || code.length === 0) return;
    try {
      await pasteboard.getSystemPasteboard().setData(pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, code));
      this.workspace?.showNotice('配对码已复制。');
    } catch (_) {
      this.workspace?.showNotice('无法复制配对码，可以使用另一台设备扫码。');
    }
  }

  private async scan(): Promise<void> {
    const context = this.context;
    if (context === undefined || this.scanning) return;
    const attempt = ++this.pickerEpoch;
    this.scanning = true;
    try {
      const value = await scanInvitation(context);
      if (this.pickerEpoch === attempt && value.length > 0) await this.workspace?.join(value);
    } catch (_) {
      if (this.pickerEpoch === attempt) this.workspace?.showNotice('无法扫码，可以粘贴配对码连接。');
    } finally {
      this.scanning = false;
    }
  }

  private async useNfc(write: boolean): Promise<void> {
    const context = this.context;
    if (context === undefined || this.nfcBusy || !this.nfcAvailable) return;
    this.nfcBusy = true;
    const attempt = ++this.pickerEpoch;
    const element: bundleManager.ElementName = {
      bundleName: context.abilityInfo.bundleName,
      abilityName: context.abilityInfo.name,
      moduleName: context.abilityInfo.moduleName
    };
    this.workspace?.showNotice(write ? '将空白可写标签靠近手机。' : '将光影拾记标签靠近手机。');
    try {
      if (write) {
        await this.nfc.writeTag(element);
        this.workspace?.showNotice('光影拾记标签已准备好。');
      } else {
        await this.nfc.readTag(element);
        if (this.foreground && this.pickerEpoch === attempt) await this.workspace?.findNearby();
      }
    } catch (error) {
      if (this.pickerEpoch === attempt && !(error instanceof NfcCancelled)) {
        this.workspace?.showNotice(write ? '只可写入空白可写标签。请检查标签后重试。'
          : '无法读取光影拾记标签，可以直接查找附近设备。');
      }
    } finally {
      this.nfcBusy = false;
    }
  }

  private nearbyName(device: NearbyDevice, index: number): string {
    const hint = device.hint;
    if (hint === undefined) return `附近设备 ${index + 1}`;
    return `设备 ${hint.substring(2, 8)} · ${hint.endsWith('B') ? '蓝牙' : '局域网'}`;
  }

  private async readSettings(): Promise<void> {
    this.loadingSettings = true;
    try {
      const value = await this.workspace?.settings.load();
      if (value === undefined) return;
      this.savedTailnet = value.tailnet;
      this.savedRelayHost = value.relayHost;
      this.savedRelayPort = String(value.relayPort);
      this.tailnetConfigured = value.tailnet.length > 0;
      this.relayConfigured = value.relayHost.length > 0 && value.hasRelayKey;
      this.restoreTailnet();
      this.restoreRelay();
    } catch (_) {
      this.tailnetStatus = '无法读取设置，请稍后重试。';
      this.relayStatus = '无法读取设置，请稍后重试。';
    } finally {
      this.loadingSettings = false;
    }
  }

  private restoreTailnet(): void {
    this.tailnetDraft = this.savedTailnet;
    this.tailnetStatus = '';
  }

  private restoreRelay(): void {
    this.relayHost = this.savedRelayHost;
    this.relayPort = this.savedRelayPort;
    this.relayKey = '';
    this.relayStatus = this.relayConfigured ? '访问密钥已保存在本机。' : '';
  }

  private dirtyRelay(): boolean {
    return this.relayHost !== this.savedRelayHost || this.relayPort !== this.savedRelayPort ||
      this.relayKey.length > 0;
  }

  private async saveTailnet(): Promise<void> {
    if (this.savingTailnet) return;
    this.savingTailnet = true;
    try {
      const saved = await this.workspace?.settings.saveTailnet(this.tailnetDraft);
      if (saved === undefined) return;
      this.savedTailnet = saved;
      this.restoreTailnet();
      this.tailnetStatus = 'Tailscale 设置已保存。';
      this.tailnetConfigured = true;
    } catch (_) {
      this.tailnetStatus = '请检查本机的 Tailnet 地址或完整 MagicDNS 名称。';
    } finally {
      this.savingTailnet = false;
    }
  }

  private async saveRelay(): Promise<void> {
    if (this.savingRelay) return;
    this.savingRelay = true;
    try {
      const saved = await this.workspace?.settings.saveRelay(this.relayHost, this.relayPort, this.relayKey);
      if (saved === undefined) return;
      this.savedRelayHost = saved.host;
      this.savedRelayPort = String(saved.port);
      this.relayConfigured = true;
      this.restoreRelay();
      this.relayStatus = '公网中继设置已保存。';
    } catch (_) {
      this.relayStatus = '请检查地址、端口和 64 位十六进制访问密钥。';
    } finally {
      this.savingRelay = false;
    }
  }

  private connected(): number {
    return this.state.devices.filter((device: RecipientView) => device.connected).length;
  }

  private canEdit(): boolean {
    return !this.state.connecting && !this.state.confirming && !this.state.sending &&
      this.state.incomingCount === undefined && !this.state.receiving;
  }

  private canSend(): boolean {
    return this.canEdit() && !this.state.pairing && this.state.selectedPhotos > 0 &&
      this.state.devices.some((device: RecipientView) => device.connected && device.selected);
  }

  private canCreate(): boolean {
    if (!this.canEdit() || this.scanning || this.nfcBusy || this.connected() >= 8) return false;
    switch (this.route()) {
      case 'tailscale': return this.state.canHostLan && this.tailnetConfigured;
      case 'relay': return this.relayConfigured;
      case 'bluetooth': return this.state.canBluetooth;
      default: return this.state.canHostLan;
    }
  }

  @Builder
  pairing() {
    Column({ space: 12 }) {
      if (this.state.confirming) {
        Text('确认配对').fontSize(21).fontWeight(FontWeight.Bold).fontColor($r('app.color.ink'));
        if (this.state.verification.length > 0) {
          Text('核对校验码').fontSize(14).fontColor($r('app.color.muted'));
          Text(this.state.verification).fontSize(23).fontWeight(FontWeight.Bold).fontColor($r('app.color.ink'));
        } else {
          Text('请在两端确认，以允许双方发送照片。').fontSize(14).fontColor($r('app.color.muted'));
        }
        WorkbenchAction({ label: this.state.verification.length > 0 ? '核对一致并确认配对' : '确认配对',
          prominent: true, available: !this.state.connecting, onPress: () => { this.confirmPairing(); } });
      } else if (this.state.invitation !== undefined) {
        Text(this.state.invitation.label.length > 0 ? '等待附近设备' : '等待连接')
          .fontSize(21).fontWeight(FontWeight.Bold).fontColor($r('app.color.ink'));
        if (this.state.invitation.label.length > 0) {
          Text(this.state.invitation.label).fontColor($r('app.color.muted'));
        }
        if (this.state.invitation.code.length > 0) {
          QRCode(this.state.invitation.code).width(208).height(208).color(Color.Black).backgroundColor(Color.White);
          WorkbenchAction({ label: '复制配对码', prominent: true, onPress: () => { this.copyInvite(); } });
        }
        Text(`配对邀请剩余 ${this.inviteSeconds} 秒`).fontSize(13).fontColor($r('app.color.muted'));
      } else {
        Text(this.state.replacing !== undefined ? `重新配对设备 ${this.state.replacing}` : '连接设备')
          .fontSize(21).fontWeight(FontWeight.Bold).fontColor($r('app.color.ink'));
        if (canScanInvitations()) {
          WorkbenchAction({ label: this.scanning ? '正在扫码…' : '扫描配对码', prominent: this.code.trim().length === 0,
            available: this.canEdit() && !this.scanning && !this.nfcBusy,
            onPress: () => { this.scan(); } });
        }
        TextInput({ placeholder: '粘贴配对码', text: this.code })
          .maxLength(1024)
          .backgroundColor($r('app.color.canvas'))
          .fontColor($r('app.color.ink'))
          .enabled(!this.state.connecting)
          .onChange((value: string) => { this.code = value; });
        WorkbenchAction({
          label: this.state.connecting ? '正在连接…' : '连接设备',
          prominent: this.code.trim().length > 0,
          available: this.code.trim().length > 0 && this.canEdit() && !this.scanning && !this.nfcBusy && this.connected() < 8,
          onPress: () => { this.workspace?.join(this.code); }
        });
        Divider().color($r('app.color.outline'));
        this.createInvitation();
        this.nearbyActions();
      }
      if (this.connected() > 0 || this.state.connecting || this.state.confirming ||
        this.state.invitation !== undefined || this.state.finding || this.nfcBusy || this.state.nearby.length > 0) {
        WorkbenchAction({ label: '取消配对', onPress: () => { this.abandonPairing(); } });
      }
    }.padding(16).width('100%').alignItems(HorizontalAlign.Start)
      .backgroundColor($r('app.color.panel')).borderRadius(16);
  }

  @Builder
  createInvitation() {
    Column({ space: 8 }) {
      Text('创建配对邀请').fontWeight(FontWeight.Medium).fontColor($r('app.color.ink'));
      Text('接入渠道').fontSize(13).fontColor($r('app.color.muted'));
      Select([{ value: '局域网' }, { value: 'Tailscale' }, { value: '公网中继' }, { value: '蓝牙' }])
        .selected(this.routeIndex)
        .value(routeName(this.route()))
        .enabled(this.canEdit() && !this.scanning && !this.nfcBusy)
        .onSelect((index: number) => { this.routeIndex = index; });
      if ((this.route() === 'lan' || this.route() === 'tailscale') && !this.state.canHostLan) {
        Text('创建此渠道的邀请需要 HarmonyOS 6.0 或更新版本。可以加入其他设备的邀请。')
          .fontSize(13).fontColor($r('app.color.muted'));
      } else if (this.route() === 'tailscale' && !this.tailnetConfigured) {
        Text('尚未配置 Tailscale 地址。').fontSize(13).fontColor($r('app.color.muted'));
      } else if (this.route() === 'relay' && !this.relayConfigured) {
        Text('尚未配置公网中继参数。').fontSize(13).fontColor($r('app.color.muted'));
      } else if (this.route() === 'bluetooth' && !this.state.canBluetooth) {
        Text('蓝牙传输需要 HarmonyOS 6.0 或更新版本及兼容设备。').fontSize(13).fontColor($r('app.color.muted'));
      }
      WorkbenchAction({
        label: this.route() === 'bluetooth' ? '开始蓝牙配对' : '生成配对码',
        prominent: !canScanInvitations() && this.code.trim().length === 0,
        available: this.canCreate(),
        onPress: () => { this.workspace?.host(this.route()); }
      });
      if (this.route() === 'lan' && this.state.canDiscover && this.state.canHostLan) {
        WorkbenchAction({ label: '开启附近配对', available: this.canCreate(),
          onPress: () => { this.workspace?.host('lan', true); } });
      }
    }.width('100%').alignItems(HorizontalAlign.Start);
  }

  @Builder
  nearbyActions() {
    Column({ space: 8 }) {
      if (this.state.canDiscover) {
        WorkbenchAction({ label: this.state.finding ? '正在查找附近设备…' : '查找附近设备',
          available: this.canEdit() && !this.scanning && !this.nfcBusy && !this.state.finding,
          onPress: () => { this.workspace?.findNearby(); } });
        ForEach(this.state.nearby, (device: NearbyDevice, index: number) => {
          WorkbenchAction({ label: this.nearbyName(device, index), available: this.canEdit() && !this.nfcBusy,
            onPress: () => { this.workspace?.joinNearbyDevice(device); } });
        }, (device: NearbyDevice) => device.id + (device.hint ?? ''));
      }
      if (this.nfcAvailable) {
        WorkbenchAction({ label: '读取 NFC 标签', available: this.canEdit() && this.state.canDiscover &&
          !this.scanning && !this.nfcBusy, onPress: () => { this.useNfc(false); } });
        WorkbenchAction({ label: '写入 NFC 标签', available: this.canEdit() && !this.scanning && !this.nfcBusy,
          onPress: () => { this.useNfc(true); } });
      }
    }.width('100%').alignItems(HorizontalAlign.Start);
  }

  @Builder
  incoming() {
    Column({ space: 12 }) {
      if (this.state.incomingCount !== undefined) {
        Text(`确认接收 ${this.state.incomingCount} 张照片`)
          .fontSize(19).fontWeight(FontWeight.Bold).fontColor($r('app.color.ink'));
        Text(`这批照片来自设备 ${this.state.incomingDevice}，接收后将保存到本机备份库。`)
          .fontSize(14).fontColor($r('app.color.muted'));
        Flex({ wrap: FlexWrap.Wrap, space: { main: LengthMetrics.vp(8), cross: LengthMetrics.vp(8) } }) {
          WorkbenchAction({ label: '确认接收', prominent: true, onPress: () => { this.workspace?.decideIncoming(true); } });
          WorkbenchAction({ label: '拒绝本批', onPress: () => { this.workspace?.decideIncoming(false); } });
        }.width('100%');
      }
    }.padding(16).width('100%').alignItems(HorizontalAlign.Start)
      .backgroundColor($r('app.color.panel')).borderRadius(16);
  }

  @Builder
  incomingReminder() {
    Flex({ wrap: FlexWrap.Wrap, alignItems: ItemAlign.Center, justifyContent: FlexAlign.SpaceBetween,
      space: { main: LengthMetrics.vp(8), cross: LengthMetrics.vp(4) } }) {
      Text(`设备 ${this.state.incomingDevice} 请求发送照片`).fontColor($r('app.color.ink')).fontSize(14);
      WorkbenchAction({ label: '查看接收请求', compact: true, onPress: () => { this.showIncoming(); } });
    }.padding(8).width('100%').backgroundColor($r('app.color.panel')).borderRadius(12);
  }

  @Builder
  devices() {
    Column({ space: 8 }) {
      Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.SpaceBetween, alignItems: ItemAlign.Center,
        space: { main: LengthMetrics.vp(8), cross: LengthMetrics.vp(8) } }) {
        Text('已配对设备').fontSize(19).fontWeight(FontWeight.Bold).fontColor($r('app.color.ink'));
        if (!this.state.pairing) {
          WorkbenchAction({ label: '添加设备', compact: true, available: this.canEdit() && this.connected() < 8,
            onPress: () => { this.workspace?.beginPairing(); } });
        }
      }.width('100%');
      ForEach(this.state.devices, (device: RecipientView) => {
        Divider().color($r('app.color.outline'));
        RecipientCard({
          device: device,
          editable: this.canEdit() && !this.state.pairing,
          reconnectAvailable: this.canEdit() && this.connected() < 8,
          retryAvailable: this.state.incomingDevice !== device.id && !device.receiving && !device.outgoing,
          removeAvailable: this.canEdit() && this.state.replacing !== device.id,
          setSelected: (id: number, selected: boolean) => { this.workspace?.setRecipientSelected(id, selected); },
          retry: (id: number) => { this.workspace?.sendSelected(id); },
          disconnect: (id: number) => { this.workspace?.disconnect(id); },
          reconnect: (id: number) => { this.workspace?.beginPairing(id); },
          remove: (id: number) => { this.workspace?.remove(id); },
          openLibrary: () => { this.tab = 1; }
        });
      }, (device: RecipientView) => String(device.id) + '-' + String(device.connectionKey));
    }.padding(16).width('100%').alignItems(HorizontalAlign.Start)
      .backgroundColor($r('app.color.panel')).borderRadius(16);
  }

  @Builder
  selection() {
    Column({ space: 12 }) {
      Text(this.state.selectedPhotos > 0 ? `已选 ${this.state.selectedPhotos} 张照片` : '选择要备份的照片')
        .fontSize(19).fontWeight(FontWeight.Bold).fontColor($r('app.color.ink'));
      Flex({ wrap: FlexWrap.Wrap, space: { main: LengthMetrics.vp(8), cross: LengthMetrics.vp(8) } }) {
        if (this.state.selectedPhotos > 0) {
          WorkbenchAction({ label: '发送照片', prominent: true, available: this.canSend(),
            onPress: () => { this.workspace?.sendSelected(); } });
        }
        WorkbenchAction({ label: this.state.selectedPhotos > 0 ? '重新选择' : '选择照片',
          prominent: this.state.selectedPhotos === 0, available: this.canEdit() && !this.state.pairing,
          onPress: () => { this.workspace?.pick(); } });
      }.width('100%');
    }.padding(16).width('100%').alignItems(HorizontalAlign.Start)
      .backgroundColor($r('app.color.panel')).borderRadius(16);
  }

  @Builder
  workbench() {
    Scroll(this.workbenchScroll) {
      Column({ space: 14 }) {
        Text('备份').fontSize(29).fontWeight(FontWeight.Bold).fontColor($r('app.color.ink'));
        if (this.state.notice.length > 0) {
          Text(this.state.notice)
            .fontSize(14).fontColor($r('app.color.ink')).padding(12)
            .width('100%').backgroundColor($r('app.color.panel')).borderRadius(12);
        }
        if (this.state.incomingCount !== undefined) {
          this.incoming();
        }
        if (this.state.pairing) {
          this.pairing();
        }
        if (this.state.devices.length > 0) {
          this.devices();
        }
        if (this.connected() > 0) {
          this.selection();
        }
      }.width('100%').padding(16).alignItems(HorizontalAlign.Start);
    }.width('100%').height('100%').align(Alignment.Top);
  }

  @Builder
  libraryPage() {
    Scroll() {
      Column({ space: 12 }) {
        Text('备份库').fontSize(29).fontWeight(FontWeight.Bold).fontColor($r('app.color.ink'));
        if (this.state.libraryFeedback.length > 0) {
          Text(this.state.libraryFeedback).fontColor($r('app.color.ink'));
        }
        if (this.state.libraryNotice.length > 0) {
          Text(this.state.libraryNotice).fontColor($r('app.color.ink'));
          WorkbenchAction({ label: '重新载入', prominent: false, available: true, onPress: () => { this.workspace?.refreshLibrary(); } });
        } else if (this.state.library.length === 0) {
          Text('完成备份后，收到的照片会显示在这里。').fontColor($r('app.color.muted'));
        }
        if (this.state.library.length > 0) {
          GridRow({ columns: this.wide ? 2 : 1, gutter: 12 }) {
            ForEach(this.state.library.slice(0, this.libraryLimit), (photo: LibraryPhoto) => {
              GridCol() {
                Column({ space: 6 }) {
                  LibraryThumbnail({ uri: photo.uri, format: photo.fileExtension === 'jpg' ? 'JPEG' :
                    photo.fileExtension.toUpperCase() });
                  Text(photo.displayName).fontWeight(FontWeight.Medium).fontColor($r('app.color.ink'));
                  Text(`${Math.ceil(photo.byteCount / 1024)} KB`).fontSize(12).fontColor($r('app.color.muted'));
                  WorkbenchAction({ label: '预览照片', prominent: false, available: true, onPress: () => {
                    this.preview = photo;
                    this.previewVisible = true;
                  } });
                  WorkbenchAction({ label: '导出照片', prominent: false, available: true,
                    onPress: () => { this.workspace?.exportPhoto(photo); } });
                }.padding(12).width('100%').alignItems(HorizontalAlign.Start)
                  .backgroundColor($r('app.color.panel')).borderRadius(12);
              }
            }, (photo: LibraryPhoto) => photo.id);
          }.width('100%');
          if (this.libraryLimit < this.state.library.length) {
            WorkbenchAction({ label: '显示更多', prominent: false, available: true, onPress: () => { this.libraryLimit += 40; } });
          }
        }
      }.width('100%').padding(16).alignItems(HorizontalAlign.Start);
    }.width('100%').height('100%').align(Alignment.Top);
  }

  @Builder
  previewSheet() {
    Column({ space: 12 }) {
      if (this.state.incomingCount !== undefined) {
        this.incomingReminder();
      }
      if (this.preview !== undefined) {
        Text(this.preview.displayName).fontWeight(FontWeight.Medium).fontColor($r('app.color.ink'));
        Image(this.preview.uri).width('100%').layoutWeight(1).objectFit(ImageFit.Contain);
      }
      WorkbenchAction({ label: '关闭', prominent: false, available: true, onPress: () => {
        this.previewVisible = false;
        this.preview = undefined;
      } });
    }.padding(16).backgroundColor($r('app.color.canvas'));
  }

  @Builder
  settingsPage() {
    Scroll() {
      Column({ space: 14 }) {
        Text('设置').fontSize(29).fontWeight(FontWeight.Bold).fontColor($r('app.color.ink'));
        Column({ space: 8 }) {
          Text('Tailscale').fontSize(19).fontWeight(FontWeight.Bold).fontColor($r('app.color.ink'));
          Text('本机的 Tailscale 地址').fontSize(13).fontColor($r('app.color.muted'));
          TextInput({ placeholder: '100.x.x.x 或 device.example.ts.net', text: this.tailnetDraft })
            .maxLength(255).enabled(!this.loadingSettings && !this.savingTailnet)
            .onChange((value: string) => { this.tailnetDraft = value; this.tailnetStatus = ''; });
          Flex({ wrap: FlexWrap.Wrap }) {
            WorkbenchAction({ label: '保存 Tailscale', prominent: true, available: !this.loadingSettings &&
              !this.savingTailnet && this.tailnetDraft.trim().length > 0 && this.tailnetDraft !== this.savedTailnet,
              onPress: () => { this.saveTailnet(); } }).margin({ right: 8 });
            WorkbenchAction({ label: '放弃修改', available: !this.loadingSettings &&
              !this.savingTailnet && this.tailnetDraft !== this.savedTailnet, onPress: () => { this.restoreTailnet(); } });
          }.width('100%');
          if (this.tailnetStatus.length > 0) {
            Text(this.tailnetStatus).fontSize(13).fontColor($r('app.color.muted'));
          }
        }.padding(16).width('100%').alignItems(HorizontalAlign.Start)
          .backgroundColor($r('app.color.panel')).borderRadius(16);
        Column({ space: 8 }) {
          Text('公网中继').fontSize(19).fontWeight(FontWeight.Bold).fontColor($r('app.color.ink'));
          Text('中继服务器').fontSize(13).fontColor($r('app.color.muted'));
          TextInput({ placeholder: 'relay.example.com', text: this.relayHost }).maxLength(255)
            .enabled(!this.loadingSettings && !this.savingRelay)
            .onChange((value: string) => { this.relayHost = value; this.relayStatus = ''; });
          Text('TLS 端口').fontSize(13).fontColor($r('app.color.muted'));
          TextInput({ text: this.relayPort }).type(InputType.Number).maxLength(5).constraintSize({ maxWidth: 112 })
            .enabled(!this.loadingSettings && !this.savingRelay)
            .onChange((value: string) => { this.relayPort = value; this.relayStatus = ''; });
          Text('中继访问密钥').fontSize(13).fontColor($r('app.color.muted'));
          TextInput({ placeholder: '管理员提供的 64 位十六进制密钥', text: this.relayKey })
            .type(InputType.Password).maxLength(64).enabled(!this.loadingSettings && !this.savingRelay)
            .onChange((value: string) => { this.relayKey = value; this.relayStatus = ''; });
          Flex({ wrap: FlexWrap.Wrap }) {
            WorkbenchAction({ label: '保存公网中继', prominent: true, available: !this.loadingSettings &&
              !this.savingRelay && this.relayHost.trim().length > 0 && this.dirtyRelay(),
              onPress: () => { this.saveRelay(); } }).margin({ right: 8 });
            WorkbenchAction({ label: '放弃修改', available: !this.loadingSettings &&
              !this.savingRelay && this.dirtyRelay(), onPress: () => { this.restoreRelay(); } });
          }.width('100%');
          if (this.relayStatus.length > 0) {
            Text(this.relayStatus).fontSize(13).fontColor($r('app.color.muted'));
          }
        }.padding(16).width('100%').alignItems(HorizontalAlign.Start)
          .backgroundColor($r('app.color.panel')).borderRadius(16);
      }.width('100%').padding(16).alignItems(HorizontalAlign.Start);
    }.width('100%').height('100%').align(Alignment.Top);
  }

  build() {
    Column() {
      Row() {
        Text('光影拾记').fontSize(17).fontWeight(FontWeight.Bold).fontColor($r('app.color.ink'));
      }.padding({ left: 16, right: 16, top: 12, bottom: 6 }).width('100%');
      if (this.tab !== 0 && !this.previewVisible && this.state.incomingCount !== undefined) {
        Column() { this.incomingReminder(); }.width('100%').padding({ left: 16, right: 16, bottom: 4 });
      }
      Tabs({ barPosition: this.wide ? BarPosition.Start : BarPosition.End, index: this.tab }) {
        TabContent() { this.workbench(); }.tabBar('备份');
        TabContent() { this.libraryPage(); }.tabBar('备份库');
        TabContent() { this.settingsPage(); }.tabBar('设置');
        TabContent() {
          Web({ src: $rawfile('UserGuide/user-guide.html'), controller: this.guide })
            .javaScriptAccess(false);
        }.tabBar('使用指南');
      }.layoutWeight(1).width('100%')
        .vertical(this.wide)
        .barMode(this.wide ? BarMode.Scrollable : BarMode.Fixed)
        .barWidth(this.wide ? SIDE_NAVIGATION_WIDTH : '100%')
        .barBackgroundColor($r('app.color.panel'))
        .onChange((index: number) => {
          this.tab = index;
          if (index === 1) {
            this.workspace?.refreshLibrary();
          }
        });
    }.width('100%').height('100%').backgroundColor($r('app.color.canvas'))
      .onSizeChange((_: SizeOptions, viewport: SizeOptions) => {
        const wide = usesWideLayout(Number(viewport.width), Number(viewport.height));
        if (wide !== this.wide) this.wide = wide;
      })
      .bindSheet(this.previewVisible, this.previewSheet(), { onDisappear: () => {
        this.previewVisible = false;
        this.preview = undefined;
      } });
  }
}
