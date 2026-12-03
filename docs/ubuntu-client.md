# Ubuntu 客户端

光影拾记 Ubuntu 版面向 Ubuntu 24.04 LTS amd64 桌面。工作台、备份库、设置和离线指南与 Windows 共用实现。宽窗使用侧栏，窄窗使用顶栏。窗口缩放保留设置页的滚动位置，界面随 GNOME 文字缩放和深浅色偏好更新。缩放和切换页面保留当前选片、配对和传输状态。来件提示出现在当前页面，由用户决定何时打开接收请求。

## 渠道

| 渠道 | 操作与条件 |
| --- | --- |
| 局域网 | 在同一可互访网络创建或加入邀请。JmDNS 发布和查找本次服务，配对码可复制或扫码，数据使用设备 TLS。 |
| Tailscale | 先将设备连入可互访的 Tailnet。Ubuntu 创建邀请时监听绑定「设置」中保存的本机 Tailscale 地址。加入方可直接粘贴邀请。 |
| 公网中继 | 创建邀请前在「设置」保存管理员提供的端点与密钥。加入使用本次邀请票据。应用验证中继的服务端证书，中继转发端到端 TLS 密文。 |
| 蓝牙直传 | Ubuntu 和 Windows 桌面可通过共用 BLE GATT 服务配对并传输。发起方需要支持 BLE 外设广播，加入方需要支持 BLE 中心角色。GATT 承载设备 TLS，双方仍需核对校验码并逐批确认。 |
| BLE 附近配对 | 已开启并可由 BlueZ 使用的 BLE 适配器可参加附近发现。使用局域网邀请时，BLE 提供发现，照片由局域网传输。 |
| NFC | PC/SC 非接触式读卡器可读取已格式化的 NFC Forum Type 4 标签并打开附近列表。空白可写标签可写入公开的发现标记，已有 NDEF 内容会保留。 |

在工作台选择本次渠道。配对后任一端都可发起下一批，接收方逐批确认。每个窗口最多连接八台设备，同时处理两批，其中蓝牙最多一批。接收库按 SHA-256 去重，同名但内容不同的照片各自保留。

## 模块与本地数据

- `desktop/` 维护共用的 Compose Desktop 工作台、桌面配对和存储。平台代码放在 `desktop/native/` 或对应的 Kotlin 适配边界。
- `android/protocol/` 维护 Kotlin/JVM 的邀请、证书固定、TLS 会话、照片快照和并发预算。Ubuntu 和 Windows 沿用同一线上协议。
- SQLite 设置和长期 TLS 身份保存在 `$XDG_DATA_HOME/memolight`，默认为 `~/.local/share/memolight`。远程凭证和 TLS 私钥使用应用数据目录中单独的 256 位密钥进行 AES-GCM 加密。数据目录由当前用户独占（`0700`），密钥文件权限为 `0600`。读取身份失败时保留原件并报错。
- 临时快照使用 `$XDG_CACHE_HOME/memolight`，默认为 `~/.cache/memolight`。首次接收由用户选择保存位置，应用在该位置的 `Memolight` 目录写入备份。接收库要求支持同卷原子无覆盖提交，Linux 通过 `renameat2(RENAME_NOREPLACE)` 发布完整照片。

