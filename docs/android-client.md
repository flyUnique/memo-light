# Android 客户端实现方案

Android 可创建或加入手机间的邀请，也可加入 Mac 创建的邀请。扫码可使用局域网、Tailscale 和公网中继，附近发现使用局域网或蓝牙。两端确认配对后都可以发起备份。

Android 已接入扫码和粘贴配对、附近发现、蓝牙传输、NFC 标签读写、逐批确认、双向备份、单张进度、备份库及共用的图文指南。

在「设置」分别保存 Tailscale 和公网中继参数，回到「备份」选择本次邀请渠道。配对卡显示二维码有效期。在设置、图库或指南收到来件时，点「查看接收请求」才进入当前批次。

「已配对设备」按本次连接显示设备和渠道。添加设备保留已有连接与选片。一次发送可选择多个已配对设备，各接收端独立确认和去重，拒收或发送失败时可逐台重试。当前备份页同时最多处理两批，其中蓝牙最多一批。断开连接后重新配对。

## 模块与技术

开发包最低支持 Android 10（API 29），使用系统 TLS 1.3。最低系统版本与发布时的目标 SDK 分开设置。[Android 10 的 TLS 支持](https://developer.android.com/about/versions/10/behavior-changes-all)

| 模块 | 职责与实现 |
| --- | --- |
| `:protocol` | 纯 Kotlin/JVM。负责邀请解析、帧与 JSON 编解码、会话状态、批次确认、进度和重试语义。接收端存储与网络连接通过接口接入，便于用 JVM 测试复用协议夹具。 |
| `:app` | Kotlin、Jetpack Compose 和 `ViewModel`。提供「备份」「备份库」「设置」「使用指南」，接入相机、Android 网络服务发现、系统选片和存储。进度和批次结果从会话状态生成。[Compose 状态与架构](https://developer.android.com/develop/ui/compose/architecture) |
| 选片与发送 | 用系统 Photo Picker 多选图片，通过 `ContentResolver` 读取获准的 URI。逐张流式读取到临时快照，计算 SHA-256 后按缺失项传送。验证云端内容是否可以读取，读取失败时提示选择本机可用的原件。只有需要在应用重启后复用选片时才保留 URI 授权。[Android Photo Picker](https://developer.android.com/training/data-storage/shared/photo-picker) |
| 扫码 | CameraX 管理相机预览和图像分析，打包 ZXing 核心库在本机识别二维码。相机不可用时可以粘贴配对码。[CameraX 图像分析](https://developer.android.com/media/camera/camerax/analyze) · [ZXing 核心库](https://github.com/zxing/zxing/tree/zxing-3.5.3/core) |
| 接收与导出 | 原件先写入应用专用存储中同一卷上的临时目录。按长度、SHA-256 与 JPEG、HEIC、PNG 格式校验后原子发布，并在同摘要的并发写入中禁止覆盖。发布成功后才回执。视图提供预览和系统分享或导出，并说明卸载会移除应用专用存储。[Android 应用专用存储](https://developer.android.com/training/data-storage/app-specific) |

## 选片、调度和接收结果

- [SelectedPhotos](../android/app/src/main/kotlin/com/memolight/android/backup/PhotoSelection.kt) 在当前会话内保存 URI 引用。草稿和各设备上次提交的选片分别持有。每次明确重新选片产生新的选片身份。同一选片在首次成功准备时由 [SharedPhotoSnapshots](../android/protocol/src/main/kotlin/com/memolight/protocol/MultiRecipientResources.kt) 逐项登记摘要与长度，后续发送、重试及重发均复核。若内容变化，该项在发出查重请求前失败。可重试的选片保留描述符，临时原件在最后一个借用者结束后删除。
- 首次发送仍然由接收方逐批确认后才读取原件。若上次被拒、设备忙或读取失败，仍有条目没有可比较的摘要，再次提交前显示「核对上次选片」。确认时重新检查当前选片、每台目标、连接和批次身份。系统返回的名称可能是别名，预览仅用于辅助核对。
- 每台设备的一次发送持有独立的 `OutgoingTransfer`，包括排队、运行和取消。工作台在同一串行调度器上调用 `run` 和 `cancel`。断开时先使旧任务失效，立即归还许可，后台关闭源流并取消系统查询。旧读取尚未返回时，同一选片的其他目标能接手准备。系统提供方可能延迟响应取消，应用最多允许四个当前或尚在退出的读取同时占用后台资源。业务上仍是每页八台连接、同时两批、其中蓝牙最多一批。
- [BatchProgress.classification](../android/protocol/src/main/kotlin/com/memolight/protocol/BackupPhoto.kt) 统一判定未完成、全失败、部分失败、全部已备份和完成。单张全部确认但仍缺批次最终确认时，界面保留中断和重试。失败下标按发送端选片顺序在本地记录，每次进度只公开已经写入的只读前缀。原件变化和发送方临时存储不足分别记为 `CHANGED` 与 `STAGING`，不增加线上错误码。
- [LibraryObserver](../android/app/src/main/kotlin/com/memolight/android/backup/LibraryObserver.kt) 合并写入通知。首次加载和显式重试都允许先显示一份可用清单，接收结束再按最新版本更新。切离页面取消未完成的遍历。选片预览按选片和位置共享同一读取，最后一个订阅者离开时取消，最多复用 24 个预览。回到前台、再次核对或更换选片时重新读取相应数据。
- Android 和桌面共用根工程中的 Kotlin 插件。仅包含 `:app` 时加载 Android Gradle 插件，保留纯 JVM 构建入口。新增、重新配对和满额判断使用[跨端动作场景](../Tests/Fixtures/device-actions.csv)回归。

## 小图提交与旧端兼容

[LanConnection](../android/protocol/src/main/kotlin/com/memolight/protocol/LanConnection.kt) 在双方确认的 `ready` 中声明可选字段 `commitWindow`。只有对方明确返回整数 4，发送端才在原有四张查重组内连续发出最多四张已确认缺失、每张至多 56 KiB 的原件。每张沿用 v3 的 `commit`、正文和 `endBody`，接收端逐张校验、独占发布并分别回执。同组重复摘要等前项回执后再查重。发送方逐个匹配请求标识，断线时仅保留已验证的回执。单张超过上限、字段缺失或不被识别时维持逐张等待。配对码格式、身份验证、逐批授权和备份库格式保持原样。

## 目录审查

新增独立的 `android/` Gradle 工程。保留根目录的 `Apps/`、`Sources/`、`Tests/`、Xcode 项目和 `Relay/`，现有构建入口和资源路径继续有效。跨语言夹具进入 `Tests/Fixtures/Protocol/`，Swift 与 Kotlin 按独立构建任务读取。Android 两个模块分别解决平台依赖与协议可测试性。

| 位置 | 维护内容 |
| --- | --- |
| `android/protocol/` | Kotlin/JVM 编解码、配对连接和批次协议，以及脱离设备的兼容性用例。 |
| `android/app/` | `pairing` 负责 NSD 与 BLE 发现、蓝牙连接、NFC 标签和本地热点，`backup` 负责会话界面状态和备份存储，`ui` 负责 Compose 视图。 |
| `Tests/Fixtures/Protocol/` | Swift 与 Kotlin 共享合成协议夹具。 |
| `scripts/test-android-interop.sh` | 启动临时 Swift 主机，执行 Kotlin 客户端互通用例。 |

工程现在的交付分层和版本约束见 [Android 开发规范](android-development.md)。

备份库首次进入时读取清单。原子发布完成后更新展示版本，打开的图库会在当前接收批次结束时刷新，断线后完成的发布也会使展示数据失效。清单读取失败时保留上次成功结果并提供重试。去重仍读取原件并核对长度、摘要与格式。JPEG 结构检查按 64 KiB 块扫描，仍使用系统检查图像尺寸。协议接收端只在当前读循环复用正文缓冲，先按有效长度同步写入，再读下一帧。控制帧、正文帧和回执保持原有格式。

## 与 Mac 互通

1. **先复现线上协议。** 核对邀请 v1 和 v2 与会话 v3 的版本边界。每帧为 1 字节类型和 4 字节大端长度，控制帧用 Swift 现有的带外层消息名的 JSON，数据帧传原始字节。分别保持 16 KiB 和 64 KiB 上限。先扩展现有 Swift 夹具，再让 Kotlin 双向编解码同一批夹具，覆盖 Base64、UUID、64 位文件长度与每种批次回执。[协议实现](../Sources/BackupLAN/Transport/LANWire.swift) · [兼容测试](../Tests/BackupLANTests/ProtocolCompatibilityTests.swift)
2. **局域网先跑通。** 用 `NsdManager` 发现 `_memolight._tcp`，按邀请中的会话 ID 匹配本次服务，再建立 TLS 1.3。内层设备握手核对二维码携带的 Mac 叶证书 DER 字节的 SHA-256 指纹，校验成功后才提交单次凭证。直接发现和连接在应用以 Android 17（API 37）或更高版本为目标时，需要处理局域网运行时权限。保持现有扫码后自动匹配本次会话的路径时，可按需申请 `ACCESS_LOCAL_NETWORK`。系统服务选择器是另一条授权路径，会多一步手动选设备。[NSD](https://developer.android.com/reference/android/net/nsd/NsdManager) · [局域网权限](https://developer.android.com/privacy-and-security/local-network-permission)
3. **完成会话与存储闭环。** 两端确认配对、每批确认接收、同时发起返回可重试的忙碌状态。收到正向批次结束后，在同一条连接上发回一批。重复文件按已提交原件校验后跳过。进度和当前阶段沿用同样的语义，接收端确认之前继续显示等待保存。
4. **远程接入。** Tailscale 走系统已有的 Tailscale 连接，直连 v2 邀请指定的数值地址和端口。公网中继使用外层 TLS 校验证书链和主机名，再提交单次加入票据。用临时环回桥和标准 `SSLSocket` 承载内层设备 TLS，环回只接收本次客户端 socket，跨桥复制的是设备 TLS 密文。退出或断线会关闭相应 socket。[Swift 中继客户端](../Sources/BackupLAN/Transport/RelayTunnel.swift) · [Android 中继客户端](../android/protocol/src/main/kotlin/com/memolight/protocol/RelayTunnel.kt)

## 首版验收

- 同一配对完成 Android → Mac 和 Mac → Android。每批先明确确认，接收文件与原件逐字节比较。验证拒绝、同时发起、过期邀请、错误指纹及权限被拒，并检查错误文案。
- 大图收发时持续看到当前阶段与字节进度。传输中断、写入失败及保存后回执丢失分别重试。检查未提交文件不会出现在备份库，已提交内容重发后只有一份。
- 局域网使用 Android 实体机和 Mac 实测。Tailscale 与公网中继分别在真实网络验证。各渠道均使用手动发起、逐批确认和前台操作。蓝牙与 NFC 的实体设备验收覆盖关闭 Wi-Fi 的收发和空白标签的读写。

## 2026-12-02 局域网基线验证

| 层级 | 实测结果 |
| --- | --- |
| Android JVM 测试 | 共享夹具、帧上限、指纹错误时的凭证保护、同时发起后重试、入库校验与去重通过。 |
| Android SDK 构建 | 单元测试和 `lintDebug` 完成，生成并验证调试签名 APK。 |
| macOS Swift 主机与 Kotlin/JVM 真 TLS | 同一会话先后拒绝双向批次，再双向发送同一张 112,562,552 字节的合成 JPEG，两端核对 SHA-256。Kotlin 重发时，Mac 跳过并保持一份已提交副本。 |
| 大图进程内存 | 独立桌面 JVM 进程用同一原件完成上述收发和重发。最高常驻集约 128 MiB，系统报告峰值内存占用约 95 MiB。两项数值包含 JVM 和测试进程开销。 |
| Apple 回归 | 启用 Bonjour 的 Swift 回归测试和中继回环用例通过。 |
| Android 真机 | ADB 未发现已连接设备。NSD、系统选片、权限、应用界面进度和设备端内存留待真机验收。 |

## 2026-12-02 三渠道验证

| 层级 | 实测结果 |
| --- | --- |
| Kotlin 单元测试 | v1/v2 邀请、IPv4/IPv6 Tailnet 地址、二维码帧的行填充、双向批次冲突和接收库完整性通过。 |
| 三渠道协议互通 | Mac Swift 主机与桌面 Kotlin/JVM 每个渠道在同一连接上完成 112,562,552 字节 JPEG 双向传输、双向拒绝批次、摘要校验和重复发送跳过。Tailscale 路径用测试回环替代 Tailnet 地址，同时使用实际邀请端口与 TLS。公网中继用仓库的 Python 服务和独立测试 CA，确认错误票据、不受信任的服务证书和错误主机名均被拒绝。 |
| Android 模拟器 | API 37。以测试服务在模拟器内发布 NSD，转发至 Mac 上的实际 Swift TLS 监听器。粘贴配对码后两端确认，使用系统 Photo Picker 发送样张。在同一连接中拒绝两张批次，接收一张并重发，Mac 按摘要跳过。两端落盘原件的 SHA-256 与样张一致。检查了拒绝相机后的粘贴入口、允许相机后的取景预览及离线指南。实体相机的扫码到配对仍待验收。 |
| 应用构建 | Android 调试和待签名发布 APK、Mac 与 iOS 模拟器构建通过。三端包内指南、样式和配图已逐项比较。Android Lint 无错误，剩余依赖版本和启动图标留白提示。 |
| 回归 | Swift 回归（含 Bonjour 与真实中继回环）、Python 中继测试及原型脚本语法检查通过。 |
| 实体设备及网络 | 实体 Android 相机、实体设备间局域网、真实 Tailnet 和部署后的公网中继仍待联调。 |

模拟器验证期间，16:36 有两次 `uiautomator` 辅助进程在系统尚未就绪时退出。16:39 至 16:40 的启动阶段有九条模拟器系统与后台进程 ANR 记录，其中 System UI 出现一次无响应弹窗。等待系统恢复后，光影拾记完成相机预览、配对和双向收发复测，应用崩溃日志为空。较旧的独立 D8 在构建临时 NSD 测试辅助程序时遇到编译异常，切换到已安装的 36.0.0 构建工具后通过辅助程序自检。测试辅助包与转发配置均只用于模拟器验收。


## 2026-12-12 架构优化复测

Android 调试 APK 与 8 个离线指南文件逐字节核对通过，APK v2 验签通过。JDK 21 离线执行协议 40 项、应用 35 项，全部通过。Android Lint 无错误，保留最低 API 与图标相关的 4 条既有警告。应用和协议的组合构建不再报告 Kotlin 插件重复加载。

**Android 模拟器。** 16:02 至 16:14，API 37、1080 × 2400 像素、420 dpi、默认字号、浅色。通过系统选片器将木兰照片发给真实 JVM TLS 对端。首次拒绝后改选灯塔，重试时先取消核对，确认没有新来件，再确认并按 SHA-256 验证收到木兰。向原 URI 对应的位置写入海岸照片后重发，观察到「原件已变化，请重新选择照片」，新增 0、失败 1，对端仍为木兰。新草稿随后成功发送灯塔，摘要一致。该轮应用包尚未启用小图窗口，窗口行为另由 JVM 验证。两次驱动断言分别受系统文件别名和媒体网格加载延迟影响，改为等待网格并核验摘要后通过。应用无崩溃或 ANR，主机未发现相关诊断报告。没有覆盖实体手机及真实公网、蓝牙、NFC、系统相机和设备端内存。

**取消与清单。** JVM 回环模拟 A 阻塞读源、B 占用另一个许可、C 排队，取消 A 后 350 ms 采样，原逻辑中 C 仍在等待，改用 `OutgoingTransfer.cancel()` 后 C 已获得许可。两次采样时 A 的提供方都尚未返回。图库以实际 `PhotoFiles` 读写和格式识别替身，从 3,000 条记录起每隔约 25 ms 提交一条，共 24 条。原观察逻辑和新观察器交替运行，各 3 个独立 JVM。刷新启动次数中位数从 12 降为 2，首次可见从 1,232 ms 降为 321 ms，完整显示 3,024 条从 1,232 ms 降为 1,124 ms。启动次数包含未完成的刷新。进程峰值 RSS 中位数从 154,058,752 降为 135,102,464 字节，包含造数和测试宿主。选片预览的单测以九个订阅者模拟草稿和八台设备，验证同一项只加载一次、最后一个订阅者离开后取消及缓存淘汰。

**失败进度。** 沿用[审查时的压力输入](audits/2026-12-12-architecture-review.md)，通过反射调用真实 `withFailure`，每个规模执行 3 轮。表中为当前线程累计分配中位数，含反射开销，与进程峰值分开统计。

| 全部失败的条数 | 原实现 | 只读前缀 |
| --- | ---: | ---: |
| 150 | 0.137 MiB | 0.019 MiB |
| 2,500 | 24.763 MiB | 0.335 MiB |
| 5,000 | 97.214 MiB | 0.676 MiB |
| 10,000 | 385.166 MiB | 1.344 MiB |

**真实 TLS 回环。** 用相同的原件准备、应用文件存储和 JPEG 结构检查适配器，切换优化前后的 Kotlin 协议。两端在同一 JVM 建立真实 TLS 后正向、反向和重发，旧新交替，各 3 个独立进程。每轮核对两端文件摘要、单份去重与最终暂存清空。表内总耗时分别从每个批次发起开始计时，RSS 为含两端和测试宿主的进程峰值，各列取中位数。该环境没有运行 Android 系统图片解码器。

| 输入 | 协议实现 | 正向 ms | 反向 ms | 重发 ms | 峰值 RSS 字节 | 准备后观测的最大暂存字节 |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| 112,562,552 字节 | 原实现 | 1,140 | 550 | 297 | 145,145,856 | 112,562,552 |
| 同一大图 | 当前实现 | 936 | 501 | 297 | 153,878,528 | 112,562,552 |
| 24 张，每张 54,825 字节 | 原实现 | 202 | 155 | 41 | 141,557,760 | 438,600 |
| 同一批小图 | 当前实现 | 176 | 112 | 32 | 147,701,760 | 438,600 |

本机小图首传和反向耗时中位数下降。两组 RSS 中位数略升，独立 JVM 间有波动，无法据此推断手机或远程链路收益。
