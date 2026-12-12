# 光影拾记交互与流程审查

2026-12-12 · 基线 `d10d555` · Mac、iPhone／iPad、Android、鸿蒙、Windows、Ubuntu 与浏览器原型

> 下文保留改动前的现象、截图和基线行号。当前实现、复测结果和待真机验收项见[交互优化与跨端复验](2026-12-12-interaction-fixes.md)。

**建议先修「重发同一批」可能发送另一张照片的问题。** 用两张等数量、不同内容的样片做本机回环，设备行重试送达了湖景，紧接着执行结果卡的重发动作，接收库却新增了海岸。两次请求都只有 1 张，接收方也无法靠张数识别差异。双方配对和逐批授权仍然生效。

[体验优化建议，两种可操作的样张场景](2026-12-12-ux/flow.html) · [查看当前交互原型](../../Prototype/index.html) · [核对项目验收要求](../design-guidelines.md#界面一致性验收)

### 决策摘要

| 顺序 | 用户需要确定的事 | 发现 | 证据 |
| --- | --- | --- | --- |
| P0 · 01 | 重发的还是刚才那张吗？ | Apple 结果卡可能把新草稿当成旧批次重发 | Swift 模型与真实 TLS 回环，接收文件摘要比对 |
| P1 · 02 | 勾选的设备都会收到请求吗？ | Windows／Ubuntu 与原型可静默排除正在收发的对端 | 原型复现，桌面代码与测试定义 |
| P1 · 03 | 我还有多久决定？ | 来件有 90 秒期限，部分页面滚动后看不到入口，到期断开 | Swift 回环计时，跨端代码 |
| P1 · 04 | 这次连回了哪台设备？ | Apple 两个重连入口产生不同设备行，多台同渠道设备难核对 | Swift 回环对照，跨端代码 |
| P1 · 05 | 是否真的保住了照片？ | 全批失败仍可能显示「部分」或「接收完成」 | 原生呈现代码，Swift 全失败计数用例 |
| P1 · 06 | 备份库真的是空的吗？ | 部分不可读记录被静默略过，可能显示普通空库 | Android、鸿蒙、桌面代码 |
| P2 · 07–12 | 能否独立完成操作和恢复？ | 授权范围、历史结果、草稿、网络报错、导出反馈、断开代价 | 原生代码和指南对照 |
| 原型 · W1–W2 | 演示能代表真实体验吗？ | 发送焦点被遮挡，部分操作与原生含义不同 | Chrome 实操、截图及代码 |

P0 建议列为发布阻断项，涉及用户未打算发送的内容。P1 影响备份范围、结果判断或连接恢复，建议在下一轮发布前解决。P2 有替代路径，适合按流程一起修。W 项单列，不能据此判断真机也有相同问题。工作量「小」指局部文案或呈现，「中」涉及状态与视图协作，「大」涉及多端数据流或协议决策。排序依据是后果、可发现性与可恢复性，未假设发生率。

### 值得保留的设计

- **首次建立连接无需准备接收库。** 延后到实际接收时授权目录，也让只发送的用户少做一步。继续让配对确认和逐批接收各自独立。
- **单台失败不拖累其他设备。** 同一次配对可反向发送，单台拒收可以单独重试。既有回环用例验证了这一点。保留每台设备自己的反馈和授权，避免新增全局确认弹窗。
- **已传完与已保存分开表达。** 继续显示「等待接收端保存」，按回执增加已处理张数。模拟确认丢失后重新配对重试，原型显示新增 0、已备份 1、未完成 0，符合接收库的去重预期。
- **现有布局可以延续。** Mac 创建、加入分组清楚。工作台卡片上下铺满，常规和紧凑窗口切换配对阶段时边线稳定。优先修正操作对象、状态与可达性，保留现有品牌、导航和主次色。

## 01　重发动作必须对应结果卡里的照片

**P0 · Mac、iPhone／iPad 共用逻辑 · 中**　已验证模型方法和接收内容，按钮绑定经源码核对。

| 操作 | 期望 | 本次观察 |
| --- | --- | --- |
| 选 A 湖景，对方拒收。改选 B 海岸，每批都只有 1 张 | 新草稿与旧结果各自可辨 | 两份选片分别留在模型中 |
| 点原设备行「重试这一批」，对方同意 | 接收 A | 接收库 1 张，摘要匹配 A |
| 点这次结果的「重发同一批」，对方再次同意 | 仍发 A，新增 0、已备份 1，B 留在草稿 | 新增 1、已备份 0，库内共 2 张，新增文件摘要匹配 B |

[重新选择](../../Apps/Backup/BackupModel.swift#L406)修改当前选片。[逐设备重试](../../Apps/Backup/BackupModel.swift#L728)从原设备取上一批。[结果卡的两处重发](../../Apps/Presentation/BackupBatchView.swift#L41)却都调用读取当前选片的 `send()`。这一组合会让界面承诺与实际传出内容不同。

**建议。** 结果卡只持有该设备该批的选片引用和结果。卡上展示上一批的首张缩略图、张数和设备，允许就地核对。当前草稿独立保留，只有「发送照片」提交草稿。原件不可用时说明原因，让用户重新选择。仅在当前会话内持有必要标识，按需准备文件，避免长期保留原件快照。

**相关差异。** [鸿蒙重新选择](../../harmonyos/entry/src/main/ets/backup/BackupWorkspace.ets#L543)后，[设备行重试](../../harmonyos/entry/src/main/ets/backup/BackupWorkspace.ets#L563)仍取 A。这个动作本身合理，但[拒收行](../../harmonyos/entry/src/main/ets/pages/BackupComponents.ets#L133)缺少可辨识的旧选片摘要。[Android](../../android/app/src/main/kotlin/com/memolight/android/backup/BackupViewModel.kt#L557) 和[桌面](../../desktop/src/main/kotlin/com/memolight/desktop/DesktopWorkspace.kt#L327)重选反而清掉旧发送结果。统一规则应让旧动作能明确追溯到旧批，无法保持授权或来源时说明重选原因。

**验收。** 分别使用等张数不同内容、不同张数、原件已不可用三组输入。比较接收端文件摘要与去重计数。重试和重发期间草稿 B 保持原样，其他设备的成功记录不变。新草稿只能由用户另行发起。

## 02　勾选列表、发送摘要和实际请求必须相符

**P1 · Windows、Ubuntu、原型 · 中**

勾选设备 1 和 2，设备 1 同时向本机发来请求。在原型继续点「发送照片」，两行仍显示已勾选，只有设备 2 进入「等待接收端确认」。页面的辅助技术状态报出已提交 1 台，发送前没有告知少发了谁。[查看提交后截图](2026-12-12-ux/submitted-multi.png)

桌面[选择框](../../desktop/src/main/kotlin/com/memolight/desktop/WorkbenchPage.kt#L125)仍可勾选正在接收或有来件的设备，[实际发送集合](../../desktop/src/main/kotlin/com/memolight/desktop/WorkspaceState.kt#L74)排除它，只要还有一台可发，按钮就可用。[原型](../../Prototype/index.html#L1214)也会过滤反向批次。[Android](../../android/app/src/main/kotlin/com/memolight/android/backup/BackupViewModel.kt#L120)要求已勾选目标均空闲，Apple 和鸿蒙在处理来件时对新批次限制更宽泛。

**建议。** 发送卡紧邻按钮显示「已选 6 张 · 发给 2 台设备」，可展开核对标识与渠道。已勾选的连接正在处理反向批次时，把阻塞原因写在卡上，例如「设备 1 正在接收照片。可等它空闲，或取消勾选后只发给设备 2。」保留原勾选，用户明确更改目标后再提交。若只是窗口并发已满，仍按现有规则排队，逐行显示「等待发送」。不要把两种情形混为一谈。

**验收。** A 有来件、B 空闲且两台勾选时，不得静默只发 B。用户取消勾选 A 后可发 B。提交时设备状态刚好变化，需明确标出未提交原因。满额时单台重试可排队，已完成设备不重复收到请求。

## 03　接收决定有时限，入口应始终可见

**P1 · 全原生端 · 提醒与恢复为中，调整期限策略为大**

未选接收目录时收到一张照片的请求，保持不操作。Swift 回环从模型显示来件到检测断开约 **90.10 秒**，双方都显示「连接已结束。可以重新配对后重试。」发送端还保留 1 张选片。这里测的是等待决定，未操作真实系统目录面板。

[Swift](../../Sources/BackupLAN/Session/LANSession.swift#L207) 的[时限](../../Sources/BackupLAN/Transport/LANWire.swift#L14)、[Kotlin](../../android/protocol/src/main/kotlin/com/memolight/protocol/BackupSession.kt#L308) 和[鸿蒙](../../harmonyos/entry/src/main/ets/protocol/Session.ts#L432)都规定接收决定约 90 秒超时。它和 120 秒邀请有效期分别计时。[接收卡](../../Apps/Presentation/BackupBatchView.swift#L106)及[指南](../user-guide.md#L166)均未说明这个期限。

| 位置 | 可见性风险与可复用做法 |
| --- | --- |
| Apple 工作台、设置、备份库 | [页头在滚动容器内](../../Apps/Presentation/BackupView.swift#L240)。浏览长列表时来件入口可能留在屏幕上方。指南及 [iOS 选片页](../../Apps/Presentation/PhotoSelectionView.swift#L27)已有独立提示区。 |
| Windows／Ubuntu、鸿蒙 | [桌面跨页横幅](../../desktop/src/main/kotlin/com/memolight/desktop/Main.kt#L204)和[鸿蒙跨页横幅](../../harmonyos/entry/src/main/ets/pages/Index.ets#L615)不覆盖已在工作台且滚离顶部的情形。鸿蒙预览展开时也隐藏提醒。 |
| Android | [已检查是否滚离顶部](../../android/app/src/main/kotlin/com/memolight/android/ui/MemolightApp.kt#L119)，可以借用这种按可见性补充入口的方式。来件本身仍缺少剩余时间。 |

**建议。** 确认卡不在视野内时，在当前页保留一条不抢焦点的「设备 2 请求发送 6 张 · 剩余 1 分 12 秒　查看接收请求」。点击才定位到确认卡。首次授权目录后仍需「确认接收」。临期仅提醒一次，避免逐秒朗读。接收端能判断超时时明确说明「未在规定时间内确认，本次连接已结束。请重新配对。」发送端无法区分断线原因时只陈述已知事实。若要允许延时或仅让请求失效，需另评估双方时限、兼容性和并发占用。

**验收。** 在库中段、设置底部、指南、选片和八台设备的工作台底部触发来件。原编辑内容、焦点与滚动位置不变。点提示可达确认与拒收，过期后旧按钮不可操作，其他连接和既有结果不受影响。

## 04　重新配对与连接另一台设备要分开

**P1 · Apple 回环，其他端为标识走查 · 中**

最后一台在等待接收时断开。对两条路径都建立新的测试连接并完成双方确认。由[上方通用配对卡](../../Apps/Presentation/BackupView.swift#L377)进入的模型路径产生两行，离线「设备 1」保留未完成 1 张，在线「设备 2」默认勾选。由[原设备行重新配对](../../Apps/Presentation/BackupDevicesView.swift#L160)进入则只有「设备 1」，保留未完成 1 张。两条路径均保留草稿。上方主卡可能同样写着[「重新连接设备」](../../Apps/Presentation/BackupPairingView.swift#L135)，只有设备行动作[指定原行](../../Apps/Backup/BackupModel.swift#L740)。

[Apple](../../Apps/Backup/BackupModel.swift#L628)、[Android](../../android/app/src/main/kotlin/com/memolight/android/backup/BackupViewModel.kt#L476)、[鸿蒙](../../harmonyos/entry/src/main/ets/backup/BackupWorkspace.ets#L451)均使用本机序号。设备序号用于整理本机列表，不能证明对方就是此前的实物。当前握手也[没有设备类型字段](../architecture.md#配对与批次生命周期)。

**建议。** 只剩一个中断任务时，主卡明确「重新配对 设备 1 · 未完成 1 张」，复用行内恢复逻辑，另提供「连接其他设备」。多条中断时让用户在对应行恢复。配对确认、设备行、发送摘要和来件上沿用双方可核对的单次连接标识。新连接显示新标识，说明将沿用的历史，保留双方确认及附近校验码，不暴露配对凭证。先优化本机路径，增加跨端字段另作兼容性评估。

**验收。** 用两台同渠道手机交叉重连，原任务只在明确选择的行恢复。取消不丢进度，连接另一台设备不会自动重发旧批。

## 05　全失败、部分失败、已备份和未完成应逐端一致

**P1 · Apple、鸿蒙、Windows、Ubuntu · 中**

当唯一 1 张原件读取失败时，协议可正常结束本批，实际保存成功数却为 0。[Swift 现有测试](../../Tests/BackupAppModelTests/BackupModelTests.swift#L795)已覆盖 1/1、2/2 失败的模型结果。下列标题判断来自界面代码。

- Apple [单批卡](../../Apps/Presentation/BackupBatchView.swift#L138)有全失败，但[设备行](../../Apps/Presentation/BackupDevicesView.swift#L180)统一写「部分照片备份失败」。[接收进度](../../Sources/BackupLAN/Session/LANBatch.swift#L20)仅记录失败数量，接收盘写入失败时难判断该由哪端处理。
- [桌面接收](../../desktop/src/main/kotlin/com/memolight/desktop/DesktopWorkspace.kt#L286)只按结束标记显示「接收完成」，[发送](../../desktop/src/main/kotlin/com/memolight/desktop/DesktopWorkspace.kt#L376)有失败就显示「部分照片未备份」。[鸿蒙发送](../../harmonyos/entry/src/main/ets/backup/BackupWorkspace.ets#L660)与[接收](../../harmonyos/entry/src/main/ets/backup/BackupWorkspace.ets#L725)也将全失败归为部分失败。两端的计数控件都未单列「未完成」。
- [Android 结果面板](../../android/app/src/main/kotlin/com/memolight/android/ui/MemolightApp.kt#L445)已区分全败、部分失败和全部重复，并给出具体建议，可作为对齐依据。

**建议验收表。** 每台设备、每一批、每个方向独立计算。运行中先显示阶段，已拒绝和忙碌单列。结束后依下表从上到下判定，始终满足「总数 = 新增 + 已备份 + 失败 + 未完成」。

| 条件 | 标题示例 | 紧邻结果的动作 |
| --- | --- | --- |
| 连接中断且仍有未确认项 | 备份中断 · 还有 2 张未确认 | 重新配对，保留已确认进度 |
| 全部失败 | 本批照片备份失败 · 0 张成功 | 按原因检查原件、权限或空间，修复后重试这一批 |
| 部分失败 | 8 张已保存或已有副本，2 张失败 | 查看失败项，重试这一批 |
| 全部重复 | 10 张均已备份 | 接收端打开备份库，发送端可继续选择 |
| 其余成功 | 备份完成 · 新增 8 张，已备份 2 张 | 打开备份库或继续选择照片 |

出现单张失败时，发送端可按本次选片顺序定位失败项，同类原因合并。接收方只给出本地确知的原因，未知的发送端失败提示对方检查原件。无需跨设备发送完整路径或相册标识。

## 06　区分「确实为空」与「有记录未能读取」

**P1 · Android、鸿蒙、Windows、Ubuntu · 中**

[Android 清单](../../android/app/src/main/kotlin/com/memolight/android/backup/PhotoFiles.kt#L159)会略过缺失名称记录的条目。[鸿蒙](../../harmonyos/entry/src/main/ets/storage/PhotoStorage.ets#L545)和[桌面](../../desktop/src/main/kotlin/com/memolight/desktop/storage/DesktopLibrary.kt#L153)也会略过元数据异常等条目。如果唯一条目恰好不可读，界面可进入[Android 普通空态](../../android/app/src/main/kotlin/com/memolight/android/ui/LibraryPage.kt#L71)、[桌面普通空态](../../desktop/src/main/kotlin/com/memolight/desktop/DesktopPages.kt#L139)或[鸿蒙普通空态](../../harmonyos/entry/src/main/ets/pages/Index.ets#L503)。鸿蒙还缺少初次清单读取中的分支。这是展示与诊断问题，没有发现这段逻辑删除原件。

**建议。** 首次显示「正在读取备份库…」。仅在完整读取且确为零张时显示空库。遇到异常显示「已显示 12 张，另有 2 条记录无法读取」，附近提供「重新读取」，明确重扫并更新展示缓存。刷新时保留可用网格，仍按原件独立查重。Apple 已有读错提示，可把[网格末尾的重读按钮](../../Apps/Presentation/BackupLibraryView.swift#L18)移至提示旁。

**验收。** 空库、仅一条异常、正常与异常混合、整库无权限、修复后重读五种输入分开验证。记录数、错误提示、重读结果和已提交文件均可核对。

## 07–12　可以按流程一起改的细节

### 07　让用户知道「全选」覆盖哪些照片　·　P2　中

iOS [有限授权与完整授权](../../Apps/Presentation/BackupView.swift#L554)走同一入口。[选片页](../../Apps/Presentation/PhotoSelectionView.swift#L45)仍写「全选」，可访问名称只有「照片 1」等序号，已有选中状态。实况照片在列表阶段被排除，其他类型和本地可用性在[原件准备](../../Apps/Platform/IOSPhotoSource.swift#L12)阶段才确认。Android 的[系统选择器](../../android/app/src/main/kotlin/com/memolight/android/ui/MemolightApp.kt#L129)允许选择图片，用户也可能到失败时才知道支持范围。

建议在有限访问时显示「仅显示已授权的静态照片」，提供管理访问入口。拒绝后给出本应用的系统设置入口。选片前说明支持 JPEG、HEIC、PNG 静态原件。读屏标签补充可用的拍摄时间、类型和选中状态。选片返回后用少量缩略图和「查看已选」支持复核，按需读取，不提前下载全库。验收包括仅授权两张、无可选照片、云端原件未下载，以及接收来件后恢复原勾选。

### 08　把上一次结果和当前决定分开　·　P2　小

Android 从同一对端成功接收一批，再拒绝下一批。[拒绝分支](../../android/app/src/main/kotlin/com/memolight/android/backup/BackupViewModel.kt#L541)保留老进度，[同一设备行](../../android/app/src/main/kotlin/com/memolight/android/ui/MemolightApp.kt#L383)可能连续显示「已拒绝本批照片」和「备份完成」。桌面[拒绝时也保留此前接收计数](../../desktop/src/main/kotlin/com/memolight/desktop/DesktopWorkspace.kt#L423)。

建议当前状态写「本批已拒绝 · 连接保留」，历史数值标「上次接收 · 新增 3 张」。发送和接收都有记录时保留方向和独立标题。验证先收 3 张、再拒收 1 张、再反向发送，核对用户能说出哪一批已经保存。

### 09　保存成功只应清理这次提交的密钥　·　P2　中

Windows／Ubuntu 保存中继成功后，输入下一份密钥草稿，点「查看接收请求」再回设置。[窗口记住草稿](../../desktop/src/main/kotlin/com/memolight/desktop/Main.kt#L90)，但[页面重新进入时](../../desktop/src/main/kotlin/com/memolight/desktop/DesktopPages.kt#L69)仍可能因[上一条成功反馈](../../desktop/src/main/kotlin/com/memolight/desktop/DesktopWorkspace.kt#L467)再次清空输入。更换端点时页面还会沿用旧密钥已保存的提示，底层[要求重新提供密钥](../../desktop/src/main/kotlin/com/memolight/desktop/storage/DesktopSettings.kt#L69)。

建议按本次提交成功事件和草稿版本清除相应输入。编辑即撤掉旧成功反馈。端点改变后提示「已更改服务器或端口，请重新输入中继访问密钥。」草稿仅在进程内保存。用测试值验证切页、来件往返、两张设置卡独立保存与放弃，不记录密钥内容。

### 10　说明所用渠道和下一步　·　P2　小

- Mac [缺参提示](../../Apps/Backup/BackupModel.swift#L171)可补一句「请在侧栏『设置』中保存本机 Tailscale 地址。」窄窗可说明设置图标。保持「生成配对码」在原位禁用，不从工作台跳转配置。Mac 接收位置未选时可写「首次接收时选择」，减轻首次发送者对必要步骤的疑虑。
- Android [双方确认阶段](../../android/protocol/src/main/kotlin/com/memolight/protocol/LanConnection.kt#L126)的普通网络异常，除蓝牙外可能落入[同一局域网提示](../../android/app/src/main/kotlin/com/memolight/android/backup/BackupViewModel.kt#L509)。[鸿蒙兜底](../../harmonyos/entry/src/main/ets/backup/BackupWorkspace.ets#L515)也指向局域网，[确认卡](../../harmonyos/entry/src/main/ets/pages/Index.ets#L290)缺实际渠道和明确的等待状态。保留已有特定错误分支，普通异常按本次渠道处理。例如「公网中继连接已中断。请检查网络，让对方重新生成配对码。」确认后显示「等待另一端确认」并保留取消。
- 在「开启附近配对」旁简述「蓝牙发现，局域网传输」。区分蓝牙直传、Android 本地热点和仅打开发现的 NFC 标签。用两台同网设备、无路由器、远程连接三种任务，检查初次用户能否选对入口并完成取消与重试。

### 11　预览和导出应在刚操作的照片附近反馈　·　P2　小

在长列表中部操作时，[Android 消息在网格顶部](../../android/app/src/main/kotlin/com/memolight/android/ui/LibraryPage.kt#L69)，[鸿蒙导出反馈在页首](../../harmonyos/entry/src/main/ets/pages/Index.ets#L503)，[桌面打开失败的提示在网格尾部](../../desktop/src/main/kotlin/com/memolight/desktop/DesktopPages.kt#L163)。Mac [打开原件](../../Apps/Presentation/BackupLibraryView.swift#L141)和 Finder 的返回值未在应用内处理。用户可能看不到结果而重复操作。

建议成功提示停靠在当前可见区域，失败在对应条目旁提供「重试」或可用的导出入口，读屏只播报一次。取消系统选择器后回到原照片，保留滚动位置。手机接收结果可明确「保存在光影拾记备份库」，避免用户转去系统相册寻找。验收覆盖无预览应用、拒绝写入、取消导出和成功导出。

### 12　传输中断开连接前讲清影响　·　P2　小

[Apple](../../Apps/Presentation/BackupDevicesView.swift#L153)传输时会显示「中止并断开」。[Android](../../android/app/src/main/kotlin/com/memolight/android/ui/MemolightApp.kt#L370)、[鸿蒙](../../harmonyos/entry/src/main/ets/pages/BackupComponents.ets#L121)和[桌面](../../desktop/src/main/kotlin/com/memolight/desktop/WorkbenchPage.kt#L136)使用普通「断开连接」，即使该行正在发送。多台同渠道设备上，重复的动作名称也不利于键盘和读屏用户辨认对象。

建议空闲时允许直接断开。等待确认、排队、传输时按实际代价标明「取消等待并断开」或「中止并断开」，在行内说明「已保存的照片会保留，继续时需重新配对」。让可访问名称带设备标识。断开一台后，焦点留在该行恢复入口，其他设备不中断。

## 原型、视觉和无障碍复核

### W1　焦点被底栏完整遮住，回车仍可提交　·　优先修原型

Chrome 中配对后进入手机视图，用 Tab 和回车键打开选片、选择海岸、完成。此时页面把焦点交给「发送照片」。下表为 CSS 像素，位置从视口顶部算起。

| 视口、外观、正文字号 | 发送按钮纵向范围 | 底栏起点 | 观察 |
| --- | --- | --- | --- |
| [320 × 568，深色，21 px](2026-12-12-ux/keyboard-320-dark.png) | 524–568 | 约 505 | 按钮全部被盖，中心命中「备份库」 |
| 320 × 568，浅色，15 px | 524–568 | 约 505 | 同样被盖 |
| [667 × 375，浅色，15 px](2026-12-12-ux/keyboard-667-light.png) | 333–375 | 320 | 按钮全部被盖，中心命中「备份」 |
| [390 × 844，浅色，15 px](2026-12-12-ux/keyboard-390-light.png) | 638–682 | 约 781 | 按钮和焦点完整可见 |

四种情况下按回车都会进入「等待接收端确认」。原因是[底栏固定](../../Prototype/index.html#L259)，[滚动定位](../../Prototype/index.html#L1074)只看视口边缘。另一个问题是[确认接收后自动聚焦「模拟断网」](../../Prototype/index.html#L1744)，在 1040 × 720 浅色视图连续两次回车实测从确认接收直接进入模拟断线。

建议按底栏实际高度为滚动容器预留可见空间，包括换行和安全区。操作结束后聚焦新阶段标题或结果摘要，故障注入留在演示控制区。按 [WCAG 2.2 焦点不被遮挡](https://www.w3.org/WAI/WCAG22/Understanding/focus-not-obscured-minimum.html)检查完全遮挡，再按项目目标验证整个控件与焦点框均可见。Tab、Shift-Tab、回车、空格、Esc 均需复测。

### W2　让演示和指南忠实反映核心动作

[原型手机初始页](2026-12-12-ux/phone-390.png)首要操作是「前往 Mac 生成配对码」，文案提到粘贴却缺少直接粘贴入口。[iOS](../../Apps/Presentation/BackupPairingView.swift#L325)与[Android](../../android/app/src/main/kotlin/com/memolight/android/ui/PairingPanel.kt#L141)提供扫码、创建和手工入口。建议把切换演示设备保留在演示控件内，手机主卡沿用原生操作顺序，支持演示相机拒绝后的手工连接。

原型单设备完成后取消唯一接收设备的勾选，[「重发同一批」仍能发出请求](2026-12-12-ux/unchecked-replay.png)。[重发分支](../../Prototype/index.html#L1723)仅核对旧任务，[Apple 结果卡](../../Apps/Presentation/BackupBatchView.swift#L43)还要求有效目标。建议普通发送和结果重发都明确目标，单台定向重试在设备行指明它只重试谁。无可用目标时提示如何恢复。

[指南](../user-guide.md#L41)与[原型](../../Prototype/index.html#L850)仍使用「发送到手机」，原生 Mac 使用「发送照片」。[指南](../user-guide.md#L126)还把「重发同一批」写成通用入口，桌面和鸿蒙成功后并无同名按钮。建议以「发送照片」为统一动作，目标放在附近摘要。把重试、成功后重发和发送新选片分成三种示例，同步校对截图、离线指南、[语言规范](../language-guidelines.md#中文界面与文档)及[设计规范中的 Android 导航](../design-guidelines.md#两端导航与布局)，补上已有的「设置」页。

### 视觉判断与测量

- 原型浅色卡片的主按钮白字与紫底为 **6.64∶1**，次要正文与白底为 **6.12∶1**，深色次要正文与卡片为 **8.29∶1**。现有层级适合保留。
- 原型[焦点色](../../Prototype/index.html#L27) `#9A84FF` 对白色卡片约 **2.95∶1**，对浅色画布约 **2.76∶1**，均低于项目 3∶1 目标。浅色纯色面可改用现有 `#5749C5`，对画布约 **6.20∶1**。深色和摄影背景单独配色或使用双色轮廓。
- 鸿蒙[深色主题](../../harmonyos/entry/src/main/resources/dark/element/color.json#L4)的强调底色对卡片为 **2.80∶1**，白字对该底色为 **5.46∶1**。需在设备上核对[进度轨道与勾选边界](../../harmonyos/entry/src/main/ets/pages/BackupComponents.ets#L52)实际相邻颜色及文字冗余。此处是风险提示。
- 使用 WCAG 相对亮度公式计算静态色值。参考[文字对比](https://www.w3.org/WAI/WCAG22/Understanding/contrast-minimum.html)与[非文本对比](https://www.w3.org/WAI/WCAG22/Understanding/non-text-contrast.html)。透明蒙层、照片背景和系统控件最终合成色需另测。

## 建议的实施与验收顺序

1. **先锁定发送内容与对象。** 先为 01 增加会失败的回归断言，再修重发绑定。一起核对 02、04 与单台定向重试。普通单设备发送保持原步骤，不新增统一确认弹窗。
2. **让用户看得见、等得及、能恢复。** 处理 03、05、06，先复用现有时限和回执，再单独判断是否值得调整协议。并行可做的五处小改动是区分全失败、区分历史接收、补渠道指引、区分中止与断开、修复原型焦点。
3. **在真实任务中验收。** 先走新手任务，再做失败注入。原生、原型和离线指南共用同一组动作名称，平台特有权限与选择器分别检查。

| 任务 | 观察与判定 |
| --- | --- |
| 首次手机发给电脑，再反向发送 | 不提前选择接收目录也能配对。首次收件先授权再确认，反向发送复用原连接。用户能找到实际副本并说明原件位置。 |
| 旧选片被拒后换新图，随后重试与重发 | 让操作者在点击前指出哪一张会给谁。对照接收库摘要，误发及未标明的遗漏均应为零。 |
| 三台同渠道接收，分别完成、拒收、掉线 | 只重试被拒设备，其余结果不变。重新配对时明确恢复哪台。补测第八台、并发满额和两台蓝牙排队。 |
| 设置或图库滚至中段时出现来件 | 记录首次看见请求的时间、是否误切页、是否需要回滚寻找入口。拒绝、等待超时、主动断开后均能指出正确恢复动作。 |
| 低视力、读屏或纯键盘完成收发 | 覆盖窄屏、大字号、明暗外观。每个按钮能识别目标和方向，焦点可见，结果按事件播报。键盘或系统面板返回后保留正在编辑的内容。 |
| 写入失败、重复文件、库内一条异常、导出取消 | 让用户回答新增几张、几张已备份、还有哪些未确认、应在哪台处理。对照落盘结果，检查不会把失败当成功、不可读当空库。 |

以上是后续验证方案。本轮没有招募用户或测量真实用户任务成功率。

## 审查依据与证据范围

以[项目架构](../architecture.md)、[技术验证](../technology.md)、[设计规范](../design-guidelines.md)和[语言规范](../language-guidelines.md)界定产品行为。参考 [Nielsen 的十项可用性启发原则](https://www.nngroup.com/articles/ten-usability-heuristics/)检查任务状态、真实用语、用户控制、一致性、防错、识别负担、效率、界面简洁、错误恢复与帮助。按 [Apple 反馈指南](https://developer.apple.com/design/human-interface-guidelines/feedback)判断提示的打断程度，按 [Android 无障碍指南](https://developer.android.com/guide/topics/ui/accessibility/apps)核对触控目标与对比。iOS 依项目要求以 44 × 44 pt 核对主操作，Android 以 48 × 48 dp 为目标。网页参照 [WCAG 2.2](https://www.w3.org/TR/WCAG22/)，其中[时限可调](https://www.w3.org/WAI/WCAG22/Understanding/timing-adjustable.html)和[状态消息](https://www.w3.org/WAI/WCAG22/Understanding/status-messages.html)也用于分析原生设计风险。倒计时只能改善可见性，无法单独证明满足时限可调要求。

| 证据 | 本次做了什么 |
| --- | --- |
| Swift 6.4.2，macOS 本机 | 在独立源码副本运行 3 个临时模型场景，覆盖 01、03、04。使用真实 TLS 回环、临时配置与临时接收库。01 用仓库样张 `lake.jpg`、`coast.jpg` 比较 SHA-256。模型驱动了与界面绑定相同的动作，未自动点击 SwiftUI。 |
| 既有自动化 | 选跑 9 个 [BackupModelTests](../../Tests/BackupAppModelTests/BackupModelTests.swift) 和 2 个 [BackupReplayTests](../../Tests/BackupIntegrationTests/BackupReplayTests.swift#L37) 测试函数均通过，后两项共 6 组参数。覆盖设置隔离、目录授权、同时发起、双向收发、单台拒收重试、三台并发、蓝牙排队和回执丢失。Tailscale 路由使用显式端口回环，蓝牙排队使用模拟通道。 |
| 原型自动化 | macOS 无头 Chrome 159，桌面 640 × 570 深色、1040 × 720 和 1920 × 960 浅色，正文 16 px。核对页边、生成与取消、手工加入、附近加入、来件保留指南、拒绝和单台重试。移动布局另测 320 × 720 深色 21 px、790 × 900 浅色 16 px、1180 × 820 浅色 16 px、1600 × 900 深色 16 px。W1 单列记录键盘和遮挡实测。调整正文大小不等于系统最大辅助字号。 |
| 优化示意 | [两个独立示例](2026-12-12-ux/flow.html)在 1040 × 830、390 × 844、667 × 375 浅色 16 px 和 320 × 568 深色 21 px 走通，核对 A 重发去重、B 独立发送、等待空闲不自发、取消勾选、逐台拒收重试及示例间状态保留。纯本地模拟，无真实传输。 |
| 代码审查与历史资料 | 逐端检查界面及状态模型，并参考[上一轮跨端实测](2026-12-03-cross-platform-fixes.md)。本轮未启动原生应用、模拟器或实体设备，未重新构建安装包。原生对话框、键盘遮挡、VoiceOver／TalkBack、相机、系统选片、BLE／NFC、实体热点、真实 Tailnet、公网中继及不同平台实际显示效果仍须真机核实。 |

本次主动模拟断线和确认丢失，并让一条来件自然超时。测试进程与系统诊断未发现本轮相关意外崩溃。审查产物仅包含本文、原型证据截图和独立示意页，应用与主原型行为维持基线。
