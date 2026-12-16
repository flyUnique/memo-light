<p align="center">
  <img src="Apps/Assets.xcassets/AppIcon.appiconset/mac-128.png" alt="光影拾记的双幻灯片图标" width="88">
</p>

<h1 align="center">光影拾记 · Memolight</h1>

<p align="center"><strong>给以后留一份今天。</strong></p>
<p align="center">在自己的设备之间备份照片原件。手机打开浏览器，就能和电脑双向传照片。</p>

<p align="center">
  <a href="https://github.com/flyUnique/memo-light/releases/latest">下载安装包</a> ·
  <a href="#第一次传照片">快速开始</a> ·
  <a href="docs/user-guide.md">图文指南</a> ·
  <a href="#从源码运行">从源码运行</a> ·
  <a href="#参与贡献">参与贡献</a> ·
  <a href="LICENSE">Apache-2.0</a>
</p>

把手机里的旅行照片留一份在电脑上，也可以把电脑里的一张老照片发回手机。你决定选哪几张、发给谁，接收方逐批确认。**原件留在发送端，备份保存在接收端。** 局域网内可以直接传输，无需注册账号或另行部署服务器。

支持 Mac、Windows、Ubuntu、iPhone、iPad、Android 和鸿蒙设备。当前可传输 **JPEG、HEIC、PNG 静态照片**。备份由你手动发起，不会自动同步整本相册，也不会把一端的删除操作传播到另一端。

<p align="center">
  <img src="docs/readme/web-pairing-light.png" width="31%" alt="手机浏览器提示核对电脑的证书指纹">
  <img src="docs/readme/web-request.png" width="31%" alt="浏览器收到电脑发来的 1 张照片，等待查看接收请求">
  <img src="docs/readme/web-downloads.png" width="31%" alt="这张照片已通过校验，可以下载到手机">
</p>

<p align="center"><em>从电脑发一张照片到手机浏览器，依次核对证书、查看来件、下载原件。</em></p>

## 第一次传照片

