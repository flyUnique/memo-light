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
