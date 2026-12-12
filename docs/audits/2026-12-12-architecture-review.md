# 光影拾记架构、代码与性能审查

2026-12-12 · 基于 `d10d555` 和本地未提交的跨端交互改动。本页保留优化前的审查和测量，修复进度与验证结果见[跨端架构优化与复验](2026-12-12-architecture-fixes.md)。链接行号对应本次工作区。另见[交互审查](2026-12-12-interaction-review.md)、[交互改动记录](2026-12-12-interaction-fixes.md)和[逐轮性能数据](2026-12-12-transfer-measurements.csv)。

**建议先阻断 Mac 在原件变化后继续重发。** 在两端都确认的真实 TLS 回环中，选片没变、路径没变，第三次发送却把另一张照片写入接收库。排在其后的是桌面端重新创建丢失的库、Android 取消后名额不释放、Mac 多窗口清单过期和桌面附近搜索超时。前两项影响接收位置或其他设备能否继续工作。

代码层面最值得做的两件事是让每次发送独立持有资源和结果，让同一备份库的窗口共享变更信息。保留现有协议、原子发布和按需快照。性能方面，远程小图的主要等待发生在逐张提交回执，图库的主要浪费来自失效后重复扫描。现有测量不支持优先扩大传输缓冲区。

## 优先级与证据

P0 建议在发布前处理，P1 进入第一轮修复，P2 适合按复现条件和收益分批实施。表中“实测”指明测试层次，含模拟输入的结果仅证明对应代码路径。

| 编号 | 优先级 | 触发条件和影响 | 证据边界 |
| --- | --- | --- | --- |
| R1 | P0 | Mac 已发送的文件被替换，重发沿用旧选片却传出新内容 | 双向确认、逐批接收、真实 TLS 和落盘摘要 |
| R2 | P1 | Windows / Ubuntu 已保存的库位置失效，浏览就可重新创建空库 | macOS 上运行共用 JVM 存储代码，缺失且可写的父目录 |
| R3 | P1 | Android 读源阻塞时断开，另一台设备继续排队 | JVM 真实会话和并发许可，模拟阻塞读取 |
| R4 | P1 | Mac 另一窗口接收后，原窗口普通切页仍显示旧库 | 真实仓储写入和窗口模型，未操作双窗口 UI |
| R5 | P1 | Windows / Ubuntu 附近查找超时，界面一直显示查找中 | JVM 真实工作台及子进程管理，模拟无响应的助手 |
| R6 | P2 | 读取失败时接收端提示检查本机，临时写入失败也可能被当作源错误 | Swift 批次模型实测，Android 静态追踪 |
| R7 | P2 | 正在收发时能否添加设备、达到上限后能否重新配对，各端判断有差异 | 视图和执行条件对照 |
| R8 | P2 | 旧的预览请求、授权返回结果与新选片或新页面脱节 | Apple 异步路径静态追踪 |

## 一、数据正确性与任务恢复

### R1 · 「重发同一批」需要校验同一份内容

