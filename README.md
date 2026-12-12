# 光影拾记

在 Mac、Windows、Ubuntu、iPhone、iPad、Android 和鸿蒙设备之间手动备份照片。支持局域网、Tailscale、自建公网中继和蓝牙，具体渠道取决于设备的系统能力。一次选片可发送给多台已配对设备，每台设备逐批确认接收。源照片和已完成的副本都保留，同一备份库里的相同文件内容只保存一次。

第一次使用，可以在 Mac 侧栏或「帮助」菜单打开「使用指南」，也可以在手机或平板的导航中点「使用指南」。正文和配图都能在应用内离线查看。 [在仓库中阅读图文使用指南](docs/user-guide.md) · [Mac 应用内阅读界面](docs/previews/macos-user-guide.png)

## 无需安装客户端的网页传输

Mac、Windows 或 Ubuntu 打开「工作台」，选「局域网」并点「开启网页传输」。另一台设备在同一局域网用系统相机扫码，或在浏览器打开「复制链接」得到的完整链接。先在浏览器的证书详情中核对电脑显示的 SHA-256 指纹。无法核对或不匹配时请取消。链接两分钟内有效，只接入一台设备。

双方确认配对后都可以发照片，每批由接收端确认。发到电脑的照片进入所选备份库，发到网页的照片需在关闭页面前下载保存。 [使用说明](docs/user-guide.md#用浏览器传照片) · [原理与测试](docs/technology.md#网页传输)

## 界面与交互原型

![Mac 原生工作台](docs/previews/macos-workspace.png)

Mac 工作台可选择本次接入渠道、查看接收位置和处理备份任务，侧栏提供「备份库」「设置」和「使用指南」。iPhone、iPad 和 Android 提供「备份」「备份库」「使用指南」，导航和任务卡随窗口空间调整。 [Mac 设置页](docs/previews/macos-settings.png) · [Mac 深色备份库](docs/previews/macos-library.jpg) · [窄屏交互原型](docs/previews/iphone-prototype.png)

在浏览器中打开交互原型，可切换演示设备或点「手机互传」。配对后在「已配对设备」点「添加设备」，再选一批照片发给两台设备，分别确认或拒绝，单独重试其中一台。原型离线运行，示例照片放在 `Prototype/assets`，品牌图标和摄影主图与原生应用共用 `Apps/Assets.xcassets`。 [交互原型](Prototype/index.html)

## 两部手机互传

在一部支持创建邀请的手机上打开「备份」页的「创建配对邀请」，选择本次渠道。另一部手机可扫码、粘贴配对码或查找附近设备。两端确认后均可发起备份。使用 Tailscale 时填写创建端自己的地址，使用公网中继时在创建端保存服务器和访问密钥。NFC 标签用于打开附近发现列表。 [手机互传图文步骤](docs/user-guide.md#两部手机互传)

## 原生鸿蒙

HarmonyOS 5.0（API 12）起可创建和加入公网中继邀请，扫码或粘贴配对码加入局域网和 Tailscale，也可通过 BLE 发现加入附近局域网邀请。HarmonyOS 6.0（API 20）及更新版本还可创建局域网和 Tailscale 邀请，并通过 LE L2CAP 进行蓝牙配对和传输。具有 NFC 能力的手机可在应用前台读取标签打开附近列表，也可写入空白可写标签。 [鸿蒙使用步骤](docs/user-guide.md#在鸿蒙手机上备份)

手机、平板和电脑共用一个应用，导航和内容列数随窗口大小调整。配对后两端均可选片和发送，接收端逐批确认。在鸿蒙「备份库」可以预览和导出。打包使用 `scripts/package-harmonyos.sh`，真机安装需配置鸿蒙调试签名。 [平板和电脑使用步骤](docs/user-guide.md#在鸿蒙平板和电脑上备份) · [鸿蒙架构、构建与验证](docs/harmonyos-client.md)

## Windows 11

Windows 11 x64 工作台提供局域网、Tailscale 和公网中继的创建与加入。配对后，两端可交替发送照片。Windows 之间可使用 BLE GATT 直传，BLE 也可发现其他平台发布的附近局域网邀请。配有兼容 PC/SC 读卡器的电脑可以读写 Type 4 NFC 标签。

在 Windows 上运行 `scripts/package-windows.ps1` 构建 MSI 或应用目录。 [Windows 架构、打包与验证](docs/windows-client.md) · [Windows 使用步骤](docs/user-guide.md#在-windows-电脑上备份)

## Ubuntu

Ubuntu 24.04 LTS amd64 工作台支持创建或加入局域网、Tailscale 和公网中继邀请。任一端都可发起下一批备份。Ubuntu 与 Windows 共用工作台、备份库、设置和离线指南。具备对应硬件时，可用 BlueZ 进行附近发现和桌面 GATT 直传，也可通过 PC/SC 读写 Type 4 NFC 标签。

在 Ubuntu 上运行 `scripts/package-ubuntu.sh` 构建带 Java 运行时的 `.deb`。 [Ubuntu 架构、打包与验证](docs/ubuntu-client.md) · [Ubuntu 使用步骤](docs/user-guide.md#在-ubuntu-电脑上备份)

## 向多台设备备份

在「已配对设备」里用「添加设备」为每台接收设备单独配对。勾选接收设备后点「发送照片」。接收端分别确认，发送端可逐台查看结果和重试。每个工作台窗口或手机备份页最多两路同时传输，其中蓝牙最多一路。每台接收设备在自己的库里独立去重。连接随本次会话结束，断开后可重新配对。 [多设备备份步骤](docs/user-guide.md#同时备份到多台设备)

## 从源码运行 Mac、iPhone 和 iPad App

在 Mac 上验证 iOS 时，运行 `scripts/test-ios-simulator.py`。脚本使用独立的 iOS 26.5 测试设备，避开会反复触发系统服务崩溃的 iOS 27.2 模拟器构建 24B8117。手动运行时请在 Xcode 中选择同一测试设备。 [运行时安装与测试说明](docs/technology.md#ios-模拟器测试)

1. 在 Xcode 打开 `Memolight.xcodeproj`。Mac 选择 `Memolight Mac` scheme，iPhone 和 iPad 选择 `Memolight iOS` scheme。
2. Mac 选择本机作为运行目标。调试 iPhone 或 iPad 时，用数据线连接并解锁设备，给 iOS 目标选择签名团队，再在 Xcode 工具栏选中设备。按 **⌘R** 安装并运行。若设备提示信任 Mac 或开启开发者模式，按系统提示操作。 [Apple 真机运行说明](https://developer.apple.com/documentation/xcode/running-your-app-on-simulated-or-physical-devices)
3. 在 Mac「工作台」选择接入渠道，再点击「生成配对码」。局域网可以直接用。首次使用远程渠道时，先在 Mac 侧栏「设置」中填写该渠道的参数，点「保存 Tailscale」或「保存公网中继」。工作台只使用已保存的参数，缺参时「生成配对码」置灰。手机扫描或粘贴完整配对码，两端点击「确认配对」。使用附近配对时，在手机上找到此 Mac，再到两端核对校验码。
4. 在 Mac 或 iPhone 上选择照片并发送，在另一端确认接收。Mac 首次接收时可以当场选择保存目录。本批结束后，任一端都可以继续发送。传输期间请保持两端应用打开。断线后重新配对即可重试。

| 接入渠道 | 使用条件 | Mac 上填写 |
| --- | --- | --- |
| 局域网 | 同一 Wi-Fi 或 Apple 点对点 Wi-Fi。Android 可创建本地热点供 Mac 加入 | 默认选项，可生成配对码或开启附近配对 |
| Tailscale | 两端已登录可互访的 Tailscale 网络，访问策略允许 iPhone 连接 Mac 的监听端口 | 此 Mac 的 Tailscale IPv4、IPv6 或以 `.ts.net` 结尾的完整 MagicDNS 名称 |
| 公网中继 | 两端可访问已部署的光影拾记中继，系统信任其 TLS 证书 | 管理员提供的服务器地址、TCP 端口和创建会话的访问密钥 |
| 蓝牙 | 两端开启蓝牙并靠近，手机可在 Wi-Fi 关闭时收发照片 | 开始蓝牙配对，在手机查找附近设备，再在两端核对校验码 |

手机也可读取光影拾记 NFC 标签打开设备列表。支持 NFC 的手机可以在应用内写入已格式化、空白且可写的 NDEF 标签。

各渠道都需要两台设备保持可连接，Mac 保持唤醒，接收端逐批确认。中继只在连接期间转发密文。每个新窗口默认选择局域网，之前保存的远程参数可以直接复用。等待扫码时改选渠道会撤销旧码，可以再生成新码。设备已经连接时，改选的渠道用于下一次配对，本批传输继续使用当前连接。双向会话使用协议 v3，Mac 和 iPhone 都需要更新到支持 v3 的版本。 [中继部署与运行](Relay/README.md) · [Tailscale 地址](https://tailscale.com/docs/concepts/ip-and-dns-addresses) · [MagicDNS](https://tailscale.com/docs/features/magicdns)

在本机体验发行版时，打开打包输出的 ZIP，启动其中的 `光影拾记.app`。未配对时，Mac 工作台中可见「接入渠道」「Mac 接收位置」和「生成配对码」。

Mac 会记住接收目录授权、Tailscale 地址，以及中继服务器、端口和访问密钥。中继访问密钥在本机 SQLite 中加密保存，使用同一服务器时无需重复输入。升级后沿用已有目录授权和渠道配置，旧的方向选项自动停用。旧版只在窗口内输入过的远程配置首次升级时需保存一次。

首次生成配对码时，Mac 将本机的证书和私钥保存在应用沙盒中，重启后复用。配对无需钥匙串授权。由钥匙串版升级时，首次生成新的本机身份，用 iPhone 扫描新码即可。照片备份仍在原来选择的位置。

最低版本为 macOS 14 和 iOS 17。构建依赖需要 Swift 6.2 或更新工具链。首版支持 JPEG、HEIC 和 PNG 静态照片。Mac 的备份在选定目录下的 `Memolight` 文件夹。iPhone 的备份在应用内，可通过系统分享导出。删除 iPhone 应用会同时移除其本地备份库。

## 打包

在装有 Xcode 的 Mac 上运行。两个脚本都可指定输出目录，每次运行都会新建一个以 `光影拾记-macOS` 或 `光影拾记-iOS` 开头的子目录，保存本次的 `光影拾记.xcarchive` 和分发产物。

```bash
# macOS 通用版归档与 ZIP
./scripts/package-macos.sh

# iOS 未签名设备归档
./scripts/package-ios.sh

# iOS 签名归档与 IPA，替换成自己的团队 ID
MEMOLIGHT_IOS_TEAM_ID=ABC123DE45 ./scripts/package-ios.sh
```

- **macOS**。默认输出在 `dist/macos/`，解压 `光影拾记-macOS.zip` 后即可打开 `光影拾记.app`。默认临时签名适用于本地验证。`MEMOLIGHT_MAC_SIGN_IDENTITY` 可指定钥匙串中的 Developer ID Application 身份。向其他用户分发时，另行完成 Apple 公证。 [Apple 的 Mac 打包说明](https://developer.apple.com/documentation/xcode/packaging-mac-software-for-distribution)
- **iOS**。默认输出在 `dist/ios/`。未签名归档用于检查构建，真机安装需要签名。签名导出默认是 `debugging`，可用 `MEMOLIGHT_IOS_EXPORT_METHOD` 选择 `release-testing` 或 `app-store-connect`。启用 NFC 读写的 iOS 真机包需要支持 NFC Tag Reading 能力的签名描述文件。需要由 Xcode 更新签名资源时，可在登录开发者账号后设置 `MEMOLIGHT_IOS_ALLOW_PROVISIONING_UPDATES=1`。所有 IPA 导出都保存在本地。 [Apple 的设备分发说明](https://developer.apple.com/documentation/xcode/distributing-apps-to-your-development-devices)

## 代码结构

- `BackupCore` 定义 `PhotoSource`、`PhotoBody` 和 `BackupReceiver`，编排按照片校验与备份。
- `BackupSources` 实现文件来源和稳定的本地快照。引用 `FilePhotoSource` 时导入此模块。
- `BackupStorage` 负责照片库的内容校验、原子提交和去重，并通过独立接口管理本机 SQLite 配置。
- `BackupLAN` 封装渠道寻址、加密连接、配对与传输。`Relay/` 提供可独立部署的临时中继服务。
- `Apps` 按入口、备份状态、展示和平台适配组织两个原生目标。

在项目根目录运行 `swift test` 验证共享逻辑。各端构建与测试命令见[技术选型](docs/technology.md#验证入口)。

## 工程规范

| 文档 | 内容 |
| --- | --- |
| [品牌手册](docs/brand.md) | 「光影拾记」的名字、时光与记忆的故事、传播文案和摄影选图 |
| [架构设计](docs/architecture.md) | 模块、配对与传输、存储契约、失败语义和扩展点 |
| [Android 客户端](docs/android-client.md) | 渠道接入、跨平台协议和验收记录 |
| [鸿蒙客户端](docs/harmonyos-client.md) | 系统能力、渠道接入和构建验证 |
| [Windows 客户端](docs/windows-client.md) · [Ubuntu 客户端](docs/ubuntu-client.md) | 共用桌面工作台、网络和硬件接入、系统打包 |
| [Android 开发规范](docs/android-development.md) · [Kotlin 规范](docs/kotlin-guidelines.md) | 模块约束、验证和官方样例 |
| [架构对比](docs/architecture-comparison.md) | Apple、Immich、Point-Free 的参考做法与光影拾记的设计取舍 |
| [技术选型](docs/technology.md) | Apple 框架、依赖版本、方案取舍和构建入口 |
| [设计规范](docs/design-guidelines.md) | 双端界面、交互状态、视觉样式和验收 |
| [语言规范](docs/language-guidelines.md) | Swift、浏览器原型、中文界面文案和 App Store 名称与副标题 |
| [工程约束](AGENTS.md) | 产品边界、模块约束和每次改动的验证要求 |
| [语言审计](docs/audits/2026-12-01-language-audit.md) | 当前实现差异、证据位置与验证结果 |
| [代码与架构审查](docs/audits/2026-12-01-code-architecture-audit.md) | 本轮发现、已修复的边界问题及跨模块重试验证 |
| [性能与使用体验实测](docs/audits/2026-12-02-performance-and-ux.md) | 大照片收发峰值内存、重复备份、图库读取和双端选片体验 |
| [本地实测记录](docs/audits/2026-12-01-local-acceptance.md) | 本机原生应用、双向传输、中断重试与接收文件的实际核对结果 |

## Android 构建

配置 Android SDK 35 和 JDK 17 或 21 后，从仓库根目录运行 `scripts/package-android.sh debug`。应用可扫描或粘贴 Mac 的配对码，也可通过蓝牙或 NFC 标签进入附近配对。[Android 开发规范](docs/android-development.md)
