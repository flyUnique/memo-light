# Code signing policy

**Windows 签名状态** · 光影拾记计划通过 [SignPath Foundation](https://signpath.org/) 申请开源签名。当前 [v1.0.0 的 Windows 安装包和便携包](https://github.com/flyUnique/memo-light/releases/tag/v1.0.0) 均未签名。请以各版本发布说明和文件的实际数字签名为准。签名不会追溯到已发布的文件。

**Status** · Memolight is preparing to use SignPath Foundation for Windows releases. The Windows packages in v1.0.0 are unsigned. The following attribution applies only to future releases explicitly marked as signed through SignPath.

Free code signing provided by [SignPath.io](https://signpath.io/), certificate by [SignPath Foundation](https://signpath.org/).

## Responsibilities

| Role | Maintainer |
| --- | --- |
| Committer and reviewer of external contributions | [flyUnique](https://github.com/flyUnique) |
| Signing approver | [flyUnique](https://github.com/flyUnique) |

Only builds from the [public source repository](https://github.com/flyUnique/memo-light) on GitHub-hosted runners are eligible. The approver reviews the source revision, build and release contents before manually approving each signing request. The signing workflow targets only the Memolight launcher, its Bluetooth helper and the MSI containing them. Third-party runtime files keep their own signatures. The portable ZIP is assembled from the installed files of the same MSI.

## Privacy

Memolight transfers photos only when a user selects them and the other device accepts the batch. Discovery advertises temporary connection information to nearby devices. The browser interface runs on the user's computer during a transfer session. Photo originals, backup indexes and settings stay on the devices involved. Memolight has no built-in analytics or cloud photo storage.

If you choose a relay, the configured operator can observe connection metadata and forwards encrypted traffic. If you use a VPN, its provider's privacy policy applies. See the [Tailscale privacy policy](https://tailscale.com/privacy-policy) and the project's [network and storage design](architecture.md). Downloading releases from GitHub is subject to the [GitHub privacy statement](https://docs.github.com/en/site-policy/privacy-policies/github-general-privacy-statement).

## 如何核对已签名的版本

1. 在 [GitHub Releases](https://github.com/flyUnique/memo-light/releases) 确认目标版本明确标注已签名。用 PowerShell 执行 `Get-FileHash .\文件名 -Algorithm SHA256`，与同一版本的校验清单比对。
2. 安装前在 MSI 的「属性」中打开「数字签名」，查看签名者和签名详细信息。便携版先解压，分别检查 `Memolight.exe` 和 `NearbyBridge.exe`。ZIP 本身没有 Authenticode 签名。
3. 使用基金会签名的文件应显示签名者 `SignPath Foundation`、有效的数字签名及时间戳。如果声称已签名的文件缺少签名、签名无效或发布者不符，请停止安装并通过 [Issues](https://github.com/flyUnique/memo-light/issues) 反馈版本、文件名及校验结果。

[Windows 构建与签名步骤](windows-client.md#构建与打包)
