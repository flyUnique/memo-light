# Kotlin 开发规范

采用 JetBrains 的 [Kotlin 编码约定](https://kotlinlang.org/docs/coding-conventions.html)，Android 中文操作与 Apple 双端使用同一套[语言规范](language-guidelines.md)。

| 项目 | 约定 |
| --- | --- |
| 命名与目录 | 文件和类型用 `UpperCamelCase`。方法、参数和属性用 `lowerCamelCase`。常量用 `UPPER_SNAKE_CASE`。包名用小写，目录跟随包名，按配对、传输、图库等职责命名。采用四空格缩进。 |
| 可见性 | 默认 `internal` 或 `private`。公开接口的 KDoc 说明所有权、调用时机、失败和取消。使用 `val`、不可变集合快照与只读 `StateFlow`。避免 `!!`，将外部输入校验后转换成领域值。 |
| 协程 | ViewModel 持有当前用户操作，阻塞网络和文件 I/O 留在后台。使用结构化并发，转发 `CancellationException`。取消会话时主动关闭 socket 以解除阻塞。单个读循环负责帧顺序。 |
| 状态 | 界面从不可变快照渲染。对端确认、当前批次角色、进度与结果来自会话控制。通过密封类型或受控状态表达独占阶段。限频发布字节进度，保留阶段切换和最终结果。 |
| 线协议 | UUID、Base64、消息键和 64 位长度按 Swift 线上协议解释。按语义比较 JSON，固定帧头测字节。拒绝超限后再分配内存。诊断记录错误类别，不记录完整配对码或原件。 |
| 文件 | 对外 URI 检查授权并使用 `use` 释放流。按块读取。临时文件归创建方清理。哈希决定去重，来源展示名不进入目录或文件路径。 |
| 测试 | 测试名说明实际行为。用共享夹具验证 Swift 与 Kotlin 的边界值，并用合成样张和临时目录验证失败、重试和提交顺序。区分 JVM、设备构建和真机结果。 |
