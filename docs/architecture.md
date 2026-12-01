# Memolight（光影拾记）架构

Mac 和 iPhone 使用同一份备份流程，分别从 Finder 文件与系统相册读取原件。[参考架构与重构决策](architecture-comparison.md)

## 模块与依赖

```mermaid
flowchart TD
    Apps[iPhone 与 Mac App] --> Core[BackupCore]
    Apps --> LAN[BackupLAN]
    Apps --> Storage[BackupStorage]
    Apps --> Sources[BackupSources]
    LAN --> Core
    Storage --> Core
    Sources --> Core
```

箭头表示编译依赖。两个原生 App target 共用本地 Swift Package。`Apps` 是组装点，将 `FileBackupRepository` 注入接收会话，并将发送方的照片来源与 `LANSession` 交给 `BackupRunner`。

| 模块 | 职责与接口 |
| --- | --- |
| `BackupCore` | `BackupRunner` 编排快照、摘要、查询、提交与进度。`PhotoSource` 封装原件准备，`PhotoBody` 提供异步分块读取与关闭，`BackupReceiver` 定义 `probe` 和 `commit`。依赖 Foundation 和 CryptoKit。 |
| `BackupSources` | `FilePhotoSource` 读用户授权的文件并创建快照。`PreparedPhoto(ownedSnapshot:displayName:)` 是 Mac 和 iPhone 共用的文件快照适配器，读取器与清理实现封装在此。 |
| `BackupStorage` | `FileBackupRepository` 实现 `BackupReceiver` 并协调文件事务。`BackupLibraryLayout` 管理布局、存储版本、暂存和独占发布。`PhotoFileFormat` 检查图像类型。`LocalConfigurationStore` 管理独立的本机配置数据库。 |
| `BackupLAN` | `Pairing` 负责 Bonjour、邀请与 TLS 身份。`Session` 分开处理发送端请求、接收端批次和入站字节流。`Transport` 管理消息格式与有界帧。 |
| `Apps` | `App` 持有入口，`Backup` 持有 `@MainActor` 界面模型，`Presentation` 按工作台、配对、批次和图库组织视图，`Platform` 用于 iOS PhotoKit 与相机适配。 |

