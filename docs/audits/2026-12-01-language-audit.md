# 当前实现语言审计

日期为 2026 年 12 月 1 日。按 [语言规范](../language-guidelines.md) 检查 `Apps/`、`Sources/`、`Tests/`、`Apps/Info.plist` 和浏览器原型。下表保留初次发现及重构后的复核位置。

## 发现与复核

| 原优先级 | 规则 | 初次发现 | 重构复核 |
| --- | --- | --- | --- |
| 中 | S5、C3 | 原始 Foundation 与钥匙串错误传到界面，混合语言且可能包含文件路径。 | 备份任务和界面模型现在映射领域错误或使用稳定的中文回退，配对错误的用户文案与底层诊断分离。核心测试验证错误消息不包含原始路径。 [备份任务](../../Sources/BackupCore/BackupRunner.swift) · [界面模型](../../Apps/Backup/BackupModel.swift) · [配对错误](../../Sources/BackupLAN/LANError.swift) |
| 中 | S2 | 备份进度的公开 setter 可破坏计数一致性，界面状态也能由模块内任意位置改写。 | 进度更新权限限制在共享模块内，界面状态的 setter 限制在模型内。配对码仍可由用户输入。 [共享进度](../../Sources/BackupCore/BackupProgress.swift) · [界面模型](../../Apps/Backup/BackupModel.swift) |
| 中 | S3 | `PhotoSource`、`PhotoBody` 和 `BackupReceiver` 缺少资源归属、读完和提交条件说明。 | 接口现已注明快照移交、读取器归属、EOF、关闭和提交语义。 [核心接口](../../Sources/BackupCore/BackupInterfaces.swift) |
| 低 | S4 | `CameraSession` 的 `@unchecked Sendable` 缺少配置与串行队列的顺序约束说明。 | 相机桥接旁记录了配置、捕获会话的启动及停止顺序。 [扫码适配](../../Apps/Platform/PairingScanner.swift) |
| 低 | C2、C4 | 原型把「已备份」「已备份 · 跳过」和「跳过」用于同一个统计结果。 | 原型统计、完成说明与读屏播报均用「已备份」。重试说明仍用「跳过」描述执行动作。 [浏览器原型](../../Prototype/index.html) |

## 验证范围

- 使用 SwiftPM 运行核心、文件来源、存储和局域网测试。
- 构建 Mac、iOS 模拟器和 iOS 设备目标。
- 检查浏览器原型中文语言标记、内联脚本及两端交互回归。
- 真机扫码、权限弹窗、系统语言设置下的界面和阅读器行为仍属于设备验收。 [验证入口](../technology.md#验证入口)
