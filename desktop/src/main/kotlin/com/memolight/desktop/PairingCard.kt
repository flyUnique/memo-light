package com.memolight.desktop

import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Button
import androidx.compose.material3.FilterChip
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.toComposeImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import com.google.zxing.BarcodeFormat
import com.google.zxing.qrcode.QRCodeWriter
import com.memolight.protocol.PairingChannel
import java.awt.image.BufferedImage
import java.time.Duration
import java.time.Instant
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.withContext

@OptIn(ExperimentalLayoutApi::class)
@Composable
internal fun PairingCard(
    pairing: PairingState,
    state: WorkspaceState,
    workspace: DesktopWorkspace,
    copyInvitation: (String) -> Boolean = ::copyCode,
) {
    CardBlock {
        BoxWithConstraints(Modifier.fillMaxWidth()) {
            val fontScale = LocalDensity.current.fontScale.coerceAtLeast(1f)
            val sideBySide = maxWidth >= maxOf(520.dp, 500.dp * fontScale)
            val minimum = when {
                sideBySide -> 284.dp + 210.dp * (fontScale - 1f)
                state.selectedChannel == PairingChannel.LAN -> 390.dp + 300.dp * (fontScale - 1f)
                else -> 322.dp + 190.dp * (fontScale - 1f)
            }
            Column(Modifier.fillMaxWidth().heightIn(min = minimum), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                when (pairing.phase) {
                    PairingPhase.ENTRY -> PairingEntry(pairing, state, workspace)
                    PairingPhase.STARTING -> {
                        TaskTitle(if (pairing.joining) "正在连接设备" else "正在创建配对邀请")
                        Body("本次接入渠道 · ${pairing.channel.label}")
                        LinearProgressIndicator(Modifier.fillMaxWidth())
                        OutlinedButton({ workspace.cancelPairing() }) {
                            Text(if (pairing.joining) "取消连接" else "取消配对")
                        }
                    }
                    PairingPhase.WAITING -> WaitingPairing(pairing, sideBySide, minimum, workspace, copyInvitation)
                    PairingPhase.DISCOVERING -> {
                        TaskTitle("附近设备")
                        Body("请在另一台设备上开启附近配对。连接前需要核对两台设备的校验码。")
                        if (pairing.offers.isNotEmpty()) {
                            Column(Modifier.heightIn(max = 128.dp * fontScale).verticalScroll(rememberScrollState())) {
                                for (offer in pairing.offers) {
                                    OutlinedButton({ workspace.joinNearby(offer) }, enabled = state.canStartPairing) {
                                        Text("设备 ${offer.displayId} · ${offer.channel.label}")
                                    }
                                }
                            }
                        }
                        val searching = pairing.offers.isEmpty() && pairing.feedback == null
                        FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                            OutlinedButton(workspace::findNearby, enabled = !searching && state.canStartPairing) {
                                Text(if (searching) "正在查找…" else "重新查找")
                            }
                            TextButton({ workspace.cancelPairing(keepEntry = true) }) {
                                Text(if (pairing.feedback == null) "取消配对" else "使用配对码连接")
                            }
                        }
                    }
                    PairingPhase.CONFIRMING, PairingPhase.APPROVING -> {
                        TaskTitle("确认配对")
                        Body("设备 ${pairing.displayId.orEmpty()} · ${pairing.channelLabel}")
                        pairing.webFingerprint?.let {
                            Body("请核对设备标识和浏览器证书指纹。无法核对或不一致请取消。网页收到的照片需下载保存。")
                            CertificatePin(it)
                        }
                        pairing.replacement?.let { Body("请核对新连接。将沿用${state.label(it)}的记录，不会自动发送。") }
                        pairing.verification?.let {
                            Text(it, style = MaterialTheme.typography.titleLarge, fontWeight = FontWeight.SemiBold)
                            Body("请在两台设备上核对同一个校验码。")
                        }
                        FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                            Button(workspace::confirmPairing, enabled = pairing.phase == PairingPhase.CONFIRMING) {
                                Text(when {
                                    pairing.phase == PairingPhase.APPROVING -> "等待对方确认"
                                    pairing.verification != null -> "核对一致并确认配对"
                                    else -> "确认配对"
                                })
                            }
                            OutlinedButton({ workspace.cancelPairing() }) { Text("取消配对") }
                        }
                    }
                }
                pairing.feedback?.let {
                    Text(it, Modifier.semantics { liveRegion = LiveRegionMode.Polite },
                        style = MaterialTheme.typography.bodyMedium)
                }
            }
        }
    }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun PairingEntry(
    pairing: PairingState,
    state: WorkspaceState,
    workspace: DesktopWorkspace,
) {
    Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
        val previous = state.devices.firstOrNull { it.id == pairing.replacement }
        when {
            previous != null -> {
                TaskTitle("重新配对 ${previous.label}")
                val remaining = previous.sent?.remaining ?: 0
                if (remaining > 0) Body("上次发送还有 $remaining 张未完成。配对后可手动重试。")
                TextButton({ workspace.beginPairing() }, enabled = state.canReconnect) { Text("连接其他设备") }
            }
            state.devices.any { !it.connected } -> {
                TaskTitle("连接其他设备")
                Body("如需恢复上次任务，请在原设备行点「重新配对」。")
            }
            else -> Unit
        }
        TaskTitle("邀请对方")
        val channel = state.selectedChannel
        val needsSettings = channel.requiresSettings(state.settings)
        Body(when {
            needsSettings -> "请先在「设置」保存 ${channel.label} 参数。仍可粘贴对方的配对码。"
            channel == PairingChannel.BLUETOOTH -> "仅支持 Windows 与 Ubuntu 电脑蓝牙直传。请在另一台设备点「查找附近设备」。"
            channel == PairingChannel.LAN && state.nearbyAvailable -> "生成配对码后，可以用客户端或微信小程序扫码。附近配对通过蓝牙发现设备。"
            channel == PairingChannel.LAN -> "附近配对不可用。可生成配对码供客户端或微信小程序扫码，也可开启网页传输。"
            else -> "生成配对码后，让另一台设备扫码或粘贴配对码。"
        })
        FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
            val canHost = !needsSettings && (channel != PairingChannel.BLUETOOTH || state.nearbyAvailable)
            Button({ workspace.createInvitation() }, enabled = canHost && state.canStartPairing) {
                Text(if (channel == PairingChannel.BLUETOOTH) "开始蓝牙配对" else "生成配对码")
            }
            if (channel == PairingChannel.LAN) {
                OutlinedButton(workspace::startWebTransfer, enabled = state.canStartPairing) { Text("开启网页传输") }
            }
            if (channel == PairingChannel.LAN && state.nearbyAvailable) {
                OutlinedButton({ workspace.createInvitation(throughNearby = true) }, enabled = state.canStartPairing) { Text("开启附近配对") }
            }
        }
        TaskTitle("加入对方")
        val code = pairing.input?.text.orEmpty()
        OutlinedTextField(code, { workspace.editCode(it.take(1024)) }, Modifier.fillMaxWidth(),
            label = { Text("粘贴配对码") }, singleLine = true, visualTransformation = PasswordVisualTransformation())
        FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
            OutlinedButton({ workspace.join(code) }, enabled = code.isNotBlank() && state.canStartPairing) {
                Text(if (pairing.input?.retry == true) "重试连接" else "连接设备")
            }
            OutlinedButton(workspace::findNearby, enabled = state.nearbyAvailable && state.canStartPairing) { Text("查找附近设备") }
            if (state.nfcAvailable) TextButton({ workspace.useNfc(false) }, enabled = !state.nfcBusy && state.canStartPairing) {
                Text("读取 NFC 标签")
            }
            if (state.devices.any { it.connected } || pairing.replacement != null) {
                TextButton({ workspace.cancelPairing() }) { Text("取消配对") }
            }
        }
        NfcFeedback(state, workspace, write = false)
        if (!state.nearbyAvailable && channel != PairingChannel.LAN) Body("附近配对当前不可用。请粘贴对方设备生成的配对码。")
    }
}

