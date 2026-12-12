# iOS 模拟器反复退出诊断与复验

2026-12-12，上海时间。故障环境为 Apple Silicon、macOS 27.2.1、Xcode 27.2、iOS 27.2 模拟器运行时 24B8117 和 iPhone 17e。原始现象见[跨端架构复验](2026-12-12-architecture-fixes.md#诊断与尚未覆盖的场景)。

## 结论与证据

触发启动崩溃的是 Apple 的后台服务 `intelligencetasksd`。该模拟器的 Swift XPC 实现对 `XPCPeerRequirement.hasEntitlement(_:)` 直接触发致命断言。系统会再次调起尚未完成的后台任务，形成约十秒一次的重复退出。原测试在编译阶段中止，没有运行应用或测试用例。调整应用签名或增加应用权限无法补上模拟器缺失的接口。

以下时间取自同一设备的统一日志和诊断报告正文 `captureTime`。报告文件名对应生成时间，会稍晚于实际故障。

| 时间 | 证据与判断 |
| --- | --- |
| 16:13:34.570 | `dasd` 立即调度 `com.apple.intelligencetasksd.streams.prune.expedited.C`。 |
| 16:13:36 | `simctl bootstatus` 显示启动完成。16:13:36.570，`launchd_sim` 因 XPC 事件首次启动该服务。 |
| 16:13:38.173 | 系统日志记录 `PeerRequirement.swift:13`，原文为 `Fatal error: API Misuse \| XPC Peer Requirement isn't implemented on simulators yet`。 |
| 16:13:38.251、16:13:48.773、16:14:00.702、16:14:09.265、16:14:19.770 | 5 个不同 PID 均在相同位置触发 `EXC_BREAKPOINT / SIGTRAP`。故障线程依次经过 `IntelligenceTasksEngine`、`XPCPeerRequirement.hasEntitlement`、`__XPC_API_MISUSE__` 和 `_assertionFailure`。 |
| 16:14:24–25 | 主动中止 `xcodebuild`。构建日志止于 Swift 编译，`.xcresult` 记录 0 个测试，结果为 `unknown`。没有发现光影拾记或 XCTest 崩溃。 |
| 16:14:25.128–28.216 | `launchd_sim` 收到关机信号。约 3 秒后 `chronod`、`generativeexperiencesd`、`geoanalyticsd`、`icloudmailagent` 和 `tccd` 各出现一次 `XPC_EXIT_REASON_SIGTERM_TIMEOUT`。这五次对应关机阶段，超时前各服务内部的具体阻塞原因尚未确定。 |

同机的 7 台光影拾记 QA 模拟器在 iOS 27.2 上均有这条 XPC 致命断言的历史记录，涉及不同设备型号及多种系统进程。此前的 `AppIntentsLiveEntityService` 和 `SettingsSearchReindexService` 也触发过同样的断言。这解释了为何换一台同运行时的设备或偶尔跑通一次，都不足以确认问题消失。

## 本轮故障复现

17:12 在原测试设备上，先关机编译，再用 `simctl boot` 的单任务排除参数验证服务能否隔离。命令返回成功，系统日志仍记录该服务被 XPC 事件唤起。17:12:08.905，`intelligencetasksd` 再次触发相同的断言 1 次。监测到报告后停止测试并关机，没有自动重试，没有进入应用。

17:12:11.765 模拟器开始关机。容器服务连接中断后，`UsageTrackingAgent` 于 17:12:11.874 在 `DeviceActivityDataLocations.swift:59` 报告初始化系统应用组目录失败，17:12:11.924 记录 1 次断言退出。17:12:14.850，`tccd`、`webprivacyd`、`generativeexperiencesd` 和 `webbookmarksd` 各有 1 次关机超时。这次复现合计 6 份报告，均来自模拟器系统进程。保留原始诊断和系统提示设置，移除了无效的任务排除参数。未主动注入应用或测试工具崩溃。

## 项目侧修复

[测试入口](../../scripts/test-ios-simulator.py)把 SDK 编译和运行时验证分开。保留 iOS 27.2 SDK 及原有设备，默认使用独立的 iOS 26.5 测试设备。显式选择 24B8117 时在启动前停止。不会修改系统服务、清除旧模拟器或关闭崩溃提示。完整命令见[技术选型与验证](../technology.md#ios-模拟器测试)。

脚本将样张导入新设备后保留该设备，避免首次初始化中止时产生多台重复设备。复用时无需重新导入。启动、测试及关机时核对本设备和主机模拟器共享服务新增的异常报告，核对进程状态和 `.xcresult`，失败或跳过均中止，不自动重试。保留系统报告和提示设置。直接从 Xcode 运行时仍须选中 `Memolight QA (iOS 26.5)`。

## iOS 26.5 复验

保留原有 SDK 和运行时，通过 Xcode 新增 iOS 26.5 arm64 运行时 23F77。仅使用一台新建的 iPhone 17e，导入仓库湖景样张。未接触真机相册。

| 时间 | 实际观察 |
| --- | --- |
| 17:27:32–17:29 | 首次初始化耗时约 49 秒。17:28:20.820，`familycircled` 请求启动系统应用 `Family`，此时光影拾记尚未安装。17:28:25.095，`Family` 加载 `SpringBoardUI` 时在 `SpringBoardUI.m:74` 触发不允许当前进程加载该框架的断言，`SIGABRT` 1 次。17:29:03 报告落盘，启动观察拦截了该报告，未运行测试。未再创建其他模拟器复现该问题。 |
| 17:30–17:31、17:34–17:35 | 核对日志后复用同一台已初始化的设备。两次启动约 4 秒，各观察 65 秒，无新增报告。两次均有三项配对测试通过，选片测试因缺少完整访问而跳过。`xcodebuild` 返回成功，结果检查均正确报错。再次执行 `simctl privacy grant photos` 仍未使 PhotoKit 获得完整读写访问。 |
| 17:38:18 | 选中测试设备时，Device Hub 发出模拟器音频输入、输出查询。主机的 `SimAudioProcessorService` 在 `ROCKit` 的 XPC 转换路径中执行 `objc_release` 时发生 `EXC_BAD_ACCESS / SIGSEGV` 1 次。该进程 14:16 已启动，属于主机共享服务，具体内存错误原因未确定。此时 XCTest 尚未开始。原脚本只检查设备报告，人工复核发现该报告后补上主机共享服务检查。未再次打开 Device Hub。 |
| 17:38:24–32 | 通过测试专用开关调用 `PHPhotoLibrary.requestAuthorization(for: .readWrite)`，在模拟器的光影拾记系统弹窗确认完全访问。四项 XCTest 均通过。因前述主机服务退出，这次不计为无异常运行。 |

首次授权由系统弹窗完成。`simctl` 返回成功但 `.readWrite` 仍未决定的现象也见[其他 iOS 26.5 选片自动化记录](https://kaeawc.github.io/auto-mobile/design-docs/plat/ios/photos-full-access/)。最终脚本移除了自动预授权，未更改生产应用。

## 最终回归

- 17:40:02–17:41:46，关闭 Device Hub，执行 `scripts/test-ios-simulator.py --observe-seconds 65`。专用模拟器启动完成后观察 65 秒，覆盖原先反复退出的完整时段。复用既有相册授权，未出现弹窗。XCTest 4 项通过、0 跳过、0 失败，进程退出码 0。相册测试验证普通静态照片可见、排序、选片刷新恢复和取消。配对测试覆盖手机创建与双向传输、同一批照片向两个独立会话发送、Tailscale 地址绑定失败时的回环回退。关机后未发现新增诊断。
- 用原设备 UDID 执行 `--check`，在启动前拒绝 24B8117，退出码 1。用已保存的报告复核，能识别原设备的 XPC 断言、关机超时和主机共享音频服务异常。`python3 -B -m unittest discover -s Tests/SimulatorTests -v` 的 13 项检查通过。`swift test` 共 138 项通过、13 项按环境条件跳过，没有失败。
- 17:41:50–17:42:32，直接运行 `scripts/test-ios-simulator.py`。同一设备再次启动，四项 XCTest 再次全部通过，0 跳过、0 失败，退出码 0。测试设备已关机。从 17:40:02 到第二轮关机后，复查系统诊断目录没有新增异常报告。

以上为项目测试环境修复。未发现光影拾记或本轮测试工具崩溃，未主动注入崩溃。未修补 Apple 运行时和主机服务，未再启动 24B8117，也未再触发全新模拟器初始化或 Device Hub 音频查询。最终两轮验证的是已初始化设备，不能据此确认其他机器首次初始化、所有模拟器服务或真机均无问题。未验证 iPhone 和 iPad 真机、有限相册、相机或实体网络。
