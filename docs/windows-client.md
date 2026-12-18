# Windows 11 客户端

光影拾记 Windows 版面向 Windows 11 x64。应用提供「工作台」「备份库」「设置」「使用指南」。宽窗使用左侧导航，窄窗保留同一工作台状态并切换到顶部导航。连接、选片、设置草稿和收发进度保留在本次应用会话内。配对时二维码和操作在宽窗并排，在窄窗纵排，复制反馈显示在原按钮。设置、备份库或指南中的来件提示保留当前页面。离线指南随视口缩放配图，正文和链接跟随应用外观。

## 渠道

| 渠道 | 创建与加入 | 传输边界 |
| --- | --- | --- |
| 局域网 | Windows 发布或发现 `_memolight._tcp.local.` 的本次服务。可显示二维码和复制邀请码，也可粘贴完整邀请码。 | 设备 TLS 1.3 核对邀请中的证书指纹。 |
| 局域网网页传输 | 工作台点「开启网页传输」，另一台设备用系统相机扫码或在浏览器打开复制的链接，无需安装客户端。 | 只在同一私网 IPv4 子网开放临时 HTTPS 和 WSS 服务，需核对浏览器证书并逐批确认。 |
| Tailscale | Windows 使用设置中已保存的本机 Tailscale 地址创建邀请，也可粘贴其他设备的邀请。 | 监听绑定指定 Tailnet 地址。加入沿用现有邀请地址和端口。 |
| 公网中继 | Windows 使用已保存的中继端点及密钥注册邀请，也可持本次邀请票据加入。 | 外层 TLS 通过随应用打包的 JDK 信任库验证服务器证书与主机名。中继转发内层设备 TLS 密文。 |
| 蓝牙直传 | Windows 与兼容的 Windows 或 Ubuntu 电脑使用「开始蓝牙配对」与「查找附近设备」。设备需支持对应的 BLE 中心和外设角色。 | 桌面 GATT 服务承载双向 TLS 字节流，使用相同的设备指纹与核对码。手机的 LE L2CAP 直传使用独立服务。 |
| BLE 附近配对 | Windows 可发布或读取现有局域网 BLE 邀请。 | BLE 用于发现，照片走局域网。 |
| NFC | 使用支持 PC/SC 的非接触读卡器，读取已格式化的 NFC Forum Type 4 标签可打开附近设备列表，也可向空白可写标签写入固定标记。 | 不覆盖已存在的 NDEF 数据。标签只保存公开的发现标记。 |

