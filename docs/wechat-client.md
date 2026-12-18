# 微信小程序 · 局域网传照片

小程序一次连接一台 Mac、Windows 或 Ubuntu 电脑。支持 JPEG、HEIC 和 PNG 静态照片。电脑创建邀请，配对后双方轮流发送，接收方逐批决定是否保存。只需要同一局域网，照片不经公网服务器。

## 第一次传照片

1. 手机和电脑连接同一 Wi-Fi，或让电脑通过网线接入同一局域网。允许微信和电脑上的光影拾记访问本地网络。
2. 电脑打开「工作台」，选择「局域网」，点「生成配对码」。在二维码旁选「微信小程序」。已经配对了其他设备时，先点「添加设备」。
3. 手机打开光影拾记小程序，点「扫描配对码」。也可选择「使用配对码连接」，粘贴电脑在「微信小程序」选项下复制的配对码。配对码仅供本次使用，请勿公开分享。
4. 核对两端的六位设备标识，分别点「确认配对」。保持小程序在前台。
5. 从手机发往电脑时，在小程序点「选择照片」，选好后点「发送照片」。在电脑点「查看接收请求」，核对数量和保存位置后点「确认接收」。
6. 从电脑发往手机时，在同一个连接里由电脑选片发送。小程序点「查看接收请求」和「确认接收」。原件副本会出现在下方「备份库」。需要放入系统相册时逐张点「保存到相册」。

两端同时发起或对方拒收后，可点「重试这一批」。接收库根据实际文件内容去重。手动导出到系统相册是单独操作，反复点按可能产生多份相册副本。清理微信数据、移除小程序或更换手机前，请先另存重要照片并核对结果。

| 情况 | 可以这样处理 |
| --- | --- |
| 电脑没有「微信小程序」选项 | 更新电脑端，选择普通局域网配对码。检查是否有私网 IPv4 地址。多网卡时程序采用首个符合条件的本地网卡。 |
| 连接失败或扫码后提示无效 | 核对两端时间，重新生成配对码。检查访客网络隔离、电脑防火墙和微信本地网络权限。客户端码、附近配对和网页链接不能作为小程序码。 |
| 发送中断 | 切回小程序，必要时重新配对、选片并重发。已校验保存的照片会跳过。 |
| 没有足够空间 | 小程序每张最多接收 32 MiB，文件还受微信本地配额限制。大照片或大量备份建议用原生客户端。导出到相册后，小程序仍保留已接收的原件。 |
| 相册无法保存 | 检查写入相册授权、手机剩余空间和格式支持。已接收副本仍在小程序备份库。 |

## 本地构建与真机预览

仓库根目录执行以下命令。需要 Node.js 22 或更高版本、Bash、curl、shasum、tar、zip 和 unzip。Apple Silicon Mac 首次构建自动下载并验证固定版本的 WASI SDK 和 Mbed TLS。在其他构建机上通过 `WASI_SDK_PATH` 指向本机的 WASI SDK 35。

```sh
scripts/package-wechat.sh
```

用微信开发者工具导入 [wechat/](../wechat/)，或将 `dist/wechat/光影拾记-微信小程序.zip` 解压到一个空目录并导入。仓库用 `touristappid` 占位。真机预览需要可用的微信小程序 AppID 和对应开发权限。可以在构建时设置环境变量 `WECHAT_APP_ID`，脚本只替换 ZIP 内的配置，源码不记录个人 AppID。开发者工具里保留域名和证书校验，使用较新的稳定基础库，按所用微信接口配置隐私保护指引。点「预览」后用手机微信打开，再在小程序内扫描电脑的临时配对码。构建脚本不会上传、审核或发布小程序。

## 传输与存储边界

扫码和粘贴共用同一个入口。配对码在本机看来已过期或剩余超过 180 秒时，若与到期时间相差不足 24 小时，只允许在 TLS 证书指纹核对后询问电脑。必须收到原会话标识和原到期时间的肯定答复，才会发出一次性令牌。核实失败或配对码已失效时重新生成。仅本机有效且尚未接通的邀请允许原地重试。

微信与网页使用相同的 192 KiB 正文回执。中间回执表示已消费的字节数，不能计作保存成功。网页完成可下载项登记、小程序完成备份库提交后才发最终回执。

