# 技术选型

## 当前技术栈

| 范围 | 当前选型 | 选择依据 |
| --- | --- | --- |
| 原生 App | Swift 6 语言模式、SwiftUI、Observation | 共享备份状态和大部分界面逻辑。Mac 工作台与 iPhone 导航按各自平台呈现，系统权限和选择器由平台代码处理。 |
| 工程与模块 | `Memolight.xcodeproj` 和仓库内的 Swift Package | Xcode 管理两个应用目标的打包、签名与权限。SwiftPM 管理核心、来源、仓储、局域网模块及各自测试。 |
| 照片来源 | iPhone 用 PhotoKit 读取授权的本地原件。Mac 用 `NSOpenPanel` 和文件 URL | 通过平台选择器取得用户授权。封装为 `PhotoSource`，现有备份流程可继续支持新的来源。 |
| 配对和传输 | Network framework、Bonjour、TCP 和 TLS 1.3 | 按邀请通过 Bonjour、Tailscale 地址或公网中继定位 Mac，iPhone 在每条渠道上校验设备证书。同一条连接允许两端轮流发起备份。 |
| 公网中继 | Python 标准库 asyncio 和 ssl | 独立进程管理有时效的会话并按块转发。端侧验证中继证书，设备间 TLS 在转发通道内独立建立。[部署指南](../Relay/README.md) |
| 局域网身份 | Security、Swift Certificates 的 `X509`、应用沙盒文件 | Mac 将 P-256 私钥和自签证书保存在仅属主可读写的本地文件中，建立连接时载入内存。iPhone 校验本次二维码中的证书指纹。 |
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
| 文件传输 | 局域网、Tailscale、自建公网中继 | 局域网默认使用 Bonjour。Tailscale 借助用户已有的虚拟网络，公网中继由两端主动连接。三条渠道都要求两台设备同时在线。 |
| 照片备份库 | 按内容摘要组织文件和 JSON 元数据 | 可用 Finder 检查原件，索引可重建。未来需要跨照片查询时可从已提交的文件生成索引。 |
| 重试 | 以单张照片为单位重新查询、传输或跳过 | 断线后的未完成照片从头发送。当前把长度、摘要和接收端发布作为一致性条件。 |
| 会话帧 | 限长控制消息加二进制块 | 状态和错误可单独验证。维护会话协议版本，并用协议测试固定互操作和拒绝行为。 |

## 版本与依赖

- 部署下限是 macOS 14 和 iOS 17。`Package.swift` 声明 SwiftPM 工具版本 6.0，当前锁定依赖中 `swift-crypto` 的清单要求 Swift 6.2，因此构建工具链下限按 Swift 6.2 管理。
- 直接依赖只有 `swift-certificates`，声明从 `1.13.0` 起。实际解析为 `1.21.2`，传递依赖为 `swift-asn1 1.7.5` 和 `swift-crypto 5.2.0`。`X509` 只链接到 macOS 上的 `BackupLAN`。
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

## 维护应用内使用指南

Mac 和 iPhone 的 WKWebView 与 Android 的 WebView 从安装包中的 `UserGuide` 目录读取同一份 HTML、样式和配图。原型直接打开仓库内的同一份 HTML。更新正文时编辑 [使用指南](user-guide.md)，再从项目根目录生成阅读页面。Xcode 和 Android 构建直接复制该页面和资源。中继部署步骤供管理员在仓库查阅。[中继部署说明](../Relay/README.md)

```sh
python3 -m venv .build/guide-tools
.build/guide-tools/bin/python -m pip install 'markdown-it-py==3.0.0'
.build/guide-tools/bin/python scripts/render-user-guide.py
.build/guide-tools/bin/python scripts/render-user-guide.py --check
```

将 Markdown、对应 HTML 和新增配图一起提交。新指南截图放在 `docs/guide-images/`，三个原生目标都复制整个目录。共用预览图放在 `docs/previews/`，新增引用时应更新两个 Apple 目标的 `Copy UserGuide/previews` 阶段及 Android 的 `prepareBundledAssets` 任务。验收发行包时，可把包内的 `UserGuide` 目录作为 `--check` 的参数，逐项核对生成页面、样式和全部配图。

## 原生实测的崩溃处置

1. **启动前记下测试边界。** 记录开始时间、目标设备或模拟器、应用和辅助程序标识。对新工具先验证最小操作，例如让 PhotoKit 辅助 App 在目标 iOS 版本上完成启动并读出一份已知样片。断线恢复用例提前注明要主动终止的进程、时机和预期落盘状态。
2. **首次意外退出时保留现场。** 记录退出码或信号、触发动作、最后一条相关日志。通过 `simctl launch` 启动时还要检查返回的应用 PID 是否仍在运行，启动命令成功只表明系统接受了请求。修正原因后先单次复测，再恢复该步骤。若改走「复制配对码」，记录该入口的结果，截图识码与相机扫码各自保留实际验证状态。
3. **按证据归属。** 用起止时间筛选本次新增的 `.ips`，结合进程名、应用标识、父进程及故障线程，区分光影拾记、测试辅助程序和模拟器系统服务。可从 macOS 的 `~/Library/Logs/DiagnosticReports/`、相关模拟器日志及 Xcode 的 `.xcresult` 取证。系统弹窗与报告只有时间相关性时，注明归属待确认，分别记录可确认的报告数和弹窗情况。
4. **交付时核对功能和异常。** 在摘要中列出与测试相关的意外退出次数、影响的用例、修复或替代动作、实际复验结果。丢失回执等故障注入单独对照预期结果。测试备份时，以接收端文件数量及原件字节或摘要核对结果说明数据影响。保留必要的脱敏证据，结束本轮测试实例。[工程约束](../AGENTS.md#原生实测中的异常退出) · [一次本地实测的诊断记录](audits/2026-12-01-local-acceptance.md#测试期间的崩溃提示)
