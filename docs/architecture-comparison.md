# 架构对比与重构决策

Mac 和 iPhone 共用备份核心。文件来源、接收库和多渠道传输分别封装在独立模块，应用负责连接系统选择器和本机界面。

| 参考 | 观察 | Memolight 的选择 |
| --- | --- | --- |
| Apple 本地包与 Food Truck | Apple 建议将可独立维护的代码放入同仓库 Swift Package。Food Truck 源码有 `App` 和 `FoodTruckKit` 目录，展示多平台 App 与共享实现的拆分。 [Xcode 本地包](https://developer.apple.com/documentation/xcode/organizing-your-code-with-local-packages) · [Food Truck 源码](https://github.com/apple/sample-food-truck) | Mac 和 iPhone 各自保留打包目标，避免在共享代码里混入相机、相册和保存目录权限。Swift Package 内增加 `BackupSources`，实现文件来源与快照生命周期。 |
| Immich | 架构文档把技术实现放在 repositories 内，接口使用自身领域类型。其多客户端架构通过服务端和数据库协调数据。 [Immich 架构](https://github.com/immich-app/immich/blob/main/docs/docs/developer/architecture.mdx) | 照片描述、读取与提交契约归 `BackupCore`。目录布局与文件格式检查归 `BackupStorage`。LAN 只看到 `BackupReceiver`，单台接收设备仍以本地备份库为准。 |
| Point-Free Composable Architecture | 示例用可替换依赖验证业务行为，并通过测试存储观察状态变化。 [Point-Free 示例](https://github.com/pointfreeco/swift-composable-architecture/blob/main/README.md) | 通过 `BackupRunner` 的参数注入来源和接收端，使用纯内存测试观察进度和重试。界面继续用 SwiftUI Observation，依赖由 App 组装。 |
| Syncthing | 设备间加密贯穿中继，运营者可观察连接和流量大小。 [Syncthing 中继](https://docs.syncthing.net/users/relaying.html) | Memolight 由用户选择接入渠道。公网中继通过独立票据匹配设备，端侧复用配对证书校验和接收授权。 |

## 落地结构

```text
Apps/
  App/             @main 与窗口配置
  Backup/          界面状态与配对、批次动作
  Presentation/    工作台、配对、进度、选片和图库
  Platform/        iOS PhotoKit 原件读取、相机扫码
Sources/
  BackupCore/      领域类型、接口、进度与备份编排
  BackupSources/   文件来源与可重复读取的临时快照
  BackupStorage/   照片库事务、磁盘布局、图像检测与本机 SQLite 配置
  BackupLAN/       Pairing、Session 和 Transport
Tests/            共享模块单测、App 会话状态测试、跨模块回环集成测试
```

`BackupCore` 只持有快照读取和清理契约。现有 `FilePhotoSource` 调用者改为导入 `BackupSources`，用 `PhotoSource` 或 `BackupReceiver` 扩展备份流程的调用者仍在核心模块上工作。局域网和存储共享 `PhotoDescriptor` 的校验，避免对同一个摘要、文件长度或展示名得出不同结果。

局域网邀请使用二维码 v1，远程邀请使用 v2。三种渠道共享会话协议 v3。启用 `LANSession` 时两端都须提供接收接口和逐批确认回调。文件库 v1 的目录、文件名和 JSON 字段与原版兼容。创建版本标记时使用独占原子发布，读取元数据时限定输入大小。列表保留健康条目并报告不可读条目，已提交内容仍由接收端校验和去重。

## 验证分层

| 测试目标 | 主要验证 |
| --- | --- |
| `BackupCoreTests` | 混合成功与失败、跳过不打开正文、进度发射、取消与断线、输入边界 |
| `BackupSourcesTests` | 快照字节、原文件保留、读取器与临时快照的生命周期 |
| `BackupStorageTests` | v1 照片记录、并发初始化和去重、同名异内容、损坏副本、超限元数据；SQLite 配置的迁移、并发写入、事务回滚与版本兼容 |
| `BackupLANTests` | 邀请和会话版本兼容性、同一配对双向发送及同时发起、无效照片描述拒绝与下一帧、截断与断线 |
| `BackupAppModelTests` | 用实际会话检查断线、重试和选片。验证旧书签迁移、渠道参数恢复、切换渠道后的邀请与会话、首次接收授权与同一会话反向发送 |
| `BackupIntegrationTests` | 同一 TLS 连接上往返传输原件并核验两个磁盘库。落盘后、回执前断线，重开同一库并重新配对，验证第一份副本和下一张原件的字节 |

Bonjour 用例使用本机系统广播，本地配对身份用例使用独立的临时目录和真实 TLS 握手。模拟器和真机目标的构建证明代码可编译；跨设备扫码、系统权限与实际传输需要设备验收。 [技术选型与验证命令](technology.md)
