# Windows 11 客户端

光影拾记 Windows 版面向 Windows 11 x64。应用提供「工作台」「备份库」「设置」「使用指南」。宽窗使用左侧导航，窄窗保留同一工作台状态并切换到顶部导航。连接、选片、设置草稿和收发进度保留在本次应用会话内。配对时二维码和操作在宽窗并排，在窄窗纵排，复制反馈显示在原按钮。设置、备份库或指南中的来件提示保留当前页面。离线指南随视口缩放配图，正文和链接跟随应用外观。

## 渠道

| 渠道 | 创建与加入 | 传输边界 |
| --- | --- | --- |
| 局域网 | Windows 发布或发现 `_memolight._tcp.local.` 的本次服务。可显示二维码和复制邀请码，也可粘贴完整邀请码。 | 设备 TLS 1.3 核对邀请中的证书指纹。 |
| Tailscale | Windows 使用设置中已保存的本机 Tailscale 地址创建邀请，也可粘贴其他设备的邀请。 | 监听绑定指定 Tailnet 地址。加入沿用现有邀请地址和端口。 |
| 公网中继 | Windows 使用已保存的中继端点及密钥注册邀请，也可持本次邀请票据加入。 | 外层 TLS 通过随应用打包的 JDK 信任库验证服务器证书与主机名。中继转发内层设备 TLS 密文。 |
| 蓝牙直传 | Windows 与兼容的 Windows 或 Ubuntu 电脑使用「开始蓝牙配对」与「查找附近设备」。设备需支持对应的 BLE 中心和外设角色。 | 桌面 GATT 服务承载双向 TLS 字节流，使用相同的设备指纹与核对码。手机的 LE L2CAP 直传使用独立服务。 |
| BLE 附近配对 | Windows 可发布或读取现有局域网 BLE 邀请。 | BLE 用于发现，照片走局域网。 |
| NFC | 使用支持 PC/SC 的非接触读卡器，读取已格式化的 NFC Forum Type 4 标签可打开附近设备列表，也可向空白可写标签写入固定标记。 | 不覆盖已存在的 NDEF 数据。标签只保存公开的发现标记。 |