平台权限与界面留在 App。局域网模块只通过 `BackupReceiver` 处理备份。源端本地照片 ID 和备份目录路径都留在本机。`Apps/` 是两个 Xcode target 共享的可构建文件夹。新增 Swift 文件会被两端收录，平台专有实现使用条件编译。`Info.plist` 与 Mac entitlements 通过各自的构建设置传入。 [Apple 的工程文件夹说明](https://developer.apple.com/documentation/xcode/managing-files-and-folders-in-your-xcode-project)

## 配对与批次生命周期

1. Mac 选定备份方向和接入渠道并创建邀请。iPhone 扫码或粘贴完整配对码，通过对应渠道发起设备间握手。Mac 始终是该握手的服务端，照片的发送与接收角色由选定方向决定。
2. iPhone 建立 TLS 1.3 连接，校验 Mac 对端证书的 SHA-256 指纹后，在加密连接内提交二维码中的 32 字节随机凭证。Mac 验证凭证、协议版本和有效期后消耗凭证并停止监听。配对码有效期为 120 秒，持有码即可尝试配对，两端仍需确认该连接上的角色。
3. 双方确认配对及方向，接收端此时需有可用备份库。会话可用于同一方向的多个批次。切换方向需结束会话并重新配对。
4. 每批先发送照片张数，接收方确认后才会发送照片描述和字节。接收会话必须配置确认回调后才能启用。显式拒绝可保留会话，断线则清除待确认提示。发送端从接收端结果累计新增与已备份，批次结束时补报本机读取等失败数量，接收端据此完成汇总。
5. 会话、选片与批次状态在内存中，已完成副本持久化到备份库。中断后重新配对并重发，整张重试。在应用重启后重新选片，接收端仍会识别完整副本。

界面按选片、等待接收确认、正在发送、完成和中断管理发送状态。断开会话后可以立即重新配对。较早一次原件读取的进度或结束回调只属于发起它的会话。图库在批次结束、断开连接或进入备份库时刷新，单张照片的进度通过会话回调更新。

二维码、会话消息、照片备份库和 Mac 的本地身份文件分别管理版本。局域网继续生成 `memolight-backup:1:`，包含会话 UUID、凭证、指纹和到期时间。远程渠道生成 `memolight-backup:2:`，增加渠道、目标地址、端口以及中继专用的加入票据。旧客户端仍可处理局域网邀请，无法解析远程邀请。三条渠道共用 **v2** 会话消息。两端版本须相同，且照片写入发生在配对与批次确认之后。备份库格式为 **v1**，由 `.memolight-format` 标记。

### 接入渠道

| 渠道 | 定位与建连 | 所需条件 |
| --- | --- | --- |
| 局域网 | Mac 发布临时 Bonjour 服务 `_memolight._tcp`，iPhone 根据会话标识连接 | 同一局域网内可发现服务 |
| Tailscale | Mac 将配置的 IP 或 MagicDNS 名称解析为虚拟网络的数值地址，在该地址上监听，将地址和实际监听端口写入邀请 | 双端 Tailscale 可互访，访问策略允许 iPhone 连接本次 TCP 端口 |
| 公网中继 | Mac 和 iPhone 各通过验证服务证书的 TLS 连接访问同一中继。两侧回环端点承载设备间的 TLS 1.3 会话，原有指纹校验和配对协议在其中运行 | 已部署中继、Mac 持有中继访问密钥、两端均在线 |

`BackupAccessRoute` 负责渠道与输入边界。`LANHost` 创建邀请，`LANSession.connect` 据此建立连接。`RelayTunnel` 管理中继通道的收发和释放，设备会话接管已配对的通道。协议处理、`BackupRunner` 与 `FileBackupRepository` 在各渠道上共用。选择渠道是每次配对的明确决定，断线后重新配对。

中继的创建密钥只用于 Mac 向中继注册。房间加入票据与设备配对凭证分别随机生成，Mac 注册时提交加入票据的摘要，iPhone 加入时提交票据。设备配对凭证在隧道内完成指纹校验后才传给 Mac。中继能看到访问 IP、会话时长与流量，服务仅在内存中匹配一对连接并转发密文。部署、资源上限和密钥配置见[中继运维说明](../Relay/README.md)。

## 文件数据与信任边界

- Mac 的长期 TLS 身份保存在应用容器的 `Application Support/Memolight/Identity/identity-v1.plist`。证书与私钥作为同一个版本化文件排他发布。首次创建时，目录仅属主可访问，文件仅属主可读写；身份目录排除在系统备份之外。拿到该文件即可复制本机身份，因此不得放入照片库、同步目录、导出包或日志。邀请的随机凭证与有效期在每次配对时重新生成。
- 首次运行文件存储版本时在本地生成新身份，旧版钥匙串条目留在原处。iPhone 扫描新码后按照码中的指纹核验连接。已有身份文件损坏、版本未知或权限不安全时，应用报告错误并保留文件。
- Mac 从文件选择器获取用户授权的文件，`FilePhotoSource` 在安全作用域内制作临时快照。Mac 接收时在用户授权目录下使用 `Memolight` 子目录，并通过安全作用域书签恢复访问。
- iPhone 从 PhotoKit 授权照片中读取静态原件到临时快照。读取禁止从 iCloud 下载，原件未在本机时提示先下载。接收到的文件存在应用容器的 `Application Support/Memolight` 中，通过应用查看和系统分享导出。
- `BackupRunner` 逐张读取快照来计算 SHA-256，需要传输时重新打开同一快照，处理结束后关闭读取器并清理快照。已取消的任务会丢弃迟到的快照，并在读取、查重和发送边界检查取消。iPhone 正在读取系统原件时可能要等 PhotoKit 回调后才能清理。`PhotoDescriptor` 包含小写十六进制摘要、字节数与展示名。接收端检查 JPEG、HEIC 和 PNG 静态格式并保留原始字节。
- 连接串行处理请求。消息帧带类型及长度，JSON 控制帧限 16 KiB，照片数据帧限 64 KiB。接收端校验帧、请求 ID、批次状态及数据长度，收齐后才接受结束标记。照片写入按块处理，内存开销不随单张文件大小增长。可恢复的单张错误有独立应答。破坏帧边界或断线会结束会话。
- Bonjour 只用于找到服务，TLS 证书指纹、单次凭证和双方确认共同约束对端。接收端独立校验摘要、长度和图片格式。远端展示名只存入元数据，本地路径由校验后的摘要和识别出的扩展名生成。

### 本机配置的事实来源

Mac 在沙盒 `Application Support/MemolightState/settings.sqlite3` 中保存安全作用域书签和上次选择的备份方向。应用通过 `LocalConfigurationStore` 读写具有明确类型的字段。数据库使用独立的模式版本，每次修改只更新对应字段。窗口重新打开时从数据库恢复选择。配对仍需手动发起，会话方向由双方当次确认。

升级时读取旧的 `UserDefaults.backupFolder`。数据库中缺少书签时才导入已有授权，事务成功后再清理旧偏好。数据库已有书签时以数据库为准。系统提示书签过期且仍能解析时续写授权，无法解析时提示重新选择目录。数据库损坏或版本过新时保留原文件并显示本地配置错误。降级到仅支持旧偏好的版本时，需重新选择原备份目录，库内的照片和元数据仍可使用。

本机设置以 SQLite 为准。判断照片是否已备份时，接收端仍校验所选库中的原件和摘要。Mac 的长期配对身份由专用身份文件保存。iPhone 继续从当前连接取得备份方向。

## 提交、重试与恢复

备份库内每个已提交的条目为 `<sha256>/`，含 `photo.<ext>` 和 `metadata.json`。提交时先在同一库下创建并锁定 `.pending-<uuid>`，边写边校验长度和摘要，校验图像格式并写入元数据，再用排他重命名一次发布整个目录。网络端仅在接收端提交成功后回执。并发提交相同内容时只发布一份，后提交者校验已存在的文件并返回已备份。

`probe` 对已存在的文件重新校验字节数、摘要与图片格式，通过后跳过上传。JPEG 需包含主图结束标记，HEIC 的顶层数据块须满足声明长度。旧库中校验失败的条目会保留原件并报告异常。确认消息丢失、再次选择同一批或改名重发都保留首次提交的副本与展示名。同名不同内容各自保存。浏览时最多读取每条记录 16 KiB 的元数据，跳过无法读取的条目并统计数量。初始化 v1 版本标记同样采用独占原子发布，支持多个实例同时打开新库。

应用保留源照片与已提交副本。失败、取消时清理当前暂存，重新打开备份库时清理超过 60 秒且能取得锁的遗留暂存目录。库直接从已提交目录生成列表，暂存条目不会出现在备份库中。

## 扩展和验证边界

- 新来源实现 `PhotoSource`，新的传输方式实现远端 `BackupReceiver`。新增存储实现时沿用 `probe`、`commit` 已定义的完整性与幂等语义。协议、二维码和存储的格式变化分别在各自所属模块处理。
- 实时同步、相册关系和照片版本属于后续流程，可复用当前配对、传输和内容存储。SHA-256 是文件内容键，照片身份及变更记录按未来同步规则单独建模。
- `swift test` 覆盖核心编排、文件来源、存储、Mac 回环协议及本地配对身份的读写。设置 `MEMOLIGHT_TEST_BONJOUR=1` 可额外检查本机 Bonjour 广播。相机扫码、系统权限、真机上的原件和双向局域网交互需在实际设备上检查。 [测试覆盖与分层](architecture-comparison.md#验证分层)