private val PairingState.channelLabel: String
    get() = if (webFingerprint != null) "${channel.label} · 网页" else channel.label

@Composable
private fun WaitingPairing(
    pairing: PairingState,
    sideBySide: Boolean,
    minimumHeight: Dp,
    workspace: DesktopWorkspace,
    copyInvitation: (String) -> Boolean,
) {
    var miniProgram by remember(pairing.code) { mutableStateOf(false) }
    val ticket = if (miniProgram) pairing.miniProgramCode else pairing.code
    if (sideBySide && ticket != null) {
        Row(
            Modifier.fillMaxWidth().heightIn(min = minimumHeight), horizontalArrangement = Arrangement.spacedBy(24.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                WaitingDetails(pairing, miniProgram) { miniProgram = it }
                WaitingActions(ticket, pairing.webFingerprint != null, workspace, copyInvitation)
            }
            QrCode(ticket, 184.dp)
        }
    } else {
        Column(Modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            WaitingDetails(pairing, miniProgram) { miniProgram = it }
            if (ticket != null) Box(Modifier.fillMaxWidth(), contentAlignment = Alignment.Center) {
                QrCode(ticket, 152.dp)
            }
            WaitingActions(ticket, pairing.webFingerprint != null, workspace, copyInvitation)
        }
    }
}