- **下载安装包。** [Android 正式版](https://github.com/flyUnique/memo-light/releases/tag/v1.0.1) · [macOS、Ubuntu、iOS、iPadOS、鸿蒙和中继](https://github.com/flyUnique/memo-light/releases/tag/v1.0.0)。iPhone 与 iPad 共用 iOS 包。标有 `unsigned` 的开发者包需要自行签名，无法直接装到真机。
- **Windows 11 x64。** [下载 v1.0.2](https://github.com/flyUnique/memo-light/releases/tag/v1.0.2)。双击 MSI 安装，或完整解压便携 ZIP 后运行 `MemolightApp\Memolight.exe`。两个包均未签名。[Code signing policy](docs/windows-signing.md) 说明了签名范围、审核人和核对方法。
- **Android 从调试版切换到正式版。** 从 1.0.1 起，正式版可与 1.0.0 调试版同时安装。两个应用的备份库和设置相互独立。请保留旧版，导出并核对其中的照片后再决定是否卸载。[核对正式版签名](docs/android-development.md#正式版签名)
- **先看效果。** [下载源码 ZIP](https://github.com/flyUnique/memo-light/archive/refs/heads/main.zip) 并解压，用浏览器打开其中的 [Prototype/index.html](Prototype/index.html)。原型使用本地样张和模拟连接，可以离线体验收发、拒绝和重试。
- **实际收发。** 安装或[从源码运行桌面端](#从源码运行)，再用同一局域网里的手机浏览器试传一张照片。应用内「使用指南」可以离线阅读。

### 只在电脑上安装，用浏览器收发

1. **电脑发出邀请。** 在 Mac、Windows 或 Ubuntu 的「工作台」选「局域网」，点「开启网页传输」。电脑会临时提供网页。每条链接两分钟内有效，只接入一台设备。
2. **手机打开链接。** 用系统相机扫码，或在电脑上点「复制链接」，将完整链接私下发给对方。请在可信的局域网中使用，保留链接中 `#` 后面的内容。
3. **核对身份。** 在浏览器的证书详情中核对完整的 SHA-256 指纹，确认与电脑显示的一致。网页里的参考值不能代替这一步。无法查看或不一致时，请取消连接，改用支持查看证书的浏览器或原生应用。核对通过后点「连接设备」，两端核对临时设备标识并分别点「确认配对」。
4. **发送一张照片。** 任一端点「选择照片」再点「发送照片」。桌面浏览器也可以拖入照片、预览或移除后再发送。另一端点「查看接收请求」，核对来源和数量，再点「确认接收」。

> [!IMPORTANT]
> **发到网页后还要下载。** 电脑显示「网页已接收」时，照片已在当前网页暂存。请点「查看下载」，逐张下载并核对保存结果。断开后仍可在原页面下载，刷新、关闭页面或清空暂存会释放副本。每页最多暂存 500 张，合计 128 MiB。

[网页传输图文步骤](docs/user-guide.md#用浏览器传照片) · [网页传输原理](docs/architecture.md#局域网网页传输) · [浏览器实测记录](docs/audits/2026-12-12-web-redesign.md)

### 两端都装了应用

1. 在电脑「工作台」点「生成配对码」，或在支持创建邀请的手机上点「创建配对邀请」。另一端扫码或粘贴完整配对码。也可以由一端「开启附近配对」，另一端「查找附近设备」。
2. 两端核对设备标识与接入渠道，分别点「确认配对」。任一端都能选片发送。接收方有 90 秒确认本批，拒绝后仍可沿用连接。
3. 收到照片后打开「备份库」核对结果。Mac 首次接收时可以再选保存位置，副本在该目录的 `Memolight` 子目录中。手机上的副本保存在应用内，卸载前请先导出。
4. 想再留一份时，在「已配对设备」中点「添加设备」，逐台配对后勾选多个接收端，一次选片即可分开发送。每个工作台窗口或手机备份页最多连接 8 台设备，同时最多传 2 批，其中蓝牙最多 1 批。

[两部手机互传](docs/user-guide.md#两部手机互传) · [同时备份到多台设备](docs/user-guide.md#同时备份到多台设备) · [Mac 备份库预览](docs/previews/macos-library.jpg)

## 选择连接方式

| 场景 | 渠道 | 准备工作 |
| --- | --- | --- |
| 手机和电脑在家中 | 局域网 | 连接可互访的同一网络。网页传输要求处于同一 IPv4 子网 |
| 在外拍照，附近没有路由器 | 附近 Wi-Fi 或蓝牙 | 可用 Android 本地热点、Apple 点对点 Wi-Fi，或在兼容设备间蓝牙直传 |
| 两台设备已加入同一个 Tailnet | Tailscale | 确保访问策略允许互访，创建端在「设置」保存本机 Tailscale 地址 |
| 两端在不同网络，有自己的服务器 | [自建公网中继](Relay/README.md) | 部署带 TLS 证书的中继，创建端保存服务器地址、端口与访问密钥 |

蓝牙发现可以帮你找到附近的局域网邀请。蓝牙直传需要两端支持相同的传输方式，Apple、Android 与支持的鸿蒙设备使用 LE L2CAP，Windows 与 Ubuntu 使用 GATT。NFC 标签只用于进入附近发现。[附近连接说明](docs/user-guide.md#用蓝牙或-nfc-在附近配对) · [远程连接说明](docs/user-guide.md#不在同一个局域网时)

## 原件、重复照片与断线

- **同名不同内容，分别保留。** 每个接收库独立按 SHA-256 识别文件内容。把 `lake.jpg` 改名后原样重发会计入「已备份」，两张不同的 `IMG_0001.jpg` 都会保存。
- **收到回执才算完成。** 原生接收端分块读取并校验长度、摘要与格式，提交成功后才确认。照片按原件传输，文件内已有的拍摄时间、位置等元数据也会随原件发送。
- **断线只影响对应设备。** 已确认的副本会保留。断线后重新配对该设备，点「重试这一批」。未完成的照片会从头重传，已保存的整张照片会跳过。其他接收端可以继续完成各自的批次。
- **传输路径。** 设备之间使用 TLS 1.3。自建中继转发端到端密文，不暂存照片。中继运营者仍可看到连接 IP、时长和流量大小。

<details>
<summary>用两张样片验证去重和重试</summary>

在两台设备上运行原生应用。接收端选择一个空的备份库，发送端从 [Prototype/assets](Prototype/assets) 选择 `lake.jpg` 和 `coast.jpg`。全程沿用同一次配对。

| 操作 | 预期结果 |
| --- | --- |
| 首次发送两张照片，对方点「拒绝本批」 | 接收库仍为空，设备保持配对 |
| 发送端点「重试这一批」，对方确认接收 | 新增 2 张，已备份 0 张 |
| 勾选同一台设备，点「重发同一批」，对方再次确认 | 新增 0 张，已备份 2 张，接收库仍只有两份原件 |

如果传输中断，先看各设备的「未完成」数量。它表示还没收到结果，重新配对并重试后会按接收库中的实际内容核对。

</details>

[结果与故障排查](docs/user-guide.md#遇到问题) · [配对、校验与存储设计](docs/architecture.md)

## 从源码运行

已经解压源码的话，直接进入项目目录即可。使用 Git 时，先克隆仓库。后续命令都从仓库根目录执行。

```sh
git clone https://github.com/flyUnique/memo-light.git
cd memo-light
```

| 运行目标 | 构建环境 | 启动或打包 |
| --- | --- | --- |
| macOS 14 及以上 | Xcode、Swift 6.2 及以上 | 打开 `Memolight.xcodeproj`，选 `Memolight Mac` 和本机，按 **⌘R** |
| iOS / iPadOS 17 及以上 | 同一 Xcode 工程，真机需要签名团队 | 选 `Memolight iOS` 和目标设备，按 **⌘R** |
| [Android 10 及以上](docs/android-development.md) | Android SDK 35、JDK 17 或 21 | `./scripts/package-android.sh debug` · [签名打包](docs/android-development.md#正式版签名) |
| [HarmonyOS 5 及以上](docs/harmonyos-client.md#开发与验证) | DevEco Studio、HarmonyOS SDK（API 20 及以上）、Native SDK、Perl、GNU Make | `./scripts/package-harmonyos.sh debug` |
| [Windows 11 x64](docs/windows-client.md#构建与打包) | x64 JDK 21、.NET SDK 10、WiX 3 | 在 PowerShell 执行 `.\scripts\package-windows.ps1` |
| [Ubuntu 24.04 LTS amd64](docs/ubuntu-client.md#构建与安装) | JDK 21、`fakeroot`、`unzip` | `./scripts/package-ubuntu.sh` |

Android、Windows 和 Ubuntu 共用仓库中的 Gradle Wrapper。请将 `JAVA_HOME` 指向表中的 JDK。macOS 上安装了多个版本时，可以先执行 `export JAVA_HOME="$(/usr/libexec/java_home -v 21)"`。Android 还需要设置 `ANDROID_HOME` 或在本机的 `android/local.properties` 指定 SDK 路径。调试包生成在 `android/app/build/outputs/apk/debug/app-debug.apk`。

鸿蒙最低兼容 API 12。HarmonyOS 5 可以创建和加入公网中继邀请，也可以加入局域网和 Tailscale 邀请。API 20 及以上在系统支持时还可以创建局域网和 Tailscale 邀请、使用蓝牙直传。真机安装前需配置签名。[鸿蒙功能与渠道](docs/harmonyos-client.md#功能与渠道)

<details>
<summary>Mac 通用版 ZIP、iOS 归档与签名</summary>

在安装了 Xcode 的 Mac 上运行。脚本使用 Release 配置，每次新建输出目录，保留上一次的归档。

| 目标 | Debug 开发版 | Release 正式版 |
| --- | --- | --- |
| Mac | `com.memolight.prototype.mac` | `io.github.flyunique.memolight.mac` |
| iPhone 和 iPad | `com.memolight.prototype.ios` | `io.github.flyunique.memolight.ios` |

两套标识分别保存设置和设备身份。Mac 首次使用正式版时，请重新选择原备份位置，磁盘上的原件会保留。自行分发时，请将 Release 标识改成自己团队注册的 Bundle ID。

```sh
# Mac 通用版，使用本机临时签名，输出到 dist/macos/
./scripts/package-macos.sh

# iOS 未签名设备归档，输出到 dist/ios/
./scripts/package-ios.sh
```

**Mac 站外分发**

在钥匙串中准备好 Developer ID Application 证书及其私钥。首次[配置公证凭据](https://developer.apple.com/documentation/technotes/tn3147-migrating-to-the-latest-notarization-tool)时，按终端提示操作。使用 Apple 账户时，在安全提示中输入 App 专用密码。请勿将密码或私钥写入仓库。

```sh
xcrun notarytool store-credentials memolight-notary

# 将示例身份替换为本机证书名称
MEMOLIGHT_MAC_SIGN_IDENTITY='Developer ID Application: Example (ABC123DE45)' \
MEMOLIGHT_MAC_NOTARY_PROFILE=memolight-notary \
./scripts/package-macos.sh
```

指定公证凭据后，脚本检查两个架构的签名、时间戳和强化运行时，提交给 Apple 公证。通过后装订凭证并验证，最后生成分发 ZIP。省略 `MEMOLIGHT_MAC_NOTARY_PROFILE` 时只签名，不提交公证。

**iOS 和 iPadOS 的 TestFlight 公测**

在 Xcode 登录开发者账户，确保对应 App ID 已启用 NFC Tag Reading。将示例团队 ID 替换为自己的值。以下命令允许 Xcode 在开发者账户中更新签名资源，已备齐证书和描述文件时可省略最后一个环境变量。

```sh
MEMOLIGHT_IOS_TEAM_ID=ABC123DE45 \
MEMOLIGHT_IOS_EXPORT_METHOD=app-store-connect \
MEMOLIGHT_IOS_ALLOW_PROVISIONING_UPDATES=1 \
./scripts/package-ios.sh
```

脚本在本地导出 IPA，核对应用标识、团队、NFC 权限及分发描述文件。请在 App Store Connect 创建匹配的 App 记录，通过 Transporter 上传 IPA，按提示完成加密合规信息和[外部测试审核](https://developer.apple.com/cn/help/app-store-connect/test-a-beta-version/invite-external-testers)。审核通过后即可分享 TestFlight 公开链接。

签名导出方式默认为 `debugging`，也可选 `release-testing` 在已登记的设备上测试。iOS 自动化使用独立的测试设备。先看[模拟器版本和诊断说明](docs/technology.md#ios-模拟器测试)，再运行 `./scripts/test-ios-simulator.py --check`。

</details>

## 代码导览

| 想了解什么 | 从这里开始 |
| --- | --- |
| 一张照片如何完成备份 | [BackupCore](Sources/BackupCore) 编排流程，[BackupSources](Sources/BackupSources) 准备快照，[BackupStorage](Sources/BackupStorage) 校验和提交 |
| 邀请如何变成双向连接 | [BackupLAN](Sources/BackupLAN) 管理 Apple 端的配对和传输，[协议夹具](Tests/Fixtures/Protocol) 用于跨端验证 |
| 网页为什么不用单独部署 | 三个桌面端打包[同一份网页](Sources/BackupLAN/Web/index.html)，由本机临时提供 HTTPS 页面与 WSS 连接 |
| 不同平台怎样共用逻辑 | [Apple 应用](Apps) 共用 Swift 模块。[Android](android/app) 和 [Windows / Ubuntu](desktop) 共用 [Kotlin 协议层](android/protocol)。[鸿蒙](harmonyos/entry) 通过 ArkTS 适配系统能力 |
| 异地备份如何部署 | [Relay](Relay/README.md) 是可选的 Python 中继服务，局域网使用时无需启动 |

[架构设计](docs/architecture.md) · [技术选型](docs/technology.md) · [交互规范](docs/design-guidelines.md) · [品牌手册](docs/brand.md) · [跨端回归记录](docs/audits/2026-12-12-full-regression.md)

## 参与贡献

欢迎通过 [Issues](https://github.com/flyUnique/memo-light/issues) 反馈问题。请说明两端系统版本、哪一端发送、接入渠道、操作步骤和实际结果。复现问题可以使用 [示例照片](Prototype/assets)。请先遮住二维码、完整邀请链接、访问密钥、个人路径和私人照片。

提交改动前请阅读[工程约束](AGENTS.md)和[语言规范](docs/language-guidelines.md)。一个 Pull Request 聚焦一个问题，写明影响的平台和你实际做过的验证。按改动范围选择测试，模拟器和真机结果请分开记录。

```sh
# Apple 共享逻辑，在 Mac 上执行
swift test

# 网页客户端与鸿蒙协议，建议使用 Node.js 24
node --test scripts/test-web-client.mjs
node --test harmonyos/tests/*.test.mjs

# Android 与桌面端共享协议，只需要 JDK，无需 Android SDK
./android/gradlew -p android -PprotocolOnly :protocol:test

# 公网中继，使用 Python 3.9 及以上版本
python3 -B -m unittest discover -s Relay -v
```

修改网络协议时，请在同一次配对里验证双向发送、拒绝和重试。更多平台构建、浏览器实测和端到端验证见[测试入口](docs/technology.md#验证入口)。

## 开源协议

Copyright 2026 The Memolight Authors

本项目的原创代码和文档文字采用 [Apache License 2.0](LICENSE)。允许商用、修改和再分发，包含明确的专利授权。再分发时请随附许可证、保留适用的版权和归属声明，并在修改过的文件中标明变更。具体条款以[英文原文](LICENSE)为准。

第三方组件沿用各自的许可证，包括 [Gradle Wrapper](android/gradlew) 和鸿蒙端使用的 [OpenSSL](harmonyos/entry/src/main/resources/rawfile/third-party/OpenSSL-LICENSE.txt)。分发安装包时，请按实际打包的依赖和运行时保留相应声明。应用图标、摄影样张和截图用于项目展示与测试，如需单独复用这些素材，请先确认相应授权。
