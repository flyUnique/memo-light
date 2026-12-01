# 技术选型

## 当前技术栈

| 范围 | 当前选型 | 选择依据 |
| --- | --- | --- |
| 原生 App | Swift 6 语言模式、SwiftUI、Observation | 共享备份状态和大部分界面逻辑。Mac 工作台与 iPhone 导航按各自平台呈现，系统权限和选择器由平台代码处理。 |
| 工程与模块 | `Memolight.xcodeproj` 和仓库内的 Swift Package | Xcode 管理两个应用目标的打包、签名与权限。SwiftPM 管理核心、来源、仓储、局域网模块及各自测试。 |
| 照片来源 | iPhone 用 PhotoKit 读取授权的本地原件。Mac 用 `NSOpenPanel` 和文件 URL | 通过平台选择器取得用户授权。封装为 `PhotoSource`，现有备份流程可继续支持新的来源。 |
| 配对和传输 | Network framework、Bonjour、TCP 和 TLS 1.3 | Mac 广播局域网服务，iPhone 通过一次性二维码定位并验证对端。同一条连接支持任一备份方向。 |
| 局域网身份 | Security、Keychain、Swift Certificates 的 `X509` | 系统负责密钥、TLS 和信任回调。Mac 使用 `X509` 生成安装证书，客户端校验二维码中的证书指纹。 |
| 校验和存储 | CryptoKit SHA-256，ImageIO/Uniform Type Identifiers，Foundation 文件 API，Darwin 独占重命名 | 保留原始字节并按内容去重。单张照片及其元数据在同一卷上一次提交，存储格式可独立演进。 |
| 浏览和导出 | ImageIO 缩略图，Mac 通过 Finder 或系统默认 App 打开，iPhone 通过 Quick Look 和 `ShareLink` | 可复用系统的图片查看和分享能力。缩略图与原件传输分开，导出由用户发起。 |
| 测试 | XCTest、Swift Testing、Xcode 构建 | 用临时文件库和真实 TLS 本机回环测试覆盖存储、配对、批准和重试。 |
| 交互原型 | 单个 HTML 文件、本地样张、内联 CSS 和 JavaScript | 可以直接在浏览器打开。原型数据由浏览器管理，原生端使用系统权限、照片和真实连接。 |

平台 API 选型依据见 [Apple 局域网权限技术说明](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy)、[Apple 局域网 TLS 身份](https://developer.apple.com/documentation/network/creating-an-identity-for-local-network-tls)、[PhotoKit 资源访问](https://developer.apple.com/documentation/photos/phassetresourcemanager)和 [Swift Certificates](https://github.com/apple/swift-certificates)。

## 关键取舍

| 决策 | 选用的方案 | 当前取舍 |
| --- | --- | --- |
| 原生双端 | SwiftUI 搭配平台 API | 两端共享协议和领域逻辑。相机、照片、Finder 和目录授权留在平台边界，便于逐端验证。 |
| 文件传输 | 局域网直传 | 两台设备需同时在同一局域网。CloudKit 中转适用于错开在线时间，留到有明确需求时评估。 |
| 存储 | 按内容摘要组织文件和 JSON 元数据 | 可用 Finder 检查原件，索引可重建。数据库可在存在跨照片查询或同步变更记录需求时重新评估。 |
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
MEMOLIGHT_TEST_BONJOUR=1 MEMOLIGHT_TEST_KEYCHAIN=1 swift test
xcodebuild -project Memolight.xcodeproj -scheme 'Memolight Mac' -destination 'platform=macOS' build
xcodebuild -project Memolight.xcodeproj -scheme 'Memolight iOS' -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build
xcodebuild -project Memolight.xcodeproj -scheme 'Memolight iOS' -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build
```

第二条命令会启用本机 Bonjour 和钥匙串检查。iOS 构建命令验证编译与打包，安装和真机联调还需要签名、设备与局域网。相关数据兼容性见 [架构设计](architecture.md)。

可以用 `swift test --filter BackupRunnerTests` 检查核心备份编排，用 `swift test --filter ProtocolCompatibilityTests` 核对局域网协议与二维码格式。运行 `swift test --filter BackupReplayTests` 可在本机真实 TLS 回环上复核两个方向的丢失回执与重试，运行 `swift test --filter BackupModelTests` 可检查重新配对后的界面状态。`BackupAppModel` 是 SwiftPM 在测试时编译同一份 `Apps/Backup` 源码的内部目标。 [架构对比与测试分层](architecture-comparison.md)
