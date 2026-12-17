package com.memolight.android.ui

import android.content.ClipData
import android.content.ClipboardManager
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.os.PersistableBundle
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.Image
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.sizeIn
import androidx.compose.material3.Button
import androidx.compose.material3.Card
import androidx.compose.material3.FilterChip
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import androidx.core.content.ContextCompat
import com.google.zxing.BarcodeFormat
import com.google.zxing.qrcode.QRCodeWriter
import com.memolight.android.backup.BackupViewModel
import com.memolight.android.pairing.HostRequest
import com.memolight.android.pairing.PairingHostSettings
import com.memolight.android.pairing.PublishedInvitation
import com.memolight.android.pairing.nearbyHostPermissions
import com.memolight.protocol.PairingChannel
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.withContext

@OptIn(ExperimentalLayoutApi::class)
@Composable
internal fun HostChannelPicker(
    settings: PairingHostSettings?,
    message: String?,
    model: BackupViewModel,
    onClose: () -> Unit,
) {
    val context = LocalContext.current
    var channel by rememberSaveable { mutableStateOf(PairingChannel.LAN) }
    val request = (settings ?: PairingHostSettings()).request(channel)
    val permissions = remember { nearbyHostPermissions() }
    val allowed = { permissions.all { ContextCompat.checkSelfPermission(context, it) == PackageManager.PERMISSION_GRANTED } }
    val permission = rememberLauncherForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) {
        val request = model.pendingHostPermission
        model.pendingHostPermission = null
        if (request != null) {
            if (allowed()) model.publishInvitation(request) else model.hostingPermissionDenied()
        }
    }
    fun publish(request: HostRequest) {
        if (!request.publishesBluetooth || allowed()) model.publishInvitation(request)
        else {
            model.pendingHostPermission = request
            permission.launch(permissions)
        }
    }

    Card(Modifier.fillMaxWidth()) {
        Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Text("邀请对方", style = MaterialTheme.typography.titleLarge)
            FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                PairingChannel.entries.forEach { option ->
                    FilterChip(
                        selected = channel == option,
                        onClick = {
                            if (channel != option) model.clearPairingMessage()
                            channel = option
                        },
                        label = { Text(option.title) },
                    )
                }
            }
            when (channel) {
                PairingChannel.LAN -> Text("两台设备需接入同一网络，也可使用本地热点。附近配对通过蓝牙发现，照片通过局域网传输。")
                PairingChannel.BLUETOOTH -> Text("请在对方设备上查找附近设备。照片通过蓝牙直接传输。")
                PairingChannel.TAILSCALE -> Text(if (request != null) "本机地址 · ${request.tailnetAddress}"
                    else "尚未配置 Tailscale 地址。请在设置中保存本机地址。")
                PairingChannel.RELAY -> Text(if (request != null) "中继服务器 · ${request.relayHost} · ${request.relayPort}"
                    else "尚未配置公网中继参数。请在设置中保存服务器和访问密钥。")
            }
            if (message != null) Text(message, color = MaterialTheme.colorScheme.error)
            FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                Button(enabled = request != null, onClick = { request?.let { publish(it) } }) {
                    Text(if (channel == PairingChannel.BLUETOOTH) "开始蓝牙配对" else "生成配对码")
                }
                if (channel == PairingChannel.LAN) {
                    TextButton(onClick = { publish(HostRequest(channel, nearby = true)) }) { Text("开启附近配对") }
                }
                TextButton(onClick = onClose) { Text("取消") }
            }
        }
    }
}

@Composable
internal fun HostInvitationContent(invitation: PublishedInvitation, channel: PairingChannel?) {
    val code = invitation.code
    if (code == null) {
        Text("设备 ${invitation.displayId} · ${channel?.title.orEmpty()}")
        Text("请在另一台设备点「查找附近设备」，选择设备 ${invitation.displayId}，再核对两端的校验码。")
        return
    }
    val context = LocalContext.current
    var image by remember(invitation) { mutableStateOf<ImageBitmap?>(null) }
    var remaining by remember(invitation) { mutableLongStateOf(invitation.secondsRemaining()) }
    var copied by remember(invitation) { mutableStateOf(false) }
    LaunchedEffect(invitation) { image = withContext(Dispatchers.Default) { pairingQr(code) } }
    LaunchedEffect(invitation) {
        while (remaining > 0) {
            delay(250)
            remaining = invitation.secondsRemaining()
        }
    }
    LaunchedEffect(copied) {
        if (copied) {
            delay(2500)
            copied = false
        }
    }
    Text("在另一台设备上扫描或粘贴配对码，然后在两端确认配对。")
    val remainingTime = "${remaining / 60}:${(remaining % 60).toString().padStart(2, '0')}"
    Text(if (remaining > 0) "有效期 $remainingTime" else "配对码已失效，请重新生成。")
    image?.takeIf { remaining > 0 }?.let { Image(it, contentDescription = "本次邀请的二维码", modifier = Modifier.sizeIn(maxWidth = 240.dp, maxHeight = 240.dp)) }
    TextButton(enabled = remaining > 0, onClick = {
        if (invitation.secondsRemaining() == 0L) return@TextButton
        val clip = ClipData.newPlainText("光影拾记配对码", code).apply {
            // The literal supports the same sensitive-clipboard flag with the API 29 minimum.
            description.extras = PersistableBundle().apply { putBoolean("android.content.extra.IS_SENSITIVE", true) }
        }
        context.getSystemService(ClipboardManager::class.java)?.setPrimaryClip(clip)
        copied = true
    }) { Text(if (copied) "已复制配对码" else "复制配对码") }
}

private fun pairingQr(code: String): ImageBitmap {
    val matrix = QRCodeWriter().encode(code, BarcodeFormat.QR_CODE, 384, 384)
    val colors = IntArray(matrix.width * matrix.height) { index ->
        if (matrix[index % matrix.width, index / matrix.width]) android.graphics.Color.BLACK else android.graphics.Color.WHITE
    }
    return Bitmap.createBitmap(colors, matrix.width, matrix.height, Bitmap.Config.ARGB_8888).asImageBitmap()
}
