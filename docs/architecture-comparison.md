# 架构对比与重构决策

Memolight 的备份核心同时用于 Mac 和 iPhone。原有边界已经隔离了局域网和文件库，遗留问题集中在文件选取与快照实现留在核心、原生界面集中在同一文件，以及会话同时处理发送、接收和流式读取。

| 参考 | 观察 | Memolight 的选择 |
| --- | --- | --- |
| Apple 本地包与 Food Truck | Apple 建议将可独立维护的代码放入同仓库 Swift Package。Food Truck 源码有 `App` 和 `FoodTruckKit` 目录，展示多平台 App 与共享实现的拆分。 [Xcode 本地包](https://developer.apple.com/documentation/xcode/organizing-your-code-with-local-packages) · [Food Truck 源码](https://github.com/apple/sample-food-truck) | Mac 和 iPhone 各自保留打包目标，避免在共享代码里混入相机、相册和保存目录权限。Swift Package 内增加 `BackupSources`，实现文件来源与快照生命周期。 |
| Immich | 架构文档把技术实现放在 repositories 内，接口使用自身领域类型。其多客户端架构通过服务端和数据库协调数据。 [Immich 架构](https://github.com/immich-app/immich/blob/main/docs/docs/developer/architecture.mdx) | 照片描述、读取与提交契约归 `BackupCore`。目录布局与文件格式检查归 `BackupStorage`。LAN 只看到 `BackupReceiver`，单台接收设备仍以本地备份库为准。 |
| Point-Free Composable Architecture | 示例用可替换依赖验证业务行为，并通过测试存储观察状态变化。 [Point-Free 示例](https://github.com/pointfreeco/swift-composable-architecture/blob/main/README.md) | 通过 `BackupRunner` 的参数注入来源和接收端，使用纯内存测试观察进度和重试。界面继续用 SwiftUI Observation，依赖由 App 组装。 |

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
  BackupStorage/   仓储事务、磁盘布局和图像检测
  BackupLAN/       Pairing、Session 和 Transport
Tests/            共享模块单测、App 会话状态测试、跨模块回环集成测试
```

`BackupCore` 只持有快照读取和清理契约。现有 `FilePhotoSource` 调用者改为导入 `BackupSources`，用 `PhotoSource` 或 `BackupReceiver` 扩展备份流程的调用者仍在核心模块上工作。局域网和存储共享 `PhotoDescriptor` 的校验，避免对同一个摘要、文件长度或展示名得出不同结果。

局域网仍使用协议 v2 和二维码 v1。通过 `LANSession` 实现的新接收端必须显式注入逐批确认回调。文件库 v1 的目录、文件名和 JSON 字段与原版兼容。创建版本标记时使用独占原子发布，读取元数据时限定输入大小。列表保留健康条目并报告不可读条目，已提交内容仍由接收端校验和去重。

## 验证分层

| 测试目标 | 主要验证 |
| --- | --- |
| `BackupCoreTests` | 混合成功与失败、跳过不打开正文、进度发射、取消与断线、输入边界 |
| `BackupSourcesTests` | 快照字节、原文件保留、读取器与临时快照的生命周期 |
| `BackupStorageTests` | v1 旧记录、并发初始化和去重、同名异内容、损坏副本、超限元数据 |
| `BackupLANTests` | QR v1 与协议 v2 编码、双向已批准会话、无效照片描述拒绝与下一帧、截断与断线 |
| `BackupAppModelTests` | 通过实际会话触发等待接收确认时断线、旧来源迟到和重新配对，检查新批次的进度与选片 |
| `BackupIntegrationTests` | 在两个方向组合文件来源、备份编排、TLS 和磁盘库。落盘后、回执前断线，重开同一库并重新配对，验证第一份副本和下一张原件的字节 |

Bonjour 与钥匙串用例使用真实的本机系统能力。模拟器和真机目标的构建证明代码可编译；跨设备扫码、系统权限与实际传输需要设备验收。 [技术选型与验证命令](technology.md)
