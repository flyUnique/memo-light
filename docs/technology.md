# 技术选型

## 当前技术栈

| 范围 | 当前选型 | 选择依据 |
| --- | --- | --- |
| 原生 App | Swift 6 语言模式、SwiftUI、Observation | 共享备份状态和大部分界面逻辑。Mac 工作台与 iPhone 导航按各自平台呈现，系统权限和选择器由平台代码处理。 |
| 工程与模块 | `Memolight.xcodeproj` 和仓库内的 Swift Package | Xcode 管理两个应用目标的打包、签名与权限。SwiftPM 管理核心、来源、仓储、局域网模块及各自测试。 |
| 照片来源 | iPhone 用 PhotoKit 读取授权的本地原件。Mac 用 `NSOpenPanel` 和文件 URL | 通过平台选择器取得用户授权。封装为 `PhotoSource`，现有备份流程可继续支持新的来源。 |
| 配对和传输 | Network framework、Bonjour、TCP、BLE L2CAP 和 TLS 1.3 | 按邀请通过 Bonjour、Tailscale、公网中继或蓝牙连接 Mac，手机校验设备证书。同一条连接允许两端轮流发起备份。 |
| 公网中继 | Python 标准库 asyncio 和 ssl | 独立进程管理有时效的会话并按块转发。端侧验证中继证书，设备间 TLS 在转发通道内独立建立。[部署指南](../Relay/README.md) |
| 局域网身份 | Security、Swift Certificates 的 `X509`、应用沙盒文件 | Mac 将 P-256 私钥和自签证书保存在仅属主可读写的本地文件中，建立连接时载入内存。加入端核对邀请中的证书指纹。iPhone 使用同类沙盒文件，Android 证书身份由应用 Keystore 提供。 |
| 本机配置 | Apple SDK 自带的 SQLite，通过 Swift 的 `SQLite3` 模块访问 | Mac 将目录授权和可复用的渠道参数交给 `LocalConfigurationStore` 管理。CryptoKit AES-GCM 加密中继访问密钥，认证数据绑定服务器地址和端口。事务用于导入旧值和提交更新。[SQLite 事务](https://www.sqlite.org/lang_transaction.html) |
| 校验和存储 | CryptoKit SHA-256，ImageIO/Uniform Type Identifiers，Foundation 文件 API，Darwin 独占重命名 | 保留原始字节并按内容去重。单张照片及其元数据在同一卷上一次提交，存储格式可独立演进。 |
| 浏览和导出 | ImageIO 缩略图，Mac 通过 Finder 或系统默认 App 打开，iPhone 通过 Quick Look 和 `ShareLink` | 可复用系统的图片查看和分享能力。缩略图与原件传输分开，导出由用户发起。 |
| 测试 | XCTest、Swift Testing、Xcode 构建 | 用临时文件库和真实 TLS 本机回环测试覆盖存储、配对、批准和重试。 |
| 交互原型 | 单个 HTML 文件、本地样张、内联 CSS 和 JavaScript | 可以直接在浏览器打开。原型数据由浏览器管理，原生端使用系统权限、照片和真实连接。 |

平台 API 选型依据见 [Apple 局域网权限技术说明](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy)、[Apple 局域网 TLS 身份](https://developer.apple.com/documentation/network/creating-an-identity-for-local-network-tls)、[PhotoKit 资源访问](https://developer.apple.com/documentation/photos/phassetresourcemanager)和 [Swift Certificates](https://github.com/apple/swift-certificates)。

## 关键取舍

| 决策 | 选用的方案 | 当前取舍 |
| --- | --- | --- |
| 原生双端 | SwiftUI 搭配平台 API | 两端共享协议和领域逻辑。相机、照片、Finder 和目录授权留在平台边界，便于逐端验证。 |
| 文件传输 | 局域网、Tailscale、自建公网中继、BLE L2CAP | 局域网使用 Bonjour／NSD。附近备份时，Apple 使用 Network.framework 的点对点 Wi-Fi，Android 通过系统本地热点建立同一局域网。Tailscale 借助用户已有的虚拟网络，公网中继由两端主动连接。蓝牙渠道用 BLE L2CAP 承载设备 TLS 流量。 |
| 照片备份库 | 按内容摘要组织文件和 JSON 元数据 | 可用 Finder 检查原件，索引可重建。未来需要跨照片查询时可从已提交的文件生成索引。 |
| 重试 | 以单张照片为单位重新查询、传输或跳过 | 断线后的未完成照片从头发送。当前把长度、摘要和接收端发布作为一致性条件。 |
| 会话帧 | 限长控制消息加二进制块 | 状态和错误可单独验证。维护会话协议版本，并用协议测试固定互操作和拒绝行为。 |

## 版本与依赖

- Apple 蓝牙使用 Core Bluetooth，Mac 沙盒开启蓝牙权限，手机首次使用时申请系统权限。iPhone 真机 NFC 需要签名描述文件包含 `com.apple.developer.nfc.readersession.formats` 的 `TAG` 能力。 [Apple Core Bluetooth](https://developer.apple.com/documentation/corebluetooth/cbl2capchannel) · [Apple NFC 标签会话](https://developer.apple.com/documentation/corenfc/nfctagreadersession)

- 部署下限是 macOS 14 和 iOS 17。`Package.swift` 声明 SwiftPM 工具版本 6.0，当前锁定依赖中 `swift-crypto` 的清单要求 Swift 6.2，因此构建工具链下限按 Swift 6.2 管理。
- 直接依赖只有 `swift-certificates`，声明从 `1.13.0` 起。实际解析为 `1.21.2`，传递依赖为 `swift-asn1 1.7.5` 和 `swift-crypto 5.2.0`。`X509` 链接到 Apple 端的 `BackupLAN`，用于创建本机证书。
- SwiftPM 和 Xcode 均有 `Package.resolved`。更新依赖时核对两份锁文件的版本与修订一致，再重跑测试和双端构建。
- 当前验证工具链为 Xcode 27.2 和 Swift 6.4.2。部署下限由工程配置声明，目标构建和最低版本设备实测分别记录。

## 验证入口

```bash
swift test
MEMOLIGHT_TEST_BONJOUR=1 swift test
python3 -B -m unittest discover -s Relay -v
scripts/test-relay.sh
xcodebuild -project Memolight.xcodeproj -scheme 'Memolight Mac' -destination 'platform=macOS' build
xcodebuild -project Memolight.xcodeproj -scheme 'Memolight iOS' -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build
xcodebuild -project Memolight.xcodeproj -scheme 'Memolight iOS' -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build
```

默认测试在独立的临时目录中验证配对身份的首次创建、权限和复用。第二条命令额外启用本机 Bonjour 检查。iOS 构建命令验证编译与打包，安装和真机联调还需要签名、设备与局域网。相关数据兼容性见 [架构设计](architecture.md)。

可以用 `swift test --filter BackupRunnerTests` 检查核心备份编排，用 `swift test --filter ProtocolCompatibilityTests` 核对局域网协议与二维码格式。运行 `swift test --filter BackupReplayTests` 可在本机真实 TLS 回环上复核同一次连接来回传输，以及两个方向的丢失回执与重试，运行 `swift test --filter BackupModelTests` 可检查重新配对后的界面状态。`BackupAppModel` 是 SwiftPM 在测试时编译同一份 `Apps/Backup` 源码的内部目标。 [架构对比与测试分层](architecture-comparison.md)

### 性能验证

先记录受影响的用户操作和瓶颈，再选取对应指标。用同一设备或运行时、构建模式、样本与测量方法比较改动前后。网络测试同时记录接入方式，图库测试区分首次读取和重复打开。重复测量时写明次数并报告中位数。样本和工具应可复现。

| 改动范围 | 主要验证 |
| --- | --- |
| 原件读写、格式校验、传输与缓冲 | 用同一份大样图完整双向收发并重发，核对接收字节或摘要、去重结果、完整操作耗时和进程峰值内存。修改块处理时覆盖满块和尾块。格式校验和缓冲分配可另测各自阶段。 |
| 图库清单、缩略图与选片 | 用同一批样片核对首次打开、重复打开和提交新原件后的刷新。检查展示缓存失效、失败重试和长列表滚动。 |
| 发现、连接与进度反馈 | 记录发起查找至首次可操作结果的时间、取消后的资源释放，以及传输期间的操作响应。涉及实体链路时明确设备、渠道与测试条件。 |

报告区分进程峰值内存、累计分配和单阶段耗时。回环、桌面 JVM、模拟器和实体设备分别记录。采集条件不足时注明覆盖边界。 [现有性能回归样例](audits/2026-12-02-performance-and-ux.md)

### 附近 Wi-Fi 验证

- 本机核对 Bonjour 的客户端与监听器参数，显式地址和中继继续使用常规连接。通过发布的 Bonjour 服务配对后，在同一 TLS 连接验证双向发送、拒绝与重发去重。
- Mac 独立测试包确认了附近 Wi-Fi 提示和「生成配对码」入口。iOS 模拟器确认了附近提示，Android API 37 模拟器完成权限拒绝、再次授权、热点开启、凭证显示、关闭和系统租约释放。原型和三端应用包内的图文指南也已核对。
- 2026-12-02 17:05 至 17:07 本机测试中，iOS 模拟器运行期间出现六次系统服务异常退出，涉及 `intelligencetasksd` 四次和 `AppIntentsLiveEntityService` 两次。主动关闭模拟器时，`dtdeviceinfod` 与 `maild` 各有一次系统停止超时记录。应用进程在关停前保持运行，配对页复查通过。Mac 首次辅助检查超时，打开独立测试窗口后复查成功。Android 测试期间的崩溃与无响应日志为空。
- 实体 Mac 与 iPhone 的无路由器点对点传输，以及 Mac 实际加入 Android 本地热点后的双向备份，仍需要两台实体设备验证。 [Apple 网络 API 选型](https://developer.apple.com/documentation/technotes/tn3151-choosing-the-right-networking-api) · [Android 本地热点](https://developer.android.com/develop/connectivity/wifi/localonlyhotspot)

### 蓝牙与 NFC 验证

2026-12-02 在 Mac 本机、iOS 27.2 模拟器和 Android API 37 模拟器验收。

| 层级 | 结果 |
| --- | --- |
| 自动化 | Swift（含 Bonjour 与 Swift 中继回环）和 Python 中继回归通过。Swift 和 Kotlin 共用附近邀请与校验码夹具，核对未启用附近配对时拒绝、双端确认、双向备份、拒收和重复内容跳过。Swift Mac 主机与 Kotlin/JVM 通过本机替代蓝牙字节流双向发送 112,562,552 字节 JPEG，核对接收原件摘要和重复发送结果。Apple 蓝牙桥以替代流验证双向有界读写和半关闭，NFC 标签解析覆盖空标签、已有标记及外部内容。 |
| 构建与资源 | Mac、iOS 模拟器、未签名 iOS 设备 build 和 Android 调试 APK 构建通过。Android 协议与应用单元测试通过，Lint 无错误，APK v2 签名验证通过。三个安装包内的指南、样式和配图与仓库资源一致。 |
| 实际界面 | Mac 前台测试窗口核对了局域网的「生成配对码」「开启附近配对」及蓝牙的「开始蓝牙配对」。iOS 模拟器显示查找入口和 NFC 菜单。Android 模拟器验证了权限拒绝、重新授权、空结果、取消和 NFC 不可用提示。原型在 1040 和 640 CSS px 验证了启用蓝牙、取消后重试、NFC 发现、双端核对和工作台卡片位置。 |
| 实体无线与签名 | Mac 与 iPhone、Mac 与 Android 的 BLE 广播发现、关闭 Wi-Fi 后双向收发及实体 NFC 标签读写待联调。iOS 真机安装需要含 NFC Tag Reading 能力的签名描述文件。 |

17:20:06，Mac 临时蓝牙桥测试辅助程序 `BridgeCheck` 在清理时因重复恢复测试 continuation 退出一次。修正测试夹具并手动重启后，双向字节和半关闭检查通过。17:26:53，iOS 模拟器的 `AppIntentsLiveEntityService` 异常退出一次，光影拾记进程保持运行并完成界面截图。主动关闭模拟器时，`chronod`、`dmd`、`icloudmailagent`、`tccd`、`maild` 共记录五次系统服务退出超时。Mac、iOS 和 Android 本轮应用诊断中未发现光影拾记崩溃。

### 附近配对交互与 Android 性能复验

2026-12-02 在本机、桌面 JVM 和模拟器验证。探测、接收与重发保留证书核对、双方确认、逐批授权和接收端原件校验。

| 检查 | 结果 |
| --- | --- |
| 原型与本机界面 | Chrome 10 项检查通过，覆盖 1040、640、390 和 320 CSS px、两种外观、扫码取消、附近邀请失效续开及两个发送角色的中断恢复。Mac 前台测试包在 1040 和 640 pt 确认可操作的配对入口。iOS 27.2 模拟器显示附近入口和 NFC 菜单。Android API 37 模拟器在同一应用进程两次打开备份库，均显示正确的空库。 |
| 自动化与构建 | Swift 测试含 Bonjour、中继回环、广播失效与旧回调隔离。Python 中继 5 项、Android 应用 10 项和 JVM 协议 15 项通过。Mac、iOS 模拟器、未签名 iOS 设备构建与 Android 调试 APK 通过。Android Lint 无错误，三端包内指南通过一致性检查。 |
| 大图回环 | 用 112,562,552 字节样图交错验证 Swift Mac 与桌面 Kotlin/JVM 的局域网回环，旧版与缓冲优化版各三次。拒收、双向收发及重发去重均通过。Kotlin 测试进程峰值内存占用中位数从 159.2 MiB 降至 103.6 MiB。另用替代蓝牙字节流验证一次附近 TLS 回环。 |
| JPEG 扫描 | 对同一 112,562,552 字节样图在桌面 JVM 交错运行旧版和新版，两次预热、各五次测量。结构扫描中位数从 599.9 ms 降至 70.6 ms。此阶段计时排除系统图片解码、网络与磁盘提交。 |
| 展示清单 | 1000 条合成记录各重复读取五次。桌面 JVM 中位数从 127.9 ms 降至 0.029 ms，计时排除界面布局与图片解码。 |
| 接收缓冲分配 | 读取 2048 个 64 KiB 正文帧的 JVM 线程累计分配从 134,338,512 字节降至 163,904 字节。完整往返的进程峰值另见大图回环。 |

本轮未发现光影拾记意外退出。17:39:57 主动关闭 iOS 模拟器时有五条系统服务停止超时记录，分别为 `chronod`、`dmd`、`filecoordinationd`、`swcd` 和 `tccd`。关停前已核对应用进程与截图。实体蓝牙发现、广播中断恢复、无线吞吐和手机性能仍待真机测试。

### 手机互传验证

2026-12-02 在本机、iOS 27.2 模拟器和 Android API 37 模拟器完成验证。

| 层级 | 结果 |
| --- | --- |
| Android 主机与 Swift 客户端 | 局域网、局域网附近发现、蓝牙、Tailscale 与公网中继各在一次连接内完成拒收、双向原件收发及双向重发去重。局域网、蓝牙和中继用 112,562,552 字节 JPEG。蓝牙通过受控回环字节桥替代电波，附近发现和 Tailscale 使用回环端点。中继运行实际 Python 服务，以测试 CA 验证外层 TLS。附近路径也在两端比对了校验码。 |
| iOS 模拟器 | 应用沙盒生成保密的签名身份。邀请端核对本次桥接的回环来源后，经限长测试字节流建立 TLS。两端拒收、交替发送、重发一批，并逐字节核对落盘原件。另测试虚拟地址无法绑定时的 Tailscale 回环创建路径。 |
| Android 模拟器 | 实际应用创建局域网 TLS 与 NSD 邀请，显示二维码，取消后恢复创建入口。流程内应用进程保持运行。 |
| 原型与构建 | Chrome 验证手机创建和加入、两部手机轮换发送、蓝牙邀请经 NFC 入口加入，以及填写远程设置后使用 Tailscale 和公网中继。Mac、iOS 模拟器、iOS 未签名真机目标及 Android 调试构建通过，三个 App 包内指南与仓库一致。 |
| 回归 | Swift 测试含 Bonjour、中继回环、蓝牙桥来源和远程邀请码保持。Swift 主机与 Kotlin 加入端的大图局域网回归通过。Android 应用 13 项和 JVM 协议 21 项通过。Lint 无错误，APK v2 签名通过。 |

iOS 模拟器的 `AppIntentsLiveEntityService` 在 17:59:54 和 18:05:06 各退出一次，两轮应用测试均通过。两轮主动关停共记录六条系统服务退出超时。Android 模拟器在 17:59–18:00 启动期间共七条系统或后台进程无响应记录，首次界面检查遇到 System UI 提示。待系统恢复后，同一模拟器通过二维码创建和取消复测。应用诊断未见意外退出。

实体手机之间的局域网、Apple 点对点 Wi-Fi、Android 本地热点、BLE 和 NFC，真实 Tailnet 及部署后的公网中继待设备联调。平台监听使用 Android 系统 VPN 接口或 iOS 的限定回环。 [Tailscale Android 后端](https://github.com/tailscale/tailscale-android/blob/main/libtailscale/backend.go) · [Tailscale 设备互通](https://tailscale.com/docs/how-to/connect-to-devices)

### 多设备备份验证

| 层级 | 2026-12-02 验证结果 |
| --- | --- |
| Swift 回环与中继 | 启用 Bonjour 的 Swift 和实际中继回环均通过。两个接收端独立确认，一台拒收后只重试该台。单独断开并重新配对后保留设备行和另一条连接。两端重发均独立去重。TLS 回环覆盖两批上限、蓝牙排队和繁忙回执。原件仍在加载时断开一台设备，排队设备立即获得发送位置。 |
| 大图回环 | 用同一份 112,562,552 字节 JPEG 完成两台接收端的接收、重试和重发，核对入库摘要和文件数量。`/usr/bin/time -l swift test --skip-build` 运行该用例时报告最高常驻集约 154.6 MiB，峰值内存占用约 21.2 MiB，包含本机测试进程开销。核心用例单独核对一份快照只计算一次摘要、两个正文读流分别关闭，以及最后一个读流关闭后释放快照。 |
| Swift 与 Kotlin 互通 | Swift 和 Kotlin 分别担任邀请端。两次实际 TLS 局域网回环均通过逐批拒绝、交替发送和重发去重。 |
| Mac 原生界面 | 1040 × 720 pt、深色、默认字号，用独立签名测试包和两个本地 Bonjour／TLS 对端验证逐台确认。添加设备后取消保留原有连接，再添加成功时显示两个设备行。单独断开及重新配对第二台不影响第一台。应用和测试对端正常退出。文件选择面板已打开，界面自动化未完成选片，发送结果由回环测试核对。 |
| iOS 模拟器 | iOS 27.2 运行三项 `MobilePairingTests` 均通过。应用通过两套独立的蓝牙替代字节桥建立两条证书固定的 TLS 会话，同一选片在两库中逐字节核对。iOS 真机目标的未签名构建通过。 |
| Android 构建与回归 | 应用 18 项、JVM 协议 22 项通过。回归包含两个 TLS 接收端独立拒收与重试、断开后释放发送位置和最后一个读流关闭后释放快照。Lint 无错误，调试 APK 的 v2 签名验证通过。 |
| Android 模拟器 | API 37、约 411 × 914 dp、浅色、默认字号。最终 APK 通过两次独立邀请码与 Kotlin TLS 对端配对，使用系统选片器选一张 163,107 字节 JPEG。一台接收、一台拒绝后，仅拒绝设备收到重试。两端邀请次数分别为 1 和 2，落盘文件与原件逐字节一致，应用缓存没有残留的原件暂存文件。另已核对断开第二台保留第一台连接和两台结果。 |
| Chrome 原型 | 1040 × 720 CSS px 的浅色 Mac 验证了拒收、指定设备重试、断开并重新配对后的去重。640 × 900 CSS px 的深色手机使用 20 px 正文字号，验证两个渠道并行、NFC 发现和第三台设备的备份库。390 × 844 CSS px 的浅色手机验证第二条蓝牙批次排队。 |

18:26:01，iOS 模拟器启动时 `PosterBoard` 异常退出一次。随后光影拾记通过三项测试，18:33 复测再通过三项。18:26:21 自动关停时，`chronod`、`generativeexperiencesd`、`nanoprefsyncd`、`siriactionsd`、`tccd` 各记录一次退出超时。18:33:22–23 的第二次关停时，`chronod`、`geoanalyticsd`、`icloudmailagent`、`tccd` 各记录一次退出超时。两轮应用诊断未见异常退出。

18:25:59–18:26:22，Android 模拟器启动时 System UI、输入法、Android System Intelligence、Google 搜索后台、电话与权限控制器共记录六次无响应。其中一次 System UI 提示挡住界面。18:26:23，Nexus Launcher 异常退出一次。等待系统恢复后，同一模拟器通过完整收发。安装最终 APK 后系统更新页短暂盖住应用，首次复测的测试脚本提前退出。页面恢复后重新执行，配对、选片、两端校验和针对拒收设备的重试均通过。应用和对端测试进程没有异常退出。

实体设备之间的多设备局域网、蓝牙、真实 Tailnet 和部署后的公网中继待联调。

## 维护应用内使用指南

Mac 和 iPhone 的 WKWebView、Android 的 WebView 和鸿蒙的 ArkWeb 从安装包中的 `UserGuide` 目录读取同一份 HTML、样式和配图。原型直接打开仓库内的同一份 HTML。更新正文时编辑 [使用指南](user-guide.md)，再从项目根目录生成阅读页面。Xcode 和 Android 构建直接复制，鸿蒙由 `scripts/package-harmonyos.sh` 准备 rawfile 资源。中继部署步骤供管理员在仓库查阅。[中继部署说明](../Relay/README.md)

```sh
python3 -m venv .build/guide-tools
.build/guide-tools/bin/python -m pip install 'markdown-it-py==3.0.0'
.build/guide-tools/bin/python scripts/render-user-guide.py
.build/guide-tools/bin/python scripts/render-user-guide.py --check
```

将 Markdown、对应 HTML 和新增配图一起提交。新指南截图放在 `docs/guide-images/`，所有原生目标复制整个目录。共用预览图放在 `docs/previews/`，新增引用时应核对两个 Apple 目标的 `Copy UserGuide/previews` 阶段、Android 的 `prepareBundledAssets` 任务和鸿蒙打包脚本。验收发行包时，可把包内的 `UserGuide` 目录作为 `--check` 的参数，逐项核对生成页面、样式和全部配图。

## 原生实测的崩溃处置

1. **启动前记下测试边界。** 记录开始时间、目标设备或模拟器、应用和辅助程序标识。对新工具先验证最小操作，例如让 PhotoKit 辅助 App 在目标 iOS 版本上完成启动并读出一份已知样片。断线恢复用例提前注明要主动终止的进程、时机和预期落盘状态。
2. **首次意外退出时保留现场。** 记录退出码或信号、触发动作、最后一条相关日志。通过 `simctl launch` 启动时还要检查返回的应用 PID 是否仍在运行，启动命令成功只表明系统接受了请求。修正原因后先单次复测，再恢复该步骤。若改走「复制配对码」，记录该入口的结果，截图识码与相机扫码各自保留实际验证状态。
3. **按证据归属。** 用起止时间筛选本次新增的 `.ips`，结合进程名、应用标识、父进程及故障线程，区分光影拾记、测试辅助程序和模拟器系统服务。可从 macOS 的 `~/Library/Logs/DiagnosticReports/`、相关模拟器日志及 Xcode 的 `.xcresult` 取证。系统弹窗与报告只有时间相关性时，注明归属待确认，分别记录可确认的报告数和弹窗情况。
4. **交付时核对功能和异常。** 在摘要中列出与测试相关的意外退出次数、影响的用例、修复或替代动作、实际复验结果。丢失回执等故障注入单独对照预期结果。测试备份时，以接收端文件数量及原件字节或摘要核对结果说明数据影响。保留必要的脱敏证据，结束本轮测试实例。[工程约束](../AGENTS.md#原生实测中的异常退出) · [一次本地实测的诊断记录](audits/2026-12-01-local-acceptance.md#测试期间的崩溃提示)