[Mac 选片](../../Apps/Presentation/BackupView.swift#L573)把文件 URL 交给 [FilePhotoSource](../../Sources/BackupSources/FilePhotoSource.swift#L14)。[重发入口](../../Apps/Backup/BackupModel.swift#L809)校验设备、连接和上次提交身份，复用上次选片。[入队](../../Apps/Backup/BackupModel.swift#L830)仅在同时发给多台设备时创建 [SharedSelection](../../Sources/BackupCore/BackupRunner.swift#L62)，下次入队重新创建。单台重发时从旧 URL 打开当前文件，重新算出的摘要能顺利通过收方校验。此前已解决改选草稿后串批的问题，此处无需改选就会触发。

用仓库样张、临时库、两个 `BackupModel` 和实际 `LANHost` 建立一条回环连接。双方确认配对，每轮接收端都明确同意，发送端保持同一选片 ID。每轮读取接收库原件并计算 SHA-256。

| 轮次 | 操作 | 新增 | 重复 | 失败 | 接收库 |
| --- | --- | ---: | ---: | ---: | --- |
| 1 | 选择写有 lake.jpg 的临时文件并发送 | 1 | 0 | 0 | 湖景 |
| 2 | 原文件不动，重发 | 0 | 1 | 0 | 湖景 |
| 3 | 用 coast.jpg 原子替换同一路径，直接重发 | 1 | 0 | 0 | 湖景、海岸 |

风险是发送方未重新选择的内容被传出。接收授权和字节完整性验证均生效。实验全程只使用样张。

| 平台 | 当前防护和剩余风险 |
| --- | --- |
| Mac | 上述情形已复现。单台、同时多台、从多台中单独重试都应遵守相同内容约束。 |
| Windows / Ubuntu | [DesktopSelection](../../desktop/src/main/kotlin/com/memolight/desktop/DesktopSelection.kt#L13)记录文件标识、修改时间和大小，[共享快照](../../android/protocol/src/main/kotlin/com/memolight/protocol/MultiRecipientResources.kt#L24)保留已读摘要。JVM 对照中两个不同的有效 JPEG 均为 163,607 字节，原地覆盖并恢复时间。读过 A 后重试能报 `SOURCE`。若模拟首次读取前就被拒绝，属性相同的 B 可被首次准备并入库。这一条件比 Mac 更窄。 |
| Android / 鸿蒙 | [Android](../../android/app/src/main/kotlin/com/memolight/android/backup/BackupViewModel.kt#L631)复用 URI，每次提交重新准备。[鸿蒙](../../harmonyos/entry/src/main/ets/backup/BackupWorkspace.ets#L616)的[摘要记录](../../harmonyos/entry/src/main/ets/backup/BatchSnapshots.ts#L70)也有提交范围。需用内容可变的提供方验证同一引用能否返回不同字节。 |
| iPhone / iPad | [系统照片源](../../Apps/Platform/IOSPhotoSource.swift#L59)按资源标识重新请求。编辑、撤权和 iCloud 下载的实际行为需设备测试，不能直接套用 Mac 结果。 |

**修复建议**　每份选片按条目保留首次成功读取的摘要和长度。以后准备快照时复用已有哈希结果，在查重和上传前比较，变化时仅该项失败并提示重新选择。并发首次读取应原子地登记和比较。保留摘要至最后一个可重试结果释放，快照仍在最后一个读取者结束时删除。首次就被拒绝或还没准备的条目没有摘要，可先比较可靠的版本信息。来源无法证明版本时，重试前让用户重新核对有疑问的条目，避免在授权前预读所有原件。

**验收**　把表中三个步骤写成回归测试，第三轮应保留一张湖景，不能发出海岸的查重请求或正文。再覆盖同名且同长度替换、拒绝后首次准备、三台设备快慢分离、掉线后只重试一台、显式重新选 B 后允许发送。仍允许正常的新选片保留同名不同内容。

### R2 · 打开已有备份库可能在错误位置新建空库

[恢复目录](../../desktop/src/main/kotlin/com/memolight/desktop/DesktopWorkspace.kt#L601)沿用保存的路径。[列举](../../desktop/src/main/kotlin/com/memolight/desktop/storage/DesktopLibrary.kt#L157)、[查重和写入](../../desktop/src/main/kotlin/com/memolight/desktop/storage/DesktopLibrary.kt#L95)共用 [prepareLibrary](../../desktop/src/main/kotlin/com/memolight/desktop/storage/DesktopLibrary.kt#L226)，会创建目录和格式标记。用不存在但可创建的父路径调用一次 `listing()`，调用前路径不存在，返回 0 张，调用后 `.memolight-format` 已存在。若移动盘离线且挂载点仍可写，后续备份可能落到另一个卷。未使用真实移动盘，未观察到原件被覆盖。

**修复与验收**　把[用户明确选择目录](../../desktop/src/main/kotlin/com/memolight/desktop/DesktopWorkspace.kt#L516)时的建库与恢复已有库分开。打开和列举缺失的库应返回“请重新连接备份盘或选择接收位置”，不创建目录。用平台可用的卷和目录身份复核恢复、查重及提交。测试同一路径换卷、目录被移走、只读目录和重新选择，确认原库与已写入的照片保持完好，发送仍可单独进行。

### R3 · Android 取消任务与释放传输名额的时机脱节

[发送任务](../../android/app/src/main/kotlin/com/memolight/android/backup/BackupViewModel.kt#L671)在 `finally` 释放名额，[断开](../../android/app/src/main/kotlin/com/memolight/android/backup/BackupViewModel.kt#L712)取消协程。[读取 URI](../../android/app/src/main/kotlin/com/memolight/android/backup/PhotoFiles.kt#L67)可能卡在同步打开或读取。[共享快照](../../android/protocol/src/main/kotlin/com/memolight/protocol/MultiRecipientResources.kt#L26)还在条目锁内进行准备，同一张照片的另一位读取者可能额外等待。

用真实 JVM `BackupSession`、回环套接字和 `TransferSlots`，跳过配对界面。B 预占一个名额，A 用闩锁模拟提供方迟迟不返回，C 等待。取消 A 并等到会话关闭返回，350 毫秒后旧任务仍未完成，C 仍拿不到名额。解除阻塞后 C 获得名额。对照组显式关闭 A 的许可，读取仍阻塞时 C 已在观察期内获准。350 毫秒是采样点，实际等待取决于提供方。

**修复与验收**　参考[桌面端按次持有许可](../../desktop/src/main/kotlin/com/memolight/desktop/DesktopWorkspace.kt#L451)，取消时先使该次发送失效并关停传输，幂等归还许可。同时用可取消的打开、关闭流和有上限的读取任务处理旧 I/O。旧任务迟到不得重新发送、覆盖新进度或释放新许可。快照按实际借用计数清理。现有[手动释放测试](../../android/protocol/src/test/kotlin/com/memolight/protocol/MultiRecipientResourcesTest.kt#L107)之外，补上从应用断开入口触发的三台设备用例。分别验证不同照片、共享同一张照片、两个并发名额、蓝牙单名额及临时文件占用。

### R4 · Mac 同一库的其他窗口收不到失效通知

[窗口入口](../../Apps/App/MemolightApp.swift#L6)各自持有模型。[切页和激活](../../Apps/Presentation/BackupView.swift#L75)触发不同的刷新路径，[模型缓存](../../Apps/Backup/BackupModel.swift#L1092)主要依据本窗口的加载状态判断。先读空库，再通过第二个 `FileBackupRepository` 在同一路径提交一张 PNG，独立列举为 1。依次调用 `refreshSavedParameters()` 和 `refresh(force: false)` 仍为 0，强制刷新恢复为 1。处于备份库页面时重新激活窗口已有强制刷新路径。

**修复与验收**　以实际库身份记录进程内变更版本，提交成功后通知同库窗口。可见窗口合并读取，隐藏窗口在下次进入时核对版本。保留显式刷新以覆盖外部变动。验证窗口 A 留在工作台、窗口 B 收片、A 切到库立即可见，另一个库不重扫，切库后旧结果不能写回。

### R5 · 桌面附近查找结束后仍停留在等待态

[附近助手](../../desktop/src/main/kotlin/com/memolight/desktop/nearby/DesktopNearby.kt#L32)设置 28 秒查找超时。[工作台](../../desktop/src/main/kotlin/com/memolight/desktop/DesktopWorkspace.kt#L198)把超时当作协程取消直接抛出，最后清空任务，却没有给[配对卡](../../desktop/src/main/kotlin/com/memolight/desktop/PairingCard.kt#L91)写入结果。注入无响应的本地子进程后，第 29 秒观察到存活子进程为 0、活动任务已清空、阶段仍为 `DISCOVERING`，界面条件仍判定正在查找。手动取消回到 `ENTRY`。

**修复与验收**　在助手内部区分自身超时与外部取消，例如用 `withTimeoutOrNull` 将自己的超时映射成可恢复结果。保留任务身份校验。查找超时后在原位给出重新查找和输入配对码，主动取消无错误提示。补测[发布等待 10 秒](../../desktop/src/main/kotlin/com/memolight/desktop/nearby/DesktopNearby.kt#L73)、取消再发起和旧回调晚到。仅查找超时路径已复现。

## 二、架构边界、可维护性和一致性

[Swift 依赖方向](../../Package.swift#L19)值得保留。`BackupCore` 编排，`BackupSources` 负责快照，`BackupStorage` 和 `BackupLAN` 由应用组合。Android 与两种桌面端已经共享纯 JVM 协议和并发资源。Swift、Kotlin、ArkTS 保留平台适配，通过同一组行为样例和互通测试约束结果。没有发现需要整体重写或替换技术栈的依据。

复杂性主要聚集在谁能修改一份状态、谁能结束一次工作。文件规模仅用于定位，拆分以能否单独测试为准。

| 位置 | 具体维护成本 | 建议的最小改动 |
| --- | --- | --- |
| [Apple 工作台](../../Apps/Backup/BackupModel.swift#L84)，1,183 行 | 单设备仍存有 `legacyTarget`、`latestBatchID`、全局阶段和两组进度。[完成和进度](../../Apps/Backup/BackupModel.swift#L934)同时更新设备和全局状态，[界面](../../Apps/Presentation/BackupBatchView.swift#L39)用全局条件决定是否展示设备结果，又从全局读取单张进度。 | 每台设备维护一次发送的唯一结果，单设备展示从当前设备、连接、批次和选片身份派生。保留同一批断线后迟到的有效回执，拒绝旧连接写入新批次。先补双向发送、同时发起、换选片和迟到回执测试。 |
| [Android 模型](../../android/app/src/main/kotlin/com/memolight/android/backup/BackupViewModel.kt#L631)，881 行，[桌面工作台](../../desktop/src/main/kotlin/com/memolight/desktop/DesktopWorkspace.kt#L384)，669 行 | 两端重复管理排队、尝试身份、协程和许可，R3 已体现清理差异。[手机](../../android/app/src/main/kotlin/com/memolight/android/ui/MemolightApp.kt#L564)和[桌面](../../desktop/src/main/kotlin/com/memolight/desktop/WorkspaceState.kt#L96)分别决定结果优先级。 | 先用同一套测试规定取消、迟到、重复关闭的规则。将共同的许可归还和结果分类放到已有 JVM 模块，沿用 [BatchProgress](../../android/protocol/src/main/kotlin/com/memolight/protocol/BackupPhoto.kt#L83)的计数，界面只翻译结果。平台授权、选片和本机存储继续留在应用。 |
| [鸿蒙工作台](../../harmonyos/entry/src/main/ets/backup/BackupWorkspace.ets#L153)，926 行，[入口页](../../harmonyos/entry/src/main/ets/pages/Index.ets#L280)，732 行 | 发布时逐字段复制 30 余项，设备列表浅拷贝仍指向可变行。页面和[提交入口](../../harmonyos/entry/src/main/ets/backup/BackupWorkspace.ets#L600)重复计算可编辑状态、目标和忙碌条件，收发各写一组结果判断。 | 从同一只读状态计算设备可用性和结果分类，保留提交时重新检查身份和权限。明确哪些行对象由 ArkUI 持续观察，哪些值表示提交时的快照。先消除重复存储的选片数量。 |
| [原型](../../Prototype/index.html#L1377)，2,080 行 | 主任务也写入设备任务表，却和[多台调度](../../Prototype/index.html#L1446)分开维护计时器。[阶段切换](../../Prototype/index.html#L1163)重建两侧内容再恢复焦点。常规字节更新已做局部刷新。 | 统一按发送端、接收端和批次取任务，复用照片开始和结束逻辑。仅更新受影响区域，继续验证焦点、读屏播报和超时后重试。 |

### R6 · 错误需要说明哪台设备、哪个阶段出了问题

- Apple 的[正文中止](../../Sources/BackupLAN/Session/IncomingLANBody.swift#L53)与[接收结果](../../Sources/BackupLAN/Session/LANReceivingSession.swift#L47)最后映射到 [LANBatchUpdate](../../Sources/BackupLAN/Session/LANBatch.swift#L25)。单独注入 `itemError(.sourceUnavailable)` 后，接收端提示“本机无法读取原件。若照片在 iCloud，请先下载原件。”对照注入发送前准备失败时，接收端能正确提示检查发送设备。建议收方统一提示“发送端无法读取原件。请在发送设备检查照片权限或下载原件。”
- Android [创建临时快照](../../android/app/src/main/kotlin/com/memolight/android/backup/PhotoFiles.kt#L63)出错记为 `STORAGE`，后续写快照异常可能记为 `SOURCE`。[界面](../../android/app/src/main/kotlin/com/memolight/android/ui/MemolightApp.kt#L609)分别提示检查接收端空间或重新下载照片。两种提示都可能让发送端忽略自己的临时空间。
- 在本地保留错误所属设备、处理阶段和原因码，由展示层决定操作提示。保持现有线上字段与旧版本兼容。覆盖发送方读取失败、发送方临时盘满、接收方库满、对方断线，双方均核对恢复动作和已提交数量。

### R7 · 跨端动作条件需要一份可执行的对照表

对照场景为已连接不足八台、一台正在发送、没有正在进行的配对或待处理来件。此项为代码审查，尚未跑各端 UI 自动化。

| 平台 | 此时添加设备 | 依据 |
| --- | --- | --- |
| Mac / iPhone / iPad | 禁用 | [canModifyPeers](../../Apps/Backup/BackupModel.swift#L168) 要求无正在发送或接收的批次 |
| Android | 就绪时允许 | [按钮](../../android/app/src/main/kotlin/com/memolight/android/ui/MemolightApp.kt#L383)和[动作](../../android/app/src/main/kotlin/com/memolight/android/backup/BackupViewModel.kt#L346)使用连接数和连接阶段 |
| Windows / Ubuntu | 允许 | [按钮](../../desktop/src/main/kotlin/com/memolight/desktop/WorkbenchPage.kt#L147)和[执行入口](../../desktop/src/main/kotlin/com/memolight/desktop/DesktopWorkspace.kt#L129)核对配对和连接数 |
| 鸿蒙 | 禁用 | [页面](../../harmonyos/entry/src/main/ets/pages/Index.ets#L476)和[工作台](../../harmonyos/entry/src/main/ets/backup/BackupWorkspace.ets#L197)检查全局忙碌 |
| 原型主流程 | 隐藏 | [添加条件](../../Prototype/index.html#L808)依赖[主任务状态](../../Prototype/index.html#L519) |

另有一个可见差异。桌面已有八个连接且保留离线行时，[重新配对按钮](../../desktop/src/main/kotlin/com/memolight/desktop/WorkbenchPage.kt#L229)只判断配对阶段，动作入口因满额直接返回。应同步禁用并解释上限。

**建议决策**　只要有空余连接位置且没有另一项配对，允许为新设备发起配对，已连接的设备继续传输。新设备默认勾选只影响下一次提交，不能加入已确认的批次。保留单次邀请一台、每窗口八台、同时两批、蓝牙一批及一次一个接收确认。若平台能力暂时冲突，给出具体原因。用一张语言无关的场景表覆盖 0、1、7、8 台，交叉测试忙闲、重连、拒绝、换选片、满额排队、断线重试。各语言直接读取相同输入和期望结果。

### R8 · 异步预览和授权刷新缺少最新请求判断

[打开照片](../../Apps/Presentation/BackupLibraryView.swift#L192)启动独立任务，经[串行文件检查](../../Apps/Presentation/BackupComponents.swift#L172)后只验证记录仍存在。快速点 A 再点 B，或离开页面，旧请求仍有机会打开。建议按库身份、页面和最新点击校验，离开即取消。iOS [有限照片授权返回](../../Apps/Presentation/BackupView.swift#L604)若刷新期间草稿改变会丢弃结果，可能留下旧的可见列表。建议保留新草稿，按最新资源标识重新匹配或再刷新一次。发送前的授权检查要保留。两项均待慢盘或模拟器实测。

### 小范围简化

以下只计算机械上可以直接省下的行数。更大的状态调整需要先有回归测试，不计入估算。

**仓库范围**

- shrink: 选片数量从 `state.draft.length` 派生，删除重复字段、发布和写入。 [BackupWorkspace.ets:69,171,591](../../harmonyos/entry/src/main/ets/backup/BackupWorkspace.ets#L69)
- shrink: 单台 `schedule` 复用 `startGroupPhoto(job)`，创建任务时已设置 `job.target = peer(side)`。 [index.html:1547–1548](../../Prototype/index.html#L1547)
- delete: 仅测试使用的 `isAwaitingAcceptance` 可改为在[原断言](../../Tests/BackupAppModelTests/BackupModelTests.swift#L584)直接比较 `sendPhase`，保留选片断言。 [BackupModel.swift:117](../../Apps/Backup/BackupModel.swift#L117)

net: -5 lines, -0 deps possible.

**本轮未提交改动范围，与上面重叠**

- L69,171,591: shrink: 新增的 [draft](../../harmonyos/entry/src/main/ets/backup/BackupWorkspace.ets#L173) 已能提供数量，[视图](../../harmonyos/entry/src/main/ets/pages/Index.ets#L509)改用数组长度即可。

net: -3 lines possible.

## 三、性能基线和优化顺序

### 1. 远程小图优先评估回执往返次数

测试机为 Apple M5 Max、macOS 27.2.1、arm64、Swift 6.4.2。使用启用测试支持的 Release 构建。[大图用例](../../Tests/BackupIntegrationTests/BackupReplayTests.swift#L65)每轮同一连接正向、反向、重发，[小图用例](../../Tests/BackupIntegrationTests/BackupReplayTests.swift#L133)每轮首传、重发。测试从发送开始计时，已建立连接，接收决策由测试代码给出。真实 TLS、文件读写和本机 Python 中继，不含用户思考、相册授权和界面渲染。

大图为 112,562,552 字节合成 JPEG，小图每张 54,825 字节且摘要不同。回环各 5 个独立测试进程，中继每种条件各 3 个。表内为各列中位数，单位毫秒。阶段按发送端事件划分，提交含末块传递、接收端校验、落盘和回执。阶段之外还有批次控制等开销，各列不能直接相加。

| 场景 | 总耗时 | 准备和哈希 | 查重 | 正文传输 | 等待提交 |
| --- | ---: | ---: | ---: | ---: | ---: |
| 大图回环正向 | 254.18 | 46.47 | 0.79 | 166.00 | 40.39 |
| 大图回环反向 | 238.13 | 46.17 | 0.57 | 153.51 | 37.60 |
| 大图回环重发 | 102.95 | 47.33 | 55.39 | 0 | 0 |
| 120 张回环首传 | 227.57 | 2.39 | 25.90 | 13.83 | 177.81 |
| 120 张回环重发 | 72.63 | 1.93 | 70.43 | 0 | 0 |
| 24 张本机中继首传 | 79.73 | 2.46 | 8.09 | 3.24 | 62.57 |
| 24 张本机中继重发 | 28.42 | 2.17 | 24.83 | 0 | 0 |
| 同 24 张，附加约 160 ms RTT，首传 | 5,342.21 | 2.12 | 994.43 | 3.89 | 4,011.56 |
| 同 24 张，附加约 160 ms RTT，重发 | 1,334.82 | 2.24 | 1,000.25 | 0 | 0 |

大图双向分别新增一张，重发跳过，两个库均只有一张且描述符相同。重发结束时测试进程累计峰值 RSS 的中位数为 73,318,400 字节，约 69.92 MiB，含测试宿主和收发两端。没有测到独立手机 App 的峰值。小图均核对入库、跳过和最终数量。

[当前编排](../../Sources/BackupCore/BackupRunner.swift#L183)提前准备下一组，[最多四个查重请求](../../Sources/BackupCore/BackupInterfaces.swift#L32)可以一起发出，缺失项仍逐张上传并等待提交。提高往返延迟后，首传约 75% 的时间在等待提交。24 次往返按每次 160 毫秒估算约 3.84 秒，与实测 4.01 秒接近。重发没有正文，主要耗时转为分组查重。该对照能解释这组输入，无法预测真实公网速度。

**建议实验**　先在测试环境比较 1、2、4 个待确认项，限制在途字节、临时空间和快照寿命。若涉及新的传输顺序，必须协商能力，对旧版本沿用现有 v3 行为。每张仍需独立校验、无覆盖提交后才确认。验证同组重复摘要、错误回执、拒绝、断线、旧端互通和已确认数，比较中位耗时及峰值后再决定。现阶段优先保持大图分块和原件查重逻辑。

**复测方法**　按[既有样张生成步骤](2026-12-02-performance-and-ux.md#复测大文件与小图批次)准备 `sample_dir` 下的 `stress.jpg`、`small` 和前 24 张组成的 `small-24`。两组小图已逐张核对生成摘要。[CSV](2026-12-12-transfer-measurements.csv)中 `lan` 表示本机回环，`delay_ms_per_relay_leg` 是每条中继连接单向附加时延，RSS 空值表示未采集。

```sh
swift test -c release -Xswiftc -enable-testing --jobs 8 --filter benchmarkLargePhotoOverLoopback
for run in 1 2 3 4 5
do
  MEMOLIGHT_BENCHMARK_PHOTO="$sample_dir/stress.jpg" \
    swift test -c release --skip-build --filter benchmarkLargePhotoOverLoopback
  MEMOLIGHT_BENCHMARK_SMALL_DIRECTORY="$sample_dir/small" \
    swift test -c release --skip-build --filter benchmarkSmallPhotoBatch
done
for run in 1 2 3
do
  MEMOLIGHT_BENCHMARK_SMALL_DIRECTORY="$sample_dir/small-24" \
    scripts/test-relay.sh -c release --skip-build --filter benchmarkSmallPhotoBatch
  MEMOLIGHT_BENCHMARK_SMALL_DIRECTORY="$sample_dir/small-24" MEMOLIGHT_TEST_RELAY_DELAY_MS=40 \
    scripts/test-relay.sh -c release --skip-build --filter benchmarkSmallPhotoBatch
done
```

### 2. 优先消除无需变更协议的重复工作

**失败进度重复复制。** [Swift 进度](../../Sources/BackupCore/BackupProgress.swift#L19)保留每次失败的文案、下标和去重原因。[逐项推送](../../Sources/BackupCore/BackupRunner.swift#L208)时上个值仍由[界面模型](../../Apps/Backup/BackupModel.swift#L949)持有，后续数组追加可能触发写时复制。[JVM](../../android/protocol/src/main/kotlin/com/memolight/protocol/BackupSession.kt#L249)每次用 `failedIndices + index` 构造新列表。[ArkTS](../../harmonyos/entry/src/main/ets/protocol/Session.ts#L79)复制进度时也复制失败数组。

| 全部失败的条数 | Swift 每项保留上次值，耗时中位数 | JVM 更新失败进度的线程累计分配 |
| ---: | ---: | ---: |
| 150 | 未测 | 0.137 MiB |
| 2,500 | 8.27 ms | 24.763 MiB |
| 5,000 | 33.03 ms | 97.214 MiB |
| 10,000 | 128.95 ms | 385.166 MiB |
| 20,000 | 518.31 ms | 未测 |

Swift 使用 `swiftc -O`，同一错误连续追加，3 轮。20,000 次时若每 50 张才保留上次完整值，耗时中位数为 13.52 毫秒，说明保留旧数组的频率影响明显。JDK 21 通过反射调用实际 `withFailure`，统计当前线程分配，含反射开销。两列指标不可直接比较。上述是全失败压力输入，没有包含真实媒体读取和 UI。Android [系统选择器](../../android/app/src/main/kotlin/com/memolight/android/ui/MemolightApp.kt#L111)设置 150 张，鸿蒙[选片上限](../../harmonyos/entry/src/main/ets/storage/PhotoStorage.ets#L18)为 500 张，优先关注可大批选择的桌面来源。

建议运行期只推送计数、阶段和去重原因，让任务内部顺序积累失败下标，完成或中断时提供完整只读列表。要保留即时阶段、最后一块、接收回执和断开后已核验的结果。测试失败数翻倍时的分配趋势，核对失败条目对应正确选片。

**清单失效和重扫。** 下表是展示清单测试，用合成记录或文件系统适配器，不含图片解码。各端输入不同，只用于定位各自的重复工作。

| 平台和路径 | 观察结果 | 改进方向 |
| --- | --- | --- |
| [Apple 仓储](../../Sources/BackupStorage/FileBackupRepository.swift#L154) | APFS 4,000 条，首次 276.2 ms，同一仓储再读 3 次中位数 225.3 ms。缩略图标识可复用，重新列举仍需校验展示信息和排序。 | 配合 R4 按库版本共享在途读取。保留用户主动重读及文件版本检查。 |
| [桌面刷新](../../desktop/src/main/kotlin/com/memolight/desktop/DesktopWorkspace.kt#L535)和[列举](../../desktop/src/main/kotlin/com/memolight/desktop/storage/DesktopLibrary.kt#L157) | 5,000 条热读一次 240.2 ms，另一轮取消后仍走完 5,000 条，约 243.9 ms。普通切页已有缓存，快速重入、[全量重复接收](../../desktop/src/main/kotlin/com/memolight/desktop/DesktopWorkspace.kt#L293)或[仅发送后断开](../../desktop/src/main/kotlin/com/memolight/desktop/DesktopWorkspace.kt#L466)仍可能触发读取。 | 同库同版本共用进行中的扫描，逐条检查取消。按实际写入使缓存失效，断线前已提交的记录也要可见。 |
| [Android 观察器](../../android/app/src/main/kotlin/com/memolight/android/backup/BackupViewModel.kt#L787)和[清单](../../android/app/src/main/kotlin/com/memolight/android/backup/PhotoFiles.kt#L145) | JVM 运行真实 `PhotoFiles` 和等价 Flow，模拟格式识别。初次 3,000 条，约每 25 ms 插入一条，共 24 条。一次观察启动 6 次扫描，1 次结果生效，约 1,093 ms。已有结果时具备接收期保护。 | 将保护扩展到首次和强制刷新。先返回有效快照，接收结束后按最新版本补读。避免每次写入都取消并启动另一次完整遍历。 |
| [鸿蒙清单](../../harmonyos/entry/src/main/ets/storage/PhotoStorage.ets#L534) | Node 文件系统适配器执行存储实现。从 100 条开始，连续 5 轮扫描各插入一次实际提交。6 轮合计读取 615 份元数据才展示 105 条。缓存命中读取 0 份，显式刷新 105 份。 | 扫描期间的新写入记录为待更新，合并为一次后续刷新。对持续写入设置明确的首次展示时机。 |

各端共用的验收原则是一次只运行一个同库扫描，有可用结果就保留，换库后忽略旧结果。无变动切页不重复读，写入停止后最终清单与磁盘相符。**展示缓存只用于呈现，不能据此跳过接收库的长度、摘要与格式检查。**

### 3. 先测实际负载再决定的优化

- **重复预览。** Android [草稿和结果行](../../android/app/src/main/kotlin/com/memolight/android/ui/MemolightApp.kt#L422)分别实例化[缩略图和名称查询](../../android/app/src/main/kotlin/com/memolight/android/ui/SelectionReview.kt#L85)。同一选片发给八台后，如果草稿和八个完成结果同时存在，第一张图可能对应九组请求。桌面[工作台](../../desktop/src/main/kotlin/com/memolight/desktop/WorkbenchPage.kt#L147)逐行组合，[预览](../../desktop/src/main/kotlin/com/memolight/desktop/SelectionPreview.kt#L51)仍需读取文件属性。建议先统计实际请求、解码次数和滚动帧时间，按选片、资源版本与目标尺寸合并进行中的读取。撤权、换片和文件变化时失效，离屏取消，缓存设置上限。此条为代码推断。
- **Ubuntu 蓝牙轮询。** 隔离执行[传输循环](../../desktop/native/linux/NearbyBridge#L411)，模拟输入始终有数据、对端始终返回等待。1 MiB 单向数据在 244 字节分块时产生 4,298 次写和等量空读，20 字节分块时各 52,429 次。优先在真实 BlueZ 链路记录空读率、反向控制响应和吞吐，再试有上限的连续写。保证反向确认和取消仍能及时处理。[Windows 实现](../../desktop/native/windows/NearbyBridge/BluetoothPipe.cs#L84)须单测，不能套用这个数字。
- **Python 中继。** [转发循环](../../Relay/server.py#L116)对每块 `drain` 设置超时。CPython 3.9.6 用内存替身和 4,096 个 64 KiB 块交替测 5 轮，原路径创建 4,099 个任务，中位 220.67 ms。仅在实验里移除写超时的下界对照为 3 个任务、5.96 ms。没有套接字、TLS 和慢读者，不能把差值当作线上收益。先采集部署版本的 CPU、队列和背压，再评估超时调度。保留写超时、头部限长、流量控制和会话清理。

## 四、验证记录与实施顺序

| 层次 | 本轮实际执行 | 适用范围 |
| --- | --- | --- |
| Swift / XCTest | 本机真实中继、Bonjour 和请求过期测试，22 个 XCTest、116 个 Swift Testing 用例通过。主套件另有 4 项按环境跳过，两个性能用例和两个 Android 互通方向已分开通过。 | Release 测试进程。另用独立测试程序跑 R1、R4、R6。 |
| Kotlin / JVM | JDK 21，协议 34 项、Android 应用本地单测 27 项、桌面 42 项通过。桌面另有 11 项跳过。 | macOS 上的 JVM 和本地单测。R2、R3、R5 均使用独立测试程序。 |
| ArkTS 相关逻辑 | Node 主套件 64 项通过，1 项按条件跳过。另跑 Swift、Kotlin 主机与鸿蒙协议的 TLS 互通通过，覆盖有条件的 Swift 主机用例。 | Node 适配环境，未启动鸿蒙设备。 |
| 中继和原型 | Python 单测 5 项通过。本机 Python 中继参与真实 TLS 传输。Chrome 原型脚本通过焦点、确认、选片、重试和多设备检查。 | 本机测试证书和模拟网络延迟。原型使用样张。 |

**构建与诊断**　直接执行 `swift build --build-tests -c release` 时测试目标未能解析兼容的 `BackupStorage` 模块。改用 `swift test -c release -Xswiftc -enable-testing` 构建后完成验证。Gradle 在应用与协议、桌面与协议组合时均报告 Kotlin 插件重复加载，构建成功。可在[根工程](../../android/build.gradle.kts)集中声明插件并按需应用，保留[当前版本](../../android/settings.gradle.kts#L7)，分别复测两种组合。Chrome 无头检查出现显示链路警告，脚本断言通过。

核对本轮 14:55 至 15:12 的诊断目录，未发现光影拾记、测试工具或模拟器服务新增意外崩溃记录。主动注入一次无响应的 `sleep` 子进程，约 15:02 由附近查找超时逻辑终止，测试程序正常退出。业务影响是 R5 所述的等待状态滞留。没有执行产品修复，尚无修复后复测。

**未覆盖**　本轮没有重建或操作 Mac、iOS、Android、鸿蒙原生安装包，未在 Windows 和 Ubuntu 桌面实机验证。真实移动盘、云端照片提供方、实体 BLE / NFC、真实 Tailnet、公网中继、无线传输、UI 帧时间和移动设备峰值仍需对应环境。独立复现程序仅用于本地审查，尚未加入仓库回归套件。

**建议执行顺序**

1. 先为 R1、R2、R3 保留能在当前实现上失败的最小回归用例，再修复原件身份、库身份和发送许可。分别验收“不会发错照片”“不会在失效位置建库”“单台退出不阻塞其他设备”。
2. 同步处理 R4、R5 的可恢复状态，补 R6 至 R8 的动作和错误归属测试。以设备和批次身份为边界，逐步删除重复的可写状态。
3. 用相同输入复测失败进度、清单重扫和预览请求。将改动前后中位数、累计分配、峰值和临时空间分列记录。
4. 最后用真实高延迟链路和跨版本组合判断是否值得扩展协议。保持配对、逐批确认、提交后回执和独立去重规则。
