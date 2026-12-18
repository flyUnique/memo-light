import { ColorMetrics, LengthMetrics } from '@kit.ArkUI';
import { RecipientView } from '../backup/BackupWorkspace';
import { BatchProgress } from '../protocol/Session';

@Component
export struct WorkbenchAction {
  @Prop label: string = '';
  @Prop prominent: boolean = false;
  @Prop available: boolean = true;
  @Prop compact: boolean = false;
  @Prop onArtwork: boolean = false;
  @Prop fullWidth: boolean = false;
  @Prop contextLabel: string = '';
  onPress: () => void = () => {};

  build() {
    Button(this.label)
      .type(ButtonType.Normal)
      .borderRadius(10)
      .backgroundColor(this.onArtwork ? Color.White :
        (this.prominent ? $r('app.color.accent') : $r('app.color.canvas')))
      .fontColor(this.onArtwork ? '#271947' :
        (this.prominent ? $r('app.color.accent_text') : $r('app.color.secondary_action_text')))
      .labelStyle({ maxLines: 3, font: { size: this.compact ? 14 : 16 } })
      .padding({ top: this.compact ? 14 : 12, bottom: this.compact ? 14 : 12,
        left: this.compact ? 8 : 16, right: this.compact ? 8 : 16 })
      .constraintSize({ minWidth: this.fullWidth ? '100%' : 44, maxWidth: '100%', minHeight: 44 })
      .focusBox({ margin: LengthMetrics.vp(2), strokeWidth: LengthMetrics.vp(2),
        strokeColor: ColorMetrics.resourceColor(this.onArtwork ?
          $r('app.color.accent_text') : $r('app.color.secondary_action_text')) })
      .accessibilityText(this.contextLabel.length > 0 ? this.label + '，' + this.contextLabel : this.label)
      .enabled(this.available)
      .onClick(this.onPress);
  }
}

@Component
export struct TransferCounts {
  @ObjectLink device: RecipientView;

  private progress(): BatchProgress {
    return (this.receiving ? this.device.receiveProgress : this.device.progress) ?? new BatchProgress(0);
  }
  @Prop receiving: boolean = false;
  @Prop active: boolean = false;

  private reason(code: string): string {
    switch (code) {
      case 'sourceChanged': return '原件已变化，请重新选择照片。';
      case 'sourceStorage': return '本机无法暂存照片，请检查可用空间后重试。';
      case 'sourceUnavailable': return this.receiving ? '请让发送端检查原件、读取权限和可用空间。' : '请检查读取权限，并下载云端原件。';
      case 'unsupportedFormat': return '照片格式不支持或文件异常，请重新选择完整的 JPEG、HEIC 或 PNG 静态照片。';
      case 'corruptBackup': return '已有备份无法校验，请检查接收端备份库。';
      case 'incompatibleLibrary': return '请在接收端更新光影拾记后重试。';
      case 'storage': return '请检查接收端存储空间和写入权限。';
      case 'integrity': return '照片校验失败，请检查原件后重试。';
      default: return '请检查原件和照片格式后重试。';
    }
  }

  private stage(): string {
    switch (this.progress().stage) {
      case 'preparing': return '正在准备原件';
      case 'checking': return '正在检查已有备份';
      case 'transferring': return this.receiving ? '正在接收当前照片' : '正在发送当前照片';
      case 'finalizing': return this.receiving ? '正在校验保存' : '等待接收端保存';
      default: return '';
    }
  }

