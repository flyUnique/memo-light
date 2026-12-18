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

Windows 11 和 Ubuntu 24.04 LTS 共用 Kotlin/JVM、Compose Desktop、JDK 21、JmDNS 和 SQLite。Windows 使用 MSI、DPAPI 和 WinRT。Ubuntu 使用 Debian 安装包、XDG 目录和私有本地加密密钥。两端在安装包中携带 Java 运行时，NFC 使用 PC/SC 接入外部读卡器。 [Windows 技术选型与验证](windows-client.md) · [Ubuntu 技术选型与验证](ubuntu-client.md)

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

### iOS 模拟器测试

运行 [iOS 测试脚本](../scripts/test-ios-simulator.py) 前，用 `xcrun simctl list runtimes` 检查 iOS 26.5 是否已安装。缺少时可在 Xcode 的 Components 设置中添加，或在 Apple Silicon 主机上执行 `xcodebuild -downloadPlatform iOS -buildVersion 26.5 -architectureVariant arm64`。保留现有 SDK 和其他运行时。 [Apple 的组件安装说明](https://developer.apple.com/documentation/xcode/downloading-and-installing-additional-xcode-components)

```sh
scripts/test-ios-simulator.py --check
scripts/test-ios-simulator.py
python3 -B -m unittest discover -s Tests/SimulatorTests -v
```

默认使用 `Memolight QA (iOS 26.5)`。首次运行创建 iPhone 17e 并导入仓库的湖景样张。仅在首次创建或显式指定 `--request-photos` 时，测试宿主会在相册权限尚未决定的情况下请求访问。请在 Device Hub 中选中这台测试设备，在光影拾记的系统弹窗中为**测试相册**选择「允许完全访问」。用例会检查实际授权并读取样张。脚本不修改系统权限数据库。有限访问和拒绝授权另测。

若首次启动因系统服务异常中止，先核对报告。导入样张后会保留该设备，查清原因后可运行 `scripts/test-ios-simulator.py --request-photos` 完成首次授权。后续直接运行默认命令即可，无需打开 Device Hub。也可传入已有普通 JPEG 或 PNG 样张和完整相册授权、已关机的专用测试设备 UDID。

先用当前 SDK 执行 `build-for-testing`，再启动选定设备，串行执行 `test-without-building`。脚本核对 XCTest 退出码和 `.build/ios-tests.*/Tests.xcresult`，检查相册选片和三项配对测试。无测试、少于四项、失败、跳过或发现该设备及主机 CoreSimulator 共享服务新增异常退出均不算通过。共享服务报告单独标记，可能涉及同时运行的其他模拟器。脚本只关闭本次启动的设备，不自动重试。新建后默认观察 65 秒，复用时默认观察 12 秒，诊断复测用 `--observe-seconds 65` 覆盖历史复发时间。

iOS 27.2 模拟器构建 `24B8117` 的系统服务在应用启动前即可触发 XPC 断言，脚本在启动前排除该构建。直接从 Xcode 运行时需手选测试设备。其他构建可指定 UDID 单独验证。详见[故障诊断和复验](audits/2026-12-12-ios-simulator.md)。

### 微信小程序

执行 `scripts/package-wechat.sh`，使用 WASI SDK 35 将 Mbed TLS 3.6.8 的 TLS 1.3 客户端编译为 Wasm，同步 v3 会话和品牌主图。工程放在 `wechat/`，生成物留在工作区。微信平台接口集中在主线程，传输、哈希和照片格式校验交给 Worker。[构建、依赖和互通测试](wechat-client.md)

### 网页传输

Mac 通过 SwiftPM 资源，Windows 和 Ubuntu 通过 JVM 资源打包 `Sources/BackupLAN/Web/index.html`。电脑提供 TLS 1.3 上的 HTTPS 和 WSS。入口使用 [URL 片段](https://developer.mozilla.org/en-US/docs/Web/URI/Reference/Fragment)，HTTP 请求不携带邀请凭证。浏览器先由用户核对证书，再按 [WebSocket 标准](https://www.rfc-editor.org/rfc/rfc6455.html) 连接。页面只允许内容摘要匹配的[内联脚本](https://developer.mozilla.org/en-US/docs/Web/HTTP/Reference/Headers/Content-Security-Policy/script-src)、页面自身创建的 Worker 和本机 WebSocket。每个数据块最多 64 KiB，控制帧最多 16 KiB。浏览器没有原生端的证书固定接口，不能用页面中的参考指纹代替对浏览器证书的独立核对。

`swift test --filter WebTransferTests` 覆盖 Swift 主机。`node --test scripts/test-web-client.mjs` 验证网页客户端。需要桌面浏览器联调时，先在可运行 Chrome 的 macOS 桌面执行 `node scripts/test-web-transfer.mjs --self-test`，确认正常退出且输出 `Chrome driver ready`。再执行 `MEMOLIGHT_TEST_WEB=1 swift test --filter WebBrowserTests`。该测试使用独立临时 Chrome 配置，仅允许测试证书的公钥，覆盖实际 HTTPS 首页、WSS 双向发送、拒绝、原件比对、混合批次重试和中断后的下载。生产代码不会更改浏览器信任设置。详见[网页传输实测记录](audits/2026-12-12-web-transfer.md)和[全端回归与 PNG 校验开销](audits/2026-12-12-full-regression.md)。

网页性能复测使用同一份原型样张构造 16,940,323 字节的 JPEG。先独立运行上面的 Chrome 驱动自检，再用 `MEMOLIGHT_TEST_WEB=1 MEMOLIGHT_WEB_BENCHMARK=1 swift test -c release --filter WebBrowserTests`。`Web timing` 的四个毫秒值依次是网页接收、重复接收、网页发送、重复发送，测量从浏览器发出动作到本批完成。`hostMaxRSS` 是 macOS 测试进程的最高常驻集字节数，含测试夹具。`node scripts/test-web-client.mjs --benchmark [先前页面路径]` 只测 Worker 与内存对端，省略路径时测当前版本。不同进程与测试范围的峰值分开记录。

用 `node scripts/test-web-client.mjs --benchmark-png 样图.png [先前页面路径]` 单独复测 Worker 接收。固定同一份有效静态 PNG，每次独立运行，交替测试前后版本。输出整批毫秒数、接收数据耗时、末帧校验和生成下载项耗时及进程峰值常驻内存。计时结束后逐字节比对下载内容。

给 `WebBrowserTests` 指定已存在的 `MEMOLIGHT_WEB_PREVIEW` 目录可记录配对、来件、拖放、预览、重试与下载的实测截图。页面复用项目资源，单页内的 WebP 只在更换素材时更新。用 `cwebp -m 6 -resize 宽度 0 -q 质量` 编码后，将结果的 Base64 放入对应的 `art-*` 模板。图标来自 `mac-128.png`（96、90），主视觉来自 `hero.jpg`（816、83），选片样张来自原型的 `hills.jpg` 和 `lighthouse.jpg`（192、78）。常规构建无需额外工具。参见[网页交互复验](audits/2026-12-12-web-redesign.md)。

### 跨端交互回归

[2026-12-17 交互与布局验收](audits/2026-12-17-interaction-layout.md)记录了配对分组、来件确认、目标摘要、设置校验、窄窗和大字号的各端验证范围。

在项目根目录运行 `node scripts/test-prototype.mjs`。需要 Node.js 22 或更高版本与 Chrome，其他安装位置可用 `CHROME_BIN` 指定可执行文件。脚本用独立的临时浏览器配置打开本地原型，验证 320 × 568 CSS px 深色大字号和 1200 × 820 CSS px 浅色默认字号下的发送焦点、拒绝后重新选择、逐台重试、目标勾选和多设备并发。

运行 `MEMOLIGHT_TEST_BONJOUR=1 MEMOLIGHT_TEST_REVIEW_TIMEOUT=1 swift test` 可额外覆盖本机发现和自然等待 90 秒的来件超时。原生各端的构建、回环与设备验收范围见[交互优化与跨端复验](audits/2026-12-12-interaction-fixes.md)。

### 跨端配对与慢写验证

使用同一张大于 256 KiB 的合成 PNG，将绝对路径赋给 `PHOTO`。以下测试在加入端进程内模拟时间偏差，不改系统时钟。鸿蒙端使用正式协议代码、TLS 回环和 256 KiB 推送队列，模拟首次落盘等待 50 毫秒。小程序使用本地已构建的 WASM 和桌面主机。默认小图互通仍可不带参数运行。

```sh
MEMOLIGHT_INTEROP_FAST_CLOCK=1 MEMOLIGHT_ANDROID_INTEROP_HOST=swift scripts/test-android-interop.sh "$PHOTO"
MEMOLIGHT_INTEROP_FAST_CLOCK=1 MEMOLIGHT_ANDROID_INTEROP_HOST=android MEMOLIGHT_ANDROID_INTEROP_CHANNEL=nearby scripts/test-android-interop.sh "$PHOTO"
MEMOLIGHT_HARMONY_STRESS=1 harmonyos/tests/interop.sh swift "$PHOTO"
MEMOLIGHT_HARMONY_STRESS=1 harmonyos/tests/interop.sh android "$PHOTO"
node scripts/test-wechat-interop.mjs --self-test
MEMOLIGHT_WECHAT_PHOTO="$PHOTO" MEMOLIGHT_WECHAT_SKEW_MS=300000 node scripts/test-wechat-interop.mjs swift
MEMOLIGHT_WECHAT_PHOTO="$PHOTO" MEMOLIGHT_WECHAT_SKEW_MS=-300000 node scripts/test-wechat-interop.mjs desktop
```

[跨端配对、回执、文件验证与测量记录](audits/2026-12-18-cross-platform-pairing.md)

### 性能验证

先记录受影响的用户操作和瓶颈，再选取对应指标。用同一设备或运行时、构建模式、样本与测量方法比较改动前后。网络测试同时记录接入方式，图库测试区分首次读取和重复打开。重复测量时写明次数并报告中位数。样本和工具应可复现。

| 改动范围 | 主要验证 |
| --- | --- |
| 原件读写、格式校验、传输与缓冲 | 用同一份大样图完整双向收发并重发，核对接收字节或摘要、去重结果、完整操作耗时和进程峰值内存。修改块处理时覆盖满块和尾块。格式校验和缓冲分配可另测各自阶段。 |
| 图库清单、缩略图与选片 | 用同一批样片核对首次打开、重复打开和提交新原件后的刷新。检查展示缓存失效、失败重试和长列表滚动。 |
| 发现、连接与进度反馈 | 记录发起查找至首次可操作结果的时间、取消后的资源释放，以及传输期间的操作响应。涉及实体链路时明确设备、渠道与测试条件。 |

报告区分进程峰值内存、累计分配和单阶段耗时。回环、桌面 JVM、模拟器和实体设备分别记录。采集条件不足时注明覆盖边界。 [现有性能回归样例](audits/2026-12-02-performance-and-ux.md) · [跨端优化及新旧版本交替复测](audits/2026-12-12-architecture-fixes.md)

小图连续提交的复测沿用[同一批合成样张与命令](audits/2026-12-12-architecture-review.md#三性能基线和优化顺序)。先在两个版本分别执行 `swift test -c release -Xswiftc -enable-testing --jobs 8 --filter benchmarkLargePhotoOverLoopback` 完成构建，再交替执行测试，每轮交换新旧版本的先后顺序。分开记录首次发送和去重重发。中继的 `MEMOLIGHT_TEST_RELAY_DELAY_MS=40` 给每段连接的每个方向增加 40 毫秒，端到端一次往返合计约增加 160 毫秒。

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

### iOS 与 Android 窗口和交互适配验证

以下是 2026-12-02 初版窗口适配的记录。

| 范围 | 验证结果 |
| --- | --- |
| Chrome 交互原型 | 在 839 × 720、840 × 720、390 × 844 和 1024 × 680 CSS px 之间实时调整。同一次配对保持当前页面、设备连接和选片，调整窗口期间发出的批次完成。首次配对在 1024 CSS px 并排，390 和 320 CSS px 以单列显示。两部演示手机的导航选中样式一致。多设备拒绝、重试、蓝牙排队和双向备份通过回归。 |
| 自动化与构建 | Swift 109 项、iPad 上的 Xcode 测试 4 项、Android 应用 21 项、Kotlin/JVM 协议 27 项通过。Android Lint 与调试 APK 构建通过，并核对 v2 签名。Mac、iOS 模拟器和未签名 iOS 设备目标构建通过。核对 iOS 安装包的设备类型和 iPad 横竖方向，三个应用包的使用指南均与源文件一致。 |
| iPad Air 模拟器 | iPadOS 27.2、浅色、默认字号。在同一个应用窗口从 410 × 820 调整至 1180 × 788 pt 时，底部标签栏切换为侧栏，所选备份库仍保持打开。另通过横竖屏切换核对扫码卡和其他配对入口并排，以及配对码草稿保留。与本机 Bonjour/TLS 对端配对，验证选片被来件中断后可恢复，拒收后仍能在旋转中接收下一批。核对入库照片与原件摘要一致。 |
| iPhone 17e 模拟器 | iOS 27.2、浅色、默认字号。核对横屏下可直接使用扫码操作，相机权限拒绝后自动展开手工连接，展开时未唤起键盘。 |
| Android API 37 模拟器 | 浅色、约 411 × 914 dp 和 914 × 411 dp。旋转后手工配对码仍可编辑。横屏 1.3 倍字体下查看扫码卡与其他入口并排，扫码窗内可用手工连接和取消。完整 Gboard 展开时，可滚动到「连接设备」并实际提交。与本机 Kotlin TLS 对端配对，系统选片、等待接收确认和完成结果在旋转后继续可见，接收文件与 163,107 字节原件的 SHA-256 一致。系统导出选择器打开期间旋转，保存成功后回到备份库，导出文件与原件摘要一致。 |
| Android 深色宽度变化 | 默认字号下将模拟视口从约 686 × 876 dp 调整至 876 × 990 dp。侧边导航继续可用，扫码卡与手工输入从单列变为并排，草稿保持。 |

23:42 至 23:57，iOS／iPadOS 模拟器记录 10 次系统服务异常退出。`AppIntentsLiveEntityService` 在 23:42:44、23:42:54、23:46:25 与 23:47:02 退出，其中 23:47:02 有两个进程。`SettingsSearchReindexService` 在 23:47:28 退出一次。`intelligencetasksd` 在 23:49:26、23:50:08、23:51:16、23:53:12 退出四次。主动关停测试模拟器时，`maild` 在 23:57:03 有一次停止超时。光影拾记、XCTest 和配对测试对端没有异常退出，最终业务流程复测通过。

23:52:06，Android 模拟器的 `android.process.media` 在系统文件选择器写入「下载」目录时无响应一次，首次导出未完成。随后使用系统文件选择器的设备文档目录完成旋转和导出复测。光影拾记和模拟器进程没有异常退出。

实体相机扫码、受限的 iPad 并排相机场景、Android 折叠设备和签名真机安装仍待设备验收。

### 备份工作台整行布局

2026-12-03，移动端工作台统一为上下排列的整行卡片。扫码、其他配对方式、设备和本批任务使用相同的左右边线。待确认来件放在任务区最上方。

Chrome 在 320、390、839、840、1024 与 1600 CSS px 核对卡片顺序、左右边线和页边距。320 CSS px 深色放大字号下未出现横向溢出。调整尺寸后可继续选片并完成发送。第三台设备的邀请在原连接断开后保持可访问，跳到加入端时焦点落在扫码动作上。

iPhone 模拟器核对了扫码回退、横屏和深色最大字号下的配对入口。iPad Air 11 横屏上的配对主卡和其他配对方式卡共用左右边线。选择创建邀请后可返回，已输入的手工配对码在旋转后保留。通过实际 Bonjour 发现和 TLS 连接复测配对后设备卡与本批照片卡的上下顺序、旋转保留选片、拒绝和接收。只落库一张预期样张，SHA-256 与原件一致。Mac、iOS 模拟器和未签名 iOS 设备构建均通过，包内指南与仓库内容一致。

Android API 37 模拟器在 1440 × 1733 dp 深色视口核对了扫码卡与其他配对方式卡的上下顺序、20 dp 页边距和侧栏选中状态。应用内指南原先占用了侧栏所在的绘制区域，裁剪到阅读区后复测，文档标题与三个导航入口均可见。通过实际局域网 TLS 配对和系统选片器复测，调整宽度后仍保留连接、选片、等待确认和发送结果。接收副本与原件逐字节一致。新来件出现在设备卡和本批照片卡上方，拒绝后仍能查看已发送结果。应用单元测试 20 项、Kotlin/JVM 协议测试 27 项和调试 APK 构建通过。Lint 无错误，APK v2 签名有效，包内指南资源与仓库逐字节一致。Swift 测试套件通过。

鸿蒙深色次按钮文字与按钮底色的计算对比度从 3.22∶1 提升为 9.17∶1。浅色与深色的主次按钮文字、焦点轮廓通过两项色板测试。鸿蒙 Node 测试通过 51 项，独立运行的 Swift 和 Kotlin/JVM TLS 互通覆盖双向收发、拒绝与重复备份。公开 SDK 构建通过，已核对未签名 HAP 中的 ArkTS 字节码、两种 ABI 的 TLS 库和全部指南资源。签名安装、扫码和实体设备上的布局尚待验收。

00:01 至 00:13，iOS／iPadOS 27.2 模拟器的 `SettingsSearchReindexService` 于 00:03:11 异常退出，`intelligencetasksd` 于 00:08:38 异常退出。两份 `.ips` 的父进程都是 `launchd_sim`，故障线程均在 Apple 的 `libswiftXPC` 调用 `XPCPeerRequirement.hasEntitlement` 时触发断言，以 `EXC_BREAKPOINT (SIGTRAP)` 结束。故障栈没有光影拾记的代码。报告未提供触发断言的具体权限项。此前的 `AppIntentsLiveEntityService` 也出现过同样的栈。旧版布局的 XCTest 未收到动画空闲通知，随后主动停止。日志显示页面已经切换，重置本轮测试应用后在同一模拟器上通过整行布局与实际配对接收。 [Apple 崩溃报告说明](https://developer.apple.com/documentation/xcode/diagnosing-issues-using-crash-reports-and-device-logs)

00:06:15 至 00:07:48，Android 模拟器的 `am_anr` 记录显示 System UI、Google 服务与 `BOOT_COMPLETED` 接收等开机任务共超时 10 次，两次提示挡住首次界面采集。00:07:12 的 `Unwind request` 表示 `system_server` 请求采集调用栈时，诊断子进程 `crash_dump` 未能启动或被终止。之后的 ANR 日志仍由同一 `system_server` PID 写出。选择等待后，同一模拟器通过宽屏和指南验证。配对脚本的全局返回键曾让 Activity 回到桌面，应用 PID 仍在。临时测试脚本改为直接提交配对码后，完成传输与原件核对。未发现光影拾记的 ANR 或崩溃报告。 [Android ANR 说明](https://developer.android.com/topic/performance/anrs/diagnose-and-fix-anrs) · [AOSP 堆栈采集实现](https://android.googlesource.com/platform/system/core/+/refs/heads/main/debuggerd/handler/debuggerd_handler.cpp)

00:20 至 00:23，分别运行一次未安装光影拾记的隔离对照。Android API 37 同一系统镜像冷启动约 35 秒，此后观察 70 秒，未再出现 ANR 或崩溃日志。iOS 27.2 全新模拟器在 00:22:23 出现 `UsageTrackingAgent` 在 `DeviceActivity` 中触发断言。列举已安装应用的命令超时后停止本次对照，原先两个服务的退出未在这次启动中重现。主动关停时，`contactsd` 与 `tccd` 于 00:22:26 各记录一次系统停止超时。两个测试实例均已关闭，光影拾记应用代码未作修改。

### 页面边线和间距复验

2026-12-03，Mac 独立测试包在 640、1040 和 1440 pt 宽的深色窗口中切换工作台、备份库与设置。每个宽度下，三个标题的左边线一致。接入渠道的左内边距保持为 16 pt，配对主次按钮均为 44 pt 高且垂直居中。Chrome 在 640、1040 和 1920 CSS px 检查 Mac 原型，在 320、790 和 1600 CSS px 检查移动原型，两种外观均无横向溢出。Mac 原型生成配对码前后的卡片位置与高度一致，空库卡由 220 CSS px 的最低高度改为按内容排版，实测 157 CSS px。320 CSS px 的移动原型验证了 21 px 正文字号下的页面边线和可达性。

Mac 和 iOS 模拟器目标构建通过。iPad Air 11 模拟器核对了横屏的侧栏与配对入口。三个次要入口左边对齐，触控高度均至少 44 pt。打开手工配对后可见提交按钮，横竖切换保留输入草稿。Android API 37 模拟器在约 411 dp 和 876 dp 核对工作台及空备份库的标题边线。配对自动化未达到确认页，本轮 Android 未实测配对后的设备行。Android 调试 APK 与 Lint 通过，应用测试 20 项、Kotlin/JVM 协议测试 27 项通过。鸿蒙公开 SDK 构建通过，支持扫描的签名真机界面仍待实测。

00:32:54 主动关闭 iPad 模拟器时，`chronod`、`siriactionsd`、`swcd`、`tccd` 各记录一次系统停止超时。布局测试已通过，Mac 与 iPad 测试期间未发现光影拾记或测试辅助程序异常退出。

### Android 配对后设备行复验

2026-12-03，Android API 37 模拟器用系统粘贴提交完整配对码，通过 NSD 连接本机 Kotlin TLS 对端并完成两端确认。约 411 dp 浅色手机和 876 dp 深色宽窗在默认字号下，设备标题与「添加设备」同排，设备名与「断开连接」同排，两个操作右边线一致，设备卡和本批照片卡的标题左边线一致。

320 dp 深色窄窗在系统 1.6 倍字号下，原先「添加设备」单独占一行。收紧设备操作的横向内边距后，标题与添加操作恢复同排，「断开连接」仍在设备名下方按序换行并与卡片内容左边线对齐。「本批照片」标题上移约 42 dp。两枚操作在各测试尺寸下的可点击区域均至少为 48 × 48 dp。

同一条连接下用系统选片发送了 163,107 字节的样张。窗口变化保留选片、等待状态与发送结果，接收副本与原件一致。拒绝返回批次后仍可见之前的发送结果。主动断开后，原设备行显示断开状态，宽窗中「重新配对」仍与设备名同排。Android 应用测试 20 项、Kotlin/JVM 协议测试 27 项、Lint 和 APK 签名检查通过。09:36 至 09:41 的应用与模拟器诊断中没有崩溃或无响应记录。布局、选片和传输在模拟器复验，实体设备仍待联调。

## 维护应用内使用指南

Apple 端的 WKWebView、Android 的 WebView 和鸿蒙的 ArkWeb 从安装包中的 `UserGuide` 目录读取同一份 HTML、样式和配图。原型直接打开仓库内的同一份 HTML。更新正文时编辑 [使用指南](user-guide.md)，再从项目根目录生成阅读页面。Xcode 和 Android 构建直接复制，鸿蒙由 `scripts/package-harmonyos.sh` 准备 rawfile 资源。中继部署步骤供管理员在仓库查阅。[中继部署说明](../Relay/README.md)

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