- **邀请**。桌面将原始局域网邀请封装为 `memolight-wx:1:<IPv4>:<端口>:<原始 v1 配对码>`。小程序只接受规范的 RFC 1918 IPv4、32768 至 65535 端口、完整 UUID、两个 32 字节 Base64 字段和有效期。两种码共用一次性凭证与 120 秒倒计时，原生端继续用 Bonjour 或 mDNS 解析旧码。旧电脑需要升级才能提供地址。微信 [TCP 接口](https://developers.weixin.qq.com/miniprogram/dev/api/network/tcp/wx.createTCPSocket.html) 限制局域网对端、端口和创建频率。此入口不依赖[微信 mDNS](https://developers.weixin.qq.com/miniprogram/dev/framework/ability/mDNS.html)。
- **安全连接**。主线程负责微信 API，[Worker](https://developers.weixin.qq.com/miniprogram/dev/framework/workers.html) 中的 [WXWebAssembly](https://developers.weixin.qq.com/miniprogram/dev/framework/performance/wasm.html) 实例运行 Mbed TLS 3.6.8。每次连接都用 [wx.getRandomValues](https://developers.weixin.qq.com/miniprogram/dev/api/device/crypto/wx.getRandomValues.html) 的 48 字节随机数据初始化 CTR_DRBG。只启用 TLS 1.3 临时密钥交换，认证自签名叶证书的 DER SHA-256 指纹并验证握手签名，成功后才发 v3 hello。每次连接新建 Worker，断开时终止。脚本核对依赖归档 SHA-256，随包保留上游许可。未引入明文传输或浏览器证书例外。
- **会话**。[构建步骤](../scripts/wechat-worker.mjs) 从 [网页内置资源](../Sources/BackupLAN/Web/index.html) 取出同一份 `transferWorker`。微信适配层提供 TLS 字节流、定时器、编解码、原件分块读取和本地库。会话保持原有 v3 帧、SHA-256、双端确认、90 秒接收决定、逐张回执和批次结果。控制帧上限 16 KiB，照片帧上限 64 KiB，按 TLS 实际写入长度推进。Worker 与主线程按 256 KiB 以内的块交换文件数据。TCP 写入通知只表示提交给本机接口，备份成功依据对端回执。
- **原件**。[wx.chooseMedia](https://developers.weixin.qq.com/miniprogram/dev/api/media/video/wx.chooseMedia.html) 请求原图，一批最多选择 20 张。以微信实际返回的字节为准。接收端只在 Worker 内为当前照片分配最多 32 MiB 的校验缓冲。验证长度、SHA-256 和静态图片格式，通过后在 `USER_DATA_PATH/memolight-v1` 排他创建暂存文件。回读确认摘要与文件长度后，在同一私有目录内重命名，成功才回执。微信未提供独立的禁止覆盖式重命名参数，依靠专用目录、单写队列和发布前再次检查目标。校验失败保留已有副本。只清理本模块的未完成暂存文件。
- **容量**。微信[本地用户文件和缓存文件合计上限](https://developers.weixin.qq.com/miniprogram/dev/framework/ability/file-system.html)为 200 MB。照片不会自动从小程序库移除。用户主动[保存到相册](https://developers.weixin.qq.com/miniprogram/dev/api/media/image/wx.saveImageToPhotosAlbum.html)时申请写入权限。不要把小程序存储当作唯一的长期备份。

## 验证

```sh
scripts/package-wechat.sh
node scripts/wechat-worker.mjs --check
node --test scripts/test-wechat.mjs scripts/test-web-client.mjs
node scripts/test-wechat-interop.mjs --self-test
swift build --build-tests
node scripts/test-wechat-interop.mjs swift
node scripts/test-wechat-interop.mjs desktop
node scripts/test-wechat-interop.mjs windows
```

互通测试先独立运行自检，确认退出成功并输出 `WeChat driver ready`。电脑需有私网 IPv4，Swift 测试需要 macOS，桌面 JVM 测试使用 JDK 21。测试用临时身份和独立目录，只连接本机发布的邀请。Node 替代微信 API 和线程消息通道。真实的 WASM、TCP、TLS、v3 和文件读写均参与测试。`MEMOLIGHT_WECHAT_PHOTO` 可指定用于验证的 JPEG 测试样片。请勿使用私人照片。

2026-12-16 在 Mac 上完成以下验证。

- Swift 主机、Ubuntu 共用桌面 JVM 目标和 Windows JVM 目标分别与小程序逻辑交换 16,940,579 字节的测试 JPEG。三组均在同一配对内完成拒收、双向收发、双向重发去重和字节核对。Swift 另验证了错误指纹拒绝、双方同时发起和忙碌后重试。首次大帧写入忽略了 TLS 短写，已修正并复测。
- 小程序专项用例覆盖配对码、拆帧、帧长度、来件操作、损坏副本、空间不足、发布失败和清理边界。Swift、共享 JVM、两个桌面目标、网页 Worker、Chrome 双向联调和交互原型回归通过。Mac 与 iOS 模拟器构建通过。
- Mac 原生工作台在 1040 × 760 和 640 × 760 窗口核对生成、切换扫码方式和取消。独立 Compose 测试在 430 和 830 dp、浅色默认字号与深色 150% 字号核对切换、复制和设备区坐标。无蓝牙时宽窗的额外说明曾造成 26 dp 位移，已合并并复测。
- WXML 和 WXSS 用 `miniprogram-compiler` 进行离线编译。用编译后的页面结构在 Chrome 近似检查扫码、确认、来件、重试和进度，覆盖 320 像素深色 150% 字号、390 像素浅色和 820 像素深色默认字号。没有横向溢出。
- 尚未用正式 AppID 在微信开发者工具和 iOS、Android 微信真机验收。需要检查隐私授权、扫码、系统相册返回的字节、HEIC 导出、TCP 连接和大图内存、写入配额、锁屏中断、重新打开后去重。Windows 和 Ubuntu 的实体设备局域网与防火墙也待验证。
- Mac 通用版归档后，在解压目录验证了 arm64 与 x86_64 签名和内置传输页面。仅本机临时签名，未公证。实测时段未发现光影拾记的新增崩溃报告。18 时 30 分另有 3 份由 Orca 启动的 `osascript` 异常退出报告，均在本次界面测试结束后生成，未发现与应用或构建失败相关的证据。