  build() {
    Column({ space: 6 }) {
      if (this.progress().stage !== 'idle') {
        Text(this.stage()).fontSize(13).fontColor($r('app.color.ink'));
        if (this.progress().byteCount > 0) {
          Text(`${Math.ceil(this.progress().bytes / 1024)} / ${Math.ceil(this.progress().byteCount / 1024)} KB`)
            .fontSize(12).fontColor($r('app.color.muted'));
          Progress({ value: this.progress().bytes, total: this.progress().byteCount })
            .color($r('app.color.secondary_action_text')).width('100%');
        }
      }
      Progress({ value: this.progress().stored + this.progress().skipped + this.progress().failed, total: this.progress().total })
        .color($r('app.color.secondary_action_text')).width('100%');
      Text(`已处理 ${this.progress().stored + this.progress().skipped + this.progress().failed} / ${this.progress().total}`)
        .fontSize(13).fontColor($r('app.color.ink'));
      Text(`新增 ${this.progress().stored} 张 · 已备份 ${this.progress().skipped} 张 · 失败 ${this.progress().failed} 张`)
        .fontSize(12).fontColor($r('app.color.muted'));
      if (!this.active && this.progress().pending > 0) {
        Text(`未完成 ${this.progress().pending} 张`).fontSize(13).fontColor($r('app.color.ink'));
      }
      if (!this.active && this.progress().skipped === this.progress().total && this.progress().total > 0) {
        Text('接收端已有这批照片的完整副本。').fontSize(13).fontColor($r('app.color.ink'));
      }
      if (!this.active && this.progress().hasFailedIndices) {
        Text('失败照片序号：' + this.progress().failedIndices.map((index: number) => String(index + 1)).join('、'))
          .fontSize(13).fontColor($r('app.color.ink'));
      }
      ForEach(this.progress().failures, (code: string) => {
        Text(this.reason(code)).fontSize(13).fontColor($r('app.color.ink'));
      }, (code: string) => code);
    }.width('100%').alignItems(HorizontalAlign.Start);
  }
}

@Component
export struct LibraryThumbnail {
  @Prop uri: string = '';
  @Prop format: string = '';
  @Prop thumbnailHeight: number = 136;
  @State private visible: boolean = false;
  @State private failed: boolean = false;

  build() {
    Stack() {
      if (this.visible && !this.failed) {
        Image(this.uri)
          .width('100%').height('100%').objectFit(ImageFit.Contain)
          .sourceSize({ width: 360, height: 240 }).autoResize(true).syncLoad(false)
          .onError(() => { this.failed = true; });
      } else {
        Text(this.format).fontColor($r('app.color.muted')).fontSize(13);
      }
    }.width('100%').height(this.thumbnailHeight).borderRadius(8).clip(true)
      .backgroundColor($r('app.color.canvas'))
      .onVisibleAreaChange([0], (_visible: boolean, ratio: number) => { this.visible = ratio > 0; });
  }
}

@Component
export struct SelectedPhotos {
  @Prop @Watch('reset') photos: string[] = [];
  @State private limit: number = 3;

  private reset(): void { this.limit = 3; }

  build() {
    Column({ space: 6 }) {
      Flex({ wrap: FlexWrap.Wrap, space: { main: LengthMetrics.vp(6), cross: LengthMetrics.vp(6) } }) {
        ForEach(this.photos.slice(0, this.limit), (uri: string, index: number) => {
          Column({ space: 2 }) {
            LibraryThumbnail({ uri: uri, format: '无预览', thumbnailHeight: 64 });
            Text(String(index + 1)).fontSize(12).fontColor($r('app.color.muted'));
          }.width(68).accessibilityGroup(true).accessibilityText(`照片 ${index + 1}`);
        }, (uri: string, index: number) => String(index) + uri);
      }.width('100%');
      if (this.photos.length > this.limit) {
        WorkbenchAction({ label: this.limit === 3 ? '查看已选' : '显示更多', compact: true,
          onPress: () => { this.limit += 24; } });
      }
      if (this.limit > 3) {
        WorkbenchAction({ label: '收起照片', compact: true, onPress: () => { this.limit = 3; } });
      }
    }.width('100%').alignItems(HorizontalAlign.Start);
  }
}

@Component
export struct RecipientCard {
  @ObjectLink device: RecipientView;
  @Prop editable: boolean = false;
  @Prop reconnectAvailable: boolean = false;
  @Prop removeAvailable: boolean = false;
  setSelected: (id: number, selected: boolean) => void = () => {};
  retry: (id: number, batchId: number) => void = () => {};
  disconnect: (id: number) => void = () => {};
  reconnect: (id: number) => void = () => {};
  remove: (id: number) => void = () => {};
  openLibrary: () => void = () => {};

  @Prop requestId: number = 0;
  @State private managedRequestId: number = -1;

  private isManagingRequest(): boolean {
    return this.device.reviewing && this.managedRequestId === this.requestId;
  }

  private disconnectAction(): string {
    if (this.device.reviewing || (this.device.outgoing && this.device.progress === undefined)) return '取消等待并断开';
    return this.device.outgoing || this.device.receiving ? '中止并断开' : '断开连接';
  }