微软公开的用户态传输接口覆盖 GATT 与经典蓝牙 RFCOMM。当前其他平台使用的 LE L2CAP 由 Windows 驱动接口承接，因此 Windows 直传使用单独的 GATT 服务 UUID。现有 BLE 局域网服务标识和 NFC 标记保持兼容。 [Windows Bluetooth 驱动栈](https://learn.microsoft.com/en-us/windows-hardware/drivers/bluetooth/bluetooth-driver-stack) · [Windows GATT 服务端](https://learn.microsoft.com/en-us/windows/uwp/devices-sensors/gatt-server) · [NFC Forum Type 4 标签](https://nfc-forum.org/build/specifications/type-4-tag-specification)

## 模块与数据边界

| 位置 | 职责 |
| --- | --- |
| `android/protocol/` | Android 和桌面共用的纯 Kotlin/JVM 模块。管理线上邀请、会话帧、TLS、批次、共享快照和并发预算。 |
| `desktop/src/main/kotlin/com/memolight/desktop/` | Compose Desktop、选片与目录选择、窗口状态和逐台收发。一个工作台最多八条连接、同时两批，其中蓝牙最多一批。 |
| `desktop/.../pairing/` | JmDNS 发现与发布、桌面证书、配对生命周期。按邀请指定渠道建立连接。 |
| `desktop/.../storage/` | SQLite 中的分渠道设置、DPAPI、本地原件快照、JPEG／PNG／HEIC 验证及 v1 文件库。 |
| `desktop/.../nearby/` 与 `desktop/native/windows/NearbyBridge/` | NFC PC/SC 读写、WinRT BLE 发布与扫描、GATT 流和辅助进程回收。 |
| 备份库 HEIC 缩略图 | 使用 Windows 的 HEIF 图像扩展与本机解码能力。系统缺少对应解码器时按文件类型显示占位，也可直接打开原件。 [微软 HEIF 解码说明](https://learn.microsoft.com/en-us/windows/win32/wic/heif-codec) |

接收端先逐批确认，数据按限长块读写。每张原件校验长度、SHA-256 和格式后，在同一卷的最终位置排他发布，之后才回执。相同文件字节只保存一次，损坏的既有副本保留并报告错误。发送端使用可取消的本地快照，源文件和已完成副本保留。操作读写和网络握手在后台运行。

应用数据在 `%LOCALAPPDATA%/Memolight`。SQLite 保存接收位置及渠道配置。中继密钥通过当前 Windows 用户的 DPAPI 保护，并与服务器地址和端口绑定。长期配对私钥同样经 DPAPI 保护。身份文件缺失时创建，损坏时保留并报告错误。配对码、私钥、原件和完整路径留在其本地边界内。

## 构建与打包

Kotlin 和 Compose Desktop 可在开发主机编译运行。验证包的原生 Windows MSI 构建使用 Windows 11 x64、JDK 21、.NET SDK 10 与 WiX 3。打包脚本会先构建自带 .NET 运行环境的 BLE 辅助程序，再运行测试和构建安装包。安装包附带 JVM 运行环境。 [Compose Desktop 打包](https://kotlinlang.org/docs/multiplatform/compose-native-distribution.html) · [JDK 21 jpackage](https://docs.oracle.com/en/java/javase/21/jpackage/packaging-overview.html)

```powershell
.\scripts\package-windows.ps1
.\scripts\package-windows.ps1 -AppImage
```

```sh
android/gradlew -p android -PwindowsOnly :protocol:test :windows:test
android/gradlew -p android -PwindowsOnly :windows:run
scripts/test-windows-interop.sh
scripts/test-relay.sh --windows
```

JVM 测试与 macOS 桌面预览覆盖共享逻辑，Windows 验收仍需分别核对签名安装、目录选择、Windows 防火墙、网卡切换、DPI／键鼠、DPAPI、BLE 和实体 NFC 标签。Tailscale 在真实 Tailnet 单列验收，回环环境只验证协议与邀请寻址。使用公网中继的真实部署也单独记录。

在 Windows 上解压便携验证 ZIP 后，双击 `Memolight.cmd`。便携包由 `:windows:stagePortableWindows` 和 `scripts/package-windows-portable.py` 组装，需要 x64 WinRT 助手及带 SHA-256 校验的 Temurin 21 Windows JRE ZIP。打包前核对启动器入口与应用 JAR 中的类，旧入口的构建产物需要重新暂存。

## 本地验证记录

2026-12-03，在 macOS 通过 Swift 与 Windows 桌面 JVM 适配器互通。两端分别担任邀请端，局域网使用实际 Bonjour／mDNS，公网中继使用仓库中继和独立测试 CA。两条路径均验证拒收后继续双向备份、原件逐字节一致和改名重发去重。Tailscale 以回环替代 VPN 接口验证双向 TLS 会话。

桌面窗口在 macOS 上以 1040 × 760 dp、深色、默认字号完成工作台启动与渲染检查。Windows JVM 用例 24 项通过，2 项 Windows 专用用例在 macOS 上跳过。共享 JVM 协议 31 项通过，Android 单测与 APK 及 Mac、iOS scheme 构建通过。Windows x64 便携 ZIP 通过归档校验，包含 Windows GUI 运行时、x64 WinRT 助手和 13 个与仓库一致的离线指南资源。Windows 11 上的实际启动、MSI、DPAPI、GATT 连接和实体标签读写待验证。

### 工作台与指南复测

2026-12-03，在 macOS JVM 上验证 Windows Compose 生产组件。工作台使用 430 和 860 dp 内容宽度，分别检查浅色、深色、默认字号和模拟 150% 字号。生成、等待、复制反馈、确认及返回配对入口时，设备标题与上方摘要的位置保持一致。复制按钮恢复常态时，二维码和取消按钮没有移动。同步验证失败配对码保留、发送进度文案和单台重试的启用条件。

用真实 TLS 回环验证从设置页接收批次邀请。提示出现时设置页和草稿仍在，点「查看接收请求」才进入工作台。拒收回执正常返回。离线指南按 430 和 1040 dp 窗口对应的阅读宽度分别渲染深浅色。六张配图等比适配，文档宽度符合视口，中文标题跳转可用。

共享 JVM 协议、Windows JVM 测试、Android 单元测试与 APK 构建、Swift 测试和 Mac、iOS 两个 scheme 构建通过。Windows x64 便携验证包已重建并核对指南资源。Windows 11 真机的系统缩放、键鼠焦点和安装仍待验收。

### 窗口缩放回归

- 在 Apple Silicon Mac 的 Linux 容器中，以 Compose 桌面生产组件模拟 100% 和 150% 显示密度及两种外观。500 与 1030 dp 窗口来回切换时，设置页滚动偏移保持在当前可滚动范围内，已输入的五位端口值保留。端口框宽度为 128 dp，对应 128 和 192 渲染像素。
- 实测 430、830 和 860 dp 的工作台内容区。生成、等待、复制反馈、确认与取消时，渠道摘要、配对区域和下方设备标题的位置保持一致。Windows 桌面及共享协议 JVM 测试通过。新版 x64 ZIP 的启动入口、JRE 和 13 项离线指南资源已核验，旧入口 JAR 的打包请求被拒绝。
- 兼容环境的 x64 JRE 启动探测因 Rosetta 的 GDT 错误提前终止，引入 QEMU 加载器的探测也报告同一错误。光影拾记未进入运行。Windows 11 原生系统的显示缩放和外观切换仍待验证。 [Windows 显示缩放](https://support.microsoft.com/en-au/windows/hardware/display-graphics/change-your-screen-resolution-and-layout-in-windows) · [Windows 深浅色](https://support.microsoft.com/en-us/windows/experience/personalization/personalize-your-colors-in-windows)