[Compose Desktop 打包](https://kotlinlang.org/docs/multiplatform/compose-native-distribution.html) · [Linux renameat2](https://man7.org/linux/man-pages/man2/rename.2.html)

## 构建与安装

在 Ubuntu 24.04 amd64 上使用 JDK 21，并把 `JAVA_HOME` 指向该 JDK。构建需要 `fakeroot` 和 `unzip`。

```bash
android/gradlew -p android -PdesktopOnly :protocol:test :desktop:test
MEMOLIGHT_LINUX_NEARBY_HELPER="$PWD/desktop/native/linux/NearbyBridge" \
  android/gradlew -p android -PdesktopOnly :desktop:run
scripts/package-ubuntu.sh
sudo apt install ./dist/memolight_0.1.0_amd64.deb
```

安装包携带 Java 运行时和离线图文指南，并声明 HEIC 缩略图的解码依赖。安装后可从应用菜单启动 Memolight，也可运行 `/opt/memolight/bin/Memolight`，打开的窗口标题为「光影拾记」。文件夹选择优先使用 Zenity，文件管理器通过系统默认关联打开。可按设备补充系统能力。

| 用途 | Ubuntu 软件包 |
| --- | --- |
| 蓝牙附近配对 | `bluez`、`python3-dbus`、`python3-gi` |
| NFC 读写 | `pcscd`、`libpcsclite1` 和读卡器所需驱动 |
| 文件管理器、目录选择和中文字体 | `xdg-utils`、`zenity`、`fonts-noto-cjk` |
| GNOME 深浅色与文字缩放 | `gsettings-desktop-schemas` |
| HEIC 图库缩略图 | `heif-thumbnailer` 和 `libheif-plugin-libde265` |

## 验证

- Ubuntu 本地测试使用真实 TLS 双向发送，核对逐批拒绝、重发去重和接收原件字节。mDNS 发布和查找在独立网络命名空间或两台设备之间验证。
- 在 Ubuntu 上运行 `scripts/test-relay.sh --ubuntu`，以独立的临时 CA 和本地中继验证协议的两个方向。实际 Tailnet 与外网中继部署分别验证。
- 在 Ubuntu 上运行 `dbus-run-session -- /usr/bin/python3 -B desktop/native/linux/test_nearby_bridge.py -v`，用隔离的 D-Bus 模拟 BlueZ，验证发现、单台接入和 GATT 字节流。实体蓝牙与 NFC 读卡器分开验证。
- 安装验收核对应用菜单、宽窄窗、外观、指南和系统选择器。配对验收分别记录局域网、实际 Tailnet、公网中继和 NFC/BLE 硬件结果。

### 本轮结果

- 两个普通用户的 Ubuntu 24.04 amd64 容器在同一虚拟网桥上连续三次通过 mDNS 发现、TLS 配对、双方交替收发 HEIC、拒收后重新发送，以及改名重发去重。两端收到的原件均逐字节匹配。
- Ubuntu 的本地中继通过临时 CA 验证了逐批拒收、双向传输和重发去重。隔离容器内用 Tailscale 地址段验证指定地址绑定及双向收发。实际 Tailnet 和外网中继部署留待对应网络复测。
- BlueZ 辅助程序通过隔离 D-Bus 测试。早期夹具因测试连接断开提前退出一次，修正夹具后通过。蓝牙射频和 NFC 实体标签留待对应设备复测。
- Ubuntu 24.04 amd64 的 Xvfb 桌面上安装并关闭应用，检查 1030 × 730 与 500 × 650 窗口、默认字号、设置、目录选择和离线图文指南。在宽窗生成、复制并取消配对码，卡片与上方摘要位置保持稳定。窄窗切换系统深浅色，当前页面和控件位置保持稳定。Mac 和 iOS 模拟器目标重新构建通过。

### 桌面布局复测

- 重新安装 Ubuntu `.deb`，在 1030 × 730 和 500 × 650 窗口分别以浅色、深色、100% 和 150% 系统字号检查工作台、备份库、设置和离线指南。应用运行中调整 GNOME 文字缩放即时生效，重新启动时读取当前比例。430 × 650 窗口在 150% 下按序换行显示导航。
- 设置页滚到接收文件夹和 NFC 后拉宽，再缩回窄窗，保持在设置列表靠下的位置。滚动偏移会按新视口的可滚动范围裁剪。
- 默认字号的宽窗配对卡高度由 320 px 减至 276 px。浅色和深色下均实际生成、复制并取消配对码，卡片和渠道摘要的位置保持稳定。150% 的同宽窗口仍并排显示说明与二维码。TLS 端口框宽 128 dp，两种字号下标签和内容均可读。
