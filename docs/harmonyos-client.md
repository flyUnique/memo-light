# 原生鸿蒙客户端

工程位于 `harmonyos/`。使用 ArkTS、ArkUI 和 Stage 模型，工程兼容基线为 API 12。手机、平板和电脑共用同一个 `entry` 模块，分别声明 `phone`、`tablet` 和 `2in1` 设备类型。 [Stage 工程](https://developer.huawei.com/consumer/en/doc/harmonyos-guides-V5/start-with-ets-stage-V5) · [模块设备类型](https://developer.huawei.com/consumer/en/doc/HarmonyOS-Guides/module-configuration-file/)

## 功能与渠道

两端确认配对后均可选片发送，每批由接收设备确认。在「已配对设备」中可以继续添加设备，选片一次并逐台查看进度、结果和重试。本地库可预览及使用系统文件选择器导出照片。

| 能力 | HarmonyOS 5（最低 API 12） | HarmonyOS 6.0（API 20）及更新版本 |
| --- | --- | --- |
| 局域网 | 扫码或粘贴后可在同网段直连，或通过 mDNS 查找本次服务。BLE 发现的局域网邀请只用 mDNS。均校验 TLS 1.3 证书指纹。 | 可创建和加入。创建端临时发布 mDNS，可选择用 BLE 广播附近局域网邀请。 |
| Tailscale | 加入 v2 邀请，按其中的 Tailnet IPv4 或 IPv6 地址直接连接。 | 可创建和加入。创建端监听保存的本机虚拟地址。完整的 `.ts.net` 名称先解析并核对为 Tailnet 地址。两端均需已有可互访的路由。 |
| 公网中继 | 可创建和加入。创建端在「设置」保存服务器、TLS 端口和中继访问密钥。 | 沿用相同方式。 |
| 蓝牙传输 | BLE 用于发现附近局域网邀请。 | 两端支持 LE L2CAP 时可创建和加入蓝牙邀请。 |
| 扫码与 NFC | 支持扫码的手机和平板通过华为 Scan Kit 扫描二维码。所有设备都可粘贴完整配对码。具有 NFC 能力的设备可在应用前台读取标签进入附近发现，并向空白可写 NDEF 标签写入固定标记。 | 沿用相同入口。 |

创建局域网和 Tailscale 邀请需要 API 20 的 TCP 服务端关闭接口，以便取消、过期或成功接入后释放临时监听。蓝牙传输检查 API 20 的 LE L2CAP 和 PSM 能力。系统或硬件不具备所选能力时，在当前配对卡提示可用方式。 [Network Kit API 变更](https://developer.huawei.com/consumer/en/doc/harmonyos-releases/js-apidiff-networkkit-6003/) · [蓝牙 Socket](https://developer.huawei.com/consumer/cn/doc/HarmonyOS-references/js-apis-bluetooth-socket/) · [Scan Kit 系统扫码](https://developer.huawei.com/consumer/cn/doc/HarmonyOS-references/scan-scanbarcode-api/) · [NFC 前台读写](https://developer.huawei.com/consumer/en/doc/harmonyos-guides/nfc-tag-access-guide/)

### 配对与连接

局域网和 Tailscale 创建端由 Network Kit 监听临时 TCP 端口。每个候选连接先由 `ChannelHost.attach` 通过原生 OpenSSL 建立 TLS 1.3，再交给配对协议。监听端最多同时保留四个候选连接，握手上限取 15 秒与邀请剩余时间中的较小值。取消或过期时清理所有候选连接。成功配对后撤销监听和广播，只保留已接入的连接。加入端使用系统 TLS 1.3 客户端并核对邀请中的证书指纹。

扫码和粘贴使用同一个加入流程。鸿蒙 1.0.0（4）起，两端均支持[带地址的局域网 v1 会话标识](architecture.md#接入渠道)时，加入端可跳过组播发现。创建端仍然发布 mDNS 服务。仅普通配对码可携带地址，创建和加入都要求默认网络是非 VPN 的 Wi-Fi 或以太网。目标须为同网段的其他私网 IPv4 主机，排除网络地址、广播地址和 32768 以下端口。地址只用于尝试连接，发送凭证前须核对证书指纹。直连出现网络错误时，给本次服务的 mDNS 查找最多 5 秒。未找到服务时重新检查当前网卡和网段，仍满足条件才重试直连一次。取消或身份不符时立即结束，不切换渠道。

旧配对码、缺少网络信息或不满足直连条件时，加入端浏览 `_memolight._tcp`，同时准备按完整服务名解析。350 毫秒内未收到匹配通知时主动解析。第一次解析失败后等 500 毫秒重试，仍保留接收迟到广播的机会。只允许一个在途解析。局域网发现和 TLS 建连共用 15 秒时限。Tailscale 另受邀请剩余时间限制。API 22 及以上单独设置 TLS 建连超时，地址提示为 3.5 秒，其余为 10 秒。取消、过期和成功都停止浏览并清除计时器。

局域网扫码、粘贴与 BLE 发现先校验结构。加入端本地判断已过期、且表面过期不足 24 小时的邀请，仅允许在指纹固定的 TLS 内[询问原创建端](architecture.md#本机展示状态与恢复)。核实前不发送令牌或附近配对随机数。表面过期达到 24 小时直接拒绝。创建端的 120 秒有效期、双方手动确认和逐批授权不变。普通解析、Tailscale 和中继继续严格检查本地到期时间。

附近发现限前台 15 秒，选中设备后停止扫描。服务发现超时、特征缺失和读取不完整时，释放首个 GATT 客户端并重试一次。每次最多 6 秒，重试沿用当前 MTU。取消、权限不足、蓝牙关闭、设备能力不足或标识已变化时不自动重试。读取 GATT 邀请并校验设备提示后，局域网邀请立即释放 GATT。蓝牙传输限定本次设备和 PSM，只能接入一次。打开 LE L2CAP 时保持 GATT 连接，数据通道关闭时一并释放。取消、读取失败或连接失败也会释放，迟到的套接字立即关闭。权限、蓝牙开关、能力不足和邀请失效分别提示，未知平台异常不直接展示。

## 窗口与输入

ArkUI 根据当前窗口宽高切换布局。宽度至少为 840 vp 且宽于高度时，标签栏在左侧，备份库可用双列。窄窗和竖窗使用底部标签栏。工作台和设置的卡片依序铺满可用内容宽度，与备份库共用页边距。切换布局时保留当前页面、连接、选片、传输和设置草稿。 [华为平板与电脑适配指南](https://developer.huawei.com/consumer/en/doc/best-practices-V14/bpta-tablet-2in1-guide-V14/)

「备份」「备份库」「设置」共用 ArkUI 的滚动边缘回弹。页面内容不足一屏时，上下拖动也要有反馈。验收时在未配对、等待扫码、空备份库、已有照片和设置草稿状态下，从顶部下拉、从底部上推并松手。内容应逐帧回到原边界，导航保持固定，当前页、选片和输入保持不变。长列表还要检查能否正常滚到最后一项。 [ArkUI 滚动组件通用接口](https://developer.huawei.com/consumer/cn/doc/harmonyos-references/ts-container-scrollable-common/)

「加入对方」集中放置扫码、粘贴和查找附近设备。「邀请对方」显示本次渠道和该渠道可用的创建操作。发出附近邀请后，界面提示在另一台设备上查找本机显示的标识。连接进度和取消放在一起。局域网或 Tailscale 在提交凭证前因网络故障中断，可在邀请有效期内重试。过期或设备身份校验失败时重新获取配对码。

已配对设备的标识、渠道和状态左对齐。「添加设备」跟随分组标题，单台连接操作紧邻所属设备。发送卡显示目标数量和临时标识，同一标识出现多次时加上设备序号。窄窗或放大文字后，连接操作按原顺序换行，批次结果和「重试这一批」继续跟随所属设备。

电脑可复制、粘贴和显示配对码。「选择照片」打开系统文件选择器，只请求用户选中的文件。手机和平板打开系统相册选择器。按钮支持原生鼠标点击与键盘焦点。渠道继续按设备能力启用。 [系统文件选择器](https://developer.huawei.com/consumer/en/doc/harmonyos-guides/select-user-file) · [ArkUI 焦点控制](https://developer.huawei.com/consumer/en/doc/harmonyos-references/ts-universal-attributes-focus/)

收到来件时保留当前页面，设备行显示「待确认接收」，断开操作放入「管理连接」。用户点「查看接收请求」后才可确认或拒绝本批。查看与决定分别核对请求编号和截止时间。接收卡和跨页提示共用会话时限，按设备启动后的时间显示倒计时。超过时限只结束相应连接。收发中仍可添加或重新配对设备。已有配对流程、待确认的接收请求或八条连接时，暂时不能添加。新设备默认勾选，从下一次提交起生效。同时最多处理两批，其中蓝牙最多一批。

设备行的原选片和新草稿可分别展开，缩略图只读取已授权条目。接收端同意后才为传输准备原件。选片中还有条目上次未能读到时，再次使用这份选片会提示「核对上次选片」。已读原件如发生变化，发送端在查重前将对应条目标为失败。发送修改后的版本需要重新选择。多目标发送、重试、重发和结果按[统一交互规则](design-guidelines.md#选片设备与批次)处理。

## 模块与数据边界

| 目录 | 职责 |
| --- | --- |
| `protocol/` | 纯 TypeScript 的邀请、帧边界、配对和批次状态。使用与 Swift、Kotlin 共用的测试夹具。 |
| `network/` | ArkTS mDNS、本地设备身份、TLS 监听和通道适配。中继外层用系统 CA 校验证书链，再检查配置的域名或 IP 与叶证书 SAN。端到端会话仍固定设备证书 SHA-256 指纹，邀请凭证只进入通过设备校验的通道。 |
| `cpp/` | OpenSSL 3.5 LTS 的 N-API 封装。内存 BIO 限制密文缓冲。加入端在握手中核对叶证书指纹，之后才开放应用数据读写。 [OpenSSL 官方发布](https://www.openssl-library.org/source/) |
| `nearby/` | 临时 BLE 广播与 GATT 邀请、LE L2CAP 字节流和 NFC 前台读写。GATT 邀请只提供本次 UUID、指纹、到期时间和端口。NFC 标签固定写入 `memolight-nearby:1`，保留已有标签内容。 |
| `storage/` | 系统相册或文件选择授权、限长读取、SHA-256 和 JPEG／PNG／HEIC 校验。保存到沙盒备份库，用同卷的暂存目录发布原件与元数据。提交锁覆盖已存在检查与发布，任何旧文件异常均保留旧文件。 |
| `backup/` 与 `pages/` | 组合配对渠道、工作台状态和设备批次。提供「备份」「备份库」「设置」「使用指南」。独立保存各设备结果，所有目标读完或退出后释放共享原件快照。 |

ArkUI 观察工作台和各连接行，页面与动作入口共用可用性判断。点击发送、重试或确认时重新核对提交、设备批次或接收请求的编号。每份选片按条目在内存保留首次成功读取的摘要和长度，直到草稿和相关设备行都已释放该选片。发送端优先在应用缓存目录创建快照，无法建目录时仅尝试应用临时目录。两处都按相同的闲置条件清理，读取中的临时快照随最后一位使用者释放。发送端暂存失败只在本地细分提示，对端继续按 v3 报告发送端未能提供原件。进度更新共享不可修改的失败序号记录，展示结果时才展开完整序号。

快照、接收和导出写入都按字节视图的起点与剩余长度截取独立缓冲，并显式指定本次写入长度。短写只继续写入剩余部分。对 PNG 快照，在发出查重请求前先检查文件结构，拒绝 IEND 之后仍有额外内容的文件。保留源文件，接收端继续独立校验原件。

v3 双方仍须手动确认。仅当对方在 `ready` 中明确声明数值 `commitWindow` 为 4，发送端才会连续发送最多四张查重结果为缺失、单张不超过 56 KiB 的照片。每份正文仍按原顺序发送，每条回执单独校验请求编号并计数。遇到较大照片或同批重复摘要时先等前面的回执。未声明或声明无法识别时，逐张提交并等待回执。接收端仍逐张校验并落盘后确认，套接字缓存上限保留 256 KiB。

与新版 Swift、Kotlin 主机互传时沿用相同的协议。鸿蒙的推送式接收队列不声明 `bodyStream`，两端仍协商 `bodyWindow`。仅当双方声明相同的 192 KiB 窗口时，发送端每发满一段非末尾正文就等接收端报告已消费的字节数。接收端写入失败时继续读取至结束帧并报告失败。中间回执不能替代最终落盘确认。缺省或无法识别的值沿用原方式。与旧端的大图传输仍受接收速度和 256 KiB 队列上限影响。

同一进程中打开同一备份库的窗口共用清单读取。扫描期间完成的本地写入按摘要合并，无须重新扫描整个目录。部分条目异常时显示可读条目和异常数量。「重新读取」从目录重建清单，失败时保留上次可用结果。最后一个窗口关闭后释放清单。查重始终校验备份库原件。

蓝牙和公网中继的双端与局域网、Tailscale 的创建端共用原生 OpenSSL 内存 BIO。创建端和加入端直接在 LE L2CAP 或中继密文字节流上建立设备 TLS 1.3 会话。因此 HarmonyOS 5 可以通过公网中继创建和加入邀请。进入后台撤销尚待接入的局域网及蓝牙邀请并停止附近发现。远程邀请可在原有效期内短暂切换应用分享。配对和收发都在前台操作。

通过「设置」独立保存各渠道参数。中继访问密钥存入应用的加密关系数据库，修改服务器或端口后须提供对应凭证。长期设备证书和私钥保留在应用沙盒的专用目录，已损坏的身份文件保留并报告错误。协议错误映射为稳定中文提示。配对码、沙盒路径及照片 URI 保留在各自边界内。图片按系统选片授权读取，本机库的 SHA-256 以正式提交的原件为准。 [PhotoViewPicker](https://developer.huawei.com/consumer/en/doc/harmonyos-references-V5/js-apis-photoaccesshelper-V5/) · [Socket](https://developer.huawei.com/consumer/en/doc/harmonyos-references/js-apis-socket/)

## 开发与验证

- 原生界面和 Kit 适配用 `.ets`，共享协议和夹具用 TypeScript。明确类型和资源所有权。ArkUI 回调只更新状态，文件和网络通过异步接口处理。保留 API 12 基线，并单独检查 API 20 能力启用与取消时的资源释放。
- 按创建、加入、两端确认、选片、收发、拒收、断线和重试逐项核对。系统扫码、权限、BLE 广播与发现、LE L2CAP、NFC 实物标签和 Picker 分别在受支持的原生设备上验证。互通测试覆盖真实 TLS、双向收发、拒绝和重发去重。构建产物与本地签名材料留在工作区。
- 完整构建使用带 API 20 或更新声明的 DevEco Studio 或官方命令行工具中的 Hvigor、OHPM 和 Native SDK。蓝牙直传通过系统版本和接口能力检查后才启用，安装兼容基线仍为 API 12。原生库还需要完整 Perl 和 GNU Make。构建下载固定版本的 OpenSSL 3.5.10，校验归档的 SHA-256，再为 ARM64 和 x86_64 静态链接。可将已下载的同一归档通过环境变量 `MEMOLIGHT_OPENSSL_ARCHIVE` 传给构建。真机安装需要开放平台证书和设备调试描述文件。 [DevEco Studio 安装](https://developer.huawei.com/consumer/en/doc/harmonyos-guides/ide-software-install/) · [Hvigor 构建](https://developer.huawei.com/consumer/en/doc/harmonyos-guides/ide-command-line-building-app/)

```sh
node --test harmonyos/tests/*.test.mjs
harmonyos/tests/interop.sh swift
harmonyos/tests/interop.sh android
node harmonyos/tests/check-sdk.mjs "/path/to/sdk/12/ets" --without-scan-kit
scripts/package-harmonyos.sh --prepare-assets
scripts/package-harmonyos.sh debug
```

公开 OpenHarmony SDK 缺少华为 Scan Kit，命令中的 `--without-scan-kit` 仅用于公开 SDK 的检查。完整扫码构建使用华为 HarmonyOS SDK。

### 构建与发布签名

| 命令参数 | 构建产品 | 包名 | 输出 |
| --- | --- | --- | --- |
| `debug` | `default` | `com.memolight.harmonyos` | 开发 HAP，沿用原开发配置 |
| `release` | `production` | `io.github.flyunique.memolight.hmos` | 未签名的 APP 和 HAP |
| `signed` | `production` | `io.github.flyunique.memolight.hmos` | 验签通过的 APP 和独立 HAP |

产物按命令参数分别写入 `dist/harmonyos/` 下的同名目录。正式包与开发包拥有独立的应用沙盒，保留开发包即可保留原备份和设置。正式包优先使用 `AppScope/production/resources` 中的名称与直角图标，桌面名称与华为登记的「光影拾记 Memolight」一致。开发包继续显示「光影拾记」。

签名使用 JDK 21 和 DevEco Studio 随附的 `hap-sign-tool.jar`。在仓库外准备同一别名的 `.p12` 密钥库、`.cer` 发布证书链及 `.p7b` 应用市场发布 Profile。密钥与密钥库使用相同密码。交互运行时按提示输入密码，也可从密码管理器通过标准输入提供一行密码。私钥和密码分别加密备份，不写进工程、命令参数或构建日志。

```sh
scripts/package-harmonyos.sh release
scripts/package-harmonyos.sh signed /path/to/signing-directory memolight-release
(cd dist/harmonyos/signed && shasum -a 256 -c SHA256SUMS)
```

脚本检查 Profile 签名、分发类型、有效期、包名和构建模式，分别签署 APP 与独立 HAP，验签并比对嵌入的 Profile。默认 APP 按 Hvigor 规则签署外层归档，内部模块由应用市场处理。提交应用市场时使用 `Memolight-signed.app`。独立 HAP 使用同一发布 Profile，不作为通用侧载安装包。真机调试另配调试证书与包含设备的调试 Profile。脚本只生成本机文件。[华为发布准备工作](https://developer.huawei.com/consumer/cn/doc/app/agc-help-release-app-prepare-0000002306311921/) · [Hvigor 打包配置](https://developer.huawei.com/consumer/cn/doc/HarmonyOS-Guides/ide-hmos-hvigor-build-profile-app/)

### 验证记录

- 2026-12-18，见[鸿蒙双机配对与批次验收](audits/2026-12-18-harmonyos-pairing.md)，区分云真机、协议互通与平台替身。
- 2026-12-18，在 OpenHarmony API 12 ArkUI Previewer 中用页面原生构建器和模拟会话复测滚动边缘。390 × 844 vp 浅色默认字号下，未配对、等待扫码、空备份库、设置草稿四种状态下拉 155 px，修复前内容位移均为 0，修复后位移 133 至 135 px。另测发送方已选片、接收方待确认、360 × 788 与 755 × 736 vp 两种窗口、1100 × 720 vp 侧栏和双列备份库、320 × 600 vp 深色模拟 150% 字号。320 × 500 vp 下分别滚到等待扫码页、四张样片列表和设置页底部再上推 115 px。共 16 组场景，逐帧核对回弹中间位置和松手后的边界，导航位置稳定。窗口分别渲染，未验证真机折叠过程或华为云测结果。
- 2026-12-17，针对 1.0.0（3）审核反馈构建 1.0.0（4）。DevEco Node 加载本机 TLS 扩展后 85 项通过，需运行对端的用例另用 Swift 和 Kotlin/JVM 各通过一次。两端原有解析器均能识别携带地址的 v1 会话标识。模拟网络及蓝牙事件覆盖组播缺失、迟到发现、错误指纹、地址回退、重复接入、权限错误和取消后回调。API 12 公开 SDK 检查排除 Scan Kit，完整 SDK 构建包含扫码。发布 APP 和 HAP 通过签名与 Profile 核对，检查两个 ABI、许可及指南。尚未在 Mate 80 Pro 上复测，也未完成鸿蒙双机联调。
- 2026-12-16，使用 DevEco Studio 完整 SDK 分别构建开发包与正式包，核对两个包名和调试标记。正式版 1.0.0（3）的 APP 及独立 HAP 均通过 SDK 验签。比对证书链、发布 Profile、设备类型、ARM64 与 x86_64 原生库、OpenSSL 许可和离线指南。开发包被正式签名流程拒绝，修改后的 HAP 副本未通过验签。Node 加载本机 OpenSSL 3.5.10 扩展后通过 75 项，单独运行的 Swift 及 Kotlin/JVM 互通均通过。未连接鸿蒙真机，未提交应用市场。
- 2026-12-12，DevEco Node 运行协议、存储和工作台测试，加载本机 N-API 库。共享设备动作表覆盖空闲、传输中、接收待确认、正在配对和满额。验证同一 URI 的同长度替换、重新配对后重试、明确重新选择和迟到的确认。公开 API 12 SDK 的类型检查排除 Scan Kit。使用 DevEco Studio 完整 SDK 生成未签名调试 HAP，核对两个原生库架构、ArkTS 字节码和离线指南。
- 在本机真实 TLS 回环中，Node 鸿蒙协议客户端分别与 Swift 和 Kotlin/JVM 主机完成拒绝、双向收发、重发去重。另用独立测试程序发送四张内容不同、每张 54,825 字节的 JPEG。鸿蒙接收时暂扣回执，收到第四份正文后再发出首份回执。两条链路均通过双向字节核对及四张重发去重。
- 用 Node 内存通道传输相同的 100 张小图，给每份提交回执加入 4 毫秒模拟延迟。逐张提交与每组最多四张交替执行各三轮，每轮结束后核对内容。发送耗时中位数分别为 594.19 毫秒和 169.89 毫秒。此项只衡量会话协议，未计入真实网络、TLS 和磁盘写入。
- 存储测试通过 Node 文件系统适配器读取同一组 100 张样片，每读取五份元数据插入一张，共写入五张。首次展示 105 张所需目录扫描从两次降至一次，元数据读取从 205 次降至 100 次。缓存命中仍为零次读取，手动刷新仍读 105 份元数据。另在 Node 中连续记录 500 项失败、保留每次进度，单批数组切片复制的元素数从 125,750 降至零。100 批耗时五轮中位数从 4.13 毫秒降至 1.23 毫秒。这些数据只覆盖本机适配层与纯逻辑，未测设备峰值内存或界面帧时间。

- 自动化测试覆盖共用帧、证书固定、双向备份、同时发起、拒收、失败恢复、共享快照和独立去重。用 SQLite 验证配置重新打开后仍可读取、两个渠道分别保存和中继凭证对应原端点。该测试通过替代关系数据库接口运行，应用加密由设备上的 ArkData 管理。
- 原生 OpenSSL 在 macOS 主机通过 TLS 1.3 双向传输、错误指纹拒绝和缓冲上限测试，C++ 测试也通过 ASan 和 UBSan。Node 使用主机 N-API 库和实际的 ArkTS 流适配交换并去重照片。另通过运行中的 Python 中继建立双层 TLS，核对错误 CA 或域名时不发送中继凭证，并验证中继在正确票据下双向转发。
- macOS Swift 和 Android Kotlin/JVM 分别作为邀请端，同运行于 Node 的鸿蒙协议客户端建立证书固定的 TLS 1.3 会话。验证拒收后继续双向备份，接收字节相同，改名重复发送时只留一份。Mac 和 iOS scheme 本机构建通过。
- 使用公开 OpenHarmony 5.0.0.71 SDK 和 Hvigor 6.26.22，在 Linux x86_64 容器编译并生成未签名验证 HAP。临时验证配置使用 OpenHarmony 的 `default` 设备类型并关闭扫码入口，归档包含 ARM64、x86_64 原生库、ArkTS 字节码和图文指南。 [OpenHarmony 5.0.0 SDK](https://repo.huaweicloud.com/openharmony/os/5.0.0-Release/)
- 窗口适配的自动化测试覆盖 840 vp 临界点、竖窗回退和三类设备共用入口。改动通过公开 SDK 构建，验证 HAP 内的图文指南与源文件一致。Swift 和 Kotlin/JVM 的两条本机 TLS 互通测试均通过。
- 2026-12-02 23:06，公开 SDK 的 Linux Previewer 在加载最小测试页时因资源路径无效异常退出一次。修正路径后未再次崩溃，但预览器仍未加载测试页控件。应用没有在预览器中启动，窗口切换和键鼠交互仍待实测。
- 2026-12-03，使用公开 OpenHarmony SDK 的 ArkUI Previewer 渲染生产设备行、选片卡和两种窗口布局。注入本批发送侧的已连接、已拒收、已断开并有部分结果三种状态。320 × 700 vp 深色、默认字号下，局域网和 Tailscale 设备信息与「断开连接」同排，恢复操作在窄屏换行。1100 × 720 vp 浅色、默认字号下，添加设备、断开和断线恢复操作右对齐，两张卡片的左右边缘对齐，同一组数据下选片标题上移约 91 vp。320 vp 浅色下模拟文字放大至 200%，设备名称和恢复按钮文字完整换行。深色使用应用的深色调色板，放大字号由预览夹具模拟，设备配对由本机 TLS 互通用例单独验证。
- 本轮 Linux Previewer 在 09:46 启动路径校验时退出一次，09:48 因资源路径不符合运行时要求触发一次 SIGABRT，09:53 在截图保存后的退出清理中触发一次 SIGSEGV。修正仅供预览使用的资源目录后重新完成渲染，验证工具保存截图后主动结束进程。故障仅影响预览，商用系统上的签名安装、整机配对、系统字号和键鼠焦点留待设备验证。
- 待真机验收的路径包括三类设备的签名安装、平板横竖切换、电脑窗口缩放和键鼠交互、Scan Kit、系统选片与导出、局域网 mDNS、Tailnet、公网接入、LE L2CAP 及 NFC 实物标签。商业打包需要华为 HarmonyOS SDK 和签名材料。 [DevEco Studio 安装](https://developer.huawei.com/consumer/en/doc/harmonyos-guides/ide-software-install/)