  build() {
    Column({ space: 8 }) {
      Flex({ wrap: FlexWrap.Wrap, alignItems: ItemAlign.Center,
        space: { main: LengthMetrics.vp(8), cross: LengthMetrics.vp(8) } }) {
        Row() {
          Row() {
            Checkbox({ name: String(this.device.id), group: 'recipients' })
              .select(this.device.connected && this.device.selected)
              .selectedColor($r('app.color.secondary_action_text'))
              .unselectedColor($r('app.color.muted'))
              .mark({ strokeColor: $r('app.color.canvas') })
              .enabled(this.device.connected && this.editable)
              .accessibilityText(`选择${this.device.label}接收照片`)
              .onChange((selected: boolean) => { this.setSelected(this.device.id, selected); });
          }.width(48);
          Column({ space: 4 }) {
            Text(this.device.label)
              .fontWeight(FontWeight.Medium).fontColor($r('app.color.ink'));
            Text(this.device.reviewing ? '待确认接收' : this.device.status).fontColor($r('app.color.muted')).fontSize(13);
          }.alignItems(HorizontalAlign.Start).constraintSize({ maxWidth: 'calc(100% - 48vp)' });
        }.constraintSize({ maxWidth: '100%' });
        if (this.device.reviewing) {
          WorkbenchAction({ label: this.isManagingRequest() ? '收起操作' : '管理连接',
            contextLabel: this.device.label, compact: true,
            onPress: () => { this.managedRequestId = this.isManagingRequest() ? -1 : this.requestId; } });
        } else if (this.device.connected) {
          WorkbenchAction({ label: this.disconnectAction(),
            contextLabel: this.device.label, compact: true, onPress: () => { this.disconnect(this.device.id); } });
        } else {
          WorkbenchAction({ label: '重新配对', contextLabel: this.device.label, compact: true,
            available: this.reconnectAvailable, onPress: () => { this.reconnect(this.device.id); } });
          WorkbenchAction({ label: '移除设备', contextLabel: this.device.label, compact: true,
            available: this.removeAvailable, onPress: () => { this.remove(this.device.id); } });
        }
      }.width('100%');
      if (this.isManagingRequest()) {
        WorkbenchAction({ label: '取消等待并断开', contextLabel: this.device.label,
          onPress: () => { this.disconnect(this.device.id); } });
      }
      if (this.isManagingRequest() || this.device.outgoing || this.device.receiving) {
        Text('已保存的照片会保留，继续时需重新配对这台设备。').fontSize(13).fontColor($r('app.color.muted'));
      }
      if (this.device.progress !== undefined) {
        Text(this.device.outgoing ? '发送进度' : '发送结果').fontSize(13).fontColor($r('app.color.muted'));
        TransferCounts({ device: this.device, active: this.device.outgoing });
      }
      if (!this.device.outgoing && this.device.batch.length > 0) {
        Text(`原选片 ${this.device.batch.length} 张 · 仅发给${this.device.label}`).fontSize(13).fontColor($r('app.color.ink'));
        SelectedPhotos({ photos: this.device.batch });
        if (this.device.connected && (this.device.canRetry || this.device.replayable)) {
          ForEach([this.device.batchId], (batchId: number) => {
            WorkbenchAction({ label: this.device.canRetry ? '重试这一批' : '重发同一批',
              contextLabel: this.device.label, available: this.device.canResubmit,
              onPress: () => { this.retry(this.device.id, batchId); } });
          }, (batchId: number) => String(batchId));
          if (this.device.replayable && !this.device.selected) {
            Text('请先勾选这台设备再重发。').fontSize(13).fontColor($r('app.color.muted'));
          }
        }
      }
      if (!this.device.reviewing && this.device.receiveStatus.length > 0) {
        Text(this.device.receiveStatus).fontSize(13).fontColor($r('app.color.ink'));
        if (this.device.receiveProgress !== undefined) {
          if (this.device.previousReceipt) {
            Text('上次接收结果').fontSize(13).fontColor($r('app.color.muted'));
          }
          TransferCounts({ device: this.device, receiving: true, active: this.device.receiving });
          if (!this.device.receiving && this.device.receiveProgress.stored + this.device.receiveProgress.skipped > 0) {
            WorkbenchAction({ label: '打开备份库', contextLabel: this.device.label, onPress: this.openLibrary });
          }
        }
      }
    }.width('100%').alignItems(HorizontalAlign.Start);
  }
}
