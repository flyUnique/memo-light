# Memolight（光影拾记）局域网照片备份设计

本文保留首版的产品背景和方案取舍。当前模块、接口和版本以 [架构文档](../../architecture.md) 为准。

## 产品目标

Memolight 为 iPhone 和 Mac 提供手动照片备份。用户每次选择一个发送端和一个接收端，将选中的照片通过同一局域网复制到接收端。每次任务只朝一个方向传输，首版覆盖 iPhone → Mac 和 Mac → iPhone。源照片与已完成的备份都由应用保留。实时同步、相册镜像和删除传播留到后续规划。

首版针对用户手动选择的一批静态照片。每批开始前由接收端确认照片数量。两端在任务期间保持应用打开，可查看备份进度以及新增、已备份和未完成的数量。重新运行同一批照片时，接收端的已备份内容保持幂等。

## 传输方案

- **局域网直传**是已选方案。两台设备连在同一局域网上，传输由一端直接完成到另一端。两端需要同时在线。
- **iCloud 中转**允许两端错开在线时间。CloudKit 私有数据库方案依赖同一 iCloud 账户并需要云端存储照片。 [Apple CloudKit 文档](https://developer.apple.com/documentation/cloudkit/ckcontainer/privateclouddatabase)

两端采用原生 SwiftUI，并共用 Swift 实现的备份协议、内容校验和接收逻辑。Mac 使用 Network framework 发布 Bonjour 服务，iPhone 发现并连入。Mac 作为连接监听端，照片仍可沿任一方向传输。首次建立连接时按系统要求申请本地网络权限。 [Apple 本地网络权限说明](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy)

每次在 Mac 上开启配对时生成限时二维码。二维码包含该会话的 Bonjour 服务标识、Mac 安装独有的 TLS 证书指纹以及高熵单次配对凭证。iPhone 扫码后验证对端指纹，在 TLS 内提交凭证。Mac 在凭证通过验证后接受该连接，并在发送或接收前确认方向。配对凭证成功使用后失效，已连接的两端在当前会话内可以执行多个任务。连接断开后，用户重新配对并按照片重试。Mac 的私钥保存在钥匙串，使用 Apple 的 TLS 实现。开发计划负责选定证书生成方式、协议字段和超时参数。 [Apple 局域网 TLS 身份说明](https://developer.apple.com/documentation/network/creating-an-identity-for-local-network-tls)

## 照片来源与保存位置

| 方向 | 发送端选择照片 | 接收端查看备份 |
| --- | --- | --- |
| iPhone → Mac | 从授权的系统照片中手动多选 | 在 Memolight 中查看，或通过 Finder 打开首次选定位置下的 Memolight 备份文件夹 |
| Mac → iPhone | 从 Finder 中手动多选图像文件 | 在 Memolight 的本地备份库中查看，按需通过系统分享导出 |

iPhone 接收的照片默认留在应用内，卸载应用会移除这部分本地数据。接收到的照片不自动写入系统「照片」。Mac 仅在选定的本地目录下创建和写入 Memolight 文件夹，应用重启后复用已授权的位置。接收端的备份库是去重范围，系统「照片」及其他文件夹中的副本各自独立。

首版支持 JPEG、HEIC 和 PNG 静态原件。iPhone 读取 PhotoKit 的原始静态照片资源，保留其文件字节与内嵌元数据。仅在来源已具备本地原件时传输。提示用户先下载还只存在于 iCloud 的原件，再重试；单张处理失败时仍继续备份其他可读照片。Live Photos、视频、RAW、编辑历史和相册结构暂缓。Mac 以文件实际格式判断是否支持。 [Apple PhotoKit 资源说明](https://developer.apple.com/documentation/photos/phassetresourcemanager) · [Apple PhotoKit 网络访问选项](https://developer.apple.com/documentation/photos/phassetresourcerequestoptions/isnetworkaccessallowed)

## 模块边界与依赖关系

两个原生 App target 共用一个本地 Swift Package。App 在启动时组装对应平台的照片来源、局域网会话和本地备份库。共享模块之间的依赖如下。

| 模块 | 职责 | 依赖 |
| --- | --- | --- |
| `BackupCore` | 定义照片描述、备份结果与错误，编排逐张准备、查询、传送和结果汇总 | Foundation、CryptoKit |
| `BackupStorage` | 管理备份库，持久化并校验照片，提供列表与只读导出 | `BackupCore`、系统文件 API |
| `BackupLAN` | 封装 Bonjour 发现、配对、TLS 和消息收发，将消息转换为接收接口调用 | `BackupCore`、Network、Security |
| iPhone / Mac App | 组装依赖，处理系统权限、照片选择和备份任务界面 | 三个共享模块与对应平台的 API |

`BackupCore` 通过注入的接口执行任务，因而可以用本地实现验证，也可以走网络。`BackupLAN` 的入站会话由 App 注入本机 `BackupStorage`，两个模块可各自测试和替换。照片权限、Mac 目录书签及配对界面留在各端 App；证书身份、消息编码与连接生命周期封装在 `BackupLAN` 内。

## 底层接口契约

以下 Swift 签名表达模块间的调用合同。具体类型定义由实现计划细化。

```swift
public protocol PhotoSource: Sendable {
    func prepare(_ item: SourceItemID) async throws -> PreparedPhoto
}

public protocol BackupReceiver: Sendable {
    func probe(_ photo: PhotoDescriptor) async throws -> PhotoPresence
    func commit(_ photo: PhotoDescriptor, body: PhotoBody) async throws -> PhotoCommit
}
```

- `PhotoSource` 由 iPhone 的照片库适配器和 Mac 的文件适配器实现。`SourceItemID` 只在该来源内有效。`PreparedPhoto` 提供长度、展示名称和可按块读取的稳定文件快照。核心通过快照计算摘要并读取同一组字节进行传输。每次打开得到独立的顺序读取器，完成、失败或取消后关闭，临时快照由准备它的来源清理。
- `PhotoDescriptor` 传递内容摘要、字节长度和展示名称。文件路径和系统相册标识留在平台适配器内。`PhotoBody` 通过拉取读取提供有上限的字节块，明确区分读到末尾、取消和读失败。文件库与网络实现都按块处理，内存用量随块大小变化。
- `BackupReceiver` 同时由本地文件库和局域网远端代理实现。`probe` 返回「需要传输」或「已备份」，发现库中现有文件损坏时返回明确错误。`commit` 消费并校验完整数据，再返回「新增」或「已备份」。`probe` 只用于节省传输，最终去重与确认由接收端的 `commit` 负责。
- `BackupStorage` 另外提供备份列表和按摘要读取的只读接口。浏览和导出由 App 调用，备份编排无需知道文件布局。首版每个连接串行处理一张照片，连接中止时当前照片与后续照片保留待重试状态。来源单张读取错误可记录后继续；网络中断结束当前任务，已确认结果仍显示在汇总中。

## 版本与后续扩展

- 局域网协议在传输前协商版本，备份库单独记录格式版本。遇到不支持的协议版本时在写入前结束任务；遇到不支持的备份库版本时保留现有数据并提示升级。将来若需迁移，由 `BackupStorage` 管理库格式，网络端的字段演进由 `BackupLAN` 管理。
- 新增照片来源时实现 `PhotoSource`。新增传输通道时实现远端 `BackupReceiver`，服务端继续调用自己的接收端存储。两种扩展都可以复用当前备份流程及结果语义。
- 未来的同步是独立工作流，可复用配对、数据传输和内容存储。同步需要的照片标识、版本和变更记录届时单独设计；当前 SHA-256 继续表示文件内容，用于完整性校验和副本去重。

## 接收顺序与幂等规则

1. 发送端准备每张照片的原始文件，用分块读取计算 SHA-256，随后提交内容摘要、长度和用于展示的原文件名。
2. 接收端按内容摘要查找已提交的照片。已有匹配且完整的照片时，答复「已备份」。相同字节只保存一份，即使文件名不同；同名照片的内容不同则各自保留。相同内容重试时保留首次提交的展示名称。
3. 对新照片，接收端将数据写入备份库所在卷的临时位置，分块验证长度和摘要，核对支持的图像格式。照片及其最小展示元数据一起形成准备提交的目录；其正式路径只由摘要决定。上传文件名仅用于展示。
4. 校验通过后，在同一卷上原子提交目录，提交操作禁止覆盖。遇到另一个任务已完成相同内容的情况，校验已提交结果并返回「已备份」。完成确认只在提交成功后发送。备份库直接以已提交目录为准，任何浏览索引都可重建。
5. 断网、取消、退出应用或写入失败时保留已完成照片。未完成的数据不进入备份库，临时文件可在任务结束后或应用下次启动时清理。首版按整张照片重试；已经完成但因断线未收到确认的照片会被识别为「已备份」。发现已提交文件异常时明确提示，由用户处理现有文件。

## 首版验收

- 用照片来源替身与临时文件库验证两端共用的备份流程，覆盖重复提交、提交确认丢失、同摘要并发到达及失败后清理。对局域网协议单独验证版本不匹配、连接截断和确认消息。
- 在同一局域网使用一台 Mac 和一台 iPhone 真机配对，两个方向各完成一批照片。接收端支持查看，抽样核对原文件字节一致。
- 重复选择同一批照片、用不同文件名重发相同字节，以及重启接收端后重发，接收端为每个内容摘要只保留一个完整副本。同名的不同文件都能查看。
- 分别在照片接收一半、提交完成但发送端尚未收到确认时中断连接。重新备份后每张完成照片恰好有一份，部分文件不出现在备份库。
- 临时写入失败、磁盘写满、权限拒绝、配对过期和不支持的文件产生明确反馈。取消或重试时，已经完成的备份及源照片均保留。

## 待确认的首版取舍

手动选照片、双向均可发起单向任务、Mac 文件夹与 iPhone 应用内备份库、静态原件范围和按文件字节去重是设计建议。模块边界、来源与接收接口以及独立的版本管理是扩展性设计建议。最低系统版本、应用签名及真机调试方式、任务状态的具体呈现由实现计划确定。
