import { ColorMetrics, LengthMetrics } from '@kit.ArkUI';
import { RecipientView } from '../backup/BackupWorkspace';
import { BatchProgress } from '../protocol/Session';

@Component
export struct WorkbenchAction {
  @Prop label: string = '';
  @Prop prominent: boolean = false;
  @Prop available: boolean = true;
  onPress: () => void = () => {};

  build() {
    Button(this.label)
      .type(ButtonType.Normal)
      .borderRadius(10)
      .backgroundColor(this.prominent ? $r('app.color.accent') : $r('app.color.canvas'))
      .fontColor(this.prominent ? $r('app.color.accent_text') : $r('app.color.secondary_action_text'))
      .constraintSize({ minHeight: 44 })
      .focusBox({ margin: LengthMetrics.vp(2), strokeWidth: LengthMetrics.vp(2),
        strokeColor: ColorMetrics.resourceColor($r('app.color.secondary_action_text')) })
      .enabled(this.available)
      .onClick(this.onPress);
  }
}

@Component
export struct TransferCounts {
  @Prop progress: BatchProgress = new BatchProgress(0);
  @Prop receiving: boolean = false;

  private stage(): string {
    switch (this.progress.stage) {
      case 'preparing': return '正在准备原件';
      case 'checking': return '正在检查已有备份';
      case 'transferring': return this.receiving ? '正在接收当前照片' : '正在发送当前照片';
      case 'finalizing': return this.receiving ? '正在校验保存' : '等待接收端保存';
      default: return '';
    }
  }

  build() {
    Column({ space: 6 }) {
      if (this.progress.stage !== 'idle') {
        Text(this.stage()).fontSize(13).fontColor($r('app.color.ink'));
        if (this.progress.byteCount > 0) {
          Text(`${Math.ceil(this.progress.bytes / 1024)} / ${Math.ceil(this.progress.byteCount / 1024)} KB`)
            .fontSize(12).fontColor($r('app.color.muted'));
          Progress({ value: this.progress.bytes, total: this.progress.byteCount })
            .color($r('app.color.accent')).width('100%');
        }
      }
      Progress({ value: this.progress.stored + this.progress.skipped + this.progress.failed, total: this.progress.total })
        .color($r('app.color.accent')).width('100%');
      Text(`已处理 ${this.progress.stored + this.progress.skipped + this.progress.failed} / ${this.progress.total}`)
        .fontSize(13).fontColor($r('app.color.ink'));
      Text(`新增 ${this.progress.stored} 张 · 已备份 ${this.progress.skipped} 张 · 失败 ${this.progress.failed} 张`)
        .fontSize(12).fontColor($r('app.color.muted'));
    }.width('100%').alignItems(HorizontalAlign.Start);
  }
}

@Component
export struct RecipientCard {
  @ObjectLink device: RecipientView;
  @Prop editable: boolean = false;
  @Prop reconnectAvailable: boolean = false;
  @Prop retryAvailable: boolean = false;
  @Prop removeAvailable: boolean = false;
  setSelected: (id: number, selected: boolean) => void = () => {};
  retry: (id: number) => void = () => {};
  disconnect: (id: number) => void = () => {};
  reconnect: (id: number) => void = () => {};
  remove: (id: number) => void = () => {};

  build() {
    Column({ space: 8 }) {
      Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.SpaceBetween, alignItems: ItemAlign.Center,
        space: { main: LengthMetrics.vp(8), cross: LengthMetrics.vp(8) } }) {
        Row({ space: 8 }) {
          Checkbox({ name: String(this.device.id), group: 'recipients' })
            .select(this.device.connected && this.device.selected)
            .selectedColor($r('app.color.accent'))
            .enabled(this.device.connected && this.editable)
            .accessibilityText(`选择设备 ${this.device.id} 接收照片`)
            .onChange((selected: boolean) => { this.setSelected(this.device.id, selected); });
          Column({ space: 4 }) {
            Text(`设备 ${this.device.id} · ${this.device.route}`)
              .fontWeight(FontWeight.Medium).fontColor($r('app.color.ink'));
            Text(this.device.status).fontColor($r('app.color.muted')).fontSize(13);
          }.alignItems(HorizontalAlign.Start).flexShrink(1);
        }
        if (this.device.connected) {
          WorkbenchAction({ label: '断开连接', onPress: () => { this.disconnect(this.device.id); } });
        }
      }.width('100%');
      if (this.device.progress !== undefined) {
        TransferCounts({ progress: this.device.progress });
      }
      if (this.device.connected) {
        if (this.device.canRetry && this.retryAvailable) {
          WorkbenchAction({ label: '重试这一批', available: this.editable,
            onPress: () => { this.retry(this.device.id); } });
        }
      } else {
        Flex({ wrap: FlexWrap.Wrap, space: { main: LengthMetrics.vp(8), cross: LengthMetrics.vp(8) } }) {
          WorkbenchAction({ label: '重新配对', available: this.reconnectAvailable,
            onPress: () => { this.reconnect(this.device.id); } });
          WorkbenchAction({ label: '移除设备', available: this.removeAvailable,
            onPress: () => { this.remove(this.device.id); } });
        }.width('100%');
      }
    }.padding({ top: 6, bottom: 6 }).width('100%').alignItems(HorizontalAlign.Start);
  }
}