@Composable
@OptIn(ExperimentalLayoutApi::class)
private fun WaitingDetails(pairing: PairingState, miniProgram: Boolean, select: (Boolean) -> Unit) {
    if (pairing.webFingerprint != null) {
        TaskTitle("等待浏览器连接")
        Body("同一局域网内用相机扫码或打开链接，限一台设备。")
        Body("打开网页前请核对浏览器证书详情中的指纹。无法核对或不一致请取消。")
        CertificatePin(pairing.webFingerprint)
    } else {
        TaskTitle(if (pairing.code == null) "等待附近设备" else "等待另一台设备连接")
        Body(when {
            pairing.code == null -> "请在另一台设备点「查找附近设备」，选择设备 ${pairing.displayId}，再核对两端的校验码。"
            miniProgram -> "在微信小程序「光影拾记」中扫描配对码。"
            else -> "用另一台设备扫码，或粘贴完整配对码。"
        })
        if (pairing.miniProgramCode != null) {
            FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                FilterChip(!miniProgram, { select(false) }, { Text("客户端") })
                FilterChip(miniProgram, { select(true) }, { Text("微信小程序") })
            }
        }
    }
    val deadline = pairing.expiresAt
    val expiry by produceState(deadline.secondsLeft(), deadline) {
        while (value > 0L) {
            delay(1000)
            value = deadline.secondsLeft()
        }
    }
    Body(listOfNotNull(pairing.displayId?.let { "设备 $it" }, pairing.channelLabel,
        "有效期 ${expiry / 60}:${(expiry % 60).toString().padStart(2, '0')}").joinToString("  ·  "))
}

private fun Instant?.secondsLeft(): Long =
    if (this == null) 0 else (Duration.between(Instant.now(), this).toMillis().coerceAtLeast(0) + 999) / 1000

@Composable
private fun CertificatePin(pin: String) {
    val formatted = remember(pin) { "SHA-256  " + pin.uppercase().chunked(8).joinToString(" ") }
    Text(formatted,
        style = MaterialTheme.typography.bodySmall, fontFamily = FontFamily.Monospace)
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun WaitingActions(ticket: String?, browser: Boolean, workspace: DesktopWorkspace, copyInvitation: (String) -> Boolean) {
    FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
        if (ticket != null) {
            var copyFeedback by remember(ticket) { mutableStateOf<String?>(null) }
            var copyCount by remember(ticket) { mutableStateOf(0) }
            LaunchedEffect(copyCount) {
                if (copyFeedback != null) {
                    delay(2000)
                    copyFeedback = null
                }
            }
            OutlinedButton(
                {
                    copyFeedback = if (copyInvitation(ticket)) "已复制" else "复制失败"
                    copyCount++
                },
                modifier = Modifier.widthIn(min = 124.dp * LocalDensity.current.fontScale.coerceAtLeast(1f)),
            ) {
                Text(copyFeedback ?: if (browser) "复制链接" else "复制配对码",
                    Modifier.semantics { liveRegion = LiveRegionMode.Polite })
            }
        }
        OutlinedButton({ workspace.cancelPairing() }) { Text("取消配对") }
    }
}

@Composable
private fun QrCode(ticket: String, size: Dp) {
    val image by key(ticket) {
        produceState<ImageBitmap?>(null) {
            value = withContext(Dispatchers.Default) { pairCodeImage(ticket) }
        }
    }
    Box(Modifier.size(size).background(Color.White, RoundedCornerShape(10.dp)), contentAlignment = Alignment.Center) {
        image?.let { Image(it, "本次配对二维码", Modifier.size(size - 8.dp), contentScale = ContentScale.Fit) }
    }
}

private fun pairCodeImage(code: String): ImageBitmap? = runCatching {
    val matrix = QRCodeWriter().encode(code, BarcodeFormat.QR_CODE, 176, 176)
    val image = BufferedImage(matrix.width, matrix.height, BufferedImage.TYPE_INT_RGB)
    for (y in 0 until matrix.height) {
        for (x in 0 until matrix.width) image.setRGB(x, y, if (matrix.get(x, y)) 0x000000 else 0xffffff)
    }
    image.toComposeImageBitmap()
}.getOrNull()
