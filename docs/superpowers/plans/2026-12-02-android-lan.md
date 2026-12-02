# Android 局域网实现计划

**目标**　用现有 Mac 的局域网邀请建立 Android 会话，再在同一配对上交替备份。

**架构**　`:protocol` 持有邀请、帧、TLS 核验和会话。Android App 组合 NSD、Photo Picker、专用备份库和界面状态。

**依据**　[Android 架构](../../android-client.md)与[开发约束](../../android-development.md)。

1. 用 Swift/Kotlin 共用的 JSON 夹具锁定邀请和消息。验证超限帧在分配前拒绝。
2. 用每次配对独立的 TLS 上下文连接 Mac，先比对证书指纹，再发配对凭证。验证错误指纹和错误协议版本。
3. 会话从双方确认进入就绪，处理同连接的双向批次、拒绝、忙碌和断线。用 JVM 读写临时库验证重发和文件异常。
4. 用 Android Activity、ViewModel 和 Compose 实现粘贴、发现、确认和备份入口。Android SDK 构建 APK，Mac 与 JVM 客户端实际回环互通。Android 真机单独记录。
