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
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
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
import androidx.compose.ui.text.font.FontWeight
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
    code: String,
    editCode: (String) -> Unit,
    copyInvitation: (String) -> Boolean = ::copyCode,
) {
    CardBlock {
        BoxWithConstraints(Modifier.fillMaxWidth()) {
            val fontScale = LocalDensity.current.fontScale.coerceAtLeast(1f)
            val sideBySide = maxWidth >= maxOf(520.dp, 500.dp * fontScale)
            val minimum = if (sideBySide) 240.dp + 110.dp * (fontScale - 1f) else 322.dp + 190.dp * (fontScale - 1f)
            Column(Modifier.fillMaxWidth().heightIn(min = minimum), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                when (pairing.phase) {
                    PairingPhase.ENTRY -> PairingEntry(pairing, state, workspace, code, editCode)
                    PairingPhase.STARTING -> {
                        TaskTitle("正在建立连接")
                        Body("本次接入渠道  ${pairing.channel.label}")
                        OutlinedButton({ workspace.cancelPairing() }) { Text("取消配对") }
                    }
                    PairingPhase.WAITING -> WaitingPairing(pairing, sideBySide, minimum, workspace, copyInvitation)
                    PairingPhase.DISCOVERING -> {
                        TaskTitle("附近设备")
                        Body("请在另一台设备上开启附近配对。连接前需要核对两台设备的校验码。")
                        if (pairing.offers.isNotEmpty()) {
                            Column(Modifier.heightIn(max = 128.dp * fontScale).verticalScroll(rememberScrollState())) {
                                for (offer in pairing.offers) {
                                    OutlinedButton({ workspace.joinNearby(offer) }) {
                                        Text("设备 ${offer.displayId} · ${offer.channel.label}")
                                    }
                                }
                            }
                        }
                        val searching = pairing.offers.isEmpty() && pairing.feedback == null
                        FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                            OutlinedButton(workspace::findNearby, enabled = !searching) {
                                Text(if (searching) "正在查找…" else "重新查找")
                            }
                            TextButton({ workspace.cancelPairing(keepEntry = true) }) { Text("取消配对") }
                        }
                    }
                    PairingPhase.CONFIRMING, PairingPhase.APPROVING -> {
                        TaskTitle("确认配对")
                        Body("本次接入渠道  ${pairing.channel.label}")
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
    code: String,
    editCode: (String) -> Unit,
) {
    Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
        TaskTitle(if (pairing.replacement == null) "连接设备" else "重新配对设备 ${pairing.replacement}")
        val channel = state.selectedChannel
        val needsSettings = channel.requiresSettings(state.settings)
        Body(when {
            needsSettings -> "缺少已保存的 ${channel.label} 参数。"
            channel == PairingChannel.BLUETOOTH -> "在两台设备上开启蓝牙。另一端使用附近查找。"
            else -> "为本次连接生成配对码，也可以粘贴对方设备生成的配对码。"
        })
        FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
            val canHost = !needsSettings && (channel != PairingChannel.BLUETOOTH || state.nearbyAvailable)
            Button({ workspace.createInvitation() }, enabled = canHost) {
                Text(if (channel == PairingChannel.BLUETOOTH) "开始蓝牙配对" else "生成配对码")
            }
            if (channel == PairingChannel.LAN && state.nearbyAvailable) {
                OutlinedButton({ workspace.createInvitation(throughNearby = true) }) { Text("开启附近配对") }
            }
            OutlinedButton(workspace::findNearby, enabled = state.nearbyAvailable) { Text("查找附近设备") }
            if (state.nfcAvailable) OutlinedButton({ workspace.useNfc(false) }, enabled = !state.nfcBusy) {
                Text("读取 NFC 标签")
            }
        }
        if (!state.nearbyAvailable) Body("附近配对当前不可用。可使用局域网、Tailscale 或公网中继。")
        OutlinedTextField(code, { editCode(it.take(4096)) }, Modifier.fillMaxWidth(),
            label = { Text("粘贴配对码") }, singleLine = true)
        FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            OutlinedButton({ workspace.join(code) }, enabled = code.isNotBlank()) { Text("连接设备") }
            if (state.devices.any { it.connected } || pairing.replacement != null) {
                TextButton({ workspace.cancelPairing() }) { Text("取消配对") }
            }
        }
    }
}

@Composable
private fun WaitingPairing(
    pairing: PairingState,
    sideBySide: Boolean,
    minimumHeight: Dp,
    workspace: DesktopWorkspace,
    copyInvitation: (String) -> Boolean,
) {
    val ticket = pairing.code
    if (sideBySide && ticket != null) {
        Row(
            Modifier.fillMaxWidth().heightIn(min = minimumHeight), horizontalArrangement = Arrangement.spacedBy(24.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                WaitingDetails(pairing)
                WaitingActions(ticket, workspace, copyInvitation)
            }
            QrCode(ticket, 184.dp)
        }
    } else {
        Column(Modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            WaitingDetails(pairing)
            if (ticket != null) Box(Modifier.fillMaxWidth(), contentAlignment = Alignment.Center) {
                QrCode(ticket, 152.dp)
            }
            WaitingActions(ticket, workspace, copyInvitation)
        }
    }
}

@Composable
private fun WaitingDetails(pairing: PairingState) {
    TaskTitle(if (pairing.code == null) "等待附近设备" else "等待另一台设备连接")
    Body(if (pairing.code == null) "在另一台设备上查找附近设备，再核对两端的校验码。" else "用另一台设备扫码，或粘贴完整配对码。")
    val expiry by produceState(0L, pairing.expiresAt) {
        val deadline = pairing.expiresAt ?: return@produceState
        do {
            value = Duration.between(Instant.now(), deadline).seconds.coerceAtLeast(0)
            if (value == 0L) break
            delay(1000)
        } while (true)
    }
    Body(listOfNotNull(pairing.nearbyId?.let { "设备 $it" }, pairing.channel.label,
        "有效期 ${expiry / 60}:${(expiry % 60).toString().padStart(2, '0')}").joinToString("  ·  "))
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun WaitingActions(ticket: String?, workspace: DesktopWorkspace, copyInvitation: (String) -> Boolean) {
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
                Text(copyFeedback ?: "复制配对码", Modifier.semantics { liveRegion = LiveRegionMode.Polite })
            }
        }
        OutlinedButton({ workspace.cancelPairing() }) { Text("取消配对") }
    }
}

@Composable
private fun QrCode(ticket: String, size: Dp) {
    val image by produceState<ImageBitmap?>(null, ticket) {
        value = withContext(Dispatchers.Default) { pairCodeImage(ticket) }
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