微软公开的用户态传输接口覆盖 GATT 与经典蓝牙 RFCOMM。当前其他平台使用的 LE L2CAP 由 Windows 驱动接口承接，因此 Windows 直传使用单独的 GATT 服务 UUID。现有 BLE 局域网服务标识和 NFC 标记保持兼容。 [Windows Bluetooth 驱动栈](https://learn.microsoft.com/en-us/windows-hardware/drivers/bluetooth/bluetooth-driver-stack) · [Windows GATT 服务端](https://learn.microsoft.com/en-us/windows/uwp/devices-sensors/gatt-server) · [NFC Forum Type 4 标签](https://nfc-forum.org/build/specifications/type-4-tag-specification)

Windows 和 Ubuntu 仅在可识别的 Wi-Fi 或以太网链路上生成或使用[同网段地址提示](architecture.md#接入渠道)，其他情况保留 DNS-SD。WinRT 读取公开 GATT 邀请时禁用缓存，短读或暂时失败最多再读一次，受原操作的总时限约束。直传前逐字节核对当前邀请。不会重放传输中的读写。

### 通过浏览器传输照片

Windows 和 Ubuntu 共用此入口。选择「局域网」，在配对卡点「开启网页传输」。已配对时先点「添加设备」。用「复制链接」分享给当前收发对象，或让对方用系统相机扫描二维码。链接 120 秒内只接受一个浏览器连接。取消配对、过期、切换渠道或接入成功后停止监听。退出工作台会话时断开连接。重新连接须生成新链接。

浏览器可能提示自签名证书。打开页面前，先在浏览器的证书查看器中核对完整 SHA-256 指纹与电脑配对卡一致。无法查看、指纹不同或浏览器阻止连接时，请取消并使用原生客户端。双方确认配对后，网页可以选择照片发给电脑，也可以接收电脑发来的照片。电脑按现有备份库规则校验和去重。网页仅在本页暂存最多 500 张、合计 128 MiB，接收后请逐张下载并核对保存结果，再清空暂存或关闭网页。

勾选网页设备时，工作台按选片时记录的文件数量和大小提示可能超限。网页会先检查已有内容，其他设备也有各自的接收库，因此提示不会阻止发送。网页报告暂存不足时，请先下载、核对并清空暂存，再重试或分批发送。「网页已接收」只代表校验后可下载。断开连接后仍可在该网页下载，刷新或关闭网页会释放暂存。重新配对改用客户端后，先前的网页回执仍保留原接收方和下载提示。

`HostRoute.Lan` 的可选 `WebUpgrade` 由桌面端注入。启用时，`LanHost` 使用指定私网地址上的单个随机端口，不发布 mDNS。`DesktopWeb` 仅响应内置的 [传输页面](../Sources/BackupLAN/Web/index.html) 和同源 `/session` 升级请求，校验子网、Host 和 Origin。分享链接把单次凭证放在片段中，启动页不含凭证，也不公开备份库或本机目录。升级后的二进制流交给现有 v3 会话，继续执行一次性凭证校验、双方确认、逐批授权及回执。仅原生客户端可以自动核对 TLS 证书指纹。多网卡环境自动选择首个符合条件的私网 IPv4 地址，需让两端连入对应子网并允许局域网连接。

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

### 共用工作台与接收位置恢复

「添加设备」和离线设备的「重新配对」共用连接容量判断。已有连接传输时可为其他设备配对。达到 8 台、已有配对任务或有待确认来件时先处理当前任务。附近助手查找超过 28 秒或发布准备超过 10 秒会结束本次操作。可重新查找、再次发出邀请或使用配对码，主动取消不显示错误。

选片时只记录来源版本。发送时对照读取前后的版本，首次成功读取后由共享快照保存长度和摘要，后续读取逐项核对。若提交过的选片仍有原件从未成功读取，重试或再次提交同一草稿前须「核对上次选片」。取消核对会保留草稿和既有结果。原件改变后需重新选片。发送端暂存空间不足与接收库写入失败分别提示。设备逐批授权、失败回执和 v3 帧格式保持兼容。

只有通过系统选择器明确选择接收位置时才能创建该位置下的 `Memolight` 目录及 v1 格式标记。SQLite 设置表在原版本上增加可空的 `backup_identity` 列，与目录路径一并保存。旧设置首次恢复时只读校验已有目录和格式标记，成功后再补入身份。旧版程序仍能读取原列。若回退后用旧版改了目录，新版检测到身份不符时须重新选择。目录缺失、被替换或标记无效时保留原记录，在原处提示重新连接备份盘或选择接收位置。发送端无需先选接收位置。

切回备份库会复核目录身份。同一库共用进行中的清单读取，切换库时取消旧读取。实际发布新记录后才使清单失效。重复接收或只发送后断开不会触发整库扫描。选片预览仅在可见时请求，工作台和图库共用按文件版本区分的 48 项缩略图缓存。

Windows 使用卷序列号与目录文件标识复核库身份。原件版本还包括文件大小、修改时间和 `FILE_BASIC_INFO.ChangeTime`。读取属性和备份库校验在后台执行。

## 构建与打包

仓库的 [Package Windows x64](../.github/workflows/windows-package.yml) 可在 GitHub Actions 手动运行。它在 Windows Server 2025 x64 构建机上执行共享协议和桌面测试，生成 MSI，验证按用户安装，然后将安装目录打包为便携 ZIP。解压这个 ZIP 后运行 `MemolightApp/Memolight.exe`。默认生成未签名验证包，工作流只读仓库，不会自动发布。Windows 11 的交互、网卡和外设验证仍需在对应设备上完成。

从 v1.0.2 起，原生 MSI 沿用 v1.0.0 的升级标识，按用户安装到 `%LOCALAPPDATA%\MemolightApp`。验证脚本只从这个目录生成便携包。JDK 21 为按用户安装的多级目录生成 WiX 定义时会漏掉中间目录的卸载规则（ICE64），因此使用单层程序目录。`%LOCALAPPDATA%\Memolight` 是用户数据目录，不能用作程序安装目录。JDK 21 的 WiX 模板会把描述同时写入安装包摘要与添加或删除程序的注释，Windows 描述需兼容代码页 1252，以免触发 `LGHT0311`。修改描述时同步核对 `.github/signpath/windows.xml` 中的 MSI 主题。

[v1.0.2 原生构建](https://github.com/flyUnique/memo-light/actions/runs/49824953144)和[安装验收](https://github.com/flyUnique/memo-light/actions/runs/49827020670)在 Windows Server 2025 x64 上通过。使用公开的 v1.0.0 MSI 升级，确认旧产品已注销、新产品版本正确、桌面与开始菜单快捷方式指向新版。升级后的 212 个文件与便携 ZIP 逐个核对 SHA-256 一致。安装版和便携版的「光影拾记」窗口均能响应并正常退出，升级和卸载均保留独立数据目录中的测试文件。未在 Windows 11 实机上验证网络、蓝牙和 NFC。

### SignPath 开源签名

签名政策及当前状态见 [Code signing policy](windows-signing.md)。申请获批后再配置以下步骤。

1. 按 [SignPath 的 GitHub 接入说明](https://docs.signpath.io/trusted-build-systems/github) 将项目关联到本仓库，使用 GitHub 托管的构建机。签名策略限定本仓库的 `main` 和指定工作流，每次签名由维护者人工审批。提交请求的令牌仅授予提交权限。
2. 在 SignPath 导入 [Windows 签名配置](../.github/signpath/windows.xml)。对照首次未签名构建生成的 MSI 核实摘要中的作者和主题，以及两个程序的产品名和版本。配置只匹配一个安装包、一个主程序和一个蓝牙助手。发布前同步 `desktop/build.gradle.kts` 的 `packageVersion` 和 `NearbyBridge.csproj` 的 `Version`。
3. 在 GitHub 的 Environments 建立 `windows-signing`，只允许 `main` 部署。将 `SIGNPATH_API_TOKEN` 保存为环境 Secret。将下方四项保存为环境 Variables，值使用 SignPath 控制台分配的实际 ID 或 slug。

   | 变量 | 对应设置 |
   | --- | --- |
   | `SIGNPATH_ORGANIZATION_ID` | 组织 ID |
   | `SIGNPATH_PROJECT_SLUG` | 项目 |
   | `SIGNPATH_SIGNING_POLICY_SLUG` | 正式签名策略 |
   | `SIGNPATH_ARTIFACT_CONFIGURATION_SLUG` | 上述 MSI 签名配置 |

4. 从 `main` 手动运行工作流并选择 `sign`。核对提交、测试和待签文件后，在 SignPath 批准本次请求。工作流最多等待一小时。拒绝、超时或验签失败时不会产生已签名发布包。
5. 仅从 `memolight-windows-x64-signed` 下载发布文件。全新的构建机先验证 MSI 的签名、发布者和时间戳，然后按用户安装并核对两个程序与 MSI 的签名证书、产品名及版本。便携 ZIP 从该安装目录生成。发布前在 Windows 11 上复核并将 MSI 和 ZIP 的摘要合并到该版的校验清单，发布说明中链接签名政策。

Kotlin 和 Compose Desktop 可在开发主机编译运行。验证包的原生 Windows MSI 构建使用 Windows 11 x64、JDK 21、.NET SDK 10 与 WiX 3。打包脚本会先构建自带 .NET 运行环境的 BLE 辅助程序，再运行测试和构建安装包。安装包附带 JVM 运行环境。 [Compose Desktop 打包](https://kotlinlang.org/docs/multiplatform/compose-native-distribution.html) · [JDK 21 jpackage](https://docs.oracle.com/en/java/javase/21/jpackage/packaging-overview.html)

```powershell
.\scripts\package-windows.ps1
.\scripts\package-windows.ps1 -AppImage
```

```sh
android/gradlew -p android -PwindowsOnly :protocol:test :windows:test
MEMOLIGHT_TEST_WEB=1 android/gradlew -p android -PwindowsOnly :windows:test --tests '*WebTransferTest' --rerun-tasks
android/gradlew -p android -PwindowsOnly :windows:run
scripts/test-windows-interop.sh
scripts/test-relay.sh --windows
```

JVM 测试与 macOS 桌面预览覆盖共享逻辑，Windows 验收仍需分别核对签名安装、目录选择、Windows 防火墙、网卡切换、DPI／键鼠、DPAPI、BLE 和实体 NFC 标签。Tailscale 在真实 Tailnet 单列验收，回环环境只验证协议与邀请寻址。使用公网中继的真实部署也单独记录。

仅在使用跨平台脚本生成的验证包或 v1.0.0 便携包时，解压后双击 `Memolight.cmd`。跨平台验证包由 `:windows:stagePortableWindows` 和 `scripts/package-windows-portable.py` 组装，需要 x64 WinRT 助手及带 SHA-256 校验的 Temurin 21 Windows JRE ZIP。打包前核对启动器入口与应用 JAR 中的类，旧入口的构建产物需要重新暂存。

## 本地验证记录

### 2026-12-12 局域网网页传输

#### 交互与性能复核

- 复核阶段用 macOS JDK 21 分别运行 `-PwindowsOnly` 和 `-PdesktopOnly`，桌面套件各通过 61 项、按环境跳过 12 项，其中 Chrome 用例另行启用并通过，验证实际下载内容、网页向电脑发送和再次发送去重。共享协议通过 40 项。TLS 1.3 回环新增桌面向网页发送后重发、被拒绝、重试、网页暂存不足、再次重试与去重。另测 500 张、128 MiB 边界和断开前最后一张已有回执却缺少批次确认的情况。
- 复核 430、830、860 dp 及浅色默认字号、深色 150% 字号的六种 Compose 场景。缩短窄窗邀请说明后，开启前后设备标题位置相同，复制反馈未移动取消按钮，取消及切换渠道均可继续操作。另在 430 dp 深色大字和 860 dp 浅色默认字号下，核对可能超限、部分接收、重试、取消勾选、断开与下载提示。确认新请求时隐藏上一次拒绝提示。更新后的 Windows x64 测试 ZIP 通过完整性检查，内置网页和 13 项指南文件均与源码一致。
- 用同一份网页资源在 JDK 21 上比较改动前后。通过 `ThreadMXBean` 测量当前线程的分配字节，预热后每轮 128 次，取 3 轮的单次中位数。仅创建 `DesktopWeb` 从 888,864 字节降至 16 字节，页面与脚本摘要改为首次请求时读取和计算，后续共用。创建 `WebSocketOutput` 并把一个完整 64 KiB 数据块写入空输出流从 65,680 字节降至 144 字节，完整帧直接写出，只有拆分写入才申请组帧缓冲。
- 同一台 macOS 电脑上的 JDK 21 以 `-Xms256m -Xmx512m` 各启 3 个独立 JVM。TLS 回环使用固定随机种子 12 生成的 3072 × 3072 PNG，28,333,695 字节，由测试端模拟浏览器。拒绝、双向发送并重发、核对原件和两端去重全流程中位用时 494 → 407 ms。`/usr/bin/time -l` 记录整个进程峰值 RSS 的中位数 384 → 404 MiB，含生成图片、测试端和主机。局部分配减少，整进程峰值没有降低。

#### 首次接通验证

- macOS 上的 JDK 21 分别用 `-PwindowsOnly` 和 `-PdesktopOnly` 启用网页测试。桌面套件各通过 59 项，11 项按环境跳过。共享 JVM 协议通过 40 项。Android 单测通过 35 项，调试 APK 构建成功。网页端到端测试需安装 Node.js 22 或更高版本和 Chrome。
- 本机 TLS 1.3 回环实测页面不含凭证、拒绝错误 Host、跨源升级、过大数据和错误凭证。工作台与模拟浏览器在同一连接完成拒收、再次确认、超过两个数据块的 PNG 互发与改名去重，原件字节一致。真实 Chrome 使用隔离配置并限定测试证书，320 × 568 深色窗口先拒收后接收，下载灯塔样张，1200 × 820 浅色窗口反向发送湖景再重发。下载和备份文件内容与样张逐字节相同，重发已有副本计入「已备份」。
- 独立 Compose 测试以 430、830、860 dp 内容宽度，浅色默认字号、深色 150% 字号，操作「开启网页传输」「复制链接」「取消配对」并切换渠道。校准后，六种场景的下方设备标题在开启前后位置均不变，复制反馈时取消按钮位置不变。Windows 便携测试 ZIP 的网页与 13 项离线指南文件和构建时源文件一致。未覆盖 Windows 11 实机、防火墙、多网卡、浏览器手动核对证书或手机扫码。

### 2026-12-12 选片、接收位置与附近配对

- macOS 上的 JDK 21 分别用 `-PwindowsOnly` 和 `-PdesktopOnly` 运行同一套桌面测试，各通过 53 项，另有 11 项按环境跳过。共享协议通过 40 项。Swift 和桌面 JVM 适配器分别发出一次局域网邀请，实际完成双方确认、拒收、交替收发、比对原件和重发去重。
- 移走备份目录、恢复原目录，再把同一路径换成另一个带有效标记的备份库。切回备份库时不会误建空库或接受替换库。也测试了丢失标记、不可写目录、旧设置补入身份、原地等长修改并恢复时间戳，以及取消核对后不发送。附近配对测试主动注入助手无响应和退出，核对本地超时与用户取消的不同反馈。
- 10 项独立 Compose 场景覆盖 430、830 和 860 dp、深浅色、默认和模拟 150% 字号。核对 430 dp 深色大字及 860 dp 浅色默认字号下的满额提示、查找恢复、选片核对与展开、提交和取消按钮。Windows x64 便携 ZIP 通过完整性检查，包内 13 项指南资源与源文件一致。未在 Windows 11 实机验证安装、卷标识读取、原件修改时间、DPAPI 或无线设备。

### 2026-12-03 互通与构建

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
