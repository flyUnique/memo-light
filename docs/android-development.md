# Android 开发规范与限制

适用于 `android/`。产品和数据约束以[仓库工程约束](../AGENTS.md)为准。涉及系统权限或发布时，核对目标 SDK 和实际设备版本。

## 开发边界

- Android 可以创建临时邀请或连接现有邀请。平台层注册和撤销 NSD 服务，Kotlin/JVM 协议层处理邀请、TLS 和批次回执。扫码与粘贴使用同一邀请解析入口，自动选择邀请指定的渠道。一次邀请接入一台设备。每条连接每次处理一批，同一会话可交换发起方与接收方。一次选片可发给多台设备，各接收端分别确认。
- 选片与连接由界面模型持有，批次确认、进度和重试按设备归属。当前备份页同时最多处理两批，其中蓝牙最多一批。多设备发送共享原件快照，每个收件会话独立读取并处理回执。取消时释放当前尝试持有的快照和传输位置。
- 窗口布局由 Compose 可用空间决定。Activity 重建后恢复当前页面和未完成的用户操作，配对码与密钥草稿留在 ViewModel 内存。用横屏、宽窗和窄分屏核对配对、系统授权、选片与导出回调。 [Android 配置变化](https://developer.android.com/guide/topics/resources/runtime-changes)
- 研制版本最低 API 29，编译和验证基线使用 API 35，Gradle 8.9、AGP 8.7.2、Kotlin 2.1.21，Gradle 进程用 JDK 17 或 21，字节码目标为 17。上架前按分发渠道核对目标 SDK 和权限要求。使用 Gradle Wrapper 固定工具链。 [AGP 兼容表](https://developer.android.com/build/releases/agp-8-7-0-release-notes) · [Kotlin 与 Gradle 兼容表](https://kotlinlang.org/docs/gradle-configure-project.html)
- 只在用户主动连接时发现局域网设备。匹配邀请对应的会话服务。面向 API 37 或更高版本时，应在发现前获取适用的系统授权，验证拒绝后能够重新发起。直接访问和系统设备选择器的授权路径按实际交互选择。 [Android 局域网权限](https://developer.android.com/privacy-and-security/local-network-permission)
- 系统 Photo Picker 只授予所选照片。原件流以限长块复制和哈希，使用应用专用目录暂存。接收库提交前核对长度、SHA-256 和格式。相同内容只发布一次，文件名只作展示。所有数据提交完成后才回执。提供用户主动导出入口后，在应用帮助中说明卸载会移除应用专用资料。 [系统选片](https://developer.android.com/training/data-storage/shared/photo-picker) · [应用专用存储](https://developer.android.com/training/data-storage/app-specific)
- 每次配对核验邀请中指定的叶证书 SHA-256 指纹。配对码、票据、私钥、原始照片路径和系统 URI 只留在访问所需的边界内。日志和 UI 不输出凭证、完整路径和系统异常文本。
- Tailscale 使用邀请中的数值地址。中继外层 TLS 先验证系统信任链和主机名，再提交加入票据。相机随界面生命周期运行，二维码在本机解码。
- 本地热点通过 `WifiManager.startLocalOnlyHotspot` 按需创建。Android 13 起申请附近设备权限。Android 10 至 12 使用系统要求的定位权限。只在当前页面显示热点凭证，关闭热点或退出应用时释放自己的租约。另一台设备加入后继续使用局域网邀请。 [Android 本地热点](https://developer.android.com/develop/connectivity/wifi/localonlyhotspot)
- 蓝牙适配留在应用层。现代 Android 加入附近设备时按需申请扫描和连接权限，创建附近邀请时按需申请发布和连接权限。旧系统使用系统要求的定位权限。蓝牙数据使用 LE L2CAP CoC 与回环桥，两端数据继续使用证书固定的 TLS。NFC 在支持的设备上读取或准备空白 NDEF 标签。 [Android BLE](https://developer.android.com/develop/connectivity/bluetooth/ble/ble-overview) · [Android LE CoC](https://developer.android.com/reference/android/bluetooth/BluetoothDevice) · [Android NFC](https://developer.android.com/develop/connectivity/nfc/nfc)
- 正常使用依赖应用前台、设备在线和对端逐批确认。锁屏、系统结束进程、断线或权限撤销后，未确认的原件可以重新选择并按整张重试。新增后台运行、全量相册权限、删除传播或第三方云服务时单独规划。

## 目录和构建

Android 工程在 `android/`，用 `:protocol` 存放纯 Kotlin/JVM 协议、`:app` 存放 Android 适配和界面。由应用入口装配依赖，按功能在各模块内组织包。Gradle 用例从工程目录执行。

```sh
cd android
./gradlew -PprotocolOnly :protocol:test
./gradlew :app:testDebugUnitTest :app:lintDebug :app:assembleDebug
```

Apple 工程继续用根目录的 Xcode 和 SwiftPM 入口。跨语言用例共用 `Tests/Fixtures/Protocol/` 中的合成数据。从仓库根目录运行 `scripts/test-android-interop.sh` 可以运行 Swift 主机与 Kotlin 客户端互通，也可用 `MEMOLIGHT_ANDROID_INTEROP_HOST=android` 验证反向角色。SDK 路径、用户目录、签名和构建产物保留在本地。提交 Gradle Wrapper 和模块依赖锁。

用 `scripts/test-relay.sh --android` 启动实际中继服务并测试 Kotlin 客户端。用 `scripts/package-android.sh debug` 生成调试 APK。指定 `release` 会生成待发布者签名的 APK。图文指南使用 Apple 端与原型共用的 HTML、样式和资源。

## 正式版签名

GitHub 上的 Android 正式版从 1.0.1 起使用应用 ID `io.github.flyunique.memolight`。调试版沿用 `com.memolight.android`。两者可以共存，各自保存照片、设置和配对身份。安装正式版不会迁移旧版数据。卸载任一版本前，请先导出并核对该版本中要保留的照片。

下载 APK 后，用 Android SDK Build-Tools 中的 `apksigner` 检查签名。命令须成功，且唯一签名者的证书 SHA-256 摘要（`Signer #1 certificate SHA-256 digest`）须与下方一致。文件本身的 SHA-256 可另与发布页中的 `SHA256SUMS.txt` 核对。

```sh
apksigner verify --verbose --print-certs Memolight-1.0.1-Android.apk
```

```text
84646b7283facc5c8d0ac1a3de8f4b15e85f8e77c479a01436b93071da6d1411
```

自行构建时，在仓库外保存并备份自己的密钥库。将 Build-Tools 加入 `PATH`，在仓库根目录执行以下命令，按提示输入密钥库密码。示例使用 Build-Tools 36.0.0。

```sh
export PATH="$ANDROID_HOME/build-tools/36.0.0:$PATH"
./scripts/package-android.sh signed /path/to/release.p12 key-alias
```

脚本先构建未签名的 Release APK，再检查对齐、签名、验签并复查对齐。成功后输出 `dist/android/app-release.apk`。密码由 `apksigner` 从标准输入读取。使用其他密钥签名的 APK 无法直接覆盖官方正式版。维护者发布更新时应沿用正式签名密钥，递增 `versionCode`，核对应用 ID 和证书摘要，并验证旧版数据保留情况。[Android 应用签名](https://developer.android.com/studio/publish/app-signing?hl=zh-cn) · [apksigner](https://developer.android.com/tools/apksigner)

## 优秀参考

| 参考 | 用在本项目的做法 |
| --- | --- |
| [Android 架构建议](https://developer.android.com/topic/architecture/recommendations) | 单向数据流。界面将用户动作交给 ViewModel，会话状态适配成只读 UI 状态。平台数据访问由明确边界持有。 |
| [Android Architecture Samples](https://github.com/android/architecture-samples) | 单 Activity、按功能组织 Compose 画面，使用 Flow 和 ViewModel 分离交互与状态。现阶段通过构造参数注入核心接口。 |
| [Now in Android](https://github.com/android/nowinandroid) | 参考模块间依赖方向和独立测试边界。只有平台依赖或可独立验证的功能才单独拆模块。 |
| [Kotlin 编码约定](https://kotlinlang.org/docs/coding-conventions.html) | 包目录、命名、格式和 Kotlin API 的基础约定。工程内的协程、协议和异常规则见 [Kotlin 开发规范](kotlin-guidelines.md)。 |

## 验收分层

JVM 验证帧长度、邀请、错误处理、对端状态和真实 TLS 源端核验。无设备时仍可用 Mac 主机和 JVM 客户端做真实回环互通。Android SDK 构建验证 APK，NSD、权限和系统相册要在 Android 真机测。Tailscale 和公网中继要分别在实际网络验收。
